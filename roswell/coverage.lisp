;;;; Code coverage for `cl-repo test --coverage` (cl-repository#320). SBCL only.
;;;;
;;;; Loaded as source into the test image, once ASDF and the source registry
;;;; are set up and before the project loads. SETUP compiles the project's own
;;;; code with sb-cover: the systems in the checkout that the system under
;;;; test or its test systems load (a test system may load an optional
;;;; part, e.g. foo/extra). The test systems themselves (the TEST-OP targets
;;;; of the system, and names such as foo/tests or foo-test) stay
;;;; uninstrumented, and so do the dependencies outside the checkout.
;;;; Every fasl of the image goes to a fasl root of its own (FASL-ROOT), so
;;;; cl-repo's shared root never holds an instrumented fasl, and the
;;;; checkout's files compile again on each run. One translation rule for
;;;; everything: rove maps a fasl back to its source through it.
;;;; FINISH writes an LCOV file and, when asked, sb-cover's HTML report; the
;;;; client reads the LCOV file for its summary.

(require :sb-cover)

(defpackage :cl-repo-coverage
  (:use :cl)
  (:export #:setup #:finish #:instrumented-system-p))

(in-package :cl-repo-coverage)

(defvar *checkout* nil
  "The project directory (a truename).")

(defvar *exclude* '()
  "Directories inside *CHECKOUT* whose systems are not the project's: an
   install tree placed in the checkout.")

(defvar *systems* (make-hash-table :test 'equal)
  "Names of the systems whose files are compiled with coverage.")

(defun under-p (path dir)
  (let ((path (and path (probe-file path)))
        (dir (and dir (probe-file (uiop:ensure-directory-pathname dir)))))
    (and path dir (uiop:subpathp path dir) t)))

(defun own-system-p (system)
  (let ((dir (asdf:system-source-directory system)))
    (and dir
         (under-p dir *checkout*)
         (notany (lambda (x) (under-p dir x)) *exclude*))))

(defun resolve (system spec)
  "The system the dependency SPEC of SYSTEM names, or NIL (a feature or
   :require spec, or one ASDF cannot find)."
  (let ((fn (find-symbol "RESOLVE-DEPENDENCY-SPEC" "ASDF")))
    (ignore-errors
     (let ((c (if fn
                  (funcall fn system spec)
                  (and (stringp spec) (asdf:find-system spec nil)))))
       (and (typep c 'asdf:system) c)))))

(defun test-systems (system)
  "The systems whose TEST-OP the TEST-OP of SYSTEM leads to (its
   :in-order-to ((test-op (test-op \"foo/tests\"))))."
  (let ((specs (ignore-errors
                (asdf:component-depends-on (asdf:make-operation 'asdf:test-op) system))))
    (loop for (op . names) in specs
          when (or (eq op 'asdf:test-op)
                   (and (typep op 'asdf:operation) (typep op 'asdf:test-op)))
            append (loop for spec in names
                         for s = (resolve system spec)
                         when s collect s))))

(defun test-system-name-p (name)
  "Whether NAME reads as a test system: a part (between slashes) that is
   test or tests, or ends in -test or -tests."
  (some (lambda (part)
          (or (member part '("test" "tests") :test #'string-equal)
              (let ((n (length part)))
                (some (lambda (suffix)
                        (let ((m (length suffix)))
                          (and (> n m) (string-equal suffix part :start2 (- n m)))))
                      '("-test" "-tests")))))
        (uiop:split-string name :separator "/")))

(defun collect-systems (name)
  "The project's own systems (OWN-SYSTEM-P) that NAME and its test systems
   load, transitively, less the test systems. A dependency outside the
   checkout ends the walk."
  (let* ((system (asdf:find-system name))
         (tests (test-systems system))
         (seen (make-hash-table :test 'equal)))
    (labels ((walk (s)
               (when (and s
                          (own-system-p s)
                          (not (gethash (asdf:component-name s) seen)))
                 (setf (gethash (asdf:component-name s) seen) t)
                 (unless (or (member s tests)
                             (test-system-name-p (asdf:component-name s)))
                   (setf (gethash (asdf:component-name s) *systems*) t))
                 (dolist (spec (asdf:system-depends-on s))
                   (walk (resolve s spec))))))
      (walk system)
      (mapc #'walk tests))))

(defun instrumented-system-p (name)
  (and (gethash name *systems*) t))

(defun fasl-root ()
  "<XDG_CACHE_HOME>/common-lisp/cl-repo-coverage/<implementation>/."
  (uiop:xdg-cache-home "common-lisp" "cl-repo-coverage" :implementation))

(defun setup (name checkout &optional exclude)
  "Instrument the code of system NAME found in CHECKOUT. EXCLUDE:
   directories in CHECKOUT that hold other systems."
  (setf *checkout* (probe-file (uiop:ensure-directory-pathname checkout))
        *exclude* exclude)
  (asdf:initialize-output-translations
   `(:output-translations (t (,(fasl-root) :**/ :*.*.*))
                          :ignore-inherited-configuration))
  ;; LCOV needs line and column data, kept at compile time (SBCL 2.6.0+)
  (sb-cover:enable-coverage-logging)
  (clrhash *systems*)
  (collect-systems name)
  (hash-table-count *systems*))

(defvar *compiled* (make-hash-table :test 'equal)
  "Namestrings of the checkout's files this image has compiled.")

(defun checkout-file-p (c)
  (and *checkout*
       (typep c 'asdf:cl-source-file)
       (under-p (asdf:component-pathname c) *checkout*)))

;;; The checkout's files compile once in each run, whatever fasl the root
;;; holds: which of them are instrumented depends on the system under test.
;;; Only once: a second compile (the test-op's ASDF session) would replace a
;;; file's coverage record by an empty one that its loaded code never marks.
(defmethod asdf:operation-done-p :around ((o asdf:compile-op) (c asdf:file-component))
  (and (or (not (checkout-file-p c))
           (gethash (namestring (asdf:component-pathname c)) *compiled*))
       (call-next-method)))

;;; Specialized on FILE-COMPONENT: fasl-lock.lisp has the method on
;;; CL-SOURCE-FILE and quiet-deps.lisp the one on SOURCE-FILE.
(defmethod asdf:perform :around ((o asdf:compile-op) (c asdf:file-component))
  (multiple-value-prog1
      (if (and (typep c 'asdf:cl-source-file)
               (instrumented-system-p (asdf:component-name (asdf:component-system c))))
          (with-compilation-unit (:policy '(optimize sb-cover:store-coverage-data))
            (call-next-method))
          (call-next-method))
    (when (checkout-file-p c)
      (setf (gethash (namestring (asdf:component-pathname c)) *compiled*) t))))

;;; sb-cover keeps a code component's marks in that component, held weakly,
;;; and copies them into the file's record only on a refresh. The top-level
;;; code of a file (defpackage, the DEFUN forms) is garbage once the file has
;;; loaded: a GC before FINISH (a cold fasl root compiles the dependencies
;;; after the project's files load) takes its marks along (#342). So copy
;;; them right after each instrumented file loads.
(defun refresh-marks ()
  (let ((fn (find-symbol "REFRESH-COVERAGE-BITS" "SB-COVER")))
    (when (and fn (fboundp fn))
      (funcall fn))))

(defmethod asdf:perform :after ((o asdf:load-op) (c asdf:file-component))
  (when (and (typep c 'asdf:cl-source-file)
             (instrumented-system-p (asdf:component-name (asdf:component-system c))))
    (refresh-marks)))

(defun expression-counts ()
  "((file expressions-hit expressions branches-hit branches) ...) for the
   instrumented files in the checkout: the counts of sb-cover's HTML index.
   NIL when this sb-cover has no COMPUTE-FILE-INFO (internal; 2.6.x has it)."
  (let ((info (find-symbol "COMPUTE-FILE-INFO" "SB-COVER"))
        (ok (find-symbol "OK-OF" "SB-COVER"))
        (all (find-symbol "ALL-OF" "SB-COVER"))
        (table (car (symbol-value (find-symbol "*CODE-COVERAGE-INFO*" "SB-C")))))
    (when (and info ok all (fboundp info) (hash-table-p table))
      (refresh-marks)
      (loop for file being the hash-keys of table
            when (under-p file *checkout*)
              append (ignore-errors
                      (let* ((counts (funcall info file :default))
                             (e (getf counts :expression))
                             (b (getf counts :branch)))
                        (list (list (namestring file)
                                    (funcall ok e) (funcall all e)
                                    (funcall ok b) (funcall all b)))))))))

(defun finish (lcov &optional html summary)
  "Write the LCOV file LCOV, with HTML (a directory) sb-cover's report, and
   with SUMMARY (a file) the EXPRESSION-COUNTS, printed readably."
  (ensure-directories-exist lcov)
  (sb-cover:lcov-report lcov)
  (when summary
    (with-open-file (s summary :direction :output :if-exists :supersede
                               :if-does-not-exist :create)
      (with-standard-io-syntax
        (let ((*print-readably* nil))
          (prin1 (expression-counts) s)))))
  (when html
    (let ((dir (uiop:ensure-directory-pathname html)))
      (ensure-directories-exist dir)
      (sb-cover:report dir :if-matches (lambda (file) (under-p file *checkout*)))))
  lcov)
