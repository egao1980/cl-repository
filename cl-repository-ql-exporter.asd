(defsystem "cl-repository-ql-exporter"
  :version "0.2.2"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "Quicklisp/Ultralisp to OCI artifact exporter"
  :class :package-inferred-system
  :pathname "src/ql-exporter"
  :depends-on ("cl-repository-ql-exporter/all" (:version "crypto-protocol" "0.10.0"))
  :in-order-to ((test-op (test-op "cl-repository-ql-exporter/tests"))))

(defsystem "cl-repository-ql-exporter/tests"
  :pathname "tests/ql-exporter"
  :depends-on ("cl-repository-ql-exporter" "rove" "rove-fixtures" "cl-repository-test-support/fixtures")
  :serial t
  :components ((:file "dist-parser-test")
               (:file "repackager-test")
               (:file "exporter-test")
               (:file "no-ironclad-test")
               (:file "all"))
  :perform (test-op (o c)
                    (symbol-call :cl-repository-test-support :call-with-suite-asdf-state
                                 (lambda ()
                                   (unless (symbol-call :rove :run c)
                                     (error "Tests failed: ~A" (component-name c)))))))

(register-system-packages "http-protocol" '(:http-protocol :http))
(register-system-packages "http-backend-dexador" '(:http-backend-dexador))
(register-system-packages "babel" '(:babel))
;; MD5 of the Quicklisp archives (#258): crypto-protocol's built-in MD5
;; (0.10.0), hex via encoding-protocol. No ironclad anywhere (#394).
(register-system-packages "crypto-protocol" '(:crypto-protocol :stack-crypto))
(register-system-packages "encoding-protocol" '(:encoding-protocol :stack-encoding))
