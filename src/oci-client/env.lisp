(defpackage :cl-oci-client/env
  (:use :cl)
  (:export #:bad-setting
           #:bad-setting-name
           #:bad-setting-value
           #:integer-setting
           #:env-integer))
(in-package :cl-oci-client/env)

;;; CL_REPO_* integer settings (cl-repository#524): one rule for all of them.

(define-condition bad-setting (warning)
  ((name :initarg :name :reader bad-setting-name
         :documentation "The environment variable, e.g. CL_REPO_BLOB_TIMEOUT.")
   (value :initarg :value :reader bad-setting-value
          :documentation "The text it holds.")
   (expected :initarg :expected :reader bad-setting-expected)
   (default :initarg :default :reader bad-setting-default))
  (:documentation "An environment setting holds a value cl-repo does not take; the default applies.")
  (:report (lambda (c s)
             (format s "cl-repo: ~a=~s is not ~a; using ~a"
                     (bad-setting-name c) (bad-setting-value c)
                     (bad-setting-expected c) (bad-setting-default c)))))

(defun integer-setting (value default &key (min 0) (name "the setting"))
  "The integer VALUE (a string or NIL) holds, when it is a whole integer of
   at least MIN; DEFAULT when VALUE is NIL or empty. Anything else (30s, 3x,
   a number below MIN) signals a BAD-SETTING warning and gives DEFAULT."
  (let* ((text (and value (string-trim '(#\Space #\Tab) value)))
         (n (and text (plusp (length text))
                 (handler-case (parse-integer text)
                   (parse-error () nil)))))
    (cond ((or (null text) (zerop (length text))) default)
          ((and n (>= n min)) n)
          (t (warn 'bad-setting :name name :value value :default default
                                :expected (format nil "an integer of at least ~d" min))
             default))))

(defun env-integer (name default &key (min 0))
  "INTEGER-SETTING of the environment variable NAME."
  (integer-setting (uiop:getenv name) default :min min :name name))
