(defpackage :cl-oci-client/tests/registry-test
  (:use :cl :rove)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-oci-client/registry #:make-registry #:registry-url #:parse-reference)
  (:import-from :cl-oci-client/env #:integer-setting #:bad-setting))
(in-package :cl-oci-client/tests/registry-test)

(deftest make-registry-basic
  (let ((r (make-registry "ghcr.io")))
    (ok (string= (registry-url r) "ghcr.io"))))

(deftest make-registry-strip-trailing-slash
  (let ((r (make-registry "https://registry.example.com/")))
    (ok (string= (registry-url r) "https://registry.example.com"))))

(deftest-parametrize issue-524-integer-settings
    ((value min expected warns)
     (nil 0 7 nil)
     ("" 0 7 nil)
     (" 12 " 0 12 nil)
     ("12" 1 12 nil)
     ("0" 0 0 nil)
     ("0" 1 7 t)
     ("-3" 0 7 t)
     ("30s" 0 7 t)
     ("3x" 1 7 t)
     ("abc" 0 7 t))
  "cl-repository#524: every CL_REPO_* integer setting reads the same way:
   unset or empty gives the default, a whole integer of at least MIN is
   taken, anything else warns and gives the default."
  (let ((warned nil))
    (handler-bind ((bad-setting (lambda (c)
                                  (setf warned t)
                                  (muffle-warning c))))
      (ok (eql expected (integer-setting value 7 :min min :name "CL_REPO_X"))
          (format nil "~s with min ~d" value min)))
    (ok (eq warns warned) (format nil "~s with min ~d ~:[does not warn~;warns~]" value min warns))))

(deftest parse-reference-with-tag
  (multiple-value-bind (host repo tag) (parse-reference "ghcr.io/cl-systems/alexandria:1.4")
    (ok (string= host "ghcr.io"))
    (ok (string= repo "cl-systems/alexandria"))
    (ok (string= tag "1.4"))))

(deftest parse-reference-with-digest
  (multiple-value-bind (host repo digest) (parse-reference "ghcr.io/ns/foo@sha256:abcdef")
    (ok (string= host "ghcr.io"))
    (ok (string= repo "ns/foo"))
    (ok (string= digest "sha256:abcdef"))))

(deftest parse-reference-no-host
  (multiple-value-bind (host repo tag) (parse-reference "library/ubuntu:latest")
    (ok (null host))
    (ok (string= repo "library/ubuntu"))
    (ok (string= tag "latest"))))

(deftest parse-reference-default-tag
  (multiple-value-bind (host repo tag) (parse-reference "ghcr.io/ns/foo")
    (ok (string= host "ghcr.io"))
    (ok (string= repo "ns/foo"))
    (ok (string= tag "latest"))))

(deftest issue-539-parse-reference-registry-port
  "#539: with no tag, the cut at the last : took the registry's port."
  (flet ((parsed (reference) (multiple-value-list (parse-reference reference))))
    (ok (equal '("localhost:5000" "ns/name" "latest") (parsed "localhost:5000/ns/name")))
    (ok (equal '("host:5000" "ns/name" "1.2") (parsed "host:5000/ns/name:1.2")))
    (ok (equal '("host:5000" "ns/name" "sha256:abc") (parsed "host:5000/ns/name@sha256:abc")))
    (ok (equal '(nil "name" "1.0") (parsed "name:1.0")))))

(defun %with-backend-env (value thunk)
  (let ((old (uiop:getenv "CL_REPO_HTTP_BACKEND"))
        (http-protocol:*http-backend* nil))
    (unwind-protect
         (progn (setf (uiop:getenv "CL_REPO_HTTP_BACKEND") value)
                (funcall thunk))
      (setf (uiop:getenv "CL_REPO_HTTP_BACKEND") (or old "")))))

(deftest http-backend-selection
  (with-asdf-state ()
    ;; explicit dexador
    (%with-backend-env "dexador"
                       (lambda ()
                         (ok (cl-oci-client/http:ensure-http-backend))
                         (ok (eq :dexador (cl-oci-client/http:http-backend-kind)))))
    ;; auto: the async stack when it loads here, else dexador
    (%with-backend-env "auto"
                       (lambda ()
                         (ok (cl-oci-client/http:ensure-http-backend))
                         (ok (member (cl-oci-client/http:http-backend-kind) '(:async :dexador)))))
    ;; unset: the same as auto, except on ABCL (no socket fd for libuv)
    (ok (eq #+abcl :dexador #-abcl :auto (cl-oci-client/http::%default-backend-choice)))
    (%with-backend-env "bogus"
                       (lambda ()
                         (ok (signals (cl-oci-client/http:ensure-http-backend) 'error))))))

(deftest http-exchange-reuses-its-client
  ;; One client per (backend verify http-version): a run of pulls shares one
  ;; client and its connection pool, not a client per request.
  (with-asdf-state ()
    (%with-backend-env "dexador"
                       (lambda ()
                         (let ((cl-oci-client/http::*http-clients* '()))
                           (cl-oci-client/http:ensure-http-backend)
                           (let ((a (cl-oci-client/http::%http-client t))
                                 (b (cl-oci-client/http::%http-client t))
                                 (c (cl-oci-client/http::%http-client nil)))
                             (ok (eq a b))
                             (ok (not (eq a c)))
                             (ok (= 2 (length cl-oci-client/http::*http-clients*)))))))))

(deftest blob-timeout-reads-the-environment
  (let ((old (uiop:getenv "CL_REPO_BLOB_TIMEOUT")))
    (unwind-protect
        (progn
          (setf (uiop:getenv "CL_REPO_BLOB_TIMEOUT") "")
          (ok (= cl-oci-client/registry::*blob-timeout*
                 (cl-oci-client/registry:blob-timeout)))
          (setf (uiop:getenv "CL_REPO_BLOB_TIMEOUT") "90")
          (ok (= 90 (cl-oci-client/registry:blob-timeout)))
          (setf (uiop:getenv "CL_REPO_BLOB_TIMEOUT") "soon")
          (ok (= cl-oci-client/registry::*blob-timeout*
                 (cl-oci-client/registry:blob-timeout))))
      (setf (uiop:getenv "CL_REPO_BLOB_TIMEOUT") (or old "")))))

(deftest blob-transfers-get-the-blob-timeout
  ;; http-backend-async times the whole exchange: a blob PUT or GET with the
  ;; 30 s default failed llama-cpp's 1 GB CUDA layer. The upload POST and
  ;; other small requests keep the client default (NIL here).
  (let* ((calls '())
         (old (fdefinition 'cl-oci-client/http:http-exchange))
         (reg (make-registry "https://registry.example")))
    (unwind-protect
        (progn
          (setf (fdefinition 'cl-oci-client/http:http-exchange)
                (lambda (method url &key timeout &allow-other-keys)
                  (declare (ignore url))
                  (push (cons method timeout) calls)
                  (let ((h (make-hash-table :test 'equal)))
                    (ecase method
                      (:post (setf (gethash "location" h)
                                   "https://registry.example/v2/x/blobs/uploads/1")
                       (values nil 202 h))
                      (:put (values nil 201 h))
                      (:get (values (make-array 1 :element-type '(unsigned-byte 8)) 200 h))))))
          (cl-oci-client/push:push-blob-monolithic
           reg "x" (make-array 1 :element-type '(unsigned-byte 8)) "sha256:00")
          (cl-oci-client/pull:pull-blob reg "x" "sha256:00"))
      (setf (fdefinition 'cl-oci-client/http:http-exchange) old))
    (let ((blob (cl-oci-client/registry:blob-timeout)))
      (ok (equal (list (cons :post nil) (cons :put blob) (cons :get blob))
                 (reverse calls))))))
