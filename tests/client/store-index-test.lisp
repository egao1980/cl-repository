;;;; #638: the source registry from the .asd lists of the installed versions,
;;;; and the questions one operation asks once.

(defpackage :cl-repository-client/tests/store-index-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-store)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/asdf-integration
                #:configure-asdf-source-registry #:*own-copies* #:*locked-versions*
                #:preferred-install-trees)
  (:import-from :cl-repository-client/installer
                #:systems-root #:make-directory-link #:remove-directory-link)
  (:import-from :cl-repository-client/integrity #:record-file-manifest)
  (:import-from :cl-repository-client/lookups #:with-lookups #:looking-up #:forget-lookups)
  (:import-from :cl-repository-client/store-index
                #:initialize-registry #:registry-setup-form #:version-asds #:store-listing
                #:*index-registry*)
  (:import-from :cl-repository-client/tests/sync-lock-test
                #:write-tree #:with-fake-registry #:with-stubs #:sync))
(in-package :cl-repository-client/tests/store-index-test)

(defparameter *variables*
  '("XDG_CACHE_HOME" "CL_REPOSITORY_DEST" "CL_SOURCE_REGISTRY" "CL_REPO_FULL_RESCAN"))

(defun call-with-store (fn)
  "Call FN with an empty install tree, an index directory of its own beside it
   and no client tree."
  (let ((before (mapcar #'uiop:getenv *variables*)))
    (with-asdf-state ()
      (with-fixture (root scratch-store)
        (unwind-protect
             (let ((cl-repository-client/installer::*systems-root* root)
                   (*locked-versions* nil))
               (setf (uiop:getenv "XDG_CACHE_HOME")
                     (uiop:native-namestring
                      (merge-pathnames "cache/" (uiop:pathname-parent-directory-pathname root)))
                     (uiop:getenv "CL_REPOSITORY_DEST") ""
                     (uiop:getenv "CL_SOURCE_REGISTRY") "")
               (asdf:initialize-source-registry
                '(:source-registry :ignore-inherited-configuration))
               (funcall fn))
          (loop for variable in *variables*
                for value in before
                do (setf (uiop:getenv variable) (or value ""))))))))

(defmacro with-store (() &body body)
  `(call-with-store (lambda () ,@body)))

(defun system-text (name &optional (version "1.0"))
  (format nil "(defsystem ~s :version ~s)" name version))

(defun install (name version files &key (manifest t))
  "An installed tree of FILES, a list of .asd paths, as the installer leaves it."
  (let ((dir (write-tree name version
                         (loop for file in files
                               collect (cons file (system-text (pathname-name file) version))))))
    (when manifest (record-file-manifest dir))
    dir))

(defun answers ()
  "What ASDF finds, sorted, and the table of the packages' own copies."
  (list (sort (loop for name being the hash-keys of asdf/source-registry:*source-registry*
                      using (hash-value file)
                    collect (cons name (namestring file)))
              #'string< :key #'car)
        (prin1-to-string *own-copies*)))

(defun scanned (&optional (index nil))
  (let ((*index-registry* index))
    (configure-asdf-source-registry)
    (answers)))

(defun same-as-a-scan-p ()
  "True when the indexes give what ASDF's own scan gives: when they are new,
   and when they are read again."
  (let ((full (scanned nil)))
    (and (first full)
         (equal full (scanned t))
         (equal full (scanned t)))))

(defun indexed-p ()
  "True when a fresh image would read the registry of this one from an index."
  (and (search "trees" (registry-setup-form asdf/source-registry:*source-registry-parameter*)) t))

(defun file-of (name)
  (let ((file (gethash name asdf/source-registry:*source-registry*)))
    (and file (namestring file))))

#+sbcl
(defun started-version (dir name)
  "Load the system NAME in a Lisp started as `cl-repo run` starts it for the
   project DIR. → what it prints: the version, or the error."
  (string-trim
   '(#\Space #\Newline #\Return)
   (uiop:run-program
    (cons (uiop:native-namestring sb-ext:*runtime-pathname*)
          (cl-repository-client/project::lisp-startup
           (uiop:native-namestring sb-ext:*runtime-pathname*)
           (cl-repository-client/project::run-startup-form dir :debugger nil)
           (list "--core" (uiop:native-namestring sb-ext:*core-pathname*)
                 "--noinform" "--no-sysinit" "--no-userinit" "--eval"
                 (format nil "(princ (handler-case (progn (let ((*standard-output* (make-broadcast-stream))) (asdf:load-system ~s)) (asdf:component-version (asdf:find-system ~s))) (error (e) e)))"
                         name name)
                 "--eval" "(uiop:quit 0)")))
    :output :string :input nil :ignore-error-status t)))

(defun fill-store ()
  "Several versions, bundled .asd files in subfolders, an excluded folder, a
   link, a carrier of another package's system, a version without a list and
   one without a manifest."
  (install "si-a" "1.0" '("si-a.asd" "t/si-a-tests.asd"))
  (install "si-a" "1.2" '("si-a.asd" "t/si-a-tests.asd" "vendor/deep/er/si-bundled.asd"))
  (install "si-b" "2.0" '("si-b.asd" "si-b-extra.asd" "_darcs/si-hidden.asd"))
  (install "si-carrier" "1.0" '("si-carrier.asd" "si-b.asd" "vendor/si-a.asd"))
  (let ((dir (install "si-old" "1.0" '("si-old.asd" "sub/si-old-sub.asd"))))
    (uiop:delete-file-if-exists (merge-pathnames ".cl-source-registry.cache" dir)))
  (install "si-bare" "1.0" '("si-bare.asd" "sub/si-bare-sub.asd") :manifest nil)
  (make-directory-link (merge-pathnames "si-linked" (systems-root))
                       (merge-pathnames "si-b/" (systems-root))))

(deftest issue-638-the-index-gives-the-registry-of-a-scan
  (with-store ()
    (fill-store)
    (unwind-protect
         (progn
           (ok (same-as-a-scan-p) "same .asd files, same own copies")
           (ok (search "si-a/1.2/" (file-of "si-a")) "the newest version")
           (ok (file-of "si-bundled") "bundled in a subfolder")
           (ok (file-of "si-old-sub") "no .asd list")
           (ok (file-of "si-bare-sub") "no manifest")
           (ok (null (file-of "si-hidden")) "an excluded folder")
           (let ((*locked-versions* '(("si-a" . "1.0"))))
             (ok (same-as-a-scan-p) "with a lock")
             (ok (search "si-a/1.0/" (file-of "si-a")) "the locked version")))
      (remove-directory-link "si-linked"))))

(deftest issue-638-the-index-follows-every-change-of-the-store
  (with-store ()
    (fill-store)
    (unwind-protect
         (progn
           (scanned t)
           (install "si-new" "1.0" '("si-new.asd"))
           (ok (same-as-a-scan-p) "a package more")
           (ok (file-of "si-new"))
           (install "si-a" "1.3" '("si-a.asd"))
           (ok (same-as-a-scan-p) "a version more")
           (ok (search "si-a/1.3/" (file-of "si-a")))
           (uiop:delete-directory-tree (merge-pathnames "si-a/1.3/" (systems-root)) :validate t)
           (ok (same-as-a-scan-p) "a version less")
           (ok (search "si-a/1.2/" (file-of "si-a")))
           (uiop:delete-directory-tree (merge-pathnames "si-new/" (systems-root)) :validate t)
           (ok (same-as-a-scan-p) "a package less")
           (ok (null (file-of "si-new")))
           (delete-file (merge-pathnames "si-a/1.2/t/si-a-tests.asd" (systems-root)))
           (ok (same-as-a-scan-p) "a listed file deleted by hand")
           ;; past the second in which the manifest itself was written
           (sleep 2.1)
           (with-open-file (out (merge-pathnames "si-old/1.0/si-by-hand.asd" (systems-root))
                                :direction :output)
             (write-string (system-text "si-by-hand") out))
           (ok (same-as-a-scan-p) "a file added by hand")
           (ok (file-of "si-by-hand")))
      (remove-directory-link "si-linked"))))

(deftest issue-638-a-full-rescan-uses-no-index
  (with-store ()
    (let ((dir (install "si-a" "1.0" '("si-a.asd" "sub/si-sub.asd"))))
      ;; below the version directory: neither a list nor a date there names it
      (with-open-file (out (merge-pathnames "sub/si-deep.asd" dir) :direction :output)
        (write-string (system-text "si-deep") out))
      (scanned t)
      (ok (null (file-of "si-deep")) "the list decides")
      (ok (indexed-p))
      ;; ASDF 3.3.1 finds the file; a later one reads the version's list too
      (let ((full (scanned nil)))
        (setf (uiop:getenv "CL_REPO_FULL_RESCAN") "1")
        (ok (equal full (scanned t)) "what ASDF finds")
        (ok (not (indexed-p)) "and no index is read")))))

(deftest issue-638-an-install-is-indexed-when-its-list-is-damaged
  (with-store ()
    (let ((dir (install "si-a" "1.0" '("si-a.asd" "sub/si-sub.asd"))))
      (with-open-file (out (merge-pathnames ".cl-source-registry.cache" dir)
                           :direction :output :if-exists :supersede)
        (write-string "(:source-registry-cache \"si-a" out))
      (multiple-value-bind (asds found) (version-asds dir '())
        (ok found "from the manifest")
        (ok (= 2 (length asds)))))))

(deftest issue-638-the-setup-form-of-a-fresh-image
  (with-store ()
    (fill-store)
    (unwind-protect
         (let* ((form `(:source-registry (:also-exclude ".qlot")
                                         ,@(preferred-install-trees (systems-root))
                                         (:tree ,(namestring (systems-root)))
                                         :ignore-inherited-configuration))
                (full (let ((*index-registry* nil))
                        (initialize-registry form)
                        (first (answers))))
                (text (progn (initialize-registry form) (registry-setup-form form))))
           (flet ((run ()
                    (asdf:clear-source-registry)
                    (eval (read-from-string text))
                    (first (answers))))
             (ok (equal full (first (answers))) "this image")
             (ok (equal full (run)) "the fresh image")
             (ok (equal form asdf/source-registry:*source-registry-parameter*)
                 "which keeps the registry itself, not the index")
             (uiop:delete-directory-tree
              (uiop:xdg-cache-home "common-lisp/") :validate t)
             (ok (equal full (run)) "without the index it scans")))
      (remove-directory-link "si-linked"))))

(deftest issue-638-the-client-tree-is-indexed-once-it-is-settled
  (with-store ()
    (let ((tree (merge-pathnames "client/" (uiop:pathname-parent-directory-pathname
                                            (systems-root)))))
      (flet ((put (file)
               (let ((path (merge-pathnames file tree)))
                 (ensure-directories-exist path)
                 (with-open-file (out path :direction :output)
                   (write-string (system-text (pathname-name path)) out))))
             (found (name)
               (initialize-registry `(:source-registry (:tree ,(namestring tree))
                                      :ignore-inherited-configuration))
               (file-of name)))
        (setf (uiop:getenv "CL_REPOSITORY_DEST") (uiop:native-namestring tree))
        (put "si-dep-1.0/si-dep.asd")
        (ok (found "si-dep"))
        (ok (not (indexed-p)) "an install under way is scanned")
        (put "si-dep-1.0/sub/si-late.asd")
        (ok (found "si-late") "and scanned again")
        (let ((cl-repository-client/store-index::*settled-seconds* -5))
          (ok (found "si-late"))
          (ok (indexed-p) "indexed")
          (ok (found "si-late") "read from the index")
          (sleep 1.1)
          (put "si-dep-1.1/si-newer.asd")
          (ok (found "si-newer") "an upgraded client"))))))

(deftest issue-638-an-operation-asks-once
  (let ((asked 0))
    (flet ((ask (key)
             (multiple-value-list
              (looking-up ('test key) (incf asked) (values nil key)))))
      (ask "a") (ask "a")
      (ok (= 2 asked) "outside an operation nothing is kept")
      (setf asked 0)
      (with-lookups ()
        (ok (equal '(nil "a") (ask "a")))
        (ok (equal '(nil "a") (ask (copy-seq "a"))) "NIL and further values are kept")
        (ok (= 1 asked))
        (ask "b")
        (ok (= 2 asked) "another key")
        (with-lookups () (ask "a"))
        (ok (= 2 asked) "an operation inside it shares the answers")
        (forget-lookups)
        (ask "a")
        (ok (= 3 asked) "after a change")
        (let ((asdf/source-registry:*source-registry* (make-hash-table :test #'equal)))
          (ask "a")
          (ok (= 4 asked) "with a new registry")))
      (with-lookups () (ask "a"))
      (ok (= 5 asked) "the next operation asks again"))))

(deftest issue-638-a-change-in-the-store-is-seen-inside-an-operation
  (with-store ()
    (install "si-a" "1.0" '("si-a.asd"))
    (with-lookups ()
      (ok (= 1 (length (store-listing (systems-root)))))
      (make-directory-link (merge-pathnames "si-linked" (systems-root))
                           (merge-pathnames "si-a/" (systems-root)))
      (unwind-protect
           (ok (= 2 (length (store-listing (systems-root)))) "a link made")
        (remove-directory-link "si-linked"))
      (ok (= 1 (length (store-listing (systems-root)))) "a link removed")
      (install "si-a" "1.1" '("si-a.asd"))
      (configure-asdf-source-registry)
      (ok (search "si-a/1.1/" (file-of "si-a"))))))

(deftest issue-638-a-sync-from-the-lock-walks-the-closure-once
  (with-fake-registry (dir)
    (sync dir)
    (let ((walks 0)
          (walk #'cl-repository-client/project::walk-project-closure))
      (with-stubs ((cl-repository-client/project::walk-project-closure
                    (lambda (&rest args)
                      (incf walks)
                      (apply walk args))))
        (sync dir)
        (ok (= 1 walks))
        (sync dir)
        (ok (= 2 walks) "and the next sync walks it again")))))

#+sbcl
(deftest issue-638-a-started-program-loads-what-only-the-store-holds
  "The lock does not name these packages; the program can load them, also one
   another project installed after the sync."
  (with-fake-registry (dir)
    (install "cl-repo-si-other" "1.0" '("cl-repo-si-other.asd" "t/cl-repo-si-bundled.asd"))
    (sync dir)
    (ok (equal "1.0" (started-version dir "cl-repo-si-other")) "after the sync that wrote the lock")
    (sync dir)
    (ok (equal "1.0" (started-version dir "cl-repo-si-other")) "after a sync from the lock")
    (ok (equal "1.0" (started-version dir "cl-repo-si-bundled")) "in a subfolder")
    (install "cl-repo-si-later" "1.1" '("cl-repo-si-later.asd"))
    (ok (equal "1.1" (started-version dir "cl-repo-si-later"))
        "installed by another project since the sync")
    (sync dir)
    (ok (equal "1.1" (started-version dir "cl-repo-si-later")) "and after the next sync")))
