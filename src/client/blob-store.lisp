(defpackage :cl-repository-client/blob-store
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg)
  (:import-from :cl-oci/digest #:digest-algorithm #:digest-hex #:format-digest #:verify-file-digest)
  (:import-from :cl-oci/conditions #:oci-digest-mismatch)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file)
  (:export #:blob-store-directory
           #:own-blob-store-directory
           #:stored-blob
           #:store-blob
           #:old-blobs
           #:stored-octets))
(in-package :cl-repository-client/blob-store)

;;; Layers kept after an install (#638), so that a repair, another store (a
;;; tool's private one, CI's) or a version that came back pulls nothing. The
;;; layout is the one of the OCI image layout and of oras's cache:
;;; blobs/<algorithm>/<hex>, nothing else. oras and cl-repo can share a
;;; directory (ORAS_CACHE): a blob is named by its content, so it does not
;;; matter who wrote it. A file appears under its name only when it is whole
;;; (oras fails on a damaged one), and its digest is checked each time it is
;;; used.

(defun own-blob-store-directory ()
  "<XDG_CACHE_HOME>/cl-repository/oci/, the default place, cl-repo's own."
  (uiop:xdg-cache-home "cl-repository" "oci/"))

(defun blob-store-directory ()
  "Where layers are kept: CL_REPO_BLOB_CACHE when it names a directory, NIL (they
   are not kept) when it is 0, off or no, else ORAS_CACHE when set, else
   OWN-BLOB-STORE-DIRECTORY."
  (flet ((directory-in (variable)
           (let ((v (uiop:getenv variable)))
             (and v (plusp (length v))
                  (uiop:ensure-directory-pathname (uiop:parse-native-namestring v))))))
    (if (member (uiop:getenv "CL_REPO_BLOB_CACHE") '("0" "off" "no" "false") :test #'equalp)
        nil
        (or (directory-in "CL_REPO_BLOB_CACHE")
            (directory-in "ORAS_CACHE")
            (own-blob-store-directory)))))

(defun blob-file (digest)
  "Where the blob of DIGEST is or goes, or NIL when none are kept. DIGEST comes
   from a manifest: one that is not an algorithm name and hex digits names no
   file (sha256:../../x)."
  (let ((directory (blob-store-directory))
        (algorithm (digest-algorithm digest))
        (hex (digest-hex digest)))
    (and directory
         (member algorithm '("sha256" "sha512") :test #'equal)
         (plusp (length hex))
         (every (lambda (c) (find c "0123456789abcdef")) hex)
         (merge-pathnames (make-pathname :directory (list :relative "blobs" algorithm) :name hex :type nil)
                          directory))))

(defun stored-blob (digest)
  "The file that holds the blob of DIGEST, its content checked, or NIL. One
   that does not match is deleted."
  (let ((file (blob-file digest)))
    (when (and file (probe-file file))
      (handler-case (progn (verify-file-digest file digest) file)
        (oci-digest-mismatch ()
          (msg "~&; cl-repo: the kept layer ~a is damaged; pulling it again~%" (format-digest digest))
          (uiop:delete-file-if-exists file)
          nil)
        ;; deleted by another process between the two looks
        (file-error () nil)))))

(defun store-blob (digest source)
  "Keep the blob of DIGEST: SOURCE, its octets or a file that holds them, both
   already checked against it. A store that cannot be written is no error: it is
   only a cache. → the file, or NIL."
  (let ((file (blob-file digest)))
    (when file
      (handler-case
          (progn
            (ensure-directories-exist file)
            (unless (probe-file file)
              (with-atomic-output-file (out file :element-type '(unsigned-byte 8))
                (etypecase source
                  ((vector (unsigned-byte 8)) (write-sequence source out))
                  (pathname (with-open-file (in source :element-type '(unsigned-byte 8))
                              (uiop:copy-stream-to-stream in out :element-type '(unsigned-byte 8)
                                                                 :buffer-size 65536))))))
            file)
        ((or file-error stream-error) (e)
          (msg "~&; cl-repo: could not keep the layer ~a: ~a~%" (format-digest digest) e)
          nil)))))

(defun stored-octets (digest)
  "The octets of the blob of DIGEST, for a small one (a manifest, a config), or NIL."
  (let ((file (stored-blob digest)))
    (when file
      (handler-case
          (with-open-file (in file :element-type '(unsigned-byte 8))
            (let ((octets (make-array (file-length in) :element-type '(unsigned-byte 8))))
              (read-sequence octets in)
              octets))
        (file-error () nil)))))

(defun old-blobs (seconds &key (now (get-universal-time)))
  "The files in cl-repo's own store written more than SECONDS ago. A directory
   shared with oras (ORAS_CACHE) or named by CL_REPO_BLOB_CACHE is its owner's
   to clean."
  (let ((root (merge-pathnames "blobs/" (own-blob-store-directory))))
    (loop for directory in (and (uiop:directory-exists-p root) (uiop:subdirectories root))
          append (loop for file in (uiop:directory-files directory)
                       for date = (ignore-errors (file-write-date file))
                       when (and date (> (- now date) seconds)) collect file))))
