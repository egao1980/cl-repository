;;;; cl-repo hosted by Miser, without Roswell (#630).
;;;;
;;;; roswell/cl-repo runs `miser -- miser-host.lisp <cl-repo.ros> <args…>` when
;;;; CL_REPO_HOST_LISP names a Miser executable. This file gives cl-repo.ros the
;;;; few names it uses of Roswell's ROS package, loads the script and calls its
;;;; MAIN, as Roswell does for the other Lisps. With CL_REPO_SAVE_IMAGE=<path>
;;;; it saves the loaded client as an executable there instead (#535).
;;;; Plain CL and Miser: it runs before any system loads.

(require "miser-ffi")

;; After the module: with ASDF there, REQUIRE would look for it in the
;; user's whole source registry.
(require "asdf")

(defpackage :ros
  (:use :cl)
  (:export #:*argv* #:ensure-asdf #:opt #:quit))

(defpackage :cl-repo-miser-host
  (:use :cl))

(in-package :ros)

(defvar *argv* nil
  "The command line after the script's name.")

(defun ensure-asdf ()
  "ASDF is there by the time the script asks."
  t)

(defun opt (name)
  "Roswell's options: none here."
  (declare (ignore name))
  nil)

(defun quit (&optional (code 0))
  (uiop:quit code))

(in-package :cl-repo-miser-host)

(defun clear-exception-ports ()
  "macOS: a parent's crash reporter (Zed) leaves its Mach exception port in
   the processes it starts, and an SBCL with it spins on its first trap. The
   Lisps cl-repo starts inherit this process's ports, so clear them: the call
   and constants of roswell/cl-repo's -e form, keep the two in step."
  #+darwin
  (miser-ffi:foreign-call
   (miser-ffi:foreign-symbol-pointer "task_set_exception_ports")
   (miser-ffi:make-foreign-signature :int '(:uint32 :uint32 :uint32 :int :int))
   (miser-ffi:foreign-ref (miser-ffi:foreign-symbol-pointer "mach_task_self_") :uint32)
   #x7e 0 1 #+arm64 5 #-arm64 13))

(defun load-script (script)
  "Load SCRIPT, a .ros file. Its first line is for the shell, not for Lisp."
  (with-open-file (in script)
    (read-line in)
    (load in :verbose nil :print nil)))

(defun run (args)
  "Run cl-repo's command line ARGS and leave with its exit code: 130 after
   Ctrl-C, as with SBCL."
  (setf ros:*argv* args)
  (handler-case (apply #'uiop:symbol-call :ros.script.cl-repo '#:main args)
    (miser-sys:interactive-interrupt () (ros:quit 130)))
  (ros:quit 0))

(defun reload-libraries ()
  "Miser closes the foreign libraries of a saved image: CFFI opens the ones
   it had again, by the same paths. Not cl-stack-ssl's: its own hook has opened
   them by now, before any other, and closing them would bind the TLS functions
   to the system LibreSSL that Security.framework brings in."
  (let ((open (uiop:symbol-call :cl-stack-ssl/paths '#:overlay-libraries)))
    (uiop:symbol-call :cffi '#:reload-foreign-libraries
                      :test (lambda (name)
                              (and (uiop:symbol-call :cffi '#:foreign-library-loaded-p name)
                                   (not (member name open)))))))

(defun image-toplevel ()
  "A saved image's start: what loading the script does for a script run. The
   libraries are open before the restore hooks use them."
  (clear-exception-ports)
  (reload-libraries)
  (uiop:call-image-restore-hook)
  (uiop:symbol-call :cl-repo-launch '#:setup
                    (symbol-value (uiop:find-symbol* '#:*script* :cl-repo-launch)))
  (run (miser-sys:program-arguments)))

(defun save-image (path)
  "Save this process, the loaded client, as an executable at PATH. Does not
   return."
  (uiop:symbol-call :process-protocol '#:unset-environment-variable "CL_REPO_SAVE_IMAGE")
  (uiop:call-image-dump-hook)
  (finish-output *standard-output*)
  (finish-output *error-output*)
  (miser-exe:save-executable path :toplevel 'image-toplevel))

(destructuring-bind (script &rest args) (miser-sys:program-arguments)
  (clear-exception-ports)
  (load-script (uiop:parse-native-namestring script))
  (let ((image (uiop:getenv "CL_REPO_SAVE_IMAGE")))
    (if (and image (plusp (length image)))
        (save-image image)
        (run args))))
