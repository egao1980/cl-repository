(defpackage :cl-repository-client/source-export
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg)
  (:import-from :cl-oci/asd-reader #:asd-defsystem-form)
  (:import-from :cl-repository-client/asdf-integration #:registry-search)
  (:import-from :cl-repository-client/atomic-file #:read-sexp-file)
  (:import-from :cl-repository-client/installer
                #:client-tree-package #:installed-index-digest #:installed-missing-overlay
                #:installed-package #:rename-directory #:system-install-path)
  (:import-from :cl-repository-client/protected-systems #:implementation-system-p)
  (:import-from :cl-repository-client/target-lisps
                #:target-features #:target-lisp #:target-platform)
  (:export #:closure-sources
           #:source-package
           #:source-package-name
           #:source-package-version
           #:source-package-digest
           #:source-package-directory
           #:source-package-systems
           #:native-component-p
           #:check-target-natives
           #:target-natives-missing
           #:target-natives-missing-target
           #:target-natives-missing-packages
           #:export-sources
           #:export-directory-in-use
           #:export-directory-in-use-directory
           #:export-directory-in-use-entry
           #:copy-package-tree))
(in-package :cl-repository-client/source-export)

;;; The sources a project's build loads, for a target platform or for this
;;; Lisp (#657): which packages they come from, whether the target can have
;;; their natives, and a directory with a copy of them.

(defstruct source-package
  "A package of the closure: where its tree is, and the systems loaded from it.
VERSION and DIGEST are NIL for a checkout (a qlfile's local entry, a tree of
CL_SOURCE_REGISTRY)."
  name version digest directory systems)

(defun package-of-file (file)
  "(values name version directory) of the package the .asd FILE belongs to: one
   of the install tree or of the client's own tree. NIL and FILE's directory
   for another."
  (multiple-value-bind (name version) (installed-package file)
    (if name
        (values name version (uiop:truename* (system-install-path name version)))
        (multiple-value-bind (name version) (client-tree-package file)
          (if name
              (values name version
                      (uiop:truename* (merge-pathnames
                                       (format nil "~a-~a/" name version)
                                       (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))))
              (values nil nil (uiop:pathname-directory-pathname (uiop:truename* file))))))))

(defun closure-sources (names &key checkout)
  "The SOURCE-PACKAGEs, sorted by name, that the systems NAMES (a dependency
   closure) are loaded from under the current source registry. Systems the
   Lisp ships, and those of the project in CHECKOUT, are in none."
  (let ((packages '())
        (checkout (and checkout (uiop:truename* checkout))))
    (dolist (name names (sort packages #'string< :key #'source-package-name))
      (let* ((primary (asdf:primary-system-name name))
             (file (and (not (implementation-system-p name)) (registry-search primary))))
        (when file
          (multiple-value-bind (package version directory) (package-of-file file)
            (unless (and checkout (null package) (uiop:subpathp directory checkout))
              (let* ((key (or package primary))
                     (known (find key packages :key #'source-package-name :test #'string=)))
                (unless known
                  (setf known (make-source-package
                               :name key :version version :directory directory
                               :digest (and package (installed-index-digest directory))))
                  (push known packages))
                (pushnew name (source-package-systems known) :test #'string=)))))))))

;;; Natives

(defparameter *native-component-types*
  '("native-library" "grovel-file" "cffi-grovel-file" "wrapper-file" "cffi-wrapper-file")
  "Names of the component types whose files are built for one platform.")

(defun native-component-p (form)
  "The name of a native component of the defsystem FORM that the current
   *FEATURES* do not leave out (:if-feature), or NIL."
  (labels ((look (component)
             (when (and (consp component) (symbolp (first component)) (listp (cdr (last component))))
               (let ((options (cddr component)))
                 (when (and (evenp (length options))
                            (uiop:featurep (getf options :if-feature '(:and))))
                   (if (member (symbol-name (first component)) *native-component-types*
                               :test #'string-equal)
                       (princ-to-string (second component))
                       (let ((inner (getf options :components)))
                         (and (listp inner) (some #'look inner)))))))))
    (let ((components (getf (cddr form) :components)))
      (and (listp components) (some #'look components)))))

(defun platform-files-p (directory key)
  "True when the package tree DIRECTORY has natives or grovel output: what an
   overlay installs, or what a checkout built for the platform KEY."
  (some (lambda (name) (uiop:directory-exists-p (merge-pathnames name directory)))
        (list "native/" "grovel-cache/" (format nil "lib/~a/" key) (format nil "grovel/~a/" key))))

(define-condition target-natives-missing (error)
  ((target :initarg :target :reader target-natives-missing-target)
   (packages :initarg :packages :reader target-natives-missing-packages))
  (:documentation "The closure of a build for TARGET (\"emscripten/wasm32\") has packages with
   native parts that are not there for it. PACKAGES: (name version reason) of
   each. Restart CONTINUE goes on with their Lisp sources.")
  (:report (lambda (c stream)
             (format stream "cl-repo: ~d package~:p of this build ~:*~[~;has~:;have~] native parts and none for ~a:~
                             ~{~%  ~{~a~@[ ~a~]: ~a~}~}~%~
                             Leave such a dependency out with (:feature ...), ~
                             or publish an overlay for ~a"
                     (length (target-natives-missing-packages c))
                     (target-natives-missing-target c)
                     (target-natives-missing-packages c)
                     (target-natives-missing-target c)))))

(defun missing-natives (package key)
  "Why PACKAGE, a SOURCE-PACKAGE, lacks natives for the platform KEY, or NIL."
  (let* ((directory (source-package-directory package))
         (platforms (installed-missing-overlay directory)))
    (cond (platforms (format nil "it has overlays for ~{~a~^, ~}" platforms))
          ((platform-files-p directory key) nil)
          (t (loop for system in (source-package-systems package)
                   for file = (registry-search (asdf:primary-system-name system))
                   for form = (and file (ignore-errors (asd-defsystem-form file system)))
                   for component = (and form (native-component-p form))
                   when component
                     return (format nil "system ~a builds the native component ~a"
                                    system component))))))

(defun check-target-natives (packages target)
  "Signal TARGET-NATIVES-MISSING when one of PACKAGES, the SOURCE-PACKAGEs of a
   closure, has native overlays or native components and nothing for TARGET, a
   PLATFORM-TARGET."
  (let* ((*features* (target-features target))
         (platform (target-platform target))
         (key (substitute #\- #\/ platform))
         (missing (loop for package in packages
                        for reason = (missing-natives package key)
                        when reason
                          collect (list (source-package-name package)
                                        (source-package-version package) reason))))
    (when missing
      (cerror "Go on with the Lisp sources of these packages, without their natives."
              'target-natives-missing :target platform :packages missing))))

;;; The directory

(defparameter +closure-file+ "closure.sexp")

(defparameter *state-files*
  '(".cl-repo-digest" ".cl-repo-manifest.sexp" ".cl-source-registry.cache"
    ".cl-repo-no-overlay.sexp" ".cl-repo-own-overlay.sexp" "cl-repo.lock")
  "Files of the store and of a checkout that are no part of a package's source.")

(define-condition export-directory-in-use (error)
  ((directory :initarg :directory :reader export-directory-in-use-directory)
   (entry :initarg :entry :reader export-directory-in-use-entry))
  (:documentation "DIRECTORY holds ENTRY, which an earlier export did not write.")
  (:report (lambda (c stream)
             (format stream "cl-repo: ~a is not an export of cl-repo: it has ~a. ~
                             Name a new or empty directory"
                     (uiop:native-namestring (export-directory-in-use-directory c))
                     (export-directory-in-use-entry c)))))

(defun directory-entries (directory)
  "The names of the files and directories right in DIRECTORY."
  (append (mapcar #'file-namestring (uiop:directory-files directory))
          (mapcar (lambda (d) (car (last (pathname-directory d)))) (uiop:subdirectories directory))))

(defun copy-package-tree (from to &key except)
  "Copy FROM to the new directory TO, without version control, other tools'
   state, *STATE-FILES* and the directories EXCEPT. cp keeps modes (helper
   programs of an overlay) and dates."
  (ensure-directories-exist to)
  (let ((skip '(".git" ".qlot" ".cl-repository"))
        (except (remove nil (mapcar #'uiop:truename* except)))
        (files (remove-if (lambda (file) (member (file-namestring file) *state-files* :test #'string=))
                          (uiop:directory-files from))))
    (if (uiop:os-windows-p)
        (dolist (file files)
          (uiop:copy-file file (merge-pathnames (file-namestring file) to)))
        (when files
          (uiop:run-program (append (list "cp" "-p") (mapcar #'uiop:native-namestring files)
                                    (list (uiop:native-namestring to)))
                            :error-output :string)))
    (dolist (directory (uiop:subdirectories from))
      (let ((name (car (last (pathname-directory directory)))))
        (unless (or (member name skip :test #'string=)
                    (member (uiop:truename* directory) except :test #'uiop:pathname-equal))
          (copy-package-tree directory (merge-pathnames (format nil "~a/" name) to)
                             :except except))))))

(defun drop-carried-asds (to packages)
  "Delete from each exported package in TO the top-level .asd files of systems
   that have a package of their own in PACKAGES: one tree defines a system once."
  (dolist (package packages)
    (dolist (file (uiop:directory-files
                   (merge-pathnames (format nil "~a/" (source-package-name package)) to) "*.asd"))
      (let ((name (pathname-name file)))
        (when (and (string/= name (source-package-name package))
                   (find name packages :key #'source-package-name :test #'string=))
          (delete-file file))))))

(defun closure-record (packages roots target)
  "The contents of closure.sexp, a plist. No path of this machine is in it."
  (append (list :closure-format 1)
          (when target
            (append (when (target-platform target) (list :target (target-platform target)))
                    (list :lisp (target-lisp target))))
          (list :roots roots
                :packages
                (loop for package in packages
                      collect (list :name (source-package-name package)
                                    :version (source-package-version package)
                                    :digest (source-package-digest package)
                                    :systems (sort (copy-list (source-package-systems package))
                                                   #'string<))))))

(defun write-closure-record (record file)
  (with-open-file (out file :direction :output :external-format :utf-8)
    (with-standard-io-syntax
      (let ((*print-readably* nil))
        (format out ";; Written by cl-repo sync --export.~%(")
        (loop for (key value) on record by #'cddr
              for first = t then nil
              do (format out "~:[~% ~;~]~s " first key)
                 (if (eq key :packages)
                     (format out "(~{~s~^~%  ~})" value)
                     (prin1 value out)))
        (format out ")~%")))))

(defun export-sources (packages directory &key roots target)
  "Copy the trees of PACKAGES, the SOURCE-PACKAGEs of a closure, to
   DIRECTORY/NAME/ and write DIRECTORY/closure.sexp, which names them, TARGET
   and ROOTS, the systems whose closure it is. An ASDF :tree entry of
   DIRECTORY finds all of it. An earlier export there is replaced, or left as
   it is when it has the same packages by digest; anything else in DIRECTORY
   signals EXPORT-DIRECTORY-IN-USE. → DIRECTORY."
  (let* ((directory (uiop:ensure-directory-pathname directory))
         (record (closure-record packages roots target))
         (file (merge-pathnames +closure-file+ directory))
         (previous (and (probe-file file) (ignore-errors (read-sexp-file file))))
         (staging (uiop:ensure-directory-pathname
                   (format nil "~a.new" (string-right-trim "/\\" (namestring directory))))))
    (when (uiop:directory-exists-p directory)
      (let ((own (cons +closure-file+ (and (listp previous)
                                           (mapcar (lambda (package) (getf package :name))
                                                   (getf previous :packages))))))
        (dolist (entry (directory-entries directory))
          (unless (member entry own :test #'equal)
            (error 'export-directory-in-use :directory directory :entry entry)))))
    (cond
      ((and previous (equal previous record) (every #'source-package-digest packages))
       (msg "~&; cl-repo: ~a has these ~d packages~%"
            (uiop:native-namestring directory) (length packages)))
      (t
       (flet ((delete-tree (tree)
                (uiop:delete-directory-tree tree :validate (lambda (p) (uiop:pathname-equal p tree))
                                                 :if-does-not-exist :ignore)))
         (delete-tree staging)
         (unwind-protect
              (progn
                (ensure-directories-exist staging)
                (dolist (package packages)
                  (copy-package-tree (source-package-directory package)
                                     (merge-pathnames (format nil "~a/" (source-package-name package))
                                                      staging)))
                (drop-carried-asds staging packages)
                (write-closure-record record (merge-pathnames +closure-file+ staging))
                (delete-tree directory)
                (rename-directory staging directory))
           (delete-tree staging)))
       (msg "~&; cl-repo: exported ~d package~:p to ~a~%"
            (length packages) (uiop:native-namestring directory))))
    directory))
