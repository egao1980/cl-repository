(defsystem "cl-repository-test-support"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "Shared helpers for cl-repository test suites: ASDF state save and restore"
  :pathname "tests/support"
  :components ((:file "asdf-state")))

(defsystem "cl-repository-test-support/fixtures"
  :description "Test resources shared by the client, packager and exporters"
  :depends-on ("cl-repository-test-support" (:version "rove-fixtures" "0.1.1")
               (:version "process-protocol" "0.5.1"))
  :pathname "tests/support"
  :components ((:file "fixtures")))
