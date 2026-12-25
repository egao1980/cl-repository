(defpackage :cl-repository-client/tests/image-setup-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory #:environment))

(in-package :cl-repository-client/tests/image-setup-test)

;;;; cl-repository#527: a child Lisp loads CL_REPO_IMAGE_SETUP and gets the
;;;; image's setup. Contract: image-setup-brief.md.

(defun %setup-file (forms)
  (uiop:symbol-call :cl-repository-client/project :image-setup-file forms))

(defun %child (file &rest forms)
  "Run a plain SBCL child that loads FILE, then each of FORMS (strings).
   Returns its stdout and stderr."
  #+sbcl
  (multiple-value-bind (out err)
      (uiop:run-program
       (append (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                     "--core" (uiop:native-namestring sb-ext:*core-pathname*)
                     "--noinform" "--non-interactive" "--no-sysinit" "--no-userinit"
                     "--eval" "(require :asdf)"
                     "--eval" (format nil "(load ~s)" (uiop:native-namestring file)))
               (loop for f in forms append (list "--eval" f)))
       :output :string :error-output :string :ignore-error-status t :input nil)
    (values out err))
  #-sbcl (values "" ""))

(defun %probe-form ()
  "A form printing the child's .asd of cl-repository-client and its fasl for
   this suite's project.lisp, one per line."
  (format nil "(progn (write-line (namestring (asdf:system-source-file \"cl-repository-client\"))) (write-line (namestring (asdf:apply-output-translations ~s))))"
          (uiop:native-namestring
           (asdf:system-relative-pathname "cl-repository-client" "src/client/project.lisp"))))

(defun %parent-answers ()
  (list (namestring (asdf:system-source-file "cl-repository-client"))
        (namestring (asdf:apply-output-translations
                     (uiop:native-namestring
                      (asdf:system-relative-pathname "cl-repository-client" "src/client/project.lisp"))))))

(deftest image-setup-file-holds-the-forms
  "One form per line, content-addressed under <cache>/common-lisp/cl-repo/image-setup/."
  (with-fixture (dir scratch-directory)
    (with-fixture (put environment)
      (funcall put "XDG_CACHE_HOME" (uiop:native-namestring dir))
      (let* ((forms '("(require :asdf)" "(defvar cl-user::*cl-repo-527* 1)"))
             (file (%setup-file forms)))
        (ok (pathnamep file))
        (ok (probe-file file) "written")
        (ok (equal forms (uiop:read-file-lines file)) "the forms, one per line")
        (ok (equal "lisp" (pathname-type file)))
        (ok (equal '("common-lisp" "cl-repo" "image-setup")
                   (last (pathname-directory file) 3))
            (namestring file))
        (ok (uiop:subpathp (truename file) (truename dir)) "under XDG_CACHE_HOME")
        (ok (equal file (%setup-file (copy-list forms))) "same forms, same file")
        (ok (not (equal file (%setup-file (list "(require :asdf)")))) "other forms, other file")))))

(deftest a-plain-child-gets-the-image-setup
  "A child SBCL with no client loads the file of FRESH-IMAGE-SETUP-FORMS and
   finds the same cl-repository-client .asd."
  #+sbcl
  (let* ((forms (cl-repository-client/project:fresh-image-setup-forms
                 (list (asdf:system-source-directory "cl-repository-client"))))
         (file (%setup-file forms)))
    (multiple-value-bind (out err) (%child file (%probe-form))
      (let ((lines (uiop:split-string (string-right-trim '(#\Newline) out) :separator '(#\Newline))))
        (ok (equal (first (%parent-answers)) (first lines))
            (format nil "child: ~s~%stderr: ~a" out err)))))
  #-sbcl (skip "the child is started from SBCL's runtime and core"))

(deftest the-test-image-exports-its-setup
  "Inside cl-repo test: CL_REPO_IMAGE_SETUP names a file; a child loading it
   sees this image's .asd and, without a debugger feature, its fasl paths."
  #+sbcl
  (let ((path (uiop:getenv "CL_REPO_IMAGE_SETUP")))
    (ok (and path (plusp (length path))) "CL_REPO_IMAGE_SETUP is set")
    (when (and path (plusp (length path)))
      (ok (probe-file path) path)
      (multiple-value-bind (out err) (%child path (%probe-form))
        (let ((lines (uiop:split-string (string-right-trim '(#\Newline) out) :separator '(#\Newline)))
              (parent (%parent-answers)))
          (ok (equal (first parent) (first lines)) (format nil "child: ~s~%stderr: ~a" out err))
          (if (or (member :slynk *features*) (member :swank *features*))
              (skip "this image has a debugger: its fasl key differs by design (#439)")
              (ok (equal (second parent) (second lines)) "the same fasl"))))))
  #-sbcl (skip "the child is started from SBCL's runtime and core"))
