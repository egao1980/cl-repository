;;;; Canned CI phases: install | test | publish | run.
;;;; Env: CL_REPO_CI_PHASE, optional CL_REPO_SYSTEM / PKG_SYSTEM, CL_REPO_CI_WITH,
;;;;      CL_REPO_RUN_ARGV_FILE (phase run: NUL-separated argv, from action.yml),
;;;;      PKG_VERSION, PACKAGER_VERSION, OCI_NAMESPACE, OCI_REGISTRY,
;;;;      GITHUB_TOKEN, GITHUB_ACTOR, GITHUB_ENV,
;;;;      CL_REPO_COVERAGE / CL_REPO_COVERAGE_MIN (phase test, #320),
;;;;      CL_REPO_CLIENT_TREE (install | accept | error, default accept, #375).
;;;;
;;;; Load client FIRST (below), then this file's cl-repo: forms.
;;;; Packager / oci-client package-qualified symbols belong in publish.lisp
;;;; (loaded after %ensure-packager). The reader interned them at LOAD time
;;;; and killed install+test on the first consumer (schema-protocol canary).

(setf *debugger-hook*
      (lambda (c h)
        (declare (ignore h))
        (format *error-output* "~&UNHANDLED: ~A~%" c)
        (uiop:quit 1)))

#+sbcl (sb-ext:disable-debugger)

(setf asdf:*compile-file-failure-behaviour* :warn)

(load (merge-pathnames "ci-lib.lisp" *load-truename*))

(defun %ci-muffle (fn)
  #+sbcl
  (handler-bind ((sb-ext:defconstant-uneql
                  (lambda (c)
                    (let ((r (find-restart 'continue c)))
                      (when r (invoke-restart r))))))
    (funcall fn))
  #-sbcl
  (funcall fn))

(defun %registry-form (dirs)
  "ASDF source-registry as a list. A dir//: string lands in
   *source-registry-parameter* and ABCL abcl-contrib type-errors on it.
   :ignore-inherited-configuration skips CL_SOURCE_REGISTRY; deps are OCI."
  `(:source-registry
    ,@(loop for dir in dirs
            when dir
              collect (list :tree (uiop:ensure-directory-pathname dir)))
    :ignore-inherited-configuration))

#+abcl
(defun %abcl-honour-classpath ()
  "ABCL under roswell runs as `java -jar`, so CLASSPATH is ignored by the JVM.
   Add its jars (JNA for CFFI) to ABCL's class loader before the client —
   and thus cffi-abcl — loads. abcl-asdf's maven fallback stopped resolving
   JNA on runner images shipping Maven 3.10 (Class not found: com.sun.jna.Pointer).

   cffi-abcl resolves 'com.sun.jna.CallbackReference (reader-upcased) through
   JSS's case-insensitive class table. JSS fills that table from
   java.class.path when it loads (abcl.jar only, under `java -jar`) and from
   an ADD-TO-CLASSPATH :after method it defines. So JSS must be loaded
   BEFORE the jars are added; otherwise the client load dies in cl+ssl with
   ClassNotFoundException COM.SUN.JNA.CALLBACKREFERENCE (cl-repository#122).
   Importing the jars after %load-client is too late: cl-stack-ssl needs
   the class while the client loads.

   Require abcl-contrib, jss and jna here, all three: the first REQUIRE of
   abcl-contrib registers the contrib systems in the *current* ASDF source
   registry, which %load-client then replaces (:ignore-inherited-configuration).
   cffi-abcl's own (require :jss) / (require :jna) are no-ops once the modules
   are in *MODULES*, and fail with \"Don't know how to REQUIRE JNA\" otherwise.
   JNA comes last, after the jars, so abcl-asdf finds com.sun.jna.Native on
   the class path and does not go to Maven."
  (let ((entries (cl-repository-ci-lib:classpath-entries)))
    (when entries
      (require :abcl-contrib)
      (require :jss)
      (dolist (entry entries)
        (format t "~&; ci: abcl add-to-classpath ~a~%" entry)
        (java:add-to-classpath entry))
      (when (find-if (lambda (e) (search "jna" (pathname-name e) :test #'char-equal))
                     entries)
        (require :jna)))))

#+abcl (%abcl-honour-classpath)

(defun %load-client ()
  "Load cl-repository-client from the OCI client tree (CL_REPOSITORY_DEST).
   Checkout is added only after the client is loaded, then cleared so the
   next find-system re-reads the system under test."
  (let ((client (cl-repository-ci-lib:nonempty-env "CL_REPOSITORY_DEST")))
    ;; cl-repo's fasl root (cl-repository#121), as roswell/cl-repo.ros sets it:
    ;; one directory per Lisp build (#408).
    ;; A Quicklisp image keeps ASDF's default. docker/ci-base/install.sh bakes
    ;; the client's fasls with this same form.
    ;; A prebuilt client tree (cl-repo-bin) brings its fasls in _fasl/;
    ;; they come first, so the client loads without a compile.
    (let ((entries (append
                    (cl-repository-ci-lib:client-fasl-translations client)
                    (unless (or (member :quicklisp *features*)
                                (uiop:getenvp "ASDF_OUTPUT_TRANSLATIONS"))
                      `((t (,(uiop:xdg-cache-home "common-lisp" "cl-repo"
                                                 (format nil "~a/" (cl-repository-ci-lib:fasl-key)))
                            :**/ :*.*.*)))))))
      (when entries
        (asdf:initialize-output-translations
         `(:output-translations ,@entries :inherit-configuration))))
    (cl-repository-ci-lib:log-stage "load client" client)
    (when client
      (format t "~&; ci: load client from ~a~%" client)
      (asdf:initialize-source-registry (%registry-form (list client))))
    (%ci-muffle (lambda ()
                  (asdf:load-system "cl-repository-client")
                  ;; Choose the HTTP backend while only the client tree is on
                  ;; the registry, outside ASDF's load of the client.
                  (let ((ensure (and (find-package "CL-OCI-CLIENT/HTTP")
                                     (find-symbol "ENSURE-HTTP-BACKEND" "CL-OCI-CLIENT/HTTP"))))
                    (when (and ensure (fboundp ensure)) (funcall ensure)))))
    (when client
      (asdf:initialize-source-registry
       (%registry-form (list (uiop:getcwd) client)))
      (cl-repository-ci-lib:clear-checkout-systems))))

(%load-client)

;; cl-repository#375: a lock written with another client than the runner's:
;; take the client's copy (CL_REPO_CLIENT_TREE, default accept), and leave
;; cl-repo.lock as committed.
(cl-repository-ci-lib:apply-client-tree-mode)

(defun %env (name &optional default)
  (or (cl-repository-ci-lib:nonempty-env name) default))

(defun %maybe-load-hook (phase)
  (let ((path (cl-repository-ci-lib:hook-file phase)))
    (when (probe-file path)
      (format t "~&; ci: hook ~a~%" path)
      (load path))))

(defun %resolve-system ()
  (or (%env "CL_REPO_SYSTEM")
      (%env "PKG_SYSTEM")
      (cl-repository-ci-lib:discover-primary-system (uiop:getcwd))))

(defun %add-default-registry ()
  (let ((url (%env "CL_REPO_REGISTRY" "https://ghcr.io"))
        (ns (%env "CL_REPO_NAMESPACE" "egao1980/cl-systems")))
    (cl-repo:add-registry url :namespace ns :priority :prepend)))

(defun %record-versions (pairs)
  (let ((env-file (uiop:getenv "GITHUB_ENV")))
    (dolist (pair pairs)
      (let ((ver (cl-repo:installed-system-version (car pair))))
        (when ver
          (format t "~&; ci: ~a=~a~%" (cdr pair) ver)
          (when env-file
            (with-open-file (out env-file :direction :output
                                 :if-exists :append :if-does-not-exist :create)
              (format out "~a=~a~%" (cdr pair) ver))))))))

(defun %sync-extras ()
  "Install roots beyond the .asd: the action's `with:` input and what the
   pre-install hook pushed onto cl-repository-ci-lib:*extra-with*."
  (cl-repository-ci-lib:ci-with nil (cl-repository-ci-lib:split-ws (%env "CL_REPO_CI_WITH" ""))))

(defun %hidden-variables ()
  "The credentials the suite does not get (#602), unless the action's
   test-token input asks for them."
  (unless (equal (%env "CL_REPO_CI_TEST_TOKEN") "true")
    '("GITHUB_TOKEN" "CL_REPO_REGISTRY_TOKEN")))

(defun %call-with-sync-extras (thunk)
  "Run THUNK with the client's *SYNC-WITH* bound to %SYNC-EXTRAS and its
   *TEST-IMAGE-HIDDEN-VARIABLES* to %HIDDEN-VARIABLES. An older client that
   lacks one of them (0.27.3, 0.46.0) runs THUNK without it."
  (let* ((extras (%sync-extras))
         (bindings (loop for (name . value) in (list (cons "*SYNC-WITH*" extras)
                                                     (cons "*TEST-IMAGE-HIDDEN-VARIABLES*"
                                                           (%hidden-variables)))
                         for symbol = (find-symbol name :cl-repo)
                         when (and symbol value)
                           collect (cons symbol value))))
    (when extras
      (format t "~&; ci: extra install roots ~{~a~^, ~}~%" extras))
    (progv (mapcar #'car bindings) (mapcar #'cdr bindings)
      (funcall thunk))))

(defun %run-install ()
  (let ((system (%resolve-system)))
    (format t "~&; ci: install ~a~%" system)
    (%add-default-registry)
    (%maybe-load-hook "pre-install")
    (%ci-muffle
     (lambda ()
       (%call-with-sync-extras
        (lambda () (cl-repo:cmd-sync :directory (uiop:getcwd) :system system)))))
    (%record-versions (cl-repository-ci-lib:ci-record-versions
                       (cl-repository-ci-lib:system-ci-plist system)))
    (%maybe-load-hook "post-install")
    (format t "~&; ci: install phase done~%")))

(defun %coverage-args ()
  "(:coverage <plist>) for CMD-TEST when CL_REPO_COVERAGE is true or
   CL_REPO_COVERAGE_MIN is set: LCOV in coverage/lcov.info, HTML in
   coverage/html/. NIL otherwise. COVERAGE-REQUEST through FIND-SYMBOL: older
   clients lack it (#320)."
  (let ((on (member (string-downcase (%env "CL_REPO_COVERAGE" "")) '("true" "1" "yes")
                    :test #'string=))
        (min (%env "CL_REPO_COVERAGE_MIN")))
    (when (or on min)
      (let ((request (find-symbol "COVERAGE-REQUEST" :cl-repo)))
        (unless request
          (error "coverage needs cl-repository-client 0.28.0 or newer"))
        (list :coverage (funcall request :coverage t :min min
                                         :lcov "coverage/lcov.info"
                                         :html "coverage/html/"))))))

(defun %run-test ()
  (let ((system (%resolve-system)))
    (format t "~&; ci: test ~a~%" system)
    ;; The pre-test hook needs the installed tree on the registry (its :ci :with
    ;; extras). Clients with *TEST-IN-SUBPROCESS* load the hook file in the
    ;; test image; clients with PREPARE-TEST run it inside CMD-TEST, after that
    ;; setup; older clients keep the hook-first order.
    (cond
      ((find-symbol "*TEST-IN-SUBPROCESS*" :cl-repo)
       (let ((hook (cl-repository-ci-lib:hook-file "pre-test")))
         (%ci-muffle
          (lambda ()
            (%call-with-sync-extras
             (lambda ()
               (apply #'cl-repo:cmd-test :directory (uiop:getcwd) :system system
                      :pre-test-file (and (probe-file hook) hook)
                      (%coverage-args))))))))
      ((find-symbol "PREPARE-TEST" :cl-repo)
        (%ci-muffle
         (lambda ()
           (%call-with-sync-extras
            (lambda ()
              (cl-repo:cmd-test :directory (uiop:getcwd) :system system
                                :pre-test (lambda () (%maybe-load-hook "pre-test"))))))))
      (t
        (%maybe-load-hook "pre-test")
        (%ci-muffle
         (lambda ()
           (cl-repo:cmd-test :directory (uiop:getcwd) :system system)))))
    (%maybe-load-hook "post-test")
    (%write-test-marker)
    (format t "~&; ci: tests ok~%")))

(defun %write-test-marker ()
  "Write \"done\" to CL_REPO_CI_TEST_MARKER once the test phase has returned.
   On CCL, ECL and ABCL the suite runs in this process: one that exits 0
   midway (CCL's kernel once a thread-0 hand-off removed the toplevel,
   cl-repository#276) leaves no marker, and action.yml fails the step."
  (let ((marker (%env "CL_REPO_CI_TEST_MARKER")))
    (when marker
      (with-open-file (s marker :direction :output :if-exists :supersede
                                :if-does-not-exist :create)
        (write-string "done" s)
        (finish-output s)))))

(defun %hide-bootstrap (source-dir)
  "Move .cl-repository out of SOURCE-DIR so packager 0.16.0 does not ship it."
  (let* ((root (uiop:ensure-directory-pathname source-dir))
         (bootstrap (merge-pathnames ".cl-repository/" root)))
    (when (uiop:directory-exists-p bootstrap)
      (let* ((stash-parent (uiop:ensure-directory-pathname
                            (or (uiop:getenv "RUNNER_TEMP")
                                (namestring (uiop:temporary-directory)))))
             (dest (merge-pathnames "cl-repository-bootstrap/" stash-parent)))
        (when (uiop:directory-exists-p dest)
          (uiop:delete-directory-tree dest :validate t :if-does-not-exist :ignore))
        (ensure-directories-exist stash-parent)
        (uiop:run-program (list "mv" (namestring bootstrap) (namestring dest))
                          :output t :error-output t)
        (format t "~&; ci: hid .cl-repository -> ~a~%" dest)))))

(defun %ensure-packager ()
  "Install the packager and the checkout's deps, then load the packager. All of
   it with the systems this image runs pinned: the dependency walk reads the
   .asd of a newer install-tree copy (fast-http 0.3.1) and registers it over
   the loaded one, which the load then compiles over the live code (#370)."
  (cl-repository-ci-lib:call-keeping-loaded-systems
   #'%ensure-packager-pinned :except (list (uiop:getcwd))))

(defun %ensure-packager-pinned ()
  (cl-repository-ci-lib:log-stage "resolve" "registries, system")
  (cl-repo:add-registry "https://ghcr.io" :namespace "egao1980/cl-repository" :priority :prepend)
  (cl-repo:add-registry "https://ghcr.io" :namespace "egao1980/cl-systems" :priority :append)
  (let ((ver (%env "PACKAGER_VERSION"))
        (system (%resolve-system)))
    (%ci-muffle
     (lambda ()
       (cl-repository-ci-lib:log-stage "install packager"
                                       (format nil "cl-repository-packager ~a, cl-oci-client"
                                               (or ver "latest")))
       (if ver
           (cl-repo:ensure-systems "cl-repository-packager" :version ver :default-source :oci)
           (cl-repo:ensure-systems "cl-repository-packager" :default-source :oci))
       (cl-repo:ensure-systems "cl-oci-client" :default-source :oci)
       ;; The checkout is on the registry, so loading the packager re-plans a
       ;; system it (or the client) depends on — http-protocol, encoding-protocol
       ;; — from the checkout, whose new deps are not installed yet
       ;; (MISSING-DEPENDENCY encoding-protocol on http-protocol 0.3.9 publish).
       ;; :defsystem-depends-on (asdf-native …) must be installed before the
       ;; checkout .asd can load. Older clients lack the function.
       (cl-repository-ci-lib:log-stage "install deps" system)
       (let ((f (find-symbol "ENSURE-DEFSYSTEM-DEPENDS-ON" :cl-repo)))
         (when (and f (fboundp f)) (funcall f (uiop:getcwd))))
       (let ((ci (cl-repository-ci-lib:system-ci-plist system)))
         (apply #'cl-repo:ensure-system-dependencies system
                :also-tests nil :default-source :oci
                (append (let ((with (cl-repository-ci-lib:ci-with ci)))
                          (when with (list :with with)))
                        (let ((sources (cl-repository-ci-lib:ci-sources ci)))
                          (when sources (list :sources sources)))))))))
  (cl-repository-client/asdf-integration:configure-asdf-source-registry)
  ;; Load the packager with the checkout off the registry. A project system
  ;; that the packager also depends on (http-protocol) would otherwise shadow
  ;; the installed copy and miss dependencies that are not in the checkout.
  (let ((saved asdf:*source-registry-parameter*))
    (cl-repository-ci-lib:clear-checkout-systems)
    (asdf:initialize-source-registry
     (%registry-form
      ;; The client tree comes first: a system of it that is not loaded yet
      ;; (http-backend-dexador) must fit the ones that are. The install tree can
      ;; hold a newer copy that needs a newer http-protocol (#611).
      (remove nil (list (cl-repository-ci-lib:nonempty-env "CL_REPOSITORY_DEST")
                        (namestring (cl-repo:systems-root))))))
    (cl-repository-ci-lib:log-stage "load packager")
    (unwind-protect
         (%ci-muffle
          (lambda ()
            (cl-repository-ci-lib:load-keeping-loaded-systems
             '("cl-repository-packager" "cl-oci-client"))))
      (asdf:initialize-source-registry saved))))

(defun %run-publish ()
  (%ensure-packager)
  ;; CONFIGURE-ASDF-SOURCE-REGISTRY put the installed tree before the checkout.
  ;; A dependency whose package provides the system under test installs a
  ;; symlink for it (json-backend-jzon → json-protocol, yaml-protocol), and
  ;; that copy then shadowed the checkout: publish packaged the old installed
  ;; tree (json-protocol#19). The checkout goes first.
  (asdf:initialize-source-registry
   (%registry-form (remove nil (list (namestring (uiop:getcwd))
                                     (namestring (cl-repo:systems-root))
                                     (cl-repository-ci-lib:nonempty-env "CL_REPOSITORY_DEST")))))
  (cl-repository-ci-lib:clear-checkout-systems)
  (load (merge-pathnames "publish.lisp" *load-truename*)))

(defun %run-argv ()
  "The phase run command: CL_REPO_RUN_ARGV_FILE holds its words, each ended
   by a NUL (action.yml splits the command input as the shell would)."
  (let ((file (%env "CL_REPO_RUN_ARGV_FILE")))
    (when (and file (probe-file file))
      (let ((text (uiop:read-file-string file :external-format :utf-8)))
        (loop for start = 0 then (1+ end)
              for end = (position (code-char 0) text :start start)
              while end
              collect (subseq text start end))))))

(defun %run-run ()
  "cl-repo run -- ARGV in this directory: sync every project system (or
   CL_REPO_SYSTEM), then run ARGV with the project registry. A non-zero exit
   of ARGV is this process's exit code."
  (let ((argv (%run-argv))
        (system (or (%env "CL_REPO_SYSTEM") (%env "PKG_SYSTEM")))
        (cmd-run (find-symbol "CMD-RUN" :cl-repo)))
    (unless argv
      (error "phase run: no command (CL_REPO_RUN_ARGV_FILE is unset or empty)"))
    (unless (and cmd-run (fboundp cmd-run))
      (error "phase run: this cl-repository-client has no CMD-RUN"))
    (format t "~&; ci: run~@[ --system ~a~] -- ~{~a~^ ~} in ~a~%" system argv (uiop:getcwd))
    (%add-default-registry)
    (%maybe-load-hook "pre-run")
    (%ci-muffle
     (lambda ()
       (%call-with-sync-extras
        (lambda () (funcall cmd-run argv :directory (uiop:getcwd) :system system)))))
    (%maybe-load-hook "post-run")
    (format t "~&; ci: run ok~%")))

(let ((phase (string-downcase (or (%env "CL_REPO_CI_PHASE") ""))))
  (cond
    ((string= phase "install") (%run-install) (uiop:quit 0))
    ((string= phase "test") (%run-test) (uiop:quit 0))
    ((string= phase "publish") (%run-publish) (uiop:quit 0))
    ((string= phase "run") (%run-run) (uiop:quit 0))
    ;; Load the client and stop: the cl-repo-bin build compiles the
    ;; client tree into its _fasl/ this way (publish-client-bin.yml).
    ((string= phase "load-client")
     (format t "~&; ci: client loaded from ~a~%"
             (asdf:system-source-directory "cl-repository-client"))
     (uiop:quit 0))
    (t
     (format *error-output* "~&CL_REPO_CI_PHASE must be install, test, publish, run, or load-client (got ~s)~%"
             phase)
     (uiop:quit 1))))
