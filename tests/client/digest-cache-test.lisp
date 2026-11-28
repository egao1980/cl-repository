(defpackage :cl-repository-client/tests/digest-cache-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/digest-cache
                #:*installed-digests* #:digest-already-installed-p
                #:record-installed-digest))
(in-package :cl-repository-client/tests/digest-cache-test)

(defmacro with-scratch-cache (() &body body)
  "BODY with an empty digest cache whose file lives in a temporary systems
   root: RECORD-INSTALLED-DIGEST saves the cache, and these tests overwrote
   the user's own ~/.local/share/cl-repository/systems/.digest-cache.sexp with
   their sha256:aaa entries. With the real digests gone, cl-repo.lock asked
   the registry for cl+ssl's tag latest and recorded the system-name anchor
   (#216)."
  (let ((root (gensym "ROOT")))
    `(let* ((,root (uiop:ensure-directory-pathname
                    (format nil "~a/cl-repo-digests-~36r/" (uiop:temporary-directory)
                            (random (expt 36 6) (make-random-state t)))))
            (cl-repository-client/installer::*systems-root* ,root)
            (*installed-digests* (make-hash-table :test 'equal)))
       (ensure-directories-exist ,root)
       (unwind-protect (progn ,@body)
         (uiop:delete-directory-tree ,root :validate t :if-does-not-exist :ignore)))))

(deftest test-digest-cache-basic
  (with-scratch-cache ()
    (ok (null (digest-already-installed-p "sha256:abc123")))
    (record-installed-digest "sha256:abc123" #P"/tmp/test/")
    (ok (string= (digest-already-installed-p "sha256:abc123") "/tmp/test/"))
    (ok (null (digest-already-installed-p "sha256:other")))))

(deftest test-digest-cache-multiple
  (let ((real (cl-repository-client/digest-cache::cache-file-path)))
    (with-scratch-cache ()
      (record-installed-digest "sha256:aaa" #P"/path/a/")
      (record-installed-digest "sha256:bbb" #P"/path/b/")
      (ok (string= (digest-already-installed-p "sha256:aaa") "/path/a/"))
      (ok (string= (digest-already-installed-p "sha256:bbb") "/path/b/"))
      (ok (not (equal (namestring real)
                      (namestring (cl-repository-client/digest-cache::cache-file-path))))
          "the cache is saved under the scratch root, not the user's"))))
