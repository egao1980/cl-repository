(defpackage :cl-repository-client/tests/prune-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-store)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/prune
                #:keep-reason #:locked-versions-in #:prune-plan #:prune-plan-versions
                #:prune-plan-links #:prune-plan-fasls #:prune-plan-kept
                #:pruned-version-system #:pruned-version-version #:pruned-version-bytes
                #:prune-plan-replaced
                #:prune-plan-own-overlays
                #:apply-prune-plan #:cmd-prune #:*fasl-root*))
(in-package :cl-repository-client/tests/prune-test)

;;; cl-repository#245: cl-repo prune removes superseded versions from the
;;; systems store, against a temporary store here.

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
  `(with-fixture (,root scratch-store)
     (let ((cl-repository-client/installer::*systems-root* ,root)
           (*fasl-root* (merge-pathnames "fasl/" ,root))
           (cl-repository-client/prune::*temporary-directories*
             (list (merge-pathnames "tmp/" ,root)))
           (*installs* 0))
       ,@body)))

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

(deftest fasls-of-gone-versions-go
  (with-store (root)
    (with-asdf-state ()
      (let* ((old (%install root "foo" "0.1.0"))
             (new (%install root "foo" "0.2.0"))
             (impl (merge-pathnames (format nil "fasl/~a/" (cl-repository-client/asdf-integration:fasl-key)) root))
             (other (merge-pathnames "fasl/other-lisp/" root)))
        (declare (ignore new))
        (asdf:initialize-output-translations
         `(:output-translations (t (,impl :**/ :*.*.*)) :ignore-inherited-configuration))
        (let* ((true-old (uiop:truename* old))
               (below (uiop:subpathp (asdf:apply-output-translations true-old) impl))
               (fasl (merge-pathnames below impl))
               (other-fasl (merge-pathnames below other)))
          (ensure-directories-exist fasl)
          (ensure-directories-exist other-fasl)
          (let ((plan (prune-plan :root root :client nil)))
            (ok (= 2 (length (prune-plan-fasls plan))) "every implementation's")
            (apply-prune-plan plan :root root)
            (ok (not (uiop:directory-exists-p fasl)))
            (ok (not (uiop:directory-exists-p other-fasl)))))))))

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

(deftest issue-598-superseded-own-overlay-trees-go
  "cl-repository#598: own-overlay/systems/ kept every version for ever."
  (with-store (root)
    (let* ((own (merge-pathnames "own-overlay/systems/"
                                 (uiop:pathname-parent-directory-pathname root)))
           (newest (%install own "cl-stack-ssl" "3.5.10"))
           (old (%install own "cl-stack-ssl" "3.5.9"))
           (only (%install own "rfw" "0.1.0")))
      (%install root "cffi" "0.24.1")
      (let ((plan (prune-plan :locked nil :client nil)))
        (ok (null (prune-plan-versions plan)))
        (ok (equal '(("cl-stack-ssl" "3.5.9"))
                   (mapcar (lambda (v) (list (pruned-version-system v) (pruned-version-version v)))
                           (prune-plan-own-overlays plan)))))
      (let ((text (with-output-to-string (s) (cmd-prune :directory root :stream s))))
        (ok (search "own-overlay tree cl-stack-ssl 3.5.9" text) text)
        (ok (search "Would remove 1 own-overlay tree (" text) text)
        (ok (search "prune --delete" text) text)
        (ok (uiop:directory-exists-p old) "a report deletes nothing"))
      (cmd-prune :directory root :delete t :stream (make-broadcast-stream))
      (ok (not (uiop:directory-exists-p old)))
      (ok (uiop:directory-exists-p newest))
      (ok (uiop:directory-exists-p only)))))

(deftest orphan-fasl-cleanup
  (with-store (root)
    (let* ((cache (merge-pathnames "common-lisp/" (uiop:pathname-parent-directory-pathname (truename root))))
           (*fasl-root* (merge-pathnames "cl-repo/" cache))
           (source (merge-pathnames "old-checkout/" (truename root)))
           (live (merge-pathnames "live-checkout/" (truename root))))
      (ensure-directories-exist source)
      (ensure-directories-exist live)
      (labels ((mirror (impl path)
                 (merge-pathnames (make-pathname :directory
                                                 `(:relative
                                                   ;; ASDF mirrors C:/x/ as C/x/
                                                   ,@(when (stringp (pathname-device path))
                                                       (list (pathname-device path)))
                                                   ,@(rest (pathname-directory path))))
                                  (merge-pathnames impl cache)))
               (seed (dir)
                 (ensure-directories-exist dir)
                 (with-open-file (out (merge-pathnames "code.fasl" dir)
                                      :direction :output :if-does-not-exist :create)
                   (write-string "test" out))
                 dir))
        (let ((gone (loop for impl in '("cl-repo/sbcl-test/" "cl-repo/ecl-test/" "sbcl-test/")
                          collect (seed (mirror impl source))))
              (mixed (seed (mirror "cl-repo/other/" source)))
              (keep (seed (mirror "cl-repo/sbcl-test/" live)))
              (offline (seed (merge-pathnames "sbcl-test/missing-volume-424/sources/" *fasl-root*)))
              (volume (seed (merge-pathnames "sbcl-test/Volumes/missing-volume-424/sources/" *fasl-root*))))
          (with-open-file (out (merge-pathnames "keep.txt" mixed) :direction :output)
            (write-string "not compiled" out))
          #-windows
          (uiop:run-program (list "ln" "-s" (uiop:native-namestring keep)
                                  (uiop:native-namestring (merge-pathnames "outside" mixed))))
          (uiop:delete-empty-directory source)
          (let ((out (with-output-to-string (s) (cmd-prune :directory root :stream s))))
            (dolist (dir gone)
              (ok (search (namestring dir) out) out))
            (ok (search "4 B" out) out)
            (ok (search "ASDF" out) out)
            (ok (search "--delete" out) out)
            (ok (every #'uiop:directory-exists-p gone)))
          (let ((cl-oci/runtime:*dry-run* t))
            (cmd-prune :delete t :directory root :stream (make-broadcast-stream))
            (ok (every #'uiop:directory-exists-p gone)))
          (cmd-prune :delete t :directory root :stream (make-broadcast-stream))
          (ok (probe-file (merge-pathnames "keep.txt" mixed)))
          (ok (not (probe-file (merge-pathnames "code.fasl" mixed))))
          (ok (notany #'uiop:directory-exists-p gone))
          (dolist (dir (list keep offline volume))
            (ok (probe-file (merge-pathnames "code.fasl" dir)))))))))

(deftest issue-626-abandoned-abcl-copies-go
  (with-store (root)
    (let* ((dir (merge-pathnames "tmp/" root))
           (cl-repository-client/prune::*temporary-directories* (list dir)))
      (ensure-directories-exist dir)
      (labels ((path (name) (uiop:parse-native-namestring
                             (concatenate 'string (uiop:native-namestring dir) name)))
               (seed (name text &optional old)
                 (with-open-file (out (path name) :direction :output)
                   (write-string text out))
                 (when old
                   (uiop:run-program (list "touch" "-t" "202001010000"
                                           (uiop:native-namestring (path name))))))
               (there (&rest names) (every (lambda (n) (probe-file (path n))) names)))
        ;; a copy has the date of its fasl, its .bak the date it was made
        (seed "cl-repo-11.abcl" "old" t)
        (seed "cl-repo-11.abcl.bak" "" t)
        (seed "cl-repo-12.abcl" "in use" t)
        (seed "cl-repo-12.abcl.bak" "")
        (seed "cl-repo-13.abcl.bak" "")
        (let ((kept '("cl-repo-77-14.abcl" "cl-repo-x.abcl" "cl-repo-15.txt" "other-16.abcl")))
          (dolist (name kept) (seed name "keep" t))
          (let ((out (with-output-to-string (s) (cmd-prune :directory root :stream s))))
            (ok (search "3 abandoned ABCL files" out) out)
            (ok (search "--delete" out) out)
            (ok (there "cl-repo-11.abcl" "cl-repo-13.abcl.bak") "only listed"))
          (cmd-prune :delete t :directory root :stream (make-broadcast-stream))
          (ok (notany #'there '("cl-repo-11.abcl" "cl-repo-11.abcl.bak" "cl-repo-13.abcl.bak")))
          (ok (there "cl-repo-12.abcl" "cl-repo-12.abcl.bak") "made less than a week ago")
          (ok (apply #'there kept)))))))
