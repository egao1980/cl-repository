(defpackage :cl-repository-client/tests/image-setup-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-test-support/fixtures
                #:scratch-directory #:environment #:function-stubs))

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

;;; cl-repository#678: the setup names every installed package, and with 218
;;; of them its text no longer fitted a Windows command line (32767 characters).

(defparameter *many-packages* 400)

(defun %call-with-many-packages (fn)
  "Call FN with a project directory and a file its test-op writes: what the
   fresh image resolves. The store holds *MANY-PACKAGES* packages in two
   versions each, so the project's source registry names a tree for each.
   The registry index of each goes to a cache that is deleted afterwards."
  (with-asdf-state ()
    (with-fixture (root scratch-directory)
      (with-fixture (setenv environment)
        (funcall setenv "XDG_CACHE_HOME" (uiop:native-namestring (merge-pathnames "cache/" root)))
        (let* ((cl-repository-client/installer:*systems-root* (merge-pathnames "systems/" root))
               (project (merge-pathnames "project/" root))
               (answer (merge-pathnames "answer.txt" root))
               (form (%answer-form (format nil "cl-repo-many-~3,'0d" (1- *many-packages*)) answer)))
          (dotimes (i *many-packages*)
            (dolist (version '("1.0" "2.0"))
              (let* ((name (format nil "cl-repo-many-~3,'0d" i))
                     (file (merge-pathnames (format nil "~a/~a/~a.asd" name version name)
                                            cl-repository-client/installer:*systems-root*)))
                (ensure-directories-exist file)
                (with-open-file (s file :direction :output)
                  (format s "(defsystem ~s :version ~s)" name version)))))
          (ensure-directories-exist project)
          (with-open-file (s (merge-pathnames "cl-repo-678.asd" project) :direction :output)
            (format s "(defsystem \"cl-repo-678\" :entry-point \"cl-user::none\" :perform (test-op (o c) ~a))"
                    form))
          (unwind-protect (funcall fn project answer form)
            (asdf:clear-system "cl-repo-678")))))))

(defun %answer-form (name answer)
  "The text of a form that writes the version NAME resolves to, to ANSWER."
  (format nil "(with-open-file (s ~s :direction :output) (write-string (asdf:component-version (asdf:find-system ~s)) s))"
          (namestring answer) name))

(defun %runtime-argv (&rest arguments)
  "`sbcl ARGUMENTS`, by the running SBCL's own runtime and core."
  #+sbcl
  (list* (uiop:native-namestring sb-ext:*runtime-pathname*)
         "--core" (uiop:native-namestring sb-ext:*core-pathname*)
         "--noinform" "--non-interactive" "--no-sysinit" "--no-userinit"
         arguments)
  #-sbcl arguments)

(defun %command-length (thunk &key (start t))
  "The characters of the last command line THUNK gives UIOP:RUN-PROGRAM.
   START NIL: it starts nothing and says exit code 0."
  (let ((argv nil)
        (run-program #'uiop:run-program))
    (with-fixture (stub function-stubs)
      (funcall stub 'uiop:run-program
               (lambda (command &rest options)
                 (setf argv command)
                 (if start
                     (apply run-program command options)
                     (values nil nil 0))))
      (funcall thunk))
    (reduce #'+ argv :key (lambda (word) (1+ (length word))))))

(deftest issue-678-many-packages-fit-the-command-line
  "The images start with the whole registry, and on every OS no command line
   grows with the store: 8191 characters is what cmd.exe takes, the least of
   the Windows limits. One test: a store this size takes seconds to scan."
  (if (cl-repository-client/project:test-image-command)
      (%call-with-many-packages
       (lambda (project answer form)
         (testing "cl-repo test"
           (let ((length (%command-length
                          (lambda ()
                            (cl-repository-client/project:cmd-test
                             :directory project :system "cl-repo-678" :sync nil)))))
             (ok (equal "2.0" (uiop:read-file-string answer)) "the image has the project's registry")
             (ok (< 0 length 8191) (format nil "~d characters" length))))
         (testing "cl-repo run"
           (delete-file answer)
           (let ((length (%command-length
                          (lambda ()
                            (cl-repository-client/project:cmd-run (%runtime-argv "--eval" form)
                                                                  :directory project)))))
             (ok (equal "2.0" (uiop:read-file-string answer)) "the image has the project's registry")
             (ok (< 0 length 8191) (format nil "~d characters" length))))
         (testing "cl-repo bundle"
           (let ((length (%command-length
                          (lambda ()
                            (ok (signals (cl-repository-client/bundle:cmd-bundle
                                          :directory project :system "cl-repo-678" :sync nil)
                                         'cl-repository-client/bundle:bundle-build-failed)
                                "nothing was started"))
                          :start nil)))
             (ok (< 0 length 8191) (format nil "~d characters" length))))))
      (skip "needs an SBCL whose core is a separate file")))
