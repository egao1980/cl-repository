(defsystem "cl-repository-client"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "Client library for installing CL packages from OCI registries"
  :class :package-inferred-system
  :pathname "src/client"
  :depends-on ("cl-repository-client/all"
               (:version "process-protocol" "0.16.0")
               ;; closest-name (#618)
               (:version "cli-protocol" "0.8.1")
               (:version "compression-protocol" "0.15.0")
               ;; what one sync asks more than once (#638)
               (:version "cache-protocol" "0.5.0")
               ;; chipz 0.8.8: CCL x86-64 extracts layers without crashing when another
               ;; thread GCs (#597, cl-stack-systems#221)
               (:version "chipz" "0.8.8"))
  :in-order-to ((test-op (test-op "cl-repository-client/tests"))))

(defsystem "cl-repository-client/tests"
  :pathname "tests/client"
  ;; cl-stack-pathlib: file identity (stream-extract-test); process-protocol:
  ;; set / unset environment variables. No sb-posix: both are portable.
  ;; http-backend-dexador, http-encoding-chipz: the HTTP backend the client
  ;; loads on demand, loaded here so no-ironclad-test sees it (dexador, cl-cookie).
  :depends-on ("cl-repository-client" "rove" "rove-fixtures" "cl-repository-test-support/fixtures"
               (:version "cl-stack-pathlib" "0.30.0") (:version "process-protocol" "0.5.0")
               "http-backend-dexador" "http-encoding-chipz" (:feature :sbcl "sb-introspect"))
  :serial t
  :components ((:file "platform-resolver-test")
               (:file "lockfile-test")
               (:file "qlot-integration-test")
               (:file "blob-store-test")
               (:file "installer-test")
               (:file "solver-test")
               (:file "ocicl-compat-test")
               (:file "integrity-test")
               (:file "no-ironclad-test")
               (:file "system-proxy-test")
               (:file "protected-systems-test")
               (:file "config-test")
               (:file "source-policy-test")
               (:file "quickload-test")
               (:file "stream-extract-test")
               (:file "asd-rewrite-test")
               (:file "asd-version-test")
               (:file "project-test")
               (:file "resolution-test")
               (:file "sync-lock-test")
               (:file "source-registry-test")
               (:file "store-index-test")
               (:file "registry-auth-test")
               (:file "offline-test")
               (:file "client-tree-test")
               (:file "prune-test")
               (:file "coverage-test")
               (:file "scaffold-test")
               (:file "bundle-test")
               (:file "world-test")
               (:file "own-overlay-test")
               (:file "commands-test")
               (:file "command-line-test")
               (:file "saved-image-test")
               (:file "script-image-test")
               (:file "image-setup-test")
               (:file "all"))
  :perform (test-op (o c)
                    (symbol-call :cl-repository-test-support :call-with-suite-asdf-state
                                 (lambda ()
                                   (unless (symbol-call :rove :run c)
                                     (error "Tests failed: ~A" (component-name c)))))))

(register-system-packages "babel" '(:babel))
(register-system-packages "chipz" '(:chipz))
(register-system-packages "flexi-streams" '(:flexi-streams))
(register-system-packages "trivial-features" '(:trivial-features))

(register-system-packages "cache-protocol" '(:cache-protocol :stack-cache))
