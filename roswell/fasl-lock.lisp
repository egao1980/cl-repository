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
;;; fasls were older than cl+ssl's. Each system records, beside its .asd's
;;; fasls, the .asd each of its dependencies came from. When a dependency
;;; comes from another .asd than recorded, the system's files compile again,
;;; and ASDF recompiles its dependents after them.
;;;
;;; The record belongs to the install of the system (its .asd path), not to
;;; its name: two stores (the client tree, a project's store) each keep
;;; their own fasls and records, and using them in turn compiles nothing
;;; (cl-repository#435).

(defun cl-repo-fasl-root ()
  "cl-repo's fasl root when this image compiles into it, else NIL."
  (let ((fn (and (find-package "CL-REPO-FASL-KEY")
                 (find-symbol "FASL-ROOT" "CL-REPO-FASL-KEY"))))
    (and fn (fboundp fn) (funcall fn))))

(defun dependency-names (spec)
  "The system names a :DEPENDS-ON entry SPEC names: a name, (:VERSION NAME
   ...), (:FEATURE FEATURE SPEC) when FEATURE holds. (:REQUIRE ...) and
   anything else name none."
  (cond ((or (stringp spec) (symbolp spec)) (list (asdf:coerce-name spec)))
        ((and (consp spec) (eq (first spec) :version)) (dependency-names (second spec)))
        ((and (consp spec) (eq (first spec) :feature))
         (and (uiop:featurep (second spec)) (dependency-names (third spec))))
        (t nil)))

(defun dependency-sources (system)
  "One line per dependency of SYSTEM, sorted: its name and the .asd the
   image defined it from (NIL when not defined)."
  (let ((names (remove-duplicates
                (mapcan #'dependency-names
                        (append (asdf:system-defsystem-depends-on system)
                                (asdf:system-depends-on system)))
                :test #'equal)))
    (sort (loop for name in names
                for dep = (asdf:registered-system name)
                collect (format nil "~a ~a" name
                                (let ((asd (and dep (asdf:system-source-file dep))))
                                  (and asd (namestring asd)))))
          #'string<)))

(defun dependency-record-file (system)
  "The file that records what SYSTEM's fasls were compiled against: beside
   the translated .asd in cl-repo's fasl root. NIL when SYSTEM has no .asd
   or its fasls go elsewhere."
  (let ((asd (asdf:system-source-file system))
        (root (cl-repo-fasl-root)))
    (when (and asd root)
      (let ((out (asdf:apply-output-translations asd)))
        (when (uiop:subpathp out root)
          (make-pathname :name (format nil "~a--~a" (pathname-name asd)
                                       (substitute #\- #\/ (asdf:component-name system)))
                         :type "deps" :version nil :defaults out))))))

(defun read-dependency-record (file)
  (with-open-file (in file :if-does-not-exist nil)
    (and in (loop for line = (read-line in nil) while line collect line))))

(defun write-dependency-record (file lines)
  (ensure-directories-exist file)
  (with-open-file (out file :direction :output :if-exists :supersede)
    (dolist (line lines) (write-line line out))))

(defvar *dependency-checks* (make-hash-table :test 'eq)
  "SYSTEM -> (session . switched-p): DEPENDENCIES-SWITCHED-P's answer, once
   per ASDF session.")

(defun current-session ()
  "ASDF's session object, or NIL outside one (or before ASDF 3.3)."
  (let ((session (and (find-package "ASDF/SESSION")
                      (find-symbol "*ASDF-SESSION*" "ASDF/SESSION"))))
    (and session (boundp session) (symbol-value session))))

(defun dependencies-switched-p (system)
  "True when SYSTEM's record names other .asd files for its dependencies
   than this image defined them from. No record: one is written, and NIL.
   Never signals."
  (let ((session (current-session))
        (cached (gethash system *dependency-checks*)))
    (if (and cached session (eq (car cached) session))
        (cdr cached)
        (let ((switched
                (ignore-errors
                  (let ((file (dependency-record-file system)))
                    (when file
                      (let ((now (dependency-sources system))
                            (before (read-dependency-record file)))
                        (cond ((null before) (write-dependency-record file now) nil)
                              (t (not (equal before now))))))))))
          (setf (gethash system *dependency-checks*) (cons session switched))
          switched))))

(defmethod asdf/action:compute-action-stamp :around (plan (o asdf:compile-op) (c asdf:cl-source-file) &key just-done)
  "A file of a system whose dependencies switched install
   (DEPENDENCIES-SWITCHED-P) is not done: it compiles again."
  (declare (ignore plan))
  (if (and (not just-done) (dependencies-switched-p (asdf:component-system c)))
      (values nil nil)
      (call-next-method)))

(defmethod asdf:perform :after ((o asdf:load-op) (s asdf:system))
  "S is compiled and loaded: when its dependencies had switched install,
   record the installs it uses now."
  (when (dependencies-switched-p s)
    (ignore-errors
      (let ((file (dependency-record-file s)))
        (when file
          (write-dependency-record file (dependency-sources s))
          (remhash s *dependency-checks*))))))
