(defpackage :cl-oci-client/env
  (:use :cl)
  (:export #:bad-setting
           #:bad-setting-name
           #:bad-setting-value
           #:integer-setting
           #:env-integer
           #:flag-setting
           #:define-setting
           #:settings
           #:setting
           #:setting-name
           #:setting-environment
           #:setting-variable
           #:setting-type
           #:setting-default
           #:setting-min
           #:setting-documentation))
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

(defun flag-setting (value default)
  "A yes/no setting from VALUE (a string or NIL): DEFAULT when NIL or empty,
   false for \"0\", true for anything else."
  (cond ((or (null value) (zerop (length value))) default)
        ((string= value "0") nil)
        (t t)))

;;; One form per CL_REPO_* setting (cl-repository#546): its variable, its
;;; reader and an entry in the table SETTINGS lists.

(defstruct (setting (:constructor %make-setting))
  "A CL_REPO_* setting: the reader NAME, the ENVIRONMENT variable, the
   special VARIABLE holding its default (or NIL), TYPE :integer or :flag,
   the DEFAULT and the DOCUMENTATION."
  name environment variable type default min documentation)

(defvar *settings* (make-hash-table :test 'eq)
  "Reader name → SETTING, for every DEFINE-SETTING.")

(defvar *setting-order* '()
  "Reader names in the order they were defined, newest first.")

(defun register-setting (setting)
  (let ((name (setting-name setting)))
    (unless (gethash name *settings*)
      (push name *setting-order*))
    (setf (gethash name *settings*) setting)
    name))

(defun settings ()
  "Every DEFINE-SETTING, in the order defined: a fresh list of SETTING."
  (mapcar (lambda (name) (gethash name *settings*)) (reverse *setting-order*)))

(defmacro define-setting (name environment &key variable default (type :integer) (min 0)
                                             value documentation)
  "Define the setting read from the environment variable ENVIRONMENT:
   VARIABLE (a DEFVAR of DEFAULT, when given) holds the value used without
   it, NAME is a function of no arguments that reads it, and SETTINGS lists
   it. TYPE :integer reads ENV-INTEGER with MIN (a bad value warns
   BAD-SETTING and gives the default); :flag reads FLAG-SETTING. VALUE, a
   function, maps the value read (e.g. 0 to NIL)."
  (check-type type (member :integer :flag))
  (let ((fallback (or variable default)))
    `(progn
       ,@(when variable
           `((defvar ,variable ,default ,documentation)))
       (defun ,name ()
         ,documentation
         (let ((v ,(ecase type
                     (:integer `(env-integer ,environment ,fallback :min ,min))
                     (:flag `(flag-setting (uiop:getenv ,environment) ,fallback)))))
           ,(if value `(funcall ,value v) 'v)))
       (register-setting (%make-setting :name ',name :environment ,environment
                                        :variable ',variable :type ,type
                                        :default ',default :min ,min
                                        :documentation ,documentation)))))
