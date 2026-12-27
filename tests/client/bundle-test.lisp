(defpackage :cl-repository-client/tests/bundle-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/bundle
                #:cmd-bundle #:bundle-settings #:bundle-executable-name #:bundle-source
                #:bundle-error #:bundle-no-entry-point #:bundle-unsupported))
(in-package :cl-repository-client/tests/bundle-test)

(defmacro with-project ((dir asd-text &optional (name "bundle-demo")) &body body)
  "A project directory DIR holding NAME.asd (ASD-TEXT) and src/main.lisp."
  `(with-asdf-state ()
     (with-fixture (,dir scratch-directory)
       (ensure-directories-exist (merge-pathnames "src/" ,dir))
       (with-open-file (s (merge-pathnames (format nil "~a.asd" ,name) ,dir)
                          :direction :output :if-exists :supersede)
         (write-string ,asd-text s))
       (with-open-file (s (merge-pathnames "src/main.lisp" ,dir)
                          :direction :output :if-exists :supersede)
         (write-string *main* s))
       (asdf:load-asd (merge-pathnames (format nil "~a.asd" ,name) ,dir))
       ,@body)))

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
                 #+sbcl 'bundle-no-entry-point
                 #-sbcl 'bundle-unsupported))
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
      ;; The whole dist/<name>/: lib/ holds what the runtime links from
      ;; outside the OS, if anything (Homebrew SBCL's zstd, #353).
      (rename-file (uiop:pathname-directory-pathname exe) moved-dir)
      (multiple-value-bind (out err code)
          (uiop:run-program (list (uiop:native-namestring moved) "one" "two")
                            :output :string :error-output :string :ignore-error-status t)
        (ok (eql 0 code) err)
        (ok (search "args: one two" out) out))
      (testing "the entry point's false result exits 1"
        (ok (eql 1 (nth-value 2 (uiop:run-program (list (uiop:native-namestring moved) "fail")
                                                  :output nil :error-output nil
                                                  :ignore-error-status t))))))))

;;; cl-repository#351, #350, #352, #353

#+sbcl
(defun bundle-fn (name)
  (load (bundle-source) :verbose nil :print nil)
  (fdefinition (find-symbol name "CL-REPO-BUNDLE")))

#+sbcl
(deftest reopen-order-is-sbcls
  (testing "the executable opens libraries in the order SBCL reopens them (#351)"
    (let ((libs (cond ((uiop:os-macosx-p) '("/usr/lib/libz.1.dylib" "/usr/lib/libc++.1.dylib"))
                      ((uiop:os-windows-p) '("ws2_32.dll" "crypt32.dll"))
                      (t '("libz.so.1" "libm.so.6"))))
          (order (bundle-fn "REOPEN-ORDER")))
      (dolist (lib libs) (sb-alien:load-shared-object lib :dont-save t))
      (let* ((names (funcall order))
             (positions (mapcar (lambda (lib) (position lib names :test #'equal)) libs)))
        (ok (every #'integerp positions) (format nil "~s in ~s" libs names))
        (ok (and (every #'integerp positions) (< (first positions) (second positions)))
            "the library opened first is reopened first")
        (ok (equal names (mapcar #'sb-alien::shared-object-namestring sb-alien::*shared-objects*)))))))

#+sbcl
(deftest dependency-parsers
  (let ((otool (bundle-fn "PARSE-OTOOL-DEPENDENCIES"))
        (ldd (bundle-fn "PARSE-LDD-DEPENDENCIES"))
        (first (bundle-fn "DEPENDENCIES-FIRST")))
    (ok (equal '("@loader_path/libssl.3.dylib" "@loader_path/libcrypto.3.dylib" "/usr/lib/libSystem.B.dylib")
               (funcall otool (format nil "/x/libssl.3.dylib:~%	@loader_path/libssl.3.dylib (compatibility version 3.0.0, current version 3.0.0)~%	@loader_path/libcrypto.3.dylib (compatibility version 3.0.0, current version 3.0.0)~%	/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1359.40.3)~%"))))
    (ok (equal '(("libcrypto.so.3" . "/store/native/libcrypto.so.3") ("libc.so.6" . "/lib/x86_64-linux-gnu/libc.so.6"))
               (funcall ldd (format nil "	linux-vdso.so.1 (0x00007ffd)~%	libcrypto.so.3 => /store/native/libcrypto.so.3 (0x00007f1)~%	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f2)~%	libgone.so.1 => not found~%	/lib64/ld-linux-x86-64.so.2 (0x00007f3)~%"))))
    (testing "a library's dependencies open before it, the rest keep their order"
      (ok (equal '("libz.so.1" "libcrypto.so.3" "libssl.so.3" "libextra.so" "libsnappy.so")
                 (funcall first '("libz.so.1" "libssl.so.3" "libcrypto.so.3" "libsnappy.so")
                          (lambda (n) (cond ((equal n "libssl.so.3") '("libcrypto.so.3"))
                                            ((equal n "libsnappy.so") '("libextra.so"))))))))))

#+sbcl
(deftest issue-580-licences-travel-with-the-copied-libraries
  (let ((bundle-licences (bundle-fn "BUNDLE-LICENCES"))
        (copied (find-symbol "*COPIED*" "CL-REPO-BUNDLE")))
    (with-asdf-state ()
      (with-project (dir *asd*)
        (let ((dir (truename dir))
              (out (merge-pathnames "out/licenses/" dir)))
          (flet ((put (name)
                   (let ((file (merge-pathnames name dir)))
                     (ensure-directories-exist file)
                     (with-open-file (s file :direction :output :if-exists :supersede)
                       (write-string name s))
                     (uiop:native-namestring file))))
            (dolist (name '("NOTICE" "LICENSE.txt" "LICENSES/deep/FREETYPE" "notes.txt"
                            "brew/Cellar/zed/1.0/COPYING"))
              (put name))
            (let ((native (put "native/libdemo.dylib"))
                  (keg (put "brew/Cellar/zed/1.0/lib/libzed.dylib"))
                  (bare (put "brew/Cellar/bare/2/lib/libbare.dylib")))
              (testing "a Homebrew keg, and a library without a licence file"
                (progv (list copied) (list (list (cons bare "libbare.dylib") (cons keg "libzed.dylib")))
                  (multiple-value-bind (owners without) (funcall bundle-licences out)
                    (ok (equal '("zed") owners))
                    (ok (equal '("libbare.dylib") without))
                    (ok (probe-file (merge-pathnames "zed/COPYING" out))))))
              (testing "the system the library belongs to"
                (asdf:load-asd (merge-pathnames "bundle-demo.asd" dir))
                (progv (list copied) (list (list (cons native "libdemo.dylib")))
                  (multiple-value-bind (owners without) (funcall bundle-licences out)
                    (ok (equal '("bundle-demo") owners))
                    (ok (null without))))
                (ok (probe-file (merge-pathnames "bundle-demo/NOTICE" out)))
                (ok (probe-file (merge-pathnames "bundle-demo/LICENSE.txt" out)))
                (ok (probe-file (merge-pathnames "bundle-demo/LICENSES/deep/FREETYPE" out)))
                (ng (probe-file (merge-pathnames "bundle-demo/notes.txt" out)))))))))))

#+sbcl
(deftest bundle-error-exits-1
  (with-project (dir (uiop:frob-substrings *asd* '("bundle-demo:main") "bundle-demo::main-or-boom"))
    ;; main signals when its only argument is "boom".
    (with-open-file (s (merge-pathnames "src/main.lisp" dir) :direction :output :if-exists :append)
      (write-string "(defun main-or-boom () (when (equal (uiop:command-line-arguments) '(\"boom\")) (error \"boom from main\")) (main))
" s))
    (let ((exe (cmd-bundle :directory dir :system "bundle-demo" :sync nil
                           :stream (make-broadcast-stream))))
      (multiple-value-bind (out err code)
          (uiop:run-program (list (uiop:native-namestring exe) "boom")
                            :output :string :error-output :string :ignore-error-status t)
        (declare (ignore out))
        (ok (eql 1 code) (format nil "exit ~a: ~a" code err))
        (ok (search "boom from main" err) "the condition is printed")
        (ok (search "Fatal condition" err)))
      #+darwin
      (testing "the executable links nothing outside the OS and the bundle (#353)"
        (let ((deps (funcall (bundle-fn "PARSE-OTOOL-DEPENDENCIES")
                             (uiop:run-program (list "otool" "-L" (uiop:native-namestring exe))
                                               :output :string))))
          (ok (every (lambda (d) (or (uiop:string-prefix-p "/usr/lib/" d)
                                     (uiop:string-prefix-p "/System/" d)
                                     (uiop:string-prefix-p "@executable_path/lib/" d)))
                     deps)
              (format nil "~s" deps))
          (dolist (d deps)
            (when (uiop:string-prefix-p "@executable_path/" d)
              (ok (probe-file (merge-pathnames (subseq d (length "@executable_path/"))
                                               (uiop:pathname-directory-pathname exe)))
                  d)))
          (ok (null (directory (merge-pathnames ".*-runtime" (uiop:pathname-directory-pathname exe))))
              "no patched runtime left behind"))))))
