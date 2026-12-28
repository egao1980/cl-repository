(defpackage :cl-repository-client/integrity
  (:use :cl)
  (:import-from :cl-oci/runtime #:*quiet* #:msg)
  (:import-from :cl-oci/digest #:compute-file-digest #:format-digest)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:with-data-syntax
                #:read-sexp-file #:temp-file-name-p #:sorted-subdirectories)
  (:export #:record-file-manifest
           #:load-manifest
           #:verify-installed-system
           #:verify-all-systems
           #:verification-result
           #:verification-result-name
           #:verification-result-version
           #:verification-result-status
           #:verification-result-modified-files
           #:verification-result-added-files
           #:verification-result-removed-files
           #:*manifest-filename*))
(in-package :cl-repository-client/integrity)

(defvar *manifest-filename* ".cl-repo-manifest.sexp"
  "Name of the per-system file integrity manifest.")

(defstruct verification-result
  "Result of verifying an installed system against its file manifest."
  name version status modified-files added-files removed-files)

;;; --- Recording ---

(defun hash-file (path)
  "Compute SHA-256 digest of a file (streaming). Returns formatted digest string."
  (format-digest (compute-file-digest path)))

(defun directory-entries (dir)
  "→ (values files subdirectories) of DIR, pathnames. Listing a directory
   costs by the entry (on Windows about 0.25 ms each, #579), so where one
   listing tells files from directories it is the only one."
  (let ((entries (directory (merge-pathnames uiop:*wild-file-for-directory* dir))))
    #+sbcl
    (values (remove-if #'uiop:directory-pathname-p entries)
            (remove-if-not #'uiop:directory-pathname-p entries))
    #-sbcl
    (values (remove-if #'uiop:directory-pathname-p entries)
            (uiop:subdirectories dir))))

(defun collect-files (directory &key remove-stale-temps)
  "Recursively collect all regular files under DIRECTORY.
   Returns list of relative pathname strings, sorted alphabetically.
   Excludes the manifest file itself and the installed-digest record
   (.cl-repo-digest, #226): both are the client's, not the system's.
   With REMOVE-STALE-TEMPS, a temp file TEMP-FILE-NAME-P recognises is
   deleted on the way and not collected."
  (let ((root (uiop:ensure-directory-pathname (truename directory)))
        (files nil))
    (labels ((walk (dir)
               (multiple-value-bind (entries subdirectories) (directory-entries dir)
                 (dolist (entry entries)
                   (let ((rel (enough-namestring entry root)))
                     (unless (or (member rel (list *manifest-filename* ".cl-repo-digest")
                                         :test #'string=)
                                 (and remove-stale-temps
                                      (temp-file-name-p (file-namestring entry))
                                      (ignore-errors (delete-file entry))))
                       (push rel files))))
                 (dolist (subdir subdirectories)
                   (walk subdir)))))
      (walk root))
    (sort files #'string<)))

(defun index-installed-asds (dir files)
  "Reuse the manifest walk. ASDF stops at this per-version cache, including
   in fresh images. Keep paths relative so staging can be renamed intact."
  (let* ((name ".cl-source-registry.cache")
         (cache (merge-pathnames name dir))
         (excluded (list* ".qlot" ".cl-repository"
                          asdf/source-registry:*default-source-registry-exclusions*))
         (asds (loop for file in files
                     when (uiop:string-suffix-p file ".asd")
                       unless (intersection (pathname-directory (pathname file)) excluded :test #'equal)
                         collect (uiop:unix-namestring (pathname file)))))
    (cond
      (asds
       (with-atomic-output-file (s cache)
         (with-standard-io-syntax
             (write (cons :source-registry-cache asds) :stream s)
           (terpri s)))
       (adjoin name files :test #'string=))
      ((member name files :test #'string=)
       (uiop:delete-file-if-exists cache)
       (remove name files :test #'string=))
      (t files))))

(defun record-file-manifest (install-dir &key known-digest)
  "Record SHA-256 digests of all files in INSTALL-DIR to a manifest file.
   Called after system extraction is complete. Temp files a failed or older
   client left behind (LICENSE.tmp-N, cl-repository#102) are deleted on the
   same walk: they are not part of the system and must not be recorded as if
   they were.
   KNOWN-DIGEST: a function of a file's pathname that returns its digest
   (\"sha256:...\") when the caller knows it, having just written the file,
   else NIL; only the other files are read (#579)."
  (let* ((dir (uiop:ensure-directory-pathname install-dir))
         (manifest-path (merge-pathnames *manifest-filename* dir))
         (files (index-installed-asds dir (collect-files dir :remove-stale-temps t)))
         (entries (mapcar (lambda (rel)
                            (let ((path (merge-pathnames rel dir)))
                              (cons rel (or (and known-digest (funcall known-digest path))
                                            (hash-file path)))))
                          files)))
    (with-atomic-output-file (s manifest-path)
      (format s ";;; cl-repo file manifest -- auto-generated, do not edit~%")
      (with-data-syntax
        (prin1 `((:manifest-version . 1)
                 (:files . ,entries))
               s))
      (terpri s))
    (msg "~&  Recorded file manifest (~d files)~%" (length entries))
    entries))

;;; --- Verification ---

(defun load-manifest (install-dir)
  "Load file manifest from INSTALL-DIR. Returns alist of (rel-path . digest) or NIL."
  (let ((path (merge-pathnames *manifest-filename*
                               (uiop:ensure-directory-pathname install-dir))))
    (handler-case
        (cdr (assoc :files (read-sexp-file path)))
      (error () nil))))

(defun verify-installed-system (install-dir &key name version)
  "Verify files in INSTALL-DIR against its manifest.
   Returns a VERIFICATION-RESULT."
  (let* ((dir (uiop:ensure-directory-pathname install-dir))
         (manifest (load-manifest dir)))
    (unless manifest
      (return-from verify-installed-system
        (make-verification-result :name name :version version :status :no-manifest)))
    (let ((manifest-ht (make-hash-table :test 'equal))
          (modified nil)
          (added nil)
          (removed nil))
      ;; Index manifest entries
      (dolist (entry manifest)
        (setf (gethash (car entry) manifest-ht) (cdr entry)))
      ;; Check current files on disk
      (dolist (rel (collect-files dir))
        (let ((expected (gethash rel manifest-ht)))
          (cond
            ((null expected)
             (push rel added))
            (t
             (let ((actual (hash-file (merge-pathnames rel dir))))
               (unless (string= expected actual)
                 (push rel modified)))
             (remhash rel manifest-ht)))))
      ;; Remaining entries in ht = removed files
      (maphash (lambda (k v) (declare (ignore v)) (push k removed)) manifest-ht)
      (make-verification-result
       :name name
       :version version
       :status (if (and (null modified) (null added) (null removed)) :ok :modified)
       :modified-files (sort modified #'string<)
       :added-files (sort added #'string<)
       :removed-files (sort removed #'string<)))))

(defun defines-system-p (version-dir name)
  "An ASD may live below the version directory, including a bundled system."
  (directory (merge-pathnames (make-pathname :directory '(:relative :wild-inferiors)
                                             :name name :type "asd")
                              version-dir)))

(defun verify-all-systems (systems-root &key system-name link-target)
  "Check installed versions and report provides links whose targets no
   longer define the alias. LINK-TARGET also recognizes Windows junctions."
  (let ((root (uiop:truename* systems-root))
        (results nil))
    (when root
      (dolist (dir (sorted-subdirectories root))
        (let ((name (car (last (pathname-directory dir)))))
          (when (or (null system-name) (string-equal system-name name))
            (let ((target (if link-target
                              (funcall link-target name)
                              (let ((true (uiop:truename* dir)))
                                (unless (uiop:pathname-equal true dir) true)))))
              (cond
                (target
                 (unless (and (uiop:subpathp target root)
                              (uiop:directory-exists-p target)
                              (some (lambda (v) (defines-system-p v name))
                                    (uiop:subdirectories target)))
                   (push (make-verification-result :name name :status :stale-link) results)))
                (t
                 (dolist (version-dir (sorted-subdirectories dir))
                   (let* ((version (car (last (pathname-directory version-dir))))
                          (result (verify-installed-system version-dir :name name :version version)))
                     ;; A manifest can be internally consistent yet describe
                     ;; another package's files (#139).
                     (unless (defines-system-p version-dir name)
                       (setf (verification-result-status result) :missing-asd))
                     (push result results))))))))))
    (nreverse results)))
