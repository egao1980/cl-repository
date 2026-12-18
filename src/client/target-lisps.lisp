(defpackage :cl-repository-client/target-lisps
  (:use :cl)
  (:import-from :cl-oci/config #:active-dependencies)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:read-sexp-file)
  (:export #:lisp-spec-family
           #:lisp-spec-version
           #:running-lisp-p
           #:running-lisp-family
           #:running-target
           #:lisp-features
           #:*lisp-features-function*
           #:*lisp-features-directory*
           #:clear-lisp-features-cache
           #:lisp-features-unavailable
           #:lisp-features-unavailable-lisp
           #:lisp-features-unavailable-reason
           #:use-running-lisp
           #:*target-lisps*
           #:run-targets
           #:target-families
           #:dependency-feature-p
           #:target-dependencies
           #:command-roswell-lisp))
(in-package :cl-repository-client/target-lisps)

;;; Feature-gated dependencies (cl-repository#469). A (:feature EXPR DEP)
;;; entry of :depends-on applies to the Lisps whose *FEATURES* satisfy EXPR.
;;; The client runs on one Lisp and may resolve for another: `cl-repo test
;;; --lisp ecl/26.5.5` loads the project on ECL, so the sync must install
;;; what ECL's features select. A target is (family . features), the family
;;; as LISP-SPEC-FAMILY names it ("ecl"); a Lisp other than the running one
;;; is asked for its features once (LISP-FEATURES).

(defun lisp-spec-family (spec)
  "\"ccl-bin/1.14\" -> \"ccl\": the Roswell name without version or -bin."
  (let ((name (string-downcase (subseq spec 0 (or (position #\/ spec) (length spec))))))
    (if (uiop:string-suffix-p name "-bin")
        (subseq name 0 (- (length name) 4))
        name)))

(defun lisp-spec-version (spec)
  "\"ccl-bin/1.14\" -> \"1.14\"; NIL without a version."
  (let ((slash (position #\/ spec)))
    (and slash (< (1+ slash) (length spec)) (subseq spec (1+ slash)))))

(defparameter *family-types* '(("allegro" . :acl) ("cmucl" . :cmu))
  "Families whose UIOP:IMPLEMENTATION-TYPE is not their name.")

(defun running-lisp-p (spec)
  "True when SPEC names the running Lisp: same implementation, and its
   version (when SPEC has one) is in LISP-IMPLEMENTATION-VERSION."
  (let* ((family (lisp-spec-family spec))
         (type (or (cdr (assoc family *family-types* :test #'string=))
                   (intern (string-upcase family) :keyword)))
         (version (lisp-spec-version spec)))
    (and (eq type (uiop:implementation-type))
         (or (null version) (search version (lisp-implementation-version)))
         t)))

(defun running-lisp-family ()
  "The family of the running Lisp, as LISP-SPEC-FAMILY names its Roswell Lisp."
  (let ((type (uiop:implementation-type)))
    (cond ((car (rassoc type *family-types*)))
          (type (string-downcase (symbol-name type)))
          (t (let ((name (lisp-implementation-type)))
               (string-downcase (subseq name 0 (or (position #\Space name) (length name)))))))))

(defun running-target ()
  "The running Lisp as a target: (family . *features*)."
  (cons (running-lisp-family) *features*))

;;; Asking another Lisp

(define-condition lisp-features-unavailable (error)
  ((lisp :initarg :lisp :reader lisp-features-unavailable-lisp)
   (reason :initarg :reason :reader lisp-features-unavailable-reason))
  (:report (lambda (c s)
             (format s "cl-repo: cannot read the features of ~a: ~a"
                     (lisp-features-unavailable-lisp c) (lisp-features-unavailable-reason c))))
  (:documentation "The Roswell Lisp a run targets (--lisp, CL_REPOSITORY_LISP,
   `ros -L`) did not report its *FEATURES*. USE-RUNNING-LISP resolves the
   feature-gated dependencies for the running Lisp alone."))

(defparameter *features-marker* "cl-repo-features:"
  "Printed before the feature list, so Roswell's own output is skipped.")

(defun features-form ()
  (format nil "(progn (terpri) (write-string ~s) ~
               (prin1 (remove-if-not (function keywordp) *features*)) (terpri) (finish-output))"
          *features-marker*))

(defun parse-features-output (output)
  "The keyword list after *FEATURES-MARKER* in OUTPUT, or NIL."
  (let ((at (search *features-marker* output :from-end t)))
    (when at
      (let ((form (ignore-errors
                   (let ((*read-eval* nil)
                         (*package* (find-package :keyword)))
                     (read-from-string output t nil :start (+ at (length *features-marker*)))))))
        (and (consp form) (every #'keywordp form) form)))))

(defun ask-lisp-features (spec)
  "Start the Roswell Lisp SPEC (`ros -L SPEC +Q`) and read its *FEATURES*,
   keywords only. Failure signals LISP-FEATURES-UNAVAILABLE."
  (multiple-value-bind (output code)
      (handler-case
          (multiple-value-bind (out err code)
              (uiop:run-program (list "ros" "-L" spec "+Q" "-e" (features-form) "-q")
                                :output :string :error-output :output
                                :input nil :ignore-error-status t)
            (declare (ignore err))
            (values out code))
        (error (e)
          (error 'lisp-features-unavailable :lisp spec :reason (princ-to-string e))))
    (or (parse-features-output output)
        (error 'lisp-features-unavailable
               :lisp spec
               :reason (format nil "`ros -L ~a` exited ~a without its feature list: ~a"
                               spec code
                               (string-trim '(#\Space #\Newline #\Return)
                                            (subseq output (max 0 (- (length output) 300)))))))))

(defvar *lisp-features-function* 'ask-lisp-features
  "Function (spec) → the *FEATURES* of the Roswell Lisp SPEC. Tests stub it.")

(defvar *lisp-features-directory* nil
  "Where the features of versioned Lisps are kept between runs; NIL: the
   XDG cache, cl-repository/lisp-features/.")

(defvar *lisp-features-cache* (make-hash-table :test 'equal)
  "spec → features, for this process.")

(defun clear-lisp-features-cache ()
  (clrhash *lisp-features-cache*))

(defun lisp-features-file (spec)
  "The file the features of the versioned SPEC are kept in, or NIL when
   SPEC names no version: Roswell's default version of a Lisp can change."
  (when (lisp-spec-version spec)
    (merge-pathnames (format nil "~a.sexp"
                             (substitute-if #\_ (lambda (c) (find c "/\\: ")) spec))
                     (or *lisp-features-directory*
                         (uiop:xdg-cache-home "cl-repository" "lisp-features/")))))

(defun read-kept-features (spec)
  (let ((file (lisp-features-file spec)))
    (when (and file (probe-file file))
      (let ((form (ignore-errors (read-sexp-file file))))
        (and (consp form) (every #'keywordp form) form)))))

(defun keep-features (spec features)
  (let ((file (lisp-features-file spec)))
    (when file
      (ignore-errors
       (ensure-directories-exist file)
       (with-atomic-output-file (s file)
         (with-standard-io-syntax
           (let ((*print-readably* nil))
             (prin1 features s)
             (terpri s))))))))

(defun lisp-features (spec)
  "*FEATURES* of the Roswell Lisp SPEC (\"ecl/26.5.5\"), asked once per
   process (*LISP-FEATURES-FUNCTION*). A SPEC with a version is kept on disk
   too (*LISP-FEATURES-DIRECTORY*): its features do not change. Failure
   signals LISP-FEATURES-UNAVAILABLE."
  (or (gethash spec *lisp-features-cache*)
      (setf (gethash spec *lisp-features-cache*)
            (or (read-kept-features spec)
                (let ((features (funcall *lisp-features-function* spec)))
                  (keep-features spec features)
                  features)))))

;;; The Lisps a resolution is for

(defvar *target-lisps* nil
  "The Lisps feature-gated dependencies are resolved for: ((family . features)
   ...). A gated dependency applies when its feature expression holds on one
   of them. NIL: the running Lisp alone.")

(defun run-targets (spec)
  "The targets of a run for SPEC, a Roswell Lisp name or NIL: the running
   Lisp, and SPEC's Lisp when it is another implementation. When its
   features cannot be read, USE-RUNNING-LISP leaves it out."
  (let ((running (running-target)))
    (if (or (null spec) (running-lisp-p spec)
            (string= (lisp-spec-family spec) (car running)))
        (list running)
        (restart-case (list running (cons (lisp-spec-family spec) (lisp-features spec)))
          (use-running-lisp ()
            :report "Resolve feature-gated dependencies for the running Lisp alone."
            (list running))))))

(defun target-feature-sets ()
  (if *target-lisps* (mapcar #'cdr *target-lisps*) (list *features*)))

(defun target-families ()
  "The families of *TARGET-LISPS*."
  (if *target-lisps* (mapcar #'car *target-lisps*) (list (running-lisp-family))))

(defun dependency-feature-p (expression)
  "True when the feature EXPRESSION of a (:feature EXPRESSION DEP) holds on
   one of the target Lisps (*TARGET-LISPS*)."
  (some (lambda (features)
          (let ((*features* features))
            (uiop:featurep expression)))
        (target-feature-sets)))

(defun target-dependencies (deps)
  "DEPS, a :depends-on list of a package config, that apply to one of the
   target Lisps, without their gates (ACTIVE-DEPENDENCIES of each)."
  (let ((out '()))
    (dolist (features (target-feature-sets) (nreverse out))
      (dolist (dep (active-dependencies deps features))
        (pushnew dep out :test #'equal)))))

(defun command-roswell-lisp (argv)
  "The Lisp a `ros` command line ARGV starts: the value of its -L or --lisp
   option before any --, or NIL."
  (when (and argv (stringp (first argv))
             (string-equal (pathname-name (first argv)) "ros"))
    (loop for (arg next) on (rest argv)
          until (equal arg "--")
          when (and next (member arg '("-L" "--lisp") :test #'string=))
            return next)))
