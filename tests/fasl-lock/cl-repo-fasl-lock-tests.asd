;;;; Tests of roswell/fasl-lock.lisp on each Lisp cl-repo starts
;;;; (cl-repository#162, #173). A project of its own, with Rove its only
;;;; dependency: `cl-repo test` here runs it on any OS, without the client's
;;;; dependencies.

(defsystem "cl-repo-fasl-lock-tests"
  :version "0.1.0"
  :author "Nikolai Matiushev"
  :license "MIT"
  :description "Two images of one Lisp share a fasl root: the fasl lock keeps them apart"
  :depends-on ("rove")
  :components ((:file "fasl-lock-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "Tests failed: ~A" (component-name c)))))
