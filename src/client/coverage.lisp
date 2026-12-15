(defpackage :cl-repository-client/coverage
  (:use :cl)
  (:import-from :cl-repository-client/version-utils #:version<)
  (:export #:coverage-unsupported
           #:coverage-unsupported-reason
           #:coverage-below-minimum
           #:coverage-below-minimum-percent
           #:coverage-below-minimum-minimum
           #:coverage-below-minimum-metric
           #:parse-coverage-min
           #:coverage-request
           #:check-coverage-supported
           #:read-lcov
           #:read-expression-counts
           #:add-expression-counts
           #:coverage-metric
           #:file-coverage-expressions-hit
           #:file-coverage-expressions
           #:file-coverage
           #:file-coverage-file
           #:file-coverage-lines-hit
           #:file-coverage-lines
           #:file-coverage-branches-hit
           #:file-coverage-branches
           #:coverage-total
           #:coverage-percent
           #:print-coverage-summary
           #:check-coverage-minimum
           #:coverage-source))
(in-package :cl-repository-client/coverage)

;;; `cl-repo test --coverage` (#320). The test image compiles the project's
;;; own code with sb-cover (roswell/coverage.lisp) and writes an LCOV file and
;;; sb-cover's expression counts; here the client reads them, prints the
;;; per-file and total coverage, and checks --coverage-min (COVERAGE-METRIC).

(defparameter *minimum-sbcl* "2.6.0"
  "The first SBCL whose sb-cover writes LCOV (SB-COVER:LCOV-REPORT).")

(define-condition coverage-unsupported (error)
  ((reason :initarg :reason :reader coverage-unsupported-reason))
  (:documentation "`cl-repo test --coverage` cannot run here: another Lisp than
   SBCL, an SBCL older than 2.6.0, or a suite that runs in the client image.")
  (:report (lambda (c s)
             (format s "cl-repo: test --coverage is not supported here: ~a"
                     (coverage-unsupported-reason c)))))

(define-condition coverage-below-minimum (error)
  ((percent :initarg :percent :reader coverage-below-minimum-percent
            :documentation "Total coverage, a percent, or NIL with no data.")
   (minimum :initarg :minimum :reader coverage-below-minimum-minimum)
   (metric :initarg :metric :initform "line" :reader coverage-below-minimum-metric))
  (:documentation "The total coverage (COVERAGE-METRIC) is under --coverage-min.")
  (:report (lambda (c s)
             (let ((percent (coverage-below-minimum-percent c)))
               (if percent
                   (format s "cl-repo: ~a coverage ~,1f% is under the minimum ~,1f%"
                           (coverage-below-minimum-metric c)
                           percent (coverage-below-minimum-minimum c))
                   (format s "cl-repo: no coverage data (no file was compiled with ~
                              coverage); the minimum is ~,1f%"
                           (coverage-below-minimum-minimum c)))))))

(defun parse-coverage-min (string)
  "The percent --coverage-min STRING gives, a real from 0 to 100."
  (let ((value (and (stringp string)
                    (let ((*read-eval* nil))
                      (ignore-errors (read-from-string string))))))
    (unless (and (realp value) (<= 0 value 100))
      (error "cl-repo: --coverage-min takes a percent from 0 to 100, not ~s" string))
    value))

(defun coverage-request (&key coverage min html lcov)
  "The coverage plist CMD-TEST takes, or NIL. Any of MIN, HTML or LCOV turns
   coverage on as --coverage does. HTML and LCOV become absolute paths."
  (when (or coverage min html lcov)
    (flet ((absolute (path directory-p)
             (when path
               (let ((p (uiop:parse-native-namestring path)))
                 (when directory-p (setf p (uiop:ensure-directory-pathname p)))
                 (uiop:native-namestring (merge-pathnames p (uiop:getcwd)))))))
      (list :min (and min (if (realp min) min (parse-coverage-min min)))
            :html (absolute html t)
            :lcov (absolute lcov nil)))))

(defun check-coverage-supported (&optional (in-fresh-image t))
  "Signal COVERAGE-UNSUPPORTED unless this is an SBCL with LCOV support and
   the suite runs in a fresh image (IN-FRESH-IMAGE)."
  (let ((impl (lisp-implementation-type))
        (version (lisp-implementation-version)))
    (cond
      ((not (string-equal impl "SBCL"))
       (error 'coverage-unsupported
              :reason (format nil "coverage uses sb-cover, so it needs SBCL; this is ~a ~a"
                              impl version)))
      ((version< (first (uiop:split-string version :separator "-")) *minimum-sbcl*)
       (error 'coverage-unsupported
              :reason (format nil "LCOV output needs SBCL ~a or newer; this is SBCL ~a"
                              *minimum-sbcl* version)))
      ((not in-fresh-image)
       (error 'coverage-unsupported
              :reason "the suite must run in a fresh test image (unset CL_REPO_TEST_IN_PROCESS, no pre-test function)")))
    t))

(defun coverage-source ()
  "roswell/coverage.lisp of the cl-repository-client this image runs, or NIL."
  (let ((system (asdf:registered-system "cl-repository-client")))
    (and system
         (asdf:system-source-directory system)
         (probe-file (merge-pathnames "roswell/coverage.lisp"
                                      (asdf:system-source-directory system))))))

;;; LCOV and sb-cover's expression counts

(defstruct (file-coverage (:constructor make-file-coverage (file)))
  file
  (expressions-hit 0) (expressions 0)
  (branches-hit 0) (branches 0)
  (lines-hit 0) (lines 0))

(defun lcov-field (line prefix)
  (let ((n (length prefix)))
    (and (> (length line) n) (string= prefix line :end2 n) (subseq line n))))

(defun lcov-numbers (string)
  (mapcar (lambda (s) (parse-integer s :junk-allowed t))
          (uiop:split-string string :separator ",")))

(defun read-lcov (source)
  "The FILE-COVERAGE records of the LCOV tracefile SOURCE (a pathname or a
   stream): SF starts a record, DA counts a line (hit when its count is
   above 0), BRDA and sb-cover's BA count a branch, end_of_record ends it."
  (flet ((parse (stream)
           (let ((records '()) (current nil))
             (loop for raw = (read-line stream nil)
                   while raw
                   do (let ((line (string-trim '(#\Space #\Tab #\Return) raw)) v)
                        (cond
                          ((setf v (lcov-field line "SF:"))
                           (setf current (make-file-coverage v)))
                          ((null current))
                          ((setf v (lcov-field line "DA:"))
                           (let ((count (second (lcov-numbers v))))
                             (incf (file-coverage-lines current))
                             (when (and count (plusp count))
                               (incf (file-coverage-lines-hit current)))))
                          ((setf v (lcov-field line "BA:"))
                           ;; sb-cover: BA:<line>,<0 not run|1 not taken|2 taken>
                           (incf (file-coverage-branches current))
                           (when (eql 2 (second (lcov-numbers v)))
                             (incf (file-coverage-branches-hit current))))
                          ((setf v (lcov-field line "BRDA:"))
                           (let ((taken (fourth (uiop:split-string v :separator ","))))
                             (incf (file-coverage-branches current))
                             (when (and taken (string/= taken "-") (string/= taken "0"))
                               (incf (file-coverage-branches-hit current)))))
                          ((string= line "end_of_record")
                           (push current records)
                           (setf current nil)))))
             (when current (push current records))
             (sort (nreverse records) #'string< :key #'file-coverage-file))))
    (if (streamp source)
        (parse source)
        (with-open-file (s source :external-format :utf-8) (parse s)))))

(defun same-file-p (a b)
  (or (string= a b)
      (let ((pa (ignore-errors (probe-file a)))
            (pb (ignore-errors (probe-file b))))
        (and pa pb (uiop:pathname-equal pa pb)))))

(defun add-expression-counts (records counts)
  "RECORDS with the expression counts of COUNTS, the list the test image
   writes: ((file expressions-hit expressions branches-hit branches) ...).
   sb-cover's own branch counts replace the LCOV ones."
  (dolist (c counts (sort records #'string< :key #'file-coverage-file))
    (destructuring-bind (file e-hit e-all b-hit b-all) c
      (let ((r (or (find file records :key #'file-coverage-file :test #'same-file-p)
                   (car (push (make-file-coverage file) records)))))
        (setf (file-coverage-expressions-hit r) e-hit
              (file-coverage-expressions r) e-all
              (file-coverage-branches-hit r) b-hit
              (file-coverage-branches r) b-all)))))

(defun read-expression-counts (file)
  "The list the test image wrote to FILE, or NIL."
  (when (probe-file file)
    (with-open-file (s file)
      (with-standard-io-syntax
        (let ((*read-eval* nil))
          (ignore-errors (read s nil nil)))))))

(defun coverage-total (records)
  "One FILE-COVERAGE, named NIL, that sums RECORDS."
  (let ((total (make-file-coverage nil)))
    (dolist (r records total)
      (incf (file-coverage-expressions-hit total) (file-coverage-expressions-hit r))
      (incf (file-coverage-expressions total) (file-coverage-expressions r))
      (incf (file-coverage-branches-hit total) (file-coverage-branches-hit r))
      (incf (file-coverage-branches total) (file-coverage-branches r))
      (incf (file-coverage-lines-hit total) (file-coverage-lines-hit r))
      (incf (file-coverage-lines total) (file-coverage-lines r)))))

(defun coverage-percent (hit all)
  "HIT of ALL as a percent, or NIL when ALL is 0."
  (unless (zerop all) (* 100.0 (/ hit all))))

(defun coverage-metric (records)
  "The total coverage --coverage-min checks, as (values percent metric):
   expressions, sb-cover's own measure, when RECORDS have expression counts,
   else lines. A Lisp line metric is rough: one form spans many lines (a
   1000-line table literal counts 1000 times)."
  (let ((total (coverage-total records)))
    (if (plusp (file-coverage-expressions total))
        (values (coverage-percent (file-coverage-expressions-hit total)
                                  (file-coverage-expressions total))
                "expression")
        (values (coverage-percent (file-coverage-lines-hit total) (file-coverage-lines total))
                "line"))))

(defun relative-name (file directory)
  (let ((file-path (or (ignore-errors (probe-file file)) (uiop:parse-native-namestring file)))
        (dir (and directory (or (ignore-errors (probe-file directory)) directory))))
    (if (and dir (uiop:subpathp file-path (uiop:ensure-directory-pathname dir)))
        (uiop:native-namestring (uiop:enough-pathname file-path (uiop:ensure-directory-pathname dir)))
        (uiop:native-namestring file-path))))

(defun print-coverage-summary (records &key directory (stream *standard-output*))
  "Print a line per file of RECORDS (names relative to DIRECTORY) and the
   total: expression (when known), branch and line coverage."
  (let* ((names (mapcar (lambda (r) (relative-name (file-coverage-file r) directory)) records))
         (width (max 5 (reduce #'max names :key #'length :initial-value 0)))
         (expressions (plusp (file-coverage-expressions (coverage-total records)))))
    (flet ((cell (hit all)
             (format nil "~:[     -~;~:*~6,1f%~] ~13a"
                     (coverage-percent hit all) (format nil "(~d/~d)" hit all))))
      (format stream "~&; cl-repo: coverage~%  ~va  ~:[~*~;~21a~]~21a~a~%"
              width "file" expressions "expressions" "branches" "lines")
      (loop for r in (append records (list (coverage-total records)))
            for name in (append names (list "total"))
            do (format stream "~&  ~va  ~:[~*~;~a~]~a~a~%"
                       width name
                       expressions
                       (cell (file-coverage-expressions-hit r) (file-coverage-expressions r))
                       (cell (file-coverage-branches-hit r) (file-coverage-branches r))
                       (string-right-trim " " (cell (file-coverage-lines-hit r)
                                                    (file-coverage-lines r))))))))

(defun check-coverage-minimum (records minimum)
  "Signal COVERAGE-BELOW-MINIMUM when the total coverage of RECORDS
   (COVERAGE-METRIC) is under MINIMUM (no data counts as under). Restart
   CONTINUE accepts the coverage. Returns the total percent."
  (multiple-value-bind (percent metric) (coverage-metric records)
    (when (and minimum (or (null percent) (< percent minimum)))
      (restart-case (error 'coverage-below-minimum :percent percent :minimum minimum
                                                   :metric metric)
        (continue ()
          :report "Accept the coverage."
          nil)))
    percent))
