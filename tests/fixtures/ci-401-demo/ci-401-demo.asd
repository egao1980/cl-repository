;;; Fixture for cl-repository#401: test.yml's impl-uv-env job runs it
;;; through test-system-impl.yml on ECL with uv: "true" and an env line.
;;; The test-op fails unless both reach the test.
(defsystem "ci-401-demo"
  :version "0.0.1"
  :description "test-system-impl.yml fixture: uv on PATH, caller env set"
  :perform (test-op (o c)
             (declare (ignore o c))
             (let ((probe (uiop:getenv "CI_401_PROBE")))
               (format t "~&CI_401_PROBE=~A~%" probe)
               (unless (equal probe "set by env input")
                 (error "CI_401_PROBE is ~S: the env input did not reach the test" probe)))
             (format t "~&uv on PATH: ~A~%"
                     (uiop:run-program '("uv" "--version")
                                       :output '(:string :stripped t)))
             (format t "~&lisp ~A ~A~%"
                     (lisp-implementation-type) (lisp-implementation-version))))
