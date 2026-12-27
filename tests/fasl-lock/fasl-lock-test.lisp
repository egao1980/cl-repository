(defpackage :cl-repo-fasl-lock-tests
  (:use :cl :rove))

(in-package :cl-repo-fasl-lock-tests)

;;; Each test starts two images of one Lisp, both with roswell/fasl-lock.lisp
;;; loaded. CL_REPO_LOCK_LISPS names the Lisps, space-separated Roswell names
;;; (sbcl-bin ccl-bin ecl abcl-bin), started with `ros -L <lisp> +Q run --`;
;;; CL_REPO_LOCK_COMMANDS adds lines "<name> <command...>" (LISPS). Neither
;;; set: sbcl-bin.

(defun lisps ()
  "(name . command prefix) per Lisp to test: each Roswell name of
   CL_REPO_LOCK_LISPS runs as `ros -L <name> +Q run --`; each line of
   CL_REPO_LOCK_COMMANDS is a name, then the command that starts that Lisp
   (words split at spaces), for a Lisp Roswell cannot install (ABCL on
   Windows). Neither set: sbcl-bin."
  (flet ((words (string)
           (remove "" (uiop:split-string string :separator '(#\Space #\Tab #\Return))
                   :test #'string=)))
    (let ((lisps (append
                  (mapcar (lambda (name) (list* name "ros" "-L" name '("+Q" "run" "--")))
                          (words (or (uiop:getenv "CL_REPO_LOCK_LISPS") "")))
                  (loop for line in (uiop:split-string (or (uiop:getenv "CL_REPO_LOCK_COMMANDS") "")
                                                       :separator '(#\Newline))
                        for line-words = (words line)
                        when (rest line-words) collect line-words))))
      (or lisps (list (list "sbcl-bin" "ros" "-L" "sbcl-bin" "+Q" "run" "--"))))))

(defun fasl-lock-source ()
  (namestring (truename (asdf:system-relative-pathname
                         "cl-repo-fasl-lock-tests" "../../roswell/fasl-lock.lisp"))))

(defun fresh-directory (tag)
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-173~a-~36r" tag
                                       (random (expt 36 6) (make-random-state t)))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    dir))

(defun child-forms (&rest forms)
  "The --eval strings of a child: ASDF, the fasl lock, then FORMS (strings),
   each of which exits 2 on an error."
  (list* "(require :asdf)"
         (format nil "(load ~s)" (fasl-lock-source))
         (mapcar (lambda (form)
                   (format nil "(handler-case ~a (error (e) (format *error-output* \"~~&CHILD-ERROR ~~a~~%\" e) (finish-output *error-output*) (uiop:quit 2)))"
                           form))
                 forms)))

(defun launch (lisp forms out)
  "Start LISP (a name of LISPS) with FORMS as --eval options, its output
   in OUT and OUT.err."
  (uiop:launch-program
   (append (rest (assoc lisp (lisps) :test #'string=))
           (loop for form in forms append (list "--eval" form)))
   :input nil
   :output out :if-output-exists :supersede
   :error-output (make-pathname :type "err" :defaults out) :if-error-output-exists :supersede))

(defun wait-for (predicate seconds)
  (let ((deadline (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))
    (loop until (or (funcall predicate) (> (get-internal-real-time) deadline))
          do (sleep 0.05))
    (funcall predicate)))

(defun finish (process seconds)
  "PROCESS's exit code, waiting up to SECONDS; NIL (and killed) when it
   takes longer."
  (cond ((wait-for (lambda () (not (uiop:process-alive-p process))) seconds)
         (uiop:wait-process process))
        (t (uiop:terminate-process process :urgent t)
           (uiop:wait-process process)
           nil)))

(defun tail (file)
  (let ((text (or (ignore-errors (uiop:read-file-string file)) "")))
    (subseq text (max 0 (- (length text) 600)))))

(defun explain (passed message file)
  "MESSAGE, with the end of FILE when the check did not pass."
  (if passed message (format nil "~a~%~a" message (tail file))))

(defun touch-form (file)
  (format nil "(with-open-file (o ~s :direction :output :if-exists :supersede :if-does-not-exist :create))"
          (namestring file)))

(defun delete-scratch-directory (dir &key (remove-tree #'uiop:delete-directory-tree))
  "After waiting for the children, allow two seconds for Windows to release
   inherited output handles. Propagate a persistent file error."
  (loop for retries from 0
        do (handler-case
               (return (funcall remove-tree dir :validate t :if-does-not-exist :ignore))
             (file-error (condition)
               (when (>= retries 40) (error condition))
               (sleep 0.05)))))

(deftest cleanup-after-child-exit
  "A child can leave holder.err busy briefly, even after WAIT-PROCESS."
  (let ((dir (fresh-directory "cleanup"))
        (attempts 0))
    (unwind-protect
         (progn
           (with-open-file (s (merge-pathnames "holder.err" dir) :direction :output))
           (delete-scratch-directory
            dir :remove-tree (lambda (path &rest args)
                               (when (= (incf attempts) 1)
                                 (error 'file-error :pathname (merge-pathnames "holder.err" path)))
                               (apply #'uiop:delete-directory-tree path args)))
           (ok (= attempts 2))
           (ok (not (probe-file dir))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest a-fasl-lock-holds-off-another-image
  "cl-repository#162, #173: an image that compiles a fasl (exclusive lock,
   here with a nested shared one on the same fasl, which must not wait on
   it) keeps another image's load of that fasl (on ABCL, a sibling in the same directory) waiting until
   it is done. Both images run the same Lisp."
  (dolist (lisp (mapcar #'first (lisps)))
    (testing lisp
      (let* ((dir (fresh-directory "l"))
             (abcl (search "abcl" lisp :test #'char-equal))
             (fasl (merge-pathnames (if abcl "x.abcl" "x.fasl") dir))
             ;; A second ABCL source shares the first one's staging file.
             (other (if abcl (merge-pathnames "y.abcl" dir) fasl))
             (held (merge-pathnames "held" dir))
             (release (merge-pathnames "release" dir))
             (trying (merge-pathnames "trying" dir))
             (got (merge-pathnames "got" dir))
             (holder nil)
             (waiter nil))
        (unwind-protect
             (progn
               (setf holder
                     (launch lisp
                             (child-forms
                              (format nil "(cl-repo-fasl-lock:call-with-fasl-lock ~s t (lambda () (cl-repo-fasl-lock:call-with-fasl-lock ~:*~s nil (lambda () ~a (loop repeat 6000 until (probe-file ~s) do (sleep 0.05))))))"
                                      (namestring fasl) (touch-form held) (namestring release))
                              "(uiop:quit 0)")
                             (merge-pathnames "holder.out" dir)))
               (let ((passed (wait-for (lambda () (probe-file held)) 300)))
                 (ok passed (explain passed (format nil "~a: the first image holds the lock (no self-deadlock)" lisp)
                                     (merge-pathnames "holder.err" dir))))
               (when (probe-file held)
                 (setf waiter
                       (launch lisp
                               (child-forms
                                (touch-form trying)
                                (format nil "(cl-repo-fasl-lock:call-with-fasl-lock ~s nil (lambda () ~a))"
                                        (namestring other) (touch-form got))
                                "(uiop:quit 0)")
                               (merge-pathnames "waiter.out" dir)))
                 (let ((passed (wait-for (lambda () (probe-file trying)) 300)))
                   (ok passed (explain passed (format nil "~a: the second image starts" lisp)
                                       (merge-pathnames "waiter.err" dir))))
                 (sleep 2)
                 (ok (not (probe-file got))
                     (format nil "~a: the load waits while the other image holds the lock" lisp))
                 (with-open-file (o release :direction :output :if-does-not-exist :create))
                 (ok (wait-for (lambda () (probe-file got)) 60)
                     (format nil "~a: the load goes on once the lock is let go" lisp))
                 (ok (eql 0 (finish holder 60)) (format nil "~a: the first image exits 0" lisp))
                 (ok (eql 0 (finish waiter 60)) (format nil "~a: the second image exits 0" lisp)))
               (ok (probe-file (merge-pathnames (if abcl "__loader__._.lock" "x.fasl.lock") dir))
                   (format nil "~a: the lock file is beside the fasl" lisp)))
          (dolist (process (list holder waiter))
            (when (and process (uiop:process-alive-p process))
              (uiop:terminate-process process :urgent t)
              (uiop:wait-process process)))
          (delete-scratch-directory dir))))))

(defparameter *race-files* 40)
(defparameter *race-rounds* 5)

(defun write-race-system (src)
  "A system of *RACE-FILES* files in SRC, each with some functions and a
   macro the next file uses."
  (with-open-file (o (merge-pathnames "race-173.asd" src) :direction :output :if-exists :supersede)
    (format o "(defsystem \"race-173\" :serial t :components (~{(:file \"f~d\")~^ ~}))~%"
            (loop for i below *race-files* collect i)))
  (dotimes (i *race-files*)
    (with-open-file (o (merge-pathnames (format nil "f~d.lisp" i) src)
                       :direction :output :if-exists :supersede)
      (format o "(in-package :cl-user)~%(defmacro race-173-m~d (x) `(list ,x ~d))~%" i i)
      (dotimes (j 15)
        (format o "(defun race-173-f~d-~d (n) (loop for k below n collect ~a))~%"
                i j (if (plusp i) (format nil "(race-173-m~d k)" (1- i)) "k"))))))

(deftest two-images-compile-into-one-fasl-root
  "cl-repository#162, #173, #443: two images of one Lisp force-compile and load
   the same system into one output directory, again and again, at once.
   Call a function from the first load only after later recompiles (#443).
   With the fasl lock no load fails (unlocked, UIOP's delete-then-rename
   window gives \"file does not exist\" / \"TRUENAME\" errors)."
  (dolist (lisp (mapcar #'first (lisps)))
    (testing lisp
      (let* ((dir (fresh-directory "r"))
             (src (merge-pathnames "src/" dir))
             (out (merge-pathnames "out/" dir))
             (images '()))
        (unwind-protect
             (progn
               (ensure-directories-exist src)
               (ensure-directories-exist out)
               (write-race-system src)
               (let ((form (format nil "(progn (asdf:initialize-source-registry '(:source-registry (:directory ~s) :ignore-inherited-configuration)) (asdf:initialize-output-translations '(:output-translations ((~s :**/ :*.*.*) (~s :**/ :*.*.*)) :ignore-inherited-configuration)) (let ((fails 0) (first-function nil)) (dotimes (i ~d) (handler-case (progn (asdf:load-system \"race-173\" :force t) (unless first-function (setf first-function (symbol-function (intern \"RACE-173-F0-0\" :cl-user))))) (error (e) (incf fails) (format t \"~~&RACE-FAIL ~~a~~%\" e)))) (assert (equal '(0 1 2) (funcall first-function 3))) (format t \"~~&FAILS ~~d~~%\" fails) (finish-output)))"
                                   (namestring src) (namestring src) (namestring out) *race-rounds*)))
                 (dotimes (k 2)
                   (push (cons (merge-pathnames (format nil "image~d.out" k) dir)
                               (launch lisp (child-forms form "(uiop:quit 0)")
                                       (merge-pathnames (format nil "image~d.out" k) dir)))
                         images)))
               (dolist (image images)
                 (let* ((code (finish (cdr image) 1200))
                        (text (or (ignore-errors (uiop:read-file-string (car image))) ""))
                        (name (pathname-name (car image))))
                   (ok (eql code 0)
                       (explain (eql code 0) (format nil "~a: ~a exits 0 (got ~a)" lisp name code)
                                (make-pathname :type "err" :defaults (car image))))
                   (ok (search "FAILS 0" text)
                       (explain (search "FAILS 0" text) (format nil "~a: no load of ~a failed" lisp name)
                                (car image))))))
          (dolist (image images)
            (when (uiop:process-alive-p (cdr image))
              (uiop:terminate-process (cdr image) :urgent t)
              (uiop:wait-process (cdr image))))
          (delete-scratch-directory dir))))))

(deftest issue-626-abcl-leaves-no-copies-of-fasls
  "ABCL loads a private copy of each fasl. An image deletes its copies at
   exit (Windows keeps one that is still open); the next image deletes what
   earlier ones left."
  (let ((lisps (remove-if-not (lambda (name) (search "abcl" name :test #'char-equal))
                              (mapcar #'first (lisps)))))
    (unless lisps (skip "no ABCL here"))
    (dolist (lisp lisps)
      (let* ((dir (fresh-directory "c"))
             (src (merge-pathnames "src/" dir))
             (out (merge-pathnames "out/" dir))
             (temp (merge-pathnames "temp/" dir)))
        (flet ((image (name exit)
                 "The exit code of an image that loads the system, then does EXIT."
                 (finish (launch lisp
                                 (child-forms
                                  (format nil "(setf uiop:*temporary-directory* ~s)" (namestring temp))
                                  (format nil "(progn (asdf:initialize-source-registry '(:source-registry (:directory ~s) :ignore-inherited-configuration)) (asdf:initialize-output-translations '(:output-translations (~s (~s :implementation)) :ignore-inherited-configuration)) (asdf:load-system \"copy-626\"))"
                                          (namestring src) (namestring src) (namestring out))
                                  exit)
                                 (merge-pathnames name dir))
                         120))
               (copies ()
                 (mapcar #'file-namestring
                         (uiop:directory* (merge-pathnames "cl-repo-*.*" temp)))))
          (unwind-protect
               (progn
                 (mapc #'ensure-directories-exist (list src out temp))
                 (with-open-file (o (merge-pathnames "copy-626.asd" src) :direction :output)
                   (format o "(defsystem \"copy-626\" :components ((:file \"a\")))~%"))
                 (with-open-file (o (merge-pathnames "a.lisp" src) :direction :output)
                   (format o "(defun cl-user::copy-626 () 1)~%"))
                 (let ((code (image "exits.out" "(uiop:quit 0)")))
                   (ok (eql 0 code) (explain (eql 0 code) lisp (merge-pathnames "exits.err" dir))))
                 (unless (uiop:os-windows-p)
                   (ok (null (copies)) (format nil "~a: an image that exits: ~s" lisp (copies))))
                 (image "halts.out" "(java:jcall \"halt\" (java:jstatic \"getRuntime\" \"java.lang.Runtime\") 3)")
                 (let ((left (copies)))
                   (ok (= 1 (length left))
                       (format nil "~a: a killed image leaves its copy: ~s" lisp left))
                   (image "next.out" "(uiop:quit 0)")
                   (ok (null (intersection left (copies) :test #'equal))
                       (format nil "~a: the next image deletes it: ~s" lisp (copies)))))
            (delete-scratch-directory dir)))))))
