(defpackage :cl-repository-client/tests/coverage-test
  (:use :cl :rove)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/coverage
                #:read-lcov #:coverage-total #:coverage-percent
                #:file-coverage-file #:file-coverage-lines-hit #:file-coverage-lines
                #:file-coverage-branches-hit #:file-coverage-branches
                #:check-coverage-minimum #:coverage-below-minimum
                #:coverage-below-minimum-percent
                #:parse-coverage-min #:coverage-request
                #:check-coverage-supported #:coverage-unsupported
                #:print-coverage-summary
                #:add-expression-counts #:coverage-metric
                #:file-coverage-expressions-hit #:file-coverage-expressions))
(in-package :cl-repository-client/tests/coverage-test)

;;; cl-repo test --coverage (#320)

(defparameter *lcov*
  "TN:
SF:/p/src/a.lisp
DA:1,1
DA:2,0
DA:3,4
BA:3,1
BA:3,2
end_of_record
SF:/p/src/b.lisp
DA:1,1
BRDA:1,0,0,1
BRDA:1,0,1,-
end_of_record
")

(defun lcov-records (&optional (text *lcov*))
  (with-input-from-string (s text) (read-lcov s)))

(deftest read-lcov-counts-lines-and-branches
  (let* ((records (lcov-records))
         (a (first records))
         (b (second records)))
    (ok (equal '("/p/src/a.lisp" "/p/src/b.lisp") (mapcar #'file-coverage-file records)))
    (ok (= 2 (file-coverage-lines-hit a)))
    (ok (= 3 (file-coverage-lines a)))
    (ok (= 1 (file-coverage-branches-hit a)) "sb-cover BA:<line>,2 is a taken branch")
    (ok (= 2 (file-coverage-branches a)))
    (ok (= 1 (file-coverage-branches-hit b)) "BRDA with a count is taken, - is not")
    (ok (= 2 (file-coverage-branches b)))
    (let ((total (coverage-total records)))
      (ok (= 3 (file-coverage-lines-hit total)))
      (ok (= 4 (file-coverage-lines total)))
      (ok (= 75.0 (coverage-percent (file-coverage-lines-hit total) (file-coverage-lines total)))))
    (ok (null (coverage-percent 0 0)) "no lines: no percent")))

(deftest summary-prints-each-file-and-the-total
  (let ((out (with-output-to-string (s)
               (print-coverage-summary (lcov-records) :directory "/p/" :stream s))))
    (ok (search (uiop:native-namestring "src/a.lisp") out))
    (ok (search "66.7%" out))
    (ok (search "total" out))
    (ok (search "75.0%" out))))

(deftest summary-header-without-expression-counts
  "LCOV records have no expression counts: the header is file, branches,
   lines (#343)."
  (let* ((out (with-output-to-string (s)
                (print-coverage-summary (lcov-records) :directory "/p/" :stream s)))
         (header (second (uiop:split-string out :separator '(#\Newline)))))
    (ok (null (search "expressions" header)) "no expressions column")
    (ok (search "branches" header))
    (ok (search "lines" header))
    (ok (< (search "branches" header) (search "lines" header)))))

(deftest coverage-minimum
  (let ((records (lcov-records)))
    (ok (= 75.0 (check-coverage-minimum records 70)) "75% passes a 70% minimum")
    (ok (= 75.0 (check-coverage-minimum records nil)) "no minimum, no check")
    (ok (signals (check-coverage-minimum records 80) 'coverage-below-minimum))
    (ok (= 75.0 (handler-bind ((coverage-below-minimum
                                 (lambda (c) (declare (ignore c)) (continue))))
                  (check-coverage-minimum records 80)))
        "restart CONTINUE accepts the coverage")
    (ok (null (handler-case (check-coverage-minimum '() 10)
                (coverage-below-minimum (c) (coverage-below-minimum-percent c))))
        "no data is under any minimum")))

(deftest expression-counts-drive-the-minimum
  "With sb-cover's expression counts the minimum checks expressions: a long
   table literal spans many lines but is one form."
  (let ((records (add-expression-counts (lcov-records)
                                        '(("/p/src/a.lisp" 9 10 1 2)
                                          ("/p/src/b.lisp" 1 1 1 2)))))
    (ok (= 10 (file-coverage-expressions-hit (coverage-total records))))
    (ok (= 11 (file-coverage-expressions (coverage-total records))))
    (multiple-value-bind (percent metric) (coverage-metric records)
      (ok (equal "expression" metric))
      (ok (< 90.9 percent 91.0)))
    (ok (check-coverage-minimum records 90) "75% of lines, 90.9% of expressions")
    (ok (search "expressions"
                (with-output-to-string (s) (print-coverage-summary records :stream s))))))

(deftest coverage-min-and-request
  (ok (= 80 (parse-coverage-min "80")))
  (ok (= 72.5 (parse-coverage-min "72.5")))
  (ok (signals (parse-coverage-min "101")))
  (ok (signals (parse-coverage-min "lots")))
  (ok (signals (parse-coverage-min "#.(error \"no\")")) "no read-eval")
  (ok (null (coverage-request)) "no flag, no coverage")
  (ok (eql 50 (getf (coverage-request :min "50") :min)) "--coverage-min alone turns coverage on")
  (ok (uiop:absolute-pathname-p (uiop:parse-native-namestring
                                 (getf (coverage-request :lcov "cov/lcov.info") :lcov)))))

(deftest coverage-needs-the-fresh-image
  #+sbcl
  (if (string< (lisp-implementation-version) "2.6.0")
      (ok (signals (check-coverage-supported t) 'coverage-unsupported))
      (progn
        (ok (check-coverage-supported t))
        (ok (signals (check-coverage-supported nil) 'coverage-unsupported)
            "a suite in the client image cannot be instrumented")))
  #-sbcl
  (ok (signals (check-coverage-supported t) 'coverage-unsupported)
      "another Lisp says coverage is unsupported"))

;;; A fixture project: covdemo's CLASSIFY has a branch the suite never takes
;;; and UNUSED is never called. Its test system lives in tests/ and also
;;; loads the optional part <name>/extra.

(defun write-file (path text)
  (ensure-directories-exist path)
  (with-open-file (o path :direction :output :if-exists :supersede)
    (write-string text o)))

(defun call-with-covdemo (fail thunk &optional gc)
  (with-asdf-state ()
    (let* ((name (format nil "cl-repo-covdemo-~36r" (random (expt 36 6) (make-random-state t))))
           (dir (uiop:ensure-directory-pathname
                 (merge-pathnames name (uiop:temporary-directory))))
           (cl-repository-client/project:*test-in-subprocess* t))
      (write-file (merge-pathnames (format nil "~a.asd" name) dir)
                  (format nil "(defsystem ~s :components ((:file \"main\"))
                               :in-order-to ((test-op (test-op ~s))))
                             (defsystem ~s :depends-on (~s) :components ((:file \"extra\")))
                             (defsystem ~s :depends-on (~s ~s) :pathname \"tests\"
                               :components ((:file \"main-test\"))
                               :perform (test-op (o c) (uiop:symbol-call :covdemo-test :run)))"
                          name (format nil "~a/tests" name)
                          (format nil "~a/extra" name) name
                          (format nil "~a/tests" name) name (format nil "~a/extra" name)))
      (write-file (merge-pathnames "extra.lisp" dir)
                  "(defpackage :covdemo-extra (:use :cl) (:export #:twice))
(in-package :covdemo-extra)
(defun twice (n) (* 2 n))
")
      (write-file (merge-pathnames "main.lisp" dir)
                  "(defpackage :covdemo (:use :cl) (:export #:classify))
(in-package :covdemo)
(defun classify (n)
  (if (plusp n)
      (list :positive n)
      (list :not-positive n)))
(defun unused (n)
  (format nil \"~a\" n))
")
      (write-file (merge-pathnames "tests/main-test.lisp" dir)
                  (format nil "(defpackage :covdemo-test (:use :cl) (:export #:run))
(in-package :covdemo-test)
(defun run ()
  ~:[~;(sb-ext:gc :full t)~]
  (assert (equal '(:positive 1) (covdemo:classify 1)))
  (assert (= 4 (covdemo-extra:twice 2)))
  ~:[~;(error \"failing on purpose\")~])
" gc fail))
      (unwind-protect
           (let ((cl-repository-client/installer::*systems-root* (merge-pathnames "systems/" dir)))
             (ensure-directories-exist cl-repository-client/installer::*systems-root*)
             (funcall thunk name dir))
        (asdf:clear-system name)
        (asdf:clear-system (format nil "~a/tests" name))
        (asdf:clear-system (format nil "~a/extra" name))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(defmacro with-covdemo ((name dir &key fail gc) &body body)
  `(call-with-covdemo ,fail (lambda (,name ,dir) (declare (ignorable ,name ,dir)) ,@body) ,gc))

(defun coverage-supported-p ()
  (ignore-errors (check-coverage-supported
                  (and (cl-repository-client/project::test-image-command) t))))

(deftest coverage-of-a-fixture-project
  "The LCOV file names main.lisp and extra.lisp (the part the tests load),
   no test file; main.lisp's uncovered branch and function show; the HTML
   report is written."
  (if (not (coverage-supported-p))
      (skip "needs SBCL 2.6.0+ with a separate core")
      (with-covdemo (name dir)
        (let* ((lcov (merge-pathnames "out/lcov.info" dir))
               (html (merge-pathnames "out/html/" dir))
               (out (with-output-to-string (*standard-output*)
                      (cl-repository-client/project:cmd-test
                       :directory dir :system name :sync nil
                       :coverage (list :lcov (namestring lcov) :html (namestring html))))))
          (ok (search "expressions" out) "the summary has sb-cover's expression counts")
          (ok (search "total" out))
          (ok (probe-file lcov) "the LCOV file is written")
          (ok (probe-file (merge-pathnames "cover-index.html" html)) "the HTML report is written")
          (let* ((records (read-lcov lcov))
                 (extra (first records))
                 (main (second records)))
            (ok (equal '("extra.lisp" "main.lisp")
                       (mapcar (lambda (r) (file-namestring (file-coverage-file r))) records))
                "the project's own files, not the test file")
            (ok (= (file-coverage-lines-hit extra) (file-coverage-lines extra))
                "extra.lisp, loaded by the tests, is covered")
            (ok (< 0 (file-coverage-lines-hit main) (file-coverage-lines main))
                "some lines run, some (UNUSED, the else branch) do not")
            (ok (= 1 (file-coverage-branches-hit main)) "one way of the IF taken")
            (ok (= 2 (file-coverage-branches main))))))))

(defun lcov-line-hits (lcov file)
  "((line . hits) ...) of the LCOV record whose SF ends in FILE."
  (with-open-file (s lcov)
    (loop with in = nil
          for line = (read-line s nil)
          while line
          when (uiop:string-prefix-p "SF:" line)
            do (setf in (uiop:string-suffix-p line file))
          when (and in (uiop:string-prefix-p "DA:" line))
            collect (destructuring-bind (n hits)
                        (uiop:split-string (subseq line 3) :separator ",")
                      (cons (parse-integer n) (parse-integer hits))))))

(deftest coverage-keeps-load-time-marks-across-a-gc
  "A full GC between load and report (a cold fasl root compiles the
   dependencies, which allocates a lot) keeps the marks of forms that run
   at load: the defpackage and the DEFUN line of UNUSED (#342)."
  (if (not (coverage-supported-p))
      (skip "needs SBCL 2.6.0+ with a separate core")
      (with-covdemo (name dir :gc t)
        (let ((lcov (merge-pathnames "lcov.info" dir)))
          (cl-repository-client/project:cmd-test
           :directory dir :system name :sync nil
           :coverage (list :lcov (namestring lcov)))
          (let ((hits (lcov-line-hits lcov "main.lisp")))
            (ok (eql 1 (cdr (assoc 1 hits))) "defpackage, run at load")
            (ok (eql 1 (cdr (assoc 7 hits))) "(defun unused, run at load")
            (ok (eql 0 (cdr (assoc 8 hits))) "UNUSED's body, never called"))))))

(deftest coverage-minimum-fails-a-passing-suite
  (if (not (coverage-supported-p))
      (skip "needs SBCL 2.6.0+ with a separate core")
      (with-covdemo (name dir)
        (ok (signals (cl-repository-client/project:cmd-test
                      :directory dir :system name :sync nil :coverage (list :min 100))
                     'coverage-below-minimum))
        (ok (cl-repository-client/project:cmd-test
             :directory dir :system name :sync nil :coverage (list :min 10))
            "10% passes"))))

(deftest coverage-of-a-failing-suite-is-still-written
  (if (not (coverage-supported-p))
      (skip "needs SBCL 2.6.0+ with a separate core")
      (with-covdemo (name dir :fail t)
        (let ((lcov (merge-pathnames "lcov.info" dir)))
          (ok (signals (cl-repository-client/project:cmd-test
                        :directory dir :system name :sync nil
                        :coverage (list :lcov (namestring lcov)))
                       'cl-repository-client/project:tests-failed))
          (ok (probe-file lcov) "the reports are written after a failing suite too")))))
