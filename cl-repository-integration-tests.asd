(defsystem "cl-repository-integration-tests"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "Integration tests for cl-repository (requires Docker OCI registry at localhost:5050)"
  :pathname "tests/integration"
  :depends-on ("cl-oci"
               "cl-oci-client"
               "cl-repository-packager"
               "cl-repository-client"
               "cl-repository-test-support"
               "cffi"
               "babel"
               "rove")
  :serial t
  :components ((:file "package")
               (:file "registry-test")
               (:file "packager-test")
               (:file "installer-test")
               (:file "embedded-config-test")
               (:file "multi-system-test")
               (:file "qlot-onboarding-test")
               (:file "overlay-test")
               (:file "all"))
  :perform (test-op (o c)
                    (symbol-call :cl-repository-test-support :call-with-suite-asdf-state
                                 (lambda ()
                                   (unless (symbol-call :rove :run c)
                                     (error "Tests failed: ~A" (component-name c)))))))
