(defpackage :cl-repository-packager/tests/source-adapter-test
  (:use :cl :rove)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-oci/annotations #:+ann-source+ #:+ann-revision+ #:+ann-version+)
  (:import-from :cl-oci/descriptor #:descriptor-annotations)
  (:import-from :cl-repository-packager/source-adapter
                #:github-repo-reference-p #:normalize-github-repo #:build-package-from-source)
  (:import-from :cl-repository-packager/build-matrix
                #:package-spec #:package-spec-name #:package-spec-version
                #:build-package #:build-result-manifests)
  (:import-from :cl-repository-packager/manifest-builder
                #:built-manifest #:built-manifest-descriptor))
(in-package :cl-repository-packager/tests/source-adapter-test)

(deftest github-reference-normalization
  (ok (github-repo-reference-p "owner/repo"))
  (ok (string= (normalize-github-repo "owner/repo") "owner/repo"))
  (ok (string= (normalize-github-repo "https://github.com/owner/repo")
               "owner/repo"))
  (ok (string= (normalize-github-repo "https://github.com/owner/repo.git")
               "owner/repo"))
  (ok (signals (normalize-github-repo "not-a-repo") 'error)))

(defun make-temp-source-dir ()
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-source-adapter-test-~a/" (get-universal-time))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (with-open-file (stream (merge-pathnames "x.lisp" dir)
                            :direction :output
                            :if-exists :supersede)
      (format stream "(in-package :cl-user)~%"))
    dir))

(defun write-test-system (dir system-name &key (version "0.1.0"))
  (with-open-file (stream (merge-pathnames (format nil "~a.asd" system-name) dir)
                          :direction :output
                          :if-exists :supersede)
    (format stream "(defsystem \"~a\" :version \"~a\" :components ((:file \"~a\")))~%"
            system-name version system-name))
  (with-open-file (stream (merge-pathnames (format nil "~a.lisp" system-name) dir)
                          :direction :output
                          :if-exists :supersede)
    (format stream "(defpackage :~a (:use :cl))~%" system-name)))

(deftest build-package-includes-provenance-annotations
  (let ((source-dir (make-temp-source-dir)))
    (unwind-protect
         (let* ((spec (make-instance 'package-spec
                                     :name "prov-test"
                                     :version "1.0.0"
                                     :source-dir source-dir
                                     :source-url "https://github.com/example/prov-test"
                                     :revision "abc123"))
                (result (build-package spec))
                (manifest (first (build-result-manifests result)))
                (ann (descriptor-annotations
                      (built-manifest-descriptor manifest))))
           (ok (string= (gethash +ann-source+ ann)
                        "https://github.com/example/prov-test"))
           (ok (string= (gethash +ann-revision+ ann) "abc123")))
      (uiop:delete-directory-tree source-dir :validate t :if-does-not-exist :ignore))))

(deftest build-package-from-source-requires-system-when-ambiguous
  (with-asdf-state ()
    (let ((source-dir (make-temp-source-dir)))
      (unwind-protect
           (progn
             (write-test-system source-dir "app-main")
             (write-test-system source-dir "app-extra")
             (ok (signals (build-package-from-source source-dir) 'error))
             (multiple-value-bind (spec result)
                 (build-package-from-source source-dir :system-name "app-main")
               (declare (ignore result))
               (ok (string= (package-spec-name spec) "app-main"))))
        (uiop:delete-directory-tree source-dir :validate t :if-does-not-exist :ignore)))))

(deftest build-package-from-source-version-override
  "`:version` must land on the spec before build-package so annotations
   (and thus the tarball prefix) match the forced OCI tag — cl-stack#174."
  (with-asdf-state ()
    (let ((source-dir (make-temp-source-dir)))
      (unwind-protect
           (progn
             (write-test-system source-dir "ver-lag" :version "0.1.6")
             (multiple-value-bind (spec result)
                 (build-package-from-source source-dir
                                            :system-name "ver-lag"
                                            :version "0.1.7")
               (ok (string= (package-spec-version spec) "0.1.7"))
               (let* ((manifest (first (build-result-manifests result)))
                      (ann (descriptor-annotations
                            (built-manifest-descriptor manifest))))
                 (ok (string= (gethash +ann-version+ ann) "0.1.7")))))
        (uiop:delete-directory-tree source-dir :validate t :if-does-not-exist :ignore)))))

(deftest issue-581-a-clone-with-read-only-files-is-deleted
  "cl-repository#581: git's read-only objects stopped the cleanup on Windows,
   and the error ended a command whose work was done."
  (let* ((root (make-temp-source-dir))
         (object (merge-pathnames "source/.git/objects/15/09b2fc" root)))
    (ensure-directories-exist object)
    (with-open-file (out object :direction :output) (write-string "x" out))
    (uiop:run-program (if (uiop:os-windows-p)
                          (list "attrib" "+R" (uiop:native-namestring object))
                          (list "chmod" "444" (uiop:native-namestring object))))
    (cl-repository-packager/source-adapter::remove-source-root root)
    (ok (not (uiop:directory-exists-p root)) "the tree is gone")
    (ok (null (cl-repository-packager/source-adapter::remove-source-root root))
        "nothing to delete")))

(deftest issue-581-a-failed-cleanup-is-a-warning
  (if (uiop:os-windows-p)
      (skip "needs POSIX directory modes")
      (let* ((root (make-temp-source-dir))
             (locked (merge-pathnames "source/locked/" root))
             (warned nil))
        (flet ((mode (mode)
                 (uiop:run-program (list "chmod" mode (uiop:native-namestring locked)))))
          (ensure-directories-exist locked)
          (with-open-file (out (merge-pathnames "file" locked) :direction :output)
            (write-string "x" out))
          (mode "555")
          (unwind-protect
               (if (zerop (parse-integer (uiop:run-program '("id" "-u") :output '(:string :stripped t))))
                   (skip "root deletes from a read-only directory")
                   (progn
                     (handler-bind ((warning (lambda (w)
                                               (setf warned (princ-to-string w))
                                               (muffle-warning w))))
                       (cl-repository-packager/source-adapter::remove-source-root root))
                     (ok (search "could not delete the temporary clone" warned) warned)))
            (mode "755")
            (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))))
