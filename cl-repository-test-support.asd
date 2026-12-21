(defsystem "cl-repository-test-support"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "Shared helpers for cl-repository test suites: ASDF state save and restore"
  :pathname "tests/support"
  :components ((:file "asdf-state")))
