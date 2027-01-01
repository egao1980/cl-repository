(defpackage :cl-repository-client/project
  (:use :cl)
  (:import-from :cl-oci/runtime #:*quiet* #:*dry-run* #:msg)
  (:import-from :cl-oci/system-names #:system-cl-repo-properties)
  (:import-from :cl-repository-client/commands
                #:cmd-install #:cmd-restore #:cmd-lock
                #:*default-registry* #:*default-namespace*)
  (:import-from :cl-repository-client/quickload
                #:add-registry #:ensure-system-dependencies #:ensure-systems
                #:dependency-closure #:collect-missing-asdf-deps #:installed-satisfies-p
                #:unsatisfied-dependencies
                #:*install-recorder*)
  (:import-from :cl-repository-client/asd-rewrite #:asd-defsystem-depends-on)
  (:import-from :cl-oci-client/conditions #:registry-error #:not-found-error #:auth-error
                #:credentials-rejected #:registry-transport-error)
  (:import-from :cl-oci-client/pin #:with-loaded-systems-pinned #:pinned-system-p #:unpin-system)
  (:import-from :cl-repository-client/dep-satisfy #:system-satisfied-p #:asdf-dep-spec #:note-minimum)
  (:import-from :cl-repository-client/version-utils #:version< #:select-preferred-version)
  (:import-from :cl-repository-client/lockfile
                #:lockfile-path #:read-lockfile #:write-lockfile #:read-lockfile-inputs
                #:read-lockfile-lisps
                #:lockfile-entry-system #:lockfile-entry-version #:lockfile-entry-lisps)
  (:import-from :cl-repository-client/sync-lock
                #:lockfile-not-current #:lockfile-stale-reason #:closure-lock-entries
                #:project-inputs #:closure-packages #:closure-client-packages
                #:lockfile-closure-gap #:lockfile-policy-gap #:lockfile-reproduction-gap
                #:install-lockfile-entries #:lockfile-tag-moved
                #:closure-line-conflicts #:line-conflict-package #:describe-line-conflict
                #:lockfile-line-gap #:mixed-package-lines #:repair-stale-line-trees
                #:refresh-stale-installs
                #:client-tree-entry-satisfied-p #:client-tree-unlocked
                #:client-tree-lock-entries #:settle-client-tree-drift
                #:refuse-client-package
                #:client-releases-below
                #:*client-tree-accept-writes-lock*
                #:client-copies-over-replaced #:lockfile-entry-unavailable)
  (:import-from :cl-repository-client/target-lisps
                #:lisp-spec-family #:lisp-spec-version #:running-lisp-p #:running-lisp-family
                #:*target-lisps* #:*install-target* #:run-targets #:target-families #:command-roswell-lisp
                #:target-family #:running-target #:target-record #:*project-lisp*
                #:platform-target #:cross-build-p)
  (:import-from :cl-repository-client/asdf-integration
                #:configure-asdf-source-registry #:registry-search #:output-translations-form #:fasl-lock-form
                #:quiet-deps-form
                #:abcl-jna-form)
  (:import-from :cl-repository-client/source-export
                #:closure-sources #:check-target-natives #:export-sources)
  (:import-from :cl-repository-client/installer #:systems-root #:*requested-overlay*
                #:system-install-path #:extract-layer)
  (:import-from :cl-repository-client/lookups #:with-lookups #:looking-up #:forget-lookups)
  (:import-from :cl-repository-client/store-index #:initialize-registry #:registry-setup-form)
  (:import-from :cl-repository-client/own-overlay #:supply-own-overlay #:drop-outdated-overlay
                #:+own-overlay-marker+)
  (:import-from :cl-repository-client/registry-auth #:absent-package-error-p)
  (:import-from :cl-repository-client/qlot-integration
                #:read-qlfile #:read-qlfile-lock #:locked-qlfile-entries
                #:qlot-entry-kind #:qlot-entry-name #:qlot-entry-ref #:qlot-entry-snapshot)
  (:import-from :cl-repository-client/platform-resolver
                #:choose-overlay-plists #:detect-local-platform #:overlay-key)
  (:import-from :cl-repository-client/asd-rewrite #:read-system-overlays)
  (:import-from :cl-repository-client/coverage
                #:check-coverage-supported #:coverage-unsupported #:coverage-source #:read-lcov
                #:read-expression-counts #:add-expression-counts
                #:print-coverage-summary #:check-coverage-minimum)
  (:import-from :process-protocol #:set-signal #:get-signal #:signals-supported-p
                #:process-signal-error)
  (:import-from :cl-oci/digest #:compute-digest #:digest-hex)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file)
  (:import-from :babel #:string-to-octets)
  (:export #:client-source-tree
           #:*sync-with*
           #:*use-lockfile*
           #:ensure-default-registry
           #:register-project
           #:project-registry-directories
           #:explicit-source-registry-entries
           #:source-registry-form
           #:discover-project-system
           #:command-system
           #:ensure-defsystem-depends-on
           #:expand-ci-env
           #:project-closure
           #:cmd-sync
           #:cmd-lock-project
           #:client-runs-older-system
           #:older-system-name
           #:older-system-loaded-version
           #:older-system-required-version
           #:*reload-unsafe-systems*
           #:reload-safe-system-p
           #:ensure-project-requirements
           #:cmd-test
           #:prepare-test
           #:test-setup
           #:cl-repo-plist
           #:test-image-command
           #:fresh-image-setup-forms
           #:with-portable-print-syntax
           #:*test-in-subprocess*
           #:*test-image-hidden-variables*
           #:tests-failed
           #:test-image-exited-early
           #:cmd-run
           #:cmd-grovel
           #:*default-ql-dist*
           #:lisp-command-p
           #:split-lisp-command-args
           #:expand-lisp-command
           #:client-release-version
           #:cmd-client-version
           #:not-a-project
           #:not-a-project-directory
           #:run-foreground-command
           #:local-dependency-directory
           #:local-dependency-missing
           #:local-dependency-path
           #:local-dependency-resolved
           #:test-lisp-unavailable
           #:no-tests-ran
           #:*no-tests-conditions*
           #:image-setup-file
           #:image-setup-load-form))
(in-package :cl-repository-client/project)

(defvar *default-ql-dist* "https://beta.quicklisp.org/dist/quicklisp.txt"
  "Dist used for qlfile ql entries until a dist line says otherwise.")

(defvar *sync-stack* nil)

(defun client-source-tree ()
  "Directory that contains the client the running image loaded, or the install tree."
  (or (uiop:getenv-absolute-directory "CL_REPOSITORY_CLIENT_DIR")
      (let ((sys (asdf:find-system "cl-repository-client" nil)))
        (when sys
          (let ((dir (asdf:system-source-directory sys)))
            (when (and dir (probe-file (merge-pathnames "cl-repository-client.asd" dir)))
              dir))))
      (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")
      (error "cl-repo: cannot find the cl-repository client tree")))

(defun client-release-version (&optional (tree (ignore-errors (client-source-tree))))
  "The release version of the client in TREE (default: CLIENT-SOURCE-TREE),
   from its directory name. setup-client.sh, which install.sh runs, extracts
   release V into cl-oci-V/, the prefix the source layer's tarball carries.
   NIL for any other directory, such as a checkout."
  (when tree
    (let ((name (car (last (pathname-directory (uiop:ensure-directory-pathname tree))))))
      (when (stringp name)
        (loop for prefix in '("cl-oci-" "cl-repository-client-")
              for start = (length prefix)
              when (and (> (length name) start)
                        (string= prefix name :end2 start)
                        (digit-char-p (char name start))
                        (every (lambda (ch) (or (alphanumericp ch) (find ch ".+-")))
                               (subseq name start)))
                return (subseq name start))))))

(defun cmd-client-version (&optional (stream *standard-output*))
  "Print which client runs: cl-repo --version (#189). \"cl-repo 0.27.38
   (/home/me/.cl-repository-client/cl-oci-0.27.38/)\": the release version
   (CLIENT-RELEASE-VERSION) and the client's directory. A client that is not
   a release tree (a checkout) prints \"unknown version\"."
  (let ((tree (ignore-errors (client-source-tree))))
    (format stream "~&cl-repo ~a~@[ (~a)~]~%"
            (or (client-release-version tree) "unknown version")
            (and tree (uiop:native-namestring tree)))))

(defun ensure-default-registry ()
  (add-registry *default-registry* :namespace *default-namespace* :priority :append))

(defun explicit-source-registry-entries (&optional (env (uiop:getenv "CL_SOURCE_REGISTRY")))
  "The (:tree DIR) and (:directory DIR) entries the user passed in ENV
   (CL_SOURCE_REGISTRY, either syntax), with absolute DIRs. Directives are
   dropped: :inherit-configuration would bring in the user's
   source-registry.conf.d (workspace checkouts), which the sync's satisfied
   check then counted although nothing told the test image about them
   (cl-repository#99). The project registry carries these entries, so the
   sync, the fresh test image and `cl-repo run` all see the same trees."
  (when (and env (plusp (length (string-trim '(#\Space #\Tab #\Newline) env))))
    (let ((form (handler-case (asdf/source-registry:parse-source-registry-string env)
                  (error (e)
                    (msg "~&; cl-repo: WARNING: ignoring CL_SOURCE_REGISTRY: ~a~%" e)
                    nil))))
      (loop for entry in (rest form)
            for dir = (and (consp entry)
                           (member (first entry) '(:tree :directory))
                           (typep (second entry) '(or string pathname))
                           (uiop:ensure-directory-pathname (second entry)))
            when (and dir (uiop:absolute-pathname-p dir))
              collect (list (first entry) (namestring dir))))))

(defun source-registry-form (directories &key locked extra)
  ;; A checkout's leftover qlot tree (.qlot/ → Quicklisp releases) would make
  ;; every dependency resolve to a Quicklisp copy, which the walk rejects.
  ;; ASDF's :also-exclude matches directory names below each :tree root, so a
  ;; systems root that itself lives in .cl-repository/ is still scanned.
  ;; The install tree is preceded by the one version each multi-version
  ;; system should resolve to (PREFERRED-INSTALL-TREES).
  ;; EXTRA entries (EXPLICIT-SOURCE-REGISTRY-ENTRIES) follow the first
  ;; directory, the project: they shadow installed copies, not the checkout.
  (let ((root (ignore-errors (systems-root))))
    `(:source-registry
      (:also-exclude ".qlot")
      ;; A package published before the packager dropped .cl-repository/
      ;; (mcp-backend-streamable-http 0.2.0) carries a whole old client tree:
      ;; its cl-oci 0.16.0 was recompiled over the running one.
      (:also-exclude ".cl-repository")
      ,@(loop for dir in directories
              for first = t then nil
              for tree = (uiop:ensure-directory-pathname dir)
              append (if (and root (uiop:pathname-equal tree root))
                         (append (cl-repository-client/asdf-integration:preferred-install-trees
                                  tree locked)
                                 (list (list :tree (namestring tree))))
                         (list (list :tree (namestring tree))))
              when first append (copy-list extra))
      :ignore-inherited-configuration)))

(defvar *use-lockfile* t
  "NIL while a sync or test runs with --no-lock: cl-repo.lock is neither read
   nor written, so the project registry prefers no locked version either.")

(defun locked-versions (directory)
  "Alist system → version from DIRECTORY's cl-repo.lock, or NIL (always NIL
   under --no-lock, *USE-LOCKFILE*). A client release this process accepted
   (*ACCEPTED-CLIENT-PACKAGES*, #564) replaces the file's version."
  (let ((path (lockfile-path directory))
        (accepted cl-repository-client/sync-lock:*accepted-client-packages*))
    (when (and *use-lockfile* (probe-file path))
      (ignore-errors
        (mapcar (lambda (e)
                  (let ((name (lockfile-entry-system e)))
                    (cons name (or (cdr (assoc name accepted :test #'string=))
                                   (lockfile-entry-version e)))))
                (read-lockfile path))))))

(defun accepted-client-directories (directory)
  "In accept mode give locked client packages precedence over the shared
   store, even when another project cached a version there (#457). So do
   the client releases this process accepted (*ACCEPTED-CLIENT-PACKAGES*,
   #564), which cl-repo.lock may not mark :client-tree yet. The ones it
   refused (*REFUSED-CLIENT-PACKAGES*, #620) get none.
   Checkouts and explicit source overrides still come first."
  (when *use-lockfile*
    (let ((dest (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))
          (path (lockfile-path directory))
          (accepted cl-repository-client/sync-lock:*accepted-client-packages*))
      (when (and dest (probe-file path)
                 (or accepted (eq cl-repository-client/sync-lock:*client-tree-drift* :accept)))
        (let ((releases (cl-repository-client/client-tree:newest-release-directories dest)))
          (loop for entry in (ignore-errors (read-lockfile path))
                for name = (lockfile-entry-system entry)
                for (dir . version) = (gethash name releases)
                when (and dir
                          (not (member name cl-repository-client/sync-lock:*refused-client-packages*
                                       :test #'string=))
                          (if (assoc name accepted :test #'string=)
                              (equal version (cdr (assoc name accepted :test #'string=)))
                              (and (eq cl-repository-client/sync-lock:*client-tree-drift* :accept)
                                   (cl-repository-client/lockfile:lockfile-entry-client-tree entry)))
                          (probe-file (merge-pathnames (format nil "~a.asd" name) dir)))
                  collect dir))))))

(defun project-registry-directories (directory)
  "Trees the project registry searches: DIRECTORY, the checkouts its qlfile
   names with `local` entries (QLFILE-LOCAL-DIRECTORIES), the installed
   systems, the client tree, and the client install tree (CL_REPOSITORY_DEST).
   On the ci-base image CL_REPOSITORY_CLIENT_DIR is only the client package;
   its own deps (alexandria, cl-ppcre, …) sit beside it under
   CL_REPOSITORY_DEST. Without that tree they stay loaded but unfindable,
   so the dependency walk reports them missing while the plan skips them
   as already loaded.
   A build for a target platform (CROSS-BUILD-P) has neither client tree: the
   client's packages carry this machine's natives (#657)."
  (let ((cross (cross-build-p)))
    (remove-duplicates
     (remove nil
             (list* (uiop:ensure-directory-pathname directory)
                    (append (qlfile-local-directories directory)
                            (unless cross (accepted-client-directories directory))
                            (list (let ((root (systems-root)))
                                    (when (probe-file root) root)))
                            (unless cross
                              (list (ignore-errors (client-source-tree))
                                    (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))))))
     :test #'uiop:pathname-equal
     :from-end t)))

(defun register-project (directory)
  "Register the project, the installed systems, and the client trees.
   Does not export CL_SOURCE_REGISTRY and does not inherit configuration:
   only its explicit trees (EXPLICIT-SOURCE-REGISTRY-ENTRIES) are kept."
  (forget-lookups)
  (setf cl-repository-client/asdf-integration:*locked-versions* (locked-versions directory))
  (initialize-registry
   (source-registry-form (project-registry-directories directory)
                         :locked cl-repository-client/asdf-integration:*locked-versions*
                         :extra (explicit-source-registry-entries)))
  (cl-repository-client/asdf-integration:refresh-own-copies))

(defun top-level-asds (directory)
  "The .asd files of DIRECTORY by name: not every Lisp's DIRECTORY sorts."
  (sort (directory (merge-pathnames "*.asd" (uiop:ensure-directory-pathname directory)))
        #'string< :key #'namestring))

(defun secondary-system-name-p (name)
  (find #\/ name))

(define-condition not-a-project (error)
  ((directory :initarg :directory :reader not-a-project-directory))
  (:documentation
   "A project command ran in a directory with neither a top-level .asd nor a
    qlfile. Signalled before cl-repo.lock is read (#368: `cl-repo run` in such
    a directory installed a stale lock over the shared tree, then failed).")
  (:report (lambda (c s)
             (format s "cl-repo: no .asd and no qlfile in ~a"
                     (not-a-project-directory c)))))

(defun discover-project-system (&optional (directory (uiop:getcwd)))
  "The project system. NIL when the directory has a qlfile and no .asd.
   Errors when several primary systems do not match the directory name."
  (let* ((dir (uiop:ensure-directory-pathname directory))
         (names (remove-if #'secondary-system-name-p
                           (mapcar #'pathname-name (top-level-asds dir))))
         (dir-name (car (last (pathname-directory dir)))))
    (cond
      ((null names)
       (if (probe-file (merge-pathnames "qlfile" dir))
           nil
           (error 'not-a-project :directory dir)))
      ((= (length names) 1) (first names))
      ((and dir-name (find dir-name names :test #'string-equal))
       (find dir-name names :test #'string-equal))
      (t (error "cl-repo: ambiguous systems ~s in ~a" names dir)))))

(defun command-system (args option)
  "The system a project command (sync, test, grovel) names: the --system
   OPTION, else its first positional argument in ARGS, else NIL (the
   project's own, DISCOVER-PROJECT-SYSTEM). `cl-repo test cl-oci-client` in a
   checkout with several .asd files dropped the name and failed with
   \"ambiguous systems\" after syncing all of them (#274). Both given and
   different is an error."
  (let ((positional (first args)))
    (when (and option positional (string/= option positional))
      (error "cl-repo: system ~a and --system ~a disagree" positional option))
    (or option positional)))

(defun project-primary-systems (&optional (directory (uiop:getcwd)))
  "Every primary system the top-level .asd files of DIRECTORY name, the one
   matching the directory first. NIL for a qlfile-only project."
  (let* ((dir (uiop:ensure-directory-pathname directory))
         (names (sort (remove-if #'secondary-system-name-p
                                 (mapcar #'pathname-name (top-level-asds dir)))
                      #'string<))
         (dir-name (car (last (pathname-directory dir))))
         (main (and dir-name (find dir-name names :test #'string-equal))))
    (if main
        (cons main (remove main names :test #'string-equal))
        names)))

(defun project-secondary-systems (primary &optional (directory (uiop:getcwd)))
  "The secondary systems (\"foo/agent\", \"foo/tests\") of PRIMARY that its
   .asd in DIRECTORY defines, sorted. Call after ASDF has read that .asd."
  (let ((dir (uiop:truename* (uiop:ensure-directory-pathname directory)))
        (primary (string-downcase primary)))
    (sort (loop for name in (asdf:registered-systems)
                for system = (and (string/= name primary)
                                  (string= (asdf:primary-system-name name) primary)
                                  (asdf:registered-system name))
                for file = (and system (asdf:system-source-file system))
                when (and file
                          (uiop:pathname-equal (uiop:truename* (uiop:pathname-directory-pathname file)) dir))
                  collect name)
          #'string<)))

(defun cl-repo-plist (system-name)
  "The :cl-repo properties of SYSTEM-NAME, or NIL when it is not defined."
  (system-cl-repo-properties (asdf:find-system system-name nil)))

(defun expand-ci-env (env-specs)
  "Expand :ci :env. Returns (values systems-to-install systems-to-load)."
  (let ((install nil)
        (load nil))
    (dolist (spec env-specs)
      (let* ((var (string (first spec)))
             (options (rest spec))
             (value (or (uiop:getenv var) (getf options :default)))
             (systems (getf options :systems)))
        (unless value
          (error "cl-repo: environment variable ~a is unset and has no :default" var))
        (let ((match (find value systems :key #'first :test #'string-equal)))
          (unless match
            (error "cl-repo: ~a=~a is not one of ~{~a~^, ~}"
                   var value (mapcar #'first systems)))
          (when (getf options :install)
            (push (second match) install))
          (when (getf options :load-before-test)
            (push (second match) load)))))
    (values (nreverse install) (nreverse load))))

(defun ci-plist (system-name)
  (getf (cl-repo-plist system-name) :ci))

(defun project-with (system-name)
  (mapcar (lambda (name) (string-downcase (string name)))
          (uiop:ensure-list (getf (ci-plist system-name) :with))))

(defun project-sources (system-name)
  "The :ci :sources of SYSTEM-NAME, ((name source) ...) with downcased names."
  (loop for (name source) in (getf (ci-plist system-name) :sources)
        collect (list (string-downcase (string name)) source)))

(defun project-load-before-test (system-name)
  (mapcar (lambda (name) (string-downcase (string name)))
          (uiop:ensure-list (getf (ci-plist system-name) :load-before-test))))

(defun clear-project-systems (directory)
  "Forget checkout definitions without clearing a running client dependency.
   Reloading the latter while reading an ASD can reset native callbacks (#404)."
  (forget-lookups)
  (dolist (asd (top-level-asds directory))
    (let ((name (pathname-name asd)))
      (unless (pinned-system-p name)
        (asdf:clear-system name)))))

(defun ensure-publish-tools ()
  (let ((tree (client-source-tree))
        (saved asdf:*source-registry-parameter*))
    (unwind-protect
         (progn
           (asdf:initialize-source-registry (source-registry-form (list tree)))
           (let ((*standard-output* *error-output*)) ; compile output to stderr (#194)
             (with-loaded-systems-pinned ()
               (asdf:load-system "cl-repository-packager")
               (asdf:load-system "cl-repository-ql-exporter"))))
      (when saved
        (asdf:initialize-source-registry saved)))))

(defvar *installed-locally* nil
  "Set by a publish that could not push and installed the source locally.")

(defun note-installed-locally (name version dir)
  (setf *installed-locally* t)
  (msg "~&; cl-repo: WARNING: no write access to ~a/~a; installed ~a ~a locally (~a), ~
        unpublished. Publish it through cl-stack-systems imports to share it.~%"
       *default-registry* *default-namespace* name version (namestring dir)))

(defun install-release-locally (project version archive)
  "Unpack a downloaded Quicklisp release (tar.gz octets) into the install tree."
  (let ((dir (system-install-path project version)))
    (ensure-directories-exist dir)
    (extract-layer archive dir)
    (note-installed-locally project version dir)
    dir))

(defun copy-source-tree (from to)
  "Copy the files under FROM into TO, skipping VCS and cl-repo state."
  (let ((from (uiop:ensure-directory-pathname from))
        (to (uiop:ensure-directory-pathname to)))
    (ensure-directories-exist to)
    (dolist (f (uiop:directory-files from))
      (uiop:copy-file f (merge-pathnames (file-namestring f) to)))
    (dolist (d (uiop:subdirectories from))
      (let ((name (car (last (pathname-directory d)))))
        (unless (member name '(".git" ".cl-repository" ".qlot") :test #'string=)
          (copy-source-tree d (merge-pathnames (format nil "~a/" name) to)))))))

(defun publish-ql-system (name dist-url)
  (ensure-publish-tools)
  (handler-bind ((auth-error
                   (lambda (c)
                     (declare (ignore c))
                     (let ((r (find-restart (find-symbol "INSTALL-LOCALLY"
                                                         :cl-repository-ql-exporter/exporter))))
                       (when r (invoke-restart r #'install-release-locally))))))
    (uiop:symbol-call :cl-repository-ql-exporter/exporter :export-dist
                      dist-url *default-registry*
                      :namespace *default-namespace*
                      :filter name
                      :incremental t)))

(defun publish-source-dir (source-dir &key system-name source-url revision ref)
  (ensure-publish-tools)
  (multiple-value-bind (spec result)
      (uiop:symbol-call :cl-repository-packager/source-adapter :build-package-from-source
                        source-dir :system-name system-name :source-url source-url
                        :revision revision :version ref)
    (let ((tag (or (funcall (find-symbol "PACKAGE-SPEC-VERSION"
                                         :cl-repository-packager/build-matrix)
                            spec)
                   ref
                   "latest")))
      (let ((name (funcall (find-symbol "PACKAGE-SPEC-NAME" :cl-repository-packager/build-matrix)
                           spec)))
        (handler-case
            (uiop:symbol-call :cl-repository-packager/publisher :publish-package
                              *default-registry* *default-namespace* tag result spec)
          (auth-error ()
            (let ((dir (system-install-path name tag)))
              (copy-source-tree source-dir dir)
              (note-installed-locally name tag dir))))
        name))))

(defun install-or-publish (reference publish)
  "Install REFERENCE. When the registry has no such package, call PUBLISH and
   install the bare name. Absent = 404, or the 401/403 GHCR gives an anonymous
   pull of a repository that does not exist (ABSENT-PACKAGE-ERROR-P). Any
   other failure (network, TLS, a broken layer, refused credentials)
   propagates: publishing would not fix it."
  (when (handler-case
            (progn (cmd-install reference :registry-url *default-registry*
                                :namespace *default-namespace*)
                   nil)
          (registry-error (e)
            (unless (absent-package-error-p e)
              (error e))
            (msg "~&; cl-repo: ~a is not in ~a/~a; publishing it~%"
                 reference *default-registry* *default-namespace*)
            t))
    (let ((*installed-locally* nil))
      (funcall publish)
      (if *installed-locally*
          (configure-asdf-source-registry)
          (let ((name (subseq reference 0 (or (position #\: reference) (length reference)))))
            (cmd-install name :registry-url *default-registry* :namespace *default-namespace*)))))
  t)

(defun ql-entry-reference (name ref)
  "OCI reference for a qlfile `ql NAME` entry. A qlot lock records the
   Quicklisp dist date (\"ql-2025-06-22\"), never an OCI tag: packages are
   tagged with their .asd version, so a dist ref installs the latest."
  (if (or (null ref)
          (string-equal ref "latest")
          (and (> (length ref) 3) (string-equal "ql-" ref :end2 3)))
      name
      (format nil "~a:~a" name ref)))

(defun repo-system-name (repo)
  (let ((slash (position #\/ repo :from-end t)))
    (if slash (subseq repo (1+ slash)) repo)))

(defun install-or-latest (reference name)
  "Install REFERENCE, or the latest NAME when the registry has no such tag."
  (handler-case (cmd-install reference :registry-url *default-registry*
                                       :namespace *default-namespace*)
    (registry-error (e)
      (unless (absent-package-error-p e)
        (error e))
      (msg "~&; cl-repo: ~a has no OCI tag (a qlot lock commit); installing the latest ~a~%"
           reference name)
      (cmd-install name :registry-url *default-registry* :namespace *default-namespace*)))
  t)

(defun sync-github-entry (entry directory)
  (declare (ignore directory))
  (let* ((repo (qlot-entry-name entry))
         (ref (qlot-entry-ref entry))
         (system (repo-system-name repo))
         (reference (if ref (format nil "~a:~a" system ref) system)))
    ;; A commit qlot only recorded is not a pin the qlfile asked for, and OCI
    ;; packages are tagged with their .asd version: publishing every locked
    ;; commit of a first-party repo would push a sha tag per dependency.
    (when (qlot-entry-snapshot entry)
      (return-from sync-github-entry (install-or-latest reference system)))
    (install-or-publish
     reference
     (lambda ()
       (ensure-publish-tools)
       (multiple-value-bind (source-dir revision cleanup)
           (uiop:symbol-call :cl-repository-packager/source-adapter :clone-git-source
                             (if (search "://" repo)
                                 repo
                                 (format nil "https://github.com/~a.git" repo))
                             :ref ref)
         (unwind-protect
              (progn
                (when (probe-file (merge-pathnames "qlfile" source-dir))
                  (cmd-sync :directory source-dir :overlay *requested-overlay*))
                (publish-source-dir source-dir
                                    :system-name system
                                    :source-url (if (search "://" repo) repo
                                                    (format nil "https://github.com/~a" repo))
                                    :revision revision
                                    :ref ref))
           (when cleanup (funcall cleanup))))))))

(define-condition local-dependency-missing (error)
  ((path :initarg :path :reader local-dependency-path)
   (directory :initarg :directory :reader local-dependency-qlfile-directory)
   (resolved :initarg :resolved :reader local-dependency-resolved))
  (:report (lambda (c s)
             (format s "cl-repo: local dependency ~a (qlfile in ~a) does not exist: ~a"
                     (local-dependency-path c)
                     (local-dependency-qlfile-directory c)
                     (local-dependency-resolved c))))
  (:documentation "A qlfile `local` entry names a directory that is not there."))

(defun local-dependency-directory (path directory)
  "The directory a qlfile `local` entry's PATH names: relative to DIRECTORY,
   the qlfile's directory, as qlot does (`..` included). → its truename.
   Signals LOCAL-DEPENDENCY-MISSING when it does not exist; USE-VALUE gives
   another directory."
  (let* ((base (uiop:ensure-directory-pathname directory))
         (base (or (uiop:directory-exists-p base) base))
         (resolved (uiop:ensure-directory-pathname
                    (merge-pathnames (if (pathnamep path) path (uiop:parse-native-namestring path)) base))))
    (or (uiop:directory-exists-p resolved)
        (restart-case (error 'local-dependency-missing
                             :path path :directory base :resolved resolved)
          (use-value (other)
            :report "Use another directory."
            :interactive (lambda () (list (read-line *query-io*)))
            (local-dependency-directory (namestring (uiop:ensure-directory-pathname other))
                                        base))))))

(defun qlfile-local-directories (directory)
  "The checkouts DIRECTORY's qlfile names with `local` entries, and theirs in
   turn: existing directories only (the sync reports a missing one)."
  (let ((seen (let ((dir (uiop:ensure-directory-pathname directory)))
                (list dir (or (uiop:directory-exists-p dir) dir))))
        (found '()))
    (labels ((walk (dir)
               (dolist (entry (ignore-errors (qlfile-entries dir)))
                 (when (eq (qlot-entry-kind entry) :local)
                   (let ((local (handler-case (local-dependency-directory
                                               (qlot-entry-ref entry) dir)
                                  (local-dependency-missing () nil))))
                     (when (and local (not (member local seen :test #'uiop:pathname-equal)))
                       (push local seen)
                       (push local found)
                       (walk local)))))))
      (walk (uiop:ensure-directory-pathname directory)))
    (nreverse found)))

(defun sync-qlot-entry (entry directory dist-url)
  (case (qlot-entry-kind entry)
    (:dist nil)
    (:ql
     (let* ((name (qlot-entry-name entry))
            (reference (ql-entry-reference name (qlot-entry-ref entry))))
       (install-or-publish reference
                           (lambda () (publish-ql-system name dist-url)))))
    ((:github :git)
     (sync-github-entry entry directory))
    (:http
     (let ((url (qlot-entry-ref entry)))
       (install-or-publish (qlot-entry-name entry)
                           (lambda ()
                             (let ((root (uiop:ensure-directory-pathname
                                          (merge-pathnames (format nil "cl-repo-http-~a/"
                                                                   (get-universal-time))
                                                           (uiop:temporary-directory)))))
                               (ensure-directories-exist root)
                               (uiop:run-program
                                (list "curl" "-fsSL" url "-o" (namestring (merge-pathnames "pkg.tgz" root)))
                                :output t :error-output t)
                               (uiop:run-program
                                (list "tar" "-xzf" (namestring (merge-pathnames "pkg.tgz" root))
                                      "-C" (namestring root))
                                :output t :error-output t)
                               (publish-source-dir root :source-url url))))))
    (:local
     (cmd-sync :directory (local-dependency-directory (qlot-entry-ref entry) directory)
               :overlay *requested-overlay*))
    (t (error "cl-repo: unsupported qlfile entry ~a" (qlot-entry-kind entry)))))

(defun qlfile-entries (directory)
  "The entries DIRECTORY's qlfile installs, at the versions its qlfile.lock
   pins when there is one (LOCKED-QLFILE-ENTRIES: what the qlfile no longer
   names is dropped from the lock). NIL without a qlfile."
  (let* ((dir (uiop:ensure-directory-pathname directory))
         (qlfile (merge-pathnames "qlfile" dir))
         (lock (merge-pathnames "qlfile.lock" dir)))
    (when (probe-file qlfile)
      (if (probe-file lock)
          (locked-qlfile-entries (read-qlfile qlfile) (read-qlfile-lock lock))
          (read-qlfile qlfile)))))

(defun sync-qlfile (directory)
  "Install the entries of DIRECTORY's qlfile (QLFILE-ENTRIES: pinned by its
   qlfile.lock). → T when there is a qlfile."
  (let ((dir (uiop:ensure-directory-pathname directory)))
    (unless (probe-file (merge-pathnames "qlfile" dir))
      (return-from sync-qlfile nil))
    (let ((entries (qlfile-entries dir))
          (dist-url *default-ql-dist*))
      (dolist (entry entries)
        (if (eq (qlot-entry-kind entry) :dist)
            (when (qlot-entry-ref entry)
              (setf dist-url (qlot-entry-ref entry)))
            (sync-qlot-entry entry dir dist-url)))
      t)))

(defun qlfile-system-names (directory)
  "The systems DIRECTORY's qlfile installs by name (QLFILE-ENTRIES): its ql,
   http, github and git entries. NIL without a qlfile."
  (loop for entry in (qlfile-entries directory)
        for name = (case (qlot-entry-kind entry)
                     ((:ql :http) (qlot-entry-name entry))
                     ((:github :git) (repo-system-name (qlot-entry-name entry))))
        when (stringp name)
          collect (string-downcase name)))

(defun overlay-request (overlay)
  "NIL for the automatic stack. A name selects that opt-in overlay."
  (cond ((or (null overlay) (eq overlay t)) nil)
        ((stringp overlay) overlay)
        (t (string-downcase (string overlay)))))

(define-condition extension-upgrade-failed (error)
  ((name :initarg :name :reader extension-upgrade-failed-name)
   (minimum :initarg :minimum :reader extension-upgrade-failed-minimum)
   (loaded :initarg :loaded :reader extension-upgrade-failed-loaded))
  (:report (lambda (c s)
             (format s "cl-repo: the project's .asd needs ~a >= ~a in this image, which runs ~a. "
                     (extension-upgrade-failed-name c)
                     (extension-upgrade-failed-minimum c)
                     (extension-upgrade-failed-loaded c))
             (format s "Loading the newer copy from the install tree did not take; reinstall the client."))))

(define-condition client-runs-older-system (error)
  ((name :initarg :name :reader older-system-name)
   (loaded :initarg :loaded :reader older-system-loaded-version)
   (required :initarg :required :reader older-system-required-version)
   (loaded-file :initarg :loaded-file :initform nil :reader older-system-loaded-file))
  (:documentation "The project needs a newer NAME than the one this client image
runs, and NAME owns native libraries, so it cannot be replaced in a running
image. CONTINUE uses the loaded copy.")
  (:report (lambda (c s)
             (format s "cl-repo: the project needs ~a >= ~a, but this cl-repo client runs ~a ~a~@[ (~a)~]. "
                     (older-system-name c) (older-system-required-version c)
                     (older-system-name c) (older-system-loaded-version c)
                     (older-system-loaded-file c))
             (format s "It loads native libraries, so it cannot be replaced in a running image. ")
             (format s "Upgrade the client (curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash), ")
             (format s "or run the work in a fresh image (cl-repo test without CL_REPO_TEST_IN_PROCESS)."))))

(defvar *reload-unsafe-systems* '("cl+ssl" "cffi")
  "Systems never reloaded in a running client although no native library lives
   in their own tree. CFFI reloads clear the client's callback table (#404).
   In particular, cl+ssl opens cl-stack-ssl's libcrypto, and its reload
   unloaded the live library (http-backend-async#44).")

(defun loaded-system-version (name)
  (let ((sys (asdf:registered-system name)))
    (and sys (asdf:component-loaded-p sys) (asdf:component-version sys))))

(defun %under-directory-p (path dir)
  (let ((p (uiop:truename* path)) (d (uiop:truename* dir)))
    (and p d (uiop:subpathp p d))))

(defun reload-safe-system-p (name)
  "True when reloading NAME cannot close or reopen native code: no loaded
   foreign library lives under its directory, it declares no asdf-native
   :NATIVE-LIBRARY component, and it is not in *RELOAD-UNSAFE-SYSTEMS*."
  (let* ((name (string-downcase (string name)))
         (sys (asdf:registered-system name))
         (dir (and sys (asdf:system-source-directory sys)))
         (native-class (and (find-package "ASDF-NATIVE")
                            (find-class (find-symbol "NATIVE-LIBRARY" "ASDF-NATIVE") nil))))
    (not (or (member (asdf:primary-system-name name) *reload-unsafe-systems* :test #'string=)
             (and sys native-class
                  (some (lambda (c) (typep c native-class)) (asdf:component-children sys)))
             (and dir (find-package "CFFI")
                  (some (lambda (lib)
                          (let ((path (uiop:symbol-call "CFFI" "FOREIGN-LIBRARY-PATHNAME" lib)))
                            (and path (%under-directory-p path dir))))
                        (uiop:symbol-call "CFFI" "LIST-FOREIGN-LIBRARIES" :loaded-only t)))))))

(defun ensure-loaded-at-least (name minimum)
  "When this image runs a pinned NAME older than MINIMUM: upgrade it in place
   if RELOAD-SAFE-SYSTEM-P, else signal CLIENT-RUNS-OLDER-SYSTEM (CONTINUE keeps
   the loaded copy)."
  (let ((loaded (loaded-system-version name)))
    (when (and loaded (pinned-system-p name)
               (version< (princ-to-string loaded) (princ-to-string minimum)))
      (if (reload-safe-system-p name)
          (upgrade-loaded-extension name minimum)
          (cerror "Use the loaded copy anyway." 'client-runs-older-system
                  :name name :loaded loaded :required minimum
                  :loaded-file (let ((sys (asdf:registered-system name)))
                                 (and sys (asdf:system-source-file sys))))))))

(defun required-minimums (roots)
  "(name . version) for every (:version name min) in the :depends-on closure of
   ROOTS that ASDF can find, keeping the highest minimum per name. Reads .asd
   files; loads no code."
  (let ((seen (make-hash-table :test #'equal))
        (mins (make-hash-table :test #'equal)))
    (labels ((walk (name)
               (let ((name (string-downcase (string name))))
                 (unless (gethash name seen)
                   (setf (gethash name seen) t)
                   (let ((sys (asdf:find-system name nil)))
                     (when sys
                       (dolist (spec (asdf:system-depends-on sys))
                         (multiple-value-bind (dep min) (asdf-dep-spec spec)
                           (when dep
                             (when min (note-minimum mins (string-downcase dep) min))
                             (walk dep))))))))))
      (mapc #'walk roots))
    (loop for k being the hash-keys of mins using (hash-value v) collect (cons k v))))

(defun ensure-project-requirements (roots)
  "Before loading project code into this image: every pinned system ROOTS need
   newer is upgraded (pure Lisp) or reported (native; CLIENT-RUNS-OLDER-SYSTEM)."
  (loop for (name . min) in (required-minimums roots)
        do (ensure-loaded-at-least name min)))

(defun upgrade-loaded-extension (name minimum)
  "Load NAME >= MINIMUM over the copy this image runs. Only for systems that
   RELOAD-SAFE-SYSTEM-P accepts; see ENSURE-LOADED-AT-LEAST. Signals
   EXTENSION-UPGRADE-FAILED when the loaded version is still below MINIMUM."
  (let ((before (loaded-system-version name)))
    (when (and before (version< (princ-to-string before) (princ-to-string minimum)))
      (msg "~&; cl-repo: upgrading the loaded ~a ~a to >= ~a~%" name before minimum)
      (unpin-system name)
      (asdf:clear-system name)
      (configure-asdf-source-registry)
      (asdf:load-system name)
      (let ((after (loaded-system-version name)))
        (when (or (null after) (version< (princ-to-string after) (princ-to-string minimum)))
          (error 'extension-upgrade-failed :name name :minimum minimum
                                           :loaded (or after before)))))))

(defun defsystem-depends-on-requirements (directory)
  "(name . minimum) per :defsystem-depends-on system of the top-level .asd
   files in DIRECTORY, the highest (:version name min) asked for, or NIL."
  (let ((wanted '()) (minimums '()))
    (dolist (asd (top-level-asds (uiop:ensure-directory-pathname directory)))
      (multiple-value-bind (names mins) (asd-defsystem-depends-on asd)
        (dolist (n names) (pushnew n wanted :test #'string=))
        (dolist (m mins)
          (let ((prev (assoc (car m) minimums :test #'string=)))
            (if prev
                (when (version< (cdr prev) (cdr m)) (setf (cdr prev) (cdr m)))
                (push m minimums))))))
    (mapcar (lambda (n) (cons n (cdr (assoc n minimums :test #'string=))))
            (reverse wanted))))

(defun ensure-defsystem-depends-on (directory)
  "Install the :defsystem-depends-on systems (asdf-native, cffi-grovel, ...) of
the .asd files in DIRECTORY that ASDF can't find, or finds older than a
(:version name min) entry asks for. ASDF loads them while reading the .asd,
before any :depends-on walk can see them. → the names installed.
An extension this image already runs below the minimum (the client's own
asdf-native) is upgraded in place: unpinned, cleared and loaded from the
install tree, since the project's .asd is read in this image."
  (let ((missing (remove-if (lambda (requirement)
                              (system-satisfied-p (car requirement) (cdr requirement)))
                            (defsystem-depends-on-requirements directory))))
    (loop for (n . min) in missing
          do (msg "~&; cl-repo: installing :defsystem-depends-on ~a~@[ (>= ~a)~]~%" n min)
             (apply #'ensure-systems (list n) :default-source :oci
                    (when min (list :minimum min)))
             (when min
               ;; The minimum check can register an older definition.
               ;; ASDF otherwise loads it even after the registry changes.
               (unless (or (pinned-system-p n) (asdf:component-loaded-p n))
                 (asdf:clear-system n))
               (ensure-loaded-at-least n min)))
    (mapcar #'car missing)))

(defun locked-defsystem-depends-on-gap (directory)
  "ENSURE-DEFSYSTEM-DEPENDS-ON for a sync from the lock, which installs
   nothing: an extension this image runs below the minimum is upgraded from
   the install tree. → the :defsystem-depends-on names that are not
   installed new enough, NIL when none."
  (let ((gap '()))
    (loop for (n . min) in (defsystem-depends-on-requirements directory)
          unless (system-satisfied-p n min)
            do (if (and min (installed-satisfies-p n min))
                   (ensure-loaded-at-least n min)
                   (push n gap)))
    (nreverse gap)))

(defvar *sync-with* nil
  "Extra install roots for CMD-SYNC beyond the .asd :ci :with list: the CI
   action's `with:` input and what pre-install hooks push onto
   cl-repository-ci-lib:*extra-with* (an event backend chosen by env).")

(defun sync-system-names (dir system)
  "The project systems a sync of DIR walks: SYSTEM, else every primary system
   of the top-level .asd files. NIL for a qlfile-only project; an error when
   DIR has neither .asd nor qlfile."
  (cond (system (list system))
        ((project-primary-systems dir))
        (t (discover-project-system dir) nil)))

(defun supply-own-overlays (dir system)
  "DROP-OUTDATED-OVERLAY, then SUPPLY-OWN-OVERLAY for each primary system a
   sync of DIR walks (#506). An unreachable registry is no reason to stop: the
   run goes on without the natives, as with none published. True when a file
   was written or deleted."
  (let ((any (and (drop-outdated-overlay dir) t)))
    (dolist (name (remove-duplicates
                   (mapcar #'asdf:primary-system-name (sync-system-names dir system))
                   :test #'string-equal)
                  any)
      (let ((written
              (handler-bind
                  ((registry-transport-error
                     (lambda (e)
                       (let ((restart (find-restart 'continue e)))
                         (when restart
                           (msg "~&; cl-repo: ~a: own published natives not fetched: ~a~%"
                                name e)
                           (invoke-restart restart))))))
                (supply-own-overlay dir name))))
        (when written
          (setf any t)
          (msg "~&; cl-repo: ~a: ~d file~:p of its published overlay written (~{~a~^, ~}); listed in ~a~%"
               name (length written) written +own-overlay-marker+))))))

(defun sync-walk-options (name dir system)
  "Keyword arguments of the dependency walk for the project system NAME: its
   :ci :with and :env installs, *SYNC-WITH*, and (a whole-project sync, no
   SYSTEM) the secondary systems its .asd defines. Reads that .asd."
  (asdf:find-system name nil)
  (multiple-value-bind (env-install env-load)
      (expand-ci-env (getf (ci-plist name) :env))
    (declare (ignore env-load))
    (list :with (append (project-with name) env-install *sync-with*
                        (unless system
                          (project-secondary-systems name dir)))
          :also-tests (getf (ci-plist name) :also-tests t))))

(defun walk-project-closure (dir system qlfile)
  "PROJECT-CLOSURE, walked now."
  (let ((closure '()) (missing '()) (minimums (make-hash-table :test #'equal)))
    (flet ((add (names unmet floors)
             (setf closure (union closure names :test #'string=)
                   missing (union missing unmet :test #'string=))
             (loop for (name . minimum) in floors
                   do (note-minimum minimums name minimum))))
      (dolist (name (sync-system-names dir system))
        (multiple-value-call #'add
                             (apply #'dependency-closure name (sync-walk-options name dir system))))
      (let ((extra (append (mapcar #'car (defsystem-depends-on-requirements dir))
                           (and qlfile
                                (remove-if-not (lambda (name) (asdf:find-system name nil))
                                               (qlfile-system-names dir))))))
        (when extra
          (multiple-value-bind (unmet floors names) (collect-missing-asdf-deps '() extra)
            (add names unmet floors)))))
    (values closure missing
            (loop for name being the hash-keys of minimums using (hash-value minimum)
                  collect (cons name minimum)))))

(defun project-closure (dir &optional system (qlfile t))
  "(values closure missing minimums) of the project in DIR, or of SYSTEM
   alone: every system name the sync's dependency walk reaches from the
   project systems and their extras, the .asd files' :defsystem-depends-on and
   (QLFILE) the findable qlfile entries; the names it finds unsatisfied; and
   an alist name → the highest :version floor. Reads .asd files and installs
   nothing. Walked once for the checks of one sync, and again after an
   install or a new registry (LOOKING-UP, #638)."
  (looking-up ('project-closure (namestring dir) system qlfile *target-lisps* *install-target*
               *sync-with*
               cl-repository-client/asdf-integration:*locked-versions*
               cl-repository-client/sync-lock:*accepted-client-packages*
               cl-repository-client/sync-lock:*refused-client-packages*)
    ;; nothing is installed meanwhile, so ASDF need not look at each .asd
    ;; again for every dependent
    #+asdf3.3 (asdf/session:with-asdf-session () (walk-project-closure dir system qlfile))
    #-asdf3.3 (walk-project-closure dir system qlfile)))

(defun register-project-again (dir names)
  "REGISTER-PROJECT after a sync changed where some of the closure NAMES come
   from. ASDF's answer for each that moved is dropped: inside an ASDF
   operation (the suite of a project that syncs) FIND-SYSTEM is cached, and
   the next walk would read the old .asd. A system this image runs stays."
  (register-project dir)
  (dolist (name names)
    (let* ((system (asdf:registered-system name))
           (old (and system (asdf:system-source-file system)))
           (new (and old (registry-search name))))
      (when (and new (not (uiop:pathname-equal old new))
                 (not (pinned-system-p name))
                 (not (asdf:component-loaded-p name)))
        (asdf:clear-system name)))))

(defun refuse-client-releases (dir system)
  "Take back the precedence ACCEPTED-CLIENT-DIRECTORIES gives a client
   release that is below a :version floor of the closure (#620), and register
   the project in DIR again. → true when there was one."
  (let ((before (accepted-client-directories dir)))
    (when before
      (multiple-value-bind (closure missing minimums) (project-closure dir system)
        (declare (ignore missing))
        (mapc #'refuse-client-package (mapcar #'car (client-releases-below minimums)))
        (unless (equal before (accepted-client-directories dir))
          (register-project-again dir closure)
          t)))))

(defun settle-client-tree (dir system entries &key resolved)
  "SETTLE-CLIENT-TREE-DRIFT of the closure of the project in DIR against
   ENTRIES (RESOLVED: the old lock, after a resolving sync), and the project
   registered again. A client release taken can bring a floor another one
   taken does not meet: then that one is refused and ENTRIES are settled
   again. → (values entries accepted)"
  (loop
    (multiple-value-bind (closure missing minimums) (project-closure dir system)
      (declare (ignore missing))
      (multiple-value-bind (settled reregister accepted)
          (settle-client-tree-drift closure entries :minimums minimums :resolved resolved)
        (when reregister
          (register-project-again dir closure))
        (unless (and accepted
                     (refuse-client-releases dir system))
          (return (values settled accepted)))))))

;;; Lisps (#469). Feature-gated dependencies are resolved for the target
;;; Lisps (*TARGET-LISPS*): the running Lisp and the one --lisp,
;;; CL_REPOSITORY_LISP or `ros -L` names. A resolving sync adds the Lisps the
;;; old lock was resolved for, so one cl-repo.lock holds the union. It
;;; records them with their features, (:lisps (("sbcl" . features) ...)),
;;; and each entry not every one of them needs gets :lisps ("ecl" ...). A
;;; sync from the lock installs the entries of this run's Lisps only.

(defun lockfile-lisps-gap (path)
  "NIL when the lock at PATH was resolved for every Lisp of *TARGET-LISPS*.
   Otherwise which it was not, a phrase. A lock with no Lisps record was
   resolved for the running Lisp."
  (let* ((recorded (read-lockfile-lisps path))
         (families (if (listp recorded)
                       (mapcar #'car recorded)
                       (list (running-lisp-family))))
         (missing (remove-if (lambda (family) (member family families :test #'string=))
                             (target-families))))
    (when missing
      (format nil "it was resolved for ~{~a~^, ~}, not ~{~a~^, ~}" families missing))))

(defun target-entries (entries)
  "The ENTRIES one of *TARGET-LISPS* needs: those with no :lisps, and those
   whose :lisps names one of them."
  (let ((families (target-families)))
    (remove-if-not (lambda (entry)
                     (let ((lisps (lockfile-entry-lisps entry)))
                       (or (null lisps)
                           (some (lambda (family) (member family lisps :test #'string=))
                                 families))))
                   entries)))

(defun lock-targets (dir targets)
  "TARGETS, and the Lisps DIR's cl-repo.lock was resolved for that are not
   among them, with the features it recorded: what a resolving sync
   resolves for, so a sync for one Lisp keeps what the lock holds for the
   others. A lock without a record is the running Lisp's, which a build for a
   target platform alone (#657) does not have among TARGETS."
  (let* ((path (lockfile-path dir))
         (recorded (and *use-lockfile* (read-lockfile-lisps path)))
         (others (cond ((listp recorded) recorded)
                       ((and (cross-build-p) (probe-file path)) (list (running-target t))))))
    (append targets
            (remove-if (lambda (lisp) (member (car lisp) targets :key #'car :test #'string=))
                       others))))

(defun closure-package-names (dir system)
  "The packages the closure of the project in DIR (SYSTEM only, when given)
   loads, for *TARGET-LISPS*: install tree and client tree."
  (let ((names (project-closure dir system)))
    (append (mapcar #'car (closure-packages names))
            (mapcar #'car (closure-client-packages names)))))

(defun mark-entry-lisps (entries dir system targets)
  "Set the :lisps of each of ENTRIES to the families of TARGETS whose own
   closure holds its package; NIL when all of them do. → ENTRIES."
  (when (rest targets)
    (let ((held (loop for target in targets
                      collect (cons (car target)
                                    (let ((*target-lisps* (list target)))
                                      (closure-package-names dir system))))))
      (dolist (entry entries)
        (let ((lisps (loop for (family . packages) in held
                           when (member (lockfile-entry-system entry) packages :test #'string=)
                             collect family)))
          (setf (lockfile-entry-lisps entry)
                (if (or (null lisps) (= (length lisps) (length targets))) nil lisps))))))
  entries)

(defun sync-from-lockfile (dir system &key strict)
  "Install the project in DIR from its cl-repo.lock when the lock is current:
   its inputs record matches the content of the project's .asd files, qlfile,
   qlfile.lock and cl-repo.conf (LOCKFILE-STALE-REASON; write dates do not
   count, #224), source policy allows its entries, each
   entry not installed records a registry or digest to install it from
   (LOCKFILE-REPRODUCTION-GAP), and it locks every package the dependency
   walk (PROJECT-CLOSURE) reaches, at
   the version the registry then resolves. A version not installed is pulled
   by its tag after a digest check; nothing is resolved and no tag listed.
   → T when the lock was used, NIL when it is not current. With STRICT
   (--locked), a lock that is not current signals LOCKFILE-NOT-CURRENT.
   A lock with no inputs record (an older client wrote it) is current when
   the other checks pass; without STRICT the record is then added to it,
   entries unchanged. --locked leaves the file as it is.
   Packages the closure loads from the client's own tree (#172): an entry
   the client serves is not installed, and one the client holds at another
   version signals CLIENT-TREE-VERSION-MISMATCH (SETTLE-CLIENT-TREE-LOCK).
   USE-CLIENT-VERSION writes the lock, with --locked too, unless
   *CLIENT-TREE-ACCEPT-WRITES-LOCK* is NIL (the ci action); a lock with no
   entry for such a package gets one without STRICT."
  (let* ((path (lockfile-path dir))
         (entries '())
         (reason nil)
         (unrecorded nil)
         (rewrite nil))
    (multiple-value-setq (reason unrecorded) (lockfile-stale-reason dir))
    (unless reason
      (handler-case (setf entries (read-lockfile path))
        (error (e)
          (setf reason (format nil "it cannot be read (~a)" e)))))
    (unless reason
      (setf reason (lockfile-policy-gap entries)))
    (unless reason
      ;; resolved for other Lisps than this run's (#469)
      (setf reason (lockfile-lisps-gap path)))
    ;; an entry that records no registry or digest and is not installed here
    ;; came from a local-only install: resolve rather than pull a tag no
    ;; registry has (#163)
    (unless reason
      (setf reason (lockfile-reproduction-gap entries)))
    (unless reason
      ;; a mutable tag (latest) that moved off a digest the registry no
      ;; longer serves: the lock cannot be installed as written (#222)
      (handler-case (when (install-lockfile-entries
                           ;; a :client-tree entry the client's own tree serves (#172)
                           (remove-if #'client-tree-entry-satisfied-p (target-entries entries)))
                      (register-project dir))
        (lockfile-tag-moved (e)
          (setf reason (princ-to-string e)))))
    (unless reason
      (handler-case (multiple-value-setq (entries rewrite)
                                         (settle-client-tree-lock dir system entries :strict strict))
        ;; the locked version to install over the client's (#620)
        (lockfile-tag-moved (e)
          (setf reason (princ-to-string e)))))
    (unless reason
      (let ((gap (locked-defsystem-depends-on-gap dir)))
        (when gap
          (setf reason (format nil "~{~a~^, ~} (:defsystem-depends-on) not installed" gap)))))
    (unless reason
      (multiple-value-bind (closure missing minimums) (project-closure dir system)
        (setf reason (or (if missing
                             (format nil "~{~a~@[ (~a or newer)~]~^, ~} not installed or too old"
                                     (loop for name in missing
                                           collect name
                                           collect (cdr (assoc name minimums :test #'string=))))
                             (lockfile-closure-gap entries closure))
                         ;; a locked multi-system image next to the newer
                         ;; own packages of what it bundles (#222)
                         (lockfile-line-gap
                          closure :locked cl-repository-client/asdf-integration:*locked-versions*)))))
    (cond ((null reason)
           (msg "~&; cl-repo: dependencies from cl-repo.lock (~d package~:p)~%" (length entries))
           (when (and (or rewrite (and unrecorded (not strict))) (not *dry-run*))
             (write-lockfile entries path (project-inputs dir) (read-lockfile-lisps path))
             (msg "~&; cl-repo: ~:[recorded the project's inputs in~;updated~] cl-repo.lock~%"
                  rewrite))
           t)
          (strict
           (error 'lockfile-not-current :path path :reason reason))
          (t
           (when (probe-file path)
             (msg "~&; cl-repo: cl-repo.lock is not current (~a); resolving~%" reason))
           nil))))

(defun isolate-client-dependents (dir system)
  "Install into the install tree each package the closure of the project in
   DIR (SYSTEM only, when given) loads from the client's own tree over a
   dependency it loads from the install tree (CLIENT-COPIES-OVER-REPLACED,
   #182), at the client's version, until none is left. The project image
   would otherwise compile it at the client's fasl path against another
   dependency than the client's. A registry without its tag leaves the
   client's copy in use, with a warning. → the packages tried."
  (let ((done '()))
    (loop repeat 20
          for closure = (project-closure dir system)
          for over = (remove-if (lambda (pair) (member (car pair) done :test #'string=))
                                (client-copies-over-replaced closure))
          while over
          do (dolist (entry (client-tree-lock-entries over))
               (msg "~&; cl-repo: the client's ~a ~a needs a dependency the project loads ~
                     from the install tree; installing it there too~%"
                    (lockfile-entry-system entry) (lockfile-entry-version entry))
               ;; a registry without the tag: the client's copy stays in use
               (handler-case (progn (install-lockfile-entries (list entry))
                               ;; accept mode puts the client's copy first otherwise
                               (refuse-client-package (lockfile-entry-system entry)
                                                      :keep-version t))
                 ((or cl-oci-client/conditions:not-found-error lockfile-entry-unavailable) (e)
                   (msg "~&; cl-repo: WARNING: could not install ~a ~a (~a); the project ~
                         loads the client's copy~%"
                        (lockfile-entry-system entry) (lockfile-entry-version entry) e))))
             (setf done (append done (mapcar #'car over)))
             (register-project-again dir closure))
    done))

(defun settle-client-tree-lock (dir system entries &key strict)
  "The checks of SYNC-FROM-LOCKFILE for packages the closure of the project
   in DIR loads from the client's own tree (#172, #182): each one ENTRIES
   lock at another version signals CLIENT-TREE-VERSION-MISMATCH
   (SETTLE-CLIENT-TREE-DRIFT); client-tree packages over a replaced
   dependency go into the install tree (ISOLATE-CLIENT-DEPENDENTS); without
   STRICT, those ENTRIES do not lock at all (a lock an older client wrote)
   get an entry. → (values entries rewrite), REWRITE true when the lock
   file should be written."
  (let ((rewrite nil))
    (multiple-value-bind (settled accepted) (settle-client-tree dir system entries)
      (setf entries settled
            ;; CI (#375): the client's copy for this run, the lock as committed
            rewrite (and accepted *client-tree-accept-writes-lock*)))
    (unless *dry-run*
      (isolate-client-dependents dir system))
    (unless strict
      (let ((unlocked (client-tree-unlocked (project-closure dir system) entries)))
        (when unlocked
          (msg "~&; cl-repo: locking ~{~a~^, ~} from the client's tree~%" (mapcar #'car unlocked))
          (setf entries (sort (append entries (client-tree-lock-entries unlocked :previous entries))
                              #'string< :key #'lockfile-entry-system)
                rewrite t))))
    (values entries rewrite)))

(defun settle-resolved-client-tree (dir system)
  "After a resolving sync of the project in DIR: SETTLE-CLIENT-TREE
   against the old cl-repo.lock, so the client's copy of a package does not
   silently replace the version the lock had (#182)."
  (let* ((path (lockfile-path dir))
         (previous (and (probe-file path) (ignore-errors (read-lockfile path)))))
    (when previous
      (settle-client-tree dir system previous :resolved t))))

(defun sync-resolving (dir system)
  "Install what the .asd files and qlfile of DIR ask for (SYSTEM only, when
   given), resolving what is missing against the registries. The qlfile's
   entries get their dependency closure too, as PROJECT-CLOSURE counts it: a
   qlfile-only project has no .asd to walk from, and its lock held the
   entries alone, so a fresh runner failed with Component not found (#170).
   A package the lock does not hold resolves to the newest published version
   (#167), except the qlfile's entries, installed at the reference it gives."
  (when (sync-qlfile dir)
    ;; a local or git entry synced another project, which registered itself
    (register-project dir))
  (let ((names (sync-system-names dir system))
        (entries (qlfile-system-names dir)))
    (when names
      ;; An extension appearing only in :defsystem-depends-on is
      ;; outside the runtime walk. Resolve it on the same terms (#404).
      (dolist (upgrade (cl-repository-client/quickload:outdated-installs
                        (mapcar #'car (defsystem-depends-on-requirements dir))
                        :keep entries))
        (let ((name (car upgrade)))
          (ensure-systems (list name) :default-source :oci :minimum (cdr upgrade))
          (unless (or (pinned-system-p name) (asdf:component-loaded-p name))
            (asdf:clear-system name))))
      (ensure-defsystem-depends-on dir))
    (dolist (name names)
      (let ((options (sync-walk-options name dir system)))
        (apply #'ensure-system-dependencies name :newest t :keep entries
                                                 :sources (project-sources name) options)))
    ;; installed packages, not checkouts: no test systems, no :ci extras
    (dolist (name entries)
      (when (asdf:find-system name nil)
        (ensure-system-dependencies name :also-tests nil :newest t :keep entries)))))

(defun sync-resolving-past-client (dir system)
  "SYNC-RESOLVING. In accept mode a locked client release hides what the sync
   installs for a floor above it (#620): the walk then fails on that floor,
   the release is refused (REFUSE-CLIENT-RELEASES) and the sync goes on."
  (loop
    (block refused
      (handler-bind ((unsatisfied-dependencies
                       (lambda (e)
                         (declare (ignore e))
                         (when (refuse-client-releases dir system)
                           (return-from refused)))))
        (return (sync-resolving dir system))))))

(defun refresh-project-trees (dir system &key installs checked (qlfile t))
  "REFRESH-STALE-INSTALLS for the closure of the project in DIR (SYSTEM
   only, when given), the pins being its cl-repo.lock's entries. After a
   swap the closure's systems are cleared (except the ones this image runs)
   and the source registry scanned again: a system found in the old tree
   (clack-handler-woo in woo's) is looked up anew, and found missing when
   its own package is not installed (#295). QLFILE NIL leaves the qlfile's
   entries out: before the qlfile is synced, looking them up would leave
   ASDF answering NIL for them after their install. → the packages replaced."
  ;; ASDF loads :defsystem-depends-on as a side effect of this scan.
  ;; Defer the scan until SYNC-RESOLVING has resolved the extensions.
  (when (and (not qlfile) (defsystem-depends-on-requirements dir))
    (return-from refresh-project-trees nil))
  (let* ((path (lockfile-path dir))
         (previous (and *use-lockfile* (probe-file path)
                        (handler-case (read-lockfile path)
                          (error () nil))))
         ;; before the first walk a :defsystem-depends-on may not be
         ;; installed yet: no closure to check then, the second call has one
         (closure (handler-case (project-closure dir system qlfile)
                    ((or asdf:missing-component asdf:load-system-definition-error) ()
                      (return-from refresh-project-trees nil))))
         (repaired (refresh-stale-installs closure :previous previous
                                                   :installs installs :checked checked)))
    (when repaired
      (dolist (name closure)
        (unless (or (pinned-system-p name) (asdf:component-loaded-p name))
          (asdf:clear-system name)))
      (configure-asdf-source-registry))
    repaired))

(defun settle-package-lines (dir system)
  "After SYNC-RESOLVING: when the closure mixes package lines
   (CLOSURE-LINE-CONFLICTS), the installed tree of each stale carrier is
   pulled again first when its registry now serves another image of the
   tag, or it records none (REPAIR-STALE-LINE-TREES, #283): a tree from
   before a tag was pushed again keeps .asd files the new image dropped.
   What still mixes gives way: each stale carrier leaves the locked
   versions (*LOCKED-VERSIONS*) and the walk resolves it again, to the
   newest published version as any package the lock does not hold (#167),
   as a lock entry below a floor gives way (#196). A sql-orm lock pinned
   sql-backend-postgres 0.1.0, which bundles sql-protocol 0.1.0, and kept
   it next to sql-protocol 0.2.0 (#222). What still mixes after that, with
   the new carriers' trees repaired too, signals MIXED-PACKAGE-LINES;
   CONTINUE writes the lock anyway."
  (labels ((conflicts ()
             (closure-line-conflicts (project-closure dir system)
                                     :locked cl-repository-client/asdf-integration:*locked-versions*))
           (repaired (conflicts)
             ;; → the conflicts left once the stale trees are pulled again
             (cond ((repair-stale-line-trees conflicts)
                    (configure-asdf-source-registry)
                    (conflicts))
                   (t conflicts))))
    (let ((conflicts (conflicts)))
      (when conflicts
        (setf conflicts (repaired conflicts))
        (when conflicts
          (let ((stale (remove-duplicates (mapcar #'line-conflict-package conflicts)
                                          :test #'string=)))
            (msg "~&; cl-repo: ~{~a~^; ~}; resolving ~{~a~^, ~} again~%"
                 (mapcar #'describe-line-conflict conflicts) stale)
            (setf cl-repository-client/asdf-integration:*locked-versions*
                  (remove-if (lambda (locked) (member (car locked) stale :test #'string-equal))
                             cl-repository-client/asdf-integration:*locked-versions*))
            (configure-asdf-source-registry)
            (sync-resolving dir system)
            (let ((left (conflicts)))
              (when left
                (setf left (repaired left)))
              (when left
                (cerror "Write cl-repo.lock with these package lines anyway."
                        'mixed-package-lines :conflicts left)))))))))

(defun write-project-lock (dir system installs)
  "Write DIR's cl-repo.lock: the packages the project's dependency closure is
   loaded from, at the versions the registry resolves, which are the ones the
   test image and `cl-repo run` load. Digests come from INSTALLS (this sync's
   INSTALL-RESULTs) or the old lock where they can. With SYSTEM (a sync of one
   system) the old entries outside its closure are kept. Resolved for more
   than one Lisp (*TARGET-LISPS*), the lock records them and the entries
   only some of them need (MARK-ENTRY-LISPS, #469). → the entries."
  (let* ((path (lockfile-path dir))
         (previous (and (probe-file path) (ignore-errors (read-lockfile path))))
         (entries (closure-lock-entries (project-closure dir system)
                                        :installs installs :previous previous)))
    (when system
      (dolist (old previous)
        (unless (find (lockfile-entry-system old) entries
                      :key #'lockfile-entry-system :test #'string=)
          (push old entries)))
      (setf entries (sort entries #'string< :key #'lockfile-entry-system)))
    (write-lockfile (mark-entry-lisps entries dir system *target-lisps*) path (project-inputs dir)
                    (if (or (rest *target-lisps*) (cross-build-p))
                        (mapcar #'target-record *target-lisps*)
                        :none))
    (setf cl-repository-client/asdf-integration:*locked-versions*
          (mapcar (lambda (e) (cons (lockfile-entry-system e) (lockfile-entry-version e)))
                  entries))
    (msg "~&; cl-repo: wrote cl-repo.lock (~d package~:p)~%" (length entries))
    entries))

(defun build-closure (dir system)
  "(values names roots): the systems a build of the project in DIR (SYSTEM only,
   when given) loads on the Lisp of this run alone, and the systems it starts
   from. No tests and no :ci extras, unlike PROJECT-CLOSURE."
  (let* ((*target-lisps* (list (or *install-target* (running-target))))
         (roots (or (sync-system-names dir system) (qlfile-system-names dir)))
         (closure '()))
    (flet ((add (names missing minimums)
             (when missing
               (error "cl-repo: the build needs ~{~a~@[ ~a or later~]~^, ~}, which cl-repo cannot install~@[ for ~a~]"
                      (loop for name in missing
                            collect name
                            collect (cdr (assoc name minimums :test #'string=)))
                      (and *install-target* (target-family *install-target*))))
             (setf closure (union closure names :test #'string=))))
      (dolist (name roots)
        (multiple-value-call #'add (dependency-closure name :also-tests nil)))
      (let ((extensions (mapcar #'car (defsystem-depends-on-requirements dir))))
        (when extensions
          (multiple-value-bind (missing minimums names) (collect-missing-asdf-deps '() extensions)
            (add names missing minimums)))))
    (values closure roots)))

(defun deliver-closure (dir system export)
  "The end of a sync for a target platform or with --export: refuse packages
   whose natives the target cannot have (CHECK-TARGET-NATIVES), and copy the
   sources of the BUILD-CLOSURE to the directory EXPORT, when given (#657)."
  (multiple-value-bind (names roots) (build-closure dir system)
    (let ((packages (closure-sources names :checkout dir)))
      (when (cross-build-p)
        (check-target-natives packages *install-target*))
      (when export
        (export-sources packages export :roots roots :target *install-target*)))))

(defun cmd-sync (&key (directory (uiop:getcwd)) system overlay locked (lock t) lisp (own-overlay t)
                   target export)
  "Install what the .asd and qlfile ask for.
   Without SYSTEM, every system the project's top-level .asd files define:
   each primary system, with its secondary systems (\"foo/agent\") as local
   roots whose dependencies are walked too. SYSTEM limits the walk to it.
   OVERLAY names an opt-in overlay such as cuda, installed on top of the automatic stack.
   LISP (--lisp), else CL_REPOSITORY_LISP: a Roswell Lisp the project also
   runs on; (:feature EXPR DEP) dependencies are resolved for it and the
   running Lisp (RUN-TARGETS, #469).
   TARGET (--target, \"emscripten/wasm32\"): a platform to build for
   (PLATFORM-TARGET, #657), LISP then being the Lisp that runs there. The
   dependencies are resolved for it alone, with its overlays, into a store of
   its own. The lock keeps what it holds for other Lisps. A package of the
   build with natives and none for TARGET signals TARGET-NATIVES-MISSING.
   EXPORT (--export), a directory: gets a copy of the sources the build loads,
   no tests (EXPORT-SOURCES).
   cl-repo.lock: when it is current (SYNC-FROM-LOCKFILE), the dependencies
   are installed from it, with no resolution and no tag listing. Otherwise
   they are resolved and the closure is written to it (WRITE-PROJECT-LOCK),
   for these Lisps and the ones the old lock was resolved for (LOCK-TARGETS).
   LOCKED T (--locked) installs from the lock and signals LOCKFILE-NOT-CURRENT
   rather than resolve. LOCKED :RESTORE (`cl-repo restore`) installs every
   entry of the lock again, current or not (CMD-RESTORE).
   LOCK NIL (--no-lock) resolves and neither reads nor writes the lock.
   OWN-OVERLAY T (default; --no-own-overlay is NIL): each primary system of
   the checkout with natives gets the native/ and grovel-cache/ files its
   own published version carries (SUPPLY-OWN-OVERLAY, #506), never over a
   checkout file and never into the lock.
   A sync that another sync runs (a qlfile's local or git entry) resolves and
   leaves its lock alone."
  (when (and locked (not (and lock *use-lockfile*)))
    (error "cl-repo: --locked and --no-lock exclude each other"))
  (let ((dir (uiop:ensure-directory-pathname directory))
        (*requested-overlay* (overlay-request overlay)))
    (when (member (namestring dir) *sync-stack* :test #'equal)
      (return-from cmd-sync nil))
    ;; no project here: fail before the lock is read, let alone installed (#368)
    (when (and (null *sync-stack*) (null system) (not (eq locked :restore))
               (not (project-directory-p dir)))
      (error 'not-a-project :directory dir))
    (let* ((outer (null *sync-stack*))
           (run (cond ((not outer) *target-lisps*)
                      (target (list (platform-target target (and (stringp lisp) lisp))))
                      (t (run-targets (test-lisp-spec lisp)))))
           (*install-target* (cond ((not outer) *install-target*)
                                   (target (first run))
                                   (t (second run))))
           (*use-lockfile* (and *use-lockfile* lock))
           (installs '())
           ;; the lock is written from the closure; no install adds to it
           (*install-recorder* (if outer
                                   (lambda (result) (push result installs))
                                   *install-recorder*)))
      ;; Pinned from the start: the walk's FIND-SYSTEM under the project registry
      ;; would otherwise re-register a system this image runs (cl+ssl) from the
      ;; install tree, and a later load would load it, and its library, again.
      ;; No shadowing warning: the project runs in another image, which loads
      ;; the newer copy (#169). Inside a scope that runs it here (cl-repo test
      ;; in process, grovel) this is that scope, which warns.
      (with-lookups ()
        (with-loaded-systems-pinned (:except (list dir) :keep *reload-unsafe-systems* :warn-shadowing nil)
          (cl-oci-client/http:with-batch-connections ()
            (let ((*sync-stack* (cons (namestring dir) *sync-stack*))
                  ;; one registry cache for the whole sync (CL-REPOSITORY#136)
                  (cl-repository-client/constraint-builder:*resolution-cache*
                    (or cl-repository-client/constraint-builder:*resolution-cache*
                        (cl-repository-client/constraint-builder:make-resolution-cache)))
                  (cl-oci-client/pull:*pull-cache*
                    (or cl-oci-client/pull:*pull-cache* (make-hash-table :test 'equal))))
              (ensure-default-registry)
              (register-project dir)
              (clear-project-systems dir)
              (multiple-value-prog1
                  (cond
                    ((eq locked :restore)
                     (cmd-restore :registry-url *default-registry* :namespace *default-namespace*))
                    ((and outer *use-lockfile*
                          (let ((*target-lisps* run))
                            (sync-from-lockfile dir system :strict locked))))
                    (t
                     (let ((*target-lisps* (if outer (lock-targets dir run) run)))
                       ;; stale trees of the closure first, so a system an old image
                       ;; carried counts as missing (#295); then the trees the walk
                       ;; reached that were not installed now
                       (let ((checked (make-hash-table :test 'equal)))
                         (unless *dry-run*
                           (refresh-project-trees dir system :checked checked :qlfile nil))
                         (sync-resolving-past-client dir system)
                         (unless *dry-run*
                           (when (refresh-project-trees dir system :installs installs :checked checked)
                             (sync-resolving-past-client dir system))))
                       (unless *dry-run*
                         (settle-package-lines dir system)
                         (when outer
                           (when *use-lockfile*
                             (settle-resolved-client-tree dir system))
                           (isolate-client-dependents dir system)))
                       (when (and outer *use-lockfile* (not *dry-run*))
                         (write-project-lock dir system installs)))))
                ;; the checkout's own published natives (#506): after the dependencies
                ;; and the lock, which it never enters; before anything reads the .asd
                ;; for the test (it picks grovel-cache/ at read time)
                (when (and own-overlay outer (not *dry-run*) (not (cross-build-p))
                           (project-directory-p dir)
                           (supply-own-overlays dir system))
                  (clear-project-systems dir))
                (when (and outer (not *dry-run*) (or target export))
                  (deliver-closure dir system export))))))))))

(defun project-directory-p (directory)
  "True when DIRECTORY holds a project: a top-level .asd file or a qlfile."
  (let ((dir (uiop:ensure-directory-pathname directory)))
    (or (uiop:directory-files dir "*.asd")
        (probe-file (merge-pathnames "qlfile" dir)))))

(defun cmd-lock-project (&key (directory (uiop:getcwd)))
  "`cl-repo lock`. In a project: sync it (from cl-repo.lock while that is
   current, else resolving), then write the lock from the project's
   dependency closure, as an unlocked sync does. A lock that held every
   installed system (an older `cl-repo lock`) is replaced (#159). Outside a
   project: CMD-LOCK, a lock of every installed system."
  (let ((dir (uiop:ensure-directory-pathname directory)))
    (if (project-directory-p dir)
        ;; One pin for both steps: writing the lock walks the closure again, and
        ;; an .asd read there loads its :defsystem-depends-on. Unpinned, that
        ;; replaced the client's own systems by the locked versions (#601).
        (with-loaded-systems-pinned (:except (list dir) :keep *reload-unsafe-systems* :warn-shadowing nil)
          ;; a resolving sync writes the lock too; its entries give the digests
          (cmd-sync :directory dir)
          (unless *dry-run*
            (write-project-lock dir nil '())))
        (cmd-lock))))

(defun project-registered-p (directory)
  "True when the source registry is already the one REGISTER-PROJECT gives
   DIRECTORY, with the preferences its cl-repo.lock gives now. Every install
   is followed by a rescan, so the registry's contents are current too."
  (equal asdf/source-registry:*source-registry-parameter*
         (source-registry-form (project-registry-directories directory)
                               :locked (locked-versions directory)
                               :extra (explicit-source-registry-entries))))

(defun test-setup (directory system &key synced)
  "Put the project's install tree on the registry. Returns the system name and
   the systems to load before it (:load-before-test, :ci :env loads).
   SYNCED: CMD-SYNC has just set the registry up for DIRECTORY. It is kept
   when it is the one REGISTER-PROJECT would make (PROJECT-REGISTERED-P),
   which saves a scan of the install tree."
  (let ((name (or system (discover-project-system directory))))
    (unless name
      (error "cl-repo: no system to test in ~a" directory))
    (unless (and synced (project-registered-p directory))
      (register-project directory))
    (multiple-value-bind (env-install env-load)
        (expand-ci-env (getf (ci-plist name) :env))
      (declare (ignore env-install))
      (values name (append (project-load-before-test name) env-load)))))

(defun prepare-test (&key (directory (uiop:getcwd)) system synced)
  "Make the project's install tree visible to ASDF, load init files and the
   :load-before-test systems. Returns the system name. After this, everything
   cl-repo sync installed (including :ci :with extras) can be loaded.
   Runs in this image, so a pinned system the project needs newer is upgraded
   or reported first (ENSURE-PROJECT-REQUIREMENTS). SYNCED: see TEST-SETUP."
  (multiple-value-bind (name extras) (test-setup directory system :synced synced)
    (ensure-project-requirements
     (append (list name) extras
             (let ((tests (format nil "~a/tests" name)))
               (and (asdf:find-system tests nil) (list tests)))))
    (dolist (extra extras)
      (asdf:load-system extra))
    name))

(defvar *test-in-subprocess*
  (not (member (uiop:getenv "CL_REPO_TEST_IN_PROCESS") '("1" "true" "yes") :test #'equal))
  "When true, CMD-TEST runs the suite in a fresh image of this Lisp that only
   gets the source registry. The client's own systems (dexador, cl+ssl and
   the OpenSSL it opened) then never meet the code under test.
   CL_REPO_TEST_IN_PROCESS=1 sets it to NIL.")

(defvar *test-image-hidden-variables* '()
  "Names of environment variables the test image and its children do not see.
   The sync before the suite does (it may read private packages with
   GITHUB_TOKEN). The ci action's phase test binds it (#602). No effect on a
   suite that runs in this image.")

(define-condition tests-failed (error)
  ((system :initarg :system :reader tests-failed-system)
   (exit-code :initarg :exit-code :reader tests-failed-exit-code))
  (:report (lambda (c s)
             (format s "cl-repo: testing ~a failed (exit code ~d~@[, ~a~])"
                     (tests-failed-system c) (tests-failed-exit-code c)
                     (exit-code-signal-note (tests-failed-exit-code c))))))

(defun exit-code-signal-note (code)
  "For an exit code above 128 off Windows (128 + N: the process died from
   signal N), a phrase that says so, or NIL. A test image killed by the OS
   is no failed assertion and no OOM kill per se; on macOS the crash report
   says why (#210)."
  (when (and (integerp code) (< 128 code 160) (not (uiop:os-windows-p)))
    (format nil "killed by signal ~d~@[; see ~a~]"
            (- code 128)
            (and (uiop:os-macosx-p) "~/Library/Logs/DiagnosticReports"))))

(define-condition test-image-exited-early (tests-failed)
  ()
  (:report (lambda (c s)
             (format s "cl-repo: testing ~a failed: the test image exited before the test-op ~
                        finished (exit code ~d, no completion marker)"
                     (tests-failed-system c) (tests-failed-exit-code c))))
  (:documentation "The test image exited 0 without writing the completion marker that
   follows ASDF:TEST-SYSTEM (#276): something in the suite ended the process
   midway (e.g. CCL's kernel exiting once a thread-0 hand-off removed the
   toplevel), so the rest of the suite never ran."))

(defvar *no-tests-conditions* '(("ROVE" "NO-TESTS-FOUND" "NO-TESTS-FOUND-SYSTEM-NAME"))
  "The conditions that say a test run found no tests, each a list (package
   name, symbol name) with, optionally, the name of the reader that gives the
   system the run was for. One counts only while the symbol is external in its
   package and names a condition type: Rove exports ROVE:NO-TESTS-FOUND (a
   warning) from 0.15.1. `cl-repo test` fails a run whose test-op signalled
   one (NO-TESTS-RAN, #512).")

(define-condition no-tests-ran (tests-failed)
  ()
  (:report (lambda (c s)
             (format s "cl-repo: testing ~a failed: the test-op ran no tests ~
                        (it signalled~{ ~a~^ or~})"
                     (tests-failed-system c)
                     (loop for (package name) in *no-tests-conditions*
                           collect (format nil "~a:~a" package name)))))
  (:documentation "The test-op returned, but the test framework signalled that it
   found no tests (*NO-TESTS-CONDITIONS*): a green run that tested nothing
   (#512: every ABCL leg ran 0 tests once Rove could not map the loaded fasls
   to their sources). CONTINUE accepts the run."))

(defparameter *no-tests-predicate*
  "(lambda (c entries tested directories)
     (flet ((own-p (named)
              (let* ((system (and named (asdf:registered-system (string-downcase (string named)))))
                     (place (and system (asdf:system-source-directory system)))
                     (homes (remove nil (cons (asdf:system-source-directory tested) directories))))
                (or (null system)
                    (null homes)
                    (and place
                         (some (lambda (home)
                                 (uiop:subpathp place (uiop:ensure-directory-pathname home)))
                               homes))))))
       (loop for (p n r) in entries
             thereis (let ((package (find-package p)))
                       (multiple-value-bind (type status) (and package (find-symbol n package))
                         (and (eq status :external)
                              (find-class type nil)
                              (typep c type)
                              (let ((reader (and r (find-symbol r package))))
                                (or (null reader)
                                    (not (fboundp reader))
                                    (own-p (funcall reader c))))))))))"
  "The text of the function that says whether the condition C reports an empty
   run of the system TESTED: C is one of ENTRIES (*NO-TESTS-CONDITIONS*), and
   the system it names, when it names one ASDF knows, lies beside TESTED or
   under one of DIRECTORIES. A framework's own suite runs empty fixture
   systems from a temporary directory or from no file at all (Rove, #603).
   Text, since the test image has no client: plain CL, ASDF and UIOP.")

(defun signal-no-tests-ran (name)
  "Signal NO-TESTS-RAN for the system NAME, with a CONTINUE restart."
  (restart-case (error 'no-tests-ran :system name :exit-code 0)
    (continue ()
      :report "Accept the run although it ran no tests."
      nil)))

(defun call-failing-on-no-tests (name thunk &optional directories)
  "THUNK's values (the test-op of NAME, a system of the project in
   DIRECTORIES, in this image). A warning that says NAME ran no tests
   (*NO-TESTS-PREDICATE*) is left to its other handlers, and once THUNK has
   returned NO-TESTS-RAN is signalled."
  (let ((empty nil)
        (no-tests-p (coerce (let ((*package* (find-package :cl-user)))
                              (read-from-string *no-tests-predicate*))
                            'function)))
    (multiple-value-prog1
        (handler-bind ((warning (lambda (c)
                                  (when (funcall no-tests-p c *no-tests-conditions* name directories)
                                    (setf empty t)))))
          (funcall thunk))
      (when empty
        (signal-no-tests-ran name)))))

(defparameter *no-tests-marker-suffix* " no-tests"
  "What follows the token in the completion marker of a test image whose
   test-op ran no tests.")

(defun no-tests-guard-form (test name directories finish)
  "The text of a form that runs the form TEST (a string: the test-op of NAME, a
   system of the project in DIRECTORIES) and then FINISH, a function of the
   name of a variable that is true when a warning said meanwhile that NAME ran
   no tests (*NO-TESTS-PREDICATE*); it returns the text of the forms to run
   then."
  (format nil "(let ((cl-user::%cl-repo-no-tests nil)) ~
                 (handler-bind ((warning (lambda (c) ~
                                  (when (funcall ~a c '~S ~S '~S) ~
                                    (setf cl-user::%cl-repo-no-tests t))))) ~
                   ~a) ~
                 (when cl-user::%cl-repo-no-tests ~
                   (format *error-output* \"~~&; cl-repo: the test-op ran no tests~~%\") ~
                   (finish-output *error-output*)) ~
                 ~a)"
          ;; one line: ros reads the text of -e as one
          (substitute #\Space #\Newline *no-tests-predicate*) *no-tests-conditions* name (namestrings directories)
          test (funcall finish "cl-user::%cl-repo-no-tests")))

(defun collapse-path-separators (namestring separator)
  "NAMESTRING with each run of SEPARATOR cut to one. A leading run keeps two
   when it has two or more: a Windows UNC \\\\host\\share prefix (#209)."
  (declare (type string namestring) (type character separator))
  (let ((lead (or (position separator namestring :test-not #'char=)
                  (length namestring))))
    (with-output-to-string (out)
      (write-string namestring out :end (min lead 2))
      (loop with previous = (and (plusp lead) separator)
            for i from lead below (length namestring)
            for char = (char namestring i)
            unless (and (char= char separator) (eql previous separator))
              do (write-char char out)
            do (setf previous char)))))

(defun test-image-command ()
  "Ask the running Lisp for a clean child command. NIL means use this image."
  (let ((argv (process-protocol:fresh-image-command)))
    ;; Roswell can double the separators of --core on Windows (#209).
    ;; Leave non-path arguments such as the Java classpath alone.
    (when argv
      (let ((image (rest (member "--core" argv :test #'string=))))
        (when image
          (setf (first image) (collapse-path-separators
                               (first image) (if (uiop:os-windows-p) #\\ #\/))))))
    argv))

;;; The Lisp of the test image (#421). CL_REPOSITORY_LISP, or `cl-repo test
;;; --lisp`, names a Roswell Lisp (ccl-bin/1.14, ecl/26.5.5) as the CI action
;;; does. The CI action starts the client itself on that Lisp; locally the
;;; client runs on Roswell's default, so a Lisp other than the running one
;;; starts as `ros -L <name> +Q` and only the suite runs there.

(defvar *test-image-lisp* nil
  "The Roswell Lisp name the test image starts with (ROS-TEST-IMAGE-COMMAND),
   or NIL for a fresh image of this Lisp. The image's setup forms then name
   nothing of this Lisp's own (ASDF-REQUIRE-FORM, TEST-IMAGE-GUARD-FORMS).")

(define-condition test-lisp-unavailable (error)
  ((lisp :initarg :lisp :reader test-lisp-unavailable-lisp)
   (reason :initarg :reason :reader test-lisp-unavailable-reason))
  (:report (lambda (c s)
             (format s "cl-repo: cannot test on ~a: ~a"
                     (test-lisp-unavailable-lisp c) (test-lisp-unavailable-reason c))))
  (:documentation "`cl-repo test` was asked for a Lisp (CL_REPOSITORY_LISP, --lisp)
   other than the running one, but the suite must run in this image
   (CL_REPO_TEST_IN_PROCESS, a pre-test function). CONTINUE runs it here."))

(defun test-lisp-spec (&optional lisp)
  "The Roswell Lisp name the suite should run on, or NIL for the running
   Lisp. LISP (--lisp) wins; :LOCAL (a bare --lisp) means the running Lisp;
   else CL_REPOSITORY_LISP when it is not empty. A hosted client names the
   project's Lisp where it would say the running one (#630)."
  (cond ((eq lisp :local) *project-lisp*)
        ((and (stringp lisp) (plusp (length lisp))) lisp)
        (t (let ((env (uiop:getenv "CL_REPOSITORY_LISP")))
             (if (and env (plusp (length env))) env *project-lisp*)))))

(defparameter *sbcl-runtime-options*
  '(("--core" . 1) ("--dynamic-space-size" . 1) ("--control-stack-size" . 1)
    ("--tls-limit" . 1) ("--noinform" . 0) ("--disable-ldb" . 0)
    ("--lose-on-corruption" . 0) ("--debug-environment" . 0)
    ("--merge-core-pages" . 0) ("--no-merge-core-pages" . 0)
    ("--help" . 0) ("--version" . 0))
  "SBCL C runtime options and how many arguments each takes. They must come
   before any toplevel option such as --eval.")

(defun ros-test-heap ()
  (let ((env (uiop:getenv "CL_REPO_DYNAMIC_SPACE_MB")))
    (cond ((null env) "4096")
          ((and (plusp (length env)) (string/= env "0") (every #'digit-char-p env))
           env))))

(defun ros-test-image-command (spec &optional (heap (ros-test-heap)))
  "Start the Roswell Lisp SPEC for the test image. By default SBCL gets
   CL_REPO_DYNAMIC_SPACE_MB (4096 MB if unset, Roswell's if empty or 0)."
  (append (list "ros" "-L" spec)
          (when heap (list (format nil "dynamic-space-size=~a" heap)))
          (list "+Q")))

(defun project-test-heap (name)
  "Return decimal MB for NAME's test image, or NIL when unspecified."
  (let* ((missing (gensym))
         (value (getf (getf (cl-repo-plist name) :test) :dynamic-space-size missing)))
    (unless (eq value missing)
      (let* ((end (and (stringp value) (- (length value) 2)))
             (factor (and end (plusp end)
                          (cond ((string-equal value "MB" :start1 end) 1)
                                ((string-equal value "GB" :start1 end) 1024))))
             (size (and factor
                        (loop for i below end always (char<= #\0 (char value i) #\9))
                        (parse-integer value :end end :radix 10))))
        (unless (and size (plusp size))
          (error "cl-repo: ~a requires a positive integer followed by MB or GB for :dynamic-space-size" name))
        (format nil "~D" (* size factor))))))

(defun sbcl-test-command (command heap)
  "Set one heap size, leaving core operands and toplevel arguments intact."
  (let ((args (rest command))
        (runtime (list (first command))))
    (loop for option = (assoc (first args) *sbcl-runtime-options* :test #'equal)
          while (and option (nthcdr (cdr option) args))
          do (if (equal (first args) "--dynamic-space-size")
                 (setf args (cddr args))
                 (dotimes (i (1+ (cdr option)))
                   (push (pop args) runtime))))
    (append (nreverse runtime) (list "--dynamic-space-size" heap) args)))

(defun project-test-command (name native spec default-heap)
  (let* ((family (if spec (lisp-spec-family spec) (running-lisp-family)))
         (heap (and (string= family "sbcl") (project-test-heap name))))
    (cond (spec (ros-test-image-command spec (or heap default-heap)))
          (heap (sbcl-test-command native heap))
          (t native))))

(defun test-image-description ()
  "The Lisp the test image runs, for the message before the suite."
  (if *test-image-lisp*
      (format nil "ros -L ~a" *test-image-lisp*)
      (format nil "~a ~a" (lisp-implementation-type) (lisp-implementation-version))))

(defparameter *test-image-announce-form*
  "(format t \"~&; cl-repo: test image: ~a ~a~%\" (lisp-implementation-type) (lisp-implementation-version))"
  "The test image's first form: it names its own Lisp, so the log shows
   which one ran the suite (#421).")

(defun test-image-guard-forms ()
  "-> (values first-forms last-forms) around a fresh image's --eval forms.
   SBCL's --non-interactive quits on an unhandled error and at the end; other
   Lisps get a *DEBUGGER-HOOK* that exits 1 and a final exit 0. The same Lisp
   reads the forms, so its reader conditionals pick its quit. An image of
   another Lisp (*TEST-IMAGE-LISP*, started through ros) always gets them."
  (if (or *test-image-lisp* #-sbcl t)
      (values
       (list "(setf *debugger-hook* (lambda (c h) (declare (ignore h)) (ignore-errors (format *error-output* \"~&Unhandled ~a: ~a~%\" (type-of c) c)) (finish-output *error-output*) #+sbcl (sb-ext:exit :code 1 :abort t) #+ccl (ccl:quit 1) #+ecl (ext:quit 1) #+abcl (ext:quit :status 1)))")
       (list "(progn (finish-output) #+sbcl (sb-ext:exit :code 0) #+ccl (ccl:quit 0) #+ecl (ext:quit 0) #+abcl (ext:quit :status 0))"))
      (values nil nil)))

(defun asdf-require-form ()
  "Load ASDF in the test image from this SBCL's contrib, as the client did.
   An image of another Lisp (*TEST-IMAGE-LISP*) requires its own."
  (let* ((home (and (not *test-image-lisp*) #+sbcl (process-protocol:lisp-home) #-sbcl nil))
         (fasl (and home (probe-file (merge-pathnames "contrib/asdf.fasl" home)))))
    (if fasl
        (format nil "(load ~S)" (uiop:native-namestring fasl))
        "(require :asdf)")))

(defmacro with-portable-print-syntax (&body body)
  "BODY under standard I/O syntax with *PRINT-READABLY* NIL, for forms another
   Lisp reads (the startup form of `cl-repo run`, the test image's --eval
   forms). Readably, SBCL prints a base-string, which NAMESTRING returns, as
   #A((n) BASE-CHAR . \"…\"): only SBCL reads that back, so ECL, CCL and ABCL
   stopped before the first form ran (#190, #203). Without it a string prints
   as \"…\" with its quotes and backslashes escaped. These forms hold only
   conses, symbols, strings and numbers, which print the same either way."
  `(with-standard-io-syntax
       (let ((*print-readably* nil))
         ,@body)))

(defun namestrings (form)
  "FORM with each pathname replaced by its namestring, so it prints readably."
  (cond ((pathnamep form) (namestring form))
        ((consp form) (cons (namestrings (car form)) (namestrings (cdr form))))
        (t form)))

(defun completion-marker-form (marker token &optional no-tests-variable)
  "The test image's last form: write TOKEN to the file MARKER. It is read
   only once ASDF:TEST-SYSTEM has returned, so the file holding TOKEN is the
   evidence that the test-op finished (#276). Plain CL, so any Lisp runs it.
   With NO-TESTS-VARIABLE (the name of a variable of the image, see
   NO-TESTS-GUARD-FORM) it writes TOKEN and *NO-TESTS-MARKER-SUFFIX* when
   that variable is true (#512)."
  (with-portable-print-syntax
    (format nil "(with-open-file (s ~S :direction :output :if-exists :supersede ~
                                      :if-does-not-exist :create) ~
                     (write-string ~a s) (finish-output s))"
            (uiop:native-namestring marker)
            (if no-tests-variable
                (format nil "(if ~a ~S ~S)" no-tests-variable
                        (concatenate 'string token *no-tests-marker-suffix*)
                        token)
                (format nil "~S" token)))))

(defun completion-marker-written-p (marker token)
  "True when the file MARKER holds TOKEN (COMPLETION-MARKER-FORM ran)."
  (and (probe-file marker)
       (equal (string-right-trim '(#\Space #\Tab #\Return #\Newline)
                                 (uiop:read-file-string marker))
              token)))

(defun completion-marker-no-tests-p (marker token)
  "True when the file MARKER holds TOKEN and *NO-TESTS-MARKER-SUFFIX*: the
   test-op finished and ran no tests."
  (completion-marker-written-p marker (concatenate 'string token *no-tests-marker-suffix*)))

(defun coverage-setup-form (name coverage)
  "The test image form that loads roswell/coverage.lisp and instruments
   NAME's code in the checkout (COVERAGE: CMD-TEST's plist, plus :checkout
   and :exclude)."
  (format nil "(progn (load ~S :verbose nil :print nil) ~
                       (funcall (find-symbol \"SETUP\" \"CL-REPO-COVERAGE\") ~S ~S '~S))"
          (uiop:native-namestring (coverage-source))
          name
          (uiop:native-namestring (getf coverage :checkout))
          (mapcar #'uiop:native-namestring (getf coverage :exclude))))

(defun coverage-test-form (name coverage)
  "ASDF:TEST-SYSTEM of NAME, then the coverage reports, written even when the
   suite fails."
  (format nil "(unwind-protect (asdf:test-system ~S) ~
                 (funcall (find-symbol \"FINISH\" \"CL-REPO-COVERAGE\") ~S ~S ~S))"
          name
          (uiop:native-namestring (getf coverage :lcov-file))
          (and (getf coverage :html) (uiop:native-namestring (getf coverage :html)))
          (uiop:native-namestring (getf coverage :counts-file))))

(defun test-image-forms (name extras pre-test-file &optional own-directories marker token coverage)
  "The --eval forms of the test image, as strings. Each is read only when the
   one before has run. The first loads FRESH-IMAGE-SETUP-FORMS from their file
   (IMAGE-SETUP-LOAD-FORM, #678), so the ASDF package exists by the second.
   With MARKER (a file) and TOKEN, the test form writes TOKEN there after
   ASDF:TEST-SYSTEM returns (COMPLETION-MARKER-FORM, #276), in the same --eval
   (#365). The fasl lock (FASL-LOCK-FORM) is in place before anything compiles
   (#162), and so is the quieting of the dependencies' compiles: files outside
   OWN-DIRECTORIES print no notes or style-warnings (QUIET-DEPS-FORM, #248).
   Printed portably (WITH-PORTABLE-PRINT-SYNTAX, #190). COVERAGE (see
   RUN-TEST-IMAGE) instruments the project before it loads and writes the
   coverage reports after the suite (#320)."
  (with-portable-print-syntax
      (remove nil
              (append
               (list (image-setup-load-form (fresh-image-setup-forms own-directories)))
               (list
                    (when coverage
                      (coverage-setup-form name coverage))
                    (when extras
                      (format nil "(dolist (s '~S) (asdf:load-system s))" extras))
                    (when pre-test-file
                      (format nil "(load ~S)" (uiop:native-namestring pre-test-file)))
                    (format nil "(asdf:load-system ~S)" name)
                    ;; One form: a restart that skips this --eval (CONTINUE
                    ;; with no restart of the suite's own, #365) skips the
                    ;; marker too.
                    (let ((test (if coverage
                                    (coverage-test-form name coverage)
                                    (format nil "(asdf:test-system ~S)" name))))
                      (no-tests-guard-form
                       test name own-directories
                       (lambda (variable)
                         (if marker
                             (completion-marker-form marker token variable)
                             (format nil "(when ~a (error \"cl-repo: the test-op of ~~a ran no tests\" ~S))"
                                     variable name))))))))))

(defun fresh-image-setup-forms (own-directories)
  "The first --eval forms of a fresh image cl-repo starts (the test image,
   the bundle image), as strings: ASDF, cl-repo's fasl root and its lock, the
   quieting of files outside OWN-DIRECTORIES, the project's source registry
   (as this image has it) and the own-install mapping. Printed portably."
  (with-portable-print-syntax
    (remove nil
            (list (asdf-require-form)
                  (format nil "~S" (output-translations-form))
                  (let ((lock (fasl-lock-form own-directories)))
                    (when lock (format nil "~S" lock)))
                  (let ((jna (abcl-jna-form)))
                    (when jna (format nil "~S" jna)))
                  (let ((quiet (quiet-deps-form own-directories)))
                    (when quiet (format nil "~S" quiet)))
                  (registry-setup-form asdf/source-registry:*source-registry-parameter*)
                  (cl-repository-client/asdf-integration:own-copies-form)))))

(defun image-setup-file (forms)
  "The pathname of a Lisp file holding FORMS (strings, one form each, as
   FRESH-IMAGE-SETUP-FORMS returns), one per line, in order, nothing else.
   CL:LOAD of it in a plain Lisp (no client, no Quicklisp) gives that Lisp
   the setup: a child of an image cl-repo started gets the image's systems
   and fasls through CL_REPO_IMAGE_SETUP (#527). Content-addressed:
   <XDG cache>/common-lisp/cl-repo/image-setup/<sha256 of the text>.lisp;
   an existing file is not rewritten, a new one is written atomically."
  (check-type forms list)
  (dolist (form forms)
    (check-type form string)
    (when (find-if (lambda (c) (member c '(#\Newline #\Return))) form)
      (error "cl-repo: an image setup form spans lines: ~s" form)))
  (let* ((octets (string-to-octets (format nil "~{~a~%~}" forms) :encoding :utf-8))
         (file (uiop:subpathname (uiop:xdg-cache-home)
                                 (format nil "common-lisp/cl-repo/image-setup/~a.lisp"
                                         (digest-hex (compute-digest octets))))))
    (unless (probe-file file)
      (ensure-directories-exist file)
      (with-atomic-output-file (s file :element-type '(unsigned-byte 8) :keep-identical t)
        (write-sequence octets s)))
    file))

(defun image-setup-load-form (forms)
  "The text of one form that loads the IMAGE-SETUP-FILE of FORMS. A command
   line carries this, never FORMS: they name every installed package, and a
   Windows command line holds 32767 characters (#678)."
  (with-portable-print-syntax
    (format nil "(load ~S :verbose nil :print nil :external-format :utf-8)"
            (namestring (image-setup-file forms)))))

(defun call-with-image-setup (forms thunk)
  "Call THUNK with CL_REPO_IMAGE_SETUP naming the IMAGE-SETUP-FILE of FORMS,
   so children started inside inherit it (#527). The earlier value (or its
   absence) comes back on any exit: nested in-process runs leave the outer
   image's value alone."
  (let ((value (uiop:native-namestring (image-setup-file forms)))
        (old (process-protocol:environment-variable "CL_REPO_IMAGE_SETUP")))
    (setf (process-protocol:environment-variable "CL_REPO_IMAGE_SETUP") value)
    (unwind-protect (funcall thunk)
      (setf (process-protocol:environment-variable "CL_REPO_IMAGE_SETUP") old))))

(defun call-without-variables (names thunk)
  "Call THUNK with the environment variables NAMES unset, and put them back."
  (let ((values (mapcar #'process-protocol:environment-variable names)))
    (unwind-protect
         (progn
           (dolist (name names)
             (setf (process-protocol:environment-variable name) nil))
           (funcall thunk))
      (loop for name in names
            for value in values
            do (setf (process-protocol:environment-variable name) value)))))

(defun coverage-exclude-directories (directory)
  "The registry trees other than the checkout DIRECTORY: their systems are
   never instrumented, even when one lies inside the checkout."
  (remove-if (lambda (dir) (uiop:pathname-equal dir (uiop:ensure-directory-pathname directory)))
             (project-registry-directories directory)))

(defun call-with-coverage-files (coverage directory thunk)
  "Call THUNK with COVERAGE completed for the test image: :checkout,
   :exclude, :lcov-file (the one asked for, else a temporary file) and
   :counts-file (sb-cover's expression counts). Temporary files are removed
   afterwards."
  (let* ((stamp (format nil "~36R" (random (expt 2 64) (make-random-state t))))
         (own-lcov (getf coverage :lcov))
         (lcov (if own-lcov
                   (uiop:parse-native-namestring own-lcov)
                   (merge-pathnames (format nil "cl-repo-coverage-~a.info" stamp)
                                    (uiop:temporary-directory))))
         (counts (merge-pathnames (format nil "cl-repo-coverage-~a.sexp" stamp)
                                  (uiop:temporary-directory))))
    (unwind-protect
         (progn
           (when (probe-file lcov) (delete-file lcov))
           (funcall thunk (list* :checkout (uiop:ensure-directory-pathname directory)
                                 :exclude (coverage-exclude-directories directory)
                                 :lcov-file lcov
                                 :counts-file counts
                                 coverage)))
      (uiop:delete-file-if-exists counts)
      (unless own-lcov
        (uiop:delete-file-if-exists lcov)))))

(defun report-coverage (coverage)
  "Print the summary of the LCOV file the test image wrote and check
   --coverage-min. Without the file (an image that died before the suite
   ended), say so; a minimum then fails."
  (let ((lcov (getf coverage :lcov-file)))
    (if (probe-file lcov)
        (let ((records (add-expression-counts
                        (read-lcov lcov)
                        (read-expression-counts (getf coverage :counts-file)))))
          (print-coverage-summary records :directory (getf coverage :checkout))
          (when (getf coverage :lcov)
            (format t "~&; cl-repo: LCOV in ~a~%" (uiop:native-namestring (truename lcov))))
          (let ((index (and (getf coverage :html)
                            (probe-file (merge-pathnames "cover-index.html"
                                                         (uiop:ensure-directory-pathname
                                                          (getf coverage :html)))))))
            (when index
              (format t "~&; cl-repo: HTML report in ~a~%" (uiop:native-namestring index))))
          records)
        (format *error-output* "~&; cl-repo: the test image wrote no coverage data~%"))))

(defun run-test-image (command name extras pre-test-file &optional own-directories coverage)
  "Run the suite of NAME in a fresh image (COMMAND). It passes only with exit
   code 0 and the completion marker the image's last form writes after
   ASDF:TEST-SYSTEM returns: an image that exits 0 midway signals
   TEST-IMAGE-EXITED-EARLY (#276), any other exit code TESTS-FAILED.
   COVERAGE (see CALL-WITH-COVERAGE-FILES) prints the coverage summary once
   the image exits, and a total under its :min signals COVERAGE-BELOW-MINIMUM
   after the suite passed (#320)."
  (msg "~&; cl-repo: testing ~a in a fresh image (~a)~%" name (test-image-description))
  (let ((token (format nil "cl-repo-test-done-~36R"
                       (random (expt 2 64) (make-random-state t)))))
    (uiop:with-temporary-file (:pathname marker :prefix "cl-repo-test-done-"
                               :type "txt")
      (let* ((code (nth-value 2 (call-with-image-setup
                                 ;; The forms TEST-IMAGE-FORMS puts first, in the same context (#527).
                                 (fresh-image-setup-forms own-directories)
                                 (lambda ()
                                   (call-without-variables *test-image-hidden-variables*
                                                           (lambda ()
                                                             (uiop:run-program
                                                              (append command
                                                                      (loop for form in (multiple-value-bind (first last)
                                                                                            (test-image-guard-forms)
                                                                                          (append first
                                                                                                  (unless *quiet* (list *test-image-announce-form*))
                                                                                                  (test-image-forms name extras pre-test-file
                                                                                                                    own-directories
                                                                                                                    marker token coverage)
                                                                                                  last))
                                                                            append (list "--eval" form)))
                                                              :ignore-error-status t
                                                              :output :interactive
                                                              :error-output :interactive
                                                              :input :interactive)))))))
             (records (and coverage (report-coverage coverage))))
        (unless (zerop code)
          (error 'tests-failed :system name :exit-code code))
        (cond ((completion-marker-written-p marker token))
              ((completion-marker-no-tests-p marker token)
               (signal-no-tests-ran name))
              (t
               (error 'test-image-exited-early :system name :exit-code code)))
        (when coverage
          (check-coverage-minimum records (getf coverage :min)))))
    name))

;;; The launcher's completion marker (#280). roswell/cl-repo, for a command
;;; line with `test`, creates an empty file and names it in
;;; CL_REPO_TEST_MARKER. The outermost CMD-TEST claims it ("started") and
;;; writes "done" once the suite has returned, whether it ran in a fresh image
;;; or in this process. A Lisp that exits 0 in between leaves "started", and
;;; the launcher fails the command. A nested CMD-TEST (in this process, or in
;;; an image the suite starts) finds the file claimed and leaves it alone.

(defvar *test-marker* nil
  "The completion marker file, overriding CL_REPO_TEST_MARKER (tests).")

(defvar *test-marker-claimed* nil
  "True inside a CMD-TEST that looked for the marker: nested calls skip it.")

(defun test-marker-file ()
  "The completion marker file the launcher made, or NIL."
  (let ((name (or *test-marker* (uiop:getenv "CL_REPO_TEST_MARKER"))))
    (and name
         (plusp (length (namestring name)))
         (probe-file (if (pathnamep name) name (uiop:parse-native-namestring name))))))

(defun write-test-marker (file state)
  (with-open-file (s file :direction :output :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string state s)
    (finish-output s)))

(defun claim-test-marker ()
  "When the launcher's marker exists and is still empty, write \"started\"
   there and return its path. NIL otherwise: no launcher, or an outer
   cl-repo test owns it."
  (let ((file (test-marker-file)))
    (when (and file
               (zerop (length (string-trim '(#\Space #\Tab #\Return #\Newline)
                                           (uiop:read-file-string file)))))
      (write-test-marker file "started")
      file)))

(defun call-with-test-marker (thunk)
  "THUNK's values. The marker CLAIM-TEST-MARKER took reads \"done\" only once
   THUNK has returned. No UNWIND-PROTECT: an exit midway (UIOP:QUIT unwinds
   on SBCL) must leave \"started\"."
  (if *test-marker-claimed*
      (funcall thunk)
      (let* ((marker (claim-test-marker))
             (*test-marker-claimed* t))
        (multiple-value-prog1 (funcall thunk)
          (when marker
            (write-test-marker marker "done"))))))

(defun cmd-test (&rest args &key directory system overlay sync pre-test pre-test-file
                              locked lock coverage lisp own-overlay)
  "Sync, then asdf:test-system (%CMD-TEST, which has the defaults). Run from
   the cl-repo launcher, the launcher's completion marker reads \"done\" once
   the suite has returned (CALL-WITH-TEST-MARKER, #280)."
  (declare (ignore directory system overlay sync pre-test pre-test-file
                   locked lock coverage lisp own-overlay))
  (take-exit-code-file)
  (call-with-test-marker (lambda () (apply #'%cmd-test args))))

(defun %cmd-test (&key (directory (uiop:getcwd)) system overlay (sync t) pre-test pre-test-file
                    locked (lock t) coverage lisp (own-overlay t))
  "Sync, then asdf:test-system. A system with no test-op still exits 0.
   The suite runs in a fresh image (*TEST-IN-SUBPROCESS*); a failure signals
   TESTS-FAILED. PRE-TEST-FILE is loaded there once the install tree is on
   the registry and before the system loads (CI pre-test hooks). PRE-TEST, a
   function of no arguments, runs at that point too, but a function cannot
   cross into another image: passing one runs the suite in this image.
   LOCKED and LOCK are the sync's (--locked, --no-lock): with a current
   cl-repo.lock the sync installs from it and resolves nothing.
   COVERAGE, a plist (:min :html :lcov, see COVERAGE-REQUEST) or NIL:
   compile the project's own code with sb-cover, print its line and branch
   coverage, write the reports asked for, and fail under :min (#320). SBCL
   2.6.0+ and the fresh image only; elsewhere COVERAGE-UNSUPPORTED, before
   the sync.
   LISP (--lisp), else CL_REPOSITORY_LISP: the Roswell Lisp the suite runs
   on (TEST-LISP-SPEC, #421). Another Lisp than this one starts through
   `ros -L`; a suite that must run in this image signals
   TEST-LISP-UNAVAILABLE (CONTINUE: run it here)."
  (let* ((spec (test-lisp-spec lisp))
         (foreign (and spec (not (running-lisp-p spec)) spec))
         (fresh (and *test-in-subprocess* (not pre-test)))
         (native (and fresh (not foreign) (test-image-command)))
         (*test-image-lisp* (and fresh foreign))
         (child (or *test-image-lisp* native))
         (default-heap (and *test-image-lisp* (ros-test-heap)))
         (*install-target* (second (run-targets *test-image-lisp*)))
         (checkout (list (uiop:ensure-directory-pathname directory)))
         (*use-lockfile* (and *use-lockfile* lock)))
    (when (and foreign (not child))
      (restart-case
          (error 'test-lisp-unavailable
                 :lisp foreign
                 :reason (format nil "the suite runs in this image (~a ~a): ~
                                      CL_REPO_TEST_IN_PROCESS or a pre-test function"
                                 (lisp-implementation-type) (lisp-implementation-version)))
        (continue ()
          :report "Run the suite in this image's Lisp."
          nil)))
    (when coverage
      (if (and *test-image-lisp* (string/= (lisp-spec-family *test-image-lisp*) "sbcl"))
          (error 'coverage-unsupported
                 :reason (format nil "coverage uses sb-cover, so it needs SBCL; the suite runs on ~a"
                                 *test-image-lisp*))
          (check-coverage-supported (and child t))))
    (if child
        (progn
          (when sync
            ;; the suite runs in the fresh image, which loads the locked versions
            (with-loaded-systems-pinned (:except checkout :keep *reload-unsafe-systems* :warn-shadowing nil)
              (cmd-sync :directory directory :system system :overlay overlay
                        :locked locked :lock lock :lisp lisp :own-overlay own-overlay)))
          ;; TEST-SETUP reads the project's .asd here: its :defsystem-depends-on
          ;; that this image runs stay the loaded copies (cffi 0.24.1.86 over
          ;; the client's 0.24.1: EXPORT name conflicts). The fresh image
          ;; loads the project's own versions.
          (multiple-value-bind (name extras command)
              (with-loaded-systems-pinned (:except checkout :keep *reload-unsafe-systems* :warn-shadowing nil)
                (multiple-value-bind (name extras) (test-setup directory system :synced sync)
                  (values name extras (project-test-command name native *test-image-lisp* default-heap))))
            (if coverage
                (call-with-coverage-files
                 coverage directory
                 (lambda (coverage)
                   (run-test-image command name extras pre-test-file checkout coverage)))
                (run-test-image command name extras pre-test-file checkout))))
        ;; Systems this image already runs (the client's cl+ssl, cl-stack-ssl, ...)
        ;; stay where they were loaded from: a second copy from the install tree
        ;; re-ran cl+ssl's reload.lisp, which unloads the live libcrypto, and SBCL
        ;; crashed re-linking foreign symbols (http-backend-async#44 on ci-base).
        ;; The checkout itself is never pinned: its code is what is under test.
        (with-loaded-systems-pinned (:except checkout)
          (when sync
            (cmd-sync :directory directory :system system :overlay overlay
                      :locked locked :lock lock :lisp lisp :own-overlay own-overlay))
          (let ((name (prepare-test :directory directory :system system :synced sync)))
            (msg "~&; cl-repo: testing ~a in this image (~a ~a)~%" name
                 (lisp-implementation-type) (lisp-implementation-version))
            ;; children of the suite load this image's setup (#527)
            (call-with-image-setup
             (fresh-image-setup-forms checkout)
             (lambda ()
               (when pre-test
                 (funcall pre-test))
               (when pre-test-file
                 (load pre-test-file))
               (let ((quiet (quiet-deps-form checkout)))
                 (when quiet (eval quiet)))
               (asdf:load-system name)
               (call-failing-on-no-tests name (lambda () (asdf:test-system name)) checkout))))))))

(defparameter *sbcl-script-runtime-options*
  '("--noinform" "--disable-ldb" "--lose-on-corruption" "--end-runtime-options")
  "What --script implies as a runtime option. Once a toplevel --eval precedes
   it, --script is only a toplevel option, so these are given explicitly.")

(defun sbcl-startup (form args)
  "ARGS with --eval FORM after SBCL's leading runtime options (#130): after
   --eval, --noinform is a fatal \"runtime option in the middle of Lisp
   options\" and --script no longer implies --noinform, so the banner reached
   stdout. `--script FILE` keeps its meaning: its runtime implications, then
   --eval FORM, then the toplevel `--script FILE` (no init files, debugger
   off, script stream handling), which must stay last as it ends the
   toplevel options."
  (let ((runtime '()))
    (loop
      (let* ((arg (first args))
             (entry (and (stringp arg) (assoc arg *sbcl-runtime-options* :test #'string=))))
        (cond
          ((equal arg "--end-runtime-options")
           (return (append (reverse runtime) (list arg "--eval" form) (rest args))))
          ((equal arg "--script")
           (return (append (reverse runtime)
                           (remove-if (lambda (o) (member o runtime :test #'equal))
                                      *sbcl-script-runtime-options*)
                           (list "--eval" form)
                           args)))
          ((and entry (> (length args) (cdr entry)))
           (dotimes (i (1+ (cdr entry)))
             (push (pop args) runtime)))
          (t
           (return (append (reverse runtime) (list "--eval" form) args))))))))

(defun lisp-startup (program form rest)
  "REST, the arguments of PROGRAM, with FORM evaluated at startup.
   Roswell starts with +Q: its default init loads Roswell's Quicklisp, which
   then answered for every system the project registry lacks, so a missing
   :depends-on loaded from the Quicklisp dist without a word (#166). A -Q in
   REST still turns Quicklisp on: Roswell's later option wins."
  (let ((name (pathname-name (uiop:parse-native-namestring program))))
    (cond
      ((string-equal name "ros") (append (list "+Q" "-e" form) rest))
      ((string-equal name "ecl") (append (list "-eval" form) rest))
      ((string-equal name "sbcl") (sbcl-startup form rest))
      ((member name '("ccl" "abcl") :test #'string-equal)
       (append (list "--eval" form) rest))
      (t rest))))

(defparameter *no-debugger-form*
  "#+sbcl (sb-ext:disable-debugger) #-sbcl (setf *debugger-hook* (lambda (c h) (declare (ignore h)) (ignore-errors (format *error-output* \"~&Unhandled ~s: ~a~%\" (type-of c) c) (finish-output *error-output*)) (funcall (find-symbol \"QUIT\" \"UIOP\") 1)))"
  "Startup text that turns the debugger off: an unhandled error prints and
   exits 1. SBCL: DISABLE-DEBUGGER (backtrace, exit 1). Other Lisps: a
   *DEBUGGER-HOOK* that quits; it names UIOP by FIND-SYMBOL, as ASDF is not
   loaded yet when this is read.")

(defun stdin-terminal-p ()
  "True when standard input is a terminal, or when this Lisp cannot tell."
  #+sbcl
  (let ((isatty (find-symbol "UNIX-ISATTY" "SB-UNIX")))
    (if (and isatty (fboundp isatty))
        (handler-case (and (funcall isatty 0) t)
          (error () t))
        t))
  #+miser (interactive-stream-p uiop:*stdin*)
  #-(or sbcl miser) t)

(defun debugger-wanted-p ()
  "Whether the Lisp `cl-repo run` / `cl-repo ros` starts keeps its debugger
   (#413). CL_REPO_DEBUGGER=1|on|yes|true keeps it, 0|off|no|false turns it
   off; unset, it stays only when stdin is a terminal. With stdin not a
   terminal (CI, a pipe, </dev/null) the debugger read EOF and the Lisp
   exited 0 after an error, so a failed step passed."
  (let ((env (uiop:getenv "CL_REPO_DEBUGGER")))
    (cond ((member env '("1" "on" "yes" "true") :test #'equalp) t)
          ((member env '("0" "off" "no" "false") :test #'equalp) nil)
          (t (stdin-terminal-p)))))

(defun run-startup-form (directory &key (debugger (debugger-wanted-p)))
  "The form `cl-repo run` starts a lisp with: load ASDF, take cl-repo's fasl
   root (OUTPUT-TRANSLATIONS-FORM) and its fasl lock (FASL-LOCK-FORM, #162),
   and the project's source registry. Printed so that any Lisp reads it
   (WITH-PORTABLE-PRINT-SYNTAX): ECL, CCL and ABCL could not (#190, #203).
   DEBUGGER NIL: first *NO-DEBUGGER-FORM*, so an unhandled error exits 1
   (#413)."
  (with-portable-print-syntax
    (format nil "(progn ~a (require \"asdf\") ~s ~s ~s ~a ~a)"
            (if debugger "" *no-debugger-form*)
            (output-translations-form)
            (fasl-lock-form (list directory))
            (abcl-jna-form)
            (registry-setup-form
             (source-registry-form (project-registry-directories directory)
                                   :locked (locked-versions directory)
                                   :extra (explicit-source-registry-entries)))
            ;; The sync before this registered the same project (#199).
            (or (cl-repository-client/asdf-integration:own-copies-form
                 :locked (locked-versions directory))
                ""))))

(defun drop-own-sbcl-home ()
  "Unset SBCL_HOME in this process when it is this SBCL's own home, as Roswell
   sets it when it starts the client. The command `cl-repo run` starts next
   inherits the environment: an `sbcl` from PATH of another version then
   loaded this SBCL's contribs (Homebrew 2.6.9 with Roswell's 2.4.11, #153).
   Unset, each SBCL finds its own contribs beside its runtime, and Roswell
   sets it again for the SBCL it starts. An SBCL_HOME naming another
   directory was set on purpose and stays. → T when it was unset."
  #+(and sbcl (not win32))
  (let* ((env (uiop:getenv "SBCL_HOME"))
         (own (process-protocol:lisp-home))
         (home (and env (plusp (length env))
                    (uiop:truename* (uiop:ensure-directory-pathname
                                     (uiop:parse-native-namestring env))))))
    (when (and home own (uiop:truename* own)
               (uiop:pathname-equal home (uiop:truename* own)))
      (process-protocol:unset-environment-variable "SBCL_HOME")))
  #-(and sbcl (not win32)) nil)

(defun run-foreground-command (command)
  "Run COMMAND (a list) on this terminal and return its exit code. Ctrl-C
   sends SIGINT to the whole foreground group: the child handles it, and the
   wrapper waits for the child instead of dying with a backtrace (#205).
   While the child runs, SIGINT here gets a handler that does nothing; a Lisp
   function, not :IGNORE, so the child starts with SIGINT at its default (an
   ignored signal is inherited across exec). The handler set before is
   restored after."
  (let* ((guard (and (not (uiop:os-windows-p)) (signals-supported-p)))
         (saved (and guard (get-signal :sigint)))
         (installed (and guard
                         (handler-case
                             (progn (set-signal :sigint (lambda (signo) (declare (ignore signo))))
                               t)
                           (process-signal-error () nil)))))
    (unwind-protect
         (nth-value 2 (uiop:run-program command
                                        :ignore-error-status t
                                        :output :interactive
                                        :error-output :interactive
                                        :input :interactive))
      (when installed
        (ignore-errors (set-signal :sigint saved))))))

(defvar *exit-code-file* nil
  "Where the caller of this process reads the whole of a command's exit code
   (TAKE-EXIT-CODE-FILE).")

(defun take-exit-code-file ()
  "Take CL_REPO_EXIT_CODE_FILE out of the environment, so no child writes to
   it, and keep it in *EXIT-CODE-FILE*. roswell/cl-repo sets it on Windows,
   where a shell reads 8 of the 32 bits of an exit code: the file cl-repo.cmd
   reads the whole code from, or - when it was not started by cl-repo.cmd."
  (let ((value (process-protocol:environment-variable "CL_REPO_EXIT_CODE_FILE")))
    (setf *exit-code-file* (and (plusp (length value)) value))
    (when value
      (process-protocol:unset-environment-variable "CL_REPO_EXIT_CODE_FILE"))
    *exit-code-file*))

(defun own-exit-code (code)
  "The code to exit with after a command ended with CODE: the same 32 bits,
   signed. Windows gives a crash's NTSTATUS, 3221226505, and a Lisp exits with
   a signed 32-bit integer (#614). Through a shell (*EXIT-CODE-FILE*) a code it
   would cut goes to the file, or to the error output when there is none, and
   the result is its low 8 bits, never 0."
  (let ((signed (- (mod (+ code (expt 2 31)) (expt 2 32)) (expt 2 31))))
    (cond ((or (null *exit-code-file*) (<= 0 signed 255)) signed)
          (t (if (string= *exit-code-file* "-")
                 (format *error-output* "~&cl-repo: the command's exit code was ~d (0x~8,'0x)~%"
                         signed (ldb (byte 32 0) signed))
                 (with-open-file (out (uiop:parse-native-namestring *exit-code-file*)
                                      :direction :output :if-exists :supersede)
                   (format out "~d~%" signed)))
             (max 1 (ldb (byte 8 0) signed))))))

(defun cmd-run (argv &key (directory (uiop:getcwd)) system overlay (own-overlay t))
  "Sync (SYSTEM, else every project system), then exec ARGV. A lisp
   implementation is started with the source registry already configured.
   CL_SOURCE_REGISTRY is not exported. The startup form loads ASDF itself and
   names it only through FIND-SYMBOL, so it reads and runs whatever options
   come before it (ros +Q starts without ASDF). For sbcl it follows the runtime
   options (SBCL-STARTUP). The sync's own messages go to stderr: stdout is the
   command's, for stdio servers (ACP, MCP) started this way (#130).
   OWN-OVERLAY as CMD-SYNC's: NIL keeps the checkout's natives as they are."
  (when (or (zerop (length (first argv))) (uiop:string-prefix-p "-" (first argv)))
    (error "cl-repo: run requires a command after -- (for example, cl-repo run -- sbcl --noinform)"))
  (take-exit-code-file)
  (let* ((spec (command-roswell-lisp argv))
         (*install-target* (second (run-targets (test-lisp-spec spec)))))
    (let ((*standard-output* *error-output*))
      (cmd-sync :directory directory :system system :overlay overlay
                :own-overlay own-overlay
                ;; `ros -L ecl/26.5.5 ...` runs the project on ECL (#469)
                :lisp spec))
    (drop-own-sbcl-home)
    (let* ((form (run-startup-form directory))
           (args (lisp-startup (first argv) (image-setup-load-form (list form)) (rest argv)))
           ;; the command and its children see the run image's own setup,
           ;; *no-debugger-form* included: nothing left out (#527, #413)
           (code (call-with-image-setup
                  (list form)
                  (lambda () (run-foreground-command (cons (first argv) args))))))
      (unless (zerop code)
        (uiop:quit (own-exit-code code))))))

(defparameter *lisp-commands* '("ros" "sbcl" "ccl" "ecl" "abcl")
  "Commands that `cl-repo <lisp> …` runs as `cl-repo run -- <lisp> …`.")

(defun lisp-command-p (name)
  (and (stringp name) (member name *lisp-commands* :test #'string-equal) t))

(defun split-lisp-command-args (args)
  "Split the arguments after `cl-repo <lisp>`. Leading --system NAME and
   --overlay NAME are cl-repo's; the rest goes to the lisp unchanged (its own
   -l, -q, --, --help, `ros run`). Here --overlay always takes a name, so a
   following word such as `run` is never mistaken for one.
   Returns (values lisp-args system overlay)."
  (let ((system nil) (overlay nil))
    (loop
      (let ((arg (first args)))
        (cond ((and (member arg '("--system" "--overlay") :test #'equal)
                    (rest args))
               (if (equal arg "--system")
                   (setf system (second args))
                   (setf overlay (second args)))
               (setf args (cddr args)))
              (t (return (values args system overlay))))))))

(defun expand-lisp-command (argv)
  "`cl-repo ros …` → `cl-repo run [--system S] [--overlay O] -- ros …`.
   Other ARGV is returned unchanged."
  (if (lisp-command-p (first argv))
      (multiple-value-bind (lisp-args system overlay)
          (split-lisp-command-args (rest argv))
        (append (list "run")
                (when system (list "--system" system))
                (when overlay (list "--overlay" overlay))
                (list "--" (first argv))
                lisp-args))
      argv))

(defun machine-overlay-key (directory)
  (multiple-value-bind (os arch impl) (detect-local-platform)
    (let ((stack (ignore-errors
                  (choose-overlay-plists (read-system-overlays directory)
                                         :os os :arch arch :implementation impl))))
      (or (let ((top (car (last stack))))
            (when top
              (let ((plat (getf top :platform)))
                (overlay-key :os (getf plat :os) :arch (getf plat :arch) :lisp (getf plat :lisp)))))
          (overlay-key :os os :arch arch)))))

(defun cmd-grovel (&key (directory (uiop:getcwd)) system overlay)
  "Sync and load the system so cffi-grovel runs. The grovel directory of the
   most specific matching overlay is created for the output. The load runs in
   this image with the client's systems pinned, so it never reloads one of
   them from the install tree; one the project needs newer is upgraded or
   reported first (ENSURE-PROJECT-REQUIREMENTS)."
  (cmd-sync :directory directory :system system :overlay overlay
            ;; grovel makes the output itself: no published copy first
            :own-overlay nil)
  (let* ((dir (uiop:ensure-directory-pathname directory))
         (name (or system (discover-project-system dir)))
         (key (machine-overlay-key dir))
         (out (merge-pathnames (format nil "grovel/~a/" key) dir)))
    (ensure-directories-exist (merge-pathnames ".keep" out))
    (when name
      (with-loaded-systems-pinned (:except (list dir))
        (ensure-project-requirements (list name))
        (asdf:load-system name)))
    out))
