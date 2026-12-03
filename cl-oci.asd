(defsystem "cl-oci"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "CLOS library modeling OCI Image and Distribution specifications"
  :class :package-inferred-system
  :pathname "src/oci"
  :depends-on ("cl-oci/all")
  :in-order-to ((test-op (test-op "cl-oci/tests"))))

(defsystem "cl-oci/tests"
  :pathname "tests/oci"
  :depends-on ("cl-oci" "rove")
  :serial t
  :components ((:file "digest-test")
               (:file "descriptor-test")
               (:file "manifest-test")
               (:file "serialization-test")
               (:file "system-names-test")
               (:file "all"))
  :perform (test-op (o c)
            (unless (symbol-call :rove :run c)
              (error "Tests failed: ~A" (component-name c)))))

;; cl-oci computes SHA-256 and SHA-512 digests (the two OCI registers), and
;; MD5 for the QL exporter (releases.txt gives each archive's MD5; #258), and
;; nothing else from ironclad. Loading all of ironclad compiles 100+ files of
;; ciphers, MACs and public-key code on a cold cache (#248). This system
;; groups those digest subsystems; each pulls in ironclad/core, which
;; defines the IRONCLAD package, DIGEST-FILE and BYTE-ARRAY-TO-HEX-STRING.
;; The IRONCLAD package maps to it, so cl-oci/digest brings it in however
;; cl-oci/digest itself is reached.
(defsystem "cl-oci/digest-algorithms"
  :description "The ironclad digests cl-oci computes: SHA-256, SHA-512 and MD5"
  :depends-on ("ironclad/digest/sha256" "ironclad/digest/sha512" "ironclad/digest/md5"))

(register-system-packages "yason" '(:yason))
(register-system-packages "cl-oci/digest-algorithms" '(:ironclad))
(register-system-packages "babel" '(:babel))
(register-system-packages "alexandria" '(:alexandria))
