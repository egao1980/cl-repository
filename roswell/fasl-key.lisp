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
  (:export #:build-identity #:fasl-key #:fasl-root))

(in-package :cl-repo-fasl-key)

(defun build-identity ()
  "A string that tells this Lisp build from another of the same version whose
   fasls it must not load, or NIL where same-version fasls are compatible."
  #+ecl
  (let ((lib (ignore-errors (si:get-library-pathname))))
    (and lib (namestring (or (ignore-errors (truename lib)) lib))))
  #-ecl nil)

(defun fasl-key (&optional (identifier (funcall (find-symbol "IMPLEMENTATION-IDENTIFIER" "UIOP")))
                   (build (build-identity)))
  "IDENTIFIER, then -<8 hex digits> of BUILD when there is one:
   ecl-26.5.5-unknown-macosx-arm64-3fb08e56, sbcl-2.6.11-macosx-arm64."
  (if build
      (format nil "~a-~(~8,'0x~)" identifier (ldb (byte 32 0) (sxhash build)))
      identifier))

(defun fasl-root ()
  "<XDG_CACHE_HOME>/common-lisp/cl-repo/<FASL-KEY>/."
  (funcall (find-symbol "XDG-CACHE-HOME" "UIOP")
           "common-lisp" "cl-repo" (concatenate 'string (fasl-key) "/")))
