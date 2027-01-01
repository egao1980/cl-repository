(defpackage :cl-repository-client/tests/project-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:environment #:function-stubs)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/project #:expand-ci-env #:discover-project-system #:command-system
                #:project-registry-directories #:expand-lisp-command
                #:local-dependency-directory #:local-dependency-missing #:local-dependency-path)
  (:import-from :cl-repository-client/dep-satisfy
                #:asdf-dep-spec #:system-satisfied-p #:quicklisp-source-p))
(in-package :cl-repository-client/tests/project-test)

(deftest image-file-argument-collapses-doubled-separators
  "#209: Roswell on Windows doubles the backslashes of --core; the test image's
   command line gets single ones."
  (flet ((collapse (s c) (cl-repository-client/project::collapse-path-separators s c)))
    (testing "Windows path as Roswell passes it"
      (ok (string= (collapse "C:\\\\Users\\\\runneradmin\\\\.roswell\\\\lib\\\\sbcl\\\\sbcl.core" #\\)
                   "C:\\Users\\runneradmin\\.roswell\\lib\\sbcl\\sbcl.core")))
    (testing "a normal path is unchanged"
      (ok (string= (collapse "C:\\Users\\x\\sbcl.core" #\\) "C:\\Users\\x\\sbcl.core"))
      (ok (string= (collapse "/usr/lib/sbcl/sbcl.core" #\/) "/usr/lib/sbcl/sbcl.core"))
      (ok (string= (collapse "" #\\) "")))
    (testing "a UNC prefix keeps two backslashes"
      (ok (string= (collapse "\\\\host\\share\\sbcl.core" #\\) "\\\\host\\share\\sbcl.core"))
      (ok (string= (collapse "\\\\\\\\host\\\\share\\\\sbcl.core" #\\)
                   "\\\\host\\share\\sbcl.core")))
    (testing "the other separator is left alone"
      (ok (string= (collapse "C:\\\\a//b" #\/) "C:\\\\a/b"))))
  #+sbcl
  (testing "test-image-command passes --core without doubled separators"
    (let* ((command (cl-repository-client/project::test-image-command))
           (core (second (member "--core" command :test #'string=)))
           (separator (if (uiop:os-windows-p) #\\ #\/)))
      (if (null command)
          (skip "needs an SBCL whose core is a separate file")
          (ok (null (search (coerce (list separator separator) 'string) core :start2 2))))))
  #+sbcl
  (testing "this image's own core path (cl-repo test runs the suite in a fresh image)"
    (let ((core (uiop:native-namestring sb-ext:*core-pathname*))
          (separator (if (uiop:os-windows-p) #\\ #\/)))
      (format t "~&; *core-pathname*: ~a~%" core)
      (ok (null (search (coerce (list separator separator) 'string) core :start2 2))))))

(deftest lisp-command-expands-to-run
  (testing "cl-repo ros … is cl-repo run -- ros …"
    (ok (equal (expand-lisp-command '("ros" "-l" "x.lisp" "-q" "--" "2026f"))
               '("run" "--" "ros" "-l" "x.lisp" "-q" "--" "2026f"))))
  (testing "leading --system / --overlay are cl-repo's"
    (ok (equal (expand-lisp-command
                '("ros" "--system" "foo/update" "--overlay" "cuda" "-l" "x.lisp"))
               '("run" "--system" "foo/update" "--overlay" "cuda" "--" "ros" "-l" "x.lisp"))))
  (testing "after the first lisp argument everything is the lisp's"
    (ok (equal (expand-lisp-command '("sbcl" "--script" "t.lisp" "--system" "x"))
               '("run" "--" "sbcl" "--script" "t.lisp" "--system" "x")))
    (ok (equal (expand-lisp-command '("ros" "run"))
               '("run" "--" "ros" "run")))
    (ok (equal (expand-lisp-command '("ros" "--help"))
               '("run" "--" "ros" "--help"))))
  (testing "other commands are unchanged"
    (ok (equal (expand-lisp-command '("sync" "--system" "x")) '("sync" "--system" "x")))
    (ok (equal (expand-lisp-command '("run" "--" "ros")) '("run" "--" "ros")))
    (ok (null (expand-lisp-command '())))))

(deftest asdf-version-dep-keeps-minimum
  (multiple-value-bind (name minimum) (asdf-dep-spec '(:version "Foo" "1.2.3"))
    (ok (string= name "foo"))
    (ok (string= minimum "1.2.3"))))

(deftest missing-system-is-not-satisfied
  (ng (system-satisfied-p "cl-repo-no-such-system")))

(deftest quicklisp-source-matches-directory
  (let* ((sys (asdf:find-system "uiop"))
         (dir (asdf:system-source-directory sys))
         (from-dir (and dir (search "quicklisp" (namestring dir) :test #'char-equal))))
    (ok (eq (not (null from-dir))
            (not (null (quicklisp-source-p sys)))))))

(deftest ci-env-selects-the-configured-system
  (let ((previous (uiop:getenv "CL_REPO_ENV_TEST")))
    (unwind-protect
         (progn
           (setf (process-protocol:environment-variable "CL_REPO_ENV_TEST") "libev")
           (multiple-value-bind (install load)
               (expand-ci-env '(("CL_REPO_ENV_TEST"
                                 :default "libuv"
                                 :systems (("libuv" "event-backend-libuv")
                                           ("libev" "event-backend-libev"))
                                 :install t
                                 :load-before-test t)))
             (ok (equal install '("event-backend-libev")))
             (ok (equal load '("event-backend-libev")))))
      (if previous
          (setf (process-protocol:environment-variable "CL_REPO_ENV_TEST") previous)
          (uiop:run-program "unset CL_REPO_ENV_TEST" :ignore-error-status t)))))

(deftest ci-env-rejects-unknown-values
  (ok (handler-case
          (progn
            (expand-ci-env '(("CL_REPO_ENV_TEST_MISSING"
                              :systems (("only" "only-system")))))
            nil)
        (error () t))))

(deftest discover-qlfile-without-asd
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-proj-~a/" (get-universal-time))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (with-open-file (out (merge-pathnames "qlfile" dir) :direction :output)
             (write-line "ql alexandria" out))
           (ok (null (discover-project-system dir))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-274-a-named-system-picks-its-asd
  "`cl-repo test cl-oci-client` in a checkout with several .asd files: the
   positional name is the system, as --system is (#274)."
  (ok (equal "cl-oci-client" (command-system '("cl-oci-client") nil)))
  (ok (equal "cl-oci-client" (command-system '() "cl-oci-client")))
  (ok (equal "cl-oci-client" (command-system '("cl-oci-client") "cl-oci-client")))
  (ok (null (command-system '() nil)) "no name: the project's own system")
  (ok (signals (command-system '("cl-oci") "cl-oci-client") 'error)
      "a name and a different --system disagree")
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-proj274-~36r/"
                                       (random (expt 36 8) (make-random-state t)))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (dolist (name '("alpha" "beta"))
             (with-open-file (out (merge-pathnames (format nil "~a.asd" name) dir)
                                  :direction :output)
               (format out "(asdf:defsystem ~s)~%" name)))
           (ok (signals (discover-project-system dir) 'error)
               "no name in a directory of several systems is ambiguous")
           (ok (equal '("beta")
                      (cl-repository-client/project::sync-system-names
                       dir (command-system '("beta") nil)))
               "a named system is the only one synced"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun call-with-env (name value fn)
  (with-fixture (put environment)
    (funcall put name value)
    (funcall fn)))

(deftest registry-keeps-the-client-install-tree
  ;; ci-base: CL_REPOSITORY_CLIENT_DIR is .../cl-oci-X/, its deps live in DEST.
  (let* ((dest (uiop:ensure-directory-pathname
                (uiop:merge-pathnames* "cl-repo-dest-test/" (uiop:temporary-directory))))
         (client (merge-pathnames "cl-oci-0.0.0/" dest))
         (project (uiop:getcwd)))
    (call-with-env "CL_REPOSITORY_DEST" (namestring dest)
      (lambda ()
        (call-with-env "CL_REPOSITORY_CLIENT_DIR" (namestring client)
          (lambda ()
            (let ((dirs (project-registry-directories project)))
              (ok (member dest dirs :test #'uiop:pathname-equal))
              (ok (member client dirs :test #'uiop:pathname-equal))
              (ok (uiop:pathname-equal project (first dirs))))))))))

(deftest registry-lists-each-tree-once
  (let ((dest (uiop:getcwd)))
    (call-with-env "CL_REPOSITORY_DEST" (namestring dest)
      (lambda ()
        (ok (= 1 (count dest (project-registry-directories dest)
                        :test #'uiop:pathname-equal)))))))

(defvar cl-user::*cl-repo-pretest-ran* nil)

(deftest pre-test-runs-after-registry-setup-before-load
  "CMD-TEST's PRE-TEST runs once the project is on the registry and before the
   system loads (canned CI pre-test hooks rely on both)."
  (with-asdf-state ()
    (let* ((dir (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "cl-repo-pretest-~D/" (random 1000000 (make-random-state t)))
                                  (uiop:temporary-directory))))
           (seen-system nil))
      (ensure-directories-exist dir)
      (unwind-protect
           (progn
             (with-open-file (o (merge-pathnames "cl-repo-pretest-demo.asd" dir) :direction :output)
               (write-string "(defsystem \"cl-repo-pretest-demo\" :components ((:file \"demo\")))" o))
             (with-open-file (o (merge-pathnames "demo.lisp" dir) :direction :output)
               (write-string "(unless cl-user::*cl-repo-pretest-ran* (error \"pre-test did not run first\"))" o))
             (setf cl-user::*cl-repo-pretest-ran* nil)
             ;; an empty install tree: no other system's init file runs here
             (let ((cl-repository-client/installer::*systems-root* (merge-pathnames "systems/" dir)))
               (ensure-directories-exist cl-repository-client/installer::*systems-root*)
               (cl-repository-client/project:cmd-test
                :directory dir :system "cl-repo-pretest-demo" :sync nil
                :pre-test (lambda ()
                            (setf seen-system (and (asdf:find-system "cl-repo-pretest-demo" nil) t)
                                  cl-user::*cl-repo-pretest-ran* t))))
             (ok seen-system "the project system is findable when the hook runs")
             (ok cl-user::*cl-repo-pretest-ran*))
        (asdf:clear-system "cl-repo-pretest-demo")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

;;; A throwaway project in a temp directory whose test-op runs CHECK (a form
;;; read in the test image); cmd-test runs it in a fresh image.
(defun %fresh-image-test (name check &key pre-test (in-subprocess t) lisp properties accept-no-tests)
  (with-asdf-state ()
    (let* ((dir (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "~a-~D/" name (random 1000000 (make-random-state t)))
                                  (uiop:temporary-directory))))
           (hook (merge-pathnames "pre-test.lisp" dir))
           (cl-repository-client/project:*test-in-subprocess* in-subprocess))
      (ensure-directories-exist dir)
      (unwind-protect
           (progn
             (with-open-file (o (merge-pathnames (format nil "~a.asd" name) dir) :direction :output)
               (format o "(defsystem ~S~@[ :properties ~S~] :perform (test-op (o c) ~A))" name properties check))
             (when pre-test
               (with-open-file (o hook :direction :output)
                 (write-string pre-test o)))
             (let ((cl-repository-client/installer::*systems-root* (merge-pathnames "systems/" dir)))
               (ensure-directories-exist cl-repository-client/installer::*systems-root*)
               (handler-case
                   ;; In process, a test-op that throws to CL-USER::EARLY-EXIT
                   ;; stands for one that ends the process midway.
                   (catch 'cl-user::early-exit
                     (handler-bind ((cl-repository-client/project:no-tests-ran
                                      (lambda (c)
                                        (when accept-no-tests (continue c)))))
                       (cl-repository-client/project:cmd-test
                        :directory dir :system name :sync nil :lisp lisp
                        :pre-test-file (and pre-test hook)))
                     :passed)
                 (cl-repository-client/project:test-image-exited-early ()
                   :exited-early)
                 (cl-repository-client/project:no-tests-ran ()
                   :no-tests)
                 (cl-repository-client/project:tests-failed (e)
                   (cl-repository-client/project::tests-failed-exit-code e)))))
        (asdf:clear-system name)
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest test-setup-keeps-loaded-systems-pinned
  "cmd-test reads the project's .asd in this image after the sync. A
   :defsystem-depends-on system this image already runs stays the loaded copy,
   even when the install tree has another one: reloading it here clashed with
   the live code (cffi 0.24.1.86 over the client's 0.24.1: EXPORT name
   conflicts in CFFI)."
  #+sbcl
  (with-asdf-state ()
    (let* ((tag (random 1000000 (make-random-state t)))
           (dep (format nil "cl-repo-pinned-dep-~D" tag))
           (name (format nil "cl-repo-pinned-demo-~D" tag))
           (root (uiop:ensure-directory-pathname
                  (merge-pathnames (format nil "cl-repo-pinned-~D/" tag)
                                   (uiop:temporary-directory))))
           (loaded-dir (merge-pathnames "loaded/" root))
           (project (merge-pathnames "project/" root))
           (other-dir (merge-pathnames (format nil "systems/~a/9.9/" dep) root))
           (cl-repository-client/project:*test-in-subprocess* t))
      (dolist (d (list loaded-dir project other-dir)) (ensure-directories-exist d))
      (unwind-protect
           (progn
             (with-open-file (o (merge-pathnames (format nil "~a.asd" dep) loaded-dir) :direction :output)
               (format o "(defsystem ~S :version \"1.0\")" dep))
             (with-open-file (o (merge-pathnames (format nil "~a.asd" dep) other-dir) :direction :output)
               (format o "(defparameter cl-user::*cl-repo-pinned-other-read* t)~%(defsystem ~S :version \"9.9\")" dep))
             (with-open-file (o (merge-pathnames (format nil "~a.asd" name) project) :direction :output)
               (format o "(defsystem ~S :defsystem-depends-on (~S) :perform (test-op (o c) t))" name dep))
             (asdf:load-asd (merge-pathnames (format nil "~a.asd" dep) loaded-dir))
             (asdf:load-system dep)
             (makunbound 'cl-user::*cl-repo-pinned-other-read*)
             (let ((cl-repository-client/installer::*systems-root* (merge-pathnames "systems/" root)))
               (cl-repository-client/project:cmd-test :directory project :system name :sync nil))
             (ok (not (boundp 'cl-user::*cl-repo-pinned-other-read*))
                 "the install tree's copy was not read in this image")
             (ok (uiop:subpathp (truename (asdf:system-source-file (asdf:registered-system dep)))
                                (truename loaded-dir))
                 "the loaded copy is still the registered one"))
        (asdf:clear-system name)
        (asdf:clear-system dep)
        (makunbound 'cl-user::*cl-repo-pinned-other-read*)
        (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))
  #-sbcl (skip "the test image needs SBCL"))

(deftest suite-runs-in-a-fresh-image
  "cmd-test runs the suite in a new image: the client (and the cl+ssl/OpenSSL
   it loaded) is absent there, and the pre-test file ran before the load."
  #+sbcl
  (ok (eq :passed
          (%fresh-image-test
           "cl-repo-fresh-demo"
           "(progn (when (find-package \"CL-REPOSITORY-CLIENT\") (error \"client in the test image\"))
                   (unless (boundp 'cl-user::*fresh-pre-test*) (error \"pre-test did not run\")))"
           :pre-test "(defvar cl-user::*fresh-pre-test* t)")))
  #-sbcl (skip "the test image needs SBCL"))

(deftest failing-suite-signals-tests-failed
  "A test-op that errors in the test image makes cmd-test signal TESTS-FAILED
   with the image's non-zero exit code."
  #+sbcl
  (let ((result (%fresh-image-test "cl-repo-fresh-fail" "(error \"boom\")")))
    (ok (and (integerp result) (plusp result))))
  #-sbcl (skip "the test image needs SBCL"))

(defun %empty-run-check (&key (exported t))
  "A test-op body that signals the warning CL-REPO-EMPTY-FIXTURE:NOTHING-RAN,
   as a test framework does for a run that found no tests, and returns."
  (format nil "(progn (unless (find-package \"CL-REPO-EMPTY-FIXTURE\") ~
                        (make-package \"CL-REPO-EMPTY-FIXTURE\" :use nil)) ~
                      (let ((type (intern \"NOTHING-RAN\" \"CL-REPO-EMPTY-FIXTURE\"))) ~
                        ~:[~;(export type \"CL-REPO-EMPTY-FIXTURE\") ~]~
                        (eval (list 'define-condition type '(warning) '())) ~
                        (warn type)))"
          exported))

(defun %drop-empty-fixture ()
  (when (find-package "CL-REPO-EMPTY-FIXTURE")
    (delete-package "CL-REPO-EMPTY-FIXTURE")))

(deftest run-with-no-tests-fails
  "A test-op that returns after the framework's no-tests warning makes
   cmd-test signal NO-TESTS-RAN: a run that tested nothing is not green
   (#512). The condition counts only when its name is exported."
  (ok (equal '(("ROVE" "NO-TESTS-FOUND" "NO-TESTS-FOUND-SYSTEM-NAME")) cl-repository-client/project:*no-tests-conditions*)
      "Rove's exported warning is the default")
  #+sbcl
  (let ((cl-repository-client/project:*no-tests-conditions*
          '(("CL-REPO-EMPTY-FIXTURE" "NOTHING-RAN"))))
    (ok (eq :no-tests (%fresh-image-test "cl-repo-fresh-empty" (%empty-run-check)))
        "fresh image")
    (ok (eq :passed (%fresh-image-test "cl-repo-fresh-internal" (%empty-run-check :exported nil)))
        "an internal symbol of that name is not the framework's condition")
    (ok (eq :passed (%fresh-image-test "cl-repo-fresh-some" "(warn \"another warning\")"))
        "other warnings do not fail the run")
    (unwind-protect
         (progn
           (ok (eq :no-tests (%fresh-image-test "cl-repo-here-empty" (%empty-run-check)
                                                :in-subprocess nil))
               "this image")
           (ok (eq :passed (%fresh-image-test "cl-repo-here-accepted" (%empty-run-check)
                                              :in-subprocess nil :accept-no-tests t))
               "CONTINUE accepts the run")
           (ok (eq :passed (%fresh-image-test "cl-repo-fresh-accepted" (%empty-run-check)
                                              :accept-no-tests t))
               "CONTINUE accepts the fresh image's run"))
      (%drop-empty-fixture)))
  #-sbcl (skip "the test image needs SBCL"))

(defun %named-empty-run-check (system)
  "A test-op body that defines the system CL-REPO-EMPTY-ELSEWHERE in a
   directory of its own, then signals CL-REPO-EMPTY-FIXTURE:NOTHING-RAN with a
   reader that names SYSTEM, and returns."
  (format nil "(progn ~
     (unless (find-package \"CL-REPO-EMPTY-FIXTURE\") ~
       (make-package \"CL-REPO-EMPTY-FIXTURE\" :use nil)) ~
     (let* ((type (intern \"NOTHING-RAN\" \"CL-REPO-EMPTY-FIXTURE\")) ~
            (reader (intern \"NOTHING-RAN-SYSTEM\" \"CL-REPO-EMPTY-FIXTURE\")) ~
            (dir (uiop:ensure-directory-pathname ~
                  (merge-pathnames (format nil \"cl-repo-empty-elsewhere-~~D/\" ~
                                           (random 1000000 (make-random-state t))) ~
                                   (uiop:temporary-directory)))) ~
            (asd (merge-pathnames \"cl-repo-empty-elsewhere.asd\" dir))) ~
       (export type \"CL-REPO-EMPTY-FIXTURE\") ~
       (eval (list 'define-condition type '(warning) (list (list 'name :initarg :name :reader reader)))) ~
       (ensure-directories-exist dir) ~
       (with-open-file (out asd :direction :output) ~
         (write-string \"(defsystem \\\"cl-repo-empty-elsewhere\\\")\" out)) ~
       (unwind-protect (progn (asdf:load-asd asd) (warn type :name ~S)) ~
         (asdf:clear-system \"cl-repo-empty-elsewhere\") ~
         (uiop:delete-directory-tree dir :validate t))))"
          system))

(deftest issue-532-a-refused-fasl-rename-is-tried-again
  "cl-repository#532: on Windows another program that read a new fasl made the
   rename fail, and the client died."
  (unless (find-package "CL-REPO-FASL-LOCK")
    (load (second (third (cl-repository-client/asdf-integration:fasl-lock-form)))))
  (let ((calls 0))
    (flet ((run (failures type)
             (setf calls 0)
             (handler-case
                 (uiop:symbol-call :cl-repo-fasl-lock :call-retrying-rename #p"/x/a.fasl"
                                   (lambda ()
                                     (if (<= (incf calls) failures)
                                         (error 'file-error
                                                :pathname (make-pathname :name "a-tmp1" :type type))
                                         :done))
                                   :tries 3 :delay 0)
               (file-error () :failed))))
      (ok (eq :done (run 2 "fasl")))
      (ok (= 3 calls))
      (ok (eq :failed (run 3 "fasl")) "not for ever")
      (ok (= 3 calls))
      (ok (eq :failed (run 1 "lisp")) "a missing source is an error at once")
      (ok (= 1 calls)))))

(deftest issue-602-the-suite-does-not-see-hidden-variables
  "cl-repository#602: the ci action's phase test handed GITHUB_TOKEN to the
   suite and every process it started."
  #+sbcl
  (let ((check "(when (uiop:getenv \"CL_REPO_602\") (error \"the suite sees it\"))"))
    (call-with-env
     "CL_REPO_602"
     "secret"
     (lambda ()
       (ok (eql 1 (%fresh-image-test "cl-repo-fresh-seen" check)) "seen by default")
       (let ((cl-repository-client/project:*test-image-hidden-variables*
               '("CL_REPO_602" "CL_REPO_602_UNSET")))
         (ok (eq :passed (%fresh-image-test "cl-repo-fresh-hidden" check)) "hidden"))
       (ok (equal "secret" (uiop:getenv "CL_REPO_602")) "back in this image")
       (ok (null (uiop:getenv "CL_REPO_602_UNSET"))))))
  #-sbcl (skip "the test image needs SBCL"))

(deftest issue-603-an-empty-run-of-another-system-does-not-count
  "cl-repository#603: Rove's own suite runs empty fixture systems in temporary
   directories; their no-tests warnings are not about the system under test."
  #+sbcl
  (let ((cl-repository-client/project:*no-tests-conditions*
          '(("CL-REPO-EMPTY-FIXTURE" "NOTHING-RAN" "NOTHING-RAN-SYSTEM"))))
    (ok (eq :passed (%fresh-image-test "cl-repo-fresh-elsewhere"
                                       (%named-empty-run-check "cl-repo-empty-elsewhere")))
        "a fixture elsewhere")
    (ok (eq :no-tests (%fresh-image-test "cl-repo-fresh-itself"
                                         (%named-empty-run-check "cl-repo-fresh-itself")))
        "the system under test")
    (ok (eq :no-tests (%fresh-image-test "cl-repo-fresh-unknown"
                                         (%named-empty-run-check "cl-repo-no-such-system")))
        "a system ASDF does not know")
    (unwind-protect
         (progn
           (ok (eq :passed (%fresh-image-test "cl-repo-here-elsewhere"
                                              (%named-empty-run-check "cl-repo-empty-elsewhere")
                                              :in-subprocess nil))
               "a fixture elsewhere, this image")
           (ok (eq :no-tests (%fresh-image-test "cl-repo-here-itself"
                                                (%named-empty-run-check "cl-repo-here-itself")
                                                :in-subprocess nil))
               "the system under test, this image"))
      (%drop-empty-fixture)))
  #-sbcl (skip "the test image needs SBCL"))

(deftest issue-600-a-sync-honours-the-projects-sources
  "cl-repository#600: :ci :sources was read by nothing in a sync, which ended
   with not in the registry."
  (with-asdf-state ()
    (if (find-package "QL")
        (skip "this image has Quicklisp")
        (let ((dir (%scratch-dir "600"))
              (cl-repository-client/quickload:*registries* '()))
          (%write-file (merge-pathnames "c600-project.asd" dir)
                       "(defsystem \"c600-project\" :depends-on (\"c600-missing\")
  :properties (:cl-repo (:ci (:sources ((\"c600-missing\" :ql))))))")
          (unwind-protect
               (progn
                 (asdf:load-asd (merge-pathnames "c600-project.asd" dir))
                 (ok (signals (cl-repository-client/project::sync-resolving dir "c600-project")
                              'cl-repository-client/quickload:quicklisp-unavailable)))
            (asdf:clear-system "c600-project")
            (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(deftest no-tests-guard-is-in-the-test-form
  "The test image's test form watches for the no-tests condition by name
   (the image has no client), with and without a completion marker."
  (let ((with-marker (car (last (cl-repository-client/project::test-image-forms
                                 "demo" nil nil nil #p"marker.txt" "tok"))))
        (without (car (last (cl-repository-client/project::test-image-forms "demo" nil nil)))))
    (dolist (form (list with-marker without))
      (ok (search "(asdf:test-system \"demo\")" form))
      (ok (search "(\"ROVE\" \"NO-TESTS-FOUND\" " form))
      (ok (let ((*package* (find-package :cl-user)))
            (consp (read-from-string form)))
          "the form reads"))
    (ok (search "\"tok no-tests\"" with-marker))
    (ok (search "ran no tests" without))))

(deftest suite-exiting-0-midway-fails
  "A test-op that ends the test image with exit code 0 before ASDF:TEST-SYSTEM
   returns (CCL's kernel after a thread-0 hand-off, #276) leaves no completion
   marker: cmd-test signals TEST-IMAGE-EXITED-EARLY, not a pass."
  #+sbcl
  (ok (eq :exited-early
          (%fresh-image-test
           "cl-repo-fresh-exit0"
           "(progn (format t \"~&half the suite~%\")
                   (sb-ext:exit :code 0 :abort t)
                   (error \"unreachable\"))")))
  #-sbcl (skip "the test image needs SBCL"))

(deftest suite-skipped-by-toplevel-continue-fails
  "A test-op that invokes CONTINUE with no restart of its own picks SBCL's
   \"ignore runtime option --eval\" restart and unwinds ASDF:TEST-SYSTEM. The
   next --eval must not count that as a pass (#365)."
  #+sbcl
  (ok (eq :exited-early
          (%fresh-image-test "cl-repo-fresh-continue"
                             "(progn (continue) (error \"unreachable\"))")))
  #-sbcl (skip "the test image needs SBCL"))

(deftest test-lisp-spec-parts
  "#421: a Roswell Lisp name (CL_REPOSITORY_LISP, --lisp) splits into the
   implementation family and the optional version."
  (flet ((family (s) (cl-repository-client/target-lisps:lisp-spec-family s))
         (version (s) (cl-repository-client/target-lisps:lisp-spec-version s)))
    (ok (equal (family "ccl-bin/1.14") "ccl"))
    (ok (equal (family "ecl/26.5.5") "ecl"))
    (ok (equal (family "sbcl-bin") "sbcl"))
    (ok (equal (family "ABCL-bin/1.9.3") "abcl"))
    (ok (equal (version "ccl-bin/1.14") "1.14"))
    (ok (null (version "sbcl-bin")))))

(deftest test-lisp-spec-sources
  "#421: --lisp wins over CL_REPOSITORY_LISP; an empty variable is unset."
  (let ((saved (uiop:getenv "CL_REPOSITORY_LISP")))
    (unwind-protect
         (progn
           (setf (uiop:getenv "CL_REPOSITORY_LISP") "ecl/26.5.5")
           (ok (equal (cl-repository-client/project::test-lisp-spec nil) "ecl/26.5.5"))
           (ok (equal (cl-repository-client/project::test-lisp-spec "ccl-bin") "ccl-bin"))
           (ok (null (cl-repository-client/project::test-lisp-spec :local))
               "a bare --lisp means this Lisp")
           (setf (uiop:getenv "CL_REPOSITORY_LISP") "")
           (ok (null (cl-repository-client/project::test-lisp-spec nil))))
      (setf (uiop:getenv "CL_REPOSITORY_LISP") (or saved "")))))

(deftest running-lisp-matches-its-own-spec
  "#421: the running Lisp matches its own family (with or without its
   version); another family or version does not."
  (let ((family (string-downcase (symbol-name (uiop:implementation-type))))
        (running-p (lambda (s) (cl-repository-client/target-lisps:running-lisp-p s))))
    (ok (funcall running-p family))
    (ok (funcall running-p (format nil "~a-bin/~a" family (lisp-implementation-version))))
    (ok (not (funcall running-p (format nil "~a/0.0.0-none" family))))
    (ok (not (funcall running-p (if (string= family "ecl") "ccl-bin" "ecl"))))))

(deftest another-lisp-starts-through-ros
  "#421: a Lisp other than this one starts as `ros -L <spec> +Q`, the way the
   CI action starts it."
  (let ((command (cl-repository-client/project::ros-test-image-command "ecl/26.5.5")))
    (ok (equal (subseq command 0 3) '("ros" "-L" "ecl/26.5.5")))
    (ok (member "+Q" command :test #'string=))))

(defun %ros-lisp-installed-p (spec)
  "SPEC (name/version) is a Lisp Roswell has installed."
  (let ((out (ignore-errors
               (uiop:run-program '("ros" "list" "installed")
                                 :output :string :error-output nil :ignore-error-status t))))
    (and out (search spec out) t)))

(deftest cl-repository-lisp-picks-the-test-image
  "#421: `cl-repo test` with CL_REPOSITORY_LISP (or --lisp) naming another
   Lisp runs the suite in that Lisp; it used to run SBCL without a word."
  (let ((spec "ecl/26.5.5"))
    (if (not (ignore-errors (%ros-lisp-installed-p spec)))
        (skip (format nil "Roswell has no ~a" spec))
        (let ((saved (uiop:getenv "CL_REPOSITORY_LISP")))
          (unwind-protect
               (progn
                 (setf (uiop:getenv "CL_REPOSITORY_LISP") spec)
                 (ok (eq :passed
                         (%fresh-image-test
                          "cl-repo-lisp-env"
                          "(unless (member :ecl *features*) (error \"not ECL: ~a\" (lisp-implementation-type)))"))
                     "CL_REPOSITORY_LISP")
                 (ok (let ((r (%fresh-image-test "cl-repo-lisp-env-fail" "(error \"boom\")")))
                       (and (integerp r) (plusp r)))
                     "a failing suite on that Lisp fails")
                 (setf (uiop:getenv "CL_REPOSITORY_LISP") "")
                 (ok (eq :passed
                         (%fresh-image-test
                          "cl-repo-lisp-flag"
                          "(unless (member :ecl *features*) (error \"not ECL: ~a\" (lisp-implementation-type)))"
                          :lisp spec))
                     "--lisp"))
            (setf (uiop:getenv "CL_REPOSITORY_LISP") (or saved "")))))))

(deftest in-process-test-refuses-another-lisp
  "#421: a suite that must run in this image (CL_REPO_TEST_IN_PROCESS) cannot
   honour a Lisp other than this one: TEST-LISP-UNAVAILABLE, not a silent
   run on this Lisp. CONTINUE runs it here."
  (let ((other (if (eq (uiop:implementation-type) :ecl) "ccl-bin" "ecl/26.5.5")))
    (ok (signals (%fresh-image-test "cl-repo-lisp-inproc" "t" :in-subprocess nil :lisp other)
                 'cl-repository-client/project:test-lisp-unavailable))
    (ok (eq :passed
            (handler-bind ((cl-repository-client/project:test-lisp-unavailable
                             (lambda (c) (declare (ignore c)) (continue))))
              (%fresh-image-test "cl-repo-lisp-inproc-continue" "t" :in-subprocess nil :lisp other))))))

(deftest completion-marker-form-writes-token
  "COMPLETION-MARKER-FORM, read and evaluated, writes the token that
   COMPLETION-MARKER-WRITTEN-P looks for; another token does not match."
  (uiop:with-temporary-file (:pathname marker :type "txt")
    (ok (not (cl-repository-client/project::completion-marker-written-p marker "tok-1")))
    (eval (read-from-string
           (cl-repository-client/project::completion-marker-form marker "tok-1")))
    (ok (cl-repository-client/project::completion-marker-written-p marker "tok-1"))
    (ok (not (cl-repository-client/project::completion-marker-written-p marker "tok-2")))))

;;; The launcher's completion marker (#280): an empty file named in
;;; CL_REPO_TEST_MARKER (here *TEST-MARKER*) that cmd-test claims.
(defun %with-marker (contents fn)
  "Call FN with *TEST-MARKER* bound to a temp file holding CONTENTS; return
   FN's value and the file's contents afterwards, trimmed."
  (uiop:with-temporary-file (:pathname marker :type "txt")
    (with-open-file (s marker :direction :output :if-exists :supersede)
      (write-string contents s))
    (let ((value (let ((cl-repository-client/project::*test-marker* marker))
                   (funcall fn))))
      (values value (string-trim '(#\Space #\Return #\Newline)
                                 (uiop:read-file-string marker))))))

(deftest test-marker-claimed-and-finished
  "CALL-WITH-TEST-MARKER claims an empty marker (\"started\") and writes
   \"done\" only when its thunk returns; an exit midway leaves \"started\".
   A nested call, or a marker another cl-repo test claimed, is left alone."
  (multiple-value-bind (value state)
      (%with-marker "" (lambda ()
                         (cl-repository-client/project::call-with-test-marker
                          (lambda () :ran))))
    (ok (eq value :ran))
    (ok (equal state "done")))
  (multiple-value-bind (value state)
      (%with-marker "" (lambda ()
                         (catch 'early
                           (cl-repository-client/project::call-with-test-marker
                            (lambda () (throw 'early :thrown))))))
    (ok (eq value :thrown))
    (ok (equal state "started")))
  (testing "a nested call does not finish the outer one's marker"
    (ok (equal "started"
               (nth-value 1 (%with-marker
                             ""
                             (lambda ()
                               (catch 'early
                                 (cl-repository-client/project::call-with-test-marker
                                  (lambda ()
                                    (cl-repository-client/project::call-with-test-marker
                                     (lambda () :inner))
                                    (throw 'early :thrown))))))))))
  (testing "a marker another cl-repo test claimed is not touched"
    (ok (equal "started"
               (nth-value 1 (%with-marker
                             "started"
                             (lambda ()
                               (cl-repository-client/project::call-with-test-marker
                                (lambda () :ran)))))))))

(deftest cmd-test-writes-the-marker-on-every-path
  "cmd-test finishes the launcher's marker once the suite returned, in a
   fresh image and in process; an in-process suite that ends midway leaves
   it \"started\", which the launcher fails (#280)."
  (testing "in process, suite returns"
    (multiple-value-bind (outcome state)
        (%with-marker "" (lambda () (%fresh-image-test "cl-repo-marker-ok" "t" :in-subprocess nil)))
      (ok (eq outcome :passed))
      (ok (equal state "done"))))
  (testing "in process, suite ends midway"
    (multiple-value-bind (outcome state)
        (%with-marker "" (lambda ()
                           (%fresh-image-test "cl-repo-marker-exit"
                                              "(throw 'cl-user::early-exit :gone)"
                                              :in-subprocess nil)))
      (ok (eq outcome :gone))
      (ok (equal state "started"))))
  #+sbcl
  (testing "fresh image, suite returns"
    (multiple-value-bind (outcome state)
        (%with-marker "" (lambda () (%fresh-image-test "cl-repo-marker-image" "t")))
      (ok (eq outcome :passed))
      (ok (equal state "done")))))

(defun %launcher-run (mode &rest args)
  "Run roswell/cl-repo with ARGS and a fake `ros` first on PATH that acts out
   MODE on CL_REPO_TEST_MARKER: done (claims, then finishes), started (claims,
   exits 0), none (exits 0 untouched), fail (exits 3). Returns the exit code,
   stderr and whether the marker file is gone afterwards."
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-launcher-~D/" (random 1000000 (make-random-state t)))
                                (uiop:temporary-directory))))
         (ros (merge-pathnames "ros" dir))
         (seen (merge-pathnames "marker-path" dir))
         (launcher (asdf:system-relative-pathname "cl-repository-client" "roswell/cl-repo")))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (with-open-file (o ros :direction :output)
             (format o "#!/bin/sh~%~
                        printf '%s' \"${CL_REPO_TEST_MARKER:-}\" > '~a'~%~
                        case \"$FAKE_ROS_MODE\" in~%~
                          done) printf started > \"$CL_REPO_TEST_MARKER\"; printf done > \"$CL_REPO_TEST_MARKER\" ;;~%~
                          started) printf started > \"$CL_REPO_TEST_MARKER\" ;;~%~
                          fail) exit 3 ;;~%~
                        esac~%~
                        exit 0~%"
                     (uiop:native-namestring seen)))
           (uiop:run-program (list "chmod" "+x" (uiop:native-namestring ros)))
           (multiple-value-bind (out err code)
               (uiop:run-program
                ;; -u: an outer cl-repo test's marker would reach the fake
                ;; ros of a command that gets none (sync, run) (#286).
                (append (list "env" "-u" "CL_REPO_TEST_MARKER"
                              (format nil "PATH=~a:~a" (uiop:native-namestring dir)
                                            (uiop:getenv "PATH"))
                              (format nil "FAKE_ROS_MODE=~a" mode)
                              "CL_REPO_IMAGE=0"
                              (format nil "CL_REPO_IMAGE_DIR=~a" (uiop:native-namestring (merge-pathnames "images/" dir)))
                              "sh" (uiop:native-namestring launcher))
                        args)
                :ignore-error-status t :output :string :error-output :string)
             (declare (ignore out))
             (let ((path (uiop:read-file-string seen)))
               (values code err
                       (or (zerop (length path)) (not (probe-file path)))
                       (plusp (length path))))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest launcher-fails-test-without-completion-marker
  "roswell/cl-repo gives `cl-repo test` a fresh marker and fails an exit 0
   that left it \"started\" (#280); other commands get no marker."
  #-(or windows win32 mswindows)
  (progn
    (multiple-value-bind (code err gone marked) (%launcher-run "done" "test")
      (ok (eql code 0))
      (ok (zerop (length err)))
      (ok marked "test got a marker")
      (ok gone "the marker is removed"))
    (multiple-value-bind (code err gone) (%launcher-run "started" "--system" "x" "test")
      (ok (eql code 1))
      (ok (search "the test image exited before the test-op finished" err))
      (ok gone))
    (ok (eql 0 (%launcher-run "none" "test")) "no claim: cl-repo test --help and the like")
    (ok (eql 3 (%launcher-run "fail" "test")) "a failing exit code passes through")
    (multiple-value-bind (code err gone marked) (%launcher-run "none" "sync")
      (declare (ignore err gone))
      (ok (eql code 0))
      (ok (not marked) "sync gets no marker"))
    (ok (not (nth-value 3 (%launcher-run "none" "run" "--" "prove" "test")))
        "a test after -- is the command's"))
  #+(or windows win32 mswindows) (skip "the launcher test needs /bin/sh"))

(deftest checkout-shadows-installed-copy
  "PREPARE-TEST finds the project's systems in the checkout, not in an
   installed copy of the same system in the store (a stale store copy ran its
   own tests/ — or failed to find them — instead of the checkout's)."
  (with-asdf-state ()
    (let* ((dir (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "cl-repo-shadow-~D/" (random 1000000 (make-random-state t)))
                                  (uiop:temporary-directory))))
           (project (merge-pathnames "project/" dir))
           (store (merge-pathnames "systems/" dir))
           (installed (merge-pathnames "cl-repo-shadow-demo/1.0/" store)))
      (flet ((asd (where version)
               (ensure-directories-exist where)
               (with-open-file (o (merge-pathnames "cl-repo-shadow-demo.asd" where) :direction :output)
                 (format o "(defsystem \"cl-repo-shadow-demo\" :version ~S)" version))))
        (unwind-protect
             (progn
               (asd project "2.0")
               (asd installed "1.0")
               (let ((cl-repository-client/installer::*systems-root* store))
                 (cl-repository-client/project::prepare-test
                  :directory project :system "cl-repo-shadow-demo"))
               (let ((system (asdf:find-system "cl-repo-shadow-demo")))
                 (ok (equal "2.0" (asdf:component-version system)))
                 ;; Truenames: ASDF reports /private/var/... for macOS's /var/... temp dir.
                 (ok (uiop:subpathp (truename (asdf:system-source-file system))
                                    (truename project)))))
          (asdf:clear-system "cl-repo-shadow-demo")
          (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(deftest ql-entry-reference-ignores-qlot-dist-dates
  "A qlot qlfile.lock pins `ql yason` to the dist date ql-2025-06-22. That is not
   an OCI tag; installing it 404'd and sync tried to republish yason."
  (let ((ref (fdefinition 'cl-repository-client/project::ql-entry-reference)))
    (ok (string= "yason" (funcall ref "yason" "ql-2025-06-22")))
    (ok (string= "yason" (funcall ref "yason" nil)))
    (ok (string= "yason" (funcall ref "yason" "latest")))
    (ok (string= "yason:0.8.3" (funcall ref "yason" "0.8.3")))))

(defmacro with-stubbed-install ((calls &key fail-on fail-with) &body body)
  "Run BODY with cmd-install recording each reference in CALLS. A reference
   equal to FAIL-ON signals the condition FAIL-WITH builds."
  (let ((stub (gensym "STUB")))
    `(with-fixture (,stub function-stubs)
       (funcall ,stub 'cl-repository-client/commands::cmd-install
                (lambda (reference &rest keys)
                  (declare (ignore keys))
                  (push reference ,calls)
                  (when (equal reference ,fail-on)
                    (error (funcall ,fail-with)))
                  t))
       ,@body)))

(deftest install-or-publish-publishes-only-absent-packages
  (let ((iop (fdefinition 'cl-repository-client/project::install-or-publish)))
    (dolist (absent (list (lambda () (make-condition 'cl-oci-client/conditions:not-found-error
                                                     :status 404))
                          (lambda () (make-condition 'cl-oci-client/conditions:auth-error
                                                     :status 401))))
      (let ((calls '()) (published nil))
        (with-stubbed-install (calls :fail-on "foo:1.0" :fail-with absent)
          (funcall iop "foo:1.0" (lambda () (setf published t))))
        (ok published)
        (ok (equal '("foo" "foo:1.0") calls))))
    (testing "a registry outage is not a missing package"
      (let ((calls '()) (published nil))
        (ok (signals
             (with-stubbed-install (calls :fail-on "foo:1.0"
                                          :fail-with (lambda ()
                                                       (make-condition
                                                        'cl-oci-client/conditions:registry-error
                                                        :status 503)))
               (funcall iop "foo:1.0" (lambda () (setf published t))))
             'cl-oci-client/conditions:registry-error))
        (ng published)))
    (testing "an unrelated error propagates"
      (let ((calls '()) (published nil))
        (ok (signals
             (with-stubbed-install (calls :fail-on "foo"
                                          :fail-with (lambda () (make-condition 'simple-error
                                                                                :format-control "tls")))
               (funcall iop "foo" (lambda () (setf published t))))
             'simple-error))
        (ng published)))))

(deftest explicit-tag-p-reads-only-the-last-segment
  (let ((f (fdefinition 'cl-repository-client/commands::explicit-tag-p)))
    (ok (null (funcall f "yason")))
    (ok (funcall f "yason:0.8.3"))
    (ok (funcall f "ghcr.io/ns/yason@sha256:abc"))
    (ok (null (funcall f "localhost:5050/ns/yason")))))

(deftest install-or-publish-skips-oci-install-after-a-local-install
  "Without write access a publish installs the source locally; the bare-name
   OCI install after it would 404 again."
  (let ((iop (fdefinition 'cl-repository-client/project::install-or-publish))
        (calls '()))
    (with-stubbed-install (calls :fail-on "foo"
                                 :fail-with (lambda () (make-condition
                                                        'cl-oci-client/conditions:not-found-error
                                                        :status 404)))
      (let ((sym 'cl-repository-client/asdf-integration:configure-asdf-source-registry))
        (let ((orig (fdefinition sym)))
          (unwind-protect
               (progn
                 (setf (fdefinition sym) (lambda () nil))
                 (funcall iop "foo"
                          (lambda ()
                            (setf cl-repository-client/project::*installed-locally* t))))
            (setf (fdefinition sym) orig)))))
    (ok (equal '("foo") calls))))

(defmacro with-local-tree ((root) &body body)
  "ROOT: a fresh directory holding proj/ and the sibling foo/, deleted after BODY."
  `(let ((,root (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "cl-repo-local-~a-~a/" (get-universal-time) (random 100000))
                                  (uiop:temporary-directory)))))
     (unwind-protect
          (progn
            (ensure-directories-exist (merge-pathnames "proj/sub/" ,root))
            (ensure-directories-exist (merge-pathnames "foo/" ,root))
            ,@body)
       (uiop:delete-directory-tree ,root :validate t :if-does-not-exist :ignore))))

(deftest issue-304-local-path-resolves-against-the-qlfile-directory
  (with-local-tree (root)
    (let ((proj (merge-pathnames "proj/" root))
          (foo (truename (merge-pathnames "foo/" root))))
      (testing "../dir is the sibling checkout"
        (ok (equal foo (local-dependency-directory "../foo" proj)))
        (ok (equal foo (local-dependency-directory "../foo/" proj))))
      (testing "./dir and dir are inside the project"
        (let ((sub (truename (merge-pathnames "proj/sub/" root))))
          (ok (equal sub (local-dependency-directory "./sub" proj)))
          (ok (equal sub (local-dependency-directory "sub" proj)))))
      (testing "an absolute path is kept"
        (ok (equal foo (local-dependency-directory (namestring foo) proj))))
      (testing "a missing directory signals local-dependency-missing"
        (let ((c (handler-case (local-dependency-directory "../nope" proj)
                   (local-dependency-missing (c) c))))
          (ok (typep c 'local-dependency-missing))
          (ok (equal "../nope" (local-dependency-path c)))
          (ok (search "../nope" (princ-to-string c)))))
      (testing "use-value supplies another directory"
        (ok (equal foo (handler-bind ((local-dependency-missing
                                        (lambda (c) (declare (ignore c))
                                          (use-value (merge-pathnames "foo/" root)))))
                         (local-dependency-directory "../nope" proj))))))))

(deftest issue-304-qlfile-local-entry-syncs-the-sibling
  "`local foo ../foo` in proj/qlfile syncs <root>/foo/, not proj/foo/."
  (with-local-tree (root)
    (let ((proj (merge-pathnames "proj/" root))
          (synced '())
          (sym 'cl-repository-client/project::cmd-sync))
      (with-open-file (s (merge-pathnames "qlfile" proj) :direction :output)
        (format s "local foo ../foo~%"))
      (let ((orig (fdefinition sym)))
        (unwind-protect
             (progn
               (setf (fdefinition sym)
                     (lambda (&key directory &allow-other-keys) (push directory synced)))
               (cl-repository-client/project::sync-qlfile proj))
          (setf (fdefinition sym) orig)))
      (ok (equal (list (truename (merge-pathnames "foo/" root))) synced)))))

(deftest issue-304-registry-searches-the-local-checkout
  "The test image finds the `local` checkout: right after the project, ahead
   of installed copies; a missing one is left out."
  (with-local-tree (root)
    (let ((proj (merge-pathnames "proj/" root))
          (foo (truename (merge-pathnames "foo/" root))))
      (with-open-file (s (merge-pathnames "qlfile" proj) :direction :output)
        (format s "local foo ../foo~%local gone ../gone~%"))
      (with-open-file (s (merge-pathnames "qlfile" foo) :direction :output)
        (format s "local proj ../proj~%"))
      (let ((dirs (project-registry-directories proj)))
        (ok (uiop:pathname-equal proj (first dirs)))
        (ok (uiop:pathname-equal foo (second dirs)))
        (ok (notany (lambda (d) (search "gone" (namestring d))) dirs))
        (ok (= 1 (count foo dirs :test #'uiop:pathname-equal)))
        (ok (notany (lambda (d) (uiop:pathname-equal (truename proj) d)) (rest dirs)))))))

(deftest configure-registry-keeps-the-checkout-first
  "prepare-test re-prepended the install tree after register-project, so
   cl-repo test in http-protocol compiled an installed http-protocol 0.3.0
   instead of the checkout."
  (with-asdf-state ()
    (let* ((dir (uiop:ensure-directory-pathname
                 (format nil "~a/cl-repo-order-~36r/" (uiop:temporary-directory) (random (expt 36 6)))))
           (root (cl-repository-client/installer:systems-root)))
      (ensure-directories-exist dir)
      (ensure-directories-exist root)
      (unwind-protect
           (progn
             (cl-repository-client/project::register-project dir)
             (let ((before asdf:*source-registry-parameter*))
               (cl-repository-client/asdf-integration:configure-asdf-source-registry)
               (ok (equal before asdf:*source-registry-parameter*))
               (ok (uiop:pathname-equal
                    dir (uiop:ensure-directory-pathname
                         (second (find :tree (rest asdf:*source-registry-parameter*)
                                       :key (lambda (e) (and (consp e) (car e))))))))))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest project-registry-skips-leftover-qlot-trees
  "http-protocol's leftover .qlot/ made vom, cl-ppcre, ... resolve to Quicklisp
   copies, so cl-repo test reported them missing."
  (with-asdf-state ()
    (let* ((dir (uiop:ensure-directory-pathname
                 (format nil "~a/cl-repo-qlot-~36r/" (uiop:temporary-directory) (random (expt 36 6)))))
           (hidden (merge-pathnames ".qlot/dists/x/" dir)))
      (ensure-directories-exist hidden)
      (with-open-file (s (merge-pathnames "cl-repo-qlot-only.asd" hidden) :direction :output)
        (write-string "(defsystem \"cl-repo-qlot-only\")" s))
      (unwind-protect
           (progn
             (cl-repository-client/project::register-project dir)
             (ok (null (asdf:find-system "cl-repo-qlot-only" nil))))
        (asdf:clear-system "cl-repo-qlot-only")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest configure-registry-rescans-the-install-tree
  "0.27.1: once the install tree was registered, configure-asdf-source-registry
   no longer re-initialized, so a system installed during sync (rove) stayed
   invisible: \"cl-repo: system rove is not in the registry\"."
  (with-asdf-state ()
    (let* ((dir (uiop:ensure-directory-pathname
                 (format nil "~a/cl-repo-rescan-~36r/" (uiop:temporary-directory) (random (expt 36 6)))))
           (root (cl-repository-client/installer:systems-root))
           (pkg (merge-pathnames (format nil "cl-repo-rescan-demo/1.0.0-~36r/" (random (expt 36 6))) root)))
      (ensure-directories-exist dir)
      (ensure-directories-exist root)
      (unwind-protect
           (progn
             (cl-repository-client/project::register-project dir)
             ;; An install lands after the registry was scanned.
             (ensure-directories-exist pkg)
             (with-open-file (s (merge-pathnames "cl-repo-rescan-demo.asd" pkg) :direction :output)
               (write-string "(defsystem \"cl-repo-rescan-demo\")" s))
             (ng (asdf:find-system "cl-repo-rescan-demo" nil))
             (cl-repository-client/asdf-integration:configure-asdf-source-registry)
             ;; A fresh ASDF session, as the next cl-repo step has: test-op's own
             ;; session caches the NG lookup above (ASDF 3.3.7 on CI).
             (ok (let ((asdf/session:*asdf-session* nil))
                   (asdf:find-system "cl-repo-rescan-demo" nil))))
        (asdf:clear-system "cl-repo-rescan-demo")
        (uiop:delete-directory-tree (uiop:pathname-parent-directory-pathname pkg)
                                    :validate t :if-does-not-exist :ignore)
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest install-tree-prefers-the-newest-or-locked-version
  "ASDF takes the first .asd in a :tree (path order): with serdes-protocol 0.2.0
   and 0.2.2 installed, 0.2.0 won and mime-protocol 0.1.4 failed to read."
  (with-asdf-state ()
    (let* ((root (uiop:ensure-directory-pathname
                  (format nil "~a/cl-repo-versions-~36r/" (uiop:temporary-directory) (random (expt 36 6))))))
      (dolist (v '("0.2.0" "0.2.2" "0.10.1"))
        (let ((dir (merge-pathnames (format nil "cl-repo-multi-demo/~a/" v) root)))
          (ensure-directories-exist dir)
          (with-open-file (s (merge-pathnames "cl-repo-multi-demo.asd" dir) :direction :output)
            (format s "(defsystem \"cl-repo-multi-demo\" :version ~s)" v))))
      (flet ((resolved (locked)
               (asdf:initialize-source-registry
                `(:source-registry
                  ,@(cl-repository-client/asdf-integration:preferred-install-trees root locked)
                  (:tree ,(namestring root))
                  :ignore-inherited-configuration))
               (asdf:clear-system "cl-repo-multi-demo")
               (let ((asdf/session:*asdf-session* nil))
                 (asdf:component-version (asdf:find-system "cl-repo-multi-demo")))))
        (unwind-protect
             (progn
               (ok (equal "0.10.1" (resolved nil)) "newest, not the first in path order")
               (ok (equal "0.2.0" (resolved '(("cl-repo-multi-demo" . "0.2.0")))) "the locked version")
               (ok (equal "0.10.1" (resolved '(("cl-repo-multi-demo" . "9.9.9")))) "a lock naming no installed version"))
          (asdf:clear-system "cl-repo-multi-demo")
          (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))))

(deftest rescan-prefers-a-version-installed-later
  "The lisp-mcp launcher registers (:tree systems) itself; after lisp-source-protocol
   0.2.1 was installed next to 0.2.0, the rescan kept resolving 0.2.0."
  (with-asdf-state ()
    (let* ((root (uiop:ensure-directory-pathname
                  (format nil "~a/cl-repo-rescan-pref-~36r/" (uiop:temporary-directory) (random (expt 36 6)))))
           (cl-repository-client/installer::*systems-root* root)
           (cl-repository-client/asdf-integration:*locked-versions* nil))
      (flet ((install (v)
               (let ((dir (merge-pathnames (format nil "cl-repo-pref-demo/~a/" v) root)))
                 (ensure-directories-exist dir)
                 (with-open-file (s (merge-pathnames "cl-repo-pref-demo.asd" dir) :direction :output)
                   (format s "(defsystem \"cl-repo-pref-demo\" :version ~s)" v))))
             (resolved ()
               (asdf:clear-system "cl-repo-pref-demo")
               (let ((asdf/session:*asdf-session* nil))
                 (asdf:component-version (asdf:find-system "cl-repo-pref-demo")))))
        (unwind-protect
             (progn
               (install "0.2.0")
               (asdf:initialize-source-registry
                `(:source-registry (:tree ,(namestring root)) :ignore-inherited-configuration))
               (ok (equal "0.2.0" (resolved)))
               (install "0.2.1")
               (cl-repository-client/asdf-integration:configure-asdf-source-registry)
               (ok (equal "0.2.1" (resolved)) "the newer install wins after the rescan"))
          (asdf:clear-system "cl-repo-pref-demo")
          (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))))

(deftest sync-roots-cover-every-system-of-the-project
  (with-asdf-state ()
    (let* ((stamp (format nil "~(~36r~)" (random (expt 36 8))))
           (main (format nil "cl-repo-roots-~a" stamp))
           (other (format nil "cl-repo-roots-tools-~a" stamp))
           (dir (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "~a/" main) (uiop:temporary-directory)))))
      (ensure-directories-exist dir)
      (unwind-protect
           (progn
             (with-open-file (out (merge-pathnames (format nil "~a.asd" main) dir)
                                  :direction :output)
               (format out "(defsystem ~s)~%(defsystem ~s :depends-on (~s))~%(defsystem ~s)~%"
                       main (format nil "~a/agent" main) main (format nil "~a/tests" main)))
             (with-open-file (out (merge-pathnames (format nil "~a.asd" other) dir)
                                  :direction :output)
               (format out "(defsystem ~s)~%" other))
             (testing "every primary .asd, the directory's own first"
               (ok (equal (list main other)
                          (cl-repository-client/project::project-primary-systems dir))))
             (testing "the secondary systems that .asd defines"
               (asdf:load-asd (merge-pathnames (format nil "~a.asd" main) dir))
               (ok (equal (list (format nil "~a/agent" main) (format nil "~a/tests" main))
                          (cl-repository-client/project::project-secondary-systems main dir)))
               (ok (null (cl-repository-client/project::project-secondary-systems other dir)))))
        (dolist (name (list main (format nil "~a/agent" main) (format nil "~a/tests" main) other))
          (asdf:clear-system name))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest issue-398-a-named-system-walks-what-its-test-op-loads
  "cl-repository#398: the CI install names the system (`:system`), a local
   `cl-repo test` does not. The test systems the primary's test-op loads or
   runs only through :in-order-to, and their dependencies, are in both walks."
  (with-asdf-state ()
    (let* ((stamp (format nil "~(~36r~)" (random (expt 36 8))))
           (main (format nil "cl-repo-398-~a" stamp))
           (dep-a (format nil "cl-repo-398-dep-a-~a" stamp))
           (dep-b (format nil "cl-repo-398-dep-b-~a" stamp))
           (dir (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "~a/" main) (uiop:temporary-directory))))
           (systems (mapcar (lambda (s) (format nil "~a~a" main s))
                            '("" "/tests" "/async" "/async/tests" "/more" "/final"))))
      (ensure-directories-exist dir)
      (with-open-file (out (merge-pathnames (format nil "~a.asd" main) dir) :direction :output)
        (destructuring-bind (m tests async async-tests more final) systems
          (format out "(defsystem ~s :in-order-to ((test-op (load-op ~s ~s) (test-op ~s))))~%"
                  m tests async-tests more)
          (format out "(defsystem ~s :depends-on (~s))~%" tests m)
          (format out "(defsystem ~s :depends-on (~s))~%" async dep-a)
          (format out "(defsystem ~s :depends-on (~s))~%" async-tests async)
          (format out "(defsystem ~s :in-order-to ((test-op (load-op ~s))))~%" more final)
          (format out "(defsystem ~s :depends-on (~s))~%" final dep-b)))
      (push dir asdf:*central-registry*)
      (unwind-protect
           (multiple-value-bind (closure missing whole-missing)
               (let ((*standard-output* (make-broadcast-stream)))
                 (multiple-value-bind (closure missing)
                     (cl-repository-client/project::project-closure dir main nil)
                   (values closure missing
                           (nth-value 1 (cl-repository-client/project::project-closure
                                         dir nil nil)))))
             (ok (member (fourth systems) closure :test #'string=)
                 "the system the test-op loads is walked")
             (ok (member (sixth systems) closure :test #'string=)
                 "and the one a delegated test-op loads")
             (ok (subsetp (list dep-a dep-b) missing :test #'string=)
                 "their dependencies are found missing")
             (ok (equal (sort (copy-list missing) #'string<)
                        (sort (copy-list whole-missing) #'string<))
                 "the named system misses what the whole-project walk misses"))
        (setf asdf:*central-registry* (remove dir asdf:*central-registry*))
        (dolist (name systems)
          (asdf:clear-system name))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest reload-safety-of-loaded-systems
  (ok (not (cl-repository-client/project:reload-safe-system-p "cl+ssl"))
      "cl+ssl is listed: it opens cl-stack-ssl's libcrypto")
  (ok (cl-repository-client/project:reload-safe-system-p "alexandria") "pure Lisp")
  (let ((cl-repository-client/project:*reload-unsafe-systems* '("alexandria")))
    (ok (not (cl-repository-client/project:reload-safe-system-p "alexandria"))
        "the list is consulted by primary name")))

(deftest required-minimums-walk-the-dependency-closure
  (with-asdf-state ()
    (let* ((stamp (format nil "~(~36r~)" (random (expt 36 8))))
           (main (format nil "cl-repo-mins-~a" stamp))
           (dir (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "~a/" main) (uiop:temporary-directory))))
           (asd (merge-pathnames (format nil "~a.asd" main) dir)))
      (ensure-directories-exist dir)
      (unwind-protect
           (progn
             (with-open-file (out asd :direction :output)
               (format out "(defsystem ~s :depends-on ((:version \"alexandria\" \"99.0\") ~s))~%(defsystem ~s :depends-on ((:version \"alexandria\" \"98.0\")))~%"
                       main (format nil "~a/part" main) (format nil "~a/part" main)))
             (asdf:load-asd asd)
             (let ((mins (cl-repository-client/project::required-minimums (list main))))
               (ok (equal "99.0" (cdr (assoc "alexandria" mins :test #'string=)))
                   "the highest minimum across the closure")))
        (asdf:clear-system main)
        (asdf:clear-system (format nil "~a/part" main))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest older-native-system-is-reported-not-reloaded
  (let ((cl-repository-client/project:*reload-unsafe-systems* '("alexandria")))
    (cl-oci-client/pin:with-loaded-systems-pinned ()
      (ok (signals (cl-repository-client/project::ensure-loaded-at-least "alexandria" "999.0")
                   'cl-repository-client/project:client-runs-older-system)
          "an unsafe system the project needs newer is an error")
      (let ((c (handler-case (cl-repository-client/project::ensure-loaded-at-least "alexandria" "999.0")
                 (cl-repository-client/project:client-runs-older-system (e) e))))
        (ok (equal "999.0" (cl-repository-client/project:older-system-required-version c)))
        (ok (search "install.sh" (princ-to-string c)) "the report says how to fix it"))
      (ok (null (handler-bind ((cl-repository-client/project:client-runs-older-system #'continue))
                  (cl-repository-client/project::ensure-loaded-at-least "alexandria" "999.0")))
          "CONTINUE keeps the loaded copy")
      (ok (asdf:component-loaded-p (asdf:registered-system "alexandria")) "still loaded"))))

(deftest explicit-source-registry-keeps-trees-drops-inheritance
  "cl-repository#99: the project registry keeps the trees CL_SOURCE_REGISTRY
   names and never inherits the user's source-registry.conf.d."
  (let ((entries (cl-repository-client/project:explicit-source-registry-entries
                  "(:source-registry (:tree \"/w/a\") (:directory \"/w/b/\") (:tree \"rel/\") (:include \"/u/x.conf\") :inherit-configuration)")))
    (ok (equal entries '((:tree "/w/a/") (:directory "/w/b/")))))
  (ok (equal (cl-repository-client/project:explicit-source-registry-entries
              (substitute (uiop:inter-directory-separator) #\: "/w/a//:/w/b/:"))
             '((:tree "/w/a/") (:directory "/w/b/"))))
  (ok (null (cl-repository-client/project:explicit-source-registry-entries "")))
  (ok (null (cl-repository-client/project:explicit-source-registry-entries nil)))
  (let* ((project (uiop:ensure-directory-pathname "/p/proj/"))
         (form (cl-repository-client/project:source-registry-form
                (list project "/p/other/")
                :extra '((:tree "/w/a/")))))
    (ok (eq :ignore-inherited-configuration (car (last form))))
    (ok (not (member :inherit-configuration form)))
    (testing "explicit trees follow the project, before the other trees"
      (let ((trees (remove-if-not (lambda (e) (and (consp e) (eq (first e) :tree))) form)))
        (ok (equal (mapcar #'second trees) '("/p/proj/" "/w/a/" "/p/other/")))))))

(deftest sync-and-test-image-share-the-explicit-trees
  "REGISTER-PROJECT (sync, test-setup) carries CL_SOURCE_REGISTRY trees; the
   test image is started with that same parameter."
  (with-asdf-state ()
    (let* ((dir (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "cl-repo-99-~D/" (random 1000000 (make-random-state t)))
                                  (uiop:temporary-directory))))
           (side (merge-pathnames "side/" dir))
           (project (merge-pathnames "project/" dir)))
      (ensure-directories-exist side)
      (ensure-directories-exist project)
      (with-open-file (o (merge-pathnames "cl-repo-99-side.asd" side) :direction :output)
        (write-string "(defsystem \"cl-repo-99-side\" :version \"9.9.9\")" o))
      (unwind-protect
           (call-with-env "CL_SOURCE_REGISTRY"
                          (format nil "(:source-registry (:tree ~S) :inherit-configuration)"
                                  (namestring side))
                          (lambda ()
                            (cl-repository-client/project:register-project project)
                            (let ((param asdf/source-registry:*source-registry-parameter*))
                              (ok (member (list :tree (namestring side)) param :test #'equal))
                              (ok (not (member :inherit-configuration param))))
                            (ok (system-satisfied-p "cl-repo-99-side" "9.9.9"))))
        (asdf:clear-system "cl-repo-99-side")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest sbcl-startup-eval-follows-the-runtime-options
  "#130: the startup --eval goes after SBCL's runtime options; --script keeps
   its runtime implications and stays last. #166: ros starts with +Q, and a
   -Q of the user's comes later, so it still wins."
  (let ((f "F"))
    (flet ((start (&rest args) (cl-repository-client/project::lisp-startup "sbcl" f args)))
      (ok (equal (start "--script" "x.lisp")
                 '("--noinform" "--disable-ldb" "--lose-on-corruption" "--end-runtime-options"
                   "--eval" "F" "--script" "x.lisp")))
      (ok (equal (start "--dynamic-space-size" "4GB" "--noinform" "--script" "x.lisp" "a")
                 '("--dynamic-space-size" "4GB" "--noinform" "--disable-ldb"
                   "--lose-on-corruption" "--end-runtime-options"
                   "--eval" "F" "--script" "x.lisp" "a")))
      (ok (equal (start "--noinform" "--non-interactive" "--eval" "(x)")
                 '("--noinform" "--eval" "F" "--non-interactive" "--eval" "(x)")))
      (ok (equal (start "--core" "c.core" "--end-runtime-options" "--load" "y")
                 '("--core" "c.core" "--end-runtime-options" "--eval" "F" "--load" "y")))
      (ok (equal (start "--non-interactive") '("--eval" "F" "--non-interactive")))
      (ok (equal (start) '("--eval" "F"))))
    (ok (equal (cl-repository-client/project::lisp-startup "/usr/local/bin/sbcl" f '("--script" "x"))
               (cl-repository-client/project::lisp-startup "sbcl" f '("--script" "x")))
        "a path to sbcl is sbcl")
    (ok (equal (cl-repository-client/project::lisp-startup "ros" f '("run"))
               '("+Q" "-e" "F" "run")))
    (ok (equal (cl-repository-client/project::lisp-startup "ros" f '("-Q" "-l" "x.lisp"))
               '("+Q" "-e" "F" "-Q" "-l" "x.lisp"))
        "the user's -Q comes after the +Q")))

#+sbcl
(deftest run-script-stdout-is-the-script-only
  "#130 + #121: `cl-repo run -- sbcl --script FILE` with the real startup form.
   stdout carries only the script's output (no banner), ASDF and the project
   registry are set up, and fasls go to cl-repo's own root."
  (let* ((dir (uiop:ensure-directory-pathname
               (format nil "~a/cl-repo-130-~36r/" (uiop:temporary-directory) (random (expt 36 6)))))
         (script (merge-pathnames "s.lisp" dir)))
    (ensure-directories-exist dir)
    (with-open-file (o script :direction :output)
      (write-string "(format t \"out ~a~%\" (namestring (asdf:apply-output-translations \"/x/y.fasl\")))" o))
    (unwind-protect
         (let* ((form (cl-repository-client/project::run-startup-form dir))
                (args (cl-repository-client/project::lisp-startup
                       "sbcl" form
                       (list "--core" (uiop:native-namestring sb-ext:*core-pathname*)
                             "--script" (uiop:native-namestring script))))
                (out (uiop:run-program (cons (uiop:native-namestring sb-ext:*runtime-pathname*) args)
                                       :output :string :error-output nil
                                       :ignore-error-status t)))
           (ok (eql 0 (search "out " out)) "the script's line comes first")
           (ok (search "/common-lisp/cl-repo/" out) "cl-repo's fasl root")
           (ok (not (search "This is SBCL" out)) "no banner"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest output-translations-form-reads-without-asdf
  "#121: the child form prints and reads back with standard syntax."
  (let ((form (cl-repository-client/asdf-integration:output-translations-form)))
    (ok (equal form (with-standard-io-syntax
                      (read-from-string (prin1-to-string form)))))
    (ok (search "fasl-key.lisp" (prin1-to-string form))
        "#408: the child loads roswell/fasl-key.lisp for its own key")))

(defun %fasl-key (identifier build)
  "roswell/fasl-key.lisp's FASL-KEY for an injected IDENTIFIER and BUILD."
  (cl-repository-client/asdf-integration:fasl-key) ; loads the file
  (funcall (find-symbol "FASL-KEY" "CL-REPO-FASL-KEY") identifier build))

(deftest issue-408-fasl-key-names-the-build
  "cl-repository#408: Homebrew's and Roswell's ECL 26.5.5 had one fasl
   directory, and one loaded the other's fasls (two libecl, abort in
   GC_init). The key is the implementation identifier plus a hash of the
   build: two builds of one version differ, one build keeps its key, and the
   Lisp stays readable at the front."
  (let ((*features* (set-difference *features* '(:swank :slynk))))
    (let* ((id "ecl-26.5.5-unknown-macosx-arm64")
           (brew (%fasl-key id "/opt/homebrew/Cellar/ecl/26.5.5/lib/ecl-26.5.5/"))
           (ros (%fasl-key id "/Users/u/.roswell/impls/arm64/darwin/ecl/26.5.5/lib/ecl-26.5.5/")))
      (ok (string/= brew ros) (format nil "two builds, two keys (~a, ~a)" brew ros))
      (ok (equal brew (%fasl-key id (copy-seq "/opt/homebrew/Cellar/ecl/26.5.5/lib/ecl-26.5.5/")))
          "one build, one key")
      (dolist (key (list brew ros))
        (ok (and (= (length key) (+ (length id) 9))
                 (uiop:string-prefix-p (concatenate 'string id "-") key)
                 (every (lambda (c) (find c "0123456789abcdef")) (subseq key (1+ (length id)))))
            (format nil "~a: the identifier, then 8 hex digits" key))))
    (ok (equal "sbcl-2.6.11-macosx-arm64" (%fasl-key "sbcl-2.6.11-macosx-arm64" nil))
        "no build identity: the identifier alone")
    (let ((key (cl-repository-client/asdf-integration:fasl-key)))
      (ok (equal key (cl-repository-client/asdf-integration:fasl-key)) "stable in one image")
      #-ecl
      (progn
        (ok (equal key (uiop:implementation-identifier))
            "SBCL, CCL, ABCL keep their old directory")
        (ok (uiop:pathname-equal (funcall (find-symbol "FASL-ROOT" "CL-REPO-FASL-KEY"))
                                 (uiop:xdg-cache-home "common-lisp" "cl-repo" :implementation))
            "the same fasl root as before"))
      #+ecl
      (ok (/= (length key) (length (uiop:implementation-identifier))) "ECL: build hash added"))))

(deftest issue-439-debugger-fasls-are-separate
  "Swank and Slynk may load after cl-repo installs the child's translations."
  (unless (uiop:getenvp "ASDF_OUTPUT_TRANSLATIONS")
    (with-asdf-state ()
      (let ((*features* (set-difference *features* '(:quicklisp :swank :slynk)))
            (file (merge-pathnames "handler.fasl" (uiop:temporary-directory))))
        (eval (cl-repository-client/asdf-integration:output-translations-form))
        (flet ((output (&rest extra)
                 (let ((*features* (append extra *features*)))
                   (asdf:apply-output-translations file))))
          (let ((plain (output)) (swank (output :swank))
                (slynk (output :slynk)) (both (output :swank :slynk)))
            (ok (= 4 (length (remove-duplicates (list plain swank slynk both)
                                                :test #'uiop:pathname-equal))))
            (ok (uiop:pathname-equal both (output :slynk :swank)))
            (ok (uiop:pathname-equal plain (output)))
            (ok (uiop:pathname-equal swank (asdf:apply-output-translations swank))
                "An already translated output stays put")))))))

(defun %ecl-fasl-root (program rest)
  "(root library-directory): the fasl root an ECL started by PROGRAM REST
   (as `cl-repo run` starts it) gives a file, and that ECL's library
   directory. NIL when the probe printed nothing."
  (let* ((out (%run-startup-probe
               program
               (append rest
                       (list (if (equal program "ros") "-e" "-eval")
                             "(progn (format t \"~&CLREPO-408 ~a|~a~%\" (namestring (asdf:apply-output-translations \"/x/y.lisp\")) (funcall (find-symbol \"GET-LIBRARY-PATHNAME\" \"SI\"))) (finish-output) (uiop:quit 0))"))))
         (at (search "CLREPO-408 " out))
         (line (and at (subseq out (+ at 11) (or (position #\Newline out :start at) (length out)))))
         (bar (and line (position #\| line))))
    (and bar (list (subseq line 0 bar) (subseq line (1+ bar))))))

#-windows
(deftest issue-408-two-ecl-builds-two-fasl-roots
  "cl-repository#408, end to end: `cl-repo run -- ecl` (the ECL on PATH,
   Homebrew here) and `cl-repo ros -L ecl` (Roswell's) put fasls under
   their own <identifier>-<hash>/ directory. Skipped when neither is here."
  (let* ((path-ecl (zerop (nth-value 2 (uiop:run-program '("sh" "-c" "command -v ecl")
                                                         :output nil :error-output nil
                                                         :ignore-error-status t))))
         (probes (append (when path-ecl
                           (list (cons "ecl" (%ecl-fasl-root "ecl" '()))))
                         (when (%ros-has-impl-p "ecl")
                           (list (cons "ros -L ecl" (%ecl-fasl-root "ros" '("-L" "ecl"))))))))
    (if (null probes)
        (skip "no ECL on PATH or in Roswell")
        (progn
          (loop for (label . probe) in probes
                for root = (first probe)
                for dir = (and root (search "/cl-repo/" root)
                               (subseq root (+ (search "/cl-repo/" root) 9)))
                for key = (and dir (subseq dir 0 (position #\/ dir)))
                do (ok (and key (uiop:string-prefix-p "ecl-" key)
                            (every (lambda (c) (find c "0123456789abcdef"))
                                   (subseq key (max 0 (- (length key) 8)))))
                       (format nil "~a: ecl-<…>-<build hash> (~a)" label root)))
          (when (and (= 2 (length probes)) (every #'cdr probes))
            (destructuring-bind ((root-a lib-a) (root-b lib-b)) (mapcar #'cdr probes)
              (if (equal lib-a lib-b)
                  (ok (equal root-a root-b) (format nil "one ECL build, one root (~a)" lib-a))
                  (ok (string/= root-a root-b)
                      (format nil "two ECL builds, two roots (~a, ~a)" root-a root-b)))))))))

(defun %wait-or-kill (process seconds)
  "Wait up to SECONDS for PROCESS; stop it if it still runs (#514: children
   that never exit hung the suite on Windows). True when it exited by itself."
  (loop repeat (* 10 seconds) while (uiop:process-alive-p process) do (sleep 0.1))
  (let ((finished (not (uiop:process-alive-p process))))
    (unless finished
      (uiop:terminate-process process :urgent t))
    (uiop:wait-process process)
    finished))

(defun %program-output (argv seconds &key (error-output nil))
  "ARGV's standard output as a string, its standard input closed; NIL when
   it does not finish within SECONDS (#514). Signals when ARGV cannot start."
  (uiop:with-temporary-file (:pathname log :keep nil)
    (let ((process (uiop:launch-program argv :input nil :output log :if-output-exists :supersede
                                             :error-output error-output)))
      (and (%wait-or-kill process seconds)
           (uiop:read-file-string log)))))

(defun %race-system (dir files)
  "Write DIR/cl-repo-race-162.asd, a serial system of FILES tiny files."
  (ensure-directories-exist dir)
  (dotimes (i files)
    (with-open-file (o (merge-pathnames (format nil "f~d.lisp" i) dir)
                       :direction :output :if-exists :supersede)
      (format o "(defpackage :cl-repo-race-162-~d (:use :cl)) (in-package :cl-repo-race-162-~d) (defun f (x) (1+ x))~%"
              i i)))
  (with-open-file (o (merge-pathnames "cl-repo-race-162.asd" dir)
                     :direction :output :if-exists :supersede)
    (format o "(defsystem \"cl-repo-race-162\" :serial t :components (~{(:file \"f~d\")~^ ~}))~%"
            (loop for i below files collect i))))

#+sbcl
(deftest issue-162-parallel-images-compile-into-the-shared-cache
  "cl-repository#162: two cl-repo runs that compile the same files into the
   shared fasl root (~/.cache/common-lisp/cl-repo/<impl>/) kill each
   other's load: \"Couldn't load …fasl: file does not exist\". Here three
   images started as cl-repo test starts its fresh image (TEST-IMAGE-COMMAND,
   the TEST-IMAGE-FORMS before the project load) and three started as
   `cl-repo run -- sbcl` (RUN-STARTUP-FORM) force-load one 120-file system
   twenty times each, all at once. Every one must load it every time.
   UIOP 3.3.1 COMPILE-FILE* deletes the fasl before it renames the staging
   file over it and then takes its TRUENAME, so another image's delete
   lands in that window; seeding *RANDOM-STATE* alone does not close it.
   On 0.27.33 a run of this has a few failed loads (it is a race: a lucky
   run can pass)."
  (let ((command (cl-repository-client/project::test-image-command)))
    (if (null command)
        (skip "needs an SBCL whose core is a separate file")
        (let* ((dir (uiop:ensure-directory-pathname
                     (format nil "~a/cl-repo-162-~36r/" (uiop:temporary-directory)
                             (random (expt 36 6) (make-random-state t)))))
               (asd (merge-pathnames "cl-repo-race-162.asd" dir))
               (work (with-standard-io-syntax
                         (format nil "(progn (setf *compile-verbose* nil *compile-print* nil) (asdf:load-asd ~s) (let ((fails 0)) (dotimes (i 20) (handler-case (asdf:load-system \"cl-repo-race-162\" :force t) (error (e) (incf fails) (format t \"~~&RACE-FAIL ~~a~~%\" e)))) (format t \"~~&RACE-DONE ~~d~~%\" fails)))"
                                 asd)))
               (test-image (append command
                                   (loop for form in (butlast (cl-repository-client/project::test-image-forms
                                                               "cl-repo-race-162" nil nil)
                                                              2)
                                         append (list "--eval" form))
                                   (list "--eval" work)))
               (run-image (cons (uiop:native-namestring sb-ext:*runtime-pathname*)
                                (cl-repository-client/project::lisp-startup
                                 "sbcl" (cl-repository-client/project::run-startup-form dir)
                                 (list "--core" (uiop:native-namestring sb-ext:*core-pathname*)
                                       "--noinform" "--non-interactive" "--no-sysinit" "--no-userinit"
                                       "--eval" work))))
               (images (list test-image run-image test-image run-image test-image run-image))
               (logs (loop for i below (length images)
                           collect (merge-pathnames (format nil "image-~d.log" i) dir))))
          (%race-system dir 120)
          (unwind-protect
               (let* ((processes (loop for argv in images
                                       for log in logs
                                       collect (uiop:launch-program argv :input nil :output log
                                                                         :if-output-exists :supersede
                                                                         :error-output nil)))
                      (finished (mapcar (lambda (p) (%wait-or-kill p 900)) processes))
                      (outputs (mapcar #'uiop:read-file-string logs))
                      (failures (loop for out in outputs
                                      for start = 0
                                      append (loop for at = (search "RACE-FAIL" out :start2 start)
                                                   while at
                                                   collect (subseq out at (min (length out) (+ at 140)))
                                                   do (setf start (1+ at))))))
                 (ok (every #'identity finished) "every image exited within 15 minutes")
                 (ok (every (lambda (out) (search "RACE-DONE" out)) outputs)
                     "every image ran its twenty loads")
                 (ok (null failures)
                     (format nil "no load failed (~d failed: ~{~a~^ | ~})"
                             (length failures) (subseq failures 0 (min 3 (length failures))))))
            (uiop:delete-directory-tree (uiop:ensure-directory-pathname
                                         (asdf:apply-output-translations dir))
                                        :validate t :if-does-not-exist :ignore)
            (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(deftest every-image-cl-repo-starts-takes-the-fasl-lock
  "cl-repository#162: the test image loads roswell/fasl-lock.lisp before its
   source registry (so before anything compiles), and so does the startup
   form of `cl-repo run`."
  (let ((lock (cl-repository-client/asdf-integration:fasl-lock-form))
        (forms (cl-repository-client/project:fresh-image-setup-forms nil)))
    (ok lock "this client has roswell/fasl-lock.lisp")
    (let ((at (position (cl-repository-client/project::with-portable-print-syntax
                            (format nil "~S" lock))
                        forms :test #'equal))
          (registry (position-if (lambda (f)
                                   (search "initialize-source-registry" f :test #'char-equal))
                                 forms)))
      (ok (and at registry (< at registry))
          (format nil "test image: before the source registry (~a, ~a)" at registry)))
    (let ((dir (uiop:ensure-directory-pathname
                (format nil "~a/cl-repo-162f-~36r/" (uiop:temporary-directory)
                        (random (expt 36 6) (make-random-state t))))))
      (ensure-directories-exist dir)
      (unwind-protect
          (ok (search "CL-REPO-FASL-LOCK" (cl-repository-client/project::run-startup-form dir))
              "run startup form")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(defparameter *checkout-abcl-jna*
  (merge-pathnames "../../roswell/abcl-jna.lisp"
                   (uiop:pathname-directory-pathname
                    #.(or *compile-file-truename* *load-truename*)))
  "roswell/abcl-jna.lisp of this checkout. Not through ASDF: after the
   registry tests above, cl-repository-client may resolve to an installed
   client.")

(deftest every-abcl-image-cl-repo-starts-gets-jna
  "cl-repository#403: on ABCL the test image and `cl-repo run` load
   roswell/abcl-jna.lisp and call ENSURE-JNA before the source registry (so
   before cffi-abcl loads); other Lisps skip it at run time."
  (ok (probe-file *checkout-abcl-jna*) "this checkout has roswell/abcl-jna.lisp")
  (let ((form (cl-repository-client/asdf-integration:abcl-jna-form *checkout-abcl-jna*)))
    (ok (search "(MEMBER :ABCL *FEATURES*)" (prin1-to-string form))
        "guarded by the :abcl feature at run time")
    (ok (search "abcl-jna.lisp" (prin1-to-string form)) "loads the file")
    (ok (null (eval form)) "no-op off ABCL"))
  (let ((jna (cl-repository-client/asdf-integration:abcl-jna-form)))
    (if (null jna)
        (skip "the cl-repository-client registered here has no roswell/abcl-jna.lisp")
        (let ((forms (cl-repository-client/project:fresh-image-setup-forms nil)))
          (let ((at (position (cl-repository-client/project::with-portable-print-syntax
                                (format nil "~S" jna))
                              forms :test #'equal))
                (registry (position-if (lambda (f)
                                         (search "initialize-source-registry" f :test #'char-equal))
                                       forms)))
            (ok (and at registry (< at registry))
                (format nil "test image: before the source registry (~a, ~a)" at registry)))
          (let ((dir (uiop:ensure-directory-pathname
                      (format nil "~a/cl-repo-403-~36r/" (uiop:temporary-directory)
                              (random (expt 36 6) (make-random-state t))))))
            (ensure-directories-exist dir)
            (unwind-protect
                 (let ((run (cl-repository-client/project::run-startup-form dir)))
                   (ok (search "abcl-jna.lisp\"" run) "run startup form loads it")
                   (ok (< (search "ENSURE-JNA" run) (search "INITIALIZE-SOURCE-REGISTRY" run))
                       "run startup form: before the source registry"))
              (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))))

(deftest abcl-jna-finds-and-names-the-jar
  "cl-repository#403: roswell/abcl-jna.lisp's portable part: CLASSPATH
   entries that exist, the cache and ~/.m2 candidates, the Maven Central URL."
  (let* ((file *checkout-abcl-jna*)
         (dir (uiop:ensure-directory-pathname
               (format nil "~a/cl-repo-403b-~36r/" (uiop:temporary-directory)
                       (random (expt 36 6) (make-random-state t)))))
         (jar (merge-pathnames "jna.jar" dir)))
    (load file :verbose nil :print nil)
    (ensure-directories-exist dir)
    (with-open-file (o jar :direction :output :if-exists :supersede)
      (write-line "x" o))
    (unwind-protect
         (flet ((f (name) (find-symbol name "CL-REPO-ABCL-JNA")))
           (if (uiop:os-windows-p)
               (skip "a Windows path has a colon of its own")
               (ok (equal (funcall (f "CLASSPATH-ENTRIES")
                                   (format nil "/no/such.jar:~a::" (namestring jar)) nil)
                          (list (namestring (truename jar))))
                   "existing entries only, colon-separated"))
           (ok (equal (funcall (f "CLASSPATH-ENTRIES")
                               (format nil "C:/no/such.jar;~a" (namestring jar)) t)
                      (list (namestring (truename jar))))
               "semicolon-separated on Windows")
           (ok (null (funcall (f "CLASSPATH-ENTRIES") nil nil)) "no CLASSPATH")
           (let ((candidates (funcall (f "JNA-JAR-CANDIDATES") "5.14.0")))
             (ok (search "common-lisp/cl-repo/jna/jna-5.14.0.jar" (namestring (first candidates)))
                 "cl-repo's cache first")
             (ok (search ".m2/repository/net/java/dev/jna/jna/5.14.0/jna-5.14.0.jar"
                         (namestring (second candidates)))
                 "then Maven's local repository"))
           (ok (equal (funcall (f "JNA-URL") "5.14.0")
                      "https://repo1.maven.org/maven2/net/java/dev/jna/jna/5.14.0/jna-5.14.0.jar")
               "Maven Central URL, version directory matches the jar"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun %probe-project ()
  "A temp project directory with one system, cl-repo-190-probe. → the directory."
  (let ((dir (uiop:ensure-directory-pathname
              (format nil "~a/cl-repo-190-~36r/" (uiop:temporary-directory)
                      (random (expt 36 6) (make-random-state t))))))
    (ensure-directories-exist dir)
    (with-open-file (o (merge-pathnames "cl-repo-190-probe.asd" dir)
                       :direction :output :if-exists :supersede)
      (write-line "(defsystem \"cl-repo-190-probe\" :version \"0.0.1\")" o))
    dir))

(deftest issue-190-startup-forms-have-no-sbcl-only-syntax
  "cl-repository#190, #203: the startup form of `cl-repo run` and the test
   image's forms were printed readably, so SBCL wrote each base-string (every
   namestring) as #A((n) BASE-CHAR . \"…\"), which ECL, CCL and ABCL cannot
   read. They print strings as \"…\" now, and read back to the same form."
  (let ((dir (%probe-project)))
    (unwind-protect
        (let ((run (cl-repository-client/project::run-startup-form dir))
              (image (append (cl-repository-client/project:fresh-image-setup-forms nil)
                             (cl-repository-client/project::test-image-forms "x" nil nil))))
          (ok (not (search "#A" run)) "run startup form: no #A")
          (ok (every (lambda (f) (not (search "#A" f))) image) "test image forms: no #A")
          (ok (search "fasl-lock.lisp\"" run) "the fasl lock path is a plain string")
          (ok (search (format nil "~s" (namestring dir)) run)
              "the project tree is a plain string")
          (ok (with-standard-io-syntax
                  (let ((*read-eval* nil))
                    (consp (read-from-string run))))
              "reads back under standard syntax"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))
  (let ((base (coerce "/a \"b\"\\c/" 'simple-base-string)))
    (ok (equal "\"/a \\\"b\\\"\\\\c/\""
               (cl-repository-client/project::with-portable-print-syntax
                   (format nil "~s" base)))
        "a base-string prints as an escaped string literal")))

(defun %run-startup-probe (program rest)
  "Run PROGRAM with the startup form of `cl-repo run` for a probe project, as
   LISP-STARTUP builds it, then REST (the user's options, which print the
   probe line). → its output, stdout and stderr together."
  (let ((dir (%probe-project)))
    (unwind-protect
        (uiop:run-program (cons program
                                (cl-repository-client/project::lisp-startup
                                 program (cl-repository-client/project::run-startup-form dir)
                                 rest))
                          :output :string :error-output :output :input nil
                          :ignore-error-status t)
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defparameter *probe-form*
  "(progn (format t \"~&CLREPO-190 ~a ~a~%\" (lisp-implementation-type) (if (asdf:find-system \"cl-repo-190-probe\" nil) \"found\" \"missing\")) (finish-output) (uiop:quit 0))"
  "The user's form in the cross-implementation probes: it runs after the
   startup form, so ASDF and the project registry are there.")

(defun %ros-has-impl-p (impl)
  "True when Roswell is on PATH and has IMPL (ccl-bin, abcl-bin) installed."
  (let ((out (ignore-errors
               (uiop:run-program '("ros" "list" "installed") :output :string
                                                             :error-output nil
                                                             :ignore-error-status t))))
    (and out (search (format nil "~a/" impl) out))))

#-windows
(deftest issue-190-203-other-lisps-read-the-startup-form
  "cl-repository#190 (`cl-repo run -- ecl`) and #203 (`cl-repo ros -L
   ccl-bin` / `-L abcl-bin`): each Lisp found here reads and runs the startup
   form an SBCL client writes, and then finds the project's system. A Lisp
   that is not installed is skipped."
  (flet ((on-path-p (program)
           (zerop (nth-value 2 (uiop:run-program (list "sh" "-c" (format nil "command -v ~a" program))
                                                 :output nil :error-output nil
                                                 :ignore-error-status t))))
         (check (label program rest)
           (let* ((out (%run-startup-probe program rest))
                  (at (search "CLREPO-190" out))
                  (line (and at (subseq out at (or (position #\Newline out :start at)
                                                   (length out))))))
             (ok (and line (search " found" line))
                 (format nil "~a runs the startup form and finds the project (~a)"
                         label (or line (subseq out (max 0 (- (length out) 600)))))))))
    (if (on-path-p "ecl")
        (check "ecl" "ecl" (list "-eval" *probe-form*))
        (skip "ecl: not on PATH"))
    (if (on-path-p "abcl")
        (check "abcl" "abcl" (list "--noinform" "--eval" *probe-form*))
        (skip "abcl: not on PATH"))
    (dolist (impl '("ccl-bin" "abcl-bin"))
      (if (%ros-has-impl-p impl)
          (check (format nil "ros -L ~a" impl) "ros" (list "-L" impl "-e" *probe-form* "-q"))
          (skip (format nil "ros -L ~a: not installed" impl))))))

(defun %scratch-dir (tag)
  "A fresh directory under the temporary directory, named after TAG."
  (let ((dir (uiop:ensure-directory-pathname
              (format nil "~a/cl-repo-~a-~36r/" (uiop:temporary-directory) tag
                      (random (expt 36 6) (make-random-state t))))))
    (ensure-directories-exist dir)
    dir))

(defun %shadow-store (root)
  "An install tree ROOT shaped like the store of cl-repository#430: c430 1.1
   in its own install, c430-examples a provides link to it, and an old
   c430-grovel 1.0 install that also carries c430.asd and c430-examples.asd
   (a whole old checkout). c430-inferred 1.1 is a package-inferred system:
   its c430-inferred/main is found by ASDF's own search, not by an .asd."
  (flet ((asd (dir name version)
           (%write-file (merge-pathnames (format nil "~a~a.asd" dir name) root)
                        (format nil "(defsystem ~s :version ~s)" name version))))
    (asd "c430/1.1/" "c430" "1.1")
    (asd "c430/1.1/" "c430-examples" "1.1")
    (asd "c430-grovel/1.0/" "c430-grovel" "1.0")
    (asd "c430-grovel/1.0/" "c430" "1.0")
    (asd "c430-grovel/1.0/" "c430-examples" "1.0")
    (%write-file (merge-pathnames "c430-inferred/1.1/c430-inferred.asd" root)
                 "(defsystem \"c430-inferred\" :version \"1.1\" :class :package-inferred-system :depends-on (\"c430-inferred/main\"))")
    (%write-file (merge-pathnames "c430-inferred/1.1/main.lisp" root)
                 "(defpackage :c430-inferred/main (:use :cl))")
    (uiop:run-program (list "ln" "-s" (uiop:native-namestring (merge-pathnames "c430/" root))
                            (uiop:native-namestring (merge-pathnames "c430-examples" root))))
    root))

(defparameter *version-probe-form*
  "(progn (asdf:load-system \"c430-inferred\") (format t \"~&CLREPO-430~{ ~a=~a~}~%\" (loop for s in '(\"c430\" \"c430-examples\" \"c430-grovel\" \"c430-inferred\") collect s collect (asdf:component-version (asdf:find-system s)))) (finish-output) (uiop:quit 0))"
  "Loads the package-inferred c430-inferred, then prints the version each
   c430 system of %SHADOW-STORE loads as.")

#-windows
(deftest issue-430-every-lisp-loads-the-locked-install
  "cl-repository#430: CCL children of `cl-repo ros` loaded cffi from a stale
   cffi-grovel/0.24.1/cffi.asd, SBCL from cffi's locked install: the two
   ASDFs scan the store differently, and the own-install table was computed
   in the SBCL client only. Each Lisp now loads the locked install of every
   locked system, whatever its own scan finds first. An unlocked system
   keeps its own install."
  (let* ((tmp (%scratch-dir "430"))
         (root (%shadow-store (merge-pathnames "systems/" tmp)))
         (project (merge-pathnames "project/" tmp)))
    (%write-file (merge-pathnames "cl-repo.lock" project)
                 "((:system \"c430\" :version \"1.1\" :index-digest \"sha256:0\")
 (:system \"c430-examples\" :version \"1.1\" :index-digest \"sha256:0\")
 (:system \"c430-inferred\" :version \"1.1\" :index-digest \"sha256:0\"))")
    (unwind-protect
         (let* ((cl-repository-client/installer::*systems-root* root)
                ;; the SBCL client's own scan saw no shadowing (#430)
                (cl-repository-client/asdf-integration:*own-copies* '())
                (form (cl-repository-client/project::run-startup-form project :debugger nil)))
           (dolist (impl '("sbcl-bin" "ccl-bin"))
             (if (%ros-has-impl-p impl)
                 (let* ((out (uiop:run-program
                              (cons "ros" (cl-repository-client/project::lisp-startup
                                           "ros" form (list "-L" impl "-e" *version-probe-form* "-q")))
                              :output :string :error-output :output :input nil
                              :ignore-error-status t))
                        (at (search "CLREPO-430" out))
                        (line (and at (subseq out at (position #\Newline out :start at)))))
                   (ok (equal line "CLREPO-430 c430=1.1 c430-examples=1.1 c430-grovel=1.0 c430-inferred=1.1")
                       (format nil "ros -L ~a: ~a" impl
                               (or line (subseq out (max 0 (- (length out) 600)))))))
                 (skip (format nil "ros -L ~a: not installed" impl)))))
      (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore))))

(defun %switch-store (root)
  "Installs for cl-repository#431 under ROOT: c431-dep 2.0 (its macro
   DEP-VALUE expands to 2), an old copy of c431-dep in c431-old/1.0/ (1),
   and c431-user, whose USER-VALUE expands DEP-VALUE. → (new old user), the
   three install directories."
  (flet ((dep (dir value)
           (%write-file (merge-pathnames "c431-dep.asd" dir)
                        "(defsystem \"c431-dep\" :components ((:file \"dep\")))")
           (%write-file (merge-pathnames "dep.lisp" dir)
                        (format nil "(defpackage :c431-dep (:use :cl) (:export #:dep-value)) (in-package :c431-dep) (defmacro dep-value () ~d)" value))
           dir))
    (let ((user (merge-pathnames "c431-user/1.0/" root)))
      (%write-file (merge-pathnames "c431-user.asd" user)
                   "(defsystem \"c431-user\" :depends-on (\"c431-dep\") :components ((:file \"user\")))")
      (%write-file (merge-pathnames "user.lisp" user)
                   "(defpackage :c431-user (:use :cl)) (in-package :c431-user) (defun user-value () (c431-dep:dep-value))")
      (list (dep (merge-pathnames "c431-dep/2.0/" root) 2)
            (dep (merge-pathnames "c431-old/1.0/" root) 1)
            user))))

(defun %switch-run (impl cache dep user load &key client)
  "Start `ros -L IMPL` as cl-repo starts a child (ASDF, cl-repo's fasl root
   under the XDG cache CACHE, the fasl lock), with a registry of the install
   directories DEP and USER, load the system LOAD and print USER-VALUE when
   c431-user is loaded. Return the CLREPO-431 line or fail with the child's output."
  (let ((forms (list "(require \"asdf\")"
                     ;; :INPUT NIL does not prevent a debugger reading /dev/tty.
                     "(setf *debugger-hook* (lambda (c h) (declare (ignore h))
                         (ignore-errors (format *error-output* \"~&Unhandled: ~A~%\" c)
                                        (finish-output *error-output*))
                         (uiop:quit 1)))"
                     (with-standard-io-syntax
                         (let ((*print-readably* nil))
                           (prin1-to-string
                            `(progn
                               ,(cl-repository-client/asdf-integration:output-translations-form)
                               ,@(when client
                                   '((uiop:symbol-call :cl-repo-fasl-key :initialize-client-output-translations)))
                               ,(cl-repository-client/asdf-integration:fasl-lock-form)))))
                     (format nil "(asdf:initialize-source-registry '(:source-registry (:directory ~s) (:directory ~s) :ignore-inherited-configuration))"
                             (namestring dep) (namestring user))
                     (format nil "(progn (asdf:load-system ~s) (format t \"~~&CLREPO-431 ~~a~~%\" (let ((s (and (find-package \"C431-USER\") (find-symbol \"USER-VALUE\" \"C431-USER\")))) (and s (funcall s)))) (finish-output) (uiop:quit 0))"
                             load))))
    (multiple-value-bind (out err code)
        (uiop:run-program
         (append (list "env" (format nil "XDG_CACHE_HOME=~a" (uiop:native-namestring cache))
                       "ros" "-L" impl "+Q")
                 (loop for f in forms append (list "-e" f))
                 (list "-q"))
         :output :string :error-output :output :input nil :ignore-error-status t)
      (declare (ignore err))
      (let ((at (search "CLREPO-431" out)))
        (unless (and (eql code 0) at)
          (error "ros -L ~a loading ~a (exit ~a)~%~a" impl load code out))
        (subseq out at (position #\Newline out :start at))))))

#-windows
(deftest issue-471-switch-child-reports-load-errors
  "The child must exit on an unhandled error, even with a controlling terminal."
  (if (not (%ros-has-impl-p "sbcl-bin"))
      (skip "ros -L sbcl-bin: not installed")
      (let ((dir (%scratch-dir "471")))
        (unwind-protect
             (progn
               ;; Do not enter an interactive debugger even on a regression.
               (%write-file (merge-pathnames "c471.asd" dir)
                            "(unless *debugger-hook* (uiop:quit 2)) (error \"c471 failed load\")")
               (let ((message (handler-case
                                  (%switch-run "sbcl-bin" (merge-pathnames "cache/" dir)
                                               dir dir "c471")
                                (error (e) (princ-to-string e)))))
                 (ok (search "c471 failed load" message) message)
                 (ok (search "exit 1" message) message)))
          (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

#-windows
(deftest issue-431-a-dependency-switch-recompiles-its-dependents
  "cl-repository#431: c431-user was compiled against an old copy of c431-dep
   (macros expanded into its fasl). When c431-dep resolves to its own
   install again, whose fasls are older than c431-user's, ASDF compared
   timestamps and kept c431-user's stale fasl. A switch of install now
   recompiles the dependency, so its dependents follow."
  (dolist (impl '("sbcl-bin" "ccl-bin" "ecl"))
    (if (not (%ros-has-impl-p impl))
        (skip (format nil "ros -L ~a: not installed" impl))
        (let* ((tmp (%scratch-dir "431"))
               (cache (merge-pathnames "cache/" tmp)))
          (unwind-protect
               (destructuring-bind (new old user) (%switch-store (merge-pathnames "systems/" tmp))
                 (%switch-run impl cache new user "c431-dep")
                 (sleep 2)
                 (ok (equal "CLREPO-431 1" (%switch-run impl cache old user "c431-user"))
                     (format nil "~a: compiled against the old copy" impl))
                 (sleep 2)
                 (let ((line (%switch-run impl cache new user "c431-user")))
                   (ok (equal "CLREPO-431 2" line)
                       (format nil "~a: recompiled against the own install (~a)" impl line))))
            (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore))))))

(defparameter *settle-probe-form*
  "(let* ((dep (asdf:find-component \"c531-dep\" \"dep\"))
          (fasl (first (asdf:output-files 'asdf:compile-op dep)))
          (record (cl-repo-fasl-lock::dependency-record-file (asdf:find-system \"c531-dep\")))
          (user (asdf:component-pathname (asdf:find-component \"c531-user\" \"user\"))))
     (asdf:load-system \"c531-user\")
     (sleep 1.5)
     (uiop:run-program (list \"touch\" (uiop:native-namestring fasl)))
     (with-open-file (out record :direction :output :if-exists :supersede)
       (write-line \"cffi /elsewhere/cffi.asd\" out))
     (uiop:run-program (list \"touch\" (uiop:native-namestring user)))
     (asdf:load-system \"c531-user\")
     (format t \"~&CLREPO-531 dep=~a user=~a~%\"
             (symbol-value (find-symbol \"*C531-DEP-LOADS*\" \"CL-USER\"))
             (symbol-value (find-symbol \"*C531-USER-LOADS*\" \"CL-USER\")))
     (finish-output)
     (uiop:quit 0))"
  "Loads c531-user; then does to c531-dep's fasl and record what another
   image does (a newer fasl, another dependency record), touches the
   checkout's user.lisp, loads c531-user again and prints how often each
   file loaded. No comments: ros reads -e text as one line.")

#-windows
(defun %settle-run (probe)
  "Run the form PROBE (a string) in a fresh SBCL that holds cl-repo's fasl
   lock, with the installed system c531-dep, the checkout's c531-user, which
   depends on it, and c603-fixture, which is neither; each counts its loads.
   -> what PROBE printed from CLREPO- to the line's end, or the end of the
   output."
  (let* ((tmp (%scratch-dir "531"))
         (dep (merge-pathnames "systems/c531-dep/1.0/" tmp))
         (project (merge-pathnames "project/" tmp))
         (elsewhere (merge-pathnames "elsewhere/" tmp)))
    (flet ((write-system (dir name file &optional depends-on)
             (%write-file (merge-pathnames (format nil "~a.asd" name) dir)
                          (format nil "(defsystem ~s :depends-on ~s :components ((:file ~s)))"
                                  name depends-on file))
             (%write-file (merge-pathnames (format nil "~a.lisp" file) dir)
                          (format nil "(defvar cl-user::*~a-loads* 0) (incf cl-user::*~:*~a-loads*)"
                                  name))))
      (write-system dep "c531-dep" "dep")
      (write-system project "c531-user" "user" '("c531-dep"))
      (write-system elsewhere "c603-fixture" "fixture"))
    (unwind-protect
         (let* ((forms (list "(require \"asdf\")"
                             "(setf *debugger-hook* (lambda (c h) (declare (ignore h)) (ignore-errors (format *error-output* \"~&Unhandled: ~A~%\" c) (finish-output *error-output*)) (uiop:quit 1)))"
                             (let ((cl-repository-client/installer::*systems-root*
                                     (merge-pathnames "systems/" tmp)))
                               (with-standard-io-syntax
                                   (let ((*print-readably* nil))
                                     (prin1-to-string
                                      `(progn
                                         ,(cl-repository-client/asdf-integration:output-translations-form)
                                         ,(cl-repository-client/asdf-integration:fasl-lock-form (list project)))))))
                             (format nil "(asdf:initialize-source-registry '(:source-registry~{ (:directory ~s)~} :ignore-inherited-configuration))"
                                     (mapcar #'namestring (list dep project elsewhere)))
                             probe))
                (out (uiop:run-program
                      (append (list "env" (format nil "XDG_CACHE_HOME=~a" (uiop:native-namestring (merge-pathnames "cache/" tmp)))
                                    "ros" "-L" "sbcl-bin" "+Q")
                              (loop for f in forms append (list "-e" f))
                              (list "-q"))
                      :output :string :error-output :output :input nil :ignore-error-status t))
                (at (search "CLREPO-" out)))
           (if at
               (subseq out at (position #\Newline out :start at))
               (subseq out (max 0 (- (length out) 1500)))))
      (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore))))

#-windows
(deftest issue-531-a-loaded-install-is-settled
  "cl-repository#531: another image recompiled a shared fasl of an installed
   system (or rewrote its dependency record) while this image had it
   loaded; this image's next ASDF session compiled it again over the loaded
   package (cl+ssl: COMPILE-FILE-ERROR). An installed system this image has
   loaded is settled now; the checkout's own files still follow their
   sources."
  (if (not (%ros-has-impl-p "sbcl-bin"))
      (skip "ros -L sbcl-bin: not installed")
      (let ((line (%settle-run *settle-probe-form*)))
        (ok (equal line "CLREPO-531 dep=1 user=2") line))))

#-windows
(deftest issue-603-only-installed-files-are-settled
  "cl-repository#603: a suite that writes a system in a temporary directory,
   loads it and loads it again with :FORCE, or without its fasl, got no second
   load (Rove's snapshot update). Only a file under cl-repo's install
   directories is settled; ASDF decides about any other."
  (if (not (%ros-has-impl-p "sbcl-bin"))
      (skip "ros -L sbcl-bin: not installed")
      (let ((line (%settle-run
                   "(flet ((run (&rest options)
                             (apply (function asdf:load-system) \"c603-fixture\" options)
                             (symbol-value (find-symbol \"*C603-FIXTURE-LOADS*\" \"CL-USER\"))))
                      (let* ((first (run))
                             (again (run))
                             (forced (run :force t))
                             (compiled (progn
                                         (delete-file (first (asdf:output-files 'asdf:compile-op (asdf:find-component \"c603-fixture\" \"fixture\"))))
                                         (run))))
                        (format t \"~&CLREPO-603 ~a ~a ~a ~a~%\" first again forced compiled)
                        (finish-output)
                        (uiop:quit 0)))")))
        (ok (equal line "CLREPO-603 1 1 2 3") line))))

(defun %fasl-stamps (cache)
  "((fasl . write date) ...) of every compile output under CACHE (any Lisp's
   fasl type; not the lock files or install records), sorted by name."
  (sort (loop for file in (directory (merge-pathnames "**/*.*" cache))
              unless (or (null (pathname-name file))
                         (member (pathname-type file) '("lock" "install" "deps") :test #'equal))
                collect (cons (namestring file) (file-write-date file)))
        #'string< :key #'car))

#-windows
(deftest issue-435-two-stores-keep-their-fasls
  "cl-repository#435: two stores with their own c431-dep and c431-user (the
   client tree and a project's store), used in turn. The #431 record was one
   per system name, so each turn took the other store's install for a switch
   and recompiled. A second round compiles nothing."
  (dolist (impl '("sbcl-bin" "ccl-bin"))
    (if (not (%ros-has-impl-p impl))
        (skip (format nil "ros -L ~a: not installed" impl))
        (let* ((tmp (%scratch-dir "435"))
               (cache (merge-pathnames "cache/" tmp)))
          (unwind-protect
               (destructuring-bind (a-dep a-old a-user) (%switch-store (merge-pathnames "a/" tmp))
                 (declare (ignore a-old))
                 (destructuring-bind (b-dep b-old b-user) (%switch-store (merge-pathnames "b/" tmp))
                   (declare (ignore b-old))
                   (ok (equal "CLREPO-431 2" (%switch-run impl cache a-dep a-user "c431-user")))
                   (ok (equal "CLREPO-431 2" (%switch-run impl cache b-dep b-user "c431-user")))
                   (let ((before (%fasl-stamps cache)))
                     (sleep 2)
                     (ok (equal "CLREPO-431 2" (%switch-run impl cache a-dep a-user "c431-user")))
                     (ok (equal "CLREPO-431 2" (%switch-run impl cache b-dep b-user "c431-user")))
                     (ok (= 4 (length before)) (format nil "~a: two fasls per store" impl))
                     (ok (equal before (%fasl-stamps cache))
                         (format nil "~a: the second round compiles nothing" impl)))))
            (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore))))))

#-windows
(deftest issue-463-client-and-project-keep-shared-sources-warm
  "The same extension uses a macro from the client's copy during sync and
   from a different install when the project loads. Neither can reuse the
   other's expansion, but both should reuse their own on a second run."
  (if (not (%ros-has-impl-p "sbcl-bin"))
      (skip "ros -L sbcl-bin: not installed")
      (let* ((tmp (%scratch-dir "463"))
             (cache (merge-pathnames "cache/" tmp)))
        (unwind-protect
             (destructuring-bind (new old user) (%switch-store tmp)
               (flet ((run-pair ()
                        (ok (equal "CLREPO-431 1"
                                   (%switch-run "sbcl-bin" cache old user "c431-user" :client t)))
                        (ok (equal "CLREPO-431 2"
                                   (%switch-run "sbcl-bin" cache new user "c431-user")))))
                 (run-pair)
                 (let ((before (%fasl-stamps cache)))
                   (sleep 2)
                   (run-pair)
                   (ok (equal before (%fasl-stamps cache))
                       "neither image recompiles the shared source"))))
          (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore)))))

#-windows
(deftest issue-461-a-switch-compiles-changed-and-new-files
  "cl-repository#461: after a switch of install (#431), ECL's ASDF (3.1)
   read the NIL stamp the switch check returned as done long ago: no file
   of the system compiled. A changed file loaded its stale fasl, a new file
   failed with `Cannot open …fas` (the dependency compiled once before, as
   in a restored CI cache). Each Lisp now compiles both."
  (dolist (impl '("sbcl-bin" "ccl-bin" "ecl"))
    (if (not (%ros-has-impl-p impl))
        (skip (format nil "ros -L ~a: not installed" impl))
        (let* ((tmp (%scratch-dir "461"))
               (cache (merge-pathnames "cache/" tmp)))
          (unwind-protect
               (destructuring-bind (new old user) (%switch-store (merge-pathnames "systems/" tmp))
                 (%switch-run impl cache new user "c431-dep")
                 (sleep 2)
                 (ok (equal "CLREPO-431 1" (%switch-run impl cache old user "c431-user"))
                     (format nil "~a: compiled against the old copy" impl))
                 (sleep 2)
                 (%write-file (merge-pathnames "c431-user.asd" user)
                              "(defsystem \"c431-user\" :depends-on (\"c431-dep\") :serial t :components ((:file \"user\") (:file \"extra\")))")
                 (%write-file (merge-pathnames "user.lisp" user)
                              "(defpackage :c431-user (:use :cl)) (in-package :c431-user) (defun user-value () (list (c431-dep:dep-value) :changed (extra)))")
                 (%write-file (merge-pathnames "extra.lisp" user)
                              "(in-package :c431-user) (defun extra () :new)")
                 (let ((line (%switch-run impl cache new user "c431-user")))
                   (ok (equal "CLREPO-431 (2 CHANGED NEW)" line)
                       (format nil "~a: the changed and the new file compiled (~a)" impl line))))
            (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore))))))

(deftest issue-413-the-debugger-follows-cl-repo-debugger-and-stdin
  "cl-repository#413: `cl-repo ros` / `run` turn the debugger off when stdin
   is not a terminal; CL_REPO_DEBUGGER decides when set. The startup form
   carries the off switch only then."
  (call-with-env "CL_REPO_DEBUGGER" "0"
                 (lambda ()
                   (ok (not (cl-repository-client/project::debugger-wanted-p)) "=0: off")))
  (call-with-env "CL_REPO_DEBUGGER" "on"
                 (lambda ()
                   (ok (cl-repository-client/project::debugger-wanted-p) "=on: kept")))
  (call-with-env "CL_REPO_DEBUGGER" ""
                 (lambda ()
                   (ok (eq (cl-repository-client/project::debugger-wanted-p)
                           (cl-repository-client/project::stdin-terminal-p))
                       "unset: as stdin")))
  (let ((dir (%probe-project)))
    (unwind-protect
         (let ((off (cl-repository-client/project::run-startup-form dir :debugger nil))
               (on (cl-repository-client/project::run-startup-form dir :debugger t)))
           (ok (search "disable-debugger" off) "debugger NIL: the off switch")
           (ok (not (search "disable-debugger" on)) "debugger T: no switch")
           (ok (with-standard-io-syntax
                   (let ((*read-eval* nil))
                     (consp (read-from-string off))))
               "reads back under standard syntax"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

#+sbcl
(deftest issue-413-an-unhandled-error-exits-non-zero
  "cl-repository#413: `cl-repo ros -e '(asdf:load-system \"missing\")'` in
   CI reached the debugger, read EOF and exited 0: the step passed. With the
   debugger off (stdin not a terminal) the Lisp exits 1 and prints the
   error. Checked for sbcl, and for ros when Roswell is on PATH."
  (let ((dir (%probe-project))
        (boom "(error \"cl-repo-413 boom\")"))
    (unwind-protect
         (flet ((run (program rest)
                  (multiple-value-bind (out err code)
                      (uiop:run-program (cons program
                                              (cl-repository-client/project::lisp-startup
                                               program
                                               (cl-repository-client/project::run-startup-form
                                                dir :debugger nil)
                                               rest))
                                        :output :string :error-output :output :input nil
                                        :ignore-error-status t)
                    (declare (ignore err))
                    (values code out))))
           (multiple-value-bind (code out)
               (run (uiop:native-namestring sb-ext:*runtime-pathname*)
                    (list "--core" (uiop:native-namestring sb-ext:*core-pathname*)
                          "--noinform" "--eval" boom "--eval" "(uiop:quit 0)"))
             (ok (eql code 1) (format nil "sbcl: exit 1 (got ~a)" code))
             (ok (search "cl-repo-413 boom" out) "sbcl: the error is printed"))
           (if (eql 0 (ignore-errors
                        (nth-value 2 (uiop:run-program '("ros" "version") :output nil :error-output nil
                                                                          :ignore-error-status t))))
               (let ((code (run "ros" (list "-e" boom "-q"))))
                 (ok (and (integerp code) (/= code 0))
                     (format nil "ros -e: non-zero exit (got ~a)" code)))
               (skip "ros: not on PATH")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

#+(and sbcl (not win32))
(deftest a-fasl-lock-holds-off-another-image
  "cl-repository#162: an image that compiles a fasl (exclusive lock, here
   with a nested shared one on the same fasl, which must not wait on it)
   keeps another image's load of that fasl (shared lock) waiting until it
   is done."
  (let* ((command (cl-repository-client/project::test-image-command))
         (source (cl-repository-client/asdf-integration::fasl-lock-source))
         (dir (uiop:ensure-directory-pathname
               (format nil "~a/cl-repo-162l-~36r/" (uiop:temporary-directory)
                       (random (expt 36 6) (make-random-state t)))))
         (fasl (merge-pathnames "x.fasl" dir))
         (marker (merge-pathnames "held" dir)))
    (if (null command)
        (skip "needs an SBCL whose core is a separate file")
        (progn
          (ensure-directories-exist dir)
          (unless (find-package "CL-REPO-FASL-LOCK")
            (load source :verbose nil :print nil))
          (let ((child (uiop:launch-program
                        (append command
                                (list "--eval" (cl-repository-client/project::asdf-require-form)
                                      "--eval" (format nil "(load ~s)" (namestring source))
                                      "--eval"
                                      (with-standard-io-syntax
                                          (format nil "(funcall (find-symbol \"CALL-WITH-FASL-LOCK\" \"CL-REPO-FASL-LOCK\") ~s t (lambda () (funcall (find-symbol \"CALL-WITH-FASL-LOCK\" \"CL-REPO-FASL-LOCK\") ~:*~s nil (lambda () (with-open-file (o ~s :direction :output :if-exists :supersede)) (sleep 3)))))"
                                                  (namestring fasl) (namestring marker)))))
                        :output nil :error-output nil)))
            (unwind-protect
                (let ((deadline (+ (get-internal-real-time)
                                   (* 20 internal-time-units-per-second))))
                  (loop until (or (probe-file marker) (> (get-internal-real-time) deadline))
                        do (sleep 0.05))
                  (ok (probe-file marker) "the other image holds the lock (no self-deadlock)")
                  (when (probe-file marker)
                    (let ((start (get-internal-real-time)))
                      (uiop:symbol-call "CL-REPO-FASL-LOCK" "CALL-WITH-FASL-LOCK" fasl nil
                                        (lambda () nil))
                      (let ((waited (/ (- (get-internal-real-time) start)
                                       internal-time-units-per-second)))
                        (ok (> waited 1.5) (format nil "the load waited (~,1fs)" waited)))))
                  (ok (probe-file (merge-pathnames "x.fasl.lock" dir))
                      "the lock file is beside the fasl"))
              (when (uiop:process-alive-p child) (uiop:terminate-process child :urgent t))
              (uiop:wait-process child)
              (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))))

#+(and sbcl (not win32))
(deftest the-debugger-lets-the-fasl-locks-go
  "cl-repository#162: an image that enters the debugger inside a compile or
   load (a REPL whose load signals, or a BREAK) unlocks every fasl lock its
   thread holds before the debugger runs, so other images compile and load
   those files meanwhile. The hook it replaces (Swank's, or the one of
   --disable-debugger) still runs: here the test's, which leaves by a
   restart outside both locks."
  (let* ((source (cl-repository-client/asdf-integration::fasl-lock-source))
         (dir (uiop:ensure-directory-pathname
               (format nil "~a/cl-repo-162h-~36r/" (uiop:temporary-directory)
                       (random (expt 36 6) (make-random-state t)))))
         (outer (merge-pathnames "a.fasl" dir))
         (inner (merge-pathnames "b.fasl" dir))
         (seen '()))
    (if (null source)
        (skip "needs roswell/fasl-lock.lisp")
        (flet ((free-p (fasl)
                 ;; another open file description: LOCK_EX|LOCK_NB fails while
                 ;; any lock on the file is held
                 (with-open-file (s (uiop:symbol-call "CL-REPO-FASL-LOCK" "FASL-LOCK-FILE" fasl)
                                    :direction :output :if-exists :append
                                    :if-does-not-exist :create)
                   (let ((fd (sb-sys:fd-stream-fd s)))
                     (and (uiop:symbol-call "CL-REPO-FASL-LOCK" "FLOCK" fd 6)
                          (uiop:symbol-call "CL-REPO-FASL-LOCK" "FLOCK" fd 8))))))
          (ensure-directories-exist dir)
          (unless (find-package "CL-REPO-FASL-LOCK")
            (load source :verbose nil :print nil))
          (unwind-protect
              (progn
                (let ((sb-ext:*invoke-debugger-hook*
                       (lambda (condition hook)
                         (declare (ignore hook))
                         (push (list :debugger (princ-to-string condition)
                                     (free-p outer) (free-p inner))
                               seen)
                         (invoke-restart 'leave))))
                  (restart-case
                      (uiop:symbol-call
                       "CL-REPO-FASL-LOCK" "CALL-WITH-FASL-LOCK" outer t
                       (lambda ()
                         (uiop:symbol-call
                          "CL-REPO-FASL-LOCK" "CALL-WITH-FASL-LOCK" inner nil
                          (lambda ()
                            (push (list :held (free-p outer) (free-p inner)) seen)
                            ;; what ERROR does when nothing handles the condition
                            (invoke-debugger
                             (make-condition 'simple-error
                                             :format-control "port.conf is missing"
                                             :format-arguments '()))))))
                    (leave () nil)))
                (setf seen (reverse seen))
                (ok (equal (first seen) '(:held nil nil))
                    (format nil "the compile's exclusive and the load's shared lock are held (~s)"
                            (first seen)))
                (ok (equal (second seen) '(:debugger "port.conf is missing" t t))
                    (format nil "the debugger finds both free and the hook before it runs (~s)"
                            (second seen)))
                (ok (and (free-p outer) (free-p inner)) "both are free once the restart leaves"))
            (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(defun %stale-plan-systems (dir)
  "Write two systems into DIR: cl-repo-race-162d (d.lisp) and
   cl-repo-race-162v, which needs it. Its pkg.lisp defines the package and
   its more.lisp exports one more symbol from it, as cl+ssl's files do: a
   recompile of pkg.lisp in an image that loaded more.lisp is a package
   variance WARNING, so COMPILE-FILE-ERROR on SBCL."
  (ensure-directories-exist dir)
  (flet ((put (name text)
           (with-open-file (o (merge-pathnames name dir) :direction :output :if-exists :supersede)
             (write-string text o))))
    (put "cl-repo-race-162d.asd" "(defsystem \"cl-repo-race-162d\" :components ((:file \"d\")))")
    (put "d.lisp" "(defpackage :cl-repo-race-162d (:use :cl)) (in-package :cl-repo-race-162d) (defun d () 1)")
    (put "cl-repo-race-162v.asd"
         "(defsystem \"cl-repo-race-162v\" :depends-on (\"cl-repo-race-162d\") :serial t :components ((:file \"pkg\") (:file \"more\")))")
    (put "pkg.lisp"
         "(defpackage :cl-repo-race-162v (:use :cl) (:export #:a)) (in-package :cl-repo-race-162v) (defun a () (cl-repo-race-162d::d))")
    (put "more.lisp"
         "(in-package :cl-repo-race-162v) (export (intern \"B\" :cl-repo-race-162v) :cl-repo-race-162v) (defun b () 2)")))

#+(and sbcl (not win32))
(deftest issue-162-a-compile-that-waited-on-the-lock-does-not-replace-the-fasl
  "cl-repository#162: six parallel `cl-repo ros` runs over an empty fasl root
   (PR 174 head) still killed one: COMPILE-FILE-ERROR while compiling
   cl+ssl's src/package.lisp in the client image, after \"CL+SSL also
   exports the following symbols\". An image plans a compile while the fasl
   is missing, waits on the lock while another image compiles it, and then
   compiles it again, though the fasl is now up to date. Its newer fasl
   makes an image that already loaded everything downstream see a changed
   dependency in its next ASDF session and recompile files it has loaded,
   in an image their packages already exist in. Here image A takes d's
   lock, image B plans its load of cl-repo-race-162d and waits, A loads
   cl-repo-race-162v (compiling d, pkg and more) and lets go; then A loads
   cl-repo-race-162v again, as the client does when it loads its HTTP
   backend after the client. That second load must not recompile pkg.lisp
   and fail."
  (let ((command (cl-repository-client/project::test-image-command))
        (source (cl-repository-client/asdf-integration::fasl-lock-source)))
    (if (or (null command) (null source))
        (skip "needs an SBCL whose core is a separate file and roswell/fasl-lock.lisp")
        (let* ((dir (uiop:ensure-directory-pathname
                     (format nil "~a/cl-repo-162w-~36r/" (uiop:temporary-directory)
                             (random (expt 36 6) (make-random-state t)))))
               (file (lambda (name) (namestring (merge-pathnames name dir))))
               (prefix (loop for form in (butlast (cl-repository-client/project::test-image-forms
                                                   "cl-repo-race-162v" nil nil)
                                                  2)
                             append (list "--eval" form)))
               (wait (lambda (marker)
                       (format nil "(loop repeat 1200 until (probe-file ~s) do (sleep 0.05))" marker)))
               (a-form (with-standard-io-syntax
                           (format nil "(progn (setf *compile-verbose* nil *compile-print* nil) (asdf:load-asd ~s) (asdf:load-asd ~s) (funcall (find-symbol \"CALL-WITH-FASL-LOCK\" \"CL-REPO-FASL-LOCK\") (first (asdf:output-files 'asdf:compile-op (asdf:find-component \"cl-repo-race-162d\" \"d\"))) t (lambda () (with-open-file (o ~s :direction :output :if-exists :supersede)) ~a (sleep 2) (asdf:load-system \"cl-repo-race-162v\") (sleep 2))) ~a (handler-case (progn (asdf:load-system \"cl-repo-race-162v\") (format t \"~~&SECOND-LOAD OK~~%\")) (error (e) (format t \"~~&SECOND-LOAD FAIL ~~a~~%\" e))))"
                                   (funcall file "cl-repo-race-162d.asd")
                                   (funcall file "cl-repo-race-162v.asd")
                                   (funcall file "held")
                                   (funcall wait (funcall file "b-started"))
                                   (funcall wait (funcall file "b-done")))))
               (b-form (with-standard-io-syntax
                           (format nil "(progn (setf *compile-verbose* t *compile-print* nil) (asdf:load-asd ~s) (with-open-file (o ~s :direction :output :if-exists :supersede)) (asdf:load-system \"cl-repo-race-162d\") (format t \"~~&B-DONE~~%\") (with-open-file (o ~s :direction :output :if-exists :supersede)))"
                                   (funcall file "cl-repo-race-162d.asd")
                                   (funcall file "b-started")
                                   (funcall file "b-done")))))
          (%stale-plan-systems dir)
          (unwind-protect
              (let ((a (uiop:launch-program (append command prefix (list "--eval" a-form))
                                            :output (funcall file "a.log") :if-output-exists :supersede
                                            :error-output :output))
                    (b nil))
                (loop repeat 600 until (probe-file (funcall file "held")) do (sleep 0.05))
                (setf b (uiop:launch-program (append command prefix (list "--eval" b-form))
                                             :output (funcall file "b.log") :if-output-exists :supersede
                                             :error-output :output))
                (uiop:wait-process b)
                (uiop:wait-process a)
                (let* ((a-out (uiop:read-file-string (funcall file "a.log")))
                       (b-out (uiop:read-file-string (funcall file "b.log")))
                       (recompiled (search "d.lisp" b-out))
                       (at (search "SECOND-LOAD" a-out)))
                  (ok (search "B-DONE" b-out) "image B loaded cl-repo-race-162d")
                  (ok (search "SECOND-LOAD OK" a-out)
                      (format nil "image A's second load does not recompile what it loaded (~a; B ~:[did not compile d.lisp~;compiled d.lisp again after waiting on the lock~])"
                              (if at
                                  (string-trim " " (substitute #\Space #\Newline
                                                               (subseq a-out at (min (length a-out) (+ at 110)))))
                                  "no result")
                              recompiled))))
            (uiop:delete-directory-tree (uiop:ensure-directory-pathname
                                         (asdf:apply-output-translations dir))
                                        :validate t :if-does-not-exist :ignore)
            (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

#+(and sbcl (not win32))
(deftest a-forced-compile-still-compiles-under-the-fasl-lock
  "cl-repository#162: a compile that finds its fasl up to date once it holds
   the lock is skipped, but only when ASDF itself would skip it. A load with
   :force t compiles the file again, and a load with nothing changed
   compiles nothing."
  (let ((command (cl-repository-client/project::test-image-command))
        (source (cl-repository-client/asdf-integration::fasl-lock-source)))
    (if (or (null command) (null source))
        (skip "needs an SBCL whose core is a separate file and roswell/fasl-lock.lisp")
        (let* ((dir (uiop:ensure-directory-pathname
                     (format nil "~a/cl-repo-162k-~36r/" (uiop:temporary-directory)
                             (random (expt 36 6) (make-random-state t)))))
               (asd (namestring (merge-pathnames "cl-repo-race-162d.asd" dir)))
               (prefix (loop for form in (butlast (cl-repository-client/project::test-image-forms
                                                   "cl-repo-race-162d" nil nil)
                                                  2)
                             append (list "--eval" form)))
               (form (with-standard-io-syntax
                         (format nil "(progn (setf *compile-verbose* nil *compile-print* nil) (asdf:load-asd ~s) (flet ((stamp () (file-write-date (first (asdf:output-files 'asdf:compile-op (asdf:find-component \"cl-repo-race-162d\" \"d\")))))) (asdf:load-system \"cl-repo-race-162d\") (let ((initial (stamp))) (sleep 1.1) (asdf:load-system \"cl-repo-race-162d\") (let ((plain (stamp))) (sleep 1.1) (asdf:load-system \"cl-repo-race-162d\" :force t) (format t \"~~&PLAIN ~~:[RECOMPILED~~;KEPT~~] FORCED ~~:[KEPT~~;RECOMPILED~~]~~%\" (= initial plain) (> (stamp) plain))))))"
                                 asd))))
          (%stale-plan-systems dir)
          (unwind-protect
              (let ((out (uiop:run-program (append command prefix (list "--eval" form))
                                           :output :string :error-output :output
                                           :ignore-error-status t)))
                (ok (search "PLAIN KEPT" out) "a load with nothing changed compiles nothing")
                (ok (search "FORCED RECOMPILED" out)
                    (format nil "a forced load compiles again (~a)"
                            (let ((at (search "PLAIN" out)))
                              (if at
                                  (string-trim '(#\Space #\Newline)
                                               (subseq out at (or (position #\Newline out :start at) (length out))))
                                  "no result")))))
            (uiop:delete-directory-tree (uiop:ensure-directory-pathname
                                         (asdf:apply-output-translations dir))
                                        :validate t :if-does-not-exist :ignore)
            (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(defun %debugger-system (dir default-p)
  "Write DIR/cl-repo-race-162g.asd, a system whose g.lisp reads its port
   from DIR/port.conf at load time, as configuration often is read. With
   DEFAULT-P a missing port.conf gives 8080, else the load signals."
  (ensure-directories-exist dir)
  (flet ((put (name text)
           (with-open-file (o (merge-pathnames name dir) :direction :output :if-exists :supersede)
             (write-string text o))))
    (let* ((conf (with-standard-io-syntax
                     (prin1-to-string (namestring (merge-pathnames "port.conf" dir)))))
           (read-conf (format nil "(with-open-file (i ~a) (read i))" conf)))
      (put "cl-repo-race-162g.asd" "(defsystem \"cl-repo-race-162g\" :components ((:file \"g\")))")
      (put "g.lisp"
           (format nil "(defpackage :cl-repo-race-162g (:use :cl)) (in-package :cl-repo-race-162g) (defparameter *port* ~a) (defun port () *port*)~%"
                   (if default-p
                       (format nil "(if (probe-file ~a) ~a 8080)" conf read-conf)
                       read-conf))))))

#+(and sbcl (not win32))
(deftest issue-162-an-image-in-the-debugger-does-not-hold-off-other-images
  "cl-repository#162: the fasl lock is held for the whole compile and the
   whole load of a file, including the debugger when either signals. A REPL
   image (`cl-repo ros`, or SLIME under `cl-repo run`) whose load of g.fasl
   signals sits in the debugger holding g's shared lock. The user fixes
   g.lisp and runs the tests in another terminal: that image must compile
   g.lisp, waits on the exclusive lock for as long as the REPL sits in the
   debugger, and prints nothing. Before the lock it loaded the fixed file in
   a second."
  (let ((command (cl-repository-client/project::test-image-command))
        (source (cl-repository-client/asdf-integration::fasl-lock-source)))
    (if (or (null command) (null source))
        (skip "needs an SBCL whose core is a separate file and roswell/fasl-lock.lisp")
        (let* ((dir (uiop:ensure-directory-pathname
                     (format nil "~a/cl-repo-162g-~36r/" (uiop:temporary-directory)
                             (random (expt 36 6) (make-random-state t)))))
               (file (lambda (name) (namestring (merge-pathnames name dir))))
               (prefix (loop for form in (butlast (cl-repository-client/project::test-image-forms
                                                   "cl-repo-race-162g" nil nil)
                                                  2)
                             append (list "--eval" form)))
               (load-form (lambda (tag)
                            (with-standard-io-syntax
                                (format nil "(progn (setf *compile-verbose* nil *compile-print* nil) (asdf:load-asd ~s) (asdf:load-system \"cl-repo-race-162g\") (format t \"~~&~a ~~a~~%\" (uiop:symbol-call :cl-repo-race-162g :port)) (finish-output))"
                                        (funcall file "cl-repo-race-162g.asd") tag))))
               (repl (remove "--non-interactive" command :test #'equal))
               (a nil)
               (b nil))
          (%debugger-system dir nil)
          (with-open-file (o (funcall file "port.conf") :direction :output :if-exists :supersede)
            (write-line "8080" o))
          (unwind-protect
              (let ((first-load (uiop:run-program (append command prefix (list "--eval" (funcall load-form "FIRST")))
                                                  :output :string :error-output :output
                                                  :ignore-error-status t)))
                (ok (search "FIRST 8080" first-load) "g.lisp compiles and loads with its port.conf")
                (delete-file (funcall file "port.conf"))
                ;; A: a REPL whose stdin stays open, so its debugger waits for input.
                (setf a (uiop:launch-program (append repl prefix (list "--eval" (funcall load-form "A")))
                                             :input :stream
                                             :output (funcall file "a.log") :if-output-exists :supersede
                                             :error-output :output))
                (loop repeat 600
                      until (search "debugger invoked"
                                    (or (ignore-errors (uiop:read-file-string (funcall file "a.log"))) ""))
                      do (sleep 0.05))
                (ok (search "debugger invoked" (uiop:read-file-string (funcall file "a.log")))
                    "image A sits in the debugger: its load of g.fasl found no port.conf")
                (sleep 1.1)
                (%debugger-system dir t)
                ;; B: the tests the user runs once g.lisp is fixed, a non-interactive image.
                (let ((start (get-internal-real-time)))
                  (setf b (uiop:launch-program (append command prefix (list "--eval" (funcall load-form "B")))
                                               :output (funcall file "b.log") :if-output-exists :supersede
                                               :error-output :output))
                  (loop repeat 300 while (uiop:process-alive-p b) do (sleep 0.05))
                  (let ((waited (/ (- (get-internal-real-time) start) internal-time-units-per-second))
                        (alive (uiop:process-alive-p b)))
                    (when alive (uiop:terminate-process b :urgent t))
                    (uiop:wait-process b)
                    (let* ((b-out (uiop:read-file-string (funcall file "b.log")))
                           (text (string-trim '(#\Space #\Newline) b-out)))
                      (ok (and (not alive) (search "B 8080" b-out))
                          (format nil "image B loads the fixed g.lisp while image A sits in the debugger (B ~:[finished~;still waiting~] after ~,1fs, ~:[printing nothing~;printing ~:*~s~])"
                                  alive waited
                                  (and (plusp (length text)) (subseq text 0 (min 120 (length text))))))))))
            (when (and a (uiop:process-alive-p a)) (uiop:terminate-process a :urgent t))
            (when a (uiop:wait-process a) (uiop:close-streams a))
            (when (and b (uiop:process-alive-p b)) (uiop:terminate-process b :urgent t))
            (uiop:delete-directory-tree (uiop:ensure-directory-pathname
                                         (asdf:apply-output-translations dir))
                                        :validate t :if-does-not-exist :ignore)
            (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(deftest issue-166-cl-repo-ros-starts-without-quicklisp
  "cl-repository#166: `cl-repo ros -l tool.lisp -q` (README) ran Roswell's
   default init, which loads Roswell's Quicklisp, so a system the project
   registry lacks (a missing :depends-on) loaded from the Quicklisp dist
   without a word. The image cl-repo starts for `ros` must have no Quicklisp,
   unless the user asks for it with -Q."
  (let ((probe "(format t \"~&QL=~:[NIL~;T~]~%\" (find-package \"QL\"))"))
    (flet ((quicklisp-p (args)
             (let ((out (handler-case (%program-output (cons "ros" args) 300)
                          (error () :no-ros))))
               (cond ((eq out :no-ros) :no-ros)
                     ((null out) :timed-out)
                     ((search "QL=T" out) t)
                     ((search "QL=NIL" out) nil)
                     (t :no-answer)))))
      (let ((plain (quicklisp-p (list "-e" probe "-q"))))
        (cond
         ((eq plain :no-ros) (skip "needs Roswell (ros) on PATH"))
         ((eq plain :timed-out) (ok nil "`ros -e … -q` exits within 5 minutes"))
         ((not (eq plain t)) (skip "this Roswell loads no Quicklisp by default: nothing to leak"))
         (t
          (let ((dir (uiop:ensure-directory-pathname
                      (format nil "~a/cl-repo-166-~36r/" (uiop:temporary-directory)
                              (random (expt 36 6) (make-random-state t))))))
            (ensure-directories-exist dir)
            (unwind-protect
                (flet ((started (&rest args)
                         (quicklisp-p (cl-repository-client/project::lisp-startup
                                       "ros" (cl-repository-client/project::run-startup-form dir)
                                       args))))
                  (let ((got (started "-e" probe "-q")))
                    (ok (null got)
                        (format nil "no Quicklisp in the image `cl-repo ros -e … -q` starts (got ~a)"
                                got)))
                  (let ((got (started "-Q" "-e" probe "-q")))
                    (ok (eq got t)
                        (format nil "`cl-repo ros -Q …` has Quicklisp (got ~a)" got))))
              (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))))))

(defun %write-file (file text)
  (ensure-directories-exist file)
  (with-open-file (out file :direction :output :if-exists :supersede)
    (write-string text out)))

(deftest dependencies-compile-without-notes-and-style-warnings
  "cl-repository#248: in the image of `cl-repo test`, a dependency's compile
   prints no compiler notes, no style-warnings and no \"; compiling file\"
   lines; its real warnings still print (the load goes on past them here),
   and so does everything the project's own files signal."
  (let ((command (cl-repository-client/project::test-image-command)))
    (if (null command)
        (skip "needs an SBCL whose core is a separate file")
        (let* ((root (uiop:ensure-directory-pathname
                      (format nil "~a/cl-repo-248-~36r/" (uiop:temporary-directory)
                              (random (expt 36 6) (make-random-state t)))))
               (dep (merge-pathnames "dep/" root))
               (own (merge-pathnames "own/" root))
               (dep-asd (merge-pathnames "cl-repo-dep-248.asd" dep))
               (own-asd (merge-pathnames "cl-repo-own-248.asd" own))
               (work (with-standard-io-syntax
                         (format nil "(progn (asdf:load-asd ~s) (asdf:load-asd ~s) (let ((uiop:*compile-file-failure-behaviour* :warn)) (asdf:load-system \"cl-repo-own-248\" :force t)) (format t \"~~&~~a~~%\" (concatenate 'string \"LOAD\" \"ED-248\")))"
                                 dep-asd
                                 own-asd))))
          (%write-file dep-asd "(defsystem \"cl-repo-dep-248\" :components ((:file \"dep\")))")
          (%write-file (merge-pathnames "dep.lisp" dep)
                       "(defun dep-unused-248 (dep-arg-248) 1)
(defun dep-note-248 (x) (declare (optimize speed)) (+ x 1))
(defun dep-warn-248 () (let ((x 1)) (declare (fixnum x)) (setf x \"dep-string-248\") x))
")
          (%write-file own-asd "(defsystem \"cl-repo-own-248\" :depends-on (\"cl-repo-dep-248\") :components ((:file \"own\")))")
          (%write-file (merge-pathnames "own.lisp" own)
                       "(defun own-unused-248 (own-arg-248) 2)
")
          (unwind-protect
               (let* ((argv (append command
                                    (loop for form in (butlast (cl-repository-client/project::test-image-forms
                                                                "cl-repo-own-248" nil nil (list own))
                                                               2)
                                          append (list "--eval" form))
                                    (list "--eval" work "--eval" "(uiop:quit 0)")))
                      (out (or (%program-output argv 600 :error-output :output) ""))
                      (up (string-upcase out)))
                 (ok (search "LOADED-248" up) (format nil "the project loaded~@[; the output was: ~a~]"
                                                      (and (not (search "LOADED-248" up)) out)))
                 (ok (search "OWN-ARG-248" up) "the project's own style-warning prints")
                 (ok (not (search "DEP-ARG-248" up)) "a dependency's style-warning does not")
                 (ok (not (search "NOTE:" up)) "nor its compiler notes")
                 (ok (notany (lambda (line)
                               (and (search "COMPILING FILE" line) (search "DEP/DEP.LISP" line)))
                             (uiop:split-string up :separator '(#\Newline)))
                     "nor its \"; compiling file\" lines")
                 (ok (some (lambda (line)
                             (and (search "COMPILING FILE" line) (search "OWN/OWN.LISP" line)))
                           (uiop:split-string up :separator '(#\Newline)))
                     "the project's own file prints its \"; compiling file\" line")
                 (ok (search "DEP-STRING-248" up) "its real warning prints"))
            (uiop:delete-directory-tree (uiop:ensure-directory-pathname
                                         (asdf:apply-output-translations root))
                                        :validate t :if-does-not-exist :ignore)
            (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))))

(deftest an-own-file-edited-in-the-second-of-its-compile-recompiles
  "cl-repository#201: the project's own file is edited in the same second its
   fasl was written (an agent edits right after `cl-repo test`). The fasl's
   write date equals the source's, which ASDF counts as current; the test
   image must compile the file again."
  (let ((command (cl-repository-client/project::test-image-command)))
    (if (or (null command) (uiop:os-windows-p))
        (skip "needs an SBCL whose core is a separate file, and touch(1)")
        (let* ((own (uiop:ensure-directory-pathname
                     (format nil "~a/cl-repo-201-~36r/" (uiop:temporary-directory)
                             (random (expt 36 6) (make-random-state t)))))
               (own-asd (merge-pathnames "cl-repo-own-201.asd" own))
               (src (merge-pathnames "own.lisp" own))
               (work (with-standard-io-syntax
                       (let ((*package* (find-package :cl-user)))
                         (prin1-to-string
                          `(progn
                             (asdf:load-asd ,(uiop:native-namestring own-asd))
                             (asdf:load-system "cl-repo-own-201")
                             (format t "~&V1=~a~%" (funcall 'cl-user::v-201))
                             (let* ((cl-user::c (asdf:find-component "cl-repo-own-201" "own"))
                                    (cl-user::fasl (first (asdf:output-files 'asdf:compile-op cl-user::c))))
                               (with-open-file (cl-user::o ,(uiop:native-namestring src)
                                                  :direction :output :if-exists :supersede)
                                 (write-string "(defun cl-user::v-201 () 2)" cl-user::o))
                               (uiop:run-program (list "touch" "-r" (uiop:native-namestring cl-user::fasl)
                                                       ,(uiop:native-namestring src))))
                             (asdf:load-system "cl-repo-own-201")
                             (format t "~&V2=~a~%" (funcall 'cl-user::v-201))))))))
          (%write-file own-asd "(defsystem \"cl-repo-own-201\" :components ((:file \"own\")))")
          (%write-file src "(defun cl-user::v-201 () 1)")
          (unwind-protect
               (let* ((argv (append command
                                    (loop for form in (butlast (cl-repository-client/project::test-image-forms
                                                                "cl-repo-own-201" nil nil (list own))
                                                               2)
                                          append (list "--eval" form))
                                    (list "--eval" work "--eval" "(uiop:quit 0)")))
                      (out (uiop:run-program argv :output :string :error-output :output
                                                  :ignore-error-status t)))
                 (ok (search "V1=1" out) out)
                 (ok (search "V2=2" out) "the edited file is compiled again"))
            (uiop:delete-directory-tree (uiop:ensure-directory-pathname
                                         (asdf:apply-output-translations own))
                                        :validate t :if-does-not-exist :ignore)
            (uiop:delete-directory-tree own :validate t :if-does-not-exist :ignore))))))

(deftest an-own-file-compiled-in-the-second-of-its-edit-compiles-once
  "cl-repository#419: the image compiles the project's own file in the second
   it was written (a fixture, a fast agent). The fasl's write date equals
   the source's, but this image wrote that fasl from this very text: the
   next ASDF session (test-op after load-op) does not compile it again.
   #456: also when the source's date moved to the fasl's after the compile
   (here touch; on CI the fasl write crossed a second)."
  (let ((command (cl-repository-client/project::test-image-command)))
    (if (or (null command) (uiop:os-windows-p))
        (skip "needs an SBCL whose core is a separate file, and touch(1)")
        (let* ((own (uiop:ensure-directory-pathname
                     (format nil "~a/cl-repo-419-~36r/" (uiop:temporary-directory)
                             (random (expt 36 6) (make-random-state t)))))
               (own-asd (merge-pathnames "cl-repo-own-419.asd" own))
               (src (merge-pathnames "own.lisp" own))
               (work (with-standard-io-syntax
                         (let ((*package* (find-package :cl-user)))
                           (prin1-to-string
                            `(progn
                               (asdf:load-asd ,(uiop:native-namestring own-asd))
                               (asdf:load-system "cl-repo-own-419")
                               (let* ((cl-user::c (asdf:find-component "cl-repo-own-419" "own"))
                                      (cl-user::fasl (first (asdf:output-files 'asdf:compile-op cl-user::c))))
                                 (uiop:run-program (list "touch" "-r" (uiop:native-namestring cl-user::fasl)
                                                         ,(uiop:native-namestring src))))
                               (asdf:load-system "cl-repo-own-419")
                               (format t "~&V=~a~%" (funcall 'cl-user::v-419))))))))
          (%write-file own-asd "(defsystem \"cl-repo-own-419\" :components ((:file \"own\")))")
          (%write-file src "(defun cl-user::v-419 () 1)")
          ;; #456: an old source date puts the fasl in a later second every
          ;; time, so the touch below always moves the source's date (CI hit it
          ;; only when the fasl write crossed a second).
          (uiop:run-program (list "touch" "-t" "200001010000" (uiop:native-namestring src)))
          (unwind-protect
               (let* ((argv (append command
                                    (loop for form in (butlast (cl-repository-client/project::test-image-forms
                                                                "cl-repo-own-419" nil nil (list own))
                                                               2)
                                          append (list "--eval" form))
                                    (list "--eval" work "--eval" "(uiop:quit 0)")))
                      (out (uiop:run-program argv :output :string :error-output :output
                                                  :ignore-error-status t)))
                 (ok (search "V=1" out) out)
                 (ok (= 1 (count-if (lambda (line)
                                      (and (search "compiling file" line)
                                           (search "own.lisp" line)))
                                    (uiop:split-string out :separator '(#\Newline))))
                     "own.lisp compiles once"))
            (uiop:delete-directory-tree (uiop:ensure-directory-pathname
                                         (asdf:apply-output-translations own))
                                        :validate t :if-does-not-exist :ignore)
            (uiop:delete-directory-tree own :validate t :if-does-not-exist :ignore))))))

(deftest cl-repo-run-drops-its-own-sbcl-home
  "#153: SBCL_HOME naming this SBCL's own home (Roswell set it) is unset
   before `cl-repo run` starts its command; another one stays. Only SBCL off
   Windows drops it; elsewhere SBCL_HOME is left alone."
  (let* ((removed nil)
         (unset #'process-protocol:unset-environment-variable)
         (saved (process-protocol:environment-variable "SBCL_HOME"))
         (fn (uiop:find-symbol* '#:sbcl-homedir-pathname '#:sb-int nil))
         (own (if fn (funcall fn) (uiop:temporary-directory))))
    (unwind-protect
         (with-fixture (stub function-stubs)
           (funcall stub 'process-protocol:unset-environment-variable
                    (lambda (name) (push name removed) (funcall unset name)))
           (setf (process-protocol:environment-variable "SBCL_HOME") (uiop:native-namestring own))
           (cond ((and fn (not (uiop:os-windows-p)))
                  (ok (cl-repository-client/project::drop-own-sbcl-home))
                  (ok (equal removed '("SBCL_HOME")) "the process protocol handles removal")
                  (ok (null (process-protocol:environment-variable "SBCL_HOME"))))
                 (t
                  (ng (cl-repository-client/project::drop-own-sbcl-home))
                  (ok (process-protocol:environment-variable "SBCL_HOME") "left alone")))
           (setf (process-protocol:environment-variable "SBCL_HOME")
                 (uiop:native-namestring (uiop:temporary-directory)))
           (ng (cl-repository-client/project::drop-own-sbcl-home))
           (ok (process-protocol:environment-variable "SBCL_HOME") "another directory stays"))
      ;; NIL removes it again.
      (setf (process-protocol:environment-variable "SBCL_HOME") saved))))

(deftest cl-repo-run-leaves-sigint-to-the-child
  "#205: Ctrl-C reaches the whole foreground group. While `cl-repo run` waits
   for its command, a SIGINT to the wrapper is ignored: it waits and returns
   the child's exit code. The child starts with SIGINT at its default (not
   inherited as ignored), and the wrapper's handler is restored afterwards."
  (if (or (uiop:os-windows-p) (not (process-protocol:signals-supported-p)))
      (skip "no POSIX signals here")
      (let ((before (process-protocol:get-signal :sigint)))
        (testing "SIGINT to the wrapper: no condition, child's exit code"
          (ok (eql 7 (handler-case
                         (cl-repository-client/project:run-foreground-command
                          '("/bin/sh" "-c" "kill -INT $PPID; sleep 0.3; exit 7"))
                       (serious-condition (c) c)))))
        (testing "the child gets SIGINT with its default action"
          (ok (not (eql 0 (cl-repository-client/project:run-foreground-command
                           '("/bin/sh" "-c" "kill -INT $$; exit 0"))))))
        (testing "the wrapper's handler is restored"
          (ok (eq before (process-protocol:get-signal :sigint)))))))

(deftest issue-614-the-whole-exit-code-comes-back
  "A Windows crash's code has 32 bits; a shell reads 8 of them."
  (with-fixture (root cl-repository-test-support/fixtures:scratch-directory)
    (with-fixture (setenv cl-repository-test-support/fixtures:environment)
      (let ((file (merge-pathnames "code" root))
            (cl-repository-client/project::*exit-code-file* nil))
        (flet ((own (code) (cl-repository-client/project::own-exit-code code))
               (route (value)
                 (funcall setenv "CL_REPO_EXIT_CODE_FILE" value)
                 (cl-repository-client/project::take-exit-code-file)))
          (testing "no shell between: the same 32 bits, signed"
            (ok (equal (mapcar #'own '(3221226505 -1073740791 256 4294967295 7))
                       '(-1073740791 -1073740791 256 -1 7))))
          (testing "cl-repo.cmd reads the code from its file"
            (ok (route (uiop:native-namestring file)))
            (ng (process-protocol:environment-variable "CL_REPO_EXIT_CODE_FILE")
                "no child sees the file")
            (ok (eql 3 (own 3)))
            (ng (probe-file file) "a code of 8 bits needs no file")
            (ok (eql 9 (own 3221226505)))
            (ok (string= "-1073740791" (uiop:read-file-line file))))
          (testing "a shell: the error output has the code, and it is not 0"
            (route "-")
            (let* ((code nil)
                   (said (with-output-to-string (*error-output*) (setf code (own 256)))))
              (ok (eql 1 code))
              (ok (search "256 (0x00000100)" said) said))))))))

(deftest a-test-image-killed-by-a-signal-says-so
  "#210: exit code 137 is signal 9, not a failed assertion."
  (let ((m (princ-to-string (make-condition 'cl-repository-client/project:tests-failed
                                            :system "x" :exit-code 137))))
    (if (uiop:os-windows-p)
        (ok (search "exit code 137)" m) m)
        (ok (search "exit code 137, killed by signal 9" m) m)))
  (ok (search "exit code 1)" (princ-to-string
                              (make-condition 'cl-repository-client/project:tests-failed
                                              :system "x" :exit-code 1)))))

(deftest run-needs-a-program-before-its-options
  "Report an empty launch prefix before syncing or executing a Lisp flag (#450)."
  (let ((dir (%scratch-dir "450")))
    (unwind-protect
         (dolist (argv '(nil ("") ("--noinform" "--non-interactive")))
           (let ((message (handler-case
                              (cl-repository-client/project:cmd-run argv :directory dir)
                            (error (e) (princ-to-string e)))))
             (ok (search "run requires a command" message) message)))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest runtime-discovery-via-process-protocol
  (with-fixture (root cl-repository-test-support/fixtures:scratch-directory)
    (with-fixture (stub function-stubs)
      (let ((command (list "/mock/runtime" "--no-init"))
            (fasl (merge-pathnames "contrib/asdf.fasl" root))
            (asd (merge-pathnames "contrib/test-contrib-382.asd" root)))
        (dolist (file (list asd fasl))
          (with-open-file (out (ensure-directories-exist file) :direction :output)
            (write-line "fixture" out)))
        (funcall stub 'process-protocol:lisp-home (lambda () root))
        (funcall stub 'process-protocol:fresh-image-command (lambda () command))
        (ok (equal command (cl-repository-client/project:test-image-command)))
        (setf command nil)
        (ng (cl-repository-client/project:test-image-command) "embedded application has no fresh child")
        (ok (cl-repository-client/protected-systems:implementation-system-p "test-contrib-382"))
        #+sbcl
        (ok (search (prin1-to-string (uiop:native-namestring (truename fasl)))
                    (first (cl-repository-client/project:fresh-image-setup-forms nil))))))))

(deftest project-test-heap-metadata
  #+sbcl
  (flet ((run (name size bytes &optional (child t))
           (%fresh-image-test
            name (format nil "(assert (= ~D (sb-ext:dynamic-space-size)))" bytes)
            :properties (when size (list :cl-repo (list :test (list :dynamic-space-size size))))
            :in-subprocess child)))
    (let ((original (sb-ext:dynamic-space-size)))
      (ok (eq :passed (run "cl-repo-heap-mb" "768MB" (* 768 1024 1024))))
      (ok (eq :passed (run "cl-repo-heap-gb" "1GB" (expt 1024 3))))
      (ok (eq :passed (run "cl-repo-heap-default" nil original)))
      (ok (eq :passed (run "cl-repo-heap-in-process" "768MB" original nil)))
      (ok (= original (sb-ext:dynamic-space-size))))
    (dolist (bad '("0MB" "1GB --eval" "-1GB" "1.5GB" "12" 12))
      (let ((reason (handler-case (progn (run "cl-repo-heap-bad" bad 0) nil)
                      (error (e) (princ-to-string e)))))
        (ok (and reason (search "dynamic-space-size" reason :test #'char-equal))
            (format nil "Reject ~S before launching the child" bad)))))
  #-sbcl (skip "SBCL dynamic space only"))
