(defpackage :cl-oci-client/tests/retry-test
  (:use :cl :rove)
  (:import-from :cl-oci-client/registry #:make-registry #:registry-request
                #:*registry-retries* #:*registry-retry-base-delay*)
  (:import-from :cl-oci-client/push #:push-manifest #:push-blob-monolithic)
  (:import-from :cl-oci-client/conditions
                #:auth-error #:registry-error #:registry-error-status #:registry-error-url
                #:registry-transient-error #:registry-transient-error-attempt
                #:registry-transient-error-retry-after #:registry-transient-error-cause
                #:registry-transport-error))
(in-package :cl-oci-client/tests/retry-test)

;;; cl-repository#246: a scripted registry (an http-protocol backend whose
;;; SEND answers from a function) that fails a few times, then succeeds.

(defclass scripted-backend (http-protocol:http-backend)
  ((handler :initarg :handler :reader scripted-handler)
   (requests :initform '() :accessor scripted-requests))
  (:default-initargs :name "scripted"))

(defmethod http-protocol:send ((backend scripted-backend) client request &key)
  (declare (ignore client))
  (push (list (http-protocol:http-request-method request)
              (http-protocol:http-request-url request))
        (scripted-requests backend))
  (funcall (scripted-handler backend) request))

(defun respond (status &key (body "") headers)
  "An HTTP-RESPONSE with STATUS, BODY (sent as UTF-8) and HEADERS, an alist."
  (let ((table (make-hash-table :test #'equal)))
    (loop for (name . value) in headers
          do (setf (gethash (string-downcase name) table) value))
    (make-instance 'http-protocol:http-response
                   :status status :headers table
                   :body (babel:string-to-octets body :encoding :utf-8))))

(defun requests-to (backend method fragment)
  (count-if (lambda (r) (and (eq method (first r)) (search fragment (second r))))
            (scripted-requests backend)))

(defun call-with-registry (handler fn &key (retries 4))
  "Call FN with a registry at https://r.test answered by HANDLER, and the
   backend. Retries wait no time."
  (let* ((backend (make-instance 'scripted-backend :handler handler))
         (http-protocol:*http-backend* backend)
         (cl-oci-client/http::*http-clients* '())
         (cl-oci-client/http:*host-outcomes* (make-hash-table :test 'equal))
         (*registry-retries* retries)
         (*registry-retry-base-delay* 0)
         (cl-oci-client/registry:*token-cache-enabled* nil))
    (funcall fn (make-registry "https://r.test") backend)))

(defun failing-n-times (n status then)
  "A handler answering STATUS N times, then calling THEN."
  (let ((calls 0))
    (lambda (request)
      (if (< (incf calls) (1+ n)) (respond status :body "<html>503</html>") (funcall then request)))))

(defparameter +manifest+ "{\"schemaVersion\":2}")

(deftest a-manifest-put-is-retried-after-503s
  (call-with-registry
   (failing-n-times 2 503 (lambda (r) (declare (ignore r))
                            (respond 201 :headers '(("docker-content-digest" . "sha256:abc")))))
   (lambda (registry backend)
     (multiple-value-bind (location digest) (push-manifest registry "ns/x" "1.0" +manifest+)
       (declare (ignore location))
       (ok (equal "sha256:abc" digest)))
     (ok (= 3 (requests-to backend :put "/manifests/1.0")) "two 503s and the 201"))))

(deftest a-blob-upload-is-retried-after-503s
  "The POST that opens the upload and the PUT of the blob both retry."
  (let ((posts 0) (puts 0))
    (call-with-registry
     (lambda (request)
       (ecase (http-protocol:http-request-method request)
         (:post (if (< (incf posts) 2)
                    (respond 503)
                    (respond 202 :headers '(("location" . "https://r.test/v2/ns/x/blobs/uploads/u1")))))
         (:put (if (< (incf puts) 3)
                   (respond 503)
                   (respond 201 :headers '(("location" . "/v2/ns/x/blobs/sha256:d")))))))
     (lambda (registry backend)
       (multiple-value-bind (location status)
           (push-blob-monolithic registry "ns/x"
                                 (make-array 3 :element-type '(unsigned-byte 8)
                                               :initial-contents '(1 2 3))
                                 "sha256:d")
         (ok (= 201 status))
         (ok (equal "/v2/ns/x/blobs/sha256:d" location)))
       (ok (= 2 (requests-to backend :post "/blobs/uploads/")))
       (ok (= 3 (requests-to backend :put "/blobs/uploads/u1?digest=sha256:d")))))))

(deftest a-put-that-got-no-response-is-retried
  "HTTP-EXCHANGE does not retry a PUT that got no response; REGISTRY-REQUEST
   does, once the registry has answered."
  (let ((calls 0))
    (call-with-registry
     (lambda (request)
       (if (and (eq :put (http-protocol:http-request-method request)) (< (incf calls) 2))
           (error 'http-protocol:http-incomplete-response)
           (respond 201)))
     (lambda (registry backend)
       (registry-request registry :get "/v2/")
       (ok (= 201 (nth-value 1 (registry-request registry :put "/v2/ns/x/manifests/1.0"
                                                 :content +manifest+))))
       (ok (= 2 (requests-to backend :put "/manifests/1.0")))))))

(deftest a-manifest-put-that-timed-out-is-retried
  "#197: one registry timeout of a manifest PUT does not fail a publish."
  (let ((calls 0))
    (call-with-registry
     (lambda (request)
       (if (and (eq :put (http-protocol:http-request-method request)) (< (incf calls) 2))
           (error 'http-protocol:http-timeout-error :message "request timed out after 30.0 s")
           (respond 201 :headers '(("docker-content-digest" . "sha256:abc")))))
     (lambda (registry backend)
       (registry-request registry :get "/v2/")
       (ok (equal "sha256:abc" (nth-value 1 (push-manifest registry "ns/x" "sha256:abc" +manifest+))))
       (ok (= 2 (requests-to backend :put "/manifests/sha256:abc")))))))

(deftest a-429-waits-for-retry-after
  (let ((first-at nil) (second-at nil))
    (call-with-registry
     (lambda (request)
       (declare (ignore request))
       (if first-at
           (progn (setf second-at (get-internal-real-time)) (respond 201))
           (progn (setf first-at (get-internal-real-time))
                  (respond 429 :headers '(("retry-after" . "1"))))))
     (lambda (registry backend)
       (ok (= 201 (nth-value 1 (registry-request registry :put "/v2/ns/x/manifests/1.0"
                                                 :content +manifest+))))
       (ok (= 2 (length (scripted-requests backend))))
       (ok (>= (/ (- second-at first-at) internal-time-units-per-second) 0.9)
           "waited the Retry-After second")))))

(deftest auth-and-validation-errors-are-not-retried
  (dolist (status '(401 403 400 404))
    (call-with-registry
     (lambda (request) (declare (ignore request)) (respond status))
     (lambda (registry backend)
       (let ((e (handler-case (progn (registry-request registry :put "/v2/ns/x/manifests/1.0"
                                                       :content +manifest+)
                                     nil)
                  (registry-error (e) e))))
         (ok (and e (not (typep e 'registry-transient-error))) (format nil "HTTP ~a" status))
         (when (eql status 401) (ok (typep e 'auth-error)))
         ;; a 401 is sent once more after its challenge: never retried
         (ok (= (if (eql status 401) 2 1) (length (scripted-requests backend)))
             (format nil "HTTP ~a sent ~a times" status (length (scripted-requests backend)))))))))

(deftest exhausted-retries-name-the-url-and-status
  (call-with-registry
   (lambda (request) (declare (ignore request)) (respond 503 :body "<html>unavailable</html>"))
   (lambda (registry backend)
     (let ((e (handler-case (progn (push-manifest registry "ns/x" "sha256:7f" +manifest+) nil)
                (registry-transient-error (e) e))))
       (ok e)
       (ok (= 3 (length (scripted-requests backend))) "the request and two retries")
       (ok (and e (= 503 (registry-error-status e))))
       (ok (and e (= 3 (registry-transient-error-attempt e))))
       (let ((report (princ-to-string e)))
         (ok (search "https://r.test/v2/ns/x/manifests/sha256:7f" report) report)
         (ok (search "HTTP 503" report) report)
         (ok (search "after 3 attempts" report) report))))
   :retries 2))

(deftest the-retry-restart-is-the-caller-s-with-no-retries
  "With *REGISTRY-RETRIES* 0 the error reaches the caller, which may take the
   RETRY restart itself."
  (call-with-registry
   (failing-n-times 1 502 (lambda (r) (declare (ignore r)) (respond 201)))
   (lambda (registry backend)
     (let ((seen '()) (status nil))
       ;; outside OK: Rove handler-cases the form it checks
       (handler-bind ((registry-transient-error
                        (lambda (c)
                          (push (registry-error-status c) seen)
                          (invoke-restart 'cl-oci-client/registry:retry))))
         (setf status (nth-value 1 (registry-request registry :put "/v2/ns/x/manifests/1.0"
                                                     :content +manifest+))))
       (ok (eql 201 status))
       (ok (equal '(502) seen))
       (ok (= 2 (length (scripted-requests backend))))))
   :retries 0))

(deftest retries-come-from-the-environment
  (let ((old (uiop:getenv "CL_REPO_REGISTRY_RETRIES")))
    (unwind-protect
         (progn
           (setf (uiop:getenv "CL_REPO_REGISTRY_RETRIES") "1")
           (ok (= 1 (cl-oci-client/registry:registry-retries)))
           (setf (uiop:getenv "CL_REPO_REGISTRY_RETRIES") "")
           (let ((*registry-retries* 7))
             (ok (= 7 (cl-oci-client/registry:registry-retries)))))
      (setf (uiop:getenv "CL_REPO_REGISTRY_RETRIES") (or old "")))))
