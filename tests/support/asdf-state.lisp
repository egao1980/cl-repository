(defpackage :cl-repository-test-support
  (:use :cl)
  (:export #:asdf-state
           #:restore-asdf-state
           #:changed-asdf-state-keys
           #:call-with-asdf-state
           #:with-asdf-state
           #:call-with-suite-asdf-state))
(in-package :cl-repository-test-support)

(defun asdf-state ()
  "The ASDF state a test may change, as a plist: source registry, central
   registry, output translations, and each registered system's name with its
   object. Two snapshots of unchanged state are EQUAL."
  (list :source-registry-parameter asdf/source-registry:*source-registry-parameter*
        :source-registry asdf/source-registry:*source-registry*
        :central-registry (copy-list asdf:*central-registry*)
        :output-translations-parameter asdf/output-translations:*output-translations-parameter*
        :output-translations asdf/output-translations:*output-translations*
        :systems (sort (mapcar (lambda (name) (cons name (asdf:registered-system name)))
                               (asdf:registered-systems))
                       #'string< :key #'car)))

(defun restore-asdf-state (state)
  "Put back the ASDF STATE an ASDF-STATE snapshot holds: the registries and
   translations as they were, systems registered since cleared, systems
   cleared or replaced since registered again."
  (setf asdf/source-registry:*source-registry-parameter* (getf state :source-registry-parameter)
        asdf/source-registry:*source-registry* (getf state :source-registry)
        asdf:*central-registry* (getf state :central-registry)
        asdf/output-translations:*output-translations-parameter*
        (getf state :output-translations-parameter)
        asdf/output-translations:*output-translations* (getf state :output-translations))
  (let ((systems (getf state :systems)))
    (dolist (name (asdf:registered-systems))
      (unless (eq (asdf:registered-system name) (cdr (assoc name systems :test #'string=)))
        (asdf:clear-system name)))
    (loop for (name . system) in systems
          unless (eq system (asdf:registered-system name))
            do (asdf/system-registry:register-system system))))

(defun changed-asdf-state-keys (before after)
  "Every key of the ASDF-STATE snapshots BEFORE and AFTER that differs."
  (loop for (key value) on before by #'cddr
        unless (equal value (getf after key))
          collect key))

(defun call-with-asdf-state (fn)
  "Call FN, then restore the ASDF state it changed (ASDF-STATE), also when
   it fails: a live image keeps finding its systems (#423)."
  (let ((state (asdf-state)))
    (unwind-protect (funcall fn)
      (restore-asdf-state state))))

(defmacro with-asdf-state (() &body body)
  "BODY under CALL-WITH-ASDF-STATE."
  `(call-with-asdf-state (lambda () ,@body)))

(defun call-with-suite-asdf-state (fn)
  "Call FN for a test suite: its ASDF state before and after must be the same.
   The snapshot is put back afterwards either way. A suite that leaves the
   state changed fails naming the keys and any systems added or removed (#459).
   No layers are kept meanwhile (#638): a test that counts pulls must not find
   those of the run before."
  (let ((before (asdf-state))
        (blobs (uiop:getenv "CL_REPO_BLOB_CACHE")))
    (unwind-protect
         (multiple-value-prog1 (progn (setf (uiop:getenv "CL_REPO_BLOB_CACHE") "off")
                                 (funcall fn))
           (let* ((after (asdf-state))
                  (changed (changed-asdf-state-keys before after)))
             (when changed
               (let ((before-systems (mapcar #'car (getf before :systems)))
                     (after-systems (mapcar #'car (getf after :systems))))
                 (error "ASDF state changed during the test suite: ~{~S~^, ~}; added ~S; removed ~S"
                        changed
                        (set-difference after-systems before-systems :test #'string=)
                        (set-difference before-systems after-systems :test #'string=))))))
      (setf (uiop:getenv "CL_REPO_BLOB_CACHE") (or blobs ""))
      (restore-asdf-state before))))
