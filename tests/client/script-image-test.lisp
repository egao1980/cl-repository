(defpackage :cl-repository-client/tests/script-image-test
  (:use :cl :rove))

(in-package :cl-repository-client/tests/script-image-test)

;;;; cl-repository#589: roswell/cl-repo.ros, run by Roswell with no launcher
;;;; (the copy `ros install` makes, cl-repo.cmd on Windows), starts a saved
;;;; image before it loads the client. cl-repository#590: that copy finds the
;;;; files that ship beside the script in the client's roswell/.
;;;;
;;;; The script's launch forms (package CL-REPO-LAUNCH) are evaluated in this
;;;; image. The commands they run go through a fake: its build writes a file
;;;; at CL_REPO_SAVE_IMAGE. One case builds the real image (Windows, where
;;;; saved-image-test's real case does not run).

(defvar *launch-loaded* nil)

(defun %script ()
  (asdf:system-relative-pathname "cl-repository-client" "roswell/cl-repo.ros"))

(defun %load-launch ()
  "Evaluate the script's launch forms here: from (defpackage :cl-repo-launch
   to the (in-package :cl-user) that ends them. What stands before them
   (Roswell's forms) and after them (the script run) is not read."
  (unless *launch-loaded*
    (with-open-file (in (%script))
      (loop for start = (file-position in)
            for line = (read-line in)
            until (uiop:string-prefix-p "(defpackage :cl-repo-launch" line)
            finally (file-position in start))
      (let ((*package* (find-package :cl-user)))
        (loop for form = (read in)
              until (equal form '(in-package :cl-user))
              do (eval form))))
    (setf *launch-loaded* t)))

(defun %l (name)
  (uiop:find-symbol* (string-upcase name) :cl-repo-launch))

(defun %call (name &rest args)
  (apply (%l name) args))

(defstruct (%env (:constructor %make-env))
  root tree client copy images calls build-fails probes on-pause)

(defun %write (file &rest lines)
  (ensure-directories-exist file)
  (with-open-file (out file :direction :output :if-exists :supersede)
    (dolist (line lines)
      (write-line line out)))
  file)

(defun %new-env ()
  "A client tree tree/cl-oci-9.9.9/ with one more package, a copy of the
   script outside it, and an empty images directory."
  (let* ((root (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "cl-repo-script-image-~36r/"
                                         (random (expt 36 8) (make-random-state t)))
                                 (uiop:temporary-directory))))
         (tree (merge-pathnames "tree/" root))
         (client (merge-pathnames "cl-oci-9.9.9/" tree)))
    (%write (merge-pathnames "cl-repository-client.asd" client) ";; the client's .asd")
    (%write (merge-pathnames "roswell/cl-repo.ros" client) ";; the fake build does not read it")
    (%write (merge-pathnames "roswell/fasl-lock.lisp" client) ";; found from a copied script")
    (%write (merge-pathnames "src/client/a.lisp" client) ";; a source")
    (ensure-directories-exist (merge-pathnames "alexandria-1.0/" tree))
    (ensure-directories-exist (merge-pathnames "images/" root))
    (%write (merge-pathnames "bin/cl-repo.ros" root) ";; a copy, as ros install makes")
    (let ((root (truename root)))
      (%make-env :root root
                 :tree (merge-pathnames "tree/" root)
                 :client (merge-pathnames "tree/cl-oci-9.9.9/" root)
                 :copy (merge-pathnames "bin/cl-repo.ros" root)
                 :images (merge-pathnames "images/" root)))))

(defun %fake-run (env)
  "What CL-REPO-LAUNCH:*RUN* calls. A build (ros) writes the file named by
   CL_REPO_SAVE_IMAGE, or fails; a probe (it has a timeout) answers the next
   of the env's probes, 0 when there is none; the image exits 7."
  (lambda (command &key (input t) (output t) environment timeout)
    (declare (ignore input))
    (let ((kind (cond ((string= (first command) "ros") :build)
                      (timeout :probe)
                      (t :run))))
      (setf (%env-calls env)
            (append (%env-calls env) (list (list kind command environment output))))
      (ecase kind
        (:build (cond ((%env-build-fails env) 1)
                      (t (%write (pathname (cdr (assoc "CL_REPO_SAVE_IMAGE" environment
                                                       :test #'string=)))
                                 "an image")
                         0)))
        (:probe (if (%env-probes env) (pop (%env-probes env)) 0))
        (:run 7)))))

(defparameter *variables*
  '("CL_REPOSITORY_DEST" "CL_REPOSITORY_CLIENT_DIR" "CL_REPO_IMAGE_DIR" "CL_REPO_IMAGE"
    "CL_REPO_SAVE_IMAGE" "CL_REPO_SCRIPT" "CL_REPO_DYNAMIC_SPACE_MB" "XDG_CACHE_HOME"))

(defun %setenv (name value)
  (if value
      (setf (process-protocol:environment-variable name) value)
      (process-protocol:unset-environment-variable name)))

(defun %call-with-env (thunk)
  (%load-launch)
  (let ((env (%new-env))
        (saved (mapcar (lambda (name)
                         (cons name (process-protocol:environment-variable name)))
                       *variables*)))
    (unwind-protect
         (progn
           (dolist (name *variables*)
             (%setenv name nil))
           (%setenv "CL_REPOSITORY_DEST" (uiop:native-namestring (%env-tree env)))
           (%setenv "CL_REPO_IMAGE_DIR" (uiop:native-namestring (%env-images env)))
           (progv (list (%l "*run*") (%l "*pause*") (%l "*client-loaded*"))
               (list (%fake-run env)
                     (lambda (seconds)
                       (declare (ignore seconds))
                       (funcall (or (%env-on-pause env)
                                    (lambda () (error "the launcher waited for a lock")))))
                     nil)
             (funcall thunk env)))
      (loop for (name . value) in saved
            do (%setenv name value))
      (uiop:delete-directory-tree (%env-root env) :validate t :if-does-not-exist :ignore))))

(defmacro %with-env ((var) &body body)
  `(%call-with-env (lambda (,var) ,@body)))

(defmacro %with-image-env ((var) &body body)
  "%WITH-ENV for a case about the image itself: SBCL only."
  (declare (ignorable var body))
  #+sbcl `(%with-env (,var) ,@body)
  #-sbcl '(skip "the saved image is SBCL only"))

(defun %saved-image (env &rest args)
  "SAVED-IMAGE for the copied script and ARGS: the plan or NIL, and what it
   wrote to the error output."
  (let* ((plan nil)
         (said (with-output-to-string (*error-output*)
                 (setf plan (%call "saved-image" (%env-copy env) args)))))
    (values plan said)))

(defun %calls (env &optional kind)
  "The commands run so far, in order: (kind command environment output)."
  (if kind
      (remove kind (%env-calls env) :key #'first :test-not #'eq)
      (%env-calls env)))

(defun %kinds (env)
  (mapcar #'first (%env-calls env)))

(defun %clear-calls (env)
  (setf (%env-calls env) nil))

(defun %same-file-p (a b)
  (uiop:pathname-equal (truename a) (truename b)))

(deftest the-first-run-builds-the-image-then-runs-it
  (%with-image-env (env)
    (multiple-value-bind (plan said) (%saved-image env "install" "alexandria")
      (ok plan "there is an image to run")
      (ok (search "building the saved image" said) said)
      (ok (equal (%kinds env) '(:build :probe)) (format nil "~s" (%kinds env)))
      (destructuring-bind (kind command environment output) (first (%calls env :build))
        (declare (ignore kind))
        (ok (member "+Q" command :test #'string=) (format nil "~s" command))
        (ok (%same-file-p (car (last command))
                          (merge-pathnames "roswell/cl-repo.ros" (%env-client env)))
            "the client's own script builds the image, not the copy")
        (ok (assoc "CL_REPO_SAVE_IMAGE" environment :test #'string=))
        (ok (pathnamep output) "the build's output goes to the log, not to stdout"))
      (let ((image (getf plan :image)))
        (ok (probe-file image) "the image is in place")
        (ok (uiop:subpathp image (%env-images env)) "under CL_REPO_IMAGE_DIR")
        (ok (search "cl-repo-ros" (file-namestring image))
            "its own name, beside the launcher's cl-repo")
        (ok (probe-file (getf plan :stamp)))
        (ok (probe-file (getf plan :built)))
        (ng (probe-file (getf plan :lock)) "the lock is gone")
        (ok (eql (%call "run-image" plan '("install" "alexandria")) 7)
            "the image's exit code comes back")
        (ok (equal (second (first (%calls env :run)))
                   (list (uiop:native-namestring image) "--dynamic-space-size" "4096"
                         "--end-runtime-options" "install" "alexandria")))))))

(deftest a-current-image-starts-with-no-build-and-no-probe
  (%with-image-env (env)
    (ok (%saved-image env "--version"))
    (%clear-calls env)
    (multiple-value-bind (plan said) (%saved-image env "list")
      (ok plan)
      (ok (null (%calls env)) (format nil "~s" (%kinds env)))
      (ok (string= said "") said))))

(deftest the-script-loads-the-client-when-told-to
  (%with-image-env (env)
    (ok (%saved-image env "--version"))
    (%clear-calls env)
    (flet ((refused (name value &rest args)
             (%setenv name value)
             (unwind-protect (ng (apply #'%saved-image env args)
                                 (format nil "~a=~a ~s" name value args))
               (%setenv name nil))))
      (refused "CL_REPO_IMAGE" "0" "--version")
      (refused "CL_REPO_SCRIPT" "1" "--version")
      (refused "CL_REPO_SAVE_IMAGE" "somewhere" "--version"))
    (ng (%saved-image env "sbcl" "--dynamic-space-size" "2048")
        "a runtime option before any -- is the command's (#566)")
    (ok (%saved-image env "run" "--" "sbcl" "--dynamic-space-size" "2048")
        "after -- it is not the image's")
    (progv (list (%l "*client-loaded*")) (list t)
      (ng (%saved-image env "--version") "an image that holds the client starts no image"))
    (ok (null (%calls env)) (format nil "~s" (%kinds env)))))

(deftest the-heap-follows-cl-repo-dynamic-space-mb
  (%with-image-env (env)
    (%setenv "CL_REPO_DYNAMIC_SPACE_MB" "2048")
    (let ((plan (%saved-image env "--version")))
      (ok (member "dynamic-space-size=2048" (second (first (%calls env :build)))
                  :test #'string=))
      (%call "run-image" plan '("--version"))
      (ok (equal (subseq (second (first (%calls env :run))) 1 4)
                 '("--dynamic-space-size" "2048" "--end-runtime-options"))))
    (%setenv "CL_REPO_DYNAMIC_SPACE_MB" "0")
    (%clear-calls env)
    (let ((plan (%saved-image env "--version")))
      (%call "run-image" plan '("--version"))
      (ok (equal (rest (second (first (%calls env :run))))
                 '("--end-runtime-options" "--version"))
          "0: the heap the image was built with"))))

(deftest a-failed-build-loads-the-client-and-is-remembered
  (%with-image-env (env)
    (setf (%env-build-fails env) t)
    (multiple-value-bind (plan said) (%saved-image env "--version")
      (ng plan)
      (ok (search "could not be built; loading the client" said) said)
      (ok (equal (%kinds env) '(:build))))
    (%clear-calls env)
    (setf (%env-build-fails env) nil)
    (multiple-value-bind (plan said) (%saved-image env "--version")
      (ng plan "within the hour the build is not tried again")
      (ok (null (%calls env)))
      (ok (string= said "") said))
    (ok (directory (merge-pathnames "**/*.failed" (%env-images env))))
    (dolist (file (directory (merge-pathnames "**/*.failed" (%env-images env))))
      (delete-file file))
    (ok (%saved-image env "--version") "deleting the .failed file retries at once")
    (ok (equal (%kinds env) '(:build :probe)))))

(deftest issue-567-a-changed-client-tree-probes-the-image
  (%with-image-env (env)
    (ok (%saved-image env "--version"))
    (%clear-calls env)
    (ensure-directories-exist (merge-pathnames "babel-0.5.0/" (%env-tree env)))
    (ok (%saved-image env "--version"))
    (ok (equal (%kinds env) '(:probe)) (format nil "~s" (%kinds env)))
    (%clear-calls env)
    (ok (%saved-image env "--version"))
    (ok (null (%calls env)) "the new stamp holds")))

(deftest an-image-that-does-not-start-is-rebuilt-once
  (%with-image-env (env)
    (ok (%saved-image env "--version"))
    (%clear-calls env)
    (ensure-directories-exist (merge-pathnames "babel-0.5.0/" (%env-tree env)))
    ;; the stamp's probe fails, so does the one under the lock; the new image starts
    (setf (%env-probes env) (list 1 1 0))
    (multiple-value-bind (plan said) (%saved-image env "--version")
      (ok plan said)
      (ok (equal (%kinds env) '(:probe :probe :build :probe)) (format nil "~s" (%kinds env))))
    (%clear-calls env)
    (ok (%saved-image env "--version"))
    (ok (null (%calls env)))))

(deftest issue-567-another-client-tree-rebuilds-the-image
  (%with-image-env (env)
    ;; the client named alone, its dependencies in the tree
    (%setenv "CL_REPOSITORY_CLIENT_DIR" (uiop:native-namestring (%env-client env)))
    (ok (%saved-image env "--version"))
    (%clear-calls env)
    (let ((other (merge-pathnames "other-tree/" (%env-root env))))
      (ensure-directories-exist (merge-pathnames "alexandria-1.0/" other))
      (%setenv "CL_REPOSITORY_DEST" (uiop:native-namestring other))
      (multiple-value-bind (plan said) (%saved-image env "--version")
        (ok plan)
        (ok (search "rebuilding the saved image" said) said)
        (ok (equal (%kinds env) '(:build :probe)) (format nil "~s" (%kinds env)))))))

(deftest issue-567-an-edited-client-source-rebuilds-the-image
  (%with-image-env (env)
    (ok (%saved-image env "--version"))
    (%clear-calls env)
    ;; file dates are whole seconds
    (sleep 1.1)
    (%write (merge-pathnames "src/client/a.lisp" (%env-client env)) ";; edited")
    (multiple-value-bind (plan said) (%saved-image env "--version")
      (ok plan)
      (ok (search "rebuilding the saved image" said) said)
      (ok (equal (%kinds env) '(:build :probe)) (format nil "~s" (%kinds env))))))

(deftest a-build-waits-for-the-lock
  (%with-image-env (env)
    (let* ((plan (%call "image-plan" (%env-copy env) '("--version")))
           (waits 0))
      (%write (getf plan :lock) "another process builds")
      (setf (%env-on-pause env)
            (lambda ()
              (incf waits)
              (delete-file (getf plan :lock))))
      (multiple-value-bind (plan said) (%saved-image env "--version")
        (ok plan)
        (ok (= waits 1))
        (ok (search "waiting for another build" said) said)
        (ok (equal (%kinds env) '(:build :probe)))))))

(deftest the-image-another-process-built-is-used
  (%with-image-env (env)
    (let ((plan (%call "image-plan" (%env-copy env) '("--version"))))
      (%write (getf plan :lock) "another process builds")
      (setf (%env-on-pause env)
            (lambda ()
              ;; the other process finishes: image, build record, no lock
              (%write (getf plan :image) "an image")
              (%write (getf plan :built) (%call "image-key" plan))
              (delete-file (getf plan :lock))))
      (ok (%saved-image env "--version"))
      (ok (equal (%kinds env) '(:probe)) (format nil "~s" (%kinds env))))))

(deftest issue-590-a-copied-script-finds-the-client-and-its-helper-files
  (%with-env (env)
    (let ((copy (%env-copy env))
          (lock (merge-pathnames "roswell/fasl-lock.lisp" (%env-client env))))
      (ok (%same-file-p (%call "client-tree" copy) (%env-client env))
          "with CL_REPOSITORY_DEST the client is its newest cl-oci-<version>/, not the tree")
      (multiple-value-bind (client dest) (%call "client-and-dest" copy)
        (ok (%same-file-p client (%env-client env)))
        (ok (%same-file-p dest (%env-tree env))))
      (ok (%same-file-p (%call "helper-file" "fasl-lock.lisp" copy) lock)
          "the copy has no file beside it: the client's roswell/ has")
      (ng (%call "helper-file" "no-such-file.lisp" copy))
      (let ((beside (%write (merge-pathnames "fasl-lock.lisp" copy) ";; beside the script")))
        (ok (%same-file-p (%call "helper-file" "fasl-lock.lisp" copy) beside)
            "a file beside the script comes first"))
      ;; a newer client in the tree is the one found
      (%write (merge-pathnames "cl-oci-9.10.0/cl-repository-client.asd" (%env-tree env)) ";;")
      (ok (%same-file-p (%call "client-tree" copy)
                        (merge-pathnames "cl-oci-9.10.0/" (%env-tree env)))))))

(deftest the-real-image-answers-as-the-script-does
  "Windows, where the sh launcher's real case does not run: Roswell runs this
   checkout's script, which builds the real image over the running client's
   dest. The image prints the script's version line and starts faster."
  #+(and sbcl (or windows win32 mswindows))
  (let ((dest (uiop:getenv "CL_REPOSITORY_DEST")))
    (if (not (and dest (plusp (length dest)) (uiop:directory-exists-p dest)))
        (skip "needs CL_REPOSITORY_DEST (the running client's dependencies)")
        (progn
          (%load-launch)
          (let* ((root (uiop:ensure-directory-pathname
                        (merge-pathnames (format nil "cl-repo-real-script-image-~36r/"
                                                 (random (expt 36 8) (make-random-state t)))
                                         (uiop:temporary-directory))))
                 (images (merge-pathnames "images/" root))
                 (out (merge-pathnames "out.txt" root)))
            (ensure-directories-exist images)
            (flet ((run (&rest environment)
                     ;; exit code, output (stdout and stderr), seconds
                     (let* ((start (get-internal-real-time))
                            (code (%call "run-command"
                                         (list "ros" "+Q" "--" (uiop:native-namestring (%script))
                                               "--version")
                                         :input nil :output out
                                         :environment
                                         (list* (cons "CL_REPO_IMAGE_DIR" (uiop:native-namestring images))
                                                '("CL_REPO_SCRIPT" . "")
                                                '("CL_REPOSITORY_CLIENT_DIR" . "")
                                                environment))))
                       (values code
                               (uiop:read-file-lines out)
                               (/ (- (get-internal-real-time) start)
                                  (float internal-time-units-per-second))))))
              (unwind-protect
                   (multiple-value-bind (code lines) (run '("CL_REPO_IMAGE" . ""))
                     (ok (eql code 0) (format nil "~{~a~^ / ~}" lines))
                     (ok (directory (merge-pathnames "**/cl-repo-ros.exe" images))
                         "an image was saved")
                     (let ((version (car (last lines))))
                       (ok (uiop:string-prefix-p "cl-repo " version) version)
                       (multiple-value-bind (code2 lines2 image-seconds) (run '("CL_REPO_IMAGE" . ""))
                         (ok (eql code2 0))
                         (ok (equal (car (last lines2)) version)
                             (format nil "the image prints the same version line: ~s" lines2))
                         (multiple-value-bind (code3 lines3 script-seconds) (run '("CL_REPO_IMAGE" . "0"))
                           (ok (eql code3 0))
                           (ok (equal (car (last lines3)) version)
                               "the script prints the same version line")
                           (ok (< image-seconds script-seconds)
                               (format nil "image ~,2f s, script ~,2f s"
                                       image-seconds script-seconds))))))
                (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore)))))))
  #-(and sbcl (or windows win32 mswindows))
  (skip "the script's own image: its real build is checked on Windows"))
