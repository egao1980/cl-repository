(defsystem "cl-oci"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "CLOS library modeling OCI Image and Distribution specifications"
  :class :package-inferred-system
  :pathname "src/oci"
  :depends-on ("cl-oci/all" (:version "crypto-protocol" "0.7.1") (:version "encoding-protocol" "0.9.0"))
  :in-order-to ((test-op (test-op "cl-oci/tests"))))

(defsystem "cl-oci/tests"
  :pathname "tests/oci"
  :depends-on ("cl-oci" "rove" "cl-repository-test-support")
  :serial t
  :components ((:file "digest-test")
               (:file "descriptor-test")
               (:file "manifest-test")
               (:file "serialization-test")
               (:file "system-names-test")
               (:file "asd-reader-test")
               (:file "all"))
  :perform (test-op (o c)
                    (symbol-call :cl-repository-test-support :call-with-suite-asdf-state
                                 (lambda ()
                                   (unless (symbol-call :rove :run c)
                                     (error "Tests failed: ~A" (component-name c)))))))

;; Digests: crypto-protocol's built-in SHA-256 / SHA-512 (0.7.1: faster than ironclad), no ironclad.
;; Hex: encoding-protocol (already in the client).
(register-system-packages "crypto-protocol" '(:crypto-protocol :stack-crypto))
(register-system-packages "encoding-protocol" '(:encoding-protocol :stack-encoding))
(register-system-packages "yason" '(:yason))
(register-system-packages "babel" '(:babel))
(register-system-packages "alexandria" '(:alexandria))
