(defpackage :cl-repository-packager/layer-builder
  (:use :cl)
  (:import-from :babel #:string-to-octets)
  (:import-from :flexi-streams)
  (:import-from :salza2)
  (:import-from :chipz)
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
   Returns the archive as an octet vector."
  (let ((output (flexi-streams:make-in-memory-output-stream :element-type '(unsigned-byte 8)))
        (executables (executable-files (mapcar #'cdr file-pairs))))
    (let ((gzip-stream (salza2:make-compressing-stream 'salza2:gzip-compressor output)))
      (dolist (pair file-pairs)
        (let* ((rel-path (car pair))
               (abs-path (cdr pair))
               (content (read-file-octets abs-path))
               (name (if tar-prefix
                         (concatenate 'string tar-prefix (namestring rel-path))
                         (namestring rel-path))))
          (write-tar-entry gzip-stream name content
                           :mode (if (gethash (uiop:native-namestring abs-path) executables)
                                     #o755
                                     #o644))))
      (write-tar-eof gzip-stream)
      (close gzip-stream))
    (let* ((raw (flexi-streams:get-output-stream-sequence output))
           (data (if (typep raw '(simple-array (unsigned-byte 8) (*)))
                     raw
                     (coerce raw '(simple-array (unsigned-byte 8) (*))))))
      (verify-tar-gzip data (mapcar (lambda (pair)
                                      (if tar-prefix
                                          (concatenate 'string tar-prefix (namestring (car pair)))
                                          (namestring (car pair))))
                                    file-pairs))
      data)))

(defun verify-tar-gzip (data expected-names)
  "Gunzip DATA and walk its tar headers. Signal an error unless every header
checksums and the entries are exactly EXPECTED-NAMES in order. A layer that
fails this must never be published."
  (let* ((tar (chipz:decompress nil 'chipz:gzip data))
         (offset 0)
         (names '()))
    (loop
      (when (> (+ offset 512) (length tar))
        (error "Tar layer truncated at ~D after ~A" offset (first names)))
      (let ((header (subseq tar offset (+ offset 512))))
        (when (every #'zerop header) (return))
        (let* ((stored (parse-integer (map 'string #'code-char (subseq header 148 155))
                                      :radix 8 :junk-allowed t))
               (sum (+ (reduce #'+ header :end 148) (* 8 (char-code #\Space))
                       (reduce #'+ header :start 156))))
          (unless (eql stored sum)
            (error "Tar layer header at ~D is damaged (after ~A)" offset (or (first names) "the start"))))
        (let* ((name-end (or (position 0 header :end 100) 100))
               (prefix-end (or (position 0 header :start 345 :end 500) 500))
               (name (babel:octets-to-string (subseq header 0 name-end) :encoding :utf-8))
               (prefix (babel:octets-to-string (subseq header 345 prefix-end) :encoding :utf-8))
               (size (parse-integer (map 'string #'code-char (subseq header 124 135)) :radix 8)))
          (push (if (plusp (length prefix)) (concatenate 'string prefix "/" name) name) names)
          (incf offset (+ 512 (* 512 (ceiling size 512)))))))
    (let ((names (nreverse names)))
      (unless (equal names expected-names)
        (error "Tar layer entries differ from the files packed: ~D entries, ~D files~@[, first difference ~A~]"
               (length names) (length expected-names)
               (loop for a in names for b in expected-names unless (equal a b) return (list a b)))))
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
             (format s "Tar entry name ~s (~d bytes) does not fit the ustar prefix(155)/name(100) fields. The client extractor reads no PAX/GNU long names, so the packager refuses the path instead of truncating it: shorten or exclude it."
                     (tar-entry-name-too-long-name c)
                     (length (babel:string-to-octets (tar-entry-name-too-long-name c)
                                                     :encoding :utf-8))))))

(defun split-tar-name (name)
  "Split NAME into (prefix . name) for ustar format.
   Name field max 100 bytes, prefix field max 155 bytes.
   Split at the last / that keeps name <= 100 and prefix <= 155."
  (if (<= (length name) 100)
      (cons "" name)
      (let ((slash-pos nil))
        (loop for i from (min (1- (length name)) 155) downto 1
              when (char= (char name i) #\/)
                do (setf slash-pos i) (return))
        (if (and slash-pos (<= (- (length name) slash-pos 1) 100))
            (cons (subseq name 0 slash-pos) (subseq name (1+ slash-pos)))
            ;; Truncating would silently corrupt the archive; refuse instead.
            (error 'tar-entry-name-too-long :name name)))))

(defun write-tar-entry (stream name content &key (mode #o644))
  "Write a single tar entry (POSIX ustar header + data). MODE: permission bits."
  (let* ((split (split-tar-name name))
         (prefix-str (car split))
         (name-str (cdr split))
         (name-bytes (babel:string-to-octets name-str :encoding :utf-8))
         (prefix-bytes (babel:string-to-octets prefix-str :encoding :utf-8))
         (header (make-array 512 :element-type '(unsigned-byte 8) :initial-element 0))
         (size (length content)))
    ;; name field (0-99)
    (replace header name-bytes :end1 (min 100 (length name-bytes)))
    ;; mode field (100-107)
    (write-octal header 100 mode 8)
    ;; uid/gid (108-123) - 0
    (write-octal header 108 0 8)
    (write-octal header 116 0 8)
    ;; size (124-135)
    (write-octal header 124 size 12)
    ;; mtime (136-147) - current time
    (write-octal header 136 (- (get-universal-time) 2208988800) 12)
    ;; typeflag (156) - '0' regular file
    (setf (aref header 156) (char-code #\0))
    ;; magic (257-262) "ustar\0" + version "00"
    (let ((magic (babel:string-to-octets "ustar" :encoding :ascii)))
      (replace header magic :start1 257))
    (setf (aref header 263) (char-code #\0))
    (setf (aref header 264) (char-code #\0))
    ;; prefix field (345-499)
    (when (plusp (length prefix-bytes))
      (replace header prefix-bytes :start1 345 :end1 (min 500 (+ 345 (length prefix-bytes)))))
    ;; Compute checksum (field bytes treated as spaces per POSIX)
    (fill header (char-code #\Space) :start 148 :end 156)
    (let ((sum (reduce #'+ header)))
      (write-octal header 148 sum 7))
    ;; Write header
    (write-sequence header stream)
    ;; Write content. Never a zero-length write: salza2's MERGE-INPUT, given
    ;; no octets when its input sits on a 32 KiB boundary, compresses the
    ;; previous 32 KiB block again, and that stale copy lands where the next
    ;; header belongs (cl-repository-client 0.25.0: an empty .gitkeep at
    ;; offset 327680 = 10 x 32 KiB).
    (when (plusp size)
      (write-sequence content stream))
    ;; Pad to 512-byte boundary
    (let ((remainder (mod size 512)))
      (when (plusp remainder)
        (write-sequence (make-array (- 512 remainder)
                                    :element-type '(unsigned-byte 8)
                                    :initial-element 0)
                        stream)))))

(defun write-tar-eof (stream)
  "Write two 512-byte zero blocks to mark end of tar archive."
  (let ((zeros (make-array 1024 :element-type '(unsigned-byte 8) :initial-element 0)))
    (write-sequence zeros stream)))

(defun write-octal (buf offset value width)
  "Write VALUE as octal ASCII string into BUF at OFFSET with WIDTH characters."
  (let ((str (format nil "~v,'0o" (1- width) value)))
    (loop for i from 0 below (min (length str) (1- width))
          do (setf (aref buf (+ offset i)) (char-code (char str i))))
    (setf (aref buf (+ offset (1- width))) 0)))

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
