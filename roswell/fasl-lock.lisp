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
;;;; Here each compile-op of a Lisp file holds an exclusive lock on
;;;; <fasl>.lock beside its fasl, and each load-op a shared one, so no image
;;;; opens a fasl while another replaces it. The kernel drops a lock with its
;;;; process. SBCL, CCL, ECL (flock), SBCL and CCL on Windows (LockFileEx)
;;;; and ABCL (FileChannel#lock), #173; on other Lisps the methods run their
;;;; operation unlocked. Nothing is printed: stdout of `cl-repo run` is the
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

;;; The lock of a fasl, per platform. OPEN-LOCK opens the lock file and
;;; returns a token (NIL: no lock on this Lisp), TAKE-LOCK waits for the
;;; lock (shared or exclusive) and is T when it holds it, DROP-LOCK lets it
;;; go and keeps the file open, CLOSE-LOCK closes the file, which lets it go
;;; too. The kernel drops a lock with its process.
;;;
;;; - SBCL, CCL, ECL, Miser off Windows: flock(2) on the fd of an open stream.
;;; - SBCL, CCL on Windows: LockFileEx on a CreateFileW handle.
;;; - ABCL: java.nio FileChannel#lock (fcntl locks off Windows, LockFileEx
;;;   on it).
;;;
;;; ABCL's fcntl lock does not keep off a flock, but images that share a
;;; fasl root run the same Lisp (fasl-key.lisp): each keeps off its own kind.

#+(and ecl dffi (not windows))
(defvar *c-functions* (make-hash-table :test 'equal)
  "C function name -> its address, for C-CALL.")

#+(and ecl dffi (not windows))
(defun c-call (name return arg-types args)
  "Call the C function NAME through ECL's dynamic FFI. FFI:C-INLINE and
   FFI:DEF-FUNCTION work only in compiled code, and this file is loaded as
   source. macOS finds libc symbols once libSystem is loaded as a module."
  (let ((address
          (or (gethash name *c-functions*)
              (setf (gethash name *c-functions*)
                    (let ((symbol (coerce name 'base-string)))
                      (or (ignore-errors (si:find-foreign-symbol symbol :default :pointer-void 0))
                          (progn
                            (dolist (lib '("/usr/lib/libSystem.B.dylib" "libc.so.6" "libc.so"))
                              (ignore-errors (si:load-foreign-module lib)))
                            (si:find-foreign-symbol symbol :default :pointer-void 0))))))))
    (si:call-cfun address return arg-types args)))

#+(or (and sbcl (not win32)) (and ccl (not windows)) (and ecl dffi (not windows)))
(progn
  (defun errno ()
    "errno of the last C call of this thread."
    #+sbcl (sb-alien:get-errno)
    #+ccl (abs (ccl::%get-errno))
    #+ecl (si:foreign-data-ref-elt
           (si:foreign-data-recast
            (c-call #+linux "__errno_location" #-linux "__error" :pointer-void '() '())
            4 :int)
           0 :int))

  (defun flock (fd operation)
    "flock(2) FD with OPERATION (1 shared, 2 exclusive, 8 unlock), again
     when a signal interrupts the wait (EINTR, 4). → T when it is done."
    (loop
      (when (zerop #+sbcl (sb-alien:alien-funcall
                           (sb-alien:extern-alien "flock" (function sb-alien:int sb-alien:int sb-alien:int))
                           fd operation)
                   #+ccl (ccl:external-call "flock" :int fd :int operation :int)
                   #+ecl (c-call "flock" :int '(:int :int) (list fd operation)))
        (return t))
      (unless (= (errno) 4)
        (return nil))))

  (defun stream-fd (stream)
    "The file descriptor of the open file STREAM."
    #+sbcl (sb-sys:fd-stream-fd stream)
    #+ccl (ccl::stream-device stream :output)
    #+ecl (ext:file-stream-fd stream))

  (defun open-lock (file)
    "FILE open for output: the token is the stream."
    (open file :direction :output :if-exists :append :if-does-not-exist :create))

  (defun take-lock (stream exclusive)
    (flock (stream-fd stream) (if exclusive 2 1)))

  (defun drop-lock (stream)
    (when (open-stream-p stream)
      (flock (stream-fd stream) 8)))

  (defun close-lock (stream)
    (close stream)))

#+(or (and sbcl win32) (and ccl windows))
(progn
  (defun utf-16-units (string)
    "The UTF-16 code units of STRING."
    (loop for char across string
          for code = (char-code char)
          if (< code #x10000)
            collect code
          else
            append (let ((v (- code #x10000)))
                     (list (+ #xD800 (ash v -10)) (+ #xDC00 (ldb (byte 10 0) v))))))

  ;; CreateFileW: GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | WRITE |
  ;; DELETE, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL. LockFileEx and
  ;; UnlockFileEx: one byte at offset 0, a zeroed OVERLAPPED (32 bytes), so
  ;; the call waits; flag 2 is LOCKFILE_EXCLUSIVE_LOCK.
  #+sbcl
  (progn
    (defun open-lock (file)
      "A CreateFileW handle of FILE (an integer), or NIL."
      (let* ((units (utf-16-units (uiop:native-namestring file)))
             (n (length units))
             (path (sb-alien:make-alien (sb-alien:unsigned 16) (1+ n))))
        (unwind-protect
             (progn
               (loop for unit in units for i from 0
                     do (setf (sb-alien:deref path i) unit))
               (setf (sb-alien:deref path n) 0)
               (let ((handle (sb-alien:alien-funcall
                              (sb-alien:extern-alien
                               "CreateFileW"
                               (function (sb-alien:unsigned 64) (* (sb-alien:unsigned 16))
                                         (sb-alien:unsigned 32) (sb-alien:unsigned 32)
                                         (sb-alien:unsigned 64) (sb-alien:unsigned 32)
                                         (sb-alien:unsigned 32) (sb-alien:unsigned 64)))
                              path #xC0000000 7 0 4 #x80 0)))
                 (and (/= handle 0) (/= handle (ldb (byte 64 0) -1)) handle)))
          (sb-alien:free-alien path))))

    (defun take-lock (handle exclusive)
      (sb-alien:with-alien ((overlapped (array (sb-alien:unsigned 64) 4)))
        (dotimes (i 4) (setf (sb-alien:deref overlapped i) 0))
        (/= 0 (sb-alien:alien-funcall
               (sb-alien:extern-alien
                "LockFileEx"
                (function sb-alien:int (sb-alien:unsigned 64) (sb-alien:unsigned 32)
                          (sb-alien:unsigned 32) (sb-alien:unsigned 32) (sb-alien:unsigned 32)
                          (* (array (sb-alien:unsigned 64) 4))))
               handle (if exclusive 2 0) 0 1 0 (sb-alien:addr overlapped)))))

    (defun drop-lock (handle)
      (sb-alien:with-alien ((overlapped (array (sb-alien:unsigned 64) 4)))
        (dotimes (i 4) (setf (sb-alien:deref overlapped i) 0))
        (/= 0 (sb-alien:alien-funcall
               (sb-alien:extern-alien
                "UnlockFileEx"
                (function sb-alien:int (sb-alien:unsigned 64) (sb-alien:unsigned 32)
                          (sb-alien:unsigned 32) (sb-alien:unsigned 32)
                          (* (array (sb-alien:unsigned 64) 4))))
               handle 0 1 0 (sb-alien:addr overlapped)))))

    (defun close-lock (handle)
      (sb-alien:alien-funcall
       (sb-alien:extern-alien "CloseHandle" (function sb-alien:int (sb-alien:unsigned 64)))
       handle)))

  #+ccl
  (progn
    (defun open-lock (file)
      "A CreateFileW handle of FILE (an integer), or NIL."
      (let* ((units (utf-16-units (uiop:native-namestring file)))
             (n (length units)))
        (ccl:%stack-block ((path (* 2 (1+ n))))
                          (loop for unit in units for i from 0
                                do (setf (ccl:%get-unsigned-word path (* 2 i)) unit))
                          (setf (ccl:%get-unsigned-word path (* 2 n)) 0)
                          (let ((handle (ccl:%ptr-to-int
                                         (ccl:external-call "CreateFileW" :address path
                                                                          :unsigned-fullword #xC0000000 :unsigned-fullword 7
                                                                          :address (ccl:%null-ptr) :unsigned-fullword 4
                                                                          :unsigned-fullword #x80 :address (ccl:%null-ptr)
                                                                          :address))))
                            (and (/= handle 0) (/= handle (ldb (byte 64 0) -1)) handle)))))

    (defun take-lock (handle exclusive)
      (ccl:%stack-block ((overlapped 32))
                        (dotimes (i 32) (setf (ccl:%get-unsigned-byte overlapped i) 0))
                        (/= 0 (ccl:external-call "LockFileEx" :address (ccl:%int-to-ptr handle)
                                                              :unsigned-fullword (if exclusive 2 0) :unsigned-fullword 0
                                                              :unsigned-fullword 1 :unsigned-fullword 0
                                                              :address overlapped :signed-fullword))))

    (defun drop-lock (handle)
      (ccl:%stack-block ((overlapped 32))
                        (dotimes (i 32) (setf (ccl:%get-unsigned-byte overlapped i) 0))
                        (/= 0 (ccl:external-call "UnlockFileEx" :address (ccl:%int-to-ptr handle)
                                                                :unsigned-fullword 0 :unsigned-fullword 1 :unsigned-fullword 0
                                                                :address overlapped :signed-fullword))))

    (defun close-lock (handle)
      (ccl:external-call "CloseHandle" :address (ccl:%int-to-ptr handle) :signed-fullword))))

#+(and miser (not windows))
(require "miser-ffi")

#+(and miser (not windows))
(progn
  (defun c-call (name return arg-types &rest args)
    "Call the C function NAME."
    (apply #'miser-ffi:foreign-call (miser-ffi:foreign-symbol-pointer name)
           (miser-ffi:make-foreign-signature return arg-types) args))

  (defun open-lock (file)
    "FILE open for appending: the token is a C FILE pointer, or NIL. fopen,
     because open(2) takes its mode as a variadic argument; \"e\" closes the
     file in the processes this image starts, which would else keep the lock."
    (miser-ffi:with-vector-data-pointer (path (coerce (uiop:native-namestring file) 'simple-string))
      (miser-ffi:with-vector-data-pointer (mode (coerce "ae" 'simple-string))
        (let ((stream (c-call "fopen" :pointer '(:pointer :pointer) path mode)))
          (if (miser-ffi:null-pointer-p stream) nil stream)))))

  (defun flock (stream operation)
    "As for SBCL above, on the descriptor of STREAM, a FILE pointer."
    (let ((fd (c-call "fileno" :int '(:pointer) stream)))
      (loop
        (when (zerop (c-call "flock" :int '(:int :int) fd operation))
          (return t))
        (unless (= (miser-ffi:foreign-last-error) 4)
          (return nil)))))

  (defun take-lock (stream exclusive)
    (flock stream (if exclusive 2 1)))

  (defun drop-lock (stream)
    (flock stream 8))

  (defun close-lock (stream)
    (c-call "fclose" :int '(:pointer) stream)))

#+abcl
(progn
  (defun open-lock (file)
    "(RandomAccessFile . FileLock or NIL) of FILE."
    (cons (java:jnew "java.io.RandomAccessFile" (uiop:native-namestring file) "rw") nil))

  (defun take-lock (token exclusive)
    "FileChannel#lock: the whole file, shared unless EXCLUSIVE. Another
     thread of this JVM that holds it makes the call signal
     OverlappingFileLockException: wait for it here."
    (let ((channel (java:jcall "getChannel" (car token))))
      (loop
        (handler-case
            (return (and (setf (cdr token)
                               (java:jcall "lock" channel 0 (1- (expt 2 63))
                                           (if exclusive java:+false+ java:+true+)))
                         t))
          (java:java-exception (e)
            (if (java:jinstance-of-p (java:java-exception-cause e)
                                     "java.nio.channels.OverlappingFileLockException")
                (sleep 0.05)
                (return nil)))))))

  (defun drop-lock (token)
    (when (cdr token)
      (ignore-errors (java:jcall "release" (cdr token)))
      (setf (cdr token) nil)))

  (defun close-lock (token)
    (java:jcall "close" (car token))))

#-(or (and sbcl (not win32)) (and ccl (not windows)) (and ecl dffi (not windows))
      (and sbcl win32) (and ccl windows) abcl (and miser (not windows)))
(progn
  (defun open-lock (file)
    "No lock on this Lisp."
    (declare (ignore file))
    nil)
  (defun take-lock (token exclusive) (declare (ignore token exclusive)) nil)
  (defun drop-lock (token) (declare (ignore token)) nil)
  (defun close-lock (token) (declare (ignore token)) nil))

(defun fasl-lock-file (fasl)
  "The lock beside FASL. ABCL writes __loader__._ in the output directory
   for every archive, even when compiling different sources (#443)."
  (let ((file (uiop:physicalize-pathname fasl)))
    (make-pathname :name #+abcl "__loader__._" #-abcl (file-namestring file)
                   :type "lock" :version nil :defaults file)))

(defun letting-go-debugger-hook (previous)
  "A debugger hook (SB-EXT:*INVOKE-DEBUGGER-HOOK* on SBCL, else
   *DEBUGGER-HOOK*) that lets go every lock of *HELD* (the locks of the
   thread entering the debugger), then calls PREVIOUS, the hook it replaces
   (Swank's, or the one of --disable-debugger), if any. An image in the
   debugger inside a compile or load (a REPL whose load signals, or a
   BREAK) would else hold off every image that compiles or loads that fasl
   for as long as it sits there, and they print nothing. ASDF's restarts
   (retry, try-recompiling, accept) leave the compile or load, and a retry
   takes the lock again. A restart inside it, such as CONTINUE of a CERROR,
   goes on unlocked. The lock files stay open until CALL-WITH-FASL-LOCK
   returns."
  (lambda (condition hook)
    (declare (ignore hook))
    (dolist (held *held*)
      (ignore-errors (drop-lock (cdr held))))
    (when previous
      (funcall previous condition previous))))

(defun call-with-fasl-lock (fasl exclusive thunk)
  "Call THUNK holding the lock of FASL's lock file (FASL-LOCK-FILE):
   exclusive when EXCLUSIVE, else shared. The debugger lets the lock go
   (LETTING-GO-DEBUGGER-HOOK). THUNK runs unlocked when FASL is NIL, on a
   Lisp without a lock (OPEN-LOCK), when the lock file cannot be opened (a
   read-only output directory) or when it cannot be locked (a file system
   without locks)."
  (let* ((lock (and fasl (fasl-lock-file fasl)))
         (token (and lock
                     (not (assoc lock *held* :test #'equal))
                     (handler-case (progn (ensure-directories-exist lock)
                                     (open-lock lock))
                       (error () nil)))))
    (if (null token)
        (funcall thunk)
        (unwind-protect
             (let ((*held* (acons lock token *held*))
                   #+sbcl
                   (sb-ext:*invoke-debugger-hook*
                     (letting-go-debugger-hook sb-ext:*invoke-debugger-hook*))
                   #-sbcl
                   (*debugger-hook* (letting-go-debugger-hook *debugger-hook*)))
               (take-lock token exclusive)
               (funcall thunk))
          ;; closing the file lets the lock go
          (close-lock token)))))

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

(defun call-retrying-rename (fasl thunk &key (tries (if (uiop:os-windows-p) 6 1)) (delay 0.1))
  "THUNK's values. THUNK compiles into a temporary fasl and renames it to
   FASL. Windows refuses the rename while any program has either file open (a
   virus scanner reads each new file), and the lock holds off cl-repo's images
   only (#532): a FILE-ERROR about a file of FASL's type runs THUNK again, up
   to TRIES times in all, DELAY seconds later and then a bit later each time."
  (flet ((fasl-error-p (e)
           (let ((file (ignore-errors (file-error-pathname e))))
             (and file (equal (pathname-type file) (pathname-type fasl))))))
    (loop for try from 1
          do (block failed
               (return-from call-retrying-rename
                 (handler-bind ((file-error (lambda (e)
                                              (when (and (< try tries) (fasl-error-p e))
                                                (return-from failed)))))
                   (funcall thunk))))
             (sleep (* try delay)))))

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
                             (call-retrying-rename (first (asdf:output-files o c))
                                                   (lambda () (call-next-method)))))))

#+abcl
(progn
  (defvar *loading-archive* nil
    "The component and private archive for this LOAD-OP, or NIL.")

  (defvar *dead-archives-deleted* nil
    "True once this image has run DELETE-DEAD-IMAGES-ARCHIVES.")

  (defun archive-directory ()
    "The java.nio.file.Path of the directory for the private archives."
    (java:jcall "toPath" (java:jnew "java.io.File"
                                    (uiop:native-namestring (uiop:temporary-directory)))))

  (defun jvm-pid ()
    "This JVM's process id, or NIL before Java 9."
    (ignore-errors
      (java:jcall (java:jmethod "java.lang.ProcessHandle" "pid")
                  (java:jstatic "current" "java.lang.ProcessHandle"))))

  (defun pid-running-p (pid)
    "Whether a process has PID."
    (java:jcall "isPresent" (java:jstatic "of" "java.lang.ProcessHandle" pid)))

  (defun delete-dead-images-archives ()
    "Delete the archives (cl-repo-<pid>-<n>.abcl) of JVMs that are gone. A JVM
     deletes its own when it exits; one that was killed cannot, nor Windows a
     file that is still open (#626). Once per image. Best effort: a load never fails over it."
    (unless *dead-archives-deleted*
      (setf *dead-archives-deleted* t)
      (ignore-errors
        (let ((stream (java:jstatic (java:jmethod "java.nio.file.Files" "newDirectoryStream"
                                                  "java.nio.file.Path" "java.lang.String")
                                    "java.nio.file.Files" (archive-directory) "cl-repo-*-*.abcl")))
          (unwind-protect
               (loop with files = (java:jcall (java:jmethod "java.lang.Iterable" "iterator") stream)
                     while (java:jcall (java:jmethod "java.util.Iterator" "hasNext") files)
                     do (let* ((file (java:jcall (java:jmethod "java.nio.file.Path" "toFile")
                                                 (java:jcall (java:jmethod "java.util.Iterator" "next") files)))
                               (name (java:jcall "getName" file))
                               (end (position #\- name :start 8))
                               (pid (ignore-errors (parse-integer name :start 8 :end end))))
                          (when (and pid (not (pid-running-p pid)))
                            (java:jcall "delete" file))))
            (java:jcall (java:jmethod "java.io.Closeable" "close") stream))))))

  (defun snapshot-archive (fasl)
    "ABCL reads classes lazily, even after LOAD has returned (#443).
     Keep each generation it loads until JVM exit. The shared archive
     is then free for another compiler to replace, even on Windows.
     Files.copy, not UIOP:COPY-FILE: ABCL's :SUPERSEDE leaves the file it
     replaces beside the new one, as .bak (#626)."
    (delete-dead-images-archives)
    (let* ((pid (jvm-pid))
           (temp (java:jstatic "createTempFile" "java.nio.file.Files" (archive-directory)
                               (format nil "cl-repo-~@[~d-~]" pid) ".abcl"
                               (java:jnew-array "java.nio.file.attribute.FileAttribute" 0)))
           (file (java:jcall "toFile" temp))
           (source (java:jnew "java.io.File" (uiop:native-namestring fasl))))
      (java:jcall "deleteOnExit" file)
      (java:jstatic "copy" "java.nio.file.Files" (java:jcall "toPath" source) temp
                    (java:jnew-array-from-list
                     "java.nio.file.CopyOption"
                     (list (java:jfield "java.nio.file.StandardCopyOption" "REPLACE_EXISTING"))))
      ;; ASDF also consults INPUT-FILES when recording the action stamp.
      (java:jcall "setLastModified" file (java:jcall "lastModified" source))
      (uiop:parse-native-namestring (java:jcall "getAbsolutePath" file))))

  (defmethod asdf:input-files :around ((o asdf:load-op) (c asdf:cl-source-file))
    "Only LOAD sees the snapshot. ASDF still plans against the shared file."
    (let ((files (call-next-method)))
      (if (eq c (car *loading-archive*))
          (cons (cdr *loading-archive*) (rest files))
          files))))

(defmethod asdf:perform :around ((o asdf:load-op) (c asdf:cl-source-file))
  "Load C's fasl while no other image replaces it."
  (let ((fasl (first (asdf:input-files o c))))
    (call-with-fasl-lock
     fasl nil
     (lambda ()
       #+abcl
       (let ((*loading-archive*
               (when (and fasl (string-equal "abcl" (pathname-type fasl)))
                 (cons c (snapshot-archive fasl)))))
         (unwind-protect (call-next-method)
           (when *loading-archive*
             (sys:remove-zip-cache-entry (cdr *loading-archive*)))))
       #-abcl (call-next-method)))))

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

(defvar *own-directories* '()
  "Directories (namestrings) of the project this image works on, set by
   cl-repo (FASL-LOCK-FORM). A file under one is never settled (SETTLED-P).")

(defvar *installed-directories* '()
  "Directories (namestrings) cl-repo installs systems into, set with
   *OWN-DIRECTORIES*. The sources there do not change. Empty: no file counts
   as installed (SETTLED-P is off).")

(defun file-under-p (file directories)
  "Whether FILE is under one of DIRECTORIES."
  (let ((file (uiop:ensure-absolute-pathname file)))
    (some (lambda (dir)
            (uiop:subpathp file (uiop:ensure-directory-pathname dir)))
          directories)))

(defun settled-p (o c)
  "Whether O on C is settled for this image: C is a file of an installed
   system (under *INSTALLED-DIRECTORIES*, outside *OWN-DIRECTORIES*) and this
   image has loaded it. Its sources do not change, and what other images do
   to its fasl or to its system's dependency record is not this image's
   business: compiling it again would redefine a loaded package (cl+ssl's
   exports, #531). Any other file is ASDF's: a suite may write a system in a
   temporary directory, load it, edit it and load it again (#603)."
  (and (consp *installed-directories*)
       (typep o '(or asdf:compile-op asdf:load-op))
       (let ((source (asdf:component-pathname c)))
         (and source
              (file-under-p source *installed-directories*)
              (not (file-under-p source *own-directories*))))
       (asdf/action:component-operation-time (asdf:make-operation 'asdf:load-op) c)
       t))

(defun settled-stamp (o c)
  "The stamp O on C had when this image did it (the load's, when this image
   recorded no compile)."
  (or (asdf/action:component-operation-time o c)
      (asdf/action:component-operation-time (asdf:make-operation 'asdf:load-op) c)))

(defun not-done-stamp ()
  "The stamp of an action that is not done, as this ASDF reads it: NIL from
   ASDF 3.3 on; T before (ECL ships 3.1), where NIL means done long ago and
   the compile drops out of the plan (cl-repository#461)."
  (if (asdf:version-satisfies (asdf:asdf-version) "3.3") nil t))

(defmethod asdf/action:compute-action-stamp :around (plan (o asdf:compile-op) (c asdf:cl-source-file) &key just-done)
  "A file this image settled (SETTLED-P) is done with the stamp it had. Else
   a file of a system whose dependencies switched install
   (DEPENDENCIES-SWITCHED-P) is not done: it compiles again."
  (declare (ignore plan))
  (cond (just-done (call-next-method))
        ((settled-p o c) (values (settled-stamp o c) t))
        ((dependencies-switched-p (asdf:component-system c))
         (values (not-done-stamp) nil))
        (t (call-next-method))))

(defmethod asdf/action:compute-action-stamp :around (plan (o asdf:load-op) (c asdf:cl-source-file) &key just-done)
  "A file this image settled (SETTLED-P) is done: it is not loaded again."
  (declare (ignore plan))
  (if (and (not just-done) (settled-p o c))
      (values (settled-stamp o c) t)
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
