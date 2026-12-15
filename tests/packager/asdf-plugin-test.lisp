(defpackage :cl-repository-packager/tests/asdf-plugin-test
  (:use :cl :rove)
  (:import-from :cl-repository-packager/asdf-plugin
                #:auto-package-spec
                #:collect-external-depends-on
                #:package-depends-on
                #:filter-publish-provides
                #:test-system-name-p)
  (:import-from :cl-repository-packager/build-matrix
                #:package-spec #:package-spec-name #:package-spec-version
                #:package-spec-overlays))
(in-package :cl-repository-packager/tests/asdf-plugin-test)

(defun asdf-state ()
  "The ASDF state a test here may change, as a plist: source registry,
   central registry, output translations, and each registered system's name
   with its object. Two snapshots of unchanged state are EQUAL."
  (list :source-registry-parameter asdf/source-registry:*source-registry-parameter*
        :source-registry asdf/source-registry:*source-registry*
        :central-registry (copy-list asdf:*central-registry*)
        :output-translations-parameter asdf/output-translations:*output-translations-parameter*
        :output-translations asdf/output-translations:*output-translations*
        :systems (sort (mapcar (lambda (name) (cons name (asdf:registered-system name)))
                               (asdf:registered-systems))
                       #'string< :key #'car)))

(defun restore-asdf-state (state)
  "Put back the ASDF STATE an ASDF-STATE snapshot holds: the registries and
   translations as they were, systems registered since cleared, systems
   cleared or replaced since registered again."
  (setf asdf/source-registry:*source-registry-parameter* (getf state :source-registry-parameter)
        asdf/source-registry:*source-registry* (getf state :source-registry)
        asdf:*central-registry* (getf state :central-registry)
        asdf/output-translations:*output-translations-parameter*
        (getf state :output-translations-parameter)
        asdf/output-translations:*output-translations* (getf state :output-translations))
  (let ((systems (getf state :systems)))
    (dolist (name (asdf:registered-systems))
      (unless (eq (asdf:registered-system name) (cdr (assoc name systems :test #'string=)))
        (asdf:clear-system name)))
    (loop for (name . system) in systems
          unless (eq system (asdf:registered-system name))
            do (asdf/system-registry:register-system system))))

(defun call-with-asdf-state (fn)
  "Call FN, then restore the ASDF state it changed (ASDF-STATE), also when
   it fails: a live image keeps finding its systems (#423)."
  (let ((state (asdf-state)))
    (unwind-protect (funcall fn)
      (restore-asdf-state state))))

(defmacro with-asdf-state (() &body body)
  "BODY under CALL-WITH-ASDF-STATE."
  `(call-with-asdf-state (lambda () ,@body)))

(defun make-temp-system-dir ()
  "Create a temp directory with a .asd that uses :properties :cl-repo."
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-asd-test-~a/" (get-universal-time))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (with-open-file (s (merge-pathnames "asd-test.asd" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defsystem \"asd-test\"~%")
      (format s "  :version \"2.0.0\"~%")
      (format s "  :author \"Test Author\"~%")
      (format s "  :license \"MIT\"~%")
      (format s "  :description \"System with embedded OCI config\"~%")
      (format s "  :properties (:cl-repo (:cffi-libraries (\"libfoo\")~%")
      (format s "                         :provides (\"asd-test\" \"asd-test/extras\")~%")
      (format s "                         :overlays ((:platform (:os \"linux\" :arch \"amd64\")~%")
      (format s "                                     :native-paths (\"lib/libfoo.so\")))))~%")
      (format s "  :components ((:file \"main\")))~%"))
    (with-open-file (s (merge-pathnames "main.lisp" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defpackage :asd-test (:use :cl))~%"))
    dir))

(deftest auto-package-spec-reads-standard-fields
  (let ((dir (make-temp-system-dir)))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
             (asdf:clear-system "asd-test")
             (let ((spec (auto-package-spec "asd-test")))
               (ok (string= (package-spec-name spec) "asd-test"))
               (ok (string= (package-spec-version spec) "2.0.0"))))
        (asdf:clear-system "asd-test")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest auto-package-spec-reads-cl-repo-properties
  (let ((dir (make-temp-system-dir)))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
             (asdf:clear-system "asd-test")
             (let ((spec (auto-package-spec "asd-test")))
               ;; :provides from :cl-repo
               (ok (equal (cl-repository-packager/build-matrix::package-spec-provides spec)
                          '("asd-test" "asd-test/extras")))
               ;; :cffi-libraries from :cl-repo
               (ok (equal (cl-repository-packager/build-matrix::package-spec-cffi-libraries spec)
                          '("libfoo")))
               ;; :overlays from :cl-repo
               (ok (= (length (package-spec-overlays spec)) 1))
               (let ((overlay (first (package-spec-overlays spec))))
                 (ok (string= (cl-repository-packager/build-matrix::overlay-spec-os overlay) "linux"))
                 (ok (string= (cl-repository-packager/build-matrix::overlay-spec-arch overlay) "amd64"))
                 (ok (= (length (cl-repository-packager/build-matrix::overlay-spec-layers overlay)) 1))
                 (ok (string=
                      (getf (first (cl-repository-packager/build-matrix::overlay-spec-layers overlay))
                            :role)
                      "native-library")))))
        (asdf:clear-system "asd-test")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest auto-package-spec-reads-unified-overlay-layers
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-asd-test3-~a/" (get-universal-time))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (with-open-file (s (merge-pathnames "asd-test3.asd" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defsystem \"asd-test3\"~%")
      (format s "  :version \"3.0.0\"~%")
      (format s "  :properties (:cl-repo~%")
      (format s "               (:overlays ((:platform (:os \"linux\" :arch \"amd64\")~%")
      (format s "                            :layers ((:role \"native-library\"~%")
      (format s "                                      :files ((\"lib/libfoo.so\" . \"libfoo.so\")))~%")
      (format s "                                     (:role \"custom-role\"~%")
      (format s "                                      :files ((\"meta/marker.txt\" . \"marker.txt\"))))))))~%")
      (format s "  :components ((:file \"m\")))~%"))
    (with-open-file (s (merge-pathnames "m.lisp" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defpackage :asd-test3 (:use :cl))~%"))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
             (asdf:clear-system "asd-test3")
             (let* ((spec (auto-package-spec "asd-test3"))
                    (overlay (first (package-spec-overlays spec)))
                    (layers (cl-repository-packager/build-matrix::overlay-spec-layers overlay)))
               (ok (= (length layers) 2))
               (ok (string= (getf (first layers) :role) "native-library"))
               (ok (string= (getf (second layers) :role) "custom-role"))))
        (asdf:clear-system "asd-test3")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest auto-package-spec-defaults-provides-to-system-name
  (testing "When no :provides in :cl-repo, defaults to system name"
    (let ((dir (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "cl-repo-asd-test2-~a/" (get-universal-time))
                                 (uiop:temporary-directory)))))
      (ensure-directories-exist dir)
      (with-open-file (s (merge-pathnames "asd-test2.asd" dir)
                         :direction :output :if-exists :supersede)
        (format s "(defsystem \"asd-test2\" :version \"1.0\" :components ((:file \"m\")))~%"))
      (with-open-file (s (merge-pathnames "m.lisp" dir)
                         :direction :output :if-exists :supersede)
        (format s "(defpackage :asd-test2 (:use :cl))~%"))
      (with-asdf-state ()
        (unwind-protect
             (progn
               (asdf:initialize-source-registry
                `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
               (asdf:clear-system "asd-test2")
               (let ((spec (auto-package-spec "asd-test2")))
                 (ok (equal (cl-repository-packager/build-matrix::package-spec-provides spec)
                            '("asd-test2")))
                 (ok (null (cl-repository-packager/build-matrix::package-spec-cffi-libraries spec)))
                 (ok (null (package-spec-overlays spec)))))
          (asdf:clear-system "asd-test2")
          (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(deftest auto-package-spec-ignores-ci-plist
  (testing ":ci extras do not leak into package-spec"
    (let ((dir (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "cl-repo-asd-ci-~a/" (get-universal-time))
                                 (uiop:temporary-directory)))))
      (ensure-directories-exist dir)
      (with-open-file (s (merge-pathnames "asd-ci.asd" dir)
                         :direction :output :if-exists :supersede)
        (format s "(defsystem \"asd-ci\"~%")
        (format s "  :version \"1.2.3\"~%")
        (format s "  :properties (:cl-repo (:provides (\"asd-ci\")~%")
        (format s "                         :ci (:with (\"dissect\") :sources ((\"rove\" :ql)))))~%")
        (format s "  :components ((:file \"m\")))~%"))
      (with-open-file (s (merge-pathnames "m.lisp" dir)
                         :direction :output :if-exists :supersede)
        (format s "(defpackage :asd-ci (:use :cl))~%"))
      (with-asdf-state ()
        (unwind-protect
             (progn
               (asdf:initialize-source-registry
                `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
               (asdf:clear-system "asd-ci")
               (let ((spec (auto-package-spec "asd-ci")))
                 (ok (string= (package-spec-name spec) "asd-ci"))
                 (ok (string= (package-spec-version spec) "1.2.3"))
                 (ok (equal (cl-repository-packager/build-matrix::package-spec-provides spec)
                            '("asd-ci")))))
          (asdf:clear-system "asd-ci")
          (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))))

(deftest collect-external-depends-on-package-inferred
  "PIS children stay in-tree; only foreign systems go in the package-spec."
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-pis-~a/" (get-universal-time))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (with-open-file (s (merge-pathnames "pis-demo.asd" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defsystem \"pis-demo\"~%")
      (format s "  :class :package-inferred-system~%")
      (format s "  :version \"1.0.0\"~%")
      (format s "  :depends-on (\"pis-demo/main\"))~%"))
    (with-open-file (s (merge-pathnames "main.lisp" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defpackage #:pis-demo/main (:use #:cl #:pis-demo/core))~%"))
    (with-open-file (s (merge-pathnames "core.lisp" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defpackage #:pis-demo/core (:use #:cl) (:import-from #:alexandria #:ensure-list))~%"))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
             (asdf:clear-system "pis-demo")
             (let* ((sys (asdf:find-system "pis-demo"))
                    (deps (collect-external-depends-on sys)))
               (ok (not (member "pis-demo/main" deps :test #'string=)))
               (ok (not (member "pis-demo/core" deps :test #'string=)))
               (ok (member "alexandria" deps :test #'string=))))
        (asdf:clear-system "pis-demo")
        (ignore-errors (asdf:clear-system "pis-demo/main"))
        (ignore-errors (asdf:clear-system "pis-demo/core"))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest collect-external-depends-on-includes-defsystem-depends-on
  "cl-stack-brotli's metadata listed cffi but not asdf-native, so consumers
   installed it without the system ASDF needs to read its .asd."
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-dsd-~a/" (get-universal-time))
                               (uiop:temporary-directory))))
        (def-dir (uiop:ensure-directory-pathname
                  (merge-pathnames (format nil "cl-repo-dsd-def-~a/" (get-universal-time))
                                   (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (ensure-directories-exist def-dir)
    (with-open-file (s (merge-pathnames "dsd-definer.asd" def-dir)
                       :direction :output :if-exists :supersede)
      (format s "(defsystem \"dsd-definer\")~%"))
    (with-open-file (s (merge-pathnames "dsd-demo.asd" dir)
                       :direction :output :if-exists :supersede)
      (format s "(defsystem \"dsd-demo\" :defsystem-depends-on (\"dsd-definer\")~%")
      (format s "  :depends-on (\"alexandria\"))~%"))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:directory ,(namestring dir))
                                 (:directory ,(namestring def-dir))
                :inherit-configuration))
             (asdf:clear-system "dsd-demo")
             (let ((deps (collect-external-depends-on (asdf:find-system "dsd-demo"))))
               (ok (member "dsd-definer" deps :test #'equal))
               (ok (member "alexandria" deps :test #'equal))))
        (asdf:clear-system "dsd-demo")
        (asdf:clear-system "dsd-definer")
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)
        (uiop:delete-directory-tree def-dir :validate t :if-does-not-exist :ignore)))))

(deftest filter-publish-provides-keeps-slash-drops-tests
  (ok (test-system-name-p "ai-agent-protocol/tests"))
  (ok (not (test-system-name-p "ai-agent-protocol/mcp")))
  (ok (equal (filter-publish-provides
              "ai-agent-protocol"
              '("ai-agent-protocol" "ai-agent-protocol/mcp"
                "ai-agent-protocol/ag-ui" "ai-agent-protocol/tests"))
             '("ai-agent-protocol" "ai-agent-protocol/mcp" "ai-agent-protocol/ag-ui")))
  (ok (equal (filter-publish-provides "foo" '("foo-test" "foo/bar"))
             '("foo" "foo/bar"))))

(deftest filter-publish-provides-puts-system-first
  "PUBLISH-PACKAGE pushes to the first name's repo. Publishing json-protocol
   from a checkout that also holds json-backend-*.asd pushed to
   json-backend-jzon (json-protocol#19)."
  (ok (equal (filter-publish-provides
              "json-protocol"
              '("json-backend-jzon" "json-backend-yason" "json-protocol"))
             '("json-protocol" "json-backend-jzon" "json-backend-yason"))))

(deftest auto-package-spec-puts-system-first-among-siblings
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-asd-sib-~a/" (get-universal-time))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (dolist (name '("sib-a" "sib-b" "sib-z"))
      (with-open-file (s (merge-pathnames (format nil "~a.asd" name) dir)
                         :direction :output :if-exists :supersede)
        (format s "(defsystem ~s :version \"1.0\" :components ((:file \"m\")))~%" name)))
    (with-open-file (s (merge-pathnames "m.lisp" dir) :direction :output :if-exists :supersede)
      (format s "(in-package :cl-user)~%"))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
             (asdf:clear-system "sib-z")
             (let ((provides (cl-repository-packager/build-matrix::package-spec-provides
                              (auto-package-spec "sib-z"))))
               (ok (string= (first provides) "sib-z"))
               (ok (equal (sort (copy-list provides) #'string<) '("sib-a" "sib-b" "sib-z")))))
        (dolist (name '("sib-a" "sib-b" "sib-z")) (asdf:clear-system name))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(defun call-with-asd (name text fn)
  "Write NAME.asd holding TEXT in a fresh directory on the source registry,
   call FN, then clean up and restore the ASDF state (WITH-ASDF-STATE)."
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-asd-~a-~36r/" name (random (expt 36 6)))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (with-open-file (s (merge-pathnames (format nil "~a.asd" name) dir)
                       :direction :output :if-exists :supersede)
      (write-string text s))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
             (asdf:clear-system name)
             (funcall fn))
        (dolist (n (asdf:registered-systems))
          (when (string= (asdf:primary-system-name n) name)
            (asdf:clear-system n)))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(defparameter *two-systems-asd*
  "(defsystem \"asd-sec\" :version \"1.2.0\" :depends-on (\"alexandria\")
     :properties (:cl-repo (:install (:with (\"asd-sec/acp\")))))
(defsystem \"asd-sec/acp\" :depends-on (\"asd-sec\" (:version \"acp-protocol\" \"0.1.0\")))
(defsystem \"asd-sec/other\" :depends-on (\"other-dep\"))
(defsystem \"asd-sec/tests\" :depends-on (\"asd-sec\" \"rove\"))")

(defun dep-names (spec)
  (mapcar (lambda (d) (if (consp d) (car d) d))
          (cl-repository-packager/build-matrix:package-spec-depends-on spec)))

(deftest install-with-secondaries-add-their-dependencies
  "#164: :cl-repo (:install (:with (\"asd-sec/acp\"))) puts the secondary's
   dependencies into the package metadata; other secondaries stay out."
  (call-with-asd "asd-sec" *two-systems-asd*
    (lambda ()
      (let ((deps (cl-repository-packager/build-matrix:package-spec-depends-on
                   (auto-package-spec "asd-sec"))))
        (ok (member "alexandria" deps :test #'equal))
        (ok (member '("acp-protocol" . "0.1.0") deps :test #'equal))
        (ng (member "other-dep" deps :test #'equal))
        (ng (member "asd-sec" deps :test #'equal) "in-tree names stay out")))))

(deftest install-with-all-secondaries
  (call-with-asd "asd-sec"
    (uiop:frob-substrings *two-systems-asd* '("(:with (\"asd-sec/acp\"))") "(:with :all)")
    (lambda ()
      (let ((names (dep-names (auto-package-spec "asd-sec"))))
        (ok (member "acp-protocol" names :test #'string=))
        (ok (member "other-dep" names :test #'string=))
        (ng (member "rove" names :test #'string=) "test systems stay out")))))

(deftest a-secondary-system-is-packaged-as-its-primary
  "#184: packaging frugal-uuid/non-frugal gives package frugal-uuid, with
   the secondary in provides and its dependencies."
  (call-with-asd "asd-sec" *two-systems-asd*
    (lambda ()
      (let ((spec (auto-package-spec "asd-sec/other")))
        (ok (string= "asd-sec" (package-spec-name spec)))
        (ok (string= "1.2.0" (package-spec-version spec)))
        (ok (member "asd-sec/other"
                    (cl-repository-packager/build-matrix::package-spec-provides spec)
                    :test #'string=))
        (ok (member "other-dep" (dep-names spec) :test #'string=))
        (ok (member "alexandria" (dep-names spec) :test #'string=))))))

(deftest merged-deps-keep-the-highest-floor
  (ok (equal '(("a" . "1.2") "b")
             (cl-repository-packager/asdf-plugin::merge-dep-lists
              '("a" "b") '(("a" . "1.0")) '(("a" . "1.2") "b")))))

(deftest merged-deps-keep-feature-gates
  "#406: a plain entry beats a gated one; two gates for one name join with :or."
  (ok (equal '(("a" . "1.2") (:feature (:or :win32 :darwin) "b") (:feature :ecl ("c" . "2.0")))
             (cl-repository-packager/asdf-plugin::merge-dep-lists
              '((:feature :win32 "a") (:feature :win32 "b") (:feature :ecl ("c" . "2.0")))
              '(("a" . "1.2") (:feature :darwin "b") (:feature :ecl "c"))))))

(defun call-with-asds (files fn)
  "Write FILES ((name . text) ...) as NAME.asd into one fresh directory on
   the source registry, call FN, then clean up and restore the ASDF state
   (WITH-ASDF-STATE)."
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-asds-~36r/" (random (expt 36 6)))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (loop for (name . text) in files
          do (with-open-file (s (merge-pathnames (format nil "~a.asd" name) dir)
                                :direction :output :if-exists :supersede)
               (write-string text s)))
    (with-asdf-state ()
      (unwind-protect
           (progn
             (asdf:initialize-source-registry
              `(:source-registry (:tree ,(namestring dir)) :inherit-configuration))
             (dolist (f files) (asdf:clear-system (car f)))
             (funcall fn))
        (dolist (f files) (asdf:clear-system (car f)))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(defparameter *protocol-and-backend-asds*
  '(("pj-proto" . "(defsystem \"pj-proto\" :version \"0.2.3\"
  :depends-on ((:version \"enc-x\" \"0.2.0\") \"serdes-x\")
  :properties (:cl-repo (:provides (\"pj-proto\"))))")
    ("pj-back" . "(defsystem \"pj-back\" :version \"0.3.1\"
  :depends-on ((:version \"pj-proto\" \"0.2.3\")
               (:version \"enc-x\" \"0.2.0\")
               (:version \"serdes-x\" \"0.4.0\")
               \"jzon-x\")
  :properties (:cl-repo (:provides (\"pj-back\"))))")))

(deftest sibling-package-stays-a-dependency
  "#331: a sibling .asd the package does not provide is its own package.
   json-backend-jzon lost json-protocol (its deps were inlined instead) and
   listed serdes-protocol twice."
  (call-with-asds *protocol-and-backend-asds*
                  (lambda ()
                    (ok (equal '(("pj-proto" . "0.2.3") ("enc-x" . "0.2.0") ("serdes-x" . "0.4.0") "jzon-x")
                               (cl-repository-packager/build-matrix:package-spec-depends-on
                                (auto-package-spec "pj-back")))))))

(deftest collect-external-depends-on-has-one-entry-per-name
  (call-with-asds *protocol-and-backend-asds*
                  (lambda ()
                    (let ((names (mapcar (lambda (d) (if (consp d) (car d) d))
                                         (collect-external-depends-on (asdf:find-system "pj-back")
                                                                      :provides '("pj-back")))))
                      (ok (equal names (remove-duplicates names :test #'string=)))))))

(deftest feature-gated-dependencies-keep-their-gate
  "#406: atomic-protocol 0.1.0 listed its (:feature :atomic-protocol-locks
   \"bordeaux-threads\") as a plain dependency. The gate stays, and an in-tree
   system reached under a gate passes the gate on to its own dependencies."
  (call-with-asds
   '(("fg-lib" . "(defsystem \"fg-lib\" :version \"0.1.0\"
  :depends-on (\"plain-x\"
               (:feature :fg-locks (:version \"locks-x\" \"0.9\"))
               (:feature (:or :win32 :windows) \"fg-lib/win\")))
(defsystem \"fg-lib/win\" :depends-on (\"win-x\" (:feature :x86-64 \"win64-x\")))"))
   (lambda ()
     (ok (equal '("plain-x"
                  (:feature :fg-locks ("locks-x" . "0.9"))
                  (:feature (:or :win32 :windows) "win-x")
                  (:feature (:and (:or :win32 :windows) :x86-64) "win64-x"))
                (package-depends-on "fg-lib" '("fg-lib")))))))

(deftest feature-gated-dependencies-in-annotations
  "#406: the flat annotation names the package; the versioned one keeps the gate."
  (let* ((spec (make-instance 'package-spec :name "fg" :version "0.1.0"
                                            :depends-on '("a" (:feature :fg-locks ("b" . "0.9")))))
         (ann (cl-repository-packager/build-matrix::make-annotations spec)))
    (ok (equal "a,b" (gethash cl-oci/annotations:+cl-depends-on+ ann)))
    (ok (equal "a,b@>=0.9;feature=:fg-locks"
               (gethash cl-oci/annotations:+cl-depends-on-versioned+ ann)))))

(deftest provided-sibling-is-inlined
  "A sibling the package provides ships in the same tarball: its deps come
   along, its name does not."
  (call-with-asds *protocol-and-backend-asds*
                  (lambda ()
                    (let ((deps (package-depends-on "pj-back" '("pj-back" "pj-proto"))))
                      (ng (member "pj-proto" deps :key (lambda (d) (if (consp d) (car d) d))
                                                  :test #'string=))
                      (ok (member '("serdes-x" . "0.4.0") deps :test #'equal))
                      (ok (member '("enc-x" . "0.2.0") deps :test #'equal))))))

(defun changed-asdf-state-keys (before after)
  "Every key of the ASDF-STATE snapshots BEFORE and AFTER that differs."
  (loop for (key value) on before by #'cddr
        unless (equal value (getf after key))
          collect key))

(deftest call-with-asds-restores-asdf-state
  "#423: the helper left the source registry it set up in place, so a live
   image could no longer find its systems. Everything it or its body changes
   comes back, also when the body fails."
  (let* ((before (asdf-state))
         (dropped (first (asdf:registered-systems)))
         (dropped-system (asdf:registered-system dropped)))
    (ok (signals
         (call-with-asds *protocol-and-backend-asds*
                         (lambda ()
                           (asdf:find-system "pj-back")
                           (push #p"/nonexistent-423/" asdf:*central-registry*)
                           (asdf:initialize-output-translations
                            '(:output-translations :ignore-inherited-configuration))
                           (asdf:clear-system dropped)
                           (error "body fails")))
         'simple-error))
    (let ((after (asdf-state)))
      (ok (null (changed-asdf-state-keys before after))
          (format nil "changed: ~s" (changed-asdf-state-keys before after)))
      (ok (null (asdf:registered-system "pj-back")) "the scratch system is gone")
      (ok (eq dropped-system (asdf:registered-system dropped))
          "a system the body cleared is back"))))

(deftest call-with-asds-restores-asdf-state-after-success
  (let ((before (asdf-state)))
    (call-with-asds *protocol-and-backend-asds*
                    (lambda () (ok (asdf:find-system "pj-proto"))))
    (ok (null (changed-asdf-state-keys before (asdf-state))))))
