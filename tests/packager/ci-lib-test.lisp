(defpackage :cl-repository-packager/tests/ci-lib-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory)
  (:import-from :cl-repository-test-support
                #:with-asdf-state #:call-with-asdf-state))
(in-package :cl-repository-packager/tests/ci-lib-test)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (load (merge-pathnames ".github/actions/ci/ci-lib.lisp"
                         (uiop:pathname-directory-pathname
                          (asdf:system-source-file "cl-repository-packager")))))

(defun make-temp-dir ()
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-ci-lib-~a/" (get-universal-time))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    dir))

(defun write-asd (dir filename &key systems (extra ""))
  (let ((path (merge-pathnames filename dir)))
    (with-open-file (s path :direction :output :if-exists :supersede)
      (dolist (name systems)
        (format s "(defsystem ~s ~a :components ((:file \"m\")))~%" name extra)))
    path))

(deftest discover-skips-tests-and-slash-names
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-asd dir "http-protocol.asd"
                      :systems '("http-protocol" "http-protocol/tests" "http-protocol/conformance"))
           (let ((names (cl-repository-ci-lib:discover-primary-systems dir)))
             (ok (equal names '("http-protocol")))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest discover-prefers-directory-name
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-asd dir "foo.asd" :systems '("foo"))
           (write-asd dir "bar.asd" :systems '("bar"))
           (let* ((subdir (merge-pathnames "foo/" dir)))
             (ensure-directories-exist subdir)
             (write-asd subdir "foo.asd" :systems '("foo"))
             (write-asd subdir "bar.asd" :systems '("bar"))
             (ok (string= (cl-repository-ci-lib:discover-primary-system subdir) "foo"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest discover-errors-when-empty
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (ok (signals (cl-repository-ci-lib:discover-primary-system dir)))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest ci-plist-from-asd
  (with-asdf-state ()
    (let ((dir (make-temp-dir)))
      (unwind-protect
           (progn
             (write-asd dir "ci-demo.asd"
                        :systems '("ci-demo")
                        :extra ":properties (:cl-repo (:ci (:with (\"dissect\") :sources ((\"rove\" :ql)) :also-tests t)))")
             (with-open-file (s (merge-pathnames "m.lisp" dir) :direction :output :if-exists :supersede)
               (format s "(defpackage :ci-demo (:use :cl))~%"))
             (asdf:initialize-source-registry
              `(:source-registry (:directory ,(namestring dir)) :inherit-configuration))
             (asdf:clear-system "ci-demo")
             (let* ((ci (cl-repository-ci-lib:system-ci-plist "ci-demo"))
                    (with (cl-repository-ci-lib:ci-with ci '("extra")))
                    (sources (cl-repository-ci-lib:ci-sources ci)))
               (ok (cl-repository-ci-lib:ci-also-tests ci))
               (ok (member "dissect" with :test #'string=))
               (ok (member "extra" with :test #'string=))
               (ok (equal (first sources) '("rove" :ql)))))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest ci-defaults-when-absent
  (ok (eq (cl-repository-ci-lib:ci-also-tests nil) t))
  (ok (null (cl-repository-ci-lib:ci-with nil)))
  (ok (null (cl-repository-ci-lib:ci-sources nil)))
  (ok (null (cl-repository-ci-lib:ci-load-before-test nil)))
  (ok (null (cl-repository-ci-lib:ci-record-versions nil))))

(deftest split-ws-and-hooks
  (ok (equal (cl-repository-ci-lib:split-ws "dissect cl-stack-ssl")
             '("dissect" "cl-stack-ssl")))
  (ok (equal (cl-repository-ci-lib:split-ws "a, b") '("a" "b")))
  (let ((cl-repository-ci-lib::*extra-with* '("hooked")))
    (ok (member "hooked" (cl-repository-ci-lib:ci-with nil) :test #'string=))))

(deftest discover-asd-system-names-includes-tests
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-asd dir "http-encoding-chipz.asd"
                      :systems '("http-encoding-chipz" "http-encoding-chipz/tests"))
           (let ((names (cl-repository-ci-lib:discover-asd-system-names dir)))
             (ok (equal names '("http-encoding-chipz" "http-encoding-chipz/tests")))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest run.lisp-unshadows-checkout-before-client-load
  "Client load uses the OCI dest as a list registry, not a CL_SOURCE_REGISTRY string."
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (text (uiop:read-file-string (merge-pathnames ".github/actions/ci/run.lisp" root))))
    (ok (search "%load-client" text))
    (ok (search "CL_REPOSITORY_DEST" text))
    (ok (search ":ignore-inherited-configuration" text))
    (ok (search "clear-checkout-systems" text))
    (ok (not (search "client-bootstrap-registry" text)))))

(deftest run.lisp-readable-before-packager
  "ros -l run.lisp reads the whole file before %ensure-packager. Package-qualified
   packager/oci-client symbols blow up install+test (schema-protocol canary)."
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (text (uiop:read-file-string (merge-pathnames ".github/actions/ci/run.lisp" root))))
    (dolist (pkg '("cl-repository-packager/asdf-plugin:"
                   "cl-repository-packager/build-matrix:"
                   "cl-repository-packager/publisher:"
                   "cl-oci-client/auth:"
                   "cl-oci-client/registry:"))
      (ok (not (search pkg text)) pkg))))

(deftest publish.lisp-keeps-auto-package-spec-provides
  "Do not wipe :provides to (list system) — slash secondaries must stay annotated."
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (text (uiop:read-file-string (merge-pathnames ".github/actions/ci/publish.lisp" root))))
    (ok (not (search "(list system)" text)))
    (ok (search "filter-publish-provides" text))))

(deftest native-publish-loads-packager-via-client
  "Native publish bootstraps like canned ci phase:publish. No QL, no packager
   symbols in the files LOADed before ensure-systems."
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (entry (uiop:read-file-string
                 (merge-pathnames "scripts/ci/publish-native-package.lisp" root)))
         (ensure (uiop:read-file-string
                  (merge-pathnames "scripts/ci/ensure-packager.lisp" root)))
         (workflow (uiop:read-file-string
                    (merge-pathnames ".github/workflows/publish-native-package.yml" root))))
    (dolist (text (list entry ensure))
      (ok (not (search "ql:quickload" text)))
      (ok (not (search "quicklisp/setup.lisp" text)))
      (dolist (pkg '("cl-repository-packager/asdf-plugin:"
                     "cl-repository-packager/build-matrix:"
                     "cl-repository-packager/publisher:"
                     "cl-oci-client/auth:"
                     "cl-oci-client/registry:"))
        (ok (not (search pkg text)) pkg)))
    (ok (search "ensure-packager.lisp" entry))
    (ok (search "cl-repo:ensure-systems" ensure))
    (ok (search "setup-lisp@main" workflow))
    (ok (search "job.workflow_sha" workflow))
    ;; the comment beside it names github.workflow_sha; the expression must not appear
    (ok (not (search "${{ github.workflow_sha" workflow)))
    (ok (not (search "apt-get install -y sbcl" workflow)))
    (ok (not (search "quicklisp.lisp" workflow)))))

(deftest classpath-entries-keeps-existing-in-order
  "Only entries that exist survive; separator follows the platform flag."
  (let* ((dir (make-temp-dir))
         (jar (merge-pathnames "jna.jar" dir)))
    (with-open-file (s jar :direction :output :if-exists :supersede)
      (write-string "" s))
    (let ((cp (format nil "~a:~a:~a" (namestring jar) "/nonexistent/x.jar"
                      (namestring dir))))
      (ok (equal (cl-repository-ci-lib:classpath-entries cp nil)
                 (list (namestring (probe-file jar))
                       (namestring (probe-file dir))))))
    (ok (equal (cl-repository-ci-lib:classpath-entries
                (format nil "~a;/nonexistent/y.jar" (namestring jar)) t)
               (list (namestring (probe-file jar)))))
    (ok (null (cl-repository-ci-lib:classpath-entries nil)))
    (ok (null (cl-repository-ci-lib:classpath-entries "" nil)))
    (uiop:delete-directory-tree dir :validate t)))

(deftest ci-action-files-read-balanced
  "Every .lisp file of the canned CI action reads to the end. This suite never
   loads run.lisp, so an unbalanced edit (#84) broke every repo's CI first.
   *READ-SUPPRESS* reads the structure without needing the packages."
  (let ((dir (merge-pathnames ".github/actions/ci/"
                              (uiop:pathname-directory-pathname
                               (asdf:system-source-file "cl-repository-packager")))))
    (dolist (file (directory (merge-pathnames "*.lisp" dir)))
      (ok (handler-case
              (with-open-file (in file)
                (let ((*read-suppress* t) (*read-eval* nil))
                  (loop until (eq (read in nil in) in))
                  t))
            (end-of-file () nil)
            (reader-error () nil))
          (format nil "~a reads to the end" (file-namestring file))))))

(deftest asd-system-versions-read-literal-version
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-asd dir "json-protocol.asd" :systems '("json-protocol" "json-protocol/tests")
                                              :extra ":version \"0.2.1\"")
           (write-asd dir "json-backend-jzon.asd" :systems '("json-backend-jzon")
                                                  :extra ":version \"0.2.0\"")
           (write-asd dir "computed.asd" :systems '("computed")
                                         :extra ":version (:read-file-form \"v.sexp\")")
           (let ((pairs (cl-repository-ci-lib:discover-asd-system-versions dir)))
             (ok (equal (cdr (assoc "json-protocol" pairs :test #'string=)) "0.2.1"))
             (ok (equal (cdr (assoc "json-backend-jzon" pairs :test #'string=)) "0.2.0"))
             (ok (assoc "computed" pairs :test #'string=))
             (ok (null (cdr (assoc "computed" pairs :test #'string=))))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-617-ci-discovery-with-read-time-forms
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-asd dir "foo.asd" :systems '("foo") :extra ":author #.(error \"ran\") :version \"1.2\"")
           (ok (equal "foo" (cl-repository-ci-lib:discover-primary-system dir)))
           (ok (equal '(("foo" . "1.2")) (cl-repository-ci-lib:discover-asd-system-versions dir)))
           (ok (= 1 (length (cl-repository-ci-lib:primary-asd-files dir))))
           (with-open-file (s (merge-pathnames "foo.asd" dir) :direction :output :if-exists :supersede)
             (write-string "(defsystem \"foo\"" s))
           (let ((e (handler-case (cl-repository-ci-lib:discover-primary-system dir) (error (e) e))))
             (ok (search "foo.asd" (princ-to-string e)) "names the file")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest publish-provides-system-first-drops-other-versions
  "json-protocol#19: every job of a multi-.asd checkout pushed to the first
   sibling's repo and mounted itself onto the others at its own tag."
  (let ((declared '(("json-backend-jzon" . "0.2.0")
                    ("json-backend-yason" . "0.2.0")
                    ("json-protocol" . "0.2.1")
                    ("extras" . nil))))
    (multiple-value-bind (kept dropped)
        (cl-repository-ci-lib:publish-provides
         "json-protocol" "0.2.1"
         '("json-backend-jzon" "json-backend-yason" "json-protocol" "json-protocol/x" "extras")
         declared)
      (ok (equal kept '("json-protocol" "json-protocol/x" "extras")))
      (ok (equal dropped '("json-backend-jzon" "json-backend-yason"))))
    (multiple-value-bind (kept dropped)
        (cl-repository-ci-lib:publish-provides
         "json-backend-yason" "0.2.0"
         '("json-backend-jzon" "json-backend-yason" "json-protocol")
         declared)
      (ok (equal kept '("json-backend-yason" "json-backend-jzon")))
      (ok (equal dropped '("json-protocol"))))))

(deftest check-publish-version-refuses-mismatched-tag
  (ok (equal (cl-repository-ci-lib:check-publish-version "foo" nil "1.0") "1.0"))
  (ok (equal (cl-repository-ci-lib:check-publish-version "foo" "1.0" "1.0") "1.0"))
  (ok (equal (cl-repository-ci-lib:check-publish-version "cffi" "0.24.1" nil) "0.24.1"))
  (ok (signals (cl-repository-ci-lib:check-publish-version "json-backend-jzon" "0.2.1" "0.2.0")
               'cl-repository-ci-lib:publish-version-mismatch))
  (ok (equal (handler-bind ((cl-repository-ci-lib:publish-version-mismatch #'continue))
               (cl-repository-ci-lib:check-publish-version "foo" "2.0" "1.0"))
             "2.0")))

(deftest own-provides-explicit-system-drops-same-version-siblings
  "cl-repository#109: json-protocol 0.2.0 rebuild — every sibling shared the
   version, so each matrix job mounted its index onto the others' tags."
  (let ((dir (make-temp-dir))
        (provides '("json-backend-yason" "json-backend-jzon" "json-protocol"
                    "json-backend-yason/x")))
    (unwind-protect
         (progn
           (write-asd dir "json-protocol.asd" :systems '("json-protocol" "json-protocol/tests"))
           (write-asd dir "json-backend-jzon.asd" :systems '("json-backend-jzon"))
           (write-asd dir "json-backend-yason.asd"
                      :systems '("json-backend-yason" "json-backend-yason/x"))
           (ok (= 3 (length (cl-repository-ci-lib:primary-asd-files dir))))
           (multiple-value-bind (kept dropped)
               (cl-repository-ci-lib:own-provides
                "json-backend-yason" provides
                :explicit-system "json-backend-yason" :source-dir dir)
             (ok (equal kept '("json-backend-yason" "json-backend-yason/x")))
             (ok (equal dropped '("json-backend-jzon" "json-protocol"))))
           (testing "declared :provides wins"
             (ok (equal (cl-repository-ci-lib:own-provides
                         "json-backend-yason" provides
                         :explicit-system "json-backend-yason"
                         :declared-provides '("json-backend-yason" "json-protocol")
                         :source-dir dir)
                        provides)))
           (testing "discovered system keeps provides"
             (ok (equal (cl-repository-ci-lib:own-provides
                         "json-backend-yason" provides :source-dir dir)
                        provides))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest own-provides-single-asd-keeps-provides
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-asd dir "foo.asd" :systems '("foo" "foo-extra" "foo/tests"))
           (ok (equal (cl-repository-ci-lib:own-provides
                       "foo" '("foo" "foo-extra") :explicit-system "foo" :source-dir dir)
                      '("foo" "foo-extra"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-168-each-matrix-job-publishes-its-own-title-and-description
  "cl-repository#168: mail-protocol 0.2.0 (published 2026-09-13) carries
   mail-backend-memory's title and description: every matrix job of the
   multi-.asd checkout mounted its index onto the siblings' tags, and the
   last one won (#109). Since #109 (114a33f, 2026-11-20) a job that names its
   system keeps only that system (as publish.lisp computes it), and the spec
   it publishes is that system's: title and description from its own
   defsystem."
  (with-asdf-state ()
    (let ((dir (make-temp-dir)))
      (unwind-protect
           (progn
             (write-asd dir "mp168-backend-memory.asd"
                        :systems '("mp168-backend-memory")
                        :extra ":version \"0.2.0\" :description \"backend: record sends in memory\"")
             (write-asd dir "mp168-protocol.asd"
                        :systems '("mp168-protocol")
                        :extra ":version \"0.2.0\" :description \"the mail protocol\"")
             (asdf:initialize-source-registry
              `(:source-registry (:directory ,(namestring dir)) :inherit-configuration))
             (loop for (system description) in '(("mp168-protocol" "the mail protocol")
                                                 ("mp168-backend-memory" "backend: record sends in memory"))
                   do (asdf:clear-system system)
                      (let* ((spec (cl-repository-packager/asdf-plugin:auto-package-spec system))
                             (kept (cl-repository-ci-lib:own-provides
                                    system
                                    (cl-repository-packager/asdf-plugin:filter-publish-provides
                                     system (cl-repository-packager/build-matrix:package-spec-provides spec))
                                    :explicit-system system :source-dir dir))
                             (ann (cl-repository-packager/build-matrix::make-annotations spec)))
                        (ok (equal kept (list system)) (format nil "~a mounts no sibling" system))
                        (ok (equal system (gethash cl-oci/annotations:+ann-title+ ann))
                            (format nil "~a: its own title" system))
                        (ok (equal description (gethash cl-oci/annotations:+ann-description+ ann))
                            (format nil "~a: its own description" system)))))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest sibling-asd-files-are-the-unprovided-ones
  "cl-repository#117: cli-backend-clingon:0.2.0 shipped a stale cli-protocol.asd."
  (let ((dir (make-temp-dir)))
    (unwind-protect
         (progn
           (write-asd dir "cli-protocol.asd" :systems '("cli-protocol" "cli-protocol/tests"))
           (write-asd dir "cli-backend-clingon.asd" :systems '("cli-backend-clingon"))
           (write-asd dir "cli-backend-adopt.asd" :systems '("cli-backend-adopt"))
           (write-asd dir "cli-backend-clingon-tests.asd" :systems '("cli-backend-clingon-tests"))
           (ok (equal (sort (mapcar #'pathname-name
                                    (cl-repository-ci-lib:sibling-asd-files
                                     dir '("cli-backend-clingon")))
                            #'string<)
                      '("cli-backend-adopt" "cli-protocol")))
           (ok (null (cl-repository-ci-lib:sibling-asd-files
                      dir '("cli-protocol" "cli-backend-clingon" "cli-backend-adopt")))
               "declared provides keep their .asd files")
           (ok (null (cl-repository-ci-lib:sibling-asd-files dir '("renamed-package")))
               "no own .asd: nothing is a sibling"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest ci-action-has-run-phase
  "cl-repository#103: phase run = cl-repo run -- <command> in working-directory."
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (run (uiop:read-file-string (merge-pathnames ".github/actions/ci/run.lisp" root)))
         (action (uiop:read-file-string (merge-pathnames ".github/actions/ci/action.yml" root))))
    (ok (search "((string= phase \"run\") (%run-run)" run))
    (ok (search "CL_REPO_RUN_ARGV_FILE" run))
    (ok (search "working-directory: ${{ inputs.working-directory }}" action))
    (ok (search "CL_REPO_RUN_COMMAND: ${{ inputs.command }}" action))))

(deftest publish-stages-are-logged
  "cl-repository#135: a hung publish printed nothing for 30 minutes. Each
   stage prints a timestamped line, so the log shows where it stopped."
  (let ((line (cl-repository-ci-lib:stage-line
               "build layers" :detail "x" :since (encode-universal-time 0 54 16 22 11 2026 0)
               :time (encode-universal-time 12 54 16 22 11 2026 0))))
    (ok (string= line "; ci: [2026-11-22T16:54:12Z] stage build layers (x), previous stage took 12s")))
  (ok (string= (cl-repository-ci-lib:stage-line
                "push" :time (encode-universal-time 5 4 3 2 1 2026 0))
               "; ci: [2026-01-02T03:04:05Z] stage push"))
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (run (uiop:read-file-string (merge-pathnames ".github/actions/ci/run.lisp" root)))
         (publish (uiop:read-file-string (merge-pathnames ".github/actions/ci/publish.lisp" root))))
    (dolist (stage '("load client" "resolve" "install packager" "install deps" "load packager"))
      (ok (search (format nil "(cl-repository-ci-lib:log-stage ~s" stage) run) stage))
    (dolist (stage '("package spec" "build layers" "push" "done"))
      (ok (search (format nil "(cl-repository-ci-lib:log-stage ~s" stage) publish) stage)))
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager"))))
    (dolist (wf '("publish-source.yml" "publish-native-package.yml"))
      (ok (search "timeout-minutes: ${{ inputs.timeout-minutes }}"
                  (uiop:read-file-string (merge-pathnames (format nil ".github/workflows/~a" wf) root)))
          wf))))

(deftest prebuilt-client-fasl-translations
  "A prebuilt client tree (cl-repo-bin) carries its fasls in
   _fasl/<fasl-key>/; the translation maps the tree there
   wherever it was extracted. A source tree (no _fasl/) gets none."
  (with-asdf-state ()
    (let ((dir (make-temp-dir)))
      (unwind-protect
           (progn
             (ok (null (cl-repository-ci-lib:client-fasl-translations (namestring dir))))
             (setf dir (truename dir))
             (ok (null (cl-repository-ci-lib:client-fasl-translations nil)))
             (ok (null (cl-repository-ci-lib:client-fasl-translations "")))
             (ensure-directories-exist (merge-pathnames "_fasl/" dir))
             (let ((fasl (cl-repository-ci-lib:client-fasl-directory (namestring dir))))
               (ok (equal (pathname-directory fasl)
                          (append (pathname-directory dir)
                                  (list "_fasl" (cl-repository-ci-lib:fasl-key))))))
             (let* ((entries (cl-repository-ci-lib:client-fasl-translations (namestring dir)))
                    (source (merge-pathnames "cl-oci-1.0.0/src/a.lisp" dir)))
               (ok (= 1 (length entries)))
               (asdf:initialize-output-translations
                `(:output-translations ,@entries :ignore-inherited-configuration))
               (let ((out (asdf:apply-output-translations source)))
                 (ok (equal (pathname-directory out)
                            (append (pathname-directory dir)
                                    (list "_fasl" (cl-repository-ci-lib:fasl-key)
                                          "cl-oci-1.0.0" "src"))))
                 (ok (equal (pathname-name out) "a")))))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

;;; cl-repository#370: publish loaded the packager and cl-oci-client with the
;;; install tree first on the registry. The install tree had fast-http 0.3.1,
;;; the client image ran 0.3.0, and ASDF recompiled it over the live copy:
;;; "attempt to redefine the STRUCTURE-OBJECT class ... incompatibly".

(defun write-text (path text)
  (ensure-directories-exist path)
  (with-open-file (s path :direction :output :if-exists :supersede)
    (write-string text s))
  path)

(defun write-struct-tree (dir dep top version slots)
  "DEP at VERSION defining a struct with SLOTS; TOP (when given) depends on DEP."
  (write-text (merge-pathnames (format nil "~a.asd" dep) dir)
              (format nil "(defsystem ~s :version ~s :components ((:file \"dep\")))~%"
                      dep version))
  (write-text (merge-pathnames "dep.lisp" dir)
              (format nil "(defpackage ~s (:use :cl))~%(in-package ~s)~%(defstruct box ~{~a ~})~%"
                      (string-upcase dep) (string-upcase dep) slots))
  (when top
    (write-text (merge-pathnames (format nil "~a.asd" top) dir)
                (format nil "(defsystem ~s :depends-on (~s) :components ((:file \"top\")))~%"
                        top dep))
    (write-text (merge-pathnames "top.lisp" dir)
                (format nil "(defpackage ~s (:use :cl))~%" (string-upcase top)))))

(defun call-with-two-struct-copies (fn)
  "Load an old DEP from one tree, put a tree with an incompatible newer DEP and
   a TOP that needs it on the registry, and call FN with TOP's name and DEP's."
  (call-with-asdf-state
   (lambda ()
     (with-fixture (root scratch-directory)
       (let* ((tag (format nil "~36r" (random (expt 36 6))))
              (dep (format nil "r370-dep-~a" tag))
              (top (format nil "r370-top-~a" tag))
              (old (merge-pathnames "old/" root))
              (new (merge-pathnames "new/" root)))
         (write-struct-tree old dep nil "0.3.0" '("a"))
         (write-struct-tree new dep top "0.3.1" '("a" "b" "c"))
         ;; Each step in a session of its own, as the top-level loads of the
         ;; CI script: the test-op session caches the first answer for DEP.
         (asdf/session:with-asdf-session (:override t :override-cache t)
           (asdf:load-asd (merge-pathnames (format nil "~a.asd" dep) old))
           (asdf:load-system dep))
         (push new asdf:*central-registry*)
         (asdf/session:with-asdf-session (:override t :override-cache t)
           (funcall fn top dep old)))))))

(deftest plain-load-recompiles-a-loaded-system-incompatibly
  "The failure itself: the newer copy on the registry is loaded over the live one."
  (call-with-two-struct-copies
   (lambda (top dep old)
     (declare (ignore dep old))
     (ok (signals (let ((*error-output* (make-broadcast-stream)))
                    (asdf:load-system top)))))))

(deftest load-keeping-loaded-systems-leaves-the-image-copies
  "LOAD-KEEPING-LOADED-SYSTEMS loads TOP against the copy of DEP this image runs."
  (call-with-two-struct-copies
   (lambda (top dep old)
     (ok (cl-repository-ci-lib:load-keeping-loaded-systems (list top)))
     (ok (asdf:component-loaded-p top))
     (ok (uiop:subpathp (truename (asdf:system-source-file (asdf:registered-system dep)))
                       (truename old)))
     (ok (equal "0.3.0" (asdf:component-version (asdf:registered-system dep)))))))

(deftest walk-outside-the-pin-replaces-the-loaded-registration
  "0.30.8 pinned only the load. The publish dependency walk had already read
   the newer .asd: DEP was registered anew, no longer loaded, so the pin had
   nothing to keep and the load took the newer copy."
  (call-with-two-struct-copies
   (lambda (top dep old)
     (asdf:find-system dep)
     (ok (not (asdf:component-loaded-p dep)))
     (let ((*error-output* (make-broadcast-stream)))
       (ignore-errors (cl-repository-ci-lib:load-keeping-loaded-systems (list top))))
     (ok (not (uiop:subpathp (truename (asdf:system-source-file (asdf:registered-system dep)))
                             (truename old)))))))

(deftest call-keeping-loaded-systems-covers-the-walk
  "CALL-KEEPING-LOADED-SYSTEMS around the walk and the load: DEP keeps the
   copy this image runs, TOP loads against it."
  (call-with-two-struct-copies
   (lambda (top dep old)
     (ok (cl-repository-ci-lib:call-keeping-loaded-systems
          (lambda ()
            (asdf:find-system dep)
            (asdf:find-system top)
            (asdf:load-system top)
            t)))
     (ok (asdf:component-loaded-p top))
     (ok (asdf:component-loaded-p dep))
     (ok (uiop:subpathp (truename (asdf:system-source-file (asdf:registered-system dep)))
                        (truename old))))))

;;; cl-repository#375: the ci action takes the client's copy of a package
;;; cl-repo.lock locks at another version (accept), and keeps the lock.

(deftest issue-375-client-tree-mode-defaults-to-accept
  (ok (eq :accept (cl-repository-ci-lib:client-tree-mode nil)) "unset: accept")
  (ok (eq :accept (cl-repository-ci-lib:client-tree-mode "")) "empty: accept")
  (ok (eq :install (cl-repository-ci-lib:client-tree-mode "install")))
  (ok (eq :accept (cl-repository-ci-lib:client-tree-mode " Accept ")))
  (ok (eq :error (cl-repository-ci-lib:client-tree-mode "error")))
  (ok (signals (cl-repository-ci-lib:client-tree-mode "maybe")) "anything else is an error"))

(deftest issue-375-apply-client-tree-mode-sets-the-client
  "APPLY-CLIENT-TREE-MODE sets the client's *CLIENT-TREE-DRIFT* and turns
   off the lock write for accept, by name: an older client lacks them."
  (let ((pkg (make-package (format nil "CI-LIB-TEST-SYNC-LOCK-~a" (random 1000000)) :use '())))
    (unwind-protect
         (let ((drift (intern "*CLIENT-TREE-DRIFT*" pkg))
               (writes (intern "*CLIENT-TREE-ACCEPT-WRITES-LOCK*" pkg)))
           (setf (symbol-value drift) :error
                 (symbol-value writes) t)
           (ok (eq :accept (cl-repository-ci-lib:apply-client-tree-mode
                            :accept :package (package-name pkg))))
           (ok (eq :accept (symbol-value drift)))
           (ok (null (symbol-value writes)) "accept leaves cl-repo.lock alone")
           (cl-repository-ci-lib:apply-client-tree-mode :install :package (package-name pkg))
           (ok (eq :install (symbol-value drift)))
           (unintern writes pkg)
           (ok (eq :error (cl-repository-ci-lib:apply-client-tree-mode
                           :error :package (package-name pkg)))
               "a client without the lock switch still gets the mode")
           (ok (eq :error (symbol-value drift))))
      (delete-package pkg)))
  (ok (null (cl-repository-ci-lib:apply-client-tree-mode :accept :package "NO-SUCH-PACKAGE-375"))
      "no client package: nothing set"))

;;; cl-repository#426: a version already on the registry is not pushed again
;;; (a rebuild gets a new digest). The force input republishes on purpose.

(deftest issue-426-publish-force-p
  (ok (null (cl-repository-ci-lib:publish-force-p nil)) "unset: no force")
  (ok (null (cl-repository-ci-lib:publish-force-p "")) "empty: no force")
  (ok (null (cl-repository-ci-lib:publish-force-p "false")))
  (ok (null (cl-repository-ci-lib:publish-force-p " 0 ")))
  (ok (cl-repository-ci-lib:publish-force-p "true"))
  (ok (cl-repository-ci-lib:publish-force-p "TRUE"))
  (ok (cl-repository-ci-lib:publish-force-p "1"))
  (ok (signals (cl-repository-ci-lib:publish-force-p "maybe")) "anything else is an error"))

(deftest issue-426-publish-skip-p
  (flet ((exists (answer)
           (lambda (repository version)
             (declare (ignore repository version))
             answer)))
    (ok (cl-repository-ci-lib:publish-skip-p "ns/foo" "1.0.0" :exists-p (exists t))
        "on the registry: skip")
    (ok (null (cl-repository-ci-lib:publish-skip-p "ns/foo" "1.0.0" :exists-p (exists nil)))
        "not on the registry: publish")
    (ok (null (cl-repository-ci-lib:publish-skip-p "ns/foo" "1.0.0"
                                                   :exists-p (exists t) :force t))
        "force: publish again")
    (let ((seen nil))
      (cl-repository-ci-lib:publish-skip-p
       "ns/foo" "1.0.0" :exists-p (lambda (r v) (setf seen (list r v)) nil))
      (ok (equal '("ns/foo" "1.0.0") seen) "asks for that repository and tag"))
    (ok (null (cl-repository-ci-lib:publish-skip-p
               "ns/foo" "1.0.0" :exists-p (lambda (r v)
                                            (declare (ignore r v))
                                            (error "registry down"))))
        "the check fails: publish, as before")))

(deftest issue-426-publish-checks-the-registry-first
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (publish (uiop:read-file-string (merge-pathnames ".github/actions/ci/publish.lisp" root)))
         (action (uiop:read-file-string (merge-pathnames ".github/actions/ci/action.yml" root)))
         (workflow (uiop:read-file-string
                    (merge-pathnames ".github/workflows/publish-source.yml" root))))
    (ok (search "(cl-repository-ci-lib:publish-skip-p" publish))
    (ok (search "cl-oci-client/pull:manifest-exists-p" publish))
    (ok (< (search "publish-skip-p" publish) (search "(unless skip" publish)
           (search "publish-package" publish))
        "the check comes before the build and the push")
    (ok (search "CL_REPO_PUBLISH_FORCE: ${{ inputs.force }}" action))
    (ok (search "force: ${{ inputs.force }}" workflow))))

(deftest issue-496-publish-uses-tested-qlot-and-checks-the-fallback
  (let* ((root (uiop:pathname-directory-pathname
                (asdf:system-source-file "cl-repository-packager")))
         (job (uiop:read-file-string (merge-pathnames ".github/workflows/publish.yml" root)))
         (setup (search "source .github/actions/setup-roswell/qlot.sh" job))
         (install (search "qlot install" job :start2 (or setup 0)))
         (hook (search "*debugger-hook*" job))
         (backend (search "(asdf:load-system \"http-backend-dexador\"" job))
         (publish (search "-l /tmp/publish.lisp" job)))
    (ok (and setup install (< setup install)) "tag jobs install with the Qlot release used in CI")
    (ok (and hook backend publish (< hook backend publish))
        "fail on missing fallback dependencies before pushing any blobs")))
