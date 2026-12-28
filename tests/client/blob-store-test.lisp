(defpackage :cl-repository-client/tests/blob-store-test
  (:use :cl :rove)
  (:import-from :cl-oci/digest #:compute-digest #:make-oci-digest #:digest-hex)
  (:import-from :cl-repository-client/blob-store
                #:blob-store-directory #:own-blob-store-directory #:stored-blob #:store-blob #:old-blobs))
(in-package :cl-repository-client/tests/blob-store-test)

;;; #638: layers are kept, in the layout oras uses.

(defun call-with-environment (settings thunk)
  "Call THUNK with the environment variables SETTINGS, ((name . value) ...), then put back the old ones."
  (let ((old (loop for (name) in settings collect (cons name (uiop:getenv name)))))
    (flet ((put (pairs) (loop for (name . value) in pairs
                              do (setf (process-protocol:environment-variable name) (or value "")))))
      (unwind-protect (progn (put settings) (funcall thunk))
        (put old)))))

(defmacro with-store ((dir) &body body)
  "BODY with an empty blob store in DIR."
  `(let ((,dir (uiop:ensure-directory-pathname
                (format nil "~acl-repo-blobs-~36r/" (uiop:native-namestring (uiop:temporary-directory))
                        (random (expt 36 8) (make-random-state t))))))
     (unwind-protect
          (call-with-environment (list (cons "CL_REPO_BLOB_CACHE" (uiop:native-namestring ,dir)))
                                 (lambda () (let ((*standard-output* (make-broadcast-stream))) ,@body)))
       (uiop:delete-directory-tree ,dir :validate t :if-does-not-exist :ignore))))

(defun octets (text)
  (map '(vector (unsigned-byte 8)) #'char-code text))

(deftest a-layer-is-kept-under-its-digest-as-oras-does
  (with-store (dir)
    (let* ((layer (octets "a layer")) (digest (compute-digest layer)))
      (ok (null (stored-blob digest)) "nothing yet")
      (let ((file (store-blob digest layer)))
        (ok (uiop:pathname-equal file (merge-pathnames (format nil "blobs/sha256/~a" (digest-hex digest)) dir))))
      (ok (equalp layer (with-open-file (in (stored-blob digest) :element-type '(unsigned-byte 8))
                          (let ((v (make-array (file-length in) :element-type '(unsigned-byte 8))))
                            (read-sequence v in)
                            v))))
      (ok (= 1 (length (uiop:directory-files (merge-pathnames "blobs/sha256/" dir)))) "no temp file stays"))
    (let* ((source (merge-pathnames "source.bin" dir)) (layer (octets "from a file")) (digest (compute-digest layer)))
      (with-open-file (out source :direction :output :element-type '(unsigned-byte 8))
        (write-sequence layer out))
      (store-blob digest source)
      (ok (stored-blob digest)))))

(deftest a-damaged-layer-is-dropped
  (with-store (dir)
    (let* ((layer (octets "a layer")) (digest (compute-digest layer)) (file (store-blob digest layer)))
      (with-open-file (out file :direction :output :if-exists :append :element-type '(unsigned-byte 8))
        (write-byte 1 out))
      (ok (null (stored-blob digest)))
      (ok (not (probe-file file)) "and can be pulled into its place"))))

(deftest a-digest-that-is-no-digest-names-no-file
  (with-store (dir)
    (let ((victim (merge-pathnames "victim" dir)))
      (ensure-directories-exist victim)
      (with-open-file (out victim :direction :output) (write-line "mine" out))
      (dolist (hex '("../../victim" ".." "" "ABCDEF" "a/b"))
        (ok (null (stored-blob (make-oci-digest "sha256" hex))) hex)
        (ok (null (store-blob (make-oci-digest "sha256" hex) (octets "x"))) hex))
      (ok (null (stored-blob (make-oci-digest "../.." "ab"))))
      (ok (probe-file victim) "nothing outside is touched"))))

(deftest where-layers-are-kept
  (flet ((place (&rest settings)
           (call-with-environment (loop for (name value) on settings by #'cddr collect (cons name value))
                                  #'blob-store-directory)))
    (ok (null (place "CL_REPO_BLOB_CACHE" "off" "ORAS_CACHE" "/shared")) "off")
    (ok (equal "/mine/" (uiop:unix-namestring (place "CL_REPO_BLOB_CACHE" "/mine" "ORAS_CACHE" "/shared"))))
    (ok (equal "/shared/" (uiop:unix-namestring (place "CL_REPO_BLOB_CACHE" "" "ORAS_CACHE" "/shared"))) "shared with oras")
    (ok (uiop:pathname-equal (own-blob-store-directory) (place "CL_REPO_BLOB_CACHE" "" "ORAS_CACHE" "")))))

(deftest only-old-layers-of-the-own-store-are-pruned
  (let ((home (uiop:ensure-directory-pathname
               (format nil "~acl-repo-cache-~36r/" (uiop:native-namestring (uiop:temporary-directory))
                       (random (expt 36 8) (make-random-state t))))))
    (unwind-protect
         (call-with-environment
          (list (cons "XDG_CACHE_HOME" (uiop:native-namestring home)) (cons "CL_REPO_BLOB_CACHE" "") (cons "ORAS_CACHE" ""))
          (lambda ()
            (let ((*standard-output* (make-broadcast-stream)))
              (store-blob (compute-digest (octets "x")) (octets "x")))
            (ok (null (old-blobs 3600)))
            (ok (= 1 (length (old-blobs 3600 :now (+ (get-universal-time) 7200)))))))
      (uiop:delete-directory-tree home :validate t :if-does-not-exist :ignore))))
