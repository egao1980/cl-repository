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
  :properties (:cl-repo (:bundle (:name \"other\" :compression t :entry-point \"bundle-demo:other\"
                                  :gui t :log-file \"other.log\"))))")
    (let ((s (bundle-settings "bundle-demo")))
      (ok (equal "bundle-demo:other" (getf s :entry-point)))
      (ok (equal "other" (getf s :name)))
      (ok (eq t (getf s :compression)))
      (ok (eq t (getf s :gui)))
      (ok (equal "other.log" (getf s :log-file))))))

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
    (let* ((printed (make-string-output-stream))
           (exe (cmd-bundle :directory dir :system "bundle-demo" :sync nil :stream printed))
           (out-dir (uiop:pathname-directory-pathname exe))
           (moved-dir (merge-pathnames "moved/" dir))
           (moved (merge-pathnames (file-namestring exe) moved-dir)))
      (ok (probe-file exe))
      (ok (equal (merge-pathnames "dist/demo-tool/" dir) out-dir))
      (testing "the last line printed is the bundle's directory"
        (let ((lines (uiop:split-string (string-right-trim '(#\Newline) (get-output-stream-string printed))
                                        :separator '(#\Newline))))
          (ok (equal (uiop:native-namestring out-dir) (car (last lines))))))
      (testing "bundle.sexp says what is in it"
        (let ((manifest (uiop:with-safe-io-syntax ()
                          (uiop:read-file-form (merge-pathnames "bundle.sexp" out-dir)))))
          (ok (eql 1 (getf manifest :bundle-format)))
          (ok (equal "demo-tool" (getf manifest :name)))
          (ok (equal "bundle-demo" (getf manifest :system)))
          (ok (equal "0.1.0" (getf manifest :version)))
          (ok (equal (file-namestring exe) (getf manifest :executable)))
          (ok (eq :console (getf manifest :application-type)))
          (ok (equal (list :type "SBCL" :version (lisp-implementation-version))
                     (getf manifest :lisp)))
          (ok (stringp (getf manifest :os)))
          (ok (stringp (getf manifest :arch)))
          (ok (null (getf manifest :helpers)))
          (ok (every (lambda (file) (probe-file (merge-pathnames file out-dir)))
                     (append (getf manifest :libraries) (getf manifest :licenses))))))
      ;; The whole dist/<name>/: lib/ holds what the runtime links from
      ;; outside the OS, if anything (Homebrew SBCL's zstd, #353).
      (rename-file out-dir moved-dir)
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

;;; Files beside a copied library, a DLL's DLLs, the GUI subsystem (#350)

#+sbcl
(defun put-file (dir name &optional (content name))
  "Write CONTENT (a string, or octets) to NAME under DIR."
  (let ((file (merge-pathnames name dir))
        (octets (if (stringp content) (map 'vector #'char-code content) content)))
    (ensure-directories-exist file)
    (with-open-file (s file :direction :output :if-exists :supersede
                            :element-type '(unsigned-byte 8))
      (write-sequence octets s))
    file))

#+sbcl
(defun pe-file (imports &optional (subsystem 3))
  "The octets of a PE32+ file with nothing but headers and the import table that names IMPORTS."
  (let ((file (make-array 1024 :element-type '(unsigned-byte 8) :initial-element 0)))
    (labels ((put (at size value)
               (dotimes (i size) (setf (aref file (+ at i)) (ldb (byte 8 (* 8 i)) value))))
             (rva (at) (+ at (- #x1000 512))))
      (put 0 2 #x5a4d)                  ; MZ
      (put #x3c 4 64)
      (put 64 4 #x4550)                 ; PE
      (put (+ 64 6) 2 1)                ; one section
      (put (+ 64 20) 2 240)             ; the optional header's size
      (let* ((optional (+ 64 24)) (section (+ optional 240)) (names 800))
        (put optional 2 #x20b)
        (put (+ optional 68) 2 subsystem)
        (put (+ optional 108) 4 16)
        (put (+ optional 120) 4 (rva 512))
        (put (+ section 8) 4 512)
        (put (+ section 12) 4 #x1000)
        (put (+ section 16) 4 512)
        (put (+ section 20) 4 512)
        (loop for import in imports
              for descriptor from 512 by 20
              do (put (+ descriptor 12) 4 (rva names))
                 (loop for char across import
                       do (put names 1 (char-code char)) (incf names))
                 (incf names))))
    file))

#+sbcl
(deftest issue-350-pe-files
  (with-fixture (dir scratch-directory)
    (let ((imports (bundle-fn "PE-IMPORTS")) (subsystem (bundle-fn "PE-SUBSYSTEM"))
          (file (put-file dir "a.dll" (pe-file '("KERNEL32.dll" "b.dll") 2))))
      (ok (equal '("KERNEL32.dll" "b.dll") (funcall imports file)))
      (ok (eql 2 (funcall subsystem file)))
      (testing "a file that is no PE file, or is cut short"
        (dolist (content (list "" "text" (subseq (pe-file '("b.dll")) 0 100)))
          (let ((file (put-file dir "no.dll" content)))
            (ok (null (funcall imports file)))
            (ok (null (funcall subsystem file))))))
      #+win32
      (testing "the running SBCL"
        (ok (member "KERNEL32.dll" (funcall imports sb-ext:*runtime-pathname*) :test #'string-equal))
        (ok (eql 3 (funcall subsystem sb-ext:*runtime-pathname*)))))))

#+sbcl
(deftest issue-350-the-dlls-a-dll-needs
  (with-fixture (dir scratch-directory)
    (let ((bundle-needed (bundle-fn "BUNDLE-WINDOWS-DEPENDENCIES"))
          (copied (find-symbol "*COPIED*" "CL-REPO-BUNDLE"))
          (out (merge-pathnames "out/" dir))
          (main (put-file dir "native/main.dll"
                          (pe-file '("Needed.dll" "api-ms-win-crt-heap-l1-1-0.dll" "nowhere.dll")))))
      (put-file dir "native/needed.dll" (pe-file '("deeper.dll" "main.dll")))
      (put-file dir "native/deeper.dll" (pe-file '()))
      (put-file dir "native/unrelated.dll" (pe-file '()))
      (progv (list copied) (list (list (cons (uiop:native-namestring (truename main)) "main.dll")))
        (ok (equal '("nowhere.dll") (funcall bundle-needed out)) "what is in neither place is named")
        (ok (equalp '("deeper.dll" "main.dll" "needed.dll")
                    (sort (mapcar #'cdr (symbol-value copied)) #'string-lessp)))
        (ok (probe-file (merge-pathnames "needed.dll" out)))
        (ok (probe-file (merge-pathnames "deeper.dll" out)))
        (ng (probe-file (merge-pathnames "unrelated.dll" out)))))))

#+sbcl
(deftest issue-350-files-beside-a-library
  (let ((bundle-companions (bundle-fn "BUNDLE-COMPANIONS"))
        (bundle-licences (bundle-fn "BUNDLE-LICENCES"))
        (copied (find-symbol "*COPIED*" "CL-REPO-BUNDLE")))
    (with-asdf-state ()
      (with-project (dir *asd*)
        (let* ((dir (truename dir)) (out (merge-pathnames "out/" dir))
               (library (put-file dir "native/libdemo.dylib"))
               (elf (coerce #(#x7f 69 76 70 2 1 1 0) '(vector (unsigned-byte 8)))))
          (asdf:load-asd (merge-pathnames "bundle-demo.asd" dir))
          (put-file dir "native/demo-helper" elf)
          (put-file dir "native/demo-helper.exe" (pe-file '()))
          (put-file dir "native/models/small.bin")
          (put-file dir "native/LICENSE.zlib")
          (dolist (name '("native/demo.c" "native/vendor/demo.h" "native/demo.lib" "native/.keep"
                          "native/libplugin.so" "native/libplugin.so.1.2" "README.md"))
            (put-file dir name))
          (flet ((bundled-p (name) (and (probe-file (merge-pathnames name out)) t)))
            (progv (list copied) (list (list (cons (uiop:native-namestring library) "libdemo.dylib")))
              (multiple-value-bind (helpers data left-out) (funcall bundle-companions out)
                (ok (equal '("demo-helper" "demo-helper.exe") helpers))
                (ok (equal '("models/small.bin") data))
                (ok (equal '("libplugin.so" "libplugin.so.1.2") left-out)))
              (ok (every #'bundled-p '("demo-helper" "demo-helper.exe" "models/small.bin")))
              (ok (notany #'bundled-p '("demo.c" "demo.lib" "vendor/demo.h" ".keep" "LICENSE.zlib"
                                        "libplugin.so" "README.md")))
              #-win32
              (ok (zerop (nth-value 2 (uiop:run-program
                                       (list "test" "-x" (uiop:native-namestring
                                                          (merge-pathnames "demo-helper" out)))
                                       :ignore-error-status t)))
                  "a helper can be executed")
              (funcall bundle-licences (merge-pathnames "licenses/" out))
              (ok (bundled-p "licenses/bundle-demo/native/LICENSE.zlib"))))
          (testing "a library of no package's native directory brings nothing"
            (put-file dir "build/tool" elf)
            (progv (list copied)
                (list (list (cons (uiop:native-namestring (put-file dir "build/libdemo.dylib"))
                                  "libdemo.dylib")))
              (ok (equal '(nil nil nil)
                         (multiple-value-list
                          (funcall bundle-companions (merge-pathnames "out2/" dir))))))))))))

#+(and sbcl win32)
(deftest issue-350-gui-executable
  (with-project (dir (uiop:frob-substrings *asd* '("bundle-demo:main") "bundle-demo::gui-main"))
    (with-open-file (s (merge-pathnames "src/main.lisp" dir) :direction :output :if-exists :append)
      (write-string "(defun gui-main ()
  (format t \"console window: ~a~%\"
          (sb-alien:alien-funcall
           (sb-alien:extern-alien \"GetConsoleWindow\" (function sb-alien:unsigned-long-long))))
  (warn \"a warning\")
  (sb-thread:join-thread (sb-thread:make-thread (lambda () (format t \"from a thread~%\"))))
  (when (equal (uiop:command-line-arguments) '(\"boom\")) (error \"boom from the window\"))
  t)
" s))
    (flet ((bundle (name &rest options)
             (let ((out (merge-pathnames (format nil "~a/" name) dir)))
               (apply #'cmd-bundle :directory dir :system "bundle-demo" :sync nil :output out
                                   :stream (make-broadcast-stream) options)))
           (start (exe &optional (argument ""))
             ;; As Explorer starts it: `start` hands a GUI program no standard handles.
             ;; It sets the errorlevel, which `call` reads once it has ended.
             (nth-value 2 (uiop:run-program (format nil "start \"\" /wait \"~a\" ~a & call exit %^errorlevel%"
                                                    (uiop:native-namestring exe) argument)
                                            :ignore-error-status t))))
      (let* ((log (merge-pathnames "logs/demo.log" dir))
             (exe (bundle "logged" :gui t :log-file (uiop:native-namestring log)))
             (manifest (uiop:with-safe-io-syntax ()
                         (uiop:read-file-form
                          (merge-pathnames "bundle.sexp" (uiop:pathname-directory-pathname exe))))))
        (ok (eql 2 (funcall (bundle-fn "PE-SUBSYSTEM") exe)) "IMAGE_SUBSYSTEM_WINDOWS_GUI")
        (ok (eq :gui (getf manifest :application-type)))
        (ok (eql 0 (start exe)))
        (let ((text (uiop:read-file-string log)))
          (ok (search "console window: 0" text) text)
          (ok (search "a warning" text) "*error-output* goes to the log")
          (ok (search "from a thread" text) "so does another thread's output"))
        (ok (eql 1 (start exe "boom")))
        (ok (search "boom from the window" (uiop:read-file-string log)) "an unhandled error too")
        (testing "handles the caller gives are used"
          (ok (search "console window: 0"
                      (uiop:run-program (list (uiop:native-namestring exe)) :output :string)))))
      (testing "no log file: the output goes nowhere and the program runs"
        (ok (eql 0 (start (bundle "silent" :gui t))))))))

#+(and sbcl win32)
(deftest issue-350-log-pathname
  (let ((log-pathname (bundle-fn "LOG-PATHNAME")))
    (ok (equal (uiop:native-namestring (uiop:xdg-data-home "hello/" "hello.log"))
               (uiop:native-namestring (funcall log-pathname "hello.log" "hello"))))
    (ok (equal "C:\\logs\\a.log"
               (uiop:native-namestring (funcall log-pathname "C:\\logs\\a.log" "hello"))))))
