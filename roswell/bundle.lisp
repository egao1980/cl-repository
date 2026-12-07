;;;; The image side of `cl-repo bundle` (cl-repository#321). SBCL only.
;;;;
;;;; Loaded as source into a fresh image once the project's system has loaded.
;;;; SAVE copies the native libraries the image opened from the install tree
;;;; or the checkout into the bundle's lib/ (next to the executable on
;;;; Windows), then saves an executable with UIOP:DUMP-IMAGE. When the
;;;; executable starts, an init hook opens every library again in the order the
;;;; build opened it: a copied one from the bundle, any other one (a system
;;;; library, opened by name or from an OS directory) as the build named it.
;;;; ASDF's dump hook clears its configuration, so the executable never looks
;;;; at the build machine's source registry.

(defpackage :cl-repo-bundle
  (:use :cl)
  (:export #:save #:copied-library-p #:library-directory-name))

(in-package :cl-repo-bundle)

(defvar *libraries* '()
  "What the executable opens at start, in order: (FILE-NAME . COPIED-P).
   FILE-NAME is the bundled file name when COPIED-P, else the build's designator.")

(defparameter *os-library-prefixes*
  '("/usr/lib/" "/usr/lib64/" "/lib/" "/lib64/" "/System/" "/usr/libexec/")
  "Directories of the OS's own libraries: such a library is opened from the
   same path on the target, never copied.")

(defun library-directory-name ()
  "Where the bundle keeps its libraries, relative to the executable: Windows
   finds a DLL's own dependencies next to the executable."
  (if (uiop:os-windows-p) "" "lib/"))

(defun copied-library-p (namestring)
  "T when the library at NAMESTRING goes into the bundle: an absolute path
   outside the OS's library directories (the install tree, the checkout, a
   package manager's prefix). A bare name is the dynamic linker's to find."
  (and (stringp namestring)
       (uiop:absolute-pathname-p (uiop:parse-native-namestring namestring))
       (if (uiop:os-windows-p)
           (not (search ":\\windows\\" (string-downcase namestring)))
           (notany (lambda (prefix) (uiop:string-prefix-p prefix namestring))
                   *os-library-prefixes*))
       (probe-file namestring)
       t))

(defun shared-objects ()
  "The image's shared objects, oldest first: (namestring . object)."
  (loop for obj in (reverse sb-alien::*shared-objects*)
        for name = (or (ignore-errors (sb-alien::shared-object-namestring obj))
                       (ignore-errors (namestring (sb-alien::shared-object-pathname obj))))
        when name collect (cons name obj)))

(defun bundle-libraries (lib-dir)
  "Copy the libraries to bundle into LIB-DIR and record what the executable
   opens at start. Every shared object is marked not to be reopened by SBCL's
   own start-up, which knows only the build's paths. Returns the copied files."
  (setf *libraries* '())
  (let ((copied '())
        (objects (shared-objects)))
    ;; SBCL keeps the newest first; *LIBRARIES* is built oldest first.
    (dolist (entry objects)
      (destructuring-bind (name . obj) entry
        (setf (sb-alien::shared-object-dont-save obj) t)
        (if (copied-library-p name)
            (let* ((source (probe-file name))
                   (file (file-namestring source))
                   (target (merge-pathnames file lib-dir)))
              (unless (member file copied :test #'string=)
                (ensure-directories-exist target)
                (uiop:copy-file source target)
                (push file copied))
              (push (cons file t) *libraries*))
            (push (cons name nil) *libraries*))))
    (setf *libraries* (nreverse *libraries*))
    (nreverse copied)))

(defun executable-directory ()
  (uiop:pathname-directory-pathname
   (or sb-ext:*runtime-pathname* (first sb-ext:*posix-argv*))))

(defun reopen-libraries ()
  "The executable's first init hook: open the libraries again, the bundled ones
   from its own directory. CFFI's search path becomes that directory."
  (let ((dir (merge-pathnames (library-directory-name) (executable-directory))))
    (let ((dirs (and (find-package "CFFI")
                     (find-symbol "*FOREIGN-LIBRARY-DIRECTORIES*" "CFFI"))))
      (when (and dirs (boundp dirs))
        (setf (symbol-value dirs) (list dir))))
    (loop for (file . copied) in *libraries*
          do (sb-int:with-float-traps-masked (:overflow :invalid :divide-by-zero :inexact :underflow)
               (sb-alien:load-shared-object
                (if copied (uiop:native-namestring (merge-pathnames file dir)) file)
                :dont-save t)))))

(defun save (&key entry-point output compression)
  "Copy the native libraries next to OUTPUT and save an executable there whose
   start calls ENTRY-POINT (a function designator string, \"pkg:fn\"). Returns
   only by error: UIOP:DUMP-IMAGE ends the image."
  (let* ((output (uiop:ensure-absolute-pathname output))
         (lib-dir (merge-pathnames (library-directory-name)
                                   (uiop:pathname-directory-pathname output)))
         (function (uiop:ensure-function entry-point)))
    (let ((copied (bundle-libraries lib-dir)))
      (format t "~&; cl-repo: ~D native librar~:@P bundled~{~%;   ~a~}~%"
              (length copied) copied))
    (when (and compression (not (member :sb-core-compression *features*)))
      (warn "cl-repo: this SBCL has no core compression (:sb-core-compression); the executable is not compressed")
      (setf compression nil))
    (setf sb-ext:*init-hooks*
          (cons 'reopen-libraries (remove 'reopen-libraries sb-ext:*init-hooks*)))
    (setf uiop:*image-entry-point* function
          ;; Exit when the entry point returns: 0 for a true result, 1 for
          ;; NIL; an unhandled error prints a backtrace and exits 1.
          uiop:*lisp-interaction* nil)
    (finish-output)
    (uiop:dump-image (uiop:native-namestring output)
                     :executable t
                     :compression (and compression t))))
