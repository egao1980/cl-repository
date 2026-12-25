(defpackage :cl-repository-client/commands
  (:use :cl)
  (:import-from :cl-oci/runtime #:*quiet* #:*dry-run* #:msg)
  (:import-from :cl-repository-client/target-lisps #:*target-lisps* #:*install-target* #:run-targets)
  (:import-from :cl-oci-client/registry #:parse-reference #:registry
                #:registry-request)
  (:import-from :cl-repository-client/registry-auth #:pull-registry #:absent-package-error-p)
  (:import-from :cl-repository-client/registry-entry
                #:*default-namespace* #:make-registry-entry #:registry-url #:registry-namespace)
  (:import-from :cl-oci-client/pull #:pull-manifest #:pull-manifest-raw)
  (:import-from :cl-oci-client/content-discovery #:list-tags-paginated #:list-referrers)
  (:import-from :cl-oci-client/conditions #:registry-error #:auth-error #:not-found-error
                #:credentials-rejected #:registry-transport-error)
  (:import-from :cl-oci/image-index #:image-index #:image-index-manifests #:image-index-annotations)
  (:import-from :cl-oci/manifest #:manifest #:manifest-artifact-type #:manifest-annotations)
  (:import-from :cl-oci/descriptor #:descriptor-annotations #:descriptor-artifact-type)
  (:import-from :cl-oci/annotations #:+ann-title+ #:+ann-version+ #:+ann-description+
                #:+cl-system-name+ #:+cl-provides+ #:+cl-alias-for+)
  (:import-from :cl-oci/media-types #:+cl-system-name-anchor-v1+ #:+oci-image-manifest-v1+)
  (:import-from :cl-repository-client/installer #:install-system #:install-result-path #:systems-root
                #:install-result-index-digest)
  (:import-from :cl-repository-client/digest-cache #:record-installed-digest #:load-digest-cache)
  (:import-from :cl-oci/digest #:format-digest #:compute-digest)
  (:import-from :cl-repository-client/lockfile #:lockfile-entry #:read-lockfile #:write-lockfile
                #:lockfile-entry-system #:lockfile-entry-version #:lockfile-entry-registry
                #:lockfile-entry-index-digest)
  (:import-from :cl-repository-client/constraint-builder #:scan-installed-systems
                #:installed-versions)
  (:import-from :cl-oci/system-names #:oci-package-name)
  (:import-from :cl-repository-client/asdf-integration
                #:note-installed-system #:settle-source-registry)
  (:import-from :cl-repository-client/quickload #:*registries* #:find-system-in-registry
                #:ensure-system-dependencies)
  (:import-from :cl-repository-client/source-policy
                #:system-denied-p #:registry-allowed-p
                #:with-policy-overrides)
  (:import-from :cl-repository-client/protected-systems
                #:ensure-snapshot #:system-protected-p)
  (:import-from :cl-repository-client/qlot-integration
                #:read-qlfile #:qlot-entry-kind #:qlot-entry-name #:qlot-entry-ref
                #:qlot-installable-entry-p #:read-qlfile-lock #:build-qlot-sync-plan
                #:read-qlfile-with-path #:read-qlfile-lock-with-path)
  (:import-from :cl-repository-client/integrity
                #:verify-all-systems #:verification-result-name #:verification-result-version
                #:verification-result-status #:verification-result-modified-files
                #:verification-result-added-files #:verification-result-removed-files)
  (:export #:cmd-install
           #:cmd-list
           #:cmd-search
           #:cmd-info
           #:cmd-update
           #:cmd-lock
           #:cmd-restore
           #:cmd-verify
           #:cmd-sync-qlot
           #:*default-registry*
           #:*default-namespace*
           #:verify-lockfile-entry-digest
           #:lockfile-digest-mismatch
           #:lockfile-digest-mismatch-actual))
(in-package :cl-repository-client/commands)

(defvar *default-registry* "https://ghcr.io"
  "Default OCI registry URL.")

(defun catalog-root-repo (namespace)
  "Build the per-project catalog repository path for NAMESPACE."
  (format nil "~a/catalog" namespace))

(defun cmd-install (reference &key registry-url namespace
                                with deny allow sources default-source
                                dependencies lisp)
  "Install a CL system. REFERENCE can be 'name', 'name:version', or 'registry/ns/name:ver'.
   WITH: extra references installed alongside; strings or (name :version v) forms.
   DENY, ALLOW, SOURCES, DEFAULT-SOURCE: see load-system for semantics.
   DEPENDENCIES: also install the :depends-on closure of each installed
   system (ENSURE-SYSTEM-DEPENDENCIES, no tests), as `cl-repo install` does
   (#413); nothing is loaded. Sync and update pass NIL: they resolve the
   closure themselves.
   LISP (--lisp ecl/26.5.5): the closure's (:feature EXPR DEP) entries are
   resolved for that Lisp and the running one (RUN-TARGETS, #469).
   The index digest of each install is recorded (RECORD-INSTALLED-DIGEST), so
   a lock written later locks it by digest: a package whose .asd has no
   :version is installed as \"latest\", which need not be a tag (#163)."
  (let* ((*target-lisps* (if (stringp lisp) (run-targets lisp) *target-lisps*))
         (*install-target*
           (if (stringp lisp) (second *target-lisps*) *install-target*)))
    (with-policy-overrides (:sources sources :deny deny :allow allow :default-source default-source)
         (let ((installed '()))
           (dolist (ref (cons reference (mapcar #'with-entry-reference with)))
             (multiple-value-bind (host repo tag) (parse-reference ref)
               (let* ((reg-url (or host registry-url *default-registry*))
                      (full-repo (if host repo
                                     (format nil "~a/~a" (or namespace *default-namespace*) repo)))
                      ;; Extract system name from repo path
                      (sys-name (let ((slash (position #\/ full-repo :from-end t)))
                                  (if slash (subseq full-repo (1+ slash)) full-repo))))
                 (when (system-denied-p sys-name)
                   (error "System ~a is denied by source policy" sys-name))
                 (when (and reg-url (not (registry-allowed-p sys-name reg-url)))
                   (error "System ~a is not allowed from registry ~a" sys-name reg-url))
                 (let ((result (install-system reg-url full-repo
                                               (if (or host (explicit-tag-p ref))
                                                   tag
                                                   (resolve-default-tag reg-url
                                                                        (or namespace *default-namespace*)
                                                                        sys-name)))))
                   (unless *dry-run*
                     (when (install-result-index-digest result)
                       ;; the table on disk, not only this process's: the save writes it all
                       (load-digest-cache)
                       (record-installed-digest (install-result-index-digest result)
                                                (install-result-path result)))
                     (note-installed-system result)
                     (push sys-name installed))))))
           ;; an equal-depth tie between two packages is settled by a full scan
           (unless *dry-run*
             (settle-source-registry)
             (when dependencies
               (dolist (name (reverse installed))
                 (if (asdf:find-system name nil)
                     (ensure-system-dependencies name :also-tests nil
                                                      :sources sources :deny deny :allow allow
                                                      :default-source default-source)
                     (msg "~&; cl-repo: ~a: no system of that name; its dependencies were not walked~%"
                          name)))))))))

(defun explicit-tag-p (reference)
  "True when REFERENCE names a tag or digest after its last path segment."
  (let ((tail (subseq reference (1+ (or (position #\/ reference :from-end t) -1)))))
    (or (find #\: tail) (find #\@ tail))))

(defun resolve-default-tag (registry-url namespace system-name)
  "Tag a bare NAME installs: the preferred published version, else \"latest\".
   Packages need not carry a latest tag (ql imports are tagged 0.8.3, ...)."
  (or (nth-value 1 (find-system-in-registry registry-url namespace system-name))
      "latest"))

(defun with-entry-reference (entry)
  "Turn a :with entry (string or (name :version v)) into an install reference."
  (etypecase entry
    (string entry)
    (cons (let ((name (string (first entry)))
                (version (getf (rest entry) :version)))
            (if version (format nil "~a:~a" name version) name)))))

(defun cmd-list (&key remote)
  "List systems. Without REMOTE, lists locally installed. With REMOTE, queries catalog referrers."
  (if remote
      (cmd-list-remote)
      (cmd-list-local)))

(defun cmd-list-local ()
  (let ((root (systems-root)))
    (if (probe-file root)
        (dolist (system-dir (uiop:subdirectories root))
          (let ((name (car (last (pathname-directory system-dir)))))
            ;; Detect symlinks
            (let ((is-link (not (equal (namestring system-dir)
                                       (namestring (truename system-dir))))))
              (dolist (version-dir (uiop:subdirectories system-dir))
                (let ((ver (car (last (pathname-directory version-dir)))))
                  (if is-link
                      (msg "~&~a ~a (-> ~a)~%" name ver
                           (car (last (pathname-directory (truename system-dir)))))
                      (msg "~&~a ~a~%" name ver)))))))
        (msg "~&No systems installed.~%"))))

(defun absent-or-raise (e)
  "For HANDLER-CASE on REGISTRY-ERROR: NIL when E says the package is not
   there (ABSENT-PACKAGE-ERROR-P), else E is signalled again (#520)."
  (if (absent-package-error-p e) nil (error e)))

(defun map-catalog-systems (function entry)
  "Call FUNCTION with the name, version, provides and description (strings,
   \"\" when absent; the name may be NIL) of each system the catalog of
   registry ENTRY lists: root anchor, its referrers, one descriptor per
   system. → :LISTED, :EMPTY (an anchor, nothing published) or :NO-ANCHOR.
   A registry error other than an absent package is signalled."
  (let* ((reg (pull-registry (registry-url entry)))
         (root-repo (catalog-root-repo (registry-namespace entry)))
         (root-digest (head-manifest-digest reg root-repo "latest")))
    (if (null root-digest)
        :no-anchor
        (let ((idx (handler-case (list-referrers reg root-repo root-digest)
                     (registry-error (e) (absent-or-raise e)))))
          (if (and idx (image-index-manifests idx))
              (progn
                (dolist (desc (image-index-manifests idx))
                  (let ((ann (descriptor-annotations desc)))
                    (funcall function
                             (gethash +cl-system-name+ ann)
                             (gethash +ann-version+ ann "")
                             (gethash +cl-provides+ ann "")
                             (gethash +ann-description+ ann ""))))
                :listed)
              :empty)))))

(defun cmd-list-remote ()
  "List all systems in configured registries via per-project catalog referrers."
  (dolist (entry *registries*)
    (msg "~&Registry: ~a (~a)~%" (registry-url entry) (registry-namespace entry))
    (handler-case
        (case (map-catalog-systems (lambda (name version provides description)
                                     (declare (ignore provides description))
                                     (msg "~&  ~a ~a~%" (or name "?") version))
                                   entry)
          (:empty (msg "~&  No systems published.~%"))
          (:no-anchor (msg "~&  No root anchor found.~%")))
      ((or registry-error registry-transport-error) (e)
        (msg "~&  Error: ~a~%" e)))))

(defun cmd-search (query &key registry-url namespace)
  "Search for systems. Queries per-project catalog referrers and filters by
   substring; with no match, lists the tags of a package named QUERY. A
   registry error other than an absent package is signalled, not read as
   \"No results\" (#520)."
  (let ((entries (if registry-url
                     (list (make-registry-entry registry-url :namespace namespace))
                     *registries*))
        (found nil))
    (dolist (entry entries)
      (map-catalog-systems
       (lambda (name version provides description)
         (when (and name
                    (or (search query name :test #'char-equal)
                        (search query provides :test #'char-equal)
                        (search query description :test #'char-equal)))
           (setf found t)
           (msg "~&~a ~a" name version)
           (when (plusp (length provides))
             (msg "  [provides: ~a]" provides))
           (when (plusp (length description))
             (msg "~%    ~a" description))
           (msg "~%")))
       entry))
    ;; Fallback: try direct tag listing
    (unless found
      (dolist (entry entries)
        (let ((tags (handler-case
                        (list-tags-paginated (pull-registry (registry-url entry))
                                             (format nil "~a/~a" (registry-namespace entry)
                                                     (oci-package-name query)))
                      (registry-error (e) (absent-or-raise e)))))
          (when tags
            (dolist (tag tags)
              (msg "~&~a:~a~%" query tag))
            (setf found t)))))
    (unless found
      (msg "~&No results for \"~a\"~%" query))))

(defun cmd-info (reference &key registry-url namespace)
  "Show metadata for a system in the registry. → :OK, :NOT-FOUND (no such
   package or tag) or :FAILED (refused credentials, network, …); `cl-repo info`
   exits 0, 2 or 1 from these (#385)."
  (multiple-value-bind (host repo tag) (parse-reference reference)
    (let* ((reg-url (or host registry-url *default-registry*))
           (full-repo (if host repo
                          (format nil "~a/~a" (or namespace *default-namespace*) repo)))
           (reg (pull-registry reg-url))
           ;; a bare name shows the version `install` would pick: packages need
           ;; not carry a latest tag
           (tag (if (or host (explicit-tag-p reference))
                    tag
                    (resolve-default-tag reg-url (or namespace *default-namespace*)
                                         (subseq full-repo (1+ (or (position #\/ full-repo :from-end t) -1)))))))
      (handler-case
          (let ((obj (pull-manifest reg full-repo tag)))
            (etypecase obj
              (image-index
               (msg "~&Image Index for ~a:~a~%" full-repo tag)
               (msg "  Manifests: ~d~%" (length (image-index-manifests obj)))
               (let ((ann (image-index-annotations obj)))
                 (when (plusp (hash-table-count ann))
                   (maphash (lambda (k v) (msg "  ~a: ~a~%" k v)) ann)))
               :ok)
              (manifest
               (let* ((ann (manifest-annotations obj))
                      (alias-for (and (hash-table-p ann) (gethash +cl-alias-for+ ann)))
                      (version (and (hash-table-p ann) (gethash +ann-version+ ann))))
                 (cond
                   ;; a system-name anchor (#290): what it names, then that release
                   ((and (equal (manifest-artifact-type obj) +cl-system-name-anchor-v1+)
                         alias-for version)
                    (msg "~&System-name anchor ~a:~a~%" full-repo tag)
                    (msg "  ~a: ~a~%  ~a: ~a~%  ~a: ~a~%"
                         +cl-system-name+ (gethash +cl-system-name+ ann "")
                         +cl-alias-for+ alias-for +ann-version+ version)
                    (cmd-info (format nil "~a:~a" (oci-package-name alias-for) version)
                              :registry-url reg-url
                              :namespace (subseq full-repo 0 (or (position #\/ full-repo :from-end t) 0))))
                   (t
                    (msg "~&Manifest for ~a:~a~@[ (~a)~]~%" full-repo tag
                         (manifest-artifact-type obj))
                    (when (and (hash-table-p ann) (plusp (hash-table-count ann)))
                      (maphash (lambda (k v) (msg "  ~a: ~a~%" k v)) ann))
                    :ok))))))
        ;; refused credentials (#186) are not an absent package
        (credentials-rejected (e)
          (msg "~&Info failed: ~a~%" e)
          :failed)
        ;; 401/403 at the token endpoint is how ghcr answers for a repo it lacks (#131)
        ((or not-found-error auth-error) (e)
          (msg "~&Info failed: ~a: package not found in registry (~a)~%" full-repo e)
          :not-found)
        (error (e)
          (msg "~&Info failed: ~a~%" e)
          :failed)))))

(defun cmd-update (&key registry-url namespace)
  "Update all installed systems to latest versions.
   Skips systems that are protected (see SYSTEM-PROTECTED-P)."
  (ensure-snapshot)
  (let ((entries (read-lockfile)))
    (if entries
        (dolist (entry entries)
          (let ((name (lockfile-entry-system entry)))
            (if (system-protected-p name)
                (msg "~&Skipping ~a (protected)~%" name)
                (progn
                  (msg "~&Updating ~a...~%" name)
                  (handler-case
                      (cmd-install (format nil "~a:latest" name)
                                   :registry-url (or registry-url (lockfile-entry-registry entry))
                                   :namespace namespace)
                    (error (e)
                      (msg "  Failed: ~a~%" e)))))))
        (msg "~&No lockfile found. Nothing to update.~%"))))

(defun cmd-lock ()
  "Generate cl-repo.lock from installed systems.
   For each installed system, queries configured registries to obtain manifest digests."
  (let ((installed (scan-installed-systems))
        (existing (read-lockfile))
        (entries nil))
    (if (null installed)
        (msg "~&No systems installed. Nothing to lock.~%")
        (progn
          (dolist (pair installed)
            (let* ((name (car pair))
                   (version (cdr pair))
                   (prev (find name existing :key #'lockfile-entry-system :test #'string=)))
              ;; a version the lock already pins stays while it is installed:
              ;; it is the one the project registry loads (*LOCKED-VERSIONS*)
              (if (and prev (member (lockfile-entry-version prev) (installed-versions name)
                                    :test #'string=))
                  (push prev entries)
                  (let ((entry (resolve-lockfile-entry name version)))
                    (when entry (push entry entries))))))
          (setf entries (sort entries #'string< :key #'lockfile-entry-system))
          (write-lockfile entries)
          (msg "~&Wrote cl-repo.lock (~d systems)~%" (length entries))))))

(defun cmd-restore (&key registry-url namespace)
  "Install exact versions from cl-repo.lock for reproducible builds."
  (let ((entries (read-lockfile)))
    (if (null entries)
        (msg "~&No lockfile found. Run 'cl-repo lock' first.~%")
        (progn
          (msg "~&Restoring ~d systems from lockfile...~%" (length entries))
          (dolist (entry entries)
            (let* ((name (lockfile-entry-system entry))
                   (version (lockfile-entry-version entry))
                   (reg (or registry-url (lockfile-entry-registry entry)))
                   (ns (or namespace *default-namespace*))
                   (repo (format nil "~a/~a" ns (oci-package-name name))))
              (msg "~&  ~a ~a~%" name version)
              (handler-case
                  (progn
                    (verify-lockfile-entry-digest entry reg repo version)
                    (note-installed-system (install-system reg repo version)))
                (error (e)
                  (msg "~&  Failed to restore ~a ~a: ~a~%" name version e)))))
          (settle-source-registry)
          (msg "~&Restore complete.~%")))))

(defun cmd-sync-qlot (&key qlfile-path
                           qlfile-lock-path
                           use-lock
                           registry-url
                           namespace
                           source-handler)
  "Install dependencies declared in qlfile.
SOURCE-HANDLER is an optional function called for non-:ql entries."
  (multiple-value-bind (raw-entries resolved-path)
      (if use-lock
          (read-qlfile-lock-with-path qlfile-lock-path)
          (read-qlfile-with-path qlfile-path))
    (msg "~&qlot sync source: ~a~%" (namestring resolved-path))
    (let ((entries (build-qlot-sync-plan raw-entries))
        (installed 0)
          (handled-source 0))
      (dolist (entry entries)
        (if (qlot-installable-entry-p entry)
            (progn
              (cmd-install (if (qlot-entry-ref entry)
                               (format nil "~a:~a" (qlot-entry-name entry) (qlot-entry-ref entry))
                               (qlot-entry-name entry))
                           :registry-url registry-url
                           :namespace namespace)
              (incf installed))
            (when source-handler
              (funcall source-handler entry)
              (incf handled-source))))
      (msg "~&qlot sync complete: ~d registry deps installed, ~d source deps handled.~%"
           installed handled-source))))

(defun resolve-lockfile-entry (name version)
  "Try to resolve digest info for NAME at VERSION from configured registries.
   Returns a LOCKFILE-ENTRY; one without a digest when no registry has it.
   A registry error other than an absent package is signalled: a lock with
   an empty digest is not written for an unreachable registry (#520)."
  (dolist (reg-entry *registries*)
    (let* ((url (registry-url reg-entry))
           (repo (format nil "~a/~a" (registry-namespace reg-entry) (oci-package-name name)))
           (reg (pull-registry url)))
      (handler-case
          (multiple-value-bind (body status headers)
              (pull-manifest-raw reg repo version)
            (declare (ignore status))
            (let ((digest (or (gethash "docker-content-digest" headers)
                              (format-digest (compute-digest body)))))
              (return-from resolve-lockfile-entry
                (make-instance 'lockfile-entry
                               :system name
                               :version version
                               :index-digest digest
                               :registry url))))
        (registry-error (e) (absent-or-raise e)))))
  ;; No registry had it — create entry without digest
  (msg "~&  Warning: ~a ~a not found in any registry, recording without digest~%" name version)
  (make-instance 'lockfile-entry
                 :system name
                 :version version
                 :index-digest ""
                 :registry ""))

(define-condition lockfile-digest-mismatch (error)
  ((system :initarg :system :reader lockfile-digest-mismatch-system)
   (version :initarg :version :reader lockfile-digest-mismatch-version)
   (expected :initarg :expected :reader lockfile-digest-mismatch-expected)
   (actual :initarg :actual :reader lockfile-digest-mismatch-actual))
  (:documentation "The registry's tag for a cl-repo.lock entry names another
    digest than the lock records: the version was published again.")
  (:report (lambda (c s)
             (format s "Digest mismatch for ~a ~a: lockfile=~a registry=~a"
                     (lockfile-digest-mismatch-system c)
                     (lockfile-digest-mismatch-version c)
                     (lockfile-digest-mismatch-expected c)
                     (lockfile-digest-mismatch-actual c)))))

(defun verify-lockfile-entry-digest (entry reg repo version)
  "Ensure lockfile digest matches remote digest when lockfile contains one.
   REG is a REGISTRY or its URL. A tag that now names another digest signals
   LOCKFILE-DIGEST-MISMATCH."
  (let ((expected (lockfile-entry-index-digest entry)))
    (when (and expected (> (length expected) 0))
      (multiple-value-bind (body status headers)
          (pull-manifest-raw (if (stringp reg) (pull-registry reg) reg) repo version)
        (declare (ignore status))
        (let ((actual (or (gethash "docker-content-digest" headers)
                          (format-digest (compute-digest body)))))
          (unless (string= expected actual)
            (error 'lockfile-digest-mismatch
                   :system (lockfile-entry-system entry)
                   :version (lockfile-entry-version entry)
                   :expected expected
                   :actual actual)))))))

(defun cmd-verify (&key system-name)
  "Verify installed systems against their file manifests.
   Reports modified, added, and removed files.  When SYSTEM-NAME is given,
   checks only that system; otherwise checks all installed systems."
  (let ((results (verify-all-systems (systems-root) :system-name system-name
                                                    :link-target #'cl-repository-client/installer:provides-link-target))
        (problems 0))
    (if (null results)
        (msg "~&No installed systems found.~%")
        (progn
          (dolist (r results)
            (let ((name (verification-result-name r))
                  (ver (verification-result-version r)))
              (flet ((list-files ()
                       (dolist (f (verification-result-modified-files r))
                         (msg "~&  changed: ~a~%" f))
                       (dolist (f (verification-result-added-files r))
                         (msg "~&  added:   ~a~%" f))
                       (dolist (f (verification-result-removed-files r))
                         (msg "~&  removed: ~a~%" f))))
                (unless (eq (verification-result-status r) :ok)
                  (incf problems))
                (case (verification-result-status r)
                  (:ok
                   (msg "~&~a ~a  OK~%" name ver))
                  (:stale-link
                   (msg "~&~a  STALE PROVIDES LINK (no version defines ~a.asd)~%" name name))
                  (:no-manifest
                   (msg "~&~a ~a  NO MANIFEST (reinstall to generate)~%" name ver))
                  (:missing-asd
                   (msg "~&~a ~a  MISSING DEFINITION (expected ~a.asd)~%" name ver name)
                   (list-files))
                  (:modified
                   (msg "~&~a ~a  MODIFIED~%" name ver)
                   (list-files))))))
          (msg "~&~%Verified ~d system~:p: ~d OK, ~d with issues.~%"
               (length results) (- (length results) problems) problems)))
    results))

;;; Helpers

(defun head-manifest-digest (registry repository reference)
  "HEAD a manifest and return its digest string; NIL when the package or
   tag is absent. Other registry errors are signalled."
  (handler-case
      (multiple-value-bind (body status headers)
          (registry-request registry :head
                            (format nil "/v2/~a/manifests/~a" repository reference)
                            :accept +oci-image-manifest-v1+)
        (declare (ignore body status))
        (gethash "docker-content-digest" headers))
    (registry-error (e) (absent-or-raise e))))
