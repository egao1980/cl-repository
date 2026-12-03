(defpackage :cl-oci/tests/digest-test
  (:use :cl :rove)
  (:import-from :cl-oci/digest
                #:compute-digest #:compute-file-digest #:parse-digest #:format-digest
                #:digest-algorithm #:digest-hex #:digest-equal #:verify-digest)
  (:import-from :cl-oci/conditions #:oci-digest-mismatch))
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

(deftest loads-only-the-digests-it-uses
  ;; #248: cl-oci depends on ironclad's SHA-256 and SHA-512 subsystems. The
  ;; suite runs in a fresh image (asdf:test-system "cl-oci"), so another
  ;; ironclad module loaded here means cl-oci pulled in all of ironclad.
  (ok (asdf:component-loaded-p "ironclad/digest/sha256"))
  (ok (asdf:component-loaded-p "ironclad/digest/sha512"))
  (ok (asdf:component-loaded-p "ironclad/digest/md5"))
  (ng (asdf:component-loaded-p "ironclad/cipher/aes"))
  (ng (asdf:component-loaded-p "ironclad")))

(deftest compute-digest-md5
  ;; #258: the QL exporter checks each archive against releases.txt's MD5
  (let ((d (compute-digest "hello" :algorithm "md5")))
    (ok (string= (digest-algorithm d) "md5"))
    (ok (string= (digest-hex d) "5d41402abc4b2a76b9719d911017c592"))))
