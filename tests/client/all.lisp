(uiop:define-package :cl-repository-client/tests/all
  (:use :cl)
  (:use-reexport
   :cl-repository-client/tests/platform-resolver-test
   :cl-repository-client/tests/lockfile-test
   :cl-repository-client/tests/qlot-integration-test
   :cl-repository-client/tests/installer-test
   :cl-repository-client/tests/solver-test
   :cl-repository-client/tests/digest-cache-test
   :cl-repository-client/tests/ocicl-compat-test
   :cl-repository-client/tests/integrity-test
   :cl-repository-client/tests/protected-systems-test
   :cl-repository-client/tests/config-test
   :cl-repository-client/tests/source-policy-test
   :cl-repository-client/tests/quickload-test
   :cl-repository-client/tests/stream-extract-test
   :cl-repository-client/tests/asd-rewrite-test
   :cl-repository-client/tests/project-test
   :cl-repository-client/tests/resolution-test
   :cl-repository-client/tests/sync-lock-test
   :cl-repository-client/tests/source-registry-test
   :cl-repository-client/tests/registry-auth-test
   :cl-repository-client/tests/offline-test
   :cl-repository-client/tests/client-tree-test
   :cl-repository-client/tests/prune-test
   :cl-repository-client/tests/scaffold-test
   :cl-repository-client/tests/bundle-test
   :cl-repository-client/tests/own-overlay-test))
