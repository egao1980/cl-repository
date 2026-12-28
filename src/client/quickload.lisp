(defpackage :cl-repository-client/quickload
  (:use :cl)
  (:import-from :cl-oci/runtime #:*quiet* #:*dry-run* #:msg)
  (:import-from :cl-repository-client/registry-auth #:pull-registry)
  (:import-from :cl-repository-client/registry-entry
                #:*default-namespace* #:make-registry-entry
                #:registry-url #:registry-namespace #:registry-type)
  (:import-from :cl-oci-client/pull #:pull-manifest #:pull-blob #:*pull-cache*)
  (:import-from :cl-oci-client/http #:with-batch-connections)
  (:import-from :cl-oci-client/content-discovery #:list-referrers)
  (:import-from :cl-oci-client/conditions #:registry-error #:registry-transport-error)
  (:import-from :cl-oci/image-index #:image-index #:image-index-manifests)
  (:import-from :cl-oci/manifest #:manifest #:manifest-artifact-type #:manifest-config
                #:manifest-annotations)
  (:import-from :cl-oci/descriptor #:descriptor-digest #:descriptor-annotations)
  (:import-from :cl-oci/digest #:format-digest)
  (:import-from :cl-oci/media-types #:+cl-system-name-anchor-v1+ #:+cl-system-artifact-type+)
  (:import-from :cl-oci/annotations #:+ann-version+ #:+cl-alias-for+)
  (:import-from :cl-oci/serialization #:from-json)
  (:import-from :cl-oci/config #:cl-system-config)
  (:import-from :cl-repository-client/target-lisps #:dependency-feature-p
                #:*project-lisp* #:running-features #:project-package-p
                #:*target-lisps* #:target-features #:target-family #:client-lisp-family)
  (:import-from :cl-repository-client/installer #:install-system #:install-result
                #:install-result-path #:install-result-name #:install-result-version
                #:install-result-index-digest #:install-result-source-digest
                #:install-result-overlay-digest #:install-result-overlay-digests
                #:install-result-registry-url
                #:systems-root #:system-install-path #:installed-package
                #:client-tree-package #:provides-link-target #:install-truename
                #:call-with-layer-queue #:install-layer-jobs)
  (:import-from :cl-repository-client/constraint-builder
                #:build-install-plan #:find-missing-deps #:dependency-resolution-error
                #:list-tags/retry #:system-lookup-error #:report-lookup-failure-p
                #:fetch-available-versions #:fetch-versions-batch #:with-resolution-cache
                #:*resolution-cache* #:make-resolution-cache #:choosable-tags
                #:fetch-configs-batch #:own-image-p #:build-image-plan
                #:prefetch-resolution)
  (:import-from :cl-repository-client/version-utils #:select-preferred-version #:version<)
  (:import-from :cl-repository-client/dep-satisfy
                #:asdf-dep-spec #:system-direct-dep-specs #:system-satisfied-p #:note-minimum
                #:quicklisp-source-p #:asd-defsystem-form)
  (:import-from :cl-repository-client/asdf-integration #:configure-asdf-source-registry
                #:note-installed-system #:settle-source-registry #:mark-source-registry-stale
                #:registry-search)
  (:import-from :cl-repository-client/lockfile
                #:lockfile-entry #:add-lockfile-entry)
  (:import-from :cl-repository-client/protected-systems
                #:ensure-snapshot #:system-protected-p
                #:implementation-system-p
                #:*protected-system-prefixes*)
  (:import-from :cl-repository-client/config
                #:load-merged-config #:config-value)
  (:import-from :cl-repository-client/source-policy
                #:*source-policy* #:*source-rules* #:*default-source*
                #:apply-source-config #:with-policy-overrides
                #:source-for #:ql-allowed-p #:oci-allowed-p #:system-denied-p)
  (:import-from :cl-oci/system-names #:oci-package-name #:asdf-primary-system-name)
  (:import-from :babel #:octets-to-string)
  (:import-from :cl-oci-client/pin #:pinned-system-p)
  (:export #:*registries*
           #:record-lockfile-entry
           #:add-registry
           #:find-system-in-registry
           #:ensure-systems
           #:ensure-system-dependencies
           #:dependency-roots
           #:dependency-closure
           #:collect-missing-asdf-deps
           #:installed-satisfies-p
           #:*install-recorder*
           #:installed-system-version
           #:published-versions
           #:newest-published-version
           #:outdated-installs
           #:unsatisfied-dependencies
           #:unsatisfied-dependencies-systems
           #:unsatisfied-dependencies-reasons
           #:quicklisp-unavailable
           #:quicklisp-unavailable-systems
           #:load-system))
(in-package :cl-repository-client/quickload)

(defvar *registries* nil
  "Ordered list of OCI registries to search.
   Each entry is (URL &key namespace type).
   TYPE is :cl-repo (default) or :ocicl.
   Example:
     ((\"http://localhost:5050\" :namespace \"cl-systems\")
      (\"https://ghcr.io\" :namespace \"ocicl\" :type :ocicl))")

(defun add-registry (url &key namespace (priority :append) (type :cl-repo))
  "Add a registry to *registries*.
   NAMESPACE NIL means *DEFAULT-NAMESPACE*.
   PRIORITY is :prepend (search first) or :append (search last).
   TYPE is :cl-repo (default) or :ocicl for OCICL-format registries.
   Avoids duplicates by URL+namespace."
  (let ((entry (make-registry-entry url :namespace namespace :type type)))
    (unless (find-if (lambda (e)
                       (and (string= (registry-url e) url)
                            (string= (registry-namespace e) (registry-namespace entry))))
                     *registries*)
      (ecase priority
        (:prepend (push entry *registries*))
        (:append (setf *registries* (append *registries* (list entry)))))))
  *registries*)

;;; System presence checks

(defun installed-version-directories (name)
  "The version directories of NAME in the install tree, following a provides
   link. Behind a link systems/NAME -> OTHER/, only those that define NAME
   (an .asd named NAME at any depth): a link left from an OTHER that once
   carried NAME does not make NAME installed at OTHER's versions (#148)."
  (let ((dir (merge-pathnames (format nil "~a/" name) (systems-root))))
    (handler-case
        (let* ((real (truename dir))
               (subdirs (and real (uiop:subdirectories real))))
          (if (and subdirs (provides-link-target name))
              (remove-if-not
               (lambda (d)
                 (directory (merge-pathnames
                             (make-pathname :directory '(:relative :wild-inferiors)
                                            :name (string-downcase name) :type "asd")
                             d)))
               subdirs)
              subdirs))
      (error () nil))))

(defun system-already-installed-p (name)
  "Check if any version of NAME is installed locally, following symlinks."
  (and (installed-version-directories name) t))

(defun installed-system-version (name)
  "Return installed version string for NAME, or NIL."
  (let ((subdirs (installed-version-directories name)))
    (when subdirs
      ;; the newest, not the last in path order (0.9.0 after 0.10.0)
      (select-preferred-version
       (mapcar (lambda (d) (car (last (pathname-directory d)))) subdirs)))))

;;; Lockfile integration

(defun prefer-installed-version (name version)
  "Make the registry resolve NAME to its installed VERSION. The preference
   follows *LOCKED-VERSIONS*, read from cl-repo.lock when the project was
   registered; a version installed (or found new enough) since must replace
   the locked one, or the rescan keeps resolving the old copy. When that
   changes which of several installed versions is preferred, the registry
   is stale until the next full scan (MARK-SOURCE-REGISTRY-STALE)."
  (when (and name version)
    (let ((old (cdr (assoc name cl-repository-client/asdf-integration:*locked-versions*
                           :test #'string-equal)))
          (new (princ-to-string version)))
      (setf cl-repository-client/asdf-integration:*locked-versions*
            (acons name new
                   (remove name cl-repository-client/asdf-integration:*locked-versions*
                           :key #'car :test #'string-equal)))
      (when (and (not (equal old new))
                 (cdr (ignore-errors
                       (uiop:subdirectories
                        (merge-pathnames (format nil "~a/" name) (systems-root))))))
        (mark-source-registry-stale)))))

(defun add-install-to-lockfile (result)
  "Add the system of the INSTALL-RESULT RESULT to cl-repo.lock in the current
   directory: the default *INSTALL-RECORDER*."
  (add-lockfile-entry
   (make-instance 'lockfile-entry
                  :system (install-result-name result)
                  :version (install-result-version result)
                  :index-digest (or (install-result-index-digest result) "")
                  :source-digest (install-result-source-digest result)
                  :overlay-digest (install-result-overlay-digest result)
                  :overlay-digests (install-result-overlay-digests result)
                  :registry (or (install-result-registry-url result) ""))))

(defvar *install-recorder* 'add-install-to-lockfile
  "Function of the INSTALL-RESULT of each system ENSURE-SYSTEMS installs. The
   default adds it to cl-repo.lock in the current directory (`cl-repo load`,
   `cl-repo install`). CMD-SYNC binds it to collect the results: a sync writes
   the project's whole dependency closure to its lock, or nothing (--no-lock).")

(defun record-lockfile-entry (result &key (prefer t))
  "Note a system ENSURE-SYSTEMS installed: by default the registry prefers its version
   from now on, and *INSTALL-RECORDER* gets RESULT."
  (when (and (install-result-name result)
             (install-result-version result))
    ;; The registry prefers locked versions; the lock read when the
    ;; project was registered still named the old ones, so a version
    ;; installed now must replace them or the rescan keeps the old copy.
    (when prefer
      (prefer-installed-version (install-result-name result) (install-result-version result)))
    (handler-case (funcall *install-recorder* result)
      (error (e)
        (msg "~&; cl-repo: warning: could not update lockfile: ~a~%" e)))))

;;; Direct system install (for single system, bypasses SAT)

(defun tag-older-than-p (tag minimum)
  (handler-case (version< tag minimum)
    (error () nil)))

(defun latest-version-p (version)
  "True when VERSION asks for the newest release: :LATEST or the tag \"latest\"."
  (or (eq version :latest)
      (and (stringp version) (string-equal version "latest"))))

(defun find-system-in-registry (reg-url namespace system-name &key version minimum (type :cl-repo))
  "Find SYSTEM-NAME in a registry. Returns (values repo tag), or NIL when the
   registry answers that it has no such package or no matching tag.
   VERSION is an exact tag. MINIMUM selects the newest tag that is not older.
   For :ocicl registries, the repo is just the system name (no namespace nesting).
   A failed lookup (network, TLS, timeout, HTTP 5xx) signals: it is not an
   answer, and NIL here reads as \"not in the registry\" (#132)."
  (let* ((pkg (oci-package-name system-name))
         (repo (format nil "~a/~a" namespace pkg))
         (reg (pull-registry reg-url)))
    (cond
      ;; "latest" is no exact tag: for a package published at commit tags
      ;; (cl+ssl) it is the system-name anchor, which has no layers. Look it
      ;; up as no version does, which follows the anchor (#230, #269).
      ((and version (not (latest-version-p version))) (values repo version))
      (t
       (let ((tags (list-tags/retry reg repo)))
         (if tags
             (let* ((version-tags (choosable-tags reg repo tags))
                    (ok (if minimum
                            (remove-if (lambda (tag) (tag-older-than-p tag minimum)) version-tags)
                            version-tags)))
               (cond
                 (ok (values repo (select-preferred-version ok)))
                 (version-tags nil)
                 (t (values repo (first tags)))))
             (unless (eq type :ocicl)
               (find-via-anchor reg repo))))))))

(defun find-via-anchor (registry repo)
  "Try to find system via system-name anchor at :latest. NIL when the
   registry has none; a request that got no response propagates."
  (handler-case
      (let ((obj (pull-manifest registry repo "latest")))
        (when (and (typep obj 'manifest)
                   (string= (manifest-artifact-type obj) +cl-system-name-anchor-v1+))
          ;; It's a system-name anchor -- read alias-for
          (let* ((ann (manifest-annotations obj))
                 (alias-for (gethash +cl-alias-for+ ann))
                 (version (gethash +ann-version+ ann)))
            (when (and alias-for version)
              ;; The actual package is at the alias-for repo. Older packagers
              ;; wrote alias-for as a system name (http2/core, cl+ssl), which
              ;; is no repository name (#291).
              (let ((alias-repo (format nil "~a/~a"
                                        (subseq repo 0 (position #\/ repo :from-end t))
                                        (oci-package-name alias-for))))
                (values alias-repo version))))))
    (registry-transport-error (e) (error e))
    (error () nil)))

(defun minimum-of (system minimum)
  "The lowest acceptable version of the requested SYSTEM under MINIMUM:
   MINIMUM itself when it is a version, for every requested system, or
   SYSTEM's in an alist ((system . version) ...)."
  (if (listp minimum)
      (cdr (assoc system minimum :test #'string-equal))
      minimum))

(defun requested-minimum (package systems minimum)
  "The highest MINIMUM-OF the requested SYSTEMS that PACKAGE holds, or NIL."
  (let ((highest nil))
    (dolist (system systems highest)
      (when (string= package (asdf-primary-system-name system))
        (let ((asked (minimum-of system minimum)))
          (when (and asked (or (null highest) (version< highest asked)))
            (setf highest asked)))))))

(defun ensure-system-installed (name &key version minimum)
  "Install NAME from configured registries. Returns INSTALL-RESULT, or NIL
   when every registry answers that it has no NAME. A registry whose lookup
   or pull fails is logged and the next one tried; when none installs NAME
   and one failed, signals SYSTEM-LOOKUP-ERROR naming each failure (a
   transport error, after HTTP-EXCHANGE's retries), not \"not in the
   registry\" (#120, #132). An unreachable registry costs no wait and is
   logged once (REPORT-LOOKUP-FAILURE-P, #179). Restart CONTINUE treats NAME
   as absent."
  (let ((failures '()))
    (dolist (entry *registries*)
      (let ((url (registry-url entry))
            (ns (registry-namespace entry))
            (type (registry-type entry)))
        (handler-case
            (multiple-value-bind (repo tag)
                (find-system-in-registry url ns name :version version :minimum minimum :type type)
              (when (and repo tag)
                (msg "~&; cl-repo: found ~a:~a in ~a (~a)~%" name tag url type)
                (return-from ensure-system-installed
                  (install-system url repo tag :type type))))
          (error (e)
            (when (report-lookup-failure-p url e)
              (msg "~&; cl-repo: pulling ~a from ~a failed: ~a~%" name url e))
            (push (cons url e) failures)))))
    (when failures
      (restart-case (error 'system-lookup-error :name name :failures (nreverse failures))
        (continue ()
          :report (lambda (s) (format s "Treat ~a as not in any registry" name))
          nil)))))

(defun system-layer-jobs (name &key version minimum)
  "INSTALL-LAYER-JOBS of the image ENSURE-SYSTEM-INSTALLED installs for NAME:
   of the first registry that has it. NIL when no lookup answers; the
   install itself reports a failed one."
  (dolist (entry *registries*)
    (let ((url (registry-url entry))
          (type (registry-type entry)))
      (multiple-value-bind (repo tag)
          (ignore-errors
            (find-system-in-registry url (registry-namespace entry) name
                                     :version version :minimum minimum :type type))
        (when (and repo tag)
          (return (install-layer-jobs url repo tag :type type)))))))

;;; Missing deps accumulator (set by compute-install-plan, consumed by load-system)

(defvar *missing-deps-accumulator* nil
  "List of dep names not found in OCI registries during the last compute-install-plan.")

;;; Config loading

(defvar *config-loaded* nil
  "T after config has been loaded for the current session.")

(defun ensure-config-loaded (&optional explicit-config-path)
  "Load and apply cl-repo.conf (global + project) if not already done."
  (unless *config-loaded*
    (let ((config (load-merged-config explicit-config-path)))
      (when config
        (apply-source-config config)
        ;; Apply registries from config
        (let ((registries (config-value config :registries)))
          (dolist (reg-entry (reverse registries))
            (when (and (listp reg-entry) (stringp (first reg-entry)))
              (add-registry (registry-url reg-entry)
                            :namespace (registry-namespace reg-entry)
                            :type (registry-type reg-entry)
                            :priority :append))))
        ;; Apply protected system prefixes from config
        (let ((protect (config-value config :protect)))
          (dolist (p protect)
            (pushnew p *protected-system-prefixes*
                     :test #'string=)))))
    (setf *config-loaded* t)))

;;; Quicklisp fallback

(defun quicklisp-available-p ()
  "T if Quicklisp is loaded in the image."
  (not (null (find-package :ql))))

(define-condition quicklisp-unavailable (error)
  ((systems :initarg :systems :reader quicklisp-unavailable-systems))
  (:documentation
   "The source policy takes SYSTEMS from Quicklisp only (:ql), and this image
    has no Quicklisp. cl-repo does not load it: its libraries would mix with
    the client's own (#600).")
  (:report (lambda (c s)
             (format s "cl-repo: ~{~a~^, ~}: the source is :ql, and Quicklisp is not available in ~
                        this Lisp. Use the source :oci or :any, or call ql:quickload in a ~
                        Lisp that has Quicklisp (cl-repo ros -Q run)"
                     (quicklisp-unavailable-systems c)))))

(defun check-quicklisp-sources (names)
  "Signal QUICKLISP-UNAVAILABLE when some of NAMES come from Quicklisp only
   and this image has none."
  (unless (quicklisp-available-p)
    (let ((ql-only (remove-if-not (lambda (name)
                                    (and (ql-allowed-p name) (not (oci-allowed-p name))))
                                  names)))
      (when ql-only
        (error 'quicklisp-unavailable :systems (reverse ql-only))))))

(defun try-quicklisp-fallback (missing-deps)
  "Attempt to install MISSING-DEPS via Quicklisp. Returns list of successfully loaded names."
  (when (and missing-deps (quicklisp-available-p))
    (let ((loaded nil))
      (msg "~&; cl-repo: ~d deps not in OCI registries, trying Quicklisp fallback: ~{~a~^, ~}~%"
           (length missing-deps) missing-deps)
      (dolist (dep missing-deps)
        (if (ql-allowed-p dep)
            (handler-case
                (progn
                  (uiop:symbol-call :ql :quickload dep :silent t)
                  (push dep loaded)
                  (msg "~&; cl-repo: ql:quickload ~a OK~%" dep))
              (error (e)
                (msg "~&; cl-repo: ql:quickload ~a failed: ~a~%" dep e)))
            (msg "~&; cl-repo: skipping QL fallback for ~a (source policy: ~a)~%"
                 dep (source-for dep))))
      loaded)))

;;; Main entry points

(defun installed-new-enough-p (name version minimum)
  (let ((have (installed-system-version name)))
    (and have
         (if minimum
             (not (tag-older-than-p have minimum))
             (and version (string= have (princ-to-string version)))))))

(defun ensure-systems (systems &key silent version force minimum
                                 with sources deny allow default-source
                                 config-path (for-image :current))
  "Resolve and install SYSTEMS from OCI registries, then Quicklisp for leftovers.
   Does **not** ASDF-load — use for CI install before overlays are wired.
   Same keyword args as LOAD-SYSTEM (SOURCES/DENY/ALLOW/DEFAULT-SOURCE, WITH, …).
   MINIMUM is one version for every system, or ((system . version) ...) for
   some of them.

   Resolution order per system: configured registries (e.g. ghcr.io packages
   published from GitHub via cl-stack-systems) → QL fallback when policy allows.
   The registry is read for all SYSTEMS together, and the layers of the
   packages to install are pulled several at a time (CALL-WITH-LAYER-QUEUE).
   FOR-IMAGE :CURRENT uses this image. :FRESH requires a complete private OCI
   closure, reuses installed versions and returns the requested names and an
   ASDF source registry for a fresh image. It never loads the installed systems."
  (ecase for-image ((:current :fresh)))
  (ensure-config-loaded config-path)
  (with-policy-overrides (:sources sources :deny deny :allow allow :default-source default-source)
       (with-batch-connections ()
         (let* ((*quiet* (or *quiet* silent))
                ;; one registry cache for every resolution of this install
                (*resolution-cache* (or *resolution-cache* (make-resolution-cache)))
                (*pull-cache* (or *pull-cache* (make-hash-table :test 'equal)))
                (system-list (mapcar (lambda (s) (string-downcase (string s)))
                                     (if (listp systems) systems (list systems)))))
           (when (eq for-image :fresh)
             (return-from ensure-systems
               (values system-list (fresh-image-registry system-list version minimum with))))
           (ensure-snapshot)
           (let ((plan (compute-install-plan system-list :version version :force force
                                                         :with with :minimum minimum)))
             ;; before anything is installed
             (check-quicklisp-sources *missing-deps-accumulator*)
             (flet ((entry-request (entry)
                      ;; (values name version minimum force) ENTRY is installed
                      ;; with. MINIMUM is what SYSTEMS were asked for at. The
                      ;; rest of the plan is installed at the version resolved:
                      ;; an installed compression-protocol 0.3.0 is not "new
                      ;; enough" for a plan that upgrades it to 0.4.0 because
                      ;; it is above http-encoding-snappy's minimum 0.1.1 (#149).
                      (let* ((name (car entry))
                             (listed (member name system-list
                                             :key #'asdf-primary-system-name :test #'string=))
                             (minimum (and listed (requested-minimum name system-list minimum)))
                             (ver (if minimum nil (cdr entry))))
                        (values name (or ver version) minimum (and force listed t))))
                    (installed-p (name ver minimum force)
                      (and (not force)
                           (system-already-installed-p name)
                           (installed-new-enough-p name ver minimum))))
               ;; the layers of the plan are pulled several at a time (#579)
               (call-with-layer-queue
                (and (cdr plan)
                     (lambda ()
                       (loop for entry in plan
                             append (multiple-value-bind (name ver minimum force)
                                        (entry-request entry)
                                      (unless (or (system-denied-p name)
                                                  (installed-p name ver minimum force))
                                        (system-layer-jobs name :version ver :minimum minimum))))))
                (lambda ()
                  (dolist (entry plan)
                    (multiple-value-bind (name ver minimum force) (entry-request entry)
                      (when (and minimum (installed-p name nil minimum force))
                        ;; installed and new enough, but maybe not what the registry
                        ;; resolves (an older locked copy): prefer it
                        (prefer-installed-version name (installed-system-version name)))
                      (cond
                        ((system-denied-p name))
                        ((installed-p name ver minimum force)
                         ;; installed, maybe by another process since this image
                         ;; scanned the store: then only a full scan finds it
                         ;; A client copy is findable too, but it can be older
                         ;; than the version the other process just installed (#434).
                         (unless (installed-package (registry-search (asdf-primary-system-name name)))
                           (mark-source-registry-stale)))
                        (t
                         (let ((result (ensure-system-installed name :version ver :minimum minimum)))
                           (when result
                             ;; first: the preference it sets is part of the registry
                             (record-lockfile-entry result)
                             ;; its new directory alone, or the whole store when only
                             ;; that gives a full scan's answer (#299)
                             (note-installed-system result))))))))))
             ;; QL only after all OCI pulls — loading cffi/cl+ssl mid-flight breaks HTTPS.
             (when *missing-deps-accumulator*
               (try-quicklisp-fallback *missing-deps-accumulator*)
               (mark-source-registry-stale))
             ;; one full scan for the batch, when the registry is not yet what
             ;; a full scan gives (#299)
             (settle-source-registry)
             system-list)))))

(defun asdf-dep-name (dep)
  "Normalize an ASDF :depends-on entry to a downcased system name, or NIL if skipped."
  (cond
    ((stringp dep) (string-downcase dep))
    ((and (symbolp dep) (not (keywordp dep)))
     (string-downcase (symbol-name dep)))
    ((and (consp dep) (eq (first dep) :version) (>= (length dep) 2))
     (asdf-dep-name (second dep)))
    ((and (consp dep) (eq (first dep) :feature) (>= (length dep) 3))
     (when (dependency-feature-p (second dep))
       (asdf-dep-name (third dep))))
    ((and (consp dep) (eq (first dep) :require))
     nil)
    (t nil)))

(defun system-direct-deps (system)
  "Direct ASDF dependency names for SYSTEM (string or asdf:system)."
  (let ((sys (if (typep system 'asdf:system)
                 system
                 (asdf:find-system system nil))))
    (when sys
      (remove nil (mapcar #'asdf-dep-name (asdf:system-depends-on sys))))))

(defun extra-with-install-names (with)
  "Names that :with must install. Always returned — a findable QL dummy does not count."
  (delete-duplicates
   (mapcar (lambda (s)
             (string-downcase (string (if (consp s) (first s) s))))
           (uiop:ensure-list with))
   :test #'string=))

(defun installed-satisfies-p (name minimum)
  "True when a version of NAME installed under SYSTEMS-ROOT is at least MINIMUM."
  (let ((dir (merge-pathnames (format nil "~a/" name) (systems-root))))
    (some (lambda (d)
            (let ((v (car (last (pathname-directory d)))))
              (and (stringp v) (not (version< v (princ-to-string minimum))))))
          (ignore-errors (uiop:subdirectories dir)))))

(defun registry-copy-at-least-p (name minimum)
  "True when the copy of NAME the source registry gives a fresh image is at
   MINIMUM or later, or is the loaded one, or has no literal :version. A
   cl-repo.lock entry below MINIMUM keeps an older installed copy first; then
   the newest installed version replaces it in the preferences
   (PREFER-INSTALLED-VERSION) and the registry is scanned again, so the fresh
   image and the lock written next get that one (#196)."
  (flet ((at-least-p ()
           (let* ((sys (asdf:registered-system name))
                  (have (and sys (cl-repository-client/dep-satisfy:registry-copy-version name sys))))
             (or (null have) (not (version< have (princ-to-string minimum)))))))
    (or (at-least-p)
        (let ((package (asdf:primary-system-name name)))
          (prefer-installed-version package (installed-system-version package))
          (configure-asdf-source-registry)
          (at-least-p)))))

(defun loaded-copy-satisfied-p (name minimum)
  "NAME is loaded in this image (the client runs it: event-protocol under the
   async backend) at a version below MINIMUM, but a new enough one is installed.
   FIND-SYSTEM answers with the loaded copy, so without this the walk asked for
   it again after installing it and failed (not in the registry). The project
   is built in a fresh image, which must find the installed one: a lock entry
   below MINIMUM gives way to it (REGISTRY-COPY-AT-LEAST-P, #196)."
  (and minimum
       (asdf:component-loaded-p name)
       (installed-satisfies-p name minimum)
       (registry-copy-at-least-p name minimum)))

(defun published-versions (package)
  "The version tags the registries publish of PACKAGE, cached for the
   operation. SYSTEM-LOOKUP-ERROR when no registry could be asked."
  (with-resolution-cache ()
    (fetch-available-versions package *registries*)))

(defun newest-published-version (package &optional minimum)
  "The newest version of PACKAGE the registries publish that is not below
   MINIMUM, or NIL."
  (select-preferred-version
   (remove-if (lambda (v) (and minimum (tag-older-than-p v minimum)))
              (published-versions package))))

(defun published-only-below-p (package minimum)
  "True when the registries publish PACKAGE, but no version at MINIMUM or
   later. A lookup that fails is no answer: NIL."
  (let ((versions (handler-case (published-versions package)
                    (system-lookup-error () nil))))
    (and versions
         (every (lambda (v) (tag-older-than-p v minimum)) versions))))

(defun outdated-installs (names &key keep)
  "(package . newest) for each package a fresh image under the current source
   registry loads one of NAMES from, out of the install tree or the client's
   own tree (CL_REPOSITORY_DEST, CLIENT-TREE-PACKAGE: alexandria,
   http-protocol, ...), at a version older than the newest one the registries
   publish. Without a lock entry a sync resolves to the newest published
   version, not the newest installed one or the one the client happens to
   carry (#167), so two machines agree on one .asd. The newest version goes
   into the install tree, which the project registry searches first, and so
   into the lock. Left out: the packages cl-repo.lock or this sync's installs
   hold (*LOCKED-VERSIONS*) and those named in KEEP (qlfile entries, installed
   at the reference they give). The version lists come in one batch. When no
   registry can be asked (SYSTEM-LOOKUP-ERROR), the installed versions stay.
   A name found in another package's install tree through a provides link
   (systems/avro-protocol -> schema-protocol-avro/, from an alias mount
   installed before #287) whose own package publishes its own image as its
   newest release is that package at its newest (#333): a fresh store
   resolves the name so."
  (let ((found '())
        (foreign '()))
    (flet ((held-p (package)
             (or (assoc package cl-repository-client/asdf-integration:*locked-versions*
                        :test #'string-equal)
                 (member package keep :test #'string-equal))))
      (dolist (name names)
        (unless (implementation-system-p name)
          (let ((file (cl-repository-client/asdf-integration:registry-search name)))
            (multiple-value-bind (package version where)
                (multiple-value-bind (package version) (installed-package file)
                  (if package
                      (values package version "installed")
                      (multiple-value-bind (package version) (client-tree-package file)
                        (values package version "in the client's tree"))))
              (let ((own (and package (equal where "installed")
                              (oci-package-name (asdf-primary-system-name name)))))
                ;; only behind a provides link systems/OWN -> PACKAGE/, and
                ;; not when the lock holds PACKAGE: a pinned tree that ships
                ;; OWN's .asd stays as locked (#295)
                (when (and own (string/= own package) (not (held-p own))
                           (not (held-p package))
                           (provides-link-target own)
                           (not (assoc own foreign :test #'string=)))
                  (push (list own package version) foreign)))
              (when (and package
                         ;; latest: a package with no :version (cl+ssl, cl-utilities) installed
                         ;; by an older client. Its tags are commits, which no minimum orders,
                         ;; and its copy has no :version to compare: resolving it "again" at
                         ;; the newest commit could never be met (0.27.49). It stays; the lock
                         ;; records the digest the anchor names (REMOTE-DIGEST, #216).
                         (not (string-equal version "latest"))
                         (not (held-p package)))
                ;; FOURTH: the names that reached PACKAGE's tree
                (let ((entry (assoc package found :test #'string=)))
                  (if entry
                      (push name (fourth entry))
                      (push (list package version where (list name)) found)))))))))
    (when (or found foreign)
      (setf found (nreverse found)
            foreign (nreverse foreign))
      (with-resolution-cache ()
        (let ((outdated '()))
          (handler-case
              (progn
                (fetch-versions-batch (append (mapcar #'first found) (mapcar #'first foreign))
                                      *registries*)
                (let ((newest (loop for (own) in foreign
                                    for v = (newest-published-version own)
                                    when v collect (cons own v))))
                  (fetch-configs-batch newest *registries*)
                  (loop for (own nil version) in foreign
                        for v = (cdr (assoc own newest :test #'string=))
                        when (and v (own-image-p own v *registries*))
                          do (msg "~&; cl-repo: installed ~a ~a is another package's image; ~
                                   resolving it again~%" own version)
                             (push (cons own v) outdated)))
                (loop for (package version where names) in found
                      for newest = (newest-published-version package)
                      when (and newest (version< version newest)
                                (not (assoc package outdated :test #'string=))
                                ;; reached only through names that resolve to
                                ;; packages of their own now: the closure does
                                ;; not need this carrier (#329)
                                (notevery (lambda (name)
                                            (assoc (oci-package-name (asdf-primary-system-name name))
                                                   outdated :test #'string=))
                                          names))
                        do (msg "~&; cl-repo: ~a ~a is ~a and ~a is published; ~
                                 resolving the newest~%" package version where newest)
                           (push (cons package newest) outdated)))
            (system-lookup-error (e)
              (msg "~&; cl-repo: keeping installed versions: ~a~%" e)))
          (nreverse outdated))))))

(defun still-missing-reason (target minimum)
  "Why TARGET (at MINIMUM or later, when given) is still missing after the
   walk installed it, a phrase. A system whose package is installed but whose
   .asd is not in the version directory was not produced by the install (a
   provides link sent it elsewhere, #124). With nothing installed, it is not
   in the registry, unless the registry has it below MINIMUM: then that is
   what it says, with the published versions (#165). An install that meets
   MINIMUM, or defines TARGET, while the check still fails names the copy
   ASDF resolves instead (RESOLVED-COPY): \"0.4.0 is installed but below the
   required 0.4.0\" reported the install and hid that copy (#180)."
  (let* ((primary (asdf:primary-system-name target))
         (version (installed-system-version primary))
         (dir (when version
                (ignore-errors
                  (truename (merge-pathnames (format nil "~a/~a/" primary version)
                                             (systems-root))))))
         ;; a secondary's own :version (its primary's when it has none)
         (own (and dir minimum (string/= primary target)
                   (ignore-errors
                    (cl-repository-client/dep-satisfy:asd-form-version
                     (merge-pathnames (format nil "~a.asd" primary) dir) target)))))
    (flet ((resolved-elsewhere (what)
             (multiple-value-bind (file resolved) (cl-repository-client/dep-satisfy:resolved-copy target)
               (if (and file (not (uiop:subpathp (uiop:truename* file) dir)))
                   (format nil "system ~a ~a is installed (~a) and ~a, but ASDF resolves ~a to ~a~@[ (~a)~]"
                           primary version (uiop:native-namestring dir) what
                           primary (uiop:native-namestring file) resolved)
                   (format nil "system ~a ~a is installed (~a) and ~a, but ASDF does not find ~a"
                           primary version (uiop:native-namestring dir) what target)))))
      (cond
        ((and (null dir) minimum)
         (let ((published (handler-case (sort (copy-list (published-versions primary)) #'version<)
                            (system-lookup-error (e) e))))
           (cond
             ((typep published 'condition)
              (format nil "system ~a ~a or later is not installed, and the registry could not ~
                           be asked for its versions (~a)" target minimum published))
             (published
              (format nil "~a ~a or later is required; the registry has ~a (published versions: ~{~a~^, ~})"
                      target minimum (car (last published)) published))
             (t (format nil "system ~a is not in the registry" target)))))
        ((null dir)
         (format nil "system ~a is not in the registry" target))
        ((not (probe-file (merge-pathnames (format nil "~a.asd" primary) dir)))
         (format nil "the install of ~a ~a did not produce ~a.asd (in ~a)"
                 primary version primary (uiop:native-namestring dir)))
        ((and minimum (tag-older-than-p version minimum))
         ;; what the registry has, as with nothing installed (#165, #362)
         (let ((published (handler-case (sort (copy-list (published-versions primary)) #'version<)
                            (system-lookup-error () nil))))
           (format nil "system ~a ~a is installed (~a) but below the required ~a~
                        ~@[; the registry has ~a~]~@[ (published versions: ~{~a~^, ~})~]"
                   target version (uiop:native-namestring dir) minimum
                   (car (last published)) published)))
        ;; a secondary system with a :version of its own below MINIMUM:
        ;; the package version meets it, the system does not (#308)
        ((and own (tag-older-than-p own minimum))
         (format nil "system ~a is ~a in ~a ~a (~a), below the required ~a"
                 target own primary version (uiop:native-namestring dir) minimum))
        (minimum
         (resolved-elsewhere (format nil "meets the required ~a for ~a" minimum target)))
        (t
         (resolved-elsewhere (format nil "is where ~a should come from" target)))))))

(define-condition unsatisfied-dependencies (error)
  ((systems :initarg :systems :reader unsatisfied-dependencies-systems
            :documentation "((name . minimum) ...), MINIMUM NIL when any version does.")
   (reasons :initarg :reasons :reader unsatisfied-dependencies-reasons
            :documentation "Why each system is missing, one phrase per system, in order."))
  (:documentation
   "A dependency walk installed what it could, and SYSTEMS are still not
    satisfied: not in the registry, published only below a :version minimum,
    or installed without the .asd that defines them (STILL-MISSING-REASON).")
  (:report (lambda (c s)
             (format s "cl-repo: ~{~a~^; ~}" (unsatisfied-dependencies-reasons c)))))

(defun make-unsatisfied-dependencies (targets minimums)
  "The UNSATISFIED-DEPENDENCIES condition for TARGETS, still missing, with
   their MINIMUMS ((name . minimum) ...)."
  (let ((systems (mapcar (lambda (target)
                           (cons target (cdr (assoc target minimums :test #'string=))))
                         targets)))
    (make-condition 'unsatisfied-dependencies
                    :systems systems
                    :reasons (loop for (target . minimum) in systems
                                   collect (still-missing-reason target minimum)))))

(defun still-missing-message (targets &optional minimums)
  "The message of the UNSATISFIED-DEPENDENCIES condition for TARGETS and
   MINIMUMS."
  (princ-to-string (make-unsatisfied-dependencies targets minimums)))

(defun satisfied-or-definer (name minimum)
  "SYSTEM-SATISFIED-P for NAME, except when reading NAME's .asd stops on a
   system ASDF needs while defining it (:defsystem-depends-on). Then the second
   value is that system's name, which must be installed before NAME can be read."
  (block check
    (handler-bind ((asdf:missing-dependency
                     (lambda (c)
                       ;; required-by NIL = signalled while parsing the defsystem form.
                       (when (and (asdf/find-component:missing-requires c)
                                  (null (asdf/find-component:missing-required-by c)))
                         (return-from check
                           (values nil (string-downcase
                                        (string (asdf/find-component:missing-requires c)))))))))
      (values (or (system-satisfied-p name minimum)
                  (loaded-copy-satisfied-p name minimum))
              nil))))

(defun installed-asd-file (name &optional directory)
  "The .asd defining NAME in DIRECTORY or the newest installed copy of its primary system,
   or NIL."
  (let* ((primary (asdf:primary-system-name (string-downcase (string name))))
         (dir (or directory
                  (let ((version (installed-system-version primary)))
                    (when version
                      (merge-pathnames (format nil "~a/~a/" primary version) (systems-root))))))
         (file (format nil "~a.asd" primary)))
    (when dir
      (or (probe-file (merge-pathnames file dir))
          (ignore-errors
            (block found
              (uiop:collect-sub*directories
               dir (constantly t) (constantly t)
               (lambda (sub)
                 (let ((asd (probe-file (merge-pathnames file sub))))
                   (when asd (return-from found asd)))))
              nil))))))

(defun image-requirements (names version minimum with)
  "Requested systems to solve together. Keep every constraint on a shared root."
  (let ((requirements nil))
    (flet ((request (name version minimum)
             (let ((primary (asdf-primary-system-name name)))
               (unless (or (implementation-system-p name) (implementation-system-p primary))
                 (push (list name (unless (latest-version-p version) version) minimum)
                       requirements)))))
      (dolist (name names)
        (request name version (minimum-of name minimum)))
      (dolist (extra with)
        (if (consp extra)
            (request (string-downcase (string (first extra))) (getf (rest extra) :version) nil)
            (request (string-downcase (string extra)) nil nil))))
    (nreverse requirements)))

(defun image-install-directory (name version registries)
  "Return the real version directory containing NAME's definition.
   A copy in the launcher's registry cannot satisfy this check."
  (let* ((path (system-install-path name version))
         (result (unless (uiop:directory-exists-p path)
                   (let ((*registries* registries))
                     (ensure-system-installed name :version version))))
         (dir (install-truename (if result (install-result-path result) path))))
    (unless (and dir
                 (equal version (nth-value 1 (installed-package dir)))
                 (let ((asd (installed-asd-file name dir)))
                   (and asd (uiop:subpathp (install-truename asd) dir))))
      (error 'dependency-resolution-error
             :message (format nil "No private installation of ~a ~a under ~a"
                              name version (systems-root))))
    (when result
      (record-lockfile-entry result :prefer nil))
    (namestring dir)))

(defun fresh-image-registry (names version minimum with)
  "Resolve every requirement, including those of already installed packages."
  (let* ((roots (image-requirements names version minimum with))
         (selection (build-image-plan roots *registries*))
         (directories nil))
    ;; the layers of what is missing are pulled several at a time (#645)
    (call-with-layer-queue
     (lambda ()
       (loop for (name tag registries) in selection
             unless (uiop:directory-exists-p (system-install-path name tag))
               append (let ((*registries* registries)) (system-layer-jobs name :version tag))))
     (lambda ()
       (loop for (name tag registries) in selection
             do (pushnew (image-install-directory name tag registries) directories :test #'string=))))
    (append (list :source-registry)
            (loop for dir in (sort directories #'string<) collect (list :tree dir))
            (list :ignore-inherited-configuration))))

(defun literal-dep-specs (file name)
  "(name . minimum) specs of system NAME's literal :DEPENDS-ON and
   :DEFSYSTEM-DEPENDS-ON in FILE, read without evaluating anything. Second
   value NIL when no DEFSYSTEM form for NAME could be read, or its
   :DEPENDS-ON is not a literal list."
  (let* ((form (asd-defsystem-form file name))
         (options (and form (cddr form))))
    (if (and form
             (listp (getf options :depends-on))
             (listp (getf options :defsystem-depends-on)))
        (values (loop for dep in (append (getf options :defsystem-depends-on)
                                         (getf options :depends-on))
                      for (dep-name minimum) = (multiple-value-list (asdf-dep-spec dep))
                      when dep-name collect (cons dep-name minimum))
                t)
        (values nil nil))))

(defun asd-literal-dep-specs (file name)
  "Read #+ and #- with the same target that evaluates a nested :feature gate."
  (unless *target-lisps*
    (return-from asd-literal-dep-specs (literal-dep-specs file name)))
  (let ((specs nil) (found nil))
    (dolist (target *target-lisps* (values (nreverse specs) found))
      (let ((*features* (target-features target))
            (*target-lisps* (list target)))
        (multiple-value-bind (deps present) (literal-dep-specs file name)
          (when present
            (setf found t)
            (dolist (dep deps) (pushnew dep specs :test #'equal))))))))

(defun inferred-system-p (name)
  "True when NAME is a file of a package-inferred system: rove/main."
  (let ((primary (asdf:primary-system-name name)))
    (and (string/= name primary)
         (typep (asdf:find-system primary nil) 'asdf:package-inferred-system))))

(defun host-dep-specs (system)
  "SYSTEM-DIRECT-DEP-SPECS. In a hosted client (#630) as the project's Lisp
   infers them: ASDF takes the dependencies of a package-inferred system from
   the DEFPACKAGE of its file, read with the *FEATURES* of this process, less
   the packages of this Lisp. Finding the system again with the other features
   infers them anew. The .asd itself is read before, by the hosting Lisp."
  (let ((name (if (typep system 'asdf:system) (asdf:component-name system) (string-downcase system))))
    (if (and *project-lisp* (inferred-system-p name))
        (remove-if #'project-package-p
                   (let ((*features* (running-features)))
                     (system-direct-dep-specs (asdf:find-system name nil)))
                   :key #'car)
        (system-direct-dep-specs system))))

(defun walk-dep-specs (system)
  "ASDF already read SYSTEM on this Lisp. For other targets replace only
   the literal dependencies, keeping inferred and computed dependencies."
  (let ((deps (host-dep-specs system)))
    (unless (some (lambda (target) (string/= (target-family target) (client-lisp-family)))
                  *target-lisps*)
      (return-from walk-dep-specs deps))
    (let* ((sys (if (typep system 'asdf:system) system (asdf:find-system system nil)))
           (file (and sys (asdf:system-source-file sys)))
           (name (and sys (asdf:component-name sys))))
      (when (and file (probe-file file))
        (multiple-value-bind (wanted found) (asd-literal-dep-specs file name)
          (when found
            (let ((host (literal-dep-specs file name)))
              (return-from walk-dep-specs
                (append wanted (remove-if (lambda (dep) (member dep host :test #'equal)) deps)))))))
      deps)))

(defun shadowed-installed-dep-specs (name)
  "When this image runs NAME and the project's fresh image gets another copy,
   the dep specs of that copy: the project is tested in a fresh image, which
   loads it, so its dependencies must be installed too (#129). ASDF answers
   for NAME with the loaded copy, whose :depends-on are older.
   The copy is the one the source registry gives NAME's pinned primary
   (SHADOWED-REGISTRY-ASD), a secondary system included (#180); outside a
   pin scope, the newest installed copy when it is newer than the loaded one.
   Second value NIL when the loaded copy is what the project gets."
  (let* ((n (string-downcase (string name)))
         (shadowing (cl-repository-client/dep-satisfy:shadowed-registry-asd n)))
    (multiple-value-bind (specs found) (and shadowing (asd-literal-dep-specs shadowing n))
      (when found
        (return-from shadowed-installed-dep-specs (values specs t))))
    (let* ((sys (and (asdf:component-loaded-p n) (asdf:registered-system n)))
           (loaded (and sys (ignore-errors (asdf:component-version sys))))
           (have (and loaded (installed-system-version (asdf:primary-system-name n))))
           (file (and have
                      (version< (princ-to-string loaded) (princ-to-string have))
                      (installed-asd-file n))))
      (if file
          (asd-literal-dep-specs file n)
          (values nil nil)))))

(defun collect-missing-asdf-deps (local-roots &optional extras)
  "Walk ASDF :depends-on from LOCAL-ROOTS. Return names that are not satisfied.
   A system is unsatisfied when it is missing, older than its :version minimum,
   or found under a Quicklisp tree. Second value is an alist of (name . minimum).
   Third value: every name the walk reached, LOCAL-ROOTS and EXTRAS included
   (the dependency closure, once nothing is missing).
   Does not return LOCAL-ROOTS themselves.
   Every (:version name min) in the closure counts, not only the first one
   met: a name seen again with a higher minimum (the test system or a :with
   extra asks for more than the main system) is checked again against it."
  (let ((seen (make-hash-table :test #'equal))
        (mins (make-hash-table :test #'equal))
        (local (mapcar (lambda (s) (string-downcase (string s))) local-roots))
        (missing '()))
    (labels ((local-p (n) (member n local :test #'string=))
             (stronger-p (minimum checked)
               (and minimum
                    (or (null checked)
                        (tag-older-than-p (princ-to-string checked)
                                          (princ-to-string minimum)))))
             (walk-specs (sys)
               (dolist (spec (multiple-value-bind (specs newer-p)
                                 (if (typep sys 'asdf:system)
                                     (values nil nil)
                                     (shadowed-installed-dep-specs sys))
                               (if newer-p specs (walk-dep-specs sys))))
                 (walk (car spec) (cdr spec))))
             (walk (name minimum)
               (let* ((n (string-downcase (string name)))
                      (visit (gethash n seen)))
                 (note-minimum mins n minimum)
                 ;; VISIT is (minimum-checked). Its deps were walked on the
                 ;; first visit; a stronger minimum only re-checks N itself.
                 (when (and visit (not (local-p n))
                            (not (member n missing :test #'string=))
                            (stronger-p minimum (car visit)))
                   (setf (car visit) minimum)
                   (unless (satisfied-or-definer n minimum)
                     (pushnew n missing :test #'string=)))
                 (unless visit
                   (setf (gethash n seen) (list minimum))
                   (cond
                     ((local-p n)
                      (let ((sys (asdf:find-system n nil)))
                        ;; A qlfile entry is a walk root too. Its definition
                        ;; can differ from the one pinned in the client (#464).
                        (when sys
                          (walk-specs (if (pinned-system-p (asdf:primary-system-name n))
                                          n sys)))))
                     (t
                      (multiple-value-bind (satisfied definer) (satisfied-or-definer n minimum)
                        (cond (definer
                                  ;; N's .asd needs DEFINER to be read at all (a
                                  ;; :defsystem-depends-on published metadata omits).
                                  ;; Install it; the next pass reads N again.
                                  (pushnew definer missing :test #'string=))
                              (satisfied (walk-specs n))
                              (t (pushnew n missing :test #'string=))))))))))
      (dolist (r local) (walk r nil))
      (dolist (e (extra-with-install-names extras))
        (walk e nil))
      (values (nreverse missing)
              (loop for k being the hash-key of mins
                    when (gethash k mins)
                      collect (cons k (gethash k mins)))
              (loop for k being the hash-key of seen collect k)))))

(defun in-order-to-system-name (spec)
  "The system name an :in-order-to dependency SPEC names: a string or symbol,
   or (:version NAME ...). NIL for other forms (:feature, components)."
  (cond ((or (stringp spec) (and spec (symbolp spec)))
         (string-downcase (asdf:coerce-name spec)))
        ((and (consp spec) (eq (car spec) :version) (cadr spec))
         (in-order-to-system-name (cadr spec)))))

(defun test-op-delegates (system-name)
  "Systems SYSTEM-NAME's TEST-OP needs through :in-order-to, transitively
   among findable systems: the ones it runs (test-op \"http2/test\") and the
   ones it loads ((test-op (load-op \"foo/tests\" \"foo/async/tests\")),
   #398). The test systems need not be called <name>/tests. Only a delegated
   TEST-OP is followed further: a loaded system's own :depends-on is the
   walk's."
  (let* ((start (string-downcase system-name))
         (seen '())
         (expanded (list start))
         (queue (list start)))
    (loop while queue
          do (let ((sys (asdf:find-system (pop queue) nil)))
               (when sys
                 (loop for (op . deps) in (asdf/component:component-in-order-to sys)
                       when (string= (symbol-name op) "TEST-OP")
                         do (loop for (dep-op . comps) in deps
                                  for test-p = (string= (symbol-name dep-op) "TEST-OP")
                                  do (dolist (c comps)
                                       (let ((n (in-order-to-system-name c)))
                                         (when (and n (string/= n start))
                                           (pushnew n seen :test #'string=)
                                           (when (and test-p
                                                      (not (member n expanded :test #'string=)))
                                             (push n expanded)
                                             (setf queue (append queue (list n))))))))))))
    (nreverse seen)))

(defun asd-directory (name)
  "The directory of the .asd ASDF finds NAME in, or NIL."
  (let* ((system (ignore-errors (asdf:find-system name nil)))
         (file (and system (asdf:system-source-file system))))
    (and file (uiop:pathname-directory-pathname (or (probe-file file) file)))))

(defun checkout-system-p (name system-name)
  "True when ASDF finds NAME in the directory SYSTEM-NAME's .asd is in: the
   checkout defines it (another top-level .asd), so it is a local root."
  (let ((here (asd-directory system-name))
        (there (asd-directory name)))
    (and here there (uiop:pathname-equal here there))))

(defun dependency-roots (system-name &key (also-tests t) with)
  "Where ENSURE-SYSTEM-DEPENDENCIES walks from for the local SYSTEM-NAME:
   (values local-roots extras unfindable). LOCAL-ROOTS: SYSTEM-NAME, with
   ALSO-TESTS its test system (SYSTEM-NAME/tests, or ALSO-TESTS when a name)
   and the systems its TEST-OP delegates to, the secondary systems of
   SYSTEM-NAME among WITH, and the WITH names the checkout defines
   (CHECKOUT-SYSTEM-P, #330). EXTRAS: the other WITH names. UNFINDABLE: the
   secondary systems among WITH that ASDF does not find."
  (let ((name (string-downcase (string system-name)))
        (local-roots '())
        (extras '())
        (unfindable '()))
    (push name local-roots)
    (dolist (e (extra-with-install-names with))
      (cond ((string= (asdf:primary-system-name e) name)
             (if (asdf:find-system e nil)
                 (pushnew e local-roots :test #'string=)
                 (push e unfindable)))
            ((checkout-system-p e name)
             (pushnew e local-roots :test #'string=))
            (t (push e extras))))
    (when also-tests
      (let ((ts (if (stringp also-tests)
                    (string-downcase also-tests)
                    (format nil "~a/tests" name))))
        (when (asdf:find-system ts nil)
          (push ts local-roots))
        (dolist (d (test-op-delegates name))
          (when (and (asdf:find-system d nil)
                     (not (member d local-roots :test #'string=)))
            (push d local-roots)))))
    (values local-roots (nreverse extras) (nreverse unfindable))))

(defun dependency-closure (system-name &key (also-tests t) with)
  "The walk of ENSURE-SYSTEM-DEPENDENCIES from the same roots, installing
   nothing: (values closure missing minimums). CLOSURE is every system name
   reached, the local roots included; MISSING the names not satisfied (absent,
   older than a minimum, or from a Quicklisp tree); MINIMUMS an alist name →
   the highest :version floor met."
  (let ((name (string-downcase (string system-name))))
    (if (asdf:find-system name nil)
        (multiple-value-bind (local-roots extras)
            (dependency-roots name :also-tests also-tests :with with)
          (multiple-value-bind (missing minimums closure)
              (collect-missing-asdf-deps local-roots extras)
            (values closure missing minimums)))
        (values nil (list name) nil))))

(defun ensure-system-dependencies (system-name &key (also-tests t) with silent version force
                                                    sources deny allow default-source
                                                    config-path newest keep)
  "Install dependency closure for a local SYSTEM-NAME already visible to ASDF.

   Walks ASDF :depends-on (transitively while systems are findable). Missing names
   go through ENSURE-SYSTEMS (OCI registries → QL fallback). Re-walks after each
   install so package-inferred children (rove/core/assertion → dissect) are seen.
   Does not install or ASDF-load SYSTEM-NAME itself.

   ALSO-TESTS (default T): also walk SYSTEM-NAME/tests when that system exists,
   and the systems its TEST-OP delegates to (TEST-OP-DELEGATES).
   WITH: extra CI-only systems not in the .asd (e.g. event-backend-libuv, cl-stack-ssl).
   Always installed from OCI even when ASDF already finds a QL dummy of the same name.
   Secondary systems of SYSTEM-NAME itself (\"foo/capability\" for \"foo\") are local
   roots: their deps are walked, but they are never installed — otherwise an older
   published FOO would be pulled next to the checkout and could shadow it.
   The roots are DEPENDENCY-ROOTS; DEPENDENCY-CLOSURE walks them without installing.
   NEWEST (a sync): a package the lock does not hold, found in the install
   tree or in the client's own tree, is resolved again when the registries
   publish a newer version (OUTDATED-INSTALLS, #167);
   KEEP names packages left at their installed version.
   What stays missing signals UNSATISFIED-DEPENDENCIES."
  (with-batch-connections ()
    (let* ((name (string-downcase (string system-name)))
           ;; one registry cache for every target of the walk: they share
           ;; most of their transitive dependencies
           (*resolution-cache* (or *resolution-cache* (make-resolution-cache)))
           (*pull-cache* (or *pull-cache* (make-hash-table :test 'equal)))
           (sys (or (asdf:find-system name nil)
                    (error "cl-repo: system ~a is not findable. The .asd must be the project file."
                           name)))
           (roots (multiple-value-list (dependency-roots name :also-tests also-tests :with with)))
           (local-roots (first roots))
           (extras (second roots)))
      (declare (ignore sys))
      (dolist (e (third roots))
        (msg "~&; cl-repo: :with ~a is a secondary of ~a but not findable; skipping~%" e name))
      ;; :with pins (mgl-pax / dref / autoload) must overlay QL dummies before the
      ;; missing-deps walk, or collect-missing treats extras as already present.
      (when extras
        (msg "~&; cl-repo: ensure extra-with → ~{~a~^, ~}~%" extras)
        (ensure-systems extras
                        :silent silent :version version :force t
                        :sources sources :deny deny :allow allow
                        :default-source default-source
                        :config-path config-path)
        ;; Clearing drops a Quicklisp dummy so the OCI copy is found. A system
        ;; this image already runs (cl-stack-ssl) stays: clearing it would load
        ;; it, and its native library, a second time.
        (dolist (e extras)
          (unless (pinned-system-p e)
            (ignore-errors (asdf:clear-system e)))))
      ;; One pass only sees the SUT asd. After installing a package-inferred
      ;; system (rove → rove/core/assertion → dissect), re-walk until fixpoint.
      (let ((prev nil)
            (rescanned nil))
        (loop
          (multiple-value-bind (targets minimums closure)
              (collect-missing-asdf-deps local-roots extras)
            (when newest
              ;; an outdated install is resolved again at the newest version,
              ;; as a target with that version as its minimum
              (loop for (package . newer) in (outdated-installs
                                              (set-difference closure (append targets local-roots)
                                                              :test #'string=)
                                              :keep keep)
                    unless (member package targets :test #'string=)
                      do (setf targets (append targets (list package)))
                         (push (cons package newer) minimums)))
            (cond
              ((null targets) (return))
              ((equal (sort (copy-list targets) #'string<)
                      (sort (copy-list prev) #'string<))
               (unless (and (not rescanned)
                            (some (lambda (target)
                                    (system-already-installed-p (asdf-primary-system-name target)))
                                  targets))
                 (error (make-unsatisfied-dependencies targets minimums)))
               ;; In the store but not found: another process installed it after
               ;; this image's last scan, and its own check counted it installed
               ;; (#530). Scan the store once more before giving up.
               (setf rescanned t)
               (configure-asdf-source-registry)
               (dolist (target targets)
                 (unless (or (pinned-system-p target) (asdf:component-loaded-p target))
                   (ignore-errors (asdf:clear-system target)))))
              (t
               (msg "~&; cl-repo: ensure deps for local ~a → ~{~a~^, ~}~%" name targets)
               (progn
                 ;; one call: the targets are read from the registries, resolved
                 ;; and their layers pulled together, not one target at a time
                 ;; (#579)
                 (ensure-systems targets
                                 :silent silent :version version :force force
                                 :minimum (loop for target in targets
                                                for minimum = (cdr (assoc target minimums
                                                                          :test #'string=))
                                                when minimum
                                                  collect (cons target minimum))
                                 :sources sources :deny deny :allow allow
                                 :default-source default-source
                                 :config-path config-path)
                 (dolist (target targets)
                   ;; Clearing drops a stale FIND-SYSTEM answer so the new .asd is
                   ;; read. A system this image runs keeps its registration:
                   ;; cleared, it is no longer COMPONENT-LOADED-P, so
                   ;; LOADED-COPY-SATISFIED-P stops counting the copy just
                   ;; installed, FIND-SYSTEM finds the older client copy again, and
                   ;; the next pass fails with "not in the registry" (#115).
                   (unless (or (pinned-system-p target) (asdf:component-loaded-p target))
                     (ignore-errors (asdf:clear-system target)))))
               (setf prev targets))))))
      (values))))

(defun load-system (systems &key silent version force
                                  with sources deny allow default-source
                                  config-path)
  "Install (if needed) and load Common Lisp systems from OCI registries.
   Uses SAT solver for transitive dependency resolution with version constraints.

   SYSTEMS: system name (string/symbol) or list of them.
   SILENT: suppress output. VERSION: pin specific tag. FORCE: re-resolve even if installed.
   WITH: extra deps resolved alongside (like uv --with). List of strings or (name :version v).
   SOURCES: per-system source overrides. Alist ((name :ql) (name :oci) ...).
   DENY: deny rules. List of strings or (:deny name :from registry) forms.
   ALLOW: allow-from rules. List of (:allow name :from registry) forms.
   DEFAULT-SOURCE: :oci | :ql | :any — override *default-source* for this call.
   CONFIG-PATH: explicit cl-repo.conf path (overrides project discovery).

   Usage:
     (cl-repo:load-system \"alexandria\")
     (cl-repo:load-system \"grpc\" :with '(\"rove\") :sources '((\"float-features\" :ql)))
     (cl-repo:load-system \"my-app\" :force t :deny '(\"bad-lib\"))"
  (let ((system-list (ensure-systems systems
                                     :silent silent :version version :force force
                                     :with with :sources sources :deny deny
                                     :allow allow :default-source default-source
                                     :config-path config-path)))
    (with-policy-overrides (:sources sources :deny deny :allow allow :default-source default-source)
         (let ((*quiet* (or *quiet* silent)))
           (dolist (sys system-list)
             ;; The installed package's own :depends-on may need newer versions
             ;; than the tree holds (lisp-mcp 0.2.1 wants lisp-source-protocol
             ;; 0.2.1, 0.2.0 was installed): walk them like sync does.
             (when (asdf:find-system sys nil)
               (ensure-system-dependencies sys :also-tests nil :silent silent :force force
                                               :sources sources :deny deny :allow allow
                                               :default-source default-source
                                               :config-path config-path))
             (msg "~&; cl-repo: loading ~a~%" sys)
             (asdf:load-system sys))))
    (if (= (length system-list) 1)
        (first system-list)
        system-list)))

(defun %merge-plan-entries (plan entries)
  "Push ENTRIES onto PLAN unless the system name is already present."
  (dolist (entry entries)
    (unless (find (car entry) plan :key #'car :test #'string=)
      (push entry plan)))
  plan)

(defun %plan-fallback-after-resolution-error (name version plan &key with-p)
  "After SAT dependency-resolution-error: try direct OCI install and/or QL.
   Returns updated PLAN. Mutates *missing-deps-accumulator*."
  (cond
    ((oci-allowed-p name)
     (msg "~&; cl-repo: ~:[~;--with ~]~a: OCI SAT failed, trying direct install~%"
          with-p name)
     (if (system-already-installed-p name)
         plan
         (progn (push (cons name version) plan) plan)))
    ((ql-allowed-p name)
     (msg "~&; cl-repo: ~:[~;--with ~]~a: OCI skipped (source :ql), queueing Quicklisp~%"
          with-p name)
     (pushnew name *missing-deps-accumulator* :test #'string=)
     plan)
    (t plan)))

(defun found-version-is-p (name version)
  "True unless VERSION names an exact tag that the findable NAME is not:
   load-system \"lisp-mcp\" :version \"0.2.1\" kept an installed 0.2.0."
  (or (null version)
      (member version '(:latest "latest") :test #'equal)
      (let ((sys (asdf:find-system name nil)))
        (and sys (equal (princ-to-string version)
                        (princ-to-string (asdf:component-version sys)))))))

(defun %available-p (name version force minimum)
  "True when NAME is kept as ASDF finds it, without a resolution."
  (and (not force)
       (or ;; findable, new enough, and not a Quicklisp dist
        ;; copy (Quicklisp loaded in this image): lisp-mcp
        ;; needs mcp-protocol 0.3.0, an installed 0.2.0 is
        ;; not "already available"
        (and (system-satisfied-p name minimum)
             (found-version-is-p name version))
        ;; protected (loaded in this image), unless the
        ;; project needs a newer one: that one is installed
        ;; beside it for the project's fresh image
        (and (system-protected-p name)
             (or (null minimum)
                 (loaded-copy-satisfied-p name minimum)))
        (implementation-system-p name))))

(defun %resolve-one-into-plan (name version plan &key force with-p minimum)
  "Resolve NAME into PLAN / *missing-deps-accumulator*. Returns updated PLAN.
   Slash secondaries (`foo/bar`) install the primary package `foo`.
   A findable NAME older than MINIMUM, or not the exact VERSION asked for, is
   resolved again, not kept."
  (cond
    ((system-denied-p name)
     (msg "~&; cl-repo: skipping denied system ~a~%" name)
     plan)
    ((%available-p name version force minimum)
     (msg "~&; cl-repo: ~a already available via ASDF~%" name)
     plan)
    (t
     (let ((pkg (asdf-primary-system-name name)))
       (cond
         ((find pkg plan :key #'car :test #'string=)
          plan)
         ((and (not force)
               (not (string= pkg name))
               ;; A secondary asked for at a MINIMUM its findable copy does not meet
               ;; (the first clause keeps one that does) needs a newer package: an
               ;; installed conversation-protocol 0.3.0 does not provide /summary 0.4.0.
               (null minimum)
               (or (asdf:find-system pkg nil)
                   (system-already-installed-p pkg)
                   (system-protected-p pkg)))
          (msg "~&; cl-repo: ~a provided by installed ~a~%" name pkg)
          plan)
         ;; :ql-only — do not call OCI SAT (it errors \"not found in any registry\"
         ;; when OCI is policy-blocked, and the old handler dropped the system).
         ((and (ql-allowed-p name) (not (oci-allowed-p name)))
          (msg "~&; cl-repo: ~a source=:ql, queueing Quicklisp~%" name)
          (pushnew name *missing-deps-accumulator* :test #'string=)
          plan)
         ;; Every published version is below MINIMUM: resolving the newest
         ;; would install the dependencies of a version then rejected (#165).
         ;; The walk reports what the registry has.
         ((and minimum (null version) (published-only-below-p pkg minimum))
          (msg "~&; cl-repo: no published ~a is ~a or later~%" pkg minimum)
          plan)
         (t
          (handler-case
              (multiple-value-bind (resolved missing)
                  (build-install-plan pkg (or version :latest) *registries* :force force)
                (setf plan (%merge-plan-entries plan resolved))
                ;; The SAT plan pins what is installed, so a package re-resolved
                ;; because its install is too old (or not the exact VERSION)
                ;; came back without it: nothing was fetched and sync failed
                ;; with "not in the registry". Plan it here; the install step
                ;; picks the newest tag that satisfies MINIMUM.
                (when (and (asdf:find-system name nil)
                           (not (find pkg plan :key #'car :test #'string=)))
                  (push (cons pkg version) plan))
                (dolist (m missing)
                  (pushnew m *missing-deps-accumulator* :test #'string=))
                plan)
            (dependency-resolution-error (e)
              (msg "~&; cl-repo: ~a~%" e)
              (%plan-fallback-after-resolution-error pkg version plan :with-p with-p))
            (error (e)
              (msg "~&; cl-repo: SAT resolution unavailable for ~a (~a), trying direct~%"
                   pkg e)
              ;; installed and findable here means installed but stale
              (if (and (system-already-installed-p pkg) (not (asdf:find-system name nil)))
                  plan
                  (progn (push (cons pkg version) plan) plan))))))))))

(defun compute-install-plan (system-names &key version force with minimum)
  "Use SAT solver to compute full transitive install plan.
   Pins already-installed systems unless FORCE is true.
   Skips systems that are protected (see SYSTEM-PROTECTED-P).
   WITH: extra systems to resolve alongside (separate SAT passes).
   MINIMUM: lowest acceptable version of SYSTEM-NAMES (an older install is
   re-resolved): one version for all of them, or an alist ((system . version)
   ...) (MINIMUM-OF).
   Several SYSTEM-NAMES are read from the registries together first
   (PREFETCH-RESOLUTION), then resolved one after another from that.
   Sets *missing-deps-accumulator* as a side-effect.

   Source policy:
   - :ql-only systems skip OCI SAT and go straight to QL fallback.
   - On dependency-resolution-error, fall back to direct OCI install when
     OCI is allowed, else queue QL when allowed (cl-stack#165)."
  (let ((plan nil)
        (names (mapcar (lambda (name) (string-downcase (string name))) system-names)))
    (setf *missing-deps-accumulator* nil)
    (when (and (cdr names) (or (null version) (latest-version-p version)))
      (prefetch-resolution
       (loop for name in names
             for name-minimum = (minimum-of name minimum)
             unless (or (system-denied-p name)
                        (not (oci-allowed-p name))
                        (%available-p name version force name-minimum))
               collect (cons name name-minimum))
       *registries* :force force))
    (dolist (name names)
      (setf plan (%resolve-one-into-plan name version plan
                                         :force force :minimum (minimum-of name minimum))))
    (dolist (extra-raw (or with nil))
      (multiple-value-bind (extra-name extra-version)
          (if (consp extra-raw)
              (values (first extra-raw) (getf (rest extra-raw) :version))
              (values (string extra-raw) nil))
        (let ((name (string-downcase (string extra-name))))
          (setf plan (%resolve-one-into-plan name extra-version plan
                                             :force force :with-p t)))))
    (nreverse plan)))
