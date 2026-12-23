(defpackage :cl-repository-client/tests/qlot-integration-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/qlot-integration
                #:parse-qlot-line #:read-qlfile #:read-qlfile-lock #:build-qlot-sync-plan
                #:qlot-entry-kind #:qlot-entry-name #:qlot-entry-ref #:qlot-entry-snapshot
                #:read-qlfile-with-path #:read-qlfile-lock-with-path
                #:locked-qlfile-entries)
  (:import-from :cl-repository-client/commands #:cmd-sync-qlot)
  (:import-from :cl-repository-client/version-utils #:select-preferred-version))
(in-package :cl-repository-client/tests/qlot-integration-test)

(deftest parse-qlot-line-basic-cases
  (ok (null (parse-qlot-line "QL :ALL :LATEST # default distribution")))
  (ok (null (parse-qlot-line "ql :all")))
  (ok (signals (parse-qlot-line "ql :all 2021-10-20")))
  (let ((ql (parse-qlot-line "ql alexandria")))
    (ok (eq (qlot-entry-kind ql) :ql))
    (ok (string= (qlot-entry-name ql) "alexandria"))
    (ok (null (qlot-entry-ref ql))))
  (let ((gh (parse-qlot-line "github fukamachi/sxql v0.1.0")))
    (ok (eq (qlot-entry-kind gh) :github))
    (ok (string= (qlot-entry-name gh) "fukamachi/sxql"))
    (ok (string= (qlot-entry-ref gh) "v0.1.0")))
  (let ((dist (parse-qlot-line "dist ultralisp https://dist.ultralisp.org/")))
    (ok (eq (qlot-entry-kind dist) :dist))
    (ok (string= (qlot-entry-name dist) "ultralisp"))
    (ok (string= (qlot-entry-ref dist) "https://dist.ultralisp.org/")))
  (let ((http (parse-qlot-line "http https://example.com/foo.tgz")))
    (ok (eq (qlot-entry-kind http) :http))
    (ok (string= (qlot-entry-ref http) "https://example.com/foo.tgz")))
  (let ((local (parse-qlot-line "local ../foo")))
    (ok (eq (qlot-entry-kind local) :local))
    (ok (string= (qlot-entry-name local) "../foo"))
    (ok (string= (qlot-entry-ref local) "../foo")))
  (testing "#304: qlot's `local <name> <path>` keeps the path"
    (let ((local (parse-qlot-line "local foo ../foo")))
      (ok (eq (qlot-entry-kind local) :local))
      (ok (string= (qlot-entry-name local) "foo"))
      (ok (string= (qlot-entry-ref local) "../foo"))))
  (ok (null (parse-qlot-line "   # comment only"))))

(deftest read-qlfile-and-sync-dispatch
  (let* ((path (merge-pathnames (format nil "cl-repo-qlfile-test-~a.txt" (get-universal-time))
                                (uiop:temporary-directory)))
         (installed nil)
         (source-entries nil))
    (unwind-protect
         (progn
           (with-open-file (stream path :direction :output :if-exists :supersede)
             (format stream "ql :all :latest~%ql alexandria~%")
             (format stream "github fukamachi/sxql main~%"))
           (let ((entries (read-qlfile path)))
             (ok (= (length entries) 2)))
           (let ((orig (symbol-function 'cl-repository-client/commands::cmd-install)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'cl-repository-client/commands::cmd-install)
                          (lambda (reference &key registry-url namespace)
                            (declare (ignore registry-url namespace))
                            (push reference installed)))
                    (cmd-sync-qlot
                     :qlfile-path path
                     :source-handler (lambda (entry) (push entry source-entries))))
               (setf (symbol-function 'cl-repository-client/commands::cmd-install) orig)))
           (ok (equal installed '("alexandria")))
           (ok (= (length source-entries) 1))
           (ok (eq (qlot-entry-kind (first source-entries)) :github)))
      (when (probe-file path)
        (delete-file path)))))

(deftest read-qlfile-lock-and-plan-ordering
  (let* ((path (merge-pathnames (format nil "cl-repo-qlfile-lock-test-~a.txt" (get-universal-time))
                                (uiop:temporary-directory))))
    (unwind-protect
         (progn
           (with-open-file (stream path :direction :output :if-exists :supersede)
             (format stream "github fukamachi/sxql abcdef~%")
             (format stream "ql alexandria 1.0.1~%")
             (format stream "ql alexandria~%")
             (format stream "git https://github.com/edicl/cl-ppcre.git 7f00~%"))
           (let* ((entries (read-qlfile-lock path))
                  (plan (build-qlot-sync-plan entries)))
             (ok (= (length entries) 4))
             (ok (= (length plan) 3))
             (ok (eq (qlot-entry-kind (first plan)) :ql))
             (ok (string= (qlot-entry-name (first plan)) "alexandria"))
             (ok (eq (qlot-entry-kind (second plan)) :github))
             (ok (eq (qlot-entry-kind (third plan)) :git))))
      (when (probe-file path)
        (delete-file path)))))

(deftest qlot-sexp-lock-reads-dist-ql-and-github
  (let ((path (merge-pathnames (format nil "cl-repo-sexp-lock-~a" (get-universal-time))
                               (uiop:temporary-directory))))
    (unwind-protect
         (progn
           (with-open-file (out path :direction :output :if-exists :supersede)
             (format out "(\"quicklisp\" .~%")
             (format out " (:class qlot/source/dist:source-dist~%")
             (format out "  :initargs (:distribution \"https://beta.quicklisp.org/dist/quicklisp.txt\")~%")
             (format out "  :version \"2026-01-01\"))~%")
             (format out "(\"alexandria\" .~%")
             (format out " (:class qlot/source/ql:source-ql~%")
             (format out "  :initargs (:%version :latest)~%")
             (format out "  :version \"ql-2026-01-01\"))~%")
             (format out "(\"demo\" .~%")
             (format out " (:class qlot/source/github:source-github~%")
             (format out "  :initargs (:repos \"egao1980/demo\" :ref nil)~%")
             (format out "  :version \"github-abc123\"))~%"))
           (let ((entries (read-qlfile-lock path)))
             (ok (= (length entries) 3))
             (ok (eq (qlot-entry-kind (first entries)) :dist))
             (ok (eq (qlot-entry-kind (second entries)) :ql))
             (ok (string= (qlot-entry-name (second entries)) "alexandria"))
             (ok (eq (qlot-entry-kind (third entries)) :github))
             (ok (string= (qlot-entry-name (third entries)) "egao1980/demo"))
             (ok (string= (qlot-entry-ref (third entries)) "abc123"))
             ;; the qlfile asked for no ref: abc123 is only qlot's snapshot
             (ok (qlot-entry-snapshot (third entries)))))
      (when (probe-file path) (delete-file path)))))

(deftest qlfile-path-inference-from-parent-directory
  (let* ((root (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "cl-repo-qlot-infer-~a/" (get-universal-time))
                                 (uiop:temporary-directory))))
         (nested (merge-pathnames "a/b/" root)))
    (unwind-protect
         (progn
           (ensure-directories-exist nested)
           (with-open-file (stream (merge-pathnames "qlfile" root)
                                   :direction :output :if-exists :supersede)
             (format stream "ql alexandria~%"))
           (with-open-file (stream (merge-pathnames "qlfile.lock" root)
                                   :direction :output :if-exists :supersede)
             (format stream "ql alexandria 1.0.1~%"))
           (uiop:with-current-directory (nested)
             (let ((entries (read-qlfile)))
               (ok (= (length entries) 1))
               (ok (string= (qlot-entry-name (first entries)) "alexandria")))
             (multiple-value-bind (entries resolved-path)
                 (read-qlfile-with-path)
               (ok (= (length entries) 1))
               (ok (search "/qlfile" (namestring resolved-path))))
             (let ((lock-entries (read-qlfile-lock)))
               (ok (= (length lock-entries) 1))
               (ok (string= (qlot-entry-ref (first lock-entries)) "1.0.1")))
             (multiple-value-bind (lock-entries resolved-lock-path)
                 (read-qlfile-lock-with-path)
               (ok (= (length lock-entries) 1))
               (ok (search "/qlfile.lock" (namestring resolved-lock-path))))))
      (when (probe-file root)
        (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore)))))

(deftest cmd-sync-qlot-uses-lock-entries-when-requested
  (let* ((qlfile-path (merge-pathnames (format nil "cl-repo-qlfile-~a.txt" (get-universal-time))
                                       (uiop:temporary-directory)))
         (lock-path (merge-pathnames (format nil "cl-repo-qlfile-lock-~a.txt" (get-universal-time))
                                     (uiop:temporary-directory)))
         (installed nil))
    (unwind-protect
         (progn
           (with-open-file (stream qlfile-path :direction :output :if-exists :supersede)
             (format stream "ql split-sequence~%"))
           (with-open-file (stream lock-path :direction :output :if-exists :supersede)
             (format stream "ql alexandria 1.0.1~%"))
           (let ((orig (symbol-function 'cl-repository-client/commands::cmd-install)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'cl-repository-client/commands::cmd-install)
                          (lambda (reference &key registry-url namespace)
                            (declare (ignore registry-url namespace))
                            (push reference installed)))
                    (cmd-sync-qlot :qlfile-path qlfile-path
                                   :qlfile-lock-path lock-path
                                   :use-lock t))
               (setf (symbol-function 'cl-repository-client/commands::cmd-install) orig)))
           (ok (equal installed '("alexandria:1.0.1"))))
      (when (probe-file qlfile-path)
        (delete-file qlfile-path))
      (when (probe-file lock-path)
        (delete-file lock-path)))))

(deftest version-selection-prefers-numeric-order
  (ok (string= (select-preferred-version '("v1.0.0" "v1.2.0" "v1.10.0")) "v1.10.0"))
  (ok (string= (select-preferred-version '("20240101" "20231231" "20250202")) "20250202")))

(deftest locked-qlfile-entries-follow-the-qlfile
  ;; cl-repository's own qlfile.lock kept `archive` after the qlfile dropped
  ;; it, and lacked entries the qlfile gained: a fresh sync wanted archive.
  (let ((path (merge-pathnames (format nil "cl-repo-stale-lock-~a" (get-universal-time))
                               (uiop:temporary-directory))))
    (unwind-protect
         (progn
           (with-open-file (out path :direction :output :if-exists :supersede)
             (format out "(\"quicklisp\" .~%")
             (format out " (:class qlot/source/dist:source-dist~%")
             (format out "  :initargs (:distribution \"https://beta.quicklisp.org/dist/quicklisp.txt\")~%")
             (format out "  :version \"2026-01-01\"))~%")
             (format out "(\"archive\" .~%")
             (format out " (:class qlot/source/ql:source-ql~%")
             (format out "  :initargs (:%version :latest)~%")
             (format out "  :version \"ql-2016-03-18\"))~%")
             (format out "(\"yason\" .~%")
             (format out " (:class qlot/source/ql:source-ql~%")
             (format out "  :initargs (:%version :latest)~%")
             (format out "  :version \"ql-2026-01-01\"))~%")
             (format out "(\"chipz\" .~%")
             (format out " (:class qlot/source/github:source-github~%")
             (format out "  :initargs (:repos \"egao1980/chipz\" :ref nil)~%")
             (format out "  :version \"github-abc123\"))~%"))
           (let* ((qlfile (list (parse-qlot-line "ql yason")
                                (parse-qlot-line "github egao1980/chipz")
                                (parse-qlot-line "github egao1980/mime-protocol")))
                  (entries (locked-qlfile-entries qlfile (read-qlfile-lock path))))
             (ok (equal (mapcar #'qlot-entry-kind entries) '(:dist :ql :github :github)))
             (ok (equal (mapcar #'qlot-entry-name entries)
                        '("https://beta.quicklisp.org/dist/quicklisp.txt" "yason"
                          "egao1980/chipz" "egao1980/mime-protocol"))
                 "archive, only in the lock, is dropped; mime-protocol, only in the qlfile, kept")
             (ok (string= (qlot-entry-ref (third entries)) "abc123")
                 "chipz keeps the commit the lock pinned")
             (ok (null (qlot-entry-ref (fourth entries))))))
      (when (probe-file path) (delete-file path)))))
