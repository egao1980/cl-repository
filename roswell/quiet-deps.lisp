;;;; Quiet dependencies: compiler notes and style-warnings of the files a
;;;; project depends on are not printed (cl-repository#248).
;;;;
;;;; Loaded as source, once ASDF is loaded, into the image of `cl-repo test`
;;;; (and the client's image when the suite runs in it). A cold compile of
;;;; the dependencies (a fresh CI runner, a new SBCL) printed thousands of
;;;; optimization notes and style-warnings, ironclad's and cl-unicode's above
;;;; all, around the few lines of the project's own. Here the compile of a
;;;; Lisp file outside *OWN-DIRECTORIES* muffles them and does not print its
;;;; "; compiling file" lines. A real WARNING (and an error) of a dependency
;;;; still prints, and a file under *OWN-DIRECTORIES*, the project's own,
;;;; prints everything as before. CL_REPO_VERBOSE (not empty, not 0) turns it
;;;; off.

(defpackage :cl-repo-quiet-deps
  (:use :cl)
  (:export #:*own-directories* #:own-file-p #:quiet-condition-p))

(in-package :cl-repo-quiet-deps)

(defvar *own-directories* '()
  "Directories (pathnames or namestrings) whose Lisp files are the project's
   own: their compiles print their notes and style-warnings.")

(defun verbose-p ()
  (let ((v (uiop:getenv "CL_REPO_VERBOSE")))
    (and v (string/= v "") (string/= v "0"))))

(defun own-file-p (file)
  "Whether FILE is under one of *OWN-DIRECTORIES*."
  (let ((file (and file (probe-file file))))
    (and file
         (some (lambda (dir)
                 (let ((dir (probe-file (uiop:ensure-directory-pathname dir))))
                   (and dir (uiop:subpathp file dir))))
               *own-directories*)
         t)))

(defun quiet-condition-p (condition)
  "Whether CONDITION is one a dependency's compile does not print: a
   style-warning, or a compiler note (SBCL, ECL)."
  (or (typep condition 'style-warning)
      ;; FIND-SYMBOL signals on a missing package: check each one first
      ;; (CCL, ABCL and others have neither).
      (let ((note (or (and (find-package "SB-EXT") (find-symbol "COMPILER-NOTE" "SB-EXT"))
                      (and (find-package "C") (find-symbol "COMPILER-NOTE" "C")))))
        (and note (find-class note nil) (typep condition note)))))

(defmethod asdf:perform :around ((o asdf:compile-op) (c asdf:source-file))
  "Compile a dependency's Lisp file without its notes and style-warnings.
   Specialized on SOURCE-FILE, so that fasl-lock.lisp's method on
   CL-SOURCE-FILE stays in place (and runs outside this one)."
  (if (or (not (typep c 'asdf:cl-source-file))
          (verbose-p)
          (own-file-p (asdf:component-pathname c)))
      (call-next-method)
      (let ((*compile-verbose* nil)
            (*compile-print* nil))
        (handler-bind ((condition
                         (lambda (condition)
                           (when (and (quiet-condition-p condition)
                                      (find-restart 'muffle-warning condition))
                             (muffle-warning condition)))))
          (call-next-method)))))
