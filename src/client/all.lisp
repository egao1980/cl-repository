(uiop:define-package :cl-repository-client/all
  (:nicknames :cl-repository-client :cl-repo)
  (:use-reexport
   :cl-repository-client/protected-systems
   :cl-repository-client/platform-resolver
   :cl-repository-client/integrity
   :cl-repository-client/installer
   :cl-repository-client/qlot-integration
   :cl-repository-client/digest-cache
   :cl-repository-client/solver
   :cl-repository-client/constraint-builder
   :cl-repository-client/lockfile
   :cl-repository-client/asdf-integration
   :cl-repository-client/config
   :cl-repository-client/source-policy
   :cl-repository-client/dep-satisfy
   :cl-repository-client/asd-rewrite
   :cl-repository-client/asd-version
   :cl-repository-client/coverage
   :cl-repository-client/target-lisps
   :cl-repository-client/project
   :cl-repository-client/quickload
   :cl-repository-client/commands
   :cl-repository-client/sync-lock
   :cl-repository-client/prune
   :cl-repository-client/scaffold
   :cl-repository-client/bundle
   :cl-repository-client/completion))
