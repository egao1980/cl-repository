(defpackage :cl-oci/config
  (:use :cl)
  (:import-from :alexandria #:define-constant)
  (:export #:cl-system-config
           #:config-system-name
           #:config-version
           #:config-depends-on
           #:config-provides
           #:config-layer-roles
           #:config-cffi-libraries
           #:config-grovel-systems
           #:config-build-requires
           #:make-cl-system-config
           #:normalize-cffi-libraries
           ;; Dependencies
           #:feature-dependency-p
           #:dependency-base
           #:dependency-name
           #:dependency-version
           #:dependency-feature
           #:feature-expression-p
           #:active-dependencies
           ;; Layer role constants
           #:+role-source+
           #:+role-native-library+
           #:+role-static-library+
           #:+role-cffi-grovel-output+
           #:+role-cffi-wrapper+
           #:+role-headers+
           #:+role-documentation+
           #:+role-build-script+))
(in-package :cl-oci/config)

;;; Layer role constants
(define-constant +role-source+ "source" :test #'equal)
(define-constant +role-native-library+ "native-library" :test #'equal)
(define-constant +role-static-library+ "static-library" :test #'equal)
(define-constant +role-cffi-grovel-output+ "cffi-grovel-output" :test #'equal)
(define-constant +role-cffi-wrapper+ "cffi-wrapper" :test #'equal)
(define-constant +role-headers+ "headers" :test #'equal)
(define-constant +role-documentation+ "documentation" :test #'equal)
(define-constant +role-build-script+ "build-script" :test #'equal)

(defclass cl-system-config ()
  ((system-name :type string :initarg :system-name :accessor config-system-name)
   (version :type (or null string) :initarg :version :accessor config-version :initform nil)
   (depends-on :type list :initarg :depends-on :accessor config-depends-on :initform nil)
   (provides :type list :initarg :provides :accessor config-provides :initform nil)
   (layer-roles :type hash-table :initarg :layer-roles :accessor config-layer-roles
                :initform (make-hash-table :test 'equal))
   (cffi-libraries :type list :initarg :cffi-libraries :accessor config-cffi-libraries :initform nil)
   (grovel-systems :type list :initarg :grovel-systems :accessor config-grovel-systems :initform nil)
   (build-requires :type list :initarg :build-requires :accessor config-build-requires :initform nil)))

(defun normalize-cffi-library (entry)
  "Normalize one cffi-libraries ENTRY to canonical (NAME . PLIST).
   Author forms accepted:
     \"libfoo\"                                        ; name only
     (\"libfoo\" :define-foreign-library \"pkg::libfoo\" ; name + metadata plist
                :canary \"foo_init\" :search-path \"lib/\")
   PLIST keys: :define-foreign-library, :canary, :search-path. Idempotent."
  (etypecase entry
    (string (list entry))
    (cons (if (stringp (car entry))
              entry
              (error "cffi-libraries entry must start with a name string: ~s" entry)))))

(defun normalize-cffi-libraries (entries)
  "Normalize a cffi-libraries list to a canonical alist of (NAME . PLIST). Idempotent."
  (mapcar #'normalize-cffi-library entries))

(defun make-cl-system-config (&key system-name version depends-on provides
                                layer-roles cffi-libraries grovel-systems build-requires)
  (make-instance 'cl-system-config
                 :system-name system-name
                 :version version
                 :depends-on (or depends-on nil)
                 :provides (or provides nil)
                 :layer-roles (or layer-roles (make-hash-table :test 'equal))
                 :cffi-libraries (normalize-cffi-libraries cffi-libraries)
                 :grovel-systems (or grovel-systems nil)
                 :build-requires (or build-requires nil)))

;;; Dependencies (#406). A dependency is NAME (a string), (NAME . VERSION) for
;;; a version floor, or (:feature EXPR DEP): DEP only where the feature
;;; expression EXPR holds, as in ASDF. The installing Lisp decides
;;; (ACTIVE-DEPENDENCIES); the packager keeps the gate.

(defun feature-dependency-p (dep)
  (and (consp dep) (eq (first dep) :feature)))

(defun dependency-base (dep)
  "DEP without its feature gate: NAME or (NAME . VERSION)."
  (if (feature-dependency-p dep) (dependency-base (third dep)) dep))

(defun dependency-name (dep)
  "The package name DEP names."
  (let ((base (dependency-base dep)))
    (if (consp base) (car base) base)))

(defun dependency-version (dep)
  "DEP's version floor, or NIL."
  (let ((base (dependency-base dep)))
    (and (consp base) (cdr base))))

(defun dependency-feature (dep)
  "The feature expression DEP is gated on, or NIL for a plain dependency."
  (when (feature-dependency-p dep)
    (let ((inner (dependency-feature (third dep))))
      (if inner (list :and (second dep) inner) (second dep)))))

(defun feature-expression-p (expr)
  "True when EXPR is a feature expression: a keyword, or (:and ...), (:or ...)
   or (:not X) of feature expressions."
  (or (and (keywordp expr) expr t)
      (and (consp expr)
           (alexandria:proper-list-p expr)
           (case (first expr)
             ((:and :or) (every #'feature-expression-p (rest expr)))
             (:not (and (= (length expr) 2) (feature-expression-p (second expr))))))))

(defun active-dependencies (deps &optional (features *features*))
  "DEPS that apply to a Lisp with FEATURES, without their gates: the plain ones,
   and the gated ones whose feature expression holds."
  (let ((*features* features))
    (loop for dep in deps
          for feature = (dependency-feature dep)
          when (or (null feature) (uiop:featurep feature))
            collect (dependency-base dep))))
