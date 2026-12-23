(defpackage :cl-repository-test-support/fixtures
  (:use :cl :rove-fixtures)
  (:export #:scratch-directory #:scratch-store #:environment #:function-stubs))

(in-package :cl-repository-test-support/fixtures)

(deffixture scratch-directory ()
  "A fresh test directory, including when the same test runs twice in a second."
  (let ((dir (merge-pathnames (format nil "cl-repo-test-~36r/"
                                     (random (expt 36 12) (make-random-state t)))
                              (uiop:temporary-directory))))
    (ensure-directories-exist dir)
    (yield dir)
    (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))

(deffixture scratch-store (scratch-directory)
  "The store's replaced/ and staging/ siblings go away with their parent."
  (let ((root (merge-pathnames "systems/" scratch-directory)))
    (ensure-directories-exist root)
    (yield root)))

(deffixture environment ()
  "Yield a setter. Restore changes in reverse order, including repeated writes."
  (let ((saved '()))
    (yield (lambda (name value)
             (push (cons name (uiop:getenv name)) saved)
             (setf (process-protocol:environment-variable name) value)))
    (loop for (name . old) in saved
          do (if old
                 (setf (process-protocol:environment-variable name) old)
                 (process-protocol:unset-environment-variable name)))))

(deffixture function-stubs ()
  "Yield a function that replaces definitions until this fixture exits."
  (let ((saved '()))
    (yield (lambda (name replacement)
             (push (cons name (fdefinition name)) saved)
             (setf (fdefinition name) replacement)))
    (loop for (name . original) in saved
          do (setf (fdefinition name) original))))
