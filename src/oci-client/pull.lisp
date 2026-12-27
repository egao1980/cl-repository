(defpackage :cl-oci-client/pull
  (:use :cl)
  (:import-from :babel #:octets-to-string #:string-to-octets)
  (:import-from :cl-oci-client/registry #:registry #:registry-request #:registry-url
                #:registry-request-batch #:blob-timeout)
  (:import-from :cl-oci-client/conditions #:not-found-error #:registry-error)
  (:import-from :cl-oci/media-types #:+oci-image-manifest-v1+ #:+oci-image-index-v1+
                #:+docker-manifest-v2+ #:+docker-manifest-list-v2+)
  (:import-from :cl-oci/digest #:parse-digest #:verify-digest)
  (:import-from :cl-oci/serialization #:from-json)
  (:import-from :cl-oci/manifest #:manifest)
  (:import-from :cl-oci/image-index #:image-index)
  (:import-from :yason)
  (:export #:pull-manifest
           #:pull-manifest-raw
           #:parse-manifest-body
           #:*default-accept*
           #:pull-blob
           #:head-manifest
           #:head-blob
           #:manifest-exists-p
           #:blob-exists-p
           #:*pull-cache*
           #:remember-pull
           #:pull-blob-to-file
           #:prefetch-blobs
           #:take-pulled-blob))
(in-package :cl-oci-client/pull)

(defparameter *default-accept*
  (format nil "~a, ~a, ~a, ~a"
          +oci-image-manifest-v1+ +oci-image-index-v1+
          +docker-manifest-v2+ +docker-manifest-list-v2+))

;;; Pulls within one operation
;;;
;;; Resolution reads each package's manifest and config blob; installing
;;; the package read them again. Bound to a table for an operation (a sync,
;;; an install), *PULL-CACHE* keeps manifests and small blobs for its length.

(defvar *pull-cache* nil
  "NIL, or an EQUAL hash table (registry-url repository reference) →
   (body status headers) of the manifests and small blobs pulled in the
   current operation.")

(defparameter *pull-cache-max-blob* (* 1024 1024)
  "Largest blob *PULL-CACHE* keeps, in octets: configs, not layers.")

(defun verify-pulled (reference answer)
  "Check the content of ANSWER, (body status headers), against the digest it
   was asked by: REFERENCE, when that is a digest, else (a tag) the registry's
   Docker-Content-Digest. OCI-DIGEST-MISMATCH when they differ: the lock file
   records an index digest, and each manifest and config below it is trusted
   for the digests it names. → ANSWER."
  (destructuring-bind (body &optional status headers) answer
    (declare (ignore status))
    (let ((digest (if (find #\: reference)
                      reference
                      (and (hash-table-p headers) (gethash "docker-content-digest" headers)))))
      (when digest
        (verify-digest (if (stringp body) (string-to-octets body :encoding :utf-8) body)
                       (parse-digest digest))))
    answer))

(defun remember-pull (registry repository reference answer &key (verify t))
  "Keep ANSWER, (body status headers) of a pull of REFERENCE, for the rest
   of the operation, once VERIFY-PULLED takes it. VERIFY NIL: who uses it
   checks it, as the install does with each layer."
  (when (consp answer)
    (when verify (verify-pulled reference answer))
    (when *pull-cache*
      (setf (gethash (list (registry-url registry) repository reference) *pull-cache*)
            answer))))

(defun %cached-pull (registry repository reference thunk &optional max-size)
  (let ((key (and *pull-cache* (list (registry-url registry) repository reference))))
    (let ((hit (and key (gethash key *pull-cache*))))
      (if hit
          (values-list hit)
          (let ((answer (multiple-value-list (funcall thunk))))
            (when (and key (or (null max-size) (<= (length (first answer)) max-size)))
              (setf (gethash key *pull-cache*) answer))
            (values-list answer))))))

(defun pull-manifest-raw (registry repository reference)
  "Pull a manifest as raw bytes, checked against its digest (VERIFY-PULLED).
   Returns (values body status headers)."
  (%cached-pull registry repository reference
                (lambda ()
                  (values-list
                   (verify-pulled
                    reference
                    (multiple-value-list
                     (registry-request registry :get
                                       (format nil "/v2/~a/manifests/~a" repository reference)
                                       :accept *default-accept*)))))))

(defun pull-manifest (registry repository reference)
  "Pull and parse a manifest or image index. Returns the parsed OCI object."
  (multiple-value-bind (body status headers)
      (pull-manifest-raw registry repository reference)
    (declare (ignore status))
    (parse-manifest-body body headers)))

(defun parse-manifest-body (body headers)
  "Parse a manifest or image index BODY (octets or text) as PULL-MANIFEST-RAW
   returned it with its response HEADERS. Returns the parsed OCI object."
  (let* ((content-type (gethash "content-type" headers))
         (json-str (etypecase body
                     (string body)
                     ((vector (unsigned-byte 8))
                      (babel:octets-to-string body :encoding :utf-8))))
         (json (yason:parse json-str)))
    (cond
      ((or (search "image.index" (or content-type ""))
           (search "manifest.list" (or content-type ""))
           (equalp (gethash "mediaType" json) +oci-image-index-v1+))
       (from-json 'image-index json))
      (t
       (from-json 'manifest json)))))

(defun pull-blob (registry repository digest)
  "Pull a blob by digest. Returns the blob as octets, not checked against
   DIGEST: that is the caller's part (VERIFY-DIGEST).
   A layer can be gigabytes, so the GET gets BLOB-TIMEOUT, not the 30 s default."
  (%cached-pull registry repository digest
                (lambda ()
                  (registry-request registry :get
                                    (format nil "/v2/~a/blobs/~a" repository digest)
                                    :timeout (cl-oci-client/registry:blob-timeout)))
                *pull-cache-max-blob*))

(defconstant +blob-copy-buffer+ (* 64 1024)
  "Octets PULL-BLOB-TO-FILE copies at a time.")

(defun pull-blob-to-file (registry repository digest path)
  "Pull the blob DIGEST into the file PATH (created or superseded), copied
   as it arrives: a layer of a gigabyte never sits in the heap whole
   (#526). The GET gets BLOB-TIMEOUT as PULL-BLOB does. No *PULL-CACHE*.
   A failed copy deletes PATH. → the number of octets written."
  (let ((body (registry-request registry :get
                                (format nil "/v2/~a/blobs/~a" repository digest)
                                :timeout (cl-oci-client/registry:blob-timeout)
                                :want-stream t))
        (done nil))
    (ensure-directories-exist path)
    (unwind-protect
         (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                   :if-exists :supersede :if-does-not-exist :create)
           (prog1 (etypecase body
                    (stream
                     (let ((buffer (make-array +blob-copy-buffer+
                                               :element-type '(unsigned-byte 8))))
                       (loop for n = (read-sequence buffer body)
                             while (plusp n)
                             do (write-sequence buffer out :end n)
                             sum n)))
                    ((vector (unsigned-byte 8))
                     (write-sequence body out)
                     (length body)))
             (setf done t)))
      (when (streamp body) (close body))
      (unless (or done (not (probe-file path))) (delete-file path)))))

(defun prefetch-blobs (jobs)
  "JOBS: ((registry repository digest) ...), DIGEST a string. Pulls the blobs
   several at a time (REGISTRY-REQUEST-BATCH) and keeps each in *PULL-CACHE*,
   whatever its size, until TAKE-PULLED-BLOB takes it: 70 layers pulled one
   after another took 25 s of a 121 s install (#579). A blob whose request
   failed is not kept; the pull that needs it asks again, with its retries,
   and reports. Without *PULL-CACHE* nothing is pulled. Returns how many are
   kept."
  (let ((wanted (and *pull-cache*
                     (remove-if (lambda (job)
                                  (destructuring-bind (registry repository digest) job
                                    (gethash (list (registry-url registry) repository digest)
                                             *pull-cache*)))
                                jobs))))
    (loop for (registry repository digest) in wanted
          for answer in (and wanted
                             (registry-request-batch
                              (loop for (registry repository digest) in wanted
                                    collect (list registry :get
                                                  (format nil "/v2/~a/blobs/~a" repository digest)
                                                  :timeout (blob-timeout)))))
          count (and (consp answer)
                     (typep (first answer) '(vector (unsigned-byte 8)))
                     (remember-pull registry repository digest answer :verify nil)))))

(defun take-pulled-blob (registry repository digest)
  "The octets of the blob DIGEST (a string) when *PULL-CACHE* holds them, as
   after PREFETCH-BLOBS, taken out of the cache: a layer is used once and is
   not kept in the heap. NIL when the cache does not hold it."
  (when *pull-cache*
    (let* ((key (list (registry-url registry) repository digest))
           (hit (gethash key *pull-cache*)))
      (when hit
        (remhash key *pull-cache*)
        (first hit)))))

(defun head-manifest (registry repository reference)
  "HEAD a manifest. Returns (values status headers) or signals NOT-FOUND-ERROR."
  (handler-case
      (multiple-value-bind (body status headers)
          (registry-request registry :head
                            (format nil "/v2/~a/manifests/~a" repository reference)
                            :accept *default-accept*)
        (declare (ignore body))
        (values status headers))
    (not-found-error () (values nil nil))))

(defun head-blob (registry repository digest)
  "HEAD a blob. Returns (values status headers) or NIL if not found."
  (handler-case
      (multiple-value-bind (body status headers)
          (registry-request registry :head
                            (format nil "/v2/~a/blobs/~a" repository digest))
        (declare (ignore body))
        (values status headers))
    (not-found-error () (values nil nil))))

(defun manifest-exists-p (registry repository reference)
  "Check if a manifest exists. Returns T or NIL."
  (multiple-value-bind (status headers) (head-manifest registry repository reference)
    (declare (ignore headers))
    (and status (= status 200))))

(defun blob-exists-p (registry repository digest)
  "Check if a blob exists. Returns T or NIL."
  (multiple-value-bind (status headers) (head-blob registry repository digest)
    (declare (ignore headers))
    (and status (= status 200))))
