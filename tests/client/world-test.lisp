;;;; cl-repo bundle --target emscripten/wasm32 (#657). The VM is a stub here: the
;;;; real one needs Node.js and a wasm build of Miser. The demo
;;;; cl-stack-demos/harness/web-worker-canvas runs it.

(defpackage :cl-repository-client/tests/world-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory #:function-stubs)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/atomic-file #:read-sexp-file)
  (:import-from :cl-repository-client/source-export #:export-directory-in-use)
  (:import-from :cl-repository-client/bundle
                #:cmd-bundle #:bundle-settings #:bundle-no-entry-point #:bundle-unsupported
                #:bundle-build-failed)
  (:import-from :cl-repository-client/world #:name-without-drive))
(in-package :cl-repository-client/tests/world-test)

(defun put-text (file text)
  (ensure-directories-exist file)
  (with-open-file (out file :direction :output :if-exists :supersede)
    (write-string text out)))

(defparameter *asd*
  "(defsystem \"world-demo\" :version \"1.2.0\" :components ((:file \"main\"))
     :properties (:cl-repo (:bundle (:name \"app\" :keep-functions (\"world-demo:call\")
                                     :after-load \"web/after.lisp\"))))")

(defvar *runs* '() "The command lines the VM was started with, newest first.")

(defun option-forms (command)
  (loop for (option value) on command
        when (equal option "-e") collect (let ((*package* (find-package :cl-user)))
                                           (read-from-string value))))

(defun variable-of (command name)
  "The value the command line gives the variable NAME."
  (let ((form (find name (option-forms command)
                    :key (lambda (form) (and (consp form) (symbolp (second form)) (symbol-name (second form))))
                    :test #'equal)))
    (second (third form))))

(defun fake-vm (&optional (code 0))
  "Stands for the VM: writes the files a run leaves. It reads names as the VM
   does, from the directory it is started in."
  (lambda (command log &optional directory)
    (push command *runs*)
    (put-text log "the log")
    (flet ((file (name)
             (if directory (merge-pathnames name directory) name)))
      (when (zerop code)
        (let ((world (variable-of command "*WORLD-FILE*")))
          (if world
              (progn (put-text (file world) "world")
                (put-text (file (concatenate 'string (variable-of command "*BUNDLE-DIRECTORY*")
                                             "js/a.js"))
                          "js"))
              (put-text (file (car (last (first (option-forms command))))) "tape")))))
    code))

(defun call-with-world-project (fn &key (vm (fake-vm)))
  "Call FN with a project, a fake Miser checkout and a directory for the rest."
  (with-asdf-state ()
    (with-fixture (top scratch-directory)
      (with-fixture (stub function-stubs)
        (let ((dir (merge-pathnames "project/" top))
              (miser (merge-pathnames "miser/" top))
              (*runs* '()))
          (put-text (merge-pathnames "world-demo.asd" dir) *asd*)
          (put-text (merge-pathnames "main.lisp" dir) "")
          (put-text (merge-pathnames "web/after.lisp" dir) "")
          (dolist (name '("miser.js" "miser.wasm" "miser.mir" "miser-worker.js" "miser-worker.wasm"
                          "modules/miser-thread.asd" "libraries/miser-asdf/asdf.lisp"))
            (put-text (merge-pathnames (format nil "build/~a" name) miser) name))
          (funcall stub 'cl-repository-client/world::run-vm vm)
          (funcall stub 'cl-repository-client/world:node-p (constantly t))
          (funcall stub 'cl-repository-client/project:cmd-sync
                   (lambda (&key export target &allow-other-keys)
                     (put-text (merge-pathnames "closure.sexp" export)
                               (format nil "(:target ~s :packages ((:name \"dep\" :version \"1.0\")))" target))))
          (funcall fn dir miser top))))))

(defun bundle (dir miser &rest keys)
  (let ((cl-oci/runtime:*quiet* t) (*error-output* (make-broadcast-stream)))
    (apply #'cmd-bundle :directory dir :target "emscripten/wasm32" :miser miser
                        :stream (make-broadcast-stream) keys)))

(deftest issue-657-a-world-bundle
  (call-with-world-project
   (lambda (dir miser top)
     (let* ((out (merge-pathnames "site/" top))
            (work (merge-pathnames "work/" top))
            (world (bundle dir miser :output out :work work))
            (manifest (read-sexp-file (merge-pathnames "bundle.sexp" out))))
       (ok (uiop:pathname-equal (merge-pathnames "app.mir" out) world))
       (ok (every (lambda (name) (probe-file (merge-pathnames name out)))
                  '("app.mir" "miser-worker.js" "miser-worker.wasm" "js/a.js")))
       (ok (equal '(1 "app" "world-demo" "1.2.0" "app.mir" ("world-demo:call") "emscripten" "wasm32"
                    ("js/a.js") (("dep" "1.0")))
                  (mapcar (lambda (key) (getf manifest key))
                          '(:bundle-format :name :system :version :world :keep-functions :os :arch
                            :data :packages)))
           (format nil "~s" manifest))
       (ok (= 2 (length *runs*)) "ASDF is compiled, then the system loaded")
       (let ((run (first *runs*)))
         (ok (equal "node" (first run)))
         (ok (equal "world-demo" (variable-of run "*WORLD-SYSTEM*")))
         (ok (= 3 (variable-of run "*WORLD-LEVEL*")))
         (ok (equal '("world-demo:call") (variable-of run "*WORLD-KEEP-FUNCTIONS*")))
         (ng (find-if (lambda (argument) (or (search (namestring dir) argument)
                                             (search (namestring miser) argument)))
                      run)
             "the world sees neither the project's directory nor Miser's"))
       (bundle dir miser :output out :work work :strip-level "0")
       (ok (= 3 (length *runs*)) "ASDF is not compiled again in the same work directory")
       (ok (= 0 (variable-of (first *runs*) "*WORLD-LEVEL*")))
       (put-text (merge-pathnames "build/miser.mir" miser) "another")
       (bundle dir miser :output out :work work)
       (ok (= 5 (length *runs*)) "but it is for another VM")))))

(deftest issue-657-what-a-world-bundle-refuses
  (call-with-world-project
   (lambda (dir miser top)
     (let ((out (merge-pathnames "site/" top)))
       (ok (signals (cmd-bundle :directory dir :target "linux/arm64" :miser miser) 'bundle-unsupported))
       (ok (signals (bundle dir nil) 'bundle-unsupported) "no --miser")
       (ok (signals (bundle dir miser :strip-level "9") 'bundle-unsupported))
       (put-text (merge-pathnames "mine.txt" out) "")
       (ok (signals (bundle dir miser :output out) 'export-directory-in-use)
           "a directory that is no bundle")
       (ok (probe-file (merge-pathnames "mine.txt" out)))
       (delete-file (merge-pathnames "build/miser-worker.wasm" miser))
       (ok (search "miser-worker.wasm"
                   (handler-case (progn (bundle dir miser) "")
                     (bundle-unsupported (c) (princ-to-string c))))
           "the missing file is named")))))

(deftest issue-657-a-world-needs-a-function-to-call
  (call-with-world-project
   (lambda (dir miser top)
     (declare (ignore top))
     (put-text (merge-pathnames "world-demo.asd" dir) "(defsystem \"world-demo\")")
     (ok (signals (bundle dir miser) 'bundle-no-entry-point)))))

(deftest issue-657-a-failed-world
  (call-with-world-project
   (lambda (dir miser top)
     (declare (ignore top))
     (ok (signals (bundle dir miser) 'bundle-build-failed))
     (ng (probe-file (merge-pathnames "dist/app/" dir))))
   :vm (fake-vm 1)))

;;; cl-repository#672: the wasm VM has Unix pathnames, on Windows too.

(deftest-parametrize issue-672-a-windows-name-for-the-vm
    ((native expected)
     :ids ("directory" "file" "slashes" "root" "share" "verbatim" "no-drive" "drive-relative")
     ("C:\\ProgramData\\w\\vm\\" "/ProgramData/w/vm/")
     ("d:\\my app\\asdf.lisp" "/my app/asdf.lisp")
     ("D:/work/asdf.tape" "/work/asdf.tape")
     ("C:\\" "/")
     ("\\\\server\\share\\w\\" nil)
     ("\\\\?\\C:\\w\\" nil)
     ("w\\vm\\" nil)
     ("C:w\\vm\\" nil))
  (ok (equal expected (name-without-drive native))))

(deftest issue-672-names-the-vm-can-find
  (call-with-world-project
   (lambda (dir miser top)
     (bundle dir miser :output (merge-pathnames "site/" top) :work (merge-pathnames "work/" top))
     (ok (= 2 (length *runs*)))
     (dolist (run *runs*)
       (ng (find-if (lambda (argument) (find #\\ argument)) run)
           "no backslash, which the VM's reader drops")
       (ok (every (lambda (argument) (eql 0 (position #\/ argument)))
                  (cons (second run)
                        (loop for (option value) on run when (equal option "-l") collect value)))
           "absolute names without a drive"))
     (ok (probe-file (merge-pathnames "work/miser-world.lisp" top))
         "the client's script is on the drive of the work directory"))))

(deftest issue-672-a-relative-work-directory
  (call-with-world-project
   (lambda (dir miser top)
     (uiop:with-current-directory (top)
       (bundle dir miser :output (merge-pathnames "site/" top) :work "work/"))
     (ok (probe-file (merge-pathnames "work/log.txt" top))))))

(deftest issue-672-a-work-directory-on-no-drive
  (if (uiop:os-windows-p)
      (call-with-world-project
       (lambda (dir miser top)
         (declare (ignore top))
         (ok (signals (bundle dir miser :work "//server/share/w/") 'bundle-unsupported))
         (ng *runs*)))
      (skip "Windows only")))
