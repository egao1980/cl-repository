;;;; OCI digests (sha256, sha512) with crypto-protocol's built-in pure-Lisp
;;;; SHA-256 / SHA-512: no ironclad in the client. A crypto backend an image
;;;; has set (*CRYPTO-BACKEND*) computes them instead; the octets are the same.

(defpackage :cl-oci/digest
  (:use :cl)
  (:import-from :crypto-protocol)
  (:import-from :encoding-protocol)
  (:import-from :babel #:string-to-octets)
  (:import-from :cl-oci/conditions
                #:oci-parse-error
                #:oci-digest-mismatch)
  (:export #:digest
           #:digest-algorithm
           #:digest-hex
           #:make-oci-digest
           #:compute-digest
           #:compute-file-digest
           #:verify-digest
           #:parse-digest
           #:format-digest
           #:digest-equal
           #:verify-file-digest
           #:make-digester
           #:digester-update
           #:digester-digest))
(in-package :cl-oci/digest)

(defclass digest ()
  ((algorithm :type string :initarg :algorithm :accessor digest-algorithm)
   (hex :type string :initarg :hex :accessor digest-hex)))

(defun make-oci-digest (algorithm hex)
  (make-instance 'digest :algorithm algorithm :hex hex))

(defmethod print-object ((d digest) stream)
  (print-unreadable-object (d stream :type t)
    (format stream "~a:~a" (digest-algorithm d) (digest-hex d))))

(defun %algorithm-keyword (algorithm)
  "The crypto-protocol keyword for an OCI digest ALGORITHM (sha256, sha512).
   Signals OCI-PARSE-ERROR for any other."
  (cond ((equal algorithm "sha256") :sha256)
        ((equal algorithm "sha512") :sha512)
        (t (error 'oci-parse-error
                  :message (format nil "Unsupported digest algorithm ~s (OCI: sha256, sha512)"
                                   algorithm)))))

(defun %hex (octets)
  (encoding-protocol:encode-base16 octets :case :lower))

(defun compute-digest (data &key (algorithm "sha256"))
  "Compute a digest of DATA (octet vector or string). Returns a DIGEST instance."
  (let ((key (%algorithm-keyword algorithm))
        (octets (etypecase data
                  ((simple-array (unsigned-byte 8) (*)) data)
                  (string (babel:string-to-octets data :encoding :utf-8))
                  (vector (coerce data '(simple-array (unsigned-byte 8) (*)))))))
    (make-oci-digest algorithm (%hex (crypto-protocol:digest octets :algorithm key)))))

(defconstant +file-buffer-size+ (* 256 1024)
  "Octets COMPUTE-FILE-DIGEST reads at a time.")

(defun compute-file-digest (path &key (algorithm "sha256"))
  "Compute a digest of the file at PATH by streaming its contents.
   Returns a DIGEST instance.  Avoids loading the whole file into memory."
  (let ((hasher (crypto-protocol:make-hasher crypto-protocol:*crypto-backend*
                                             (%algorithm-keyword algorithm)))
        (buffer (make-array +file-buffer-size+ :element-type '(unsigned-byte 8))))
    (with-open-file (in path :element-type '(unsigned-byte 8))
      (loop for n = (read-sequence buffer in)
            while (plusp n)
            do (crypto-protocol:update! hasher buffer :end n)))
    (make-oci-digest algorithm (%hex (crypto-protocol:finalize hasher)))))

(defun make-digester (&key (algorithm "sha256"))
  "A digest of ALGORITHM computed in pieces: feed it octets in order with
   DIGESTER-UPDATE, then take the DIGEST with DIGESTER-DIGEST, once. For
   octets that pass by on their way elsewhere (a file being written), which
   need not be read a second time to be hashed."
  (cons algorithm
        (crypto-protocol:make-hasher crypto-protocol:*crypto-backend*
                                     (%algorithm-keyword algorithm))))

(defun digester-update (digester octets &key (end (length octets)))
  "Add the first END octets of OCTETS to DIGESTER. Returns DIGESTER."
  (crypto-protocol:update! (cdr digester) octets :end end)
  digester)

(defun digester-digest (digester)
  "The DIGEST of the octets DIGESTER was fed. Ends DIGESTER."
  (make-oci-digest (car digester) (%hex (crypto-protocol:finalize (cdr digester)))))

(defun parse-digest (digest-string)
  "Parse a digest string like 'sha256:abcdef...' into a DIGEST instance."
  (let ((pos (position #\: digest-string)))
    (unless pos
      (error 'oci-parse-error :message (format nil "Invalid digest format: ~a" digest-string)))
    (make-oci-digest (subseq digest-string 0 pos)
                     (subseq digest-string (1+ pos)))))

(defun format-digest (digest)
  "Format a DIGEST instance as 'algorithm:hex' string."
  (format nil "~a:~a" (digest-algorithm digest) (digest-hex digest)))

(defun digest-equal (a b)
  "Compare two digests for equality."
  (and (string= (digest-algorithm a) (digest-algorithm b))
       (string= (digest-hex a) (digest-hex b))))

(defun verify-digest (data digest)
  "Verify that DATA matches DIGEST. Signals OCI-DIGEST-MISMATCH on failure."
  (let ((computed (compute-digest data :algorithm (digest-algorithm digest))))
    (unless (digest-equal computed digest)
      (error 'oci-digest-mismatch
             :message "Digest verification failed"
             :expected (format-digest digest)
             :actual (format-digest computed)))
    t))

(defun verify-file-digest (path digest)
  "Verify that the file at PATH matches DIGEST, reading it in chunks.
   Signals OCI-DIGEST-MISMATCH on failure."
  (let ((computed (compute-file-digest path :algorithm (digest-algorithm digest))))
    (unless (digest-equal computed digest)
      (error 'oci-digest-mismatch
             :message "Digest verification failed"
             :expected (format-digest digest)
             :actual (format-digest computed)))
    t))
