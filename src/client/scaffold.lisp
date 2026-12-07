(defpackage :cl-repository-client/scaffold
  (:use :cl)
  (:export #:cmd-init
           #:scaffold-files
           #:*templates*
           #:init-error
           #:init-error-message
           #:project-name-error
           #:project-name-error-name
           #:unknown-template
           #:project-file-exists
           #:project-file-exists-paths
           #:project-file-exists-directory))
(in-package :cl-repository-client/scaffold)

;;; `cl-repo init [name] [--template library|protocol|app]` (#322): a new
;;; project in the first-party shape. The .asd with a Rove test system, the
;;; canned test-system.yml and publish-source.yml workflows, README, LICENSE,
;;; .gitignore (cl-repo.lock, .cl-repository/) and .gitattributes (LF).
;;; The files are templates/init/<template>/ over templates/init/common/ in
;;; the client tree. File names: `__name__` is the project name, a leading
;;; `dot-` is a dot, `.tmpl` is dropped (no template is seen as a real .asd
;;; or .lisp file). Contents: {{name}}, {{stem}}, {{STEM}}, {{description}},
;;; {{author}}, {{license}}, {{year}}.

(defparameter *templates*
  '(("library" . "A Common Lisp library.")
    ("protocol" . "A CLOS protocol with an in-memory reference backend.")
    ("app" . "A command-line program."))
  "Template name → default description, in the order `cl-repo init --help` lists them.")

(defparameter *kept-files* '("README.md" "LICENSE")
  "Files an existing directory keeps as they are (a fresh GitHub clone has them).")

(defparameter *merged-files* '(".gitignore" ".gitattributes")
  "Files an existing directory keeps, with the template's missing lines appended.")

;;; Conditions

(define-condition init-error (error)
  ((message :initarg :message :initform nil :reader init-error-message))
  (:documentation "Base condition of `cl-repo init`.")
  (:report (lambda (c s) (format s "cl-repo init: ~a" (init-error-message c)))))

(define-condition project-name-error (init-error)
  ((name :initarg :name :reader project-name-error-name))
  (:documentation "NAME cannot name an ASDF system and its directory.")
  (:report (lambda (c s)
             (format s "cl-repo init: ~s is not a project name (lower-case letters, digits, ~
                        and . _ + - after the first character)"
                     (project-name-error-name c)))))

(define-condition unknown-template (init-error)
  ((template :initarg :template :reader unknown-template-name))
  (:report (lambda (c s)
             (format s "cl-repo init: no template ~s (one of: ~{~a~^, ~})"
                     (unknown-template-name c) (mapcar #'car *templates*)))))

(define-condition project-file-exists (init-error)
  ((directory :initarg :directory :reader project-file-exists-directory)
   (paths :initarg :paths :reader project-file-exists-paths))
  (:documentation "The target directory already has files the template would
   write. Nothing was written.")
  (:report (lambda (c s)
             (format s "cl-repo init: ~a already has ~{~a~^, ~}; nothing written"
                     (uiop:native-namestring (project-file-exists-directory c))
                     (project-file-exists-paths c)))))

;;; Names

(defun valid-project-name-p (name)
  (and (stringp name)
       (plusp (length name))
       (or (lower-case-p (char name 0)) (digit-char-p (char name 0)))
       (every (lambda (ch)
                (or (and (alpha-char-p ch) (lower-case-p ch) (char< ch (code-char 128)))
                    (digit-char-p ch)
                    (find ch "._+-")))
              name)
       (not (search ".." name))))

(defun check-project-name (name)
  (unless (valid-project-name-p name)
    (error 'project-name-error :name name))
  name)

(defun name-stem (name)
  "\"kv-protocol\" → \"kv\": the prefix a protocol's conditions and backends carry."
  (let ((suffix "-protocol"))
    (if (and (> (length name) (length suffix))
             (string= suffix name :start2 (- (length name) (length suffix))))
        (subseq name 0 (- (length name) (length suffix)))
        name)))

(defun lisp-string-safe (text)
  "TEXT fit for a Lisp string literal and a Markdown line: no double quote,
   backslash or line break."
  (substitute-if #\Space (lambda (ch) (member ch '(#\Newline #\Return #\Tab)))
                 (remove #\\ (substitute #\' #\" text))))

;;; Templates

(defun template-root ()
  (asdf:system-relative-pathname "cl-repository-client" "templates/init/"))

(defun template-file-list (dir)
  "Relative path (\"src/__name__.lisp.tmpl\") → absolute path, for every file under DIR."
  (let ((files nil))
    (uiop:collect-sub*directories
     dir (constantly t) (constantly t)
     (lambda (sub)
       (dolist (f (uiop:directory-files sub))
         (push (cons (substitute #\/ #\\ (enough-namestring f dir)) f) files))))
    files))

(defun replace-all (text old new)
  (with-output-to-string (out)
    (loop with start = 0
          for pos = (search old text :start2 start)
          do (write-string text out :start start :end (or pos (length text)))
          while pos
          do (write-string new out)
             (setf start (+ pos (length old))))))

(defun render (text bindings)
  (loop for (key . value) in bindings
        do (setf text (replace-all text (format nil "{{~a}}" key) value)))
  text)

(defun output-path (template-path name)
  "src/__name__.lisp.tmpl → src/NAME.lisp; dot-github/x.yml.tmpl → .github/x.yml."
  (let* ((path (replace-all template-path "__name__" name))
         (path (if (uiop:string-suffix-p path ".tmpl")
                   (subseq path 0 (- (length path) (length ".tmpl")))
                   path)))
    (format nil "~{~a~^/~}"
            (mapcar (lambda (part)
                      (if (uiop:string-prefix-p "dot-" part)
                          (concatenate 'string "." (subseq part 4))
                          part))
                    (uiop:split-string path :separator "/")))))

(defun current-year ()
  (nth-value 5 (decode-universal-time (get-universal-time))))

(defun default-author ()
  "git's user.name, else the login name, else \"Unknown\"."
  (let ((git (ignore-errors
              (string-trim '(#\Space #\Newline #\Return)
                           (uiop:run-program '("git" "config" "user.name")
                                             :output :string :error-output nil
                                             :ignore-error-status t)))))
    (or (and git (plusp (length git)) git)
        (uiop:getenvp "USER")
        (uiop:getenvp "USERNAME")
        "Unknown")))

(defun scaffold-files (name &key (template "library") author description
                                 (license "MIT") (year (current-year)))
  "The files of a new project NAME from TEMPLATE: a list of (relative-path .
   text), sorted by path. Signals PROJECT-NAME-ERROR or UNKNOWN-TEMPLATE."
  (check-project-name name)
  (let ((entry (assoc template *templates* :test #'string=)))
    (unless entry
      (error 'unknown-template :template template))
    (let* ((root (template-root))
           (stem (name-stem name))
           (bindings `(("name" . ,name)
                       ("stem" . ,stem)
                       ("STEM" . ,(string-upcase stem))
                       ("description" . ,(lisp-string-safe (or description (cdr entry))))
                       ("author" . ,(lisp-string-safe (or author (default-author))))
                       ("license" . ,(lisp-string-safe license))
                       ("year" . ,(princ-to-string year))))
           (files (make-hash-table :test 'equal)))
      ;; common/ first: a template's own file replaces the shared one.
      (dolist (dir (list "common/" (concatenate 'string template "/")))
        (loop for (rel . abs) in (template-file-list (merge-pathnames dir root))
              do (setf (gethash (output-path rel name) files)
                       (render (uiop:read-file-string abs :external-format :utf-8) bindings))))
      ;; The MIT text names MIT; another license brings its own file.
      (unless (string-equal license "MIT")
        (remhash "LICENSE" files))
      (sort (loop for path being the hash-keys of files using (hash-value text)
                  collect (cons path text))
            #'string< :key #'car))))

;;; Writing

(defun missing-lines (existing text)
  "Lines of TEXT that EXISTING (a file's text) lacks."
  (let ((have (uiop:split-string (remove #\Return existing) :separator '(#\Newline))))
    (remove-if (lambda (line) (or (string= line "") (member line have :test #'string=)))
               (uiop:split-string text :separator '(#\Newline)))))

(defun write-text (path text &key append)
  (ensure-directories-exist path)
  (with-open-file (s path :direction :output :external-format :utf-8
                          :if-exists (if append :append :error)
                          :if-does-not-exist :create)
    (write-string text s)))

(defun cmd-init (name &key (template "library") directory author description
                           (license "MIT") (year (current-year))
                           (stream *standard-output*))
  "`cl-repo init`: write a new project NAME from TEMPLATE into DIRECTORY
   (default ./NAME/; with NAME omitted, the current directory, which names
   it). An existing directory keeps its README.md and LICENSE, and gets the
   missing lines of .gitignore and .gitattributes; any other file the
   template writes must be absent, or PROJECT-FILE-EXISTS is signalled and
   nothing is written. Returns the relative paths written."
  (let* ((directory (uiop:ensure-directory-pathname
                     (or directory
                         (if name
                             (merge-pathnames (concatenate 'string name "/") (uiop:getcwd))
                             (uiop:getcwd)))))
         (name (or name (car (last (pathname-directory directory)))))
         (files (scaffold-files name :template template :author author
                                     :description description :license license :year year))
         (conflicts (loop for (path) in files
                          when (and (probe-file (merge-pathnames path directory))
                                    (not (member path *kept-files* :test #'string=))
                                    (not (member path *merged-files* :test #'string=)))
                            collect path)))
    (when conflicts
      (error 'project-file-exists :directory directory :paths conflicts))
    (let ((written nil))
      (loop for (path . text) in files
            for target = (merge-pathnames path directory)
            do (cond
                 ((not (probe-file target))
                  (write-text target text)
                  (push path written))
                 ((member path *merged-files* :test #'string=)
                  (let* ((old (uiop:read-file-string target))
                         (add (missing-lines old text)))
                    (when add
                      (write-text target
                                  (format nil "~:[~;~%~]~{~a~%~}"
                                          (and (plusp (length old))
                                               (char/= #\Newline (char old (1- (length old)))))
                                          add)
                                  :append t)
                      (push path written))))))
      (setf written (nreverse written))
      (format stream "~&Created ~a project ~a in ~a~%"
              template name (uiop:native-namestring directory))
      (dolist (path written)
        (format stream "  ~a~%" path))
      (format stream "~&Next:~@[ cd ~a &&~] cl-repo test~%"
              (let ((cwd (uiop:getcwd)))
                (cond ((uiop:pathname-equal directory cwd) nil)
                      ((uiop:subpathp directory cwd)
                       (uiop:native-namestring (enough-namestring directory cwd)))
                      (t (uiop:native-namestring directory)))))
      written)))
