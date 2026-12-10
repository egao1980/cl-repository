(defpackage :cl-repository-client/tests/prune-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/prune
                #:keep-reason #:locked-versions-in #:prune-plan #:prune-plan-versions
                #:prune-plan-links #:prune-plan-fasls #:prune-plan-kept
                #:pruned-version-system #:pruned-version-version #:pruned-version-bytes
                #:prune-plan-replaced
                #:apply-prune-plan #:cmd-prune #:*fasl-root*)
  (:import-from :cl-repository-client/digest-cache
                #:*installed-digests* #:load-digest-cache #:save-digest-cache))
(in-package :cl-repository-client/tests/prune-test)

;;; cl-repository#245: cl-repo prune removes superseded versions from the
;;; systems store, against a temporary store here.

(defun %tmp ()
  (uiop:ensure-directory-pathname
   (format nil "~a/cl-repo-245-~36r/systems/" (uiop:temporary-directory)
           (random (expt 36 6) (make-random-state t)))))

(defvar *installs* 0)

(defun %install (root name version &rest asds)
  "Make ROOT/NAME/VERSION/ with NAME.asd (and ASDS) and a 100-byte file.
   Each install gets a later modification time than the one before (prune
   keeps the last install, KEEP-REASON :recent)."
  (let ((dir (merge-pathnames (format nil "~a/~a/" name version) root)))
    (ensure-directories-exist dir)
    (dolist (asd (cons name asds))
      (with-open-file (o (merge-pathnames (format nil "~a.asd" asd) dir)
                         :direction :output :if-exists :supersede)
        (format o "(defsystem ~s :version ~s)~%" asd version)))
    (with-open-file (o (merge-pathnames "data.bin" dir) :direction :output
                                                         :element-type '(unsigned-byte 8)
                                                         :if-exists :supersede)
      (write-sequence (make-array 100 :element-type '(unsigned-byte 8) :initial-element 0) o))
    (uiop:run-program (list "touch" "-t" (format nil "202001~2,'0d~2,'0d00"
                                                 (1+ (floor *installs* 24)) (mod *installs* 24))
                            (uiop:native-namestring dir)))
    (incf *installs*)
    dir))

(defun %link (root name target)
  (uiop:run-program (list "ln" "-s" (uiop:native-namestring
                                     (merge-pathnames (format nil "~a/" target) root))
                          (concatenate 'string (uiop:native-namestring root) name))))

(defun %pairs (plan)
  (mapcar (lambda (v) (list (pruned-version-system v) (pruned-version-version v)))
          (prune-plan-versions plan)))

(defmacro with-store ((root) &body body)
  `(let* ((,root (%tmp))
          (cl-repository-client/installer::*systems-root* ,root)
          (*fasl-root* (merge-pathnames "fasl/" ,root))
          (*installed-digests* (make-hash-table :test 'equal))
          (*installs* 0))
     (unwind-protect (progn (ensure-directories-exist ,root) ,@body)
       ;; ROOT's parent: replaced/ and staging/ (#283) are ROOT's siblings
       (uiop:delete-directory-tree (uiop:pathname-parent-directory-pathname ,root)
                                   :validate t :if-does-not-exist :ignore))))

(deftest-parametrize the-keep-rule
    ((version newest locked client expected)
     ("0.2.3" "0.2.3" nil nil :newest)
     ("0.2.1" "0.2.3" '(("foo" . "0.2.1")) nil :locked)
     ("0.2.2" "0.2.3" nil nil nil)
     ("0.2.1" "0.2.3" nil '(("foo" . "0.2.1")) :client)
     ("0.2.1" "0.2.3" '(("bar" . "0.2.1")) '(("foo" . "0.2.2")) nil))
  (ok (eq expected (keep-reason "foo" version :newest newest :locked locked :client client))))

(deftest the-last-install-stays
  (ok (eq :recent (keep-reason "cl+ssl" "d7a92f9" :newest "e9de2ca" :recent "d7a92f9")))
  (with-store (root)
    (%install root "cl+ssl" "e9de2ca")
    (%install root "cl+ssl" "latest")
    (%install root "cl+ssl" "d7a92f9")
    (ok (equal '(("cl+ssl" "latest")) (%pairs (prune-plan :root root :client nil)))
        "newest by version e9de2ca, last installed d7a92f9")))

(deftest only-the-newest-stays-by-default
  (with-store (root)
    (%install root "foo" "0.2.1")
    (%install root "foo" "0.2.9")
    (%install root "foo" "0.2.10")
    (%install root "bar" "1.0")
    (%install root "baz" "latest")
    (%install root "baz" "0.1.0")
    (let ((plan (prune-plan :root root :client nil)))
      (ok (equal '(("baz" "latest") ("foo" "0.2.1") ("foo" "0.2.9")) (%pairs plan))
          "0.2.10 is newer than 0.2.9; latest is older than a version")
      (ok (every (lambda (v) (>= (pruned-version-bytes v) 100)) (prune-plan-versions plan)))
      (ok (equal '((:newest . 3)) (prune-plan-kept plan))))))

(deftest locked-and-client-versions-stay
  (with-store (root)
    (%install root "foo" "0.1.0")
    (%install root "foo" "0.2.0")
    (%install root "foo" "0.3.0")
    (%install root "bar" "1.0")
    (%install root "bar" "2.0")
    (let ((plan (prune-plan :root root :locked '(("foo" . "0.1.0"))
                                       :client '(("bar" . "1.0")))))
      (ok (equal '(("foo" "0.2.0")) (%pairs plan))))))

(deftest a-project-lock-and-qlfile-pin-versions
  (with-store (root)
    (let ((project (merge-pathnames "project/" root)))
      (ensure-directories-exist project)
      (with-open-file (o (merge-pathnames "cl-repo.lock" project) :direction :output)
        (format o ";;; cl-repo.lock~%((:system \"foo\" :version \"0.1.0\" :index-digest \"sha256:00\" :registry \"https://ghcr.io\"))~%"))
      (with-open-file (o (merge-pathnames "qlfile" project) :direction :output)
        (format o "ql bar v1.0~%"))
      (let ((pairs (locked-versions-in project)))
        (ok (member '("foo" . "0.1.0") pairs :test #'equal))
        (ok (member '("bar" . "1.0") pairs :test #'equal) "the tag without its v"))
      (ok (equal '(("foo" . "0.1.0"))
                 (locked-versions-in (merge-pathnames "cl-repo.lock" project))))
      (ok (null (locked-versions-in (merge-pathnames "absent/" root)))))))

(deftest dry-run-deletes-nothing-delete-deletes
  (with-store (root)
    (let ((old (%install root "foo" "0.1.0"))
          (new (%install root "foo" "0.2.0")))
      (let ((out (with-output-to-string (s)
                   (cmd-prune :directory (merge-pathnames "nowhere/" root) :stream s))))
        (ok (uiop:directory-exists-p old) "the default only lists")
        (ok (search "Would remove 1 version of 1 system" out) out)
        (ok (search "foo: 0.1.0" out) out))
      (let ((cl-oci/runtime:*dry-run* t))
        (cmd-prune :delete t :directory root :stream (make-broadcast-stream))
        (ok (uiop:directory-exists-p old) "--dry-run wins over --delete"))
      (let ((out (with-output-to-string (s)
                   (cmd-prune :delete t :directory root :stream s))))
        (ok (not (uiop:directory-exists-p old)))
        (ok (uiop:directory-exists-p new))
        (ok (search "Removed 1 version" out) out)))))

#-windows
(deftest provides-links-only-gone-versions-needed-go
  (with-store (root)
    (%install root "pkg" "0.1.0" "pkg-old-ext" "pkg-ext")
    (%install root "pkg" "0.2.0" "pkg-ext")
    (%link root "pkg-old-ext" "pkg")
    (%link root "pkg-ext" "pkg")
    (let ((plan (prune-plan :root root :client nil)))
      (ok (equal '(("pkg" "0.1.0")) (%pairs plan)) "a link is no package of its own")
      (ok (equal '(("pkg-old-ext" . "pkg")) (prune-plan-links plan)))
      (apply-prune-plan plan :root root)
      (ok (null (probe-file (merge-pathnames "pkg-old-ext/" root))))
      (ok (probe-file (merge-pathnames "pkg-ext/" root)) "still provided by 0.2.0"))))

(deftest fasls-and-digest-entries-of-gone-versions-go
  (with-store (root)
    (let* ((old (%install root "foo" "0.1.0"))
           (new (%install root "foo" "0.2.0"))
           (var (find-symbol "*OUTPUT-TRANSLATIONS*" "ASDF/OUTPUT-TRANSLATIONS"))
           (impl (merge-pathnames (format nil "fasl/~a/" (cl-repository-client/asdf-integration:fasl-key)) root))
           (other (merge-pathnames "fasl/other-lisp/" root)))
      ;; This image's own translations come back when the binding ends.
      (progv (list var) (list (symbol-value var))
             (asdf:initialize-output-translations
              `(:output-translations (t (,impl :**/ :*.*.*)) :ignore-inherited-configuration))
             (let* ((true-old (uiop:truename* old))
                    (below (uiop:subpathp (asdf:apply-output-translations true-old) impl))
                    (fasl (merge-pathnames below impl))
                    (other-fasl (merge-pathnames below other)))
               (ensure-directories-exist fasl)
               (ensure-directories-exist other-fasl)
               (setf (gethash "sha256:old" *installed-digests*) (namestring old)
                     (gethash "sha256:new" *installed-digests*) (namestring new))
               (save-digest-cache)
               (let ((plan (prune-plan :root root :client nil)))
                 (ok (= 2 (length (prune-plan-fasls plan))) "every implementation's")
                 (apply-prune-plan plan :root root)
                 (ok (not (uiop:directory-exists-p fasl)))
                 (ok (not (uiop:directory-exists-p other-fasl)))
                 (clrhash *installed-digests*)
                 (load-digest-cache)
                 (ok (null (gethash "sha256:old" *installed-digests*)))
                 (ok (gethash "sha256:new" *installed-digests*))))))))

;;; #283: trees a repair swapped out wait in replaced/ for prune

(deftest replaced-and-abandoned-trees-go
  (with-store (root)
    (%install root "cffi" "0.24.1")
    (let* ((store (uiop:pathname-parent-directory-pathname root))
           (aside (merge-pathnames "replaced/cffi/0.24.1-20261204T101112Z-AB12/" store))
           (abandoned (merge-pathnames "staging/cffi-0.24.1-20261101T000000Z-CD34/" store))
           (fresh (merge-pathnames "staging/cffi-0.24.1-20261204T101112Z-EF56/" store)))
      (dolist (d (list aside abandoned fresh))
        (ensure-directories-exist d)
        (with-open-file (o (merge-pathnames "cffi-grovel.asd" d) :direction :output
                                                                  :if-does-not-exist :create
                                                                  :if-exists :supersede)
          (write-string "(defsystem \"cffi-grovel\")" o)))
      (uiop:run-program (list "touch" "-t" "202011010000" (uiop:native-namestring abandoned)))
      (let ((plan (prune-plan :locked nil :client nil)))
        (ok (null (prune-plan-versions plan)) "the installed version stays")
        (ok (equal '(("cffi" "0.24.1-20261204T101112Z-AB12")
                     ("staging" "cffi-0.24.1-20261101T000000Z-CD34"))
                   (mapcar (lambda (v) (list (pruned-version-system v) (pruned-version-version v)))
                           (prune-plan-replaced plan)))
            "the replaced tree and the day-old staging tree, not the fresh one")
        (let ((text (with-output-to-string (s) (cmd-prune :directory root :stream s))))
          (ok (search "replaced tree cffi 0.24.1-20261204T101112Z-AB12" text) text)
          (ok (search "Would remove 2 replaced trees" text) text))
        (apply-prune-plan plan)
        (ok (not (uiop:directory-exists-p aside)))
        (ok (not (uiop:directory-exists-p abandoned)))
        (ok (uiop:directory-exists-p fresh) "an install may still be writing it")
        (ok (uiop:directory-exists-p (merge-pathnames "cffi/0.24.1/" root)))))))
