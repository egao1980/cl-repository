;;;; One fasl root, many images: a compile holds its fasl's lock.
;;;;
;;;; Loaded as source, once ASDF is loaded, into every image cl-repo starts:
;;;; the client (cl-repo.ros), the fresh image of `cl-repo test` and the Lisp
;;;; of `cl-repo run` / `cl-repo ros`. They share one fasl root,
;;;; <XDG_CACHE_HOME>/common-lisp/cl-repo/<key>/ (fasl-key.lisp), and two of them compiling
;;;; the same file there killed each other's load (cl-repository#162). UIOP's
;;;; COMPILE-FILE* deletes the fasl, renames its staging file over it, then
;;;; takes its TRUENAME, and ASDF loads it. Another image's delete lands in
;;;; between: "Couldn't load …fasl: file does not exist", "Failed to find the
;;;; TRUENAME". The staging names are not the cause: GET-TEMPORARY-FILE
;;;; creates each one exclusively.
;;;;
;;;; Here each compile-op of a Lisp file holds an exclusive flock(2) on
;;;; <fasl>.lock beside its fasl, and each load-op a shared one, so no image
;;;; opens a fasl while another replaces it. The kernel drops a lock with its
;;;; process. SBCL and CCL off Windows (#173); on other Lisps the methods
;;;; run their operation unlocked. Nothing is printed: stdout of `cl-repo run` is the
;;;; command's (#130). An image that enters the debugger while it holds
;;;; locks (a REPL whose load signals) unlocks them first, so the other
;;;; images do not wait on it while it sits there.

(defpackage :cl-repo-fasl-lock
  (:use :cl)
  (:export #:call-with-fasl-lock #:fasl-lock-file))

(in-package :cl-repo-fasl-lock)

(defvar *held* '()
  "The locks this thread holds, innermost first: (lock-file . stream). A
   nested compile or load of the same fasl takes no second lock: flock would
   make it wait on the first.")

#+(and sbcl (not win32))
(defun flock (fd operation)
  "flock(2) FD with OPERATION (1 shared, 2 exclusive), again when a signal
   interrupts the wait. → T when the lock is taken."
  (loop
    (when (zerop (sb-alien:alien-funcall
                  (sb-alien:extern-alien "flock" (function sb-alien:int sb-alien:int sb-alien:int))
                  fd operation))
      (return t))
    (unless (= (sb-alien:get-errno) sb-unix:eintr)
      (return nil))))

#+(and ccl (not windows))
(defun flock (fd operation)
  "flock(2) FD with OPERATION through CCL's FFI, again when a signal
   interrupts the wait (EINTR, 4). → T when the lock is taken."
  (loop
    (when (zerop (ccl:external-call "flock" :int fd :int operation :int))
      (return t))
    (unless (= (abs (ccl::%get-errno)) 4)
      (return nil))))

(defun stream-fd (stream)
  "The file descriptor of the open file STREAM."
  #+sbcl (sb-sys:fd-stream-fd stream)
  #+ccl (ccl::stream-device stream :output)
  #-(or sbcl ccl) (declare (ignore stream)))

(defun fasl-lock-file (fasl)
  "The lock file of FASL: <FASL>.lock, beside it."
  (let ((file (uiop:physicalize-pathname fasl)))
    (make-pathname :name (file-namestring file) :type "lock" :version nil :defaults file)))

#+(or (and sbcl (not win32)) (and ccl (not windows)))
(defun letting-go-debugger-hook (previous)
  "An SB-EXT:*INVOKE-DEBUGGER-HOOK* that unlocks every lock of *HELD* (the
   locks of the thread entering the debugger), then calls PREVIOUS, the hook
   it replaces (Swank's, or the one of --disable-debugger), if any. An image
   in the debugger inside a compile or load (a REPL whose load signals, or a
   BREAK) would else hold off every image that compiles or loads that fasl
   for as long as it sits there, and they print nothing. ASDF's restarts
   (retry, try-recompiling, accept) leave the compile or load, and a retry
   takes the lock again. A restart inside it, such as CONTINUE of a CERROR,
   goes on unlocked. The streams stay open until CALL-WITH-FASL-LOCK
   returns."
  (lambda (condition hook)
    (declare (ignore hook))
    (dolist (held *held*)
      (when (open-stream-p (cdr held))
        ;; LOCK_UN
        (flock (stream-fd (cdr held)) 8)))
    (when previous
      (funcall previous condition previous))))

(defun call-with-fasl-lock (fasl exclusive thunk)
  "Call THUNK holding a flock(2) on FASL's lock file (FASL-LOCK-FILE):
   exclusive when EXCLUSIVE, else shared. The debugger lets the lock go
   (LETTING-GO-DEBUGGER-HOOK). THUNK runs unlocked when FASL is NIL, on a
   Lisp without flock, when the lock file cannot be opened (a read-only
   output directory) or when it cannot be locked (a file system without
   flock)."
  #-(or (and sbcl (not win32)) (and ccl (not windows)))
  (declare (ignore fasl exclusive))
  #-(or (and sbcl (not win32)) (and ccl (not windows)))
  (funcall thunk)
  #+(or (and sbcl (not win32)) (and ccl (not windows)))
  (let ((lock (and fasl (fasl-lock-file fasl))))
    (if (or (null lock) (assoc lock *held* :test #'equal))
        (funcall thunk)
        (let ((stream (handler-case
                          (progn (ensure-directories-exist lock)
                            (open lock :direction :output :if-exists :append
                                       :if-does-not-exist :create))
                        (file-error () nil))))
          (if (null stream)
              (funcall thunk)
              (unwind-protect
                  (let ((*held* (acons lock stream *held*))
                        #+sbcl
                        (sb-ext:*invoke-debugger-hook*
                          (letting-go-debugger-hook sb-ext:*invoke-debugger-hook*))
                        #+ccl
                        (*debugger-hook* (letting-go-debugger-hook *debugger-hook*)))
                    (flock (stream-fd stream) (if exclusive 2 1))
                    (funcall thunk))
                ;; closing the descriptor releases the lock
                (close stream)))))))

(defun compiled-since-planned-p (o c)
  "Whether the compile of C by O is done now: its output files are up to
   date with its source and with what this image has done of its
   dependencies. That is ASDF's own test, COMPUTE-ACTION-STAMP, here against
   this image rather than the plan; a forced compile fails it. The session
   keeps the stamp each file had when it was planned (a missing fasl: NIL),
   so the output files' stamps are read again first: another image may have
   written them since. NIL outside an ASDF session (ASDF 3.3 and later have
   them) and when the test signals an error, so the compile then runs."
  (let ((session (and (find-package "ASDF/SESSION")
                      (find-symbol "*ASDF-SESSION*" "ASDF/SESSION")))
        (register (and (find-package "ASDF/SESSION")
                       (find-symbol "REGISTER-FILE-STAMP" "ASDF/SESSION"))))
    (and session register (boundp session) (symbol-value session)
         (ignore-errors
           (dolist (file (asdf:output-files o c))
             (when file (funcall register file)))
           (nth-value 1 (asdf/action:compute-action-stamp nil o c))))))

(defmethod asdf:perform :around ((o asdf:compile-op) (c asdf:cl-source-file))
  "Compile C while no other image compiles or loads its fasl. When the fasl
   is up to date once the lock is held, another image compiled it after
   this one planned the compile, often while this one waited on the lock:
   C is marked done and not compiled again, as ASDF does with an up-to-date
   fasl. A second compile would make the fasl newer than the stamp that the
   images which loaded it hold, and their next ASDF session would recompile
   the files downstream of it into packages that already exist
   (cl-repository#162)."
  (call-with-fasl-lock (first (asdf:output-files o c)) t
                       (lambda ()
                         (if (compiled-since-planned-p o c)
                             (asdf/action:mark-operation-done o c)
                             (call-next-method)))))

(defmethod asdf:perform :around ((o asdf:load-op) (c asdf:cl-source-file))
  "Load C's fasl while no other image replaces it."
  (call-with-fasl-lock (first (asdf:input-files o c)) nil (lambda () (call-next-method))))

;;; A dependency that switches install (cl-repository#431). Fasls are kept
;;; by source path, and ASDF compares timestamps only. cl+ssl compiled
;;; against a stale copy of cffi (its macros expanded into cl+ssl's fasls)
;;; stayed so when cffi resolved to its own install again: that install's
;;; fasls were older than cl+ssl's. Each image records, in the fasl root,
;;; the .asd each primary system was last defined from. When it changes, the
;;; fasls of the systems that .asd defines are deleted: they compile again,
;;; and ASDF recompiles their dependents after them.

(defun cl-repo-fasl-root ()
  "cl-repo's fasl root when this image compiles into it, else NIL."
  (let ((fn (and (find-package "CL-REPO-FASL-KEY")
                 (find-symbol "FASL-ROOT" "CL-REPO-FASL-KEY"))))
    (and fn (fboundp fn) (funcall fn))))

(defun install-record-file (root name)
  "The file in the fasl ROOT that names the .asd system NAME was last
   defined from."
  (merge-pathnames (make-pathname :directory '(:relative "installs") :name name :type "install")
                   root))

(defun read-install-record (file)
  (with-open-file (in file :if-does-not-exist nil)
    (and in (read-line in nil))))

(defun write-install-record (file asd)
  (ensure-directories-exist file)
  (with-open-file (out file :direction :output :if-exists :supersede)
    (write-line asd out)))

(defun asd-systems (asd)
  "The registered systems defined from the .asd file ASD."
  (loop for name in (asdf:registered-systems)
        for system = (asdf:registered-system name)
        when (and system (equal (asdf:system-source-file system) asd))
          collect system))

(defun component-files (component)
  "COMPONENT and the source files below it."
  (if (typep component 'asdf:parent-component)
      (loop for child in (asdf:component-children component)
            append (component-files child))
      (and (typep component 'asdf:source-file) (list component))))

(defun forget-compiled-files (asd root)
  "Delete the compile outputs under ROOT of every source file of the systems
   ASD defines, each under its fasl's lock."
  (let ((compile (asdf:make-operation 'asdf:compile-op)))
    (dolist (system (asd-systems asd))
      (dolist (file (component-files system))
        (dolist (out (ignore-errors (asdf:output-files compile file)))
          (when (and out (uiop:subpathp out root) (probe-file out))
            (call-with-fasl-lock out t (lambda () (uiop:delete-file-if-exists out)))))))))

(defun note-system-install (system)
  "Record the .asd SYSTEM (a primary system) was defined from. When another
   .asd defined it last time, forget its compiled files first
   (FORGET-COMPILED-FILES). Only for systems whose fasls go to cl-repo's
   fasl root; never signals."
  (ignore-errors
    (let* ((asd (asdf:system-source-file system))
           (root (cl-repo-fasl-root))
           (name (asdf:component-name system)))
      (when (and asd root
                 (equal name (asdf:primary-system-name name))
                 (uiop:subpathp (asdf:apply-output-translations asd) root))
        (let* ((record (install-record-file root name))
               (now (namestring asd))
               (before (read-install-record record)))
          (unless (equal before now)
            (when before
              (forget-compiled-files asd root))
            (write-install-record record now)))))))

(let ((define-op (find-symbol "DEFINE-OP" "ASDF")))
  ;; ASDF 3.3 and later define a system by DEFINE-OP
  (when define-op
    (eval `(defmethod asdf:perform :after ((o ,define-op) (s asdf:system))
             "Note the install the .asd of S came from (NOTE-SYSTEM-INSTALL)."
             (note-system-install s)))))
