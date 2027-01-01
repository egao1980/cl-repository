(defpackage :cl-repository-client/world
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg)
  (:import-from :cl-repository-client/atomic-file #:read-sexp-file)
  (:import-from :cl-repository-client/installer #:rename-directory)
  (:import-from :cl-repository-client/project
                #:cmd-sync #:discover-project-system #:with-portable-print-syntax)
  (:import-from :cl-repository-client/source-export
                #:copy-package-tree #:export-directory-in-use)
  (:import-from :cl-repository-client/sync-lock #:file-content-digest)
  (:export #:bundle-world
           #:world-vm-command
           #:miser-files
           #:missing-miser-files
           #:node-p
           #:name-without-drive
           #:vm-work-directory))
(in-package :cl-repository-client/world)

;;; `cl-repo bundle --target emscripten/wasm32` (#657): a Miser world of the
;;; project, with the VM that runs it in a web worker. Read-time features are
;;; the target's, so the sources are loaded on the wasm VM, under Node.js.
;;; Everything happens in a work directory: a world keeps the names of some
;;; directories, and the project's own can name the user.

(defparameter *world-vm-files* '("miser-worker.js" "miser-worker.wasm")
  "What the browser needs beside the world.")

(defparameter *build-vm-files* '("miser.js" "miser.wasm" "miser.mir" "modules/")
  "What runs under Node.js to load the sources.")

(defun miser-files (miser)
  "The files of a wasm build of Miser in MISER, a checkout or its build/
   directory: (values directory asdf.lisp), ASDF being NIL when it is not where
   Miser's tools/libraries.lisp puts it."
  (let* ((top (uiop:ensure-directory-pathname miser))
         (build (if (probe-file (merge-pathnames "miser.mir" top))
                    top
                    (merge-pathnames "build/" top))))
    (values build
            (probe-file (merge-pathnames "libraries/miser-asdf/asdf.lisp" build)))))

(defun missing-miser-files (build)
  "The files a bundle needs that the Miser build directory BUILD lacks. A build
   of the VMs alone has modules/ without the .asd files that make release copies."
  (remove-if (lambda (name) (probe-file (merge-pathnames name build)))
             (append *build-vm-files* '("modules/miser-thread.asd") *world-vm-files*)))

(defun node-p ()
  "True when Node.js can be started."
  (eql 0 (ignore-errors
           (nth-value 2 (uiop:run-program '("node" "--version") :ignore-error-status t)))))

;;; The wasm VM has Unix pathnames under Node.js, on Windows too (#672). There it
;;; gets names without their drive, and Node.js is started on that drive. All it
;;; reads and writes is below the work directory, so the project, the Miser build
;;; and the output can be on any drive.

(defun name-without-drive (native)
  "The Windows name NATIVE, an absolute one on a drive, for a program with Unix
   pathnames that runs on that drive: no drive, and / for \\. NIL for any other
   name, such as a network share's."
  (when (and (> (length native) 2)
             (alpha-char-p (char native 0))
             (char= (char native 1) #\:)
             (find (char native 2) "/\\"))
    (substitute #\/ #\\ (subseq native 2))))

(defun vm-name (pathname)
  "The name of PATHNAME for the wasm VM."
  (let ((native (uiop:native-namestring pathname)))
    (if (uiop:os-windows-p)
        (name-without-drive native)
        native)))

(defun vm-work-directory (work)
  "The directory WORK, as the wasm VM can use it; NIL when it cannot (Windows, no
   drive)."
  (if (uiop:os-windows-p)
      (let ((work (merge-pathnames work (uiop:getcwd))))
        (and (vm-name work) work))
      work))

(defun world-vm-command (vm)
  "The command that starts the wasm VM of the directory VM under Node.js."
  (list "node" (vm-name (merge-pathnames "miser.js" vm))
        "--control-stack-size" "16"
        (vm-name (merge-pathnames "miser.mir" vm))))

(defun run-vm (arguments log &optional directory)
  "Run the command ARGUMENTS in DIRECTORY (default: this process's) with its
   output in the file LOG. → exit code."
  (nth-value 2 (uiop:run-program arguments :ignore-error-status t :input nil
                                           :output log :error-output :output
                                           :if-output-exists :supersede
                                           :directory directory)))

(defun form-arguments (forms)
  "-e FORM for each of FORMS, printed for another Lisp."
  (with-portable-print-syntax
    (let ((*package* (find-package :cl-user)))
      (loop for form in forms append (list "-e" (prin1-to-string form))))))

(defun log-tail (log &optional (count 40))
  (let ((lines (uiop:read-file-lines log)))
    (nthcdr (max 0 (- (length lines) count)) lines)))

(defun run-step (what command work fail)
  "Run COMMAND, made of VM-NAMEs below the directory WORK, with its output in
   WORK/log.txt. When it fails, print the end of that and call FAIL with the
   exit code."
  (msg "~&; cl-repo: ~a~%" what)
  (let* ((log (merge-pathnames "log.txt" work))
         (code (run-vm command log (and (uiop:os-windows-p) work))))
    (unless (eql code 0)
      (format *error-output* "~&~{~a~%~}" (log-tail log))
      (funcall fail code))))

(defun delete-tree (tree)
  (uiop:delete-directory-tree tree :validate (lambda (p) (uiop:pathname-equal p tree))
                                   :if-does-not-exist :ignore))

(defun prepare-work (work build asdf)
  "Put the VM of BUILD and ASDF into the directory WORK. Compiled files of
   another VM or ASDF there are deleted."
  (let* ((vm (merge-pathnames "vm/" work))
         (stamp (merge-pathnames "vm.sexp" work))
         (key (mapcar (lambda (file) (coerce (file-content-digest file) 'simple-string))
                      (list (merge-pathnames "miser.mir" build)
                            (merge-pathnames "miser.wasm" build) asdf))))
    (ensure-directories-exist work)
    (unless (equal key (and (probe-file stamp) (ignore-errors (read-sexp-file stamp))))
      (uiop:delete-file-if-exists stamp)
      (mapc #'delete-tree (list vm (merge-pathnames "fasl/" work)))
      (uiop:delete-file-if-exists (merge-pathnames "asdf.tape" work))
      (ensure-directories-exist vm)
      (dolist (name (append *build-vm-files* *world-vm-files*))
        (if (uiop:string-suffix-p name "/")
            (copy-package-tree (merge-pathnames name build) (merge-pathnames name vm))
            (uiop:copy-file (merge-pathnames name build) (merge-pathnames name vm))))
      (uiop:copy-file asdf (merge-pathnames "asdf.lisp" vm))
      (with-open-file (out stamp :direction :output :if-exists :supersede)
        (with-standard-io-syntax (let ((*print-readably* nil)) (prin1 key out)))))
    vm))

(defun world-variables (work name settings)
  "The DEFVAR forms roswell/miser-world.lisp reads, with the world of NAME
   going to WORK/out/. The variables are CL-USER's, the VM's package."
  (flet ((path (relative) (vm-name (merge-pathnames relative work)))
         (var (name value) `(defvar ,(intern name :cl-user) ',value)))
    (let ((after-load (getf settings :after-load)))
      (list `(push (pathname ,(path "vm/modules/"))
                   (symbol-value (find-symbol "*MODULE-DIRECTORIES*" "MISER-EXT")))
            (var "*WORLD-SYSTEMS*" (path "systems/"))
            (var "*WORLD-PROJECT*" (path "project/"))
            (var "*WORLD-FASLS*" (path "fasl/"))
            (var "*WORLD-SYSTEM*" name)
            (var "*WORLD-AFTER-LOAD*" (and after-load (path (format nil "project/~a" after-load))))
            (var "*WORLD-FILE*" (path (format nil "out/~a.mir" (getf settings :name))))
            (var "*WORLD-ENTRY-POINT*" (getf settings :entry-point))
            (var "*WORLD-KEEP-FUNCTIONS*" (getf settings :keep-functions))
            (var "*WORLD-LEVEL*" (or (getf settings :strip-level) 3))
            (var "*BUNDLE-DIRECTORY*" (path "out/"))))))

(defun files-below (directory)
  "The files of DIRECTORY, as sorted relative names with /."
  (let ((files '()))
    (uiop:collect-sub*directories directory t t
                                  (lambda (d)
                                    (dolist (file (uiop:directory-files d))
                                      (push (uiop:unix-namestring
                                             (uiop:enough-pathname file directory))
                                            files))))
    (sort files #'string<)))

(defun write-world-manifest (out name settings closure)
  "OUT/bundle.sexp, as an SBCL bundle has it, for a world and its VM."
  (let* ((world (format nil "~a.mir" (getf settings :name)))
         (files (set-difference (files-below out) (cons world *world-vm-files*) :test #'string=)))
    (with-open-file (stream (merge-pathnames "bundle.sexp" out) :direction :output
                                                                :external-format :utf-8)
      (with-standard-io-syntax
        (let ((*print-readably* nil))
          (format stream "(~{~s ~s~^~% ~})~%"
                  (list :bundle-format 1
                        :name (getf settings :name) :system name
                        :version (asdf:component-version (asdf:find-system name))
                        :executable nil
                        :world world
                        :entry-point (getf settings :entry-point)
                        :keep-functions (getf settings :keep-functions)
                        :os "emscripten" :arch "wasm32"
                        :lisp '(:type "Miser")
                        :vm *world-vm-files*
                        :data (sort files #'string<)
                        :packages (loop for package in (getf closure :packages)
                                        collect (list (getf package :name) (getf package :version))))))))))

(defun check-output (output)
  "Signal EXPORT-DIRECTORY-IN-USE when OUTPUT has something and is no bundle."
  (when (and (uiop:directory-exists-p output)
             (not (probe-file (merge-pathnames "bundle.sexp" output))))
    (let ((entry (first (append (uiop:directory-files output) (uiop:subdirectories output)))))
      (when entry
        (error 'export-directory-in-use :directory output
                                        :entry (uiop:enough-pathname entry output))))))

(defun deliver (out output)
  "Move the directory OUT to OUTPUT, in place of an earlier bundle there."
  (let ((staging (uiop:ensure-directory-pathname
                  (format nil "~a.new" (string-right-trim "/\\" (namestring output))))))
    (delete-tree staging)
    (unwind-protect
         (progn (copy-package-tree out staging)
           (delete-tree output)
           (rename-directory staging output))
      (delete-tree staging))))

(defun bundle-world (&key directory system target miser asdf work output settings script sync fail)
  "Save SYSTEM of the project in DIRECTORY as a Miser world for TARGET in
   OUTPUT, with the VM of the build directory MISER and bundle.sexp. SETTINGS:
   BUNDLE-SETTINGS of it. SCRIPT: roswell/miser-world.lisp. SYNC: options of
   CMD-SYNC. WORK, a VM-WORK-DIRECTORY, keeps the copies and the compiled files
   for the next time. FAIL is called with the exit code of a VM that fails.
   → the world's pathname."
  (let* ((work (uiop:ensure-directory-pathname work))
         (out (merge-pathnames "out/" work))
         (project (merge-pathnames "project/" work))
         (tape (merge-pathnames "asdf.tape" work))
         (work-script (merge-pathnames "miser-world.lisp" work))
         (vm (prepare-work work miser asdf))
         (world (format nil "~a.mir" (getf settings :name))))
    (check-output output)
    (apply #'cmd-sync :directory directory :system system :target target
                      :export (merge-pathnames "systems/" work) sync)
    (delete-tree project)
    (copy-package-tree directory project :except (list work output))
    (delete-tree out)
    (ensure-directories-exist out)
    (uiop:copy-file script work-script)
    (unless (probe-file tape)
      (run-step "compiling ASDF on the wasm VM"
                (append (world-vm-command vm)
                        (form-arguments
                         `((compile-file ,(vm-name (merge-pathnames "asdf.lisp" vm))
                                         :output-file ,(vm-name tape)))))
                work (lambda (code) (uiop:delete-file-if-exists tape) (funcall fail code))))
    (run-step (format nil "loading ~a on the wasm VM and saving its world" system)
              (append (world-vm-command vm)
                      (form-arguments (world-variables work system settings))
                      (list "-l" (vm-name tape) "-l" (vm-name work-script)))
              work fail)
    (unless (probe-file (merge-pathnames world out))
      (funcall fail 0))
    (dolist (name *world-vm-files*)
      (uiop:copy-file (merge-pathnames name vm) (merge-pathnames name out)))
    (write-world-manifest out system settings
                          (read-sexp-file (merge-pathnames "systems/closure.sexp" work)))
    (deliver out output)
    (merge-pathnames world output)))
