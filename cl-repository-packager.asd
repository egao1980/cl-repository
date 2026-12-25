(defsystem "cl-repository-packager"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "ASDF plugin and build matrix for packaging CL systems as OCI artifacts"
  :class :package-inferred-system
  :pathname "src/packager"
  :depends-on ("cl-repository-packager/all" (:version "compression-protocol" "0.15.0"))
  :in-order-to ((test-op (test-op "cl-repository-packager/tests"))))

(defsystem "cl-repository-packager/tests"
  :pathname "tests/packager"
  :depends-on ("cl-repository-packager" "rove"
               "rove-fixtures" "cl-repository-test-support/fixtures"
               ;; round trip: the client extracts what the packager packs (#392)
               "cl-repository-client")
  :serial t
  :components ((:file "manifest-builder-test")
               (:file "asdf-plugin-test")
               (:file "native-overlays-test")
               (:file "discover-systems-test")
               (:file "normalize-dep-test")
               (:file "source-adapter-test")
               (:file "anchor-manifest-test")
               (:file "layer-builder-test")
               (:file "publisher-test")
               (:file "publisher-guard-test")
               (:file "ci-lib-test")
               (:file "all"))
  :perform (test-op (o c)
                    (symbol-call :cl-repository-test-support :call-with-suite-asdf-state
                                 (lambda ()
                                   (unless (symbol-call :rove :run c)
                                     (error "Tests failed: ~A" (component-name c)))))))

(register-system-packages "babel" '(:babel))
(register-system-packages "salza2" '(:salza2))
(register-system-packages "flexi-streams" '(:flexi-streams))
