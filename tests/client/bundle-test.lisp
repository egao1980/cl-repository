(defpackage :cl-repository-client/tests/bundle-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/bundle
                #:cmd-bundle #:bundle-settings #:bundle-executable-name #:bundle-source
                #:bundle-error #:bundle-no-entry-point))
(in-package :cl-repository-client/tests/bundle-test)

(defmacro with-project ((dir asd-text &optional (name "bundle-demo")) &body body)
  "A project directory DIR holding NAME.asd (ASD-TEXT) and src/main.lisp."
  `(let ((,dir (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "cl-repo-bundle-~a/" (random 100000000))
                                 (uiop:temporary-directory)))))
     (ensure-directories-exist (merge-pathnames "src/" ,dir))
     (unwind-protect
          (progn
            (with-open-file (s (merge-pathnames (format nil "~a.asd" ,name) ,dir)
                               :direction :output :if-exists :supersede)
              (write-string ,asd-text s))
            (with-open-file (s (merge-pathnames "src/main.lisp" ,dir)
                               :direction :output :if-exists :supersede)
              (write-string *main* s))
            (asdf:load-asd (merge-pathnames (format nil "~a.asd" ,name) ,dir))
            ,@body)
       (asdf:clear-system ,name)
       (uiop:delete-directory-tree ,dir :validate t :if-does-not-exist :ignore))))

(defparameter *main*
  "(defpackage #:bundle-demo (:use #:cl) (:export #:main))
(in-package #:bundle-demo)
(defun main ()
  (format t \"args:~{ ~a~}~%\" (uiop:command-line-arguments))
  (finish-output)
  (not (member \"fail\" (uiop:command-line-arguments) :test #'string=)))
")

(defparameter *asd*
  "(defsystem \"bundle-demo\"
  :version \"0.1.0\"
  :pathname \"src\"
  :components ((:file \"main\"))
  :build-operation \"program-op\"
  :build-pathname \"bin/demo-tool\"
  :entry-point \"bundle-demo:main\")
")

(deftest settings-from-asdf
  (with-project (dir *asd*)
    (let ((s (bundle-settings "bundle-demo")))
      (ok (equal "bundle-demo:main" (getf s :entry-point)))
      (testing "the :build-pathname file name names the executable"
        (ok (equal "demo-tool" (getf s :name))))
      (ok (null (getf s :compression))))))

(deftest settings-from-cl-repo-properties
  (with-project (dir "(defsystem \"bundle-demo\"
  :pathname \"src\"
  :components ((:file \"main\"))
  :entry-point \"bundle-demo:main\"
  :properties (:cl-repo (:bundle (:name \"other\" :compression t :entry-point \"bundle-demo:other\"))))")
    (let ((s (bundle-settings "bundle-demo")))
      (ok (equal "bundle-demo:other" (getf s :entry-point)))
      (ok (equal "other" (getf s :name)))
      (ok (eq t (getf s :compression))))))

(deftest settings-without-entry-point
  (with-project (dir "(defsystem \"bundle-demo\" :pathname \"src\" :components ((:file \"main\")))")
    (let ((s (bundle-settings "bundle-demo")))
      (ok (null (getf s :entry-point)))
      (ok (equal "bundle-demo" (getf s :name))))
    (ok (signals (cmd-bundle :directory dir :system "bundle-demo" :sync nil
                             :stream (make-broadcast-stream))
                 'bundle-no-entry-point))
    (ok (typep (make-condition 'bundle-no-entry-point :system "x") 'bundle-error))))

(deftest executable-names
  (ok (equal "tool.exe" (bundle-executable-name "tool" t)))
  (ok (equal "tool" (bundle-executable-name "tool" nil))))

#+sbcl
(deftest library-copy-policy
  (ok (bundle-source) "roswell/bundle.lisp ships with the client")
  (load (bundle-source) :verbose nil :print nil)
  (let ((copied-p (find-symbol "COPIED-LIBRARY-P" "CL-REPO-BUNDLE")))
    (uiop:with-temporary-file (:pathname lib :type "so")
      (ok (funcall copied-p (uiop:native-namestring lib))
          "a library under a temporary (install) directory is copied"))
    (ok (not (funcall copied-p "libuv.so.1")) "a bare name is the dynamic linker's")
    (ok (not (funcall copied-p "/usr/lib/libSystem.B.dylib")) "an OS library stays")
    (ok (not (funcall copied-p "/nonexistent/libfoo.so")) "a missing file is not copied")))

#+sbcl
(deftest bundle-runs-from-another-directory
  (with-project (dir *asd*)
    (let* ((exe (cmd-bundle :directory dir :system "bundle-demo" :sync nil
                            :stream (make-broadcast-stream)))
           (moved-dir (merge-pathnames "moved/" dir))
           (moved (merge-pathnames (file-namestring exe) moved-dir)))
      (ok (probe-file exe))
      (ok (equal (merge-pathnames "dist/demo-tool/" dir)
                 (uiop:pathname-directory-pathname exe)))
      (ensure-directories-exist moved)
      (rename-file exe moved)
      (multiple-value-bind (out err code)
          (uiop:run-program (list (uiop:native-namestring moved) "one" "two")
                            :output :string :error-output :string :ignore-error-status t)
        (ok (eql 0 code) err)
        (ok (search "args: one two" out) out))
      (testing "the entry point's false result exits 1"
        (ok (eql 1 (nth-value 2 (uiop:run-program (list (uiop:native-namestring moved) "fail")
                                                  :output nil :error-output nil
                                                  :ignore-error-status t))))))))
