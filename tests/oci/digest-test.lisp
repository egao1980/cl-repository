(defpackage :cl-oci/tests/digest-test
  (:use :cl :rove)
  (:import-from :cl-oci/digest
                #:compute-digest #:compute-file-digest #:parse-digest #:format-digest
                #:digest-algorithm #:digest-hex #:digest-equal #:verify-digest
                #:make-digester #:digester-update #:digester-digest)
  (:import-from :cl-oci/conditions #:oci-digest-mismatch #:oci-parse-error))
(in-package :cl-oci/tests/digest-test)

(deftest compute-digest-empty-data
  (let ((d (compute-digest (make-array 0 :element-type '(unsigned-byte 8)))))
    (ok (string= (digest-algorithm d) "sha256"))
    (ok (string= (digest-hex d) "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"))))

(deftest compute-digest-string
  (let ((d (compute-digest "hello world")))
    (ok (string= (digest-algorithm d) "sha256"))
    (ok (string= (digest-hex d) "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"))))

(deftest parse-and-format-digest
  (let ((d (parse-digest "sha256:abcdef0123456789")))
    (ok (string= (digest-algorithm d) "sha256"))
    (ok (string= (digest-hex d) "abcdef0123456789"))
    (ok (string= (format-digest d) "sha256:abcdef0123456789"))))

(deftest digest-equality
  (let ((a (parse-digest "sha256:abc"))
        (b (parse-digest "sha256:abc"))
        (c (parse-digest "sha256:def")))
    (ok (digest-equal a b))
    (ng (digest-equal a c))))

(deftest verify-digest-success
  (let ((d (compute-digest "test")))
    (ok (verify-digest "test" d))))

(deftest verify-digest-failure
  (let ((d (parse-digest "sha256:0000000000000000000000000000000000000000000000000000000000000000")))
    (ok (signals (verify-digest "test" d) 'oci-digest-mismatch))))

(deftest compute-digest-sha512
  (let ((d (compute-digest "hello world" :algorithm "sha512")))
    (ok (string= (digest-algorithm d) "sha512"))
    (ok (string= (digest-hex d)
                 "309ecc489c12d6eb4cc40f50c902f2b4d0ed77ee511a7c7a9bcd3ca86d4cd86f989dd35bc5ff499670da34255b45b0cfd830e81f605dcf7dc5542e93ae9cd76f"))))

(deftest compute-file-digest-sha256-and-sha512
  (uiop:with-temporary-file (:stream s :pathname path :element-type '(unsigned-byte 8))
    (write-sequence (babel:string-to-octets "abc") s)
    :close-stream
    (ok (string= (digest-hex (compute-file-digest path))
                 "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    (ok (string= (digest-hex (compute-file-digest path :algorithm "sha512"))
                 "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"))))

;; Since the ironclad drop: SHA-256 and SHA-512 come from crypto-protocol's
;; built-in pure-Lisp code; cl-oci loads no ironclad at all. The suite runs in
;; a fresh image (asdf:test-system "cl-oci").
(deftest loads-no-ironclad
  (ng (find-package :ironclad))
  (ng (asdf:component-loaded-p "ironclad/core"))
  (ok (asdf:component-loaded-p "crypto-protocol")))

(deftest only-oci-digest-algorithms
  ;; OCI registers sha256 and sha512; anything else is refused, before any
  ;; hashing and whatever crypto backend an image has
  (dolist (alg '("md5" "sha1" "SHA256" "sha384" "blake3" ""))
    (ok (signals (compute-digest "hello" :algorithm alg) 'oci-parse-error) alg))
  (ok (signals (verify-digest "hello" (parse-digest "md5:5d41402abc4b2a76b9719d911017c592"))
               'oci-parse-error)))

(defun %random-octets (n state)
  (let ((v (make-array n :element-type '(unsigned-byte 8))))
    (dotimes (i n v) (setf (aref v i) (random 256 state)))))

(deftest file-digest-matches-in-memory-digest
  ;; streaming reads the file in buffers: sizes around the buffer and the
  ;; 64- / 128-octet hash blocks
  (let ((state (make-random-state t))
        (buffer cl-oci/digest::+file-buffer-size+))
    (dolist (n (list 0 1 63 64 65 127 128 129 1000 (1- buffer) buffer (1+ buffer)
                     (+ (* 2 buffer) 77)))
      (let ((data (%random-octets n state)))
        (uiop:with-temporary-file (:stream s :pathname path :element-type '(unsigned-byte 8))
          (write-sequence data s)
          :close-stream
          (dolist (alg '("sha256" "sha512"))
            (ok (string= (digest-hex (compute-digest data :algorithm alg))
                         (digest-hex (compute-file-digest path :algorithm alg)))
                (format nil "~a, ~d octets" alg n))))))))

(deftest issue-579-a-digest-in-pieces-matches-the-whole
  ;; pieces of uneven size, and a buffer used only up to :END
  (let ((state (make-random-state t)))
    (dolist (n '(0 1 64 65 1000 70000))
      (let ((data (%random-octets n state)))
        (dolist (alg '("sha256" "sha512"))
          (let ((digester (make-digester :algorithm alg))
                (buffer (make-array 97 :element-type '(unsigned-byte 8))))
            (loop for start from 0 below n by 97
                  for end = (min n (+ start 97))
                  do (replace buffer data :start2 start :end2 end)
                     (digester-update digester buffer :end (- end start)))
            (let ((digest (digester-digest digester)))
              (ok (digest-equal digest (compute-digest data :algorithm alg))
                  (format nil "~a, ~d octets" alg n))
              (ok (string= alg (digest-algorithm digest))))))))))

(deftest digest-of-non-simple-vector
  (let ((v (make-array 3 :element-type '(unsigned-byte 8) :adjustable t
                         :initial-contents '(97 98 99))))
    (ok (string= (digest-hex (compute-digest v))
                 "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    (ok (string= (digest-hex (compute-digest #(97 98 99)))
                 "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))))
