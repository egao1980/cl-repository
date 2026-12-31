(defsystem "cl-oci-client"
  :version "0.2.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "OCI Distribution Spec v1.1 HTTP client"
  :class :package-inferred-system
  :pathname "src/oci-client"
  ;; 0.15.0: *HTTP-TELEMETRY* (#613).
  ;; cl-stack-ssl first: it pins cl+ssl to its own OpenSSL before dexador loads
  ;; cl+ssl. The primary system, not cl-stack-ssl/paths: setup-client skips
  ;; "foo/bar" dependencies.
  ;; http-backend-dexador: fallback when the async/libuv stack cannot load.
  ;; http-protocol 0.4.3: a truncated response is HTTP-INCOMPLETE-RESPONSE (#161);
  ;; 0.7.1: no package-variance warning when it is compiled (#433).
  :depends-on ((:version "cl-stack-ssl" "3.5.9.32") (:version "http-protocol" "0.17.0")
               (:version "encoding-protocol" "0.19.0")
               "cl-oci-client/all" "http-backend-dexador"
               ;; 0.17.0 of http-protocol names no process backend (#652): src/oci-client/http.lisp
               (:version "process-backend-uiop" "0.5.0"))
  :in-order-to ((test-op (test-op "cl-oci-client/tests"))))

(defsystem "cl-oci-client/tests"
  :pathname "tests/oci-client"
  :depends-on ("cl-oci-client" "rove" "rove-fixtures" "cl-repository-test-support/fixtures")
  :serial t
  :components ((:file "registry-test")
               (:file "pin-test")
               (:file "transport-test")
               (:file "batch-test")
               (:file "auth-test")
               (:file "retry-test")
               (:file "pagination-test")
               (:file "all"))
  :perform (test-op (o c)
                    (symbol-call :cl-repository-test-support :call-with-suite-asdf-state
                                 (lambda ()
                                   (unless (symbol-call :rove :run c)
                                     (error "Tests failed: ~A" (component-name c)))))))

(register-system-packages "http-protocol" '(:http-protocol :http))
(register-system-packages "http-backend-dexador" '(:http-backend-dexador))
(register-system-packages "process-backend-uiop" '(:process-backend-uiop))
(register-system-packages "http-encoding-chipz" '(:http-encoding-chipz))
(register-system-packages "dexador" '(:dexador :dex))
(register-system-packages "quri" '(:quri))
(register-system-packages "cl-ppcre" '(:cl-ppcre))
(register-system-packages "cl-base64" '(:cl-base64))
(register-system-packages "babel" '(:babel))
(register-system-packages "yason" '(:yason))
