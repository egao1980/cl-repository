(defpackage :cl-repository-client/tests/integrity-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/integrity
                #:record-file-manifest #:verify-installed-system
                #:verification-result-status #:verification-result-modified-files
                #:verification-result-added-files #:verification-result-removed-files))
(in-package :cl-repository-client/tests/integrity-test)

(defun make-temp-dir ()
  "Create a unique temp directory for testing."
  (let ((path (merge-pathnames
               (format nil "cl-repo-test-~a/" (get-universal-time))
               (uiop:temporary-directory))))
    (ensure-directories-exist (merge-pathnames "x" path))
    path))

(defun write-test-file (dir name content)
  (let ((path (merge-pathnames name dir)))
    (ensure-directories-exist path)
    (with-open-file (s path :direction :output :if-exists :supersede)
      (write-string content s))
    path))

(defun cleanup-dir (dir)
  (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))

(deftest issue-630-directories-come-by-name
  "`cl-repo list` and `verify` print packages and versions in one order on
   every Lisp."
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (dolist (name '("b" "c" "a" "0.20.0" "0.14.0"))
             (ensure-directories-exist (merge-pathnames (format nil "s/~a/x" name) dir)))
           (ok (equal '("0.14.0" "0.20.0" "a" "b" "c")
                      (mapcar (lambda (d) (car (last (pathname-directory d))))
                              (cl-repository-client/atomic-file:sorted-subdirectories
                               (merge-pathnames "s/" dir))))))
      (cleanup-dir dir))))

(deftest test-record-and-verify-ok
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-test-file dir "hello.lisp" "(defun hello () :hello)")
           (write-test-file dir "sub/deep.lisp" "(defun deep () :deep)")
           (let ((entries (record-file-manifest dir)))
             (ok (= 2 (length entries)))
             (ok (assoc "hello.lisp" entries :test #'string=))
             (ok (assoc "sub/deep.lisp" entries :test #'string=)))
           (let ((result (verify-installed-system dir :name "test" :version "1.0")))
             (ok (eq :ok (verification-result-status result)))
             (ok (null (verification-result-modified-files result)))
             (ok (null (verification-result-added-files result)))
             (ok (null (verification-result-removed-files result)))))
      (cleanup-dir dir))))

(deftest test-verify-modified-file
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-test-file dir "code.lisp" "(original)")
           (record-file-manifest dir)
           ;; Modify file
           (write-test-file dir "code.lisp" "(modified)")
           (let ((result (verify-installed-system dir :name "test" :version "1.0")))
             (ok (eq :modified (verification-result-status result)))
             (ok (equal '("code.lisp") (verification-result-modified-files result)))
             (ok (null (verification-result-added-files result)))
             (ok (null (verification-result-removed-files result)))))
      (cleanup-dir dir))))

(deftest test-verify-added-file
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-test-file dir "original.lisp" "(original)")
           (record-file-manifest dir)
           ;; Add new file
           (write-test-file dir "extra.lisp" "(extra)")
           (let ((result (verify-installed-system dir :name "test" :version "1.0")))
             (ok (eq :modified (verification-result-status result)))
             (ok (null (verification-result-modified-files result)))
             (ok (equal '("extra.lisp") (verification-result-added-files result)))
             (ok (null (verification-result-removed-files result)))))
      (cleanup-dir dir))))

(deftest test-verify-removed-file
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-test-file dir "keep.lisp" "(keep)")
           (write-test-file dir "gone.lisp" "(gone)")
           (record-file-manifest dir)
           ;; Remove file
           (delete-file (merge-pathnames "gone.lisp" dir))
           (let ((result (verify-installed-system dir :name "test" :version "1.0")))
             (ok (eq :modified (verification-result-status result)))
             (ok (null (verification-result-modified-files result)))
             (ok (null (verification-result-added-files result)))
             (ok (equal '("gone.lisp") (verification-result-removed-files result)))))
      (cleanup-dir dir))))

(deftest test-verify-no-manifest
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-test-file dir "file.lisp" "(test)")
           (let ((result (verify-installed-system dir :name "test" :version "1.0")))
             (ok (eq :no-manifest (verification-result-status result)))))
      (cleanup-dir dir))))

(deftest test-manifest-excludes-itself
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-test-file dir "code.lisp" "(code)")
           (let ((entries (record-file-manifest dir)))
             (ok (= 1 (length entries)))
             (ok (null (assoc ".cl-repo-manifest.sexp" entries :test #'string=)))))
      (cleanup-dir dir))))

(deftest issue-579-a-known-digest-is-recorded-without-reading-the-file
  "cl-repository#579: an install knows the digest of each file it has just
   written. RECORD-FILE-MANIFEST takes it and reads only the other files."
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-test-file dir "a.txt" "alpha")
           (write-test-file dir "b.txt" "beta")
           (let* ((read (record-file-manifest dir))
                  (known (record-file-manifest
                          dir :known-digest (lambda (path)
                                              (and (equal "a" (pathname-name path))
                                                   "sha256:known")))))
             (ok (equal "sha256:known" (cdr (assoc "a.txt" known :test #'string=)))
                 "the caller's digest")
             (ok (equal (cdr (assoc "b.txt" read :test #'string=))
                        (cdr (assoc "b.txt" known :test #'string=)))
                 "the rest is read")))
      (cleanup-dir dir))))

(deftest installed-source-registry-cache
  (let* ((dir (make-temp-dir))
         (cache (merge-pathnames ".cl-source-registry.cache" dir)))
    (unwind-protect
         (cl-repository-test-support:with-asdf-state ()
           (write-test-file dir "package.asd" "(asdf:defsystem \"package\")")
           (write-test-file dir "backends/late-157.asd" "(asdf:defsystem \"late-157\")")
           (write-test-file dir ".qlot/hidden.asd" "")
           (write-test-file dir ".cl-repository/client.asd" "")
           (write-test-file dir "_build/other.asd" "")
           (record-file-manifest dir)
           (ok (probe-file cache) "ASDF can stop recursion at the installed version")
           (when (probe-file cache)
             (ok (equal '(:source-registry-cache "backends/late-157.asd" "package.asd")
                        (uiop:read-file-form cache))))
           (ok (eq :ok (verification-result-status (verify-installed-system dir))))
           (write-test-file dir "extra/overlay-157.asd" "(asdf:defsystem \"overlay-157\")")
           (record-file-manifest dir)
           (write-test-file dir "after-install-157.asd" "(asdf:defsystem \"after-install-157\")")
           (asdf:initialize-source-registry
            (list :source-registry (list :tree dir) :ignore-inherited-configuration))
           (ok (asdf:find-system "late-157" nil) "runtime-only dependency remains visible")
           (ok (asdf:find-system "overlay-157" nil) "an overlay updates the index")
           (ng (asdf:find-system "after-install-157" nil) "registration did not recurse past the cache"))
      (dolist (name '("after-install-157" "overlay-157" "late-157"))
        (asdf:clear-system name))
      (cleanup-dir dir))))
