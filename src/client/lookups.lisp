;;;; Questions one operation asks more than once (#638).
;;;;
;;;; A sync asks which package a file belongs to, whether a system is part of
;;;; the Lisp and what the project's dependency closure is, for every system
;;;; and for each of its checks. The answers come from the disk, and they stay
;;;; the same until the operation installs something or changes the registry.
;;;; Inside CALL-WITH-LOOKUPS each is asked once. Outside, nothing is kept.

(defpackage :cl-repository-client/lookups
  (:use :cl)
  (:import-from :cache-protocol)
  (:export #:call-with-lookups #:with-lookups #:looking-up #:forget-lookups))
(in-package :cl-repository-client/lookups)

(defvar *changes* 0
  "Raised by FORGET-LOOKUPS. Never bound, so a change made in another thread
   counts too.")

(defstruct (lookups (:constructor make-lookups ()))
  "The answers of one operation, and what they hold for."
  (cache (stack-cache:make-in-memory-ttl-cache))
  (changes *changes*)
  (registry asdf/source-registry:*source-registry*))

(defvar *lookups* nil
  "A list of the LOOKUPS of the running operation, or NIL.")

(defun call-with-lookups (thunk)
  "Call THUNK, one operation. An operation inside another shares its answers."
  (let ((*lookups* (or *lookups* (list (make-lookups)))))
    (funcall thunk)))

(defmacro with-lookups (() &body body)
  `(call-with-lookups (lambda () ,@body)))

(defun forget-lookups ()
  "The store, a link in it or the source registry changed: ask again."
  (incf *changes*)
  nil)

(defun current-cache ()
  "The cache of the running operation, empty after a change; NIL outside one."
  (when *lookups*
    (let ((lookups (first *lookups*)))
      (unless (and (eql *changes* (lookups-changes lookups))
                   (eq asdf/source-registry:*source-registry* (lookups-registry lookups)))
        (setf lookups (make-lookups)
              (first *lookups*) lookups))
      (lookups-cache lookups))))

(defun call-looking-up (key thunk)
  (let ((cache (current-cache)))
    (if (null cache)
        (funcall thunk)
        (multiple-value-bind (answer found) (stack-cache:cache-get cache key)
          (unless found
            (setf answer (multiple-value-list (funcall thunk)))
            ;; THUNK may have changed something itself: not into a dropped cache
            (let ((cache (current-cache)))
              (stack-cache:cache-put cache key answer)))
          (values-list answer)))))

(defmacro looking-up ((&rest key) &body body)
  "The values of BODY, computed once per operation (CALL-WITH-LOOKUPS) for the
   list KEY evaluates to, compared with EQUAL, and again after a change
   (FORGET-LOOKUPS, a new source registry). Callers must not modify them."
  `(call-looking-up (list ,@key) (lambda () ,@body)))
