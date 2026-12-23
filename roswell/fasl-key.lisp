;;;; The directory of one Lisp build in cl-repo's fasl root (#408).
;;;;
;;;; <XDG_CACHE_HOME>/common-lisp/cl-repo/<key>/. The key is UIOP's
;;;; implementation identifier, plus a short hash of the build where two
;;;; builds of one version can make fasls the other must not load:
;;;;
;;;; - ECL: a fasl is a shared object linked against one libecl (and its GC).
;;;;   Homebrew's and Roswell's ECL 26.5.5 both are ecl-26.5.5-unknown-macosx-arm64;
;;;;   one loading the other's fasls had two libecl in one process and
;;;;   aborted in GC_init. The build is its library directory
;;;;   (SI:GET-LIBRARY-PATHNAME), which holds that libecl.
;;;; - SBCL, CCL, ABCL: fasls are data the loader checks (version, fasl
;;;;   features), not linked code; the identifier alone, as before.
;;;;
;;;; Plain CL, loaded as source once ASDF is: by cl-repo.ros before the
;;;; client, into the images cl-repo starts (asdf-integration:
;;;; output-translations-form), and by the ci action. Each Lisp reads it
;;;; itself, so the #+ below are that Lisp's.

(defpackage :cl-repo-fasl-key
  (:use :cl)
  (:export #:build-identity #:fasl-key #:fasl-root #:translate-output
           #:initialize-client-output-translations))

(in-package :cl-repo-fasl-key)

(defun build-identity ()
  "A string that tells this Lisp build from another of the same version whose
   fasls it must not load, or NIL where same-version fasls are compatible."
  #+ecl
  (let ((lib (ignore-errors (si:get-library-pathname))))
    (and lib (namestring (or (ignore-errors (truename lib)) lib))))
  #-ecl nil)

(defvar *client-image* nil)

(defun fasl-key (&optional (identifier (funcall (find-symbol "IMPLEMENTATION-IDENTIFIER" "UIOP")))
                   (build (build-identity)))
  "The Lisp build, launcher role (#463) and debugger features (#439)."
  (let ((base (if build
                  (format nil "~a-~(~8,'0x~)" identifier (ldb (byte 32 0) (sxhash build)))
                  identifier)))
    (concatenate 'string base
                 (when *client-image* "-client")
                 (when (member :swank *features*) "-swank")
                 (when (member :slynk *features*) "-slynk"))))

(defun fasl-root ()
  "<XDG_CACHE_HOME>/common-lisp/cl-repo/<FASL-KEY>/."
  (funcall (find-symbol "XDG-CACHE-HOME" "UIOP")
           "common-lisp" "cl-repo" (concatenate 'string (fasl-key) "/")))

(defun translate-output (path source)
  "Choose the root at translation time. The child can load a debugger
   after cl-repo has set up ASDF, before it loads the project."
  (uiop:translate-pathname* path source (uiop:wilden (fasl-root))
                            (uiop:pathname-root path)))

(defun initialize-client-output-translations ()
  "The launcher can compile the same extension as its child against a
   different pinned dependency. Give its fasls and dependency records a
   separate root so neither invalidates the other on every run (#463)."
  (setf *client-image* t)
  (asdf:initialize-output-translations
   `(:output-translations (t (,(fasl-root) :**/ :*.*.*)) :inherit-configuration)))
