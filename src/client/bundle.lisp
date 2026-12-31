(defpackage :cl-repository-client/bundle
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg)
  (:import-from :cl-oci-client/pin #:with-loaded-systems-pinned)
  (:import-from :cl-repository-client/platform-resolver #:detect-local-os #:detect-local-arch)
  (:import-from :cl-repository-client/project
                #:cmd-sync #:*use-lockfile* #:test-setup #:cl-repo-plist #:test-image-command
                #:fresh-image-setup-forms #:with-portable-print-syntax)
  (:export #:cmd-bundle
           #:bundle-settings
           #:bundle-executable-name
           #:bundle-source
           #:bundle-error
           #:bundle-error-message
           #:bundle-unsupported
           #:bundle-no-entry-point
           #:bundle-build-failed))
(in-package :cl-repository-client/bundle)

;;; `cl-repo bundle [system]` (#321): an executable of the project. Sync from
;;; cl-repo.lock, load the system in a fresh SBCL image, copy the native
;;; libraries it opened into the bundle, save the image with the system's
;;; :entry-point (roswell/bundle.lisp does the image side). The bundle is
;;; dist/<name>/: the executable, and lib/ with the libraries (on Windows they
;;; sit next to the executable): the ones the image opened, what they link
;;; from outside the OS, what the SBCL runtime links from outside the OS
;;; (Homebrew zstd), and the helper programs and data files beside them in
;;; their packages. licenses/<package>/ has their licences, bundle.sexp lists
;;; it all. That layout is a promise to the tools that package a bundle (#350).
;;;
;;; The .asd: ASDF's own :entry-point "pkg:fn" (and :build-pathname, whose
;;; file name names the executable). Extras in
;;; :properties (:cl-repo (:bundle (:name "x" :compression t :entry-point "pkg:fn"
;;;                                 :gui t :log-file "x.log"))).

(define-condition bundle-error (error)
  ((message :initarg :message :initform nil :reader bundle-error-message))
  (:documentation "Base condition of `cl-repo bundle`.")
  (:report (lambda (c s) (format s "cl-repo bundle: ~a" (bundle-error-message c)))))

(define-condition bundle-unsupported (bundle-error) ()
  (:documentation "The running Lisp cannot start the fresh SBCL image a bundle is saved from."))

(define-condition bundle-no-entry-point (bundle-error)
  ((system :initarg :system :reader bundle-no-entry-point-system))
  (:report (lambda (c s)
             (format s "cl-repo bundle: ~a has no entry point; add :entry-point \"~a:main\" to its defsystem"
                     (bundle-no-entry-point-system c) (bundle-no-entry-point-system c)))))

(define-condition bundle-build-failed (bundle-error)
  ((system :initarg :system :reader bundle-build-failed-system)
   (exit-code :initarg :exit-code :reader bundle-build-failed-exit-code))
  (:report (lambda (c s)
             (format s "cl-repo bundle: the image that saves ~a exited with code ~a"
                     (bundle-build-failed-system c) (bundle-build-failed-exit-code c)))))

(defun bundle-source ()
  "roswell/bundle.lisp of the cl-repository-client this image runs, or NIL."
  (let ((system (asdf:registered-system "cl-repository-client")))
    (and system
         (asdf:system-source-directory system)
         (probe-file (merge-pathnames "roswell/bundle.lisp"
                                      (asdf:system-source-directory system))))))

(defun bundle-settings (system-name)
  "The bundle of SYSTEM-NAME, a plist: :entry-point (\"pkg:fn\" or NIL),
   :name (the executable's name), :compression, :gui, :log-file. :cl-repo
   :bundle wins over ASDF's :entry-point and :build-pathname."
  (let* ((system (asdf:find-system system-name))
         (props (getf (cl-repo-plist system-name) :bundle))
         (build (asdf::component-build-pathname system)))
    (list :entry-point (or (getf props :entry-point)
                           (asdf::component-entry-point system))
          :name (or (getf props :name)
                    (and build (pathname-name build))
                    (substitute #\- #\/ (asdf:component-name system)))
          :compression (getf props :compression)
          :gui (getf props :gui)
          :log-file (getf props :log-file))))

(defun bundle-executable-name (name &optional (windows (uiop:os-windows-p)))
  (if windows (concatenate 'string name ".exe") name))

(defun bundle-image-forms (name settings output checkout)
  "The fresh image's --eval forms: cl-repo's setup, load NAME, then SAVE."
  (with-portable-print-syntax
    (append (fresh-image-setup-forms (list checkout))
            (list (format nil "(asdf:load-system ~S)" name)
                  (format nil "(load ~S :verbose nil :print nil)"
                          (uiop:native-namestring (bundle-source)))
                  (format nil "(funcall (find-symbol \"SAVE\" \"CL-REPO-BUNDLE\")~{ ~S~})"
                          (list :entry-point (getf settings :entry-point)
                                :output (uiop:native-namestring output)
                                :compression (and (getf settings :compression) t)
                                :gui (and (getf settings :gui) t)
                                :log-file (getf settings :log-file)
                                :name (getf settings :name)
                                :system name
                                :os (detect-local-os)
                                :arch (detect-local-arch)))))))

(defun cmd-bundle (&key (directory (uiop:getcwd)) system output compression gui log-file
                     (sync t) locked (lock t) (own-overlay t) (stream *standard-output*))
  "`cl-repo bundle`: sync (from cl-repo.lock when current), then save SYSTEM
   (default: the project's) as an executable in OUTPUT (default
   DIRECTORY/dist/<name>/) with its native libraries and bundle.sexp, the list
   of what is there. COMPRESSION compresses the core when the SBCL can. GUI:
   on Windows an executable with no console window; LOG-FILE takes its output
   when it is started without standard handles. The .asd's :cl-repo :bundle has
   the same three. The last line on STREAM is the bundle's directory. Returns
   the executable's pathname."
  (let ((command #+sbcl (test-image-command) #-sbcl nil)
        (checkout (uiop:ensure-directory-pathname directory))
        (*use-lockfile* (and *use-lockfile* lock)))
    (unless (and command (bundle-source))
      (error 'bundle-unsupported
             :message "needs SBCL, started from a runtime and a separate core (as cl-repo runs)"))
    (when sync
      (with-loaded-systems-pinned (:except (list checkout) :warn-shadowing nil)
        (cmd-sync :directory directory :system system :locked locked :lock lock
                  :own-overlay own-overlay)))
    (let* ((name (test-setup directory system :synced sync))
           (settings (loop for (key value) on (bundle-settings name) by #'cddr
                           append (list key (or (getf (list :compression compression :gui gui
                                                            :log-file log-file)
                                                      key)
                                                value)))))
      (unless (getf settings :entry-point)
        (error 'bundle-no-entry-point :system name))
      (let* ((out-dir (uiop:ensure-directory-pathname
                       (or output
                           (merge-pathnames (format nil "dist/~a/" (getf settings :name))
                                            checkout))))
             (exe (merge-pathnames (bundle-executable-name (getf settings :name)) out-dir))
             (manifest (merge-pathnames "bundle.sexp" out-dir)))
        (ensure-directories-exist out-dir)
        (uiop:delete-file-if-exists exe)
        (uiop:delete-file-if-exists manifest)
        (msg "~&; cl-repo: bundling ~a (~a) in a fresh image~%" name (getf settings :entry-point))
        (let ((code (nth-value 2 (uiop:run-program
                                  (append command
                                          (loop for form in (bundle-image-forms
                                                             name settings exe checkout)
                                                append (list "--eval" form)))
                                  :ignore-error-status t
                                  :output :interactive
                                  :error-output :interactive
                                  :input nil))))
          ;; The runtime copy the image patched and saved from (#353).
          (uiop:delete-file-if-exists
           (merge-pathnames (format nil ".~a-runtime" (getf settings :name)) out-dir))
          (unless (and (zerop code) (probe-file exe))
            (uiop:delete-file-if-exists manifest)
            (error 'bundle-build-failed :system name :exit-code code)))
        (format stream "~&Bundled ~a: ~a~%~a~%" name (uiop:native-namestring exe)
                (uiop:native-namestring out-dir))
        exe))))
