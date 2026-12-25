(defpackage :cl-repository-packager/layer-builder
  (:use :cl)
  (:import-from :babel #:string-to-octets)
  (:import-from :flexi-streams)
  (:import-from :compression-protocol)
  (:import-from :compression-backend-chipz)
  (:import-from :yason)
  (:import-from :cl-oci/digest #:compute-digest #:format-digest)
  (:import-from :cl-oci/config #:+role-source+ #:+role-native-library+ #:+role-headers+
                #:+role-documentation+ #:+role-cffi-grovel-output+ #:+role-cffi-wrapper+
                #:+role-build-script+ #:+role-static-library+)
  (:export #:build-layer-from-directory
           #:build-layer-from-files
           #:check-source-launchers
           #:layer-result
           #:layer-result-data
           #:layer-result-digest
           #:layer-result-size
           #:layer-result-role
           #:layer-result-title
           #:tar-entry-name-too-long
           #:tar-entry-name-too-long-name))
(in-package :cl-repository-packager/layer-builder)

(defclass layer-result ()
  ((data :type (vector (unsigned-byte 8)) :initarg :data :accessor layer-result-data)
   (digest :type string :initarg :digest :accessor layer-result-digest)
   (size :type integer :initarg :size :accessor layer-result-size)
   (role :type string :initarg :role :accessor layer-result-role)
   (title :type (or null string) :initarg :title :accessor layer-result-title :initform nil)))

(defparameter *excluded-dirs*
  '(".git" ".qlot" ".lake" ".cl-repository" "__pycache__" "node_modules")
  "Directory names to exclude from packaging.
   .cl-repository is the setup-client bootstrap tree written into the
   checkout; packing it produces a multi-MB layer that can fail extract
   (parse-integer junk in string \"orm, manifes\").")

(defun excluded-dir-p (dir)
  "Return T if DIR's name matches an excluded directory."
  (let ((name (car (last (pathname-directory dir)))))
    (member name *excluded-dirs* :test #'string=)))

(defun symlinked-directory-p (dir)
  "T when DIR (found under a truename root) is reached through a symlink, or
   cannot be resolved at all. Its truename then differs from DIR itself."
  (let ((true (ignore-errors (truename dir))))
    (or (null true)
        (string/= (namestring true) (namestring dir)))))

(defun packable-subdirectory-p (dir &key quiet)
  "T when the walker should descend into DIR. Directory symlinks are never
   followed: a self-referencing one (trivial-glob's test-fixtures/circular-link)
   recursed until the tar entry name overflowed ustar (cl-repository#133), and
   one pointing outside the checkout would pack foreign files. The client's
   extractor skips symlink entries, so the link is left out with a note."
  (cond ((excluded-dir-p dir) nil)
        ((symlinked-directory-p dir)
         (unless quiet
           (format *error-output* "~&;; Packager: not following directory symlink ~a~%"
                   (uiop:native-namestring dir)))
         nil)
        (t t)))

(defun collect-files (directory &key (strip-prefix directory) quiet)
  "Recursively collect files under DIRECTORY (a truename). Directory symlinks
   are not followed. Returns list of (relative-path . absolute-path)."
  (let ((files nil))
    (uiop:collect-sub*directories
     directory
     (lambda (d) (not (excluded-dir-p d)))
     (lambda (d) (packable-subdirectory-p d :quiet quiet))
     (lambda (subdir)
       (dolist (f (uiop:directory-files subdir))
         (let ((rel (enough-namestring f strip-prefix)))
           (push (cons rel f) files)))))
    (nreverse files)))

(defun executable-files (paths &key any-execute)
  "Index regular files by native namestring. Tar uses the owner's execute
   bit. ANY-EXECUTE checks owner, group and other. Empty on Windows."
  (declare (ignorable paths any-execute))
  (let ((table (make-hash-table :test 'equal)))
    #-windows
    (loop for rest = (mapcar #'uiop:native-namestring paths) then (nthcdr 200 rest)
          while rest
          do (dolist (line (uiop:split-string
                            (uiop:run-program (append (list "find")
                                                      (subseq rest 0 (min 200 (length rest)))
                                                      (if any-execute
                                                          '("-prune" "-type" "f"
                                                            "(" "-perm" "-100" "-o" "-perm" "-010" "-o" "-perm" "-001" ")" "-print0")
                                                          '("-prune" "-type" "f" "-perm" "-100")))
                                              :output :string :error-output nil
                                              :ignore-error-status t)
                            :separator (if any-execute (list (code-char 0)) '(#\Newline))))
               (when (plusp (length line))
                 (setf (gethash line table) t))))
    table))

(defun import-path-p (path)
  (member "imports" (pathname-directory path) :test #'equal))

(defun github-fork-p (root)
  "Consult only local Actions metadata for the checkout being published."
  (let ((event (uiop:getenvp "GITHUB_EVENT_PATH"))
        (workspace (uiop:getenv-absolute-directory "GITHUB_WORKSPACE")))
    (when (and event (probe-file event)
               (or (null workspace) (uiop:subpathp root (truename workspace))))
      (with-open-file (in event :external-format :utf-8)
        (let* ((payload (yason:parse in))
               (repo (and (hash-table-p payload) (gethash "repository" payload))))
          (and (hash-table-p repo) (eq t (gethash "fork" repo))))))))

(defun third-party-source-p (root)
  (let ((qlfile (uiop:getenvp "PKG_QLFILE")))
    (or (import-path-p root)
        (and qlfile (import-path-p qlfile))
        (github-fork-p root)
        (zerop (nth-value 2 (uiop:run-program
                             '("git" "config" "--local" "--get" "remote.upstream.url")
                             :directory root :output nil :error-output nil
                             :ignore-error-status t))))))

(defun missing-windows-launchers (root)
  (let* ((*excluded-dirs* (cons "imports" *excluded-dirs*))
         (files (collect-files root :quiet t))
         (twins (make-hash-table :test 'equal)))
    (flet ((key (file)
             (cons (pathname-directory file) (string-downcase (pathname-name file)))))
      (loop for (nil . file) in files
            when (member (pathname-type file) '("cmd" "bat" "ps1" "exe" "ros")
                         :test #'string-equal)
              do (setf (gethash (key file) twins) t))
      (let* ((candidates (loop for pair in files
                               for file = (cdr pair)
                               unless (or (pathname-type file) (gethash (key file) twins))
                                 collect pair))
             (executables (executable-files (mapcar #'cdr candidates) :any-execute t)))
        (loop for (name . file) in candidates
              when (gethash (uiop:native-namestring file) executables)
                collect name)))))

(defun check-source-launchers (directory &key strict third-party)
  "Warn for extensionless executables without Windows twins and return their
   sorted relative paths. STRICT signals an error instead. Skip third-party
   sources and Windows hosts."
  (unless (or third-party (uiop:os-windows-p))
    (let ((root (truename (uiop:ensure-directory-pathname directory))))
      (unless (third-party-source-p root)
        (let ((missing (sort (missing-windows-launchers root) #'string<)))
          (when (and strict missing)
            (error "Missing Windows launchers for ~{~A~^, ~}" missing))
          (dolist (path missing)
            (warn "Missing Windows launcher for ~A" path))
          missing)))))

(defun make-tar-gzip-from-files (file-pairs &key tar-prefix)
  "Create a tar.gz archive from FILE-PAIRS ((relative-path . absolute-path) ...).
   When TAR-PREFIX is given (e.g. \"mylib-1.0/\"), prepend it to every entry name.
   A file with its owner execute bit set goes in as 0755, any other as 0644 (#388).
   Ustar through compression-protocol (#519): fixed dates, so the same files
   give the same layer. Returns the archive as an octet vector."
  (let* ((executables (executable-files (mapcar #'cdr file-pairs)))
         (names (mapcar (lambda (pair)
                          (if tar-prefix
                              (concatenate 'string tar-prefix (namestring (car pair)))
                              (namestring (car pair))))
                        file-pairs))
         (entries (loop for (nil . abs-path) in file-pairs
                        for name in names
                        collect (list name (read-file-octets abs-path)
                                      :mode (if (gethash (uiop:native-namestring abs-path) executables)
                                                #o755
                                                #o644))))
         (tar (handler-case (compression-protocol:write-archive-bytes entries :format :ustar)
                (compression-protocol:tar-name-error (e)
                  (error 'tar-entry-name-too-long :name (compression-protocol:tar-name-error-name e)))))
         (data (compression-protocol:compress tar :algorithm :gzip)))
    (verify-tar-gzip data names)
    data))

(defun verify-tar-gzip (data expected-names)
  "Read DATA back through compression-protocol, which checks every header's
checksum. Signal an error unless the entries are exactly EXPECTED-NAMES in
order. A layer that fails this must never be published."
  (let ((names (handler-case
                   (mapcar #'compression-protocol:archive-entry-name
                           (compression-protocol:archive-entries
                            (compression-protocol:open-archive data :format :tar.gz)))
                 (compression-protocol:compression-error (e)
                   (error "Tar layer is damaged: ~a" e)))))
    (unless (equal names expected-names)
      (error "Tar layer entries differ from the files packed: ~D entries, ~D files~@[, first difference ~A~]"
             (length names) (length expected-names)
             (loop for a in names for b in expected-names unless (equal a b) return (list a b))))
    t))

(defun read-file-octets (path)
  "Read a file as an octet vector."
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((buf (make-array (file-length s) :element-type '(unsigned-byte 8))))
      (read-sequence buf s)
      buf)))

(define-condition tar-entry-name-too-long (error)
  ((name :initarg :name :reader tar-entry-name-too-long-name))
  (:report (lambda (c s)
             (format s "Tar entry name ~s (~d bytes) does not fit the ustar prefix(155)/name(100) fields. Clients before 0.41.0 read no PAX long names, so the packager refuses the path instead of writing one: shorten or exclude it."
                     (tar-entry-name-too-long-name c)
                     (length (babel:string-to-octets (tar-entry-name-too-long-name c)
                                                     :encoding :utf-8))))))

(defun build-layer-from-directory (directory role &key (strip-prefix directory) tar-prefix)
  "Build a tar+gzip layer from all files in DIRECTORY.
   TAR-PREFIX: when given, prepend to every entry name (e.g. \"mylib-1.0/\").
   Returns a LAYER-RESULT."
  (let* ((files (collect-files (truename directory) :strip-prefix (truename strip-prefix)))
         (data (make-tar-gzip-from-files files :tar-prefix tar-prefix))
         (digest-obj (compute-digest data)))
    (make-instance 'layer-result
                   :data data
                   :digest (format-digest digest-obj)
                   :size (length data)
                   :role role)))

(defun build-layer-from-files (file-pairs role &key tar-prefix)
  "Build a tar+gzip layer from explicit FILE-PAIRS. Returns a LAYER-RESULT.
   TAR-PREFIX, when given, is prepended to every entry name in the tarball."
  (let* ((data (make-tar-gzip-from-files file-pairs :tar-prefix tar-prefix))
         (digest-obj (compute-digest data)))
    (make-instance 'layer-result
                   :data data
                   :digest (format-digest digest-obj)
                   :size (length data)
                   :role role)))
