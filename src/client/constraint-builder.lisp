(defpackage :cl-repository-client/constraint-builder
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg #:*quiet*)
  (:import-from :cl-oci-client/registry #:registry-request-batch #:blob-timeout)
  (:import-from :cl-repository-client/registry-auth #:pull-registry)
  (:import-from :cl-repository-client/registry-entry #:registry-url #:registry-namespace)
  (:import-from :cl-oci-client/pull #:pull-manifest #:pull-manifest-raw #:pull-blob
                #:head-manifest #:parse-manifest-body #:*default-accept*
                #:remember-pull #:*pull-cache*)
  (:import-from :cl-oci-client/content-discovery
                #:list-tags-paginated #:parse-tag-list #:next-link-path)
  (:import-from :cl-oci-client/http #:response-header-value)
  (:import-from :cl-oci-client/url #:repository-leaf)
  (:import-from :cl-oci-client/conditions #:registry-error #:registry-error-status
                #:registry-transport-error #:registry-unreachable #:credentials-rejected)
  (:import-from :cl-oci-client/http #:ensure-http-backend)
  (:import-from :cl-oci/image-index #:image-index #:image-index-manifests)
  (:import-from :cl-oci/manifest #:manifest #:manifest-config #:manifest-artifact-type
                #:manifest-annotations)
  (:import-from :cl-oci/annotations #:+ann-version+ #:+cl-alias-for+)
  (:import-from :cl-oci/descriptor #:descriptor-digest)
  (:import-from :cl-oci/digest #:format-digest #:compute-digest #:parse-digest #:verify-digest)
  (:import-from :cl-oci/config #:cl-system-config #:config-system-name #:config-version
                #:config-depends-on #:config-provides)
  (:import-from :cl-repository-client/target-lisps #:target-dependencies)
  (:import-from :cl-oci/system-names #:oci-package-name #:asdf-primary-system-name)
  (:import-from :cl-oci/serialization #:from-json)
  (:import-from :babel #:octets-to-string)
  (:import-from :cl-repository-client/solver
                #:sat-true #:sat-var #:sat-and #:sat-or #:sat-not #:sat-imply #:sat-solve)
  (:import-from :cl-repository-client/installer #:systems-root)
  (:import-from :cl-repository-client/version-utils #:select-preferred-version #:version<)
  (:import-from :cl-repository-client/source-policy
                #:system-denied-p #:registry-allowed-p #:oci-allowed-p)
  (:import-from :cl-repository-client/protected-systems #:implementation-system-p)
  (:import-from :cl-repository-client/dep-satisfy #:system-satisfied-p)
  (:import-from :cl-repository-client/config-store #:stored-entry #:store-entry
                #:dependency-hints #:store-dependency-hints)
  (:import-from :cl-oci/media-types #:+oci-image-manifest-v1+ #:+cl-system-name-anchor-v1+)
  (:export #:build-install-plan
           #:known-tag-digest
           #:note-tag-digest
           #:prefetch-tag-lists
           #:anchor-version
           #:choosable-tags
           #:fetch-available-versions
           #:fetch-versions-batch
           #:fetch-configs-batch
           #:own-image-p
           #:list-tags/retry
           #:*tag-list-attempts*
           #:scan-installed-systems
           #:installed-versions
           #:find-missing-deps
           #:dependency-resolution-error
           #:system-lookup-error
           #:system-lookup-error-name
           #:system-lookup-error-failures
           #:with-resolution-cache
           #:*resolution-cache*
           #:make-resolution-cache
           #:call-with-resolution-cache
           #:report-lookup-failure-p
           #:build-image-plan
           #:prefetch-resolution
           #:prefetch-versions))
(in-package :cl-repository-client/constraint-builder)

(define-condition dependency-resolution-error (error)
  ((message :initarg :message :reader resolution-error-message))
  (:report (lambda (c s) (format s "Dependency resolution failed: ~a" (resolution-error-message c)))))

(define-condition system-lookup-error (error)
  ((name :initarg :name :reader system-lookup-error-name)
   (failures :initarg :failures :reader system-lookup-error-failures :initform nil
             :documentation "((registry-url . condition) ...), in registry order."))
  (:documentation
   "No registry answered that NAME is there, and at least one request failed
    (network, TLS, timeout, an HTTP 5xx, a broken pull). The package may well
    be in the registry: this is not \"not found\" (#120, #132).")
  (:report (lambda (c s)
             (format s "cl-repo: could not look up or pull ~a (not a missing package):~{~&  pulling ~a from ~a failed: ~a~}"
                     (system-lookup-error-name c)
                     (loop for (url . e) in (system-lookup-error-failures c)
                           collect (system-lookup-error-name c) collect url collect e)))))

;;; Caches for registry queries
;;;
;;; One cache serves a whole operation (a sync, an install, a test): sync
;;; resolves each missing top-level dependency on its own, and they share most
;;; of their transitive dependencies. WITH-RESOLUTION-CACHE opens the scope;
;;; a resolution outside one gets a cache of its own.

(defstruct (resolution-cache (:constructor make-resolution-cache ()))
  ;; package → version strings (unsorted, as listed)
  (versions (make-hash-table :test 'equal))
  ;; (package . version) → config, or :NONE when it could not be read
  (configs (make-hash-table :test 'equal))
  ;; (registry-url . repository) → tags (LIST-TAGS/RETRY answers)
  (tags (make-hash-table :test 'equal))
  ;; (registry-url repository tag) → the digest the tag points at (#638)
  (digests (make-hash-table :test 'equal))
  ;; registry-url → T once a lookup there was reported unreachable
  (unreachable (make-hash-table :test 'equal)))

(defvar *resolution-cache* nil
  "The RESOLUTION-CACHE of the operation in progress, or NIL.")

(defun call-with-resolution-cache (thunk)
  "Call THUNK with one registry cache for every resolution it makes. Nested
   calls share the outer cache."
  (if *resolution-cache*
      (funcall thunk)
      (let ((*resolution-cache* (make-resolution-cache)))
        (funcall thunk))))

(defmacro with-resolution-cache (() &body body)
  `(call-with-resolution-cache (lambda () ,@body)))

(defun cache-get (table key)
  (gethash key (funcall table *resolution-cache*)))

(defun cache-put (table key value)
  (setf (gethash key (funcall table *resolution-cache*)) value))

(defun known-tag-digest (url repo tag)
  "The digest a HEAD of REPO:TAG gave earlier in this operation, or NIL."
  (and *resolution-cache*
       (values (cache-get #'resolution-cache-digests (list url repo tag)))))

(defun note-tag-digest (url repo tag digest)
  "Keep DIGEST, when there is one, for the rest of the operation. → DIGEST"
  (when (and digest *resolution-cache*)
    (cache-put #'resolution-cache-digests (list url repo tag) digest))
  digest)

(defun dep-name (dep)
  (etypecase dep (string dep) (cons (car dep))))

(defun dep-version (dep)
  (etypecase dep (string nil) (cons (cdr dep))))

(defun config-deps (config)
  "CONFIG's dependencies for the target Lisps: (:feature EXPR DEP) only where
   EXPR holds on one of them (*TARGET-LISPS*, #469), without the gate (#406)."
  (target-dependencies (config-depends-on config)))

(defun pkg-var (name version)
  "Create SAT variable name for a package-version pair."
  (format nil "~a-v~a" name version))

(defun parse-pkg-var (var-name)
  "Parse a SAT variable name back to (name . version)."
  (let ((pos (search "-v" var-name :from-end t)))
    (when pos
      (cons (subseq var-name 0 pos) (subseq var-name (+ pos 2))))))

;;; Scanning installed systems

(defun installed-versions (name)
  "Version directories installed for system NAME."
  (let ((dir (merge-pathnames (format nil "~a/" name) (systems-root))))
    (mapcar (lambda (d) (car (last (pathname-directory d))))
            (ignore-errors (uiop:subdirectories dir)))))

(defun scan-installed-systems ()
  "Alist (name . version) of the locally installed systems: per system the
   version ASDF prefers (PREFERRED-INSTALL-TREES), the newest. It took the
   first version directory, usually the oldest, so cl-repo lock pinned
   repl-protocol 0.2.0 while 0.2.4 was installed."
  (let ((root (systems-root))
        (installed nil))
    (when (probe-file root)
      (dolist (sys-dir (uiop:subdirectories root))
        (let* ((name (car (last (pathname-directory sys-dir))))
               (versions (installed-versions name)))
          (when versions
            (push (cons name (select-preferred-version versions)) installed)))))
    (nreverse installed)))

;;; Registry queries (cached)

(defparameter *tag-list-attempts* 3
  "How many times LIST-TAGS/RETRY asks a registry before giving up.")

(defun %credential-source (registry)
  "Where REGISTRY's credentials came from (\"GITHUB_TOKEN\"), or NIL when it
   pulls anonymously."
  (let ((auth (and (typep registry 'cl-oci-client/registry:registry)
                   (cl-oci-client/registry:registry-auth registry))))
    (and auth (cl-oci-client/auth:auth-config-source auth))))

(defun %list-tags/retry (registry repo attempts lister)
  (loop for attempt from 1 to attempts
        do (handler-case (return (funcall lister registry repo))
             (registry-transport-error (e)
               (error e))
             ;; refused credentials are a misconfiguration, not an absent package
             (credentials-rejected (e)
               (error e))
             (registry-error (e)
               (case (registry-error-status e)
                 (404 (return nil))
                 ((401 403)
                  (msg "~&; cl-repo: ~a: package not found in registry~
                        ~@[, or the credentials from ~a cannot read it~] (~a)~%"
                       repo (%credential-source registry) e)
                  (return nil)))
               (msg "~&; cl-repo: ~a: tag listing failed (attempt ~d/~d): ~a~%"
                    repo attempt attempts e)
               (when (= attempt attempts) (error e)))
             (error (e)
               (msg "~&; cl-repo: ~a: tag listing failed (attempt ~d/~d): ~a~%"
                    repo attempt attempts e)
               (when (= attempt attempts) (error e))))
           (when (< attempt attempts) (sleep attempt))))

(defun list-tags/retry (registry repo &key (attempts *tag-list-attempts*)
                                 (lister #'list-tags-paginated))
  "LIST-TAGS-PAGINATED (every page of tags, #360) with retries of failed answers (linear backoff 1s, 2s, ...).
   HTTP 404 (unknown repo) is final and yields NIL silently. HTTP 401/403 is
   final too (ghcr answers an anonymous pull of an unknown repo with 403 at
   the token endpoint — one per sb-posix/uiop-style builtin) and is logged
   once as \"package not found in registry\". A request that got no
   response (REGISTRY-TRANSPORT-ERROR: HTTP-EXCHANGE already retried it) and
   credentials the registry refused (CREDENTIALS-REJECTED, #186) propagate
   at once. Any other error is logged per attempt and the last one
   is re-signalled: a failed lookup must not read as a missing package
   (#120, #132). LISTER is the tag-listing function (tests inject a stub).
   Inside WITH-RESOLUTION-CACHE, a listing that returned normally is kept for
   the rest of the operation: sync asks again for each package it installs."
  (if (and *resolution-cache* (eq lister #'list-tags-paginated))
      (let ((key (cons (cl-oci-client/registry:registry-url registry) repo)))
        (multiple-value-bind (tags found) (cache-get #'resolution-cache-tags key)
          (if found
              tags
              (let ((tags (%list-tags/retry registry repo attempts lister)))
                (cache-put #'resolution-cache-tags key tags)
                tags))))
      (%list-tags/retry registry repo attempts lister)))

(defun registry-repository (entry name)
  (format nil "~a/~a" (registry-namespace entry) (oci-package-name name)))

(defun report-lookup-failure-p (url condition)
  "True when a failed lookup in the registry URL with CONDITION is worth a log
   line. A REGISTRY-UNREACHABLE is logged once per registry and operation
   (*RESOLUTION-CACHE*): every package after the first would only repeat that
   the registry is down (cl-repository#179)."
  (or (not (typep condition 'registry-unreachable))
      (null *resolution-cache*)
      (let ((reported (resolution-cache-unreachable *resolution-cache*)))
        (prog1 (not (gethash url reported))
          (setf (gethash url reported) t)))))

(defun anchor-version (registry repo)
  "The version the system-name anchor at REPO:latest names, or NIL when there
   is no anchor there. Second value: the anchor's alias-for, the package it
   names. A request that got no response propagates."
  (handler-case
      (let ((obj (pull-manifest registry repo "latest")))
        (when (and (typep obj 'manifest)
                   (equal (manifest-artifact-type obj) +cl-system-name-anchor-v1+))
          (let ((ann (manifest-annotations obj)))
            (and ann (values (gethash +ann-version+ ann)
                             (gethash +cl-alias-for+ ann))))))
    (registry-transport-error (e) (error e))
    (error () nil)))

(defun tag-image-name (registry repo tag)
  "The package whose image REPO:TAG holds, OCI-PACKAGE-NAME of its config's
   system name; NIL when that cannot be read. An alias mount (the tag a
   provider's publish pushes into each provided name's repository) holds the
   provider's image: blackboard-protocol:0.3.0 is capability-protocol."
  (let ((key (cons (repository-leaf repo) tag)))
    (multiple-value-bind (cached found)
        (if *resolution-cache* (cache-get #'resolution-cache-configs key) (values nil nil))
      (let ((config (if found
                        cached
                        (let ((config (handler-case
                                          (fetch-config-at registry
                                                           (cl-oci-client/registry:registry-url registry)
                                                           repo tag)
                                        (error () nil))))
                          (when (and config *resolution-cache*)
                            (cache-put #'resolution-cache-configs key config))
                          config))))
        (and (typep config 'cl-system-config)
             (config-system-name config)
             (oci-package-name (config-system-name config)))))))

(defun own-release-floor (registry repo version-tags has-latest)
  "When the newest of VERSION-TAGS (REPO's) is another package's image, the
   newest own release of REPO's package: alias mounts newer than it are not
   that package's releases. NIL when the newest is the package's own, or
   cannot be told, or the package has no own release, or REPO's anchor names
   another package (cl-oci-client:latest names cl-oci: its later tags are the
   combined image it moved into). The anchor, when it names the package
   itself, gives the floor; else the newest tag whose image is the package's."
  (let* ((own (repository-leaf repo))
         (sorted (sort (copy-list version-tags) (lambda (a b) (version< b a))))
         (newest-name (tag-image-name registry repo (first sorted))))
    (when (and newest-name (string/= newest-name own))
      (multiple-value-bind (anchored alias-for)
          (and has-latest (anchor-version registry repo))
        (cond ((and anchored alias-for)
               (and (string= (oci-package-name alias-for) own) anchored))
              (t
               (find-if (lambda (tag)
                          (equal (tag-image-name registry repo tag) own))
                        (rest sorted))))))))

(defun choosable-tags (registry repo tags)
  "The version tags in TAGS (REPO's tag listing) to choose the newest from.
   When none reads as a version, as with packages published at commit tags
   (cl+ssl), version order is alphabetical and says nothing about which
   commit is newer. Then the one the latest anchor names is the only choice
   when it is among them (#230). A pinned commit is still asked for by its
   exact tag.
   A tag newer than the package's own newest release that holds another
   package's image (an alias mount: blackboard-protocol:0.3.0 holds
   capability-protocol 0.3.0, which also ships blackboard-protocol.asd) is no
   choice: a bare name means the package's own release (OWN-RELEASE-FLOOR,
   cl-repository#287). Only the newest tag's image is read when it is the
   package's own."
  (let ((version-tags (remove "latest" tags :test #'string=))
        (has-latest (member "latest" tags :test #'string=)))
    (or (and version-tags
             has-latest
             (notany #'uiop:parse-version version-tags)
             (let ((named (anchor-version registry repo)))
               (and named
                    (member named version-tags :test #'string=)
                    (list named))))
        (let ((floor (and (rest version-tags)
                          (own-release-floor registry repo version-tags has-latest))))
          (if floor
              (remove-if (lambda (tag)
                           (and (version< floor tag)
                                (let ((name (tag-image-name registry repo tag)))
                                  (and name (string/= name (repository-leaf repo))))))
                         version-tags)
              version-tags)))))

(defun registry-versions (name registries)
  "Version tags of NAME in REGISTRIES (already filtered by source policy).
   A registry whose lookup fails is skipped; when none has NAME and one
   failed, signals SYSTEM-LOOKUP-ERROR rather than answering \"no versions\".
   An unreachable registry is logged once (REPORT-LOOKUP-FAILURE-P).
   Commit tags give way to the one the anchor names (CHOOSABLE-TAGS, #230)."
  (let ((versions nil)
        (failures nil))
    (dolist (entry registries)
      (let ((url (first entry)))
        (handler-case
            (let* ((registry (pull-registry url))
                   (repo (registry-repository entry name)))
              (dolist (tag (choosable-tags registry repo (list-tags/retry registry repo)))
                (pushnew tag versions :test #'string=)))
          (error (e)
            (when (report-lookup-failure-p url e)
              (msg "~&; cl-repo: ~a: lookup in ~a failed: ~a~%" name url e))
            (push (cons url e) failures)))))
    (when (and failures (null versions))
      (error 'system-lookup-error :name name :failures (nreverse failures)))
    (nreverse versions)))


(defvar *version-lister* 'registry-versions
  "Function (name registries) → the version tags of NAME. Tests stub it.")

(defvar *config-fetcher* 'fetch-config-from-registry
  "Function (name version registries) → the CL-SYSTEM-CONFIG of NAME at
   VERSION, or NIL. Tests stub it.")

(defvar *image-secondaries* nil
  "During a private solve, primary package names to required secondary names.")

(defun request-primary (name)
  "Keep source restrictions on secondaries when resolving their shared package."
  (let ((primary (asdf-primary-system-name name)))
    (when (and *image-secondaries* (string/= name primary))
      (pushnew name (gethash primary *image-secondaries*) :test #'string=))
    primary))

(defun allowed-registries (name registries)
  "REGISTRIES source policy lets NAME and its requested secondaries use."
  (flet ((filter-for (registries system)
           (when (oci-allowed-p system)
             (remove-if-not (lambda (entry) (registry-allowed-p system (first entry)))
                            registries))))
    (reduce #'filter-for (and *image-secondaries* (gethash name *image-secondaries*))
            :initial-value (filter-for registries name))))

;;; Batched registry queries
;;;
;;; A level of the dependency graph is fetched at once: REGISTRY-REQUEST-BATCH
;;; keeps several requests in flight on one event loop. The batch only
;;; prefetches. Its answers seed the caches, and everything it could not
;;; answer goes through the one-at-a-time path, so failures are reported and
;;; retried exactly as before (#120, #132).

(defun prefetch-tag-lists (jobs)
  "JOBS: ((name . registries) ...). Lists the tags of every (registry,
   repository) not yet in the operation's cache in one batch and caches the
   answers LIST-TAGS/RETRY would have given: the tags, or NIL for a
   repository the registry does not have. A first page with a next link is
   not cached: LIST-TAGS/RETRY reads every page."
  (let ((todo nil))
    (loop for (name . regs) in jobs
          do (dolist (entry regs)
               (let ((key (cons (first entry) (registry-repository entry name))))
                 (unless (or (nth-value 1 (cache-get #'resolution-cache-tags key))
                             (member key todo :test #'equal))
                   (push key todo)))))
    (setf todo (nreverse todo))
    (when todo
      (loop for (url . repo) in todo
            for answer in (registry-request-batch
                           (mapcar (lambda (key)
                                     (list (pull-registry (car key)) :get
                                           (format nil "/v2/~a/tags/list" (cdr key))))
                                   todo))
            do (cond
                 ;; one page of several: LIST-TAGS/RETRY reads them all (#360)
                 ((and (consp answer)
                       (next-link-path (response-header-value (third answer) "link"))))
                 ((consp answer)
                  (let ((tags (ignore-errors (parse-tag-list (first answer)))))
                    (when (listp tags)
                      (cache-put #'resolution-cache-tags (cons url repo) tags))))
                 ((and (typep answer 'registry-error)
                       (not (typep answer 'registry-transport-error))
                       (eql 404 (registry-error-status answer)))
                  (cache-put #'resolution-cache-tags (cons url repo) nil)))))))
          ;; anything else: LIST-TAGS/RETRY asks again and reports it

(defun prefetch-anchors (jobs)
  "JOBS: ((name . registries) ...), their tag lists cached. Pulls in one batch
   the anchors (latest) of the packages published at commit tags only, which
   CHOOSABLE-TAGS reads to tell the current one (cl+ssl). They stay in
   *PULL-CACHE*; one that fails is asked for again there."
  (when *pull-cache*
    (let ((todo (loop for (name . regs) in jobs
                      append (loop for entry in regs
                                   for repo = (registry-repository entry name)
                                   for tags = (cache-get #'resolution-cache-tags (cons (first entry) repo))
                                   when (and (rest tags)
                                             (member "latest" tags :test #'string=)
                                             (notany #'uiop:parse-version
                                                     (remove "latest" tags :test #'string=)))
                                     collect (cons (pull-registry (first entry)) repo)))))
      (when (rest todo)
        (loop for (registry . repo) in todo
              for answer in (registry-request-batch
                             (loop for (registry . repo) in todo
                                   collect (list registry :get (format nil "/v2/~a/manifests/latest" repo)
                                                          :accept *default-accept*)))
              when (consp answer)
                do (remember-pull registry repo "latest" answer))))))

(defun prefetch-newest-configs (jobs)
  "JOBS: ((name . registries) ...), their tag lists cached. Fetches in one
   batch per registry the config of each package's newest version tag, which
   CHOOSABLE-TAGS reads to tell an own release from an alias mount (#287)
   and the solver needs first anyway. Packages with one version tag are
   left out: there is nothing to choose."
  (let ((groups '()))
    (loop for (name . regs) in jobs
          ;; the first registry that listed the package: a dead one listed nothing
          for entry = (find-if (lambda (entry)
                                 (cache-get #'resolution-cache-tags
                                            (cons (first entry) (registry-repository entry name))))
                               regs)
          when entry
            do (let ((tags (cache-get #'resolution-cache-tags
                                      (cons (first entry) (registry-repository entry name)))))
                 (let ((version-tags (remove "latest" tags :test #'string=)))
                   (when (rest version-tags)
                     (let ((group (assoc (first entry) groups :test #'equal)))
                       (unless group
                         (setf group (list (first entry) entry))
                         (push group groups))
                       (push (cons name (select-preferred-version version-tags))
                             (cddr group)))))))
    (loop for (nil entry . pairs) in groups
          do (handler-case (fetch-configs-batch pairs (list entry))
               (error () nil)))))

(defun fetch-versions-batch (names registries)
  "Ensure the version lists of NAMES are cached."
  (let* ((todo (remove-duplicates
                (remove-if (lambda (name)
                             (or (implementation-system-p name)
                                 (nth-value 1 (cache-get #'resolution-cache-versions
                                                         (oci-package-name name)))))
                           names)
                :test #'string= :key #'oci-package-name))
         (jobs (mapcar (lambda (name) (cons name (allowed-registries name registries)))
                       todo)))
    (when (eq *version-lister* 'registry-versions)
      (prefetch-tag-lists jobs)
      (progn (prefetch-anchors jobs)
        (prefetch-newest-configs jobs)))
    (loop for (name . regs) in jobs
          do (cache-put #'resolution-cache-versions (oci-package-name name)
                        (and regs (funcall *version-lister* name regs))))))

(defun fetch-available-versions (name registries)
  "Get available versions for NAME from registries. Cached.
   Respects source policy: skips registries denied/not-allowed for NAME.
   Registry path uses OCI-PACKAGE-NAME (slash → primary, + → -plus-).
   A registry whose lookup fails is skipped; when none has NAME and one
   failed, signals SYSTEM-LOOKUP-ERROR rather than answering \"no versions\"."
  (unless (implementation-system-p name)
    (fetch-versions-batch (list name) registries)
    (values (cache-get #'resolution-cache-versions (oci-package-name name)))))

(defun parse-config-json (text)
  (from-json 'cl-system-config text))

(defun manifest-digest (registry repo tag)
  "The digest TAG of REPO points at, from a HEAD: no body."
  (multiple-value-bind (status headers) (head-manifest registry repo tag)
    (and status (= status 200) headers
         (gethash "docker-content-digest" headers))))

(defun manifest-config-digest (manifest)
  (format-digest (descriptor-digest (manifest-config manifest))))

(defun %octets (text) (babel:string-to-octets text :encoding :utf-8))

(defun %headers (&rest pairs)
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on pairs by #'cddr when v do (setf (gethash k h) v))
    h))

(defun use-stored-entry (registry url repo tag digest)
  "When TAG of REPO is stored at DIGEST, the config, after handing the
   stored manifests and config to *PULL-CACHE* for the install."
  (let ((entry (stored-entry url repo tag)))
    (when (and entry digest (equal digest (getf entry :digest)))
      (let ((config (ignore-errors (parse-config-json (getf entry :config)))))
        (when config
          (when (getf entry :index)
            (remember-pull registry repo tag
                           (list (%octets (getf entry :index)) 200
                                 (%headers "content-type" (getf entry :index-type)
                                           "docker-content-digest" digest))))
          (when (and (getf entry :manifest) (getf entry :manifest-digest))
            (remember-pull registry repo (getf entry :manifest-digest)
                           (list (%octets (getf entry :manifest)) 200
                                 (%headers "content-type" +oci-image-manifest-v1+
                                           "docker-content-digest" (getf entry :manifest-digest)))))
          (let ((manifest (ignore-errors
                           (parse-manifest-body (%octets (or (getf entry :manifest)
                                                             (getf entry :index)))
                                                (%headers "content-type" +oci-image-manifest-v1+)))))
            (when (typep manifest 'manifest)
              (remember-pull registry repo (manifest-config-digest manifest)
                             (list (%octets (getf entry :config)) 200 (%headers)))))
          config)))))

(defun store-chain (url repo tag digest tag-answer child-digest child-answer config-text)
  "Store what was read for TAG: its manifest or index (TAG-ANSWER), the
   index's manifest (CHILD-ANSWER at CHILD-DIGEST) and the config."
  (store-entry url repo tag
               (list :digest digest
                     :config config-text
                     :index (and tag-answer
                                 (ignore-errors (octets-to-string (first tag-answer) :encoding :utf-8)))
                     :index-type (and tag-answer (gethash "content-type" (third tag-answer)))
                     :manifest-digest child-digest
                     :manifest (and child-answer
                                    (ignore-errors (octets-to-string (first child-answer)
                                                                     :encoding :utf-8))))))

(defun fetch-config-at (registry url repo tag)
  "The config of REPO:TAG. A stored entry (CONFIG-STORE) is used when a HEAD
   of the tag answers the digest it was stored under; else the manifest (and
   index) and the config blob are pulled, and the entry stored."
  (when (stored-entry url repo tag)
    (let ((config (use-stored-entry registry url repo tag
                                    (or (known-tag-digest url repo tag)
                                        (note-tag-digest url repo tag (ignore-errors (manifest-digest registry repo tag)))))))
      (when config
        (return-from fetch-config-at config))))
  (let* ((tag-answer (multiple-value-list (pull-manifest-raw registry repo tag)))
         (digest (or (gethash "docker-content-digest" (third tag-answer))
                     (format-digest (compute-digest (first tag-answer)))))
         (obj (parse-manifest-body (first tag-answer) (third tag-answer)))
         (child-digest nil)
         (child-answer nil)
         (mfst (etypecase obj
                 (image-index
                  (let ((first-desc (first (image-index-manifests obj))))
                    (when first-desc
                      (setf child-digest (format-digest (descriptor-digest first-desc))
                            child-answer (multiple-value-list
                                          (pull-manifest-raw registry repo child-digest)))
                      (parse-manifest-body (first child-answer) (third child-answer)))))
                 (manifest obj))))
    (when (typep mfst 'manifest)
      (let* ((blob (pull-blob registry repo (manifest-config-digest mfst)))
             (text (octets-to-string blob :encoding :utf-8))
             (config (progn (verify-digest blob (parse-digest (manifest-config-digest mfst)))
                       (parse-config-json text))))
        (store-chain url repo tag digest tag-answer child-digest child-answer text)
        config))))

(defun fetch-config-from-registry (name version registries)
  "Actually fetch config from a registry."
  (dolist (entry registries nil)
    (let ((url (first entry)))
      (handler-case
          (let ((config (fetch-config-at (pull-registry url) url
                                         (registry-repository entry name) version)))
            (when config (return config)))
        (error () nil)))))


(defstruct (config-job (:constructor make-config-job (name version url repo)))
  name version url repo
  (registry nil)
  (digest nil)                          ; of the tag's manifest or index
  (manifest nil)                        ; the manifest holding the config
  (tag-answer nil)                      ; (body status headers) of the tag
  (child-digest nil)                    ; of the index's manifest
  (child-answer nil)
  (config nil)
  (failed nil))

(defun %batch (jobs request-fn handle-fn)
  "Send (REQUEST-FN job) for each of JOBS that is still live, and call
   (HANDLE-FN job answer) with the answer. A failed request marks its job."
  (let ((live (remove-if (lambda (j) (or (config-job-failed j) (config-job-config j))) jobs)))
    (when live
      (loop for job in live
            for answer in (registry-request-batch (mapcar request-fn live))
            do (if (consp answer)
                   (unless (ignore-errors (funcall handle-fn job answer) t)
                     (setf (config-job-failed job) t))
                   (setf (config-job-failed job) t))))))

(defun prefetch-configs (pairs registries)
  "Configs of PAIRS ((name . version) ...) from the first registry, fetched
   stage by stage, each stage one batch: HEAD of the tags a config is stored
   for, the tags' manifests, index children, config blobs. Returns a list in
   the order of PAIRS: the config, or NIL where a request failed (the caller
   fetches those one at a time)."
  (let* ((entry (first registries))
         (url (first entry))
         (jobs (mapcar (lambda (pair)
                         (let ((job (make-config-job (car pair) (cdr pair) url
                                                     (registry-repository entry (car pair)))))
                           (setf (config-job-registry job) (pull-registry url))
                           job))
                       pairs)))
    (flet ((manifest-path (job reference)
             (format nil "/v2/~a/manifests/~a" (config-job-repo job) reference))
           (take-manifest (job answer)
             (destructuring-bind (body status headers) answer
               (declare (ignore status))
               (unless (config-job-digest job)
                 (setf (config-job-digest job)
                       (or (gethash "docker-content-digest" headers)
                           (format-digest (compute-digest body)))))
               (let ((obj (parse-manifest-body body headers)))
                 (etypecase obj
                   (manifest (setf (config-job-manifest job) obj))
                   (image-index
                    (let ((first-desc (first (image-index-manifests obj))))
                      (if first-desc
                          ;; the child comes in the next stage
                          (setf (config-job-manifest job)
                                (format-digest (descriptor-digest first-desc)))
                          (setf (config-job-failed job) t)))))))))
      ;; 1. tags whose config is stored: does the tag still point there?
      (flet ((use-stored (j digest)
               (let ((config (use-stored-entry (config-job-registry j) url
                                               (config-job-repo j) (config-job-version j)
                                               digest)))
                 (when config (setf (config-job-config j) config)))))
        (let ((ask '()))
          (dolist (j jobs)
            (when (stored-entry url (config-job-repo j) (config-job-version j))
              (let ((digest (known-tag-digest url (config-job-repo j) (config-job-version j))))
                (if digest (use-stored j digest) (push j ask)))))
          (setf ask (nreverse ask))
          (%batch ask
                  (lambda (j) (list (config-job-registry j) :head
                                    (manifest-path j (config-job-version j))
                                    :accept *default-accept*))
                  (lambda (j answer)
                    (use-stored j (note-tag-digest url (config-job-repo j) (config-job-version j)
                                                   (gethash "docker-content-digest" (third answer))))))
          ;; a HEAD that failed only means a GET is needed
          (dolist (j ask) (setf (config-job-failed j) nil))))
      ;; 2. the tags' manifests (or indexes)
      (%batch jobs
              (lambda (j) (list (config-job-registry j) :get
                                (manifest-path j (config-job-version j))
                                :accept *default-accept*))
              (lambda (j answer)
                (remember-pull (config-job-registry j) (config-job-repo j)
                               (config-job-version j) answer)
                (setf (config-job-tag-answer j) answer)
                (take-manifest j answer)))
      ;; 3. index children
      (%batch (remove-if-not (lambda (j) (stringp (config-job-manifest j))) jobs)
              (lambda (j) (list (config-job-registry j) :get
                                (manifest-path j (config-job-manifest j))
                                :accept *default-accept*))
              (lambda (j answer)
                (remember-pull (config-job-registry j) (config-job-repo j)
                               (config-job-manifest j) answer)
                (setf (config-job-child-digest j) (config-job-manifest j)
                      (config-job-child-answer j) answer
                      (config-job-manifest j) nil)
                (take-manifest j answer)
                (unless (typep (config-job-manifest j) 'manifest)
                  (setf (config-job-failed j) t))))
      ;; 4. config blobs
      (%batch (remove-if-not (lambda (j) (typep (config-job-manifest j) 'manifest)) jobs)
              (lambda (j) (list (config-job-registry j) :get
                                (format nil "/v2/~a/blobs/~a" (config-job-repo j)
                                        (manifest-config-digest (config-job-manifest j)))
                                :timeout (blob-timeout)))
              (lambda (j answer)
                (remember-pull (config-job-registry j) (config-job-repo j)
                               (manifest-config-digest (config-job-manifest j)) answer)
                (let* ((text (octets-to-string (first answer) :encoding :utf-8))
                       (config (parse-config-json text)))
                  (store-chain url (config-job-repo j) (config-job-version j)
                               (config-job-digest j) (config-job-tag-answer j)
                               (config-job-child-digest j) (config-job-child-answer j) text)
                  (setf (config-job-config j) config)))))
    (mapcar #'config-job-config jobs)))

(defun fetch-config-group (pairs registries)
  "Ensure the configs of PAIRS ((name . version) ...) are cached."
  (let* ((todo (remove-duplicates
                (remove-if (lambda (pair)
                             (nth-value 1 (cache-get #'resolution-cache-configs
                                                     (cons (oci-package-name (car pair))
                                                           (cdr pair)))))
                           pairs)
                :test #'equal))
         (prefetched (if (and (eq *config-fetcher* 'fetch-config-from-registry)
                              registries (cdr todo))
                         (prefetch-configs todo registries)
                         (make-list (length todo) :initial-element nil))))
    (loop for (name . version) in todo
          for config in prefetched
          do (cache-put #'resolution-cache-configs
                        (cons (oci-package-name name) version)
                        (or config
                            (funcall *config-fetcher* name version registries)
                            :none)))))

(defvar *image-roots* nil
  "The (primary exact-version minimum) requirements of a private solve.")

(defun fetch-configs-batch (pairs registries)
  "Batch configs only across packages with the same permitted registries."
  (if *image-roots*
      (let ((groups nil))
        (dolist (pair pairs)
          (let* ((name (car pair))
                 (allowed (allowed-registries name registries)))
            (unless allowed
              (error 'dependency-resolution-error
                     :message (format nil "No permitted OCI registry for ~a" name)))
            (let ((group (assoc allowed groups :test #'equal)))
              (if group
                  (push pair (cdr group))
                  (push (list allowed pair) groups)))))
        (loop for (allowed . group) in groups
              do (fetch-config-group (nreverse group) allowed)))
      (fetch-config-group pairs registries)))

(defun fetch-config (name version registries)
  "Fetch config blob for NAME at VERSION. Cached."
  (fetch-configs-batch (list (cons name version)) registries)
  (let ((config (cache-get #'resolution-cache-configs (cons (oci-package-name name) version))))
    (unless (eq config :none) config)))

;;; Universe gathering, lazily and newest first
;;;
;;; The universe is name → list of (version . config-or-nil), newest first.
;;; Eagerly it held every published version of every reachable package, each
;;; config fetched one request at a time: minutes for a project with a deep
;;; tree of often-released packages. Now each package starts with one
;;; candidate, its newest acceptable version; only when the formula is
;;; unsatisfiable are older versions of the packages in the conflict added
;;; and the formula solved again. Every dependency constraint is a minimum,
;;; so the newest version satisfies whatever an older one does, and the
;;; widening is needed only around exact versions (the root's, the installed
;;; pins). A package's KNOWN versions (every version it has, or its pin)
;;; decide, as before, whether a constraint can be met at all.
;;;
;;; An installed package is pinned at its installed version only while that
;;; version meets every minimum asked of it. A dependent asking for more (a
;;; new cl-stack-snappy needing compression-protocol 0.4.0 over an installed
;;; 0.3.0) releases the pin: the package is looked up like any other and the
;;; plan upgrades it (#149). A minimum that no version meets, in the registry
;;; or in a copy ASDF finds, forbids the dependent version: resolution fails
;;; rather than plan an image that cannot load.

(defstruct (pkg-state (:constructor make-pkg-state (name known cands &optional pin)))
  name
  known                                 ; versions that exist, newest first
  cands                                 ; versions that may be loaded, newest first
  pin                                   ; the installed version it is held at, or NIL
  (entries nil))                        ; loaded (version . config), newest first

(defun newest-first (versions)
  (sort (copy-list versions) (lambda (a b) (version< b a))))

(defun version-satisfies-p (installed-version required-version)
  "Check if INSTALLED-VERSION satisfies REQUIRED-VERSION constraint.
   Uses asdf:version-satisfies when available, falls back to string>=."
  (handler-case
      (asdf:version-satisfies installed-version required-version)
    (error () (string>= installed-version required-version))))

(defun satisfying (versions constraint)
  (if constraint
      (remove-if-not (lambda (v) (version-satisfies-p v constraint)) versions)
      versions))

(defun entry-deps (entry)
  "Dependency specs of a universe ENTRY's config."
  (let ((config (cdr entry)))
    (and config (config-deps config))))

(defun universe-table (states)
  (let ((universe (make-hash-table :test 'equal)))
    (maphash (lambda (name state)
               (when (pkg-state-entries state)
                 (setf (gethash name universe) (pkg-state-entries state))))
             states)
    universe))

(defun package-floor (states name)
  "The lowest minimum version any loaded dependent asks of NAME: a version
   below it can satisfy no dependent. NIL when some dependent asks for any."
  (let ((floor nil) (seen nil))
    (block scan
      (maphash (lambda (dependent state)
                 (declare (ignore dependent))
                 (dolist (entry (pkg-state-entries state))
                   (dolist (dep (entry-deps entry))
                     (when (string= name (asdf-primary-system-name (dep-name dep)))
                       (let ((min (dep-version dep)))
                         (unless min
                           (setf floor nil seen t)
                           (return-from scan))
                         (when (or (not seen) (version< min floor))
                           (setf floor min seen t)))))))
               states))
    floor))

(defun unloaded-candidates (state &optional constraint)
  (let ((loaded (mapcar #'car (pkg-state-entries state))))
    (satisfying (remove-if (lambda (v) (member v loaded :test #'string=))
                           (pkg-state-cands state))
                constraint)))

(defun load-versions (plan registries)
  "Fetch the configs of PLAN ((state . versions) ...) and add them to the
   states' entries, keeping newest first. Returns the new entries."
  (fetch-configs-batch (loop for (state . versions) in plan
                             nconc (mapcar (lambda (v) (cons (pkg-state-name state) v))
                                           versions))
                       registries)
  (let ((added nil))
    (loop for (state . versions) in plan
          do (dolist (v versions)
               (let ((entry (cons v (fetch-config (pkg-state-name state) v registries))))
                 (push entry added)
                 (push entry (pkg-state-entries state))))
             (setf (pkg-state-entries state)
                   (sort (pkg-state-entries state)
                         (lambda (a b) (version< (car b) (car a))))))
    (nreverse added)))

(defun entry-dependency-requests (name entries)
  "(package . minimum) for every dependency of ENTRIES of package NAME.
   A system that ships with the Lisp or with ASDF (uiop, asdf, SBCL contribs:
   IMPLEMENTATION-SYSTEM-P) is no request: the registries never have it, and
   with a minimum, as in dexador's (:version \"uiop\" \"3.1.1\"), it used to
   enter the plan at that version and fail the pull (#171).
   Signals DEPENDENCY-RESOLUTION-ERROR for a dependency source policy denies."
  (let ((requests nil))
    (dolist (entry entries (nreverse requests))
      (dolist (dep (entry-deps entry))
        (let* ((dn (dep-name dep))
               (primary (request-primary dn))
               (builtin (or (implementation-system-p dn) (implementation-system-p primary))))
          (when (if *image-roots*
                    (and (not builtin) (not (and (oci-allowed-p dn) (oci-allowed-p primary))))
                    (system-denied-p dn))
            (error 'dependency-resolution-error
                   :message (format nil "~a depends on ~a which is denied by source policy"
                                    name dn)))
          (unless builtin
            (push (cons primary (dep-version dep)) requests)))))))

(defun pin-meets-p (pin minimum)
  (or (null minimum) (version-satisfies-p pin minimum)))

(defun installed-pin (name requests installed force)
  "The installed version of NAME to hold it at: it meets every minimum
   REQUESTS ((name . minimum) ...) ask of NAME. NIL when FORCE, when NAME is
   not installed, or when a request asks for more."
  (let ((pin (and (not force) (cdr (assoc name installed :test #'string=)))))
    (and pin
         (every (lambda (r)
                  (or (string/= name (car r)) (pin-meets-p pin (cdr r))))
                requests)
         pin)))

(defun outgrown-pins (states requests)
  "((state . minimum) ...): the pinned states of STATES that a request in
   REQUESTS asks more of than the pin, each once, with its highest minimum."
  (let ((out nil))
    (dolist (r requests (nreverse out))
      (let ((state (gethash (car r) states)))
        (when (and state (pkg-state-pin state)
                   (not (pin-meets-p (pkg-state-pin state) (cdr r))))
          (let ((old (assoc state out)))
            (cond ((null old) (push (cons state (cdr r)) out))
                  ((version< (cdr old) (cdr r)) (setf (cdr old) (cdr r))))))))))

(defun release-pin (state minimum registries)
  "Let STATE, pinned at its installed version, take any version: KNOWN
   becomes every version the registries have (and the installed one).
   Returns the versions to load: the newest that meets MINIMUM, or none."
  (let* ((pin (pkg-state-pin state))
         (known (newest-first
                 (adjoin pin (fetch-available-versions (pkg-state-name state) registries)
                         :test #'string=))))
    (msg "~&; cl-repo: installed ~a ~a is below the ~a a dependent needs; resolving it again~%"
         (pkg-state-name state) pin minimum)
    (setf (pkg-state-pin state) nil
          (pkg-state-known state) known
          (pkg-state-cands state) known)
    (let ((newest (first (unloaded-candidates state minimum))))
      (and newest (list newest)))))

(defun alias-mount-p (name version registries)
  "True when NAME:VERSION holds another package's image: an alias mount
   (cl-repository#287). A tree installed from one before the packager fix
   (avro-protocol 0.1.2 = schema-protocol-avro) is not NAME's release."
  (let ((config (fetch-config name version registries)))
    (and (typep config 'cl-system-config)
         (config-system-name config)
         (string/= (oci-package-name (config-system-name config))
                   (oci-package-name name)))))

(defun own-image-p (name version registries)
  "True when NAME:VERSION's config is readable and names NAME's own package."
  (let ((config (fetch-config name version registries)))
    (and (typep config 'cl-system-config)
         (config-system-name config)
         (string= (oci-package-name (config-system-name config))
                  (oci-package-name name)))))

(defun own-installed-pins (names requests installed force registries)
  "((name . pin) ...): the INSTALLED-PIN of each of NAMES that holds NAME's
   own image. The pins' configs are fetched in one batch; a pin that is an
   alias mount (ALIAS-MOUNT-P) is dropped, logged, and NAME resolved again."
  (let ((pins (loop for name in names
                    for pin = (installed-pin name requests installed force)
                    when pin collect (cons name pin))))
    (fetch-configs-batch pins registries)
    (remove-if (lambda (pair)
                 (when (alias-mount-p (car pair) (cdr pair) registries)
                   (msg "~&; cl-repo: installed ~a ~a is another package's image; resolving it again~%"
                        (car pair) (cdr pair))
                   t))
               pins)))

(defun expand-universe (states requests registries installed force)
  "Add the packages of REQUESTS ((name . minimum) ...) and everything they
   reach to STATES, one candidate each, level by level: the version lists of
   a level are fetched in one batch, then the configs of their candidates.
   A request asking more of a pinned package than its installed version
   releases the pin (RELEASE-PIN). An installed alias mount is no pin
   (OWN-INSTALLED-PINS)."
  (loop while requests
        do (let* ((outgrown (outgrown-pins states requests))
                  (fresh (remove-duplicates
                          (remove-if (lambda (r) (gethash (car r) states)) requests)
                          :key #'car :test #'string= :from-end t))
                  (pins (own-installed-pins (mapcar #'car fresh) requests installed force registries)))
             (setf requests nil)
             (fetch-versions-batch
              (nconc (mapcar (lambda (o) (pkg-state-name (car o))) outgrown)
                     (loop for (name) in fresh
                           unless (assoc name pins :test #'string=)
                             collect name))
              registries)
             (let ((plan nil))
               (loop for (state . minimum) in outgrown
                     do (let ((versions (release-pin state minimum registries)))
                          (when versions (push (cons state versions) plan))))
               (loop for (name . minimum) in fresh
                     do (let* ((pinned (cdr (assoc name pins :test #'string=)))
                               (versions (cond (pinned (list pinned))
                                               ((fetch-available-versions name registries))
                                               (minimum (list minimum))))
                               (known (newest-first versions)))
                          (when known
                            (let ((state (make-pkg-state name known known pinned)))
                              (setf (gethash name states) state)
                              ;; the newest that meets this first request; the
                              ;; newest of all when none does
                              (push (cons state
                                          (list (or (first (satisfying known minimum))
                                                    (first known))))
                                    plan)))))
               (dolist (entry-group (group-by-state (load-versions (nreverse plan) registries)
                                                    states))
                 (setf requests (nconc requests
                                       (entry-dependency-requests (car entry-group)
                                                                  (cdr entry-group))))))))
  states)

(defun group-by-state (entries states)
  "((name . entries) ...) for ENTRIES, which are entries of STATES."
  (let ((groups nil))
    (maphash (lambda (name state)
               (let ((mine (remove-if-not (lambda (e) (member e (pkg-state-entries state) :test #'eq))
                                          entries)))
                 (when mine (push (cons name mine) groups))))
             states)
    (sort groups #'string< :key #'car)))

(defun blocked-requirements (states)
  "(dependent-state . (target-state . minimum)) for each loaded version whose
   dependency some known version meets but no loaded version does: the
   clause forbids that version until the target or the dependent widens."
  (let ((blocked nil))
    (maphash
     (lambda (name state)
       (declare (ignore name))
       (dolist (entry (pkg-state-entries state))
         (dolist (dep (entry-deps entry))
           (let* ((target (gethash (asdf-primary-system-name (dep-name dep)) states))
                  (min (dep-version dep)))
             (when (and target
                        (satisfying (pkg-state-known target) min)
                        (null (satisfying (mapcar #'car (pkg-state-entries target)) min)))
               (push (cons state (cons target min)) blocked))))))
     states)
    blocked))

(defun widening-plan (states)
  "Which older versions to load after an unsatisfiable solve: for each
   blocked requirement, the target's versions that meet it and the
   dependent's next older versions, twice as many as are loaded. NIL when
   nothing can be added: the conflict is real."
  (let ((plan nil))
    (flet ((add (state versions)
             (let ((n (max 1 (length (pkg-state-entries state))))
                   (old (assoc state plan)))
               (when versions
                 (let ((take (subseq versions 0 (min n (length versions)))))
                   (if old
                       (setf (cdr old) (union (cdr old) take :test #'string=))
                       (push (cons state take) plan)))))))
      (dolist (b (blocked-requirements states))
        (destructuring-bind (dependent target . min) b
          (add target (unloaded-candidates target min))
          (add dependent (unloaded-candidates
                          dependent (package-floor states (pkg-state-name dependent))))))
      ;; Nothing identifiable: widen every package that can be.
      (unless plan
        (maphash (lambda (name state)
                   (add state (unloaded-candidates state (package-floor states name))))
                 states)))
    (mapcar (lambda (p) (cons (car p) (newest-first (cdr p))))
            (sort plan #'string< :key (lambda (p) (pkg-state-name (car p)))))))

(defun reachable-solution (root-name solution universe)
  "Package names reachable from ROOT-NAME through the versions SOLUTION
   chose. A package reached only through versions it did not choose stays out
   of the plan."
  (let ((chosen (make-hash-table :test 'equal))
        (reached (make-hash-table :test 'equal))
        (queue (if *image-roots* (mapcar #'first *image-roots*) (list root-name))))
    (dolist (binding solution)
      (when (cdr binding)
        (let ((parsed (parse-pkg-var (car binding))))
          (when parsed (push (cdr parsed) (gethash (car parsed) chosen))))))
    (loop while queue
          do (let ((name (pop queue)))
               (unless (gethash name reached)
                 (setf (gethash name reached) t)
                 (dolist (entry (gethash name universe))
                   (when (member (car entry) (gethash name chosen) :test #'string=)
                     (dolist (dep (entry-deps entry))
                       (push (asdf-primary-system-name (dep-name dep)) queue)))))))
    reached))

;;; Eager universe: every version of every reachable package. Kept as the
;;; reference the lazy resolution is tested against.

(defun gather-universe (root-name root-version registries installed &key force)
  "Gather the full package universe reachable from ROOT-NAME.
   Returns hash-table: name -> list of (version . config-or-nil)."
  (let ((universe (make-hash-table :test 'equal))
        (queue (list (cons root-name root-version))))
    (loop while queue do
      (let* ((pair (pop queue))
             (name (car pair))
             (requested-version (cdr pair)))
        (unless (gethash name universe)
          (let* ((pinned (and (not force)
                              (cdr (assoc name installed :test #'string=))))
                 (versions (if pinned
                               (list pinned)
                               (or (fetch-available-versions name registries)
                                   (when requested-version (list requested-version))))))
            (when versions
              (let ((entries nil))
                (dolist (ver versions)
                  (let ((config (fetch-config name ver registries)))
                    (push (cons ver config) entries)
                    (when config
                      (dolist (dep (config-deps config))
                        (let* ((dn (dep-name dep))
                               (pkg (asdf-primary-system-name dn)))
                          (when (system-denied-p dn)
                            (error 'dependency-resolution-error
                                   :message (format nil "~a depends on ~a which is denied by source policy"
                                                    name dn)))
                          (unless (gethash pkg universe)
                            (push (cons pkg (dep-version dep)) queue)))))))
                (setf (gethash name universe) (nreverse entries))))))))
    universe))

;;; Formula building

(defvar *unmet-minimums* nil
  "((dependent version dependency minimum) ...) seen by LOCALLY-MET-P in this
   resolution: a minimum no known version meets, nor a copy ASDF finds.")

(defun locally-met-p (name minimum)
  "True when MINIMUM of NAME, which no version in the registries meets, is met
   by a copy ASDF finds that a fresh image loads too (SYSTEM-SATISFIED-P): an
   unpublished checkout on the source registry. Only then is the requirement
   left to ASDF; otherwise it forbids the dependent version (#149)."
  (or (null minimum)
      (ignore-errors (system-satisfied-p name minimum))))


(defun build-formula (root-name root-version universe installed &key force known)
  "Build SAT formula from the package universe.
   KNOWN: function of a package name → the versions it has, which decide
   whether a constraint can be met at all; default its universe versions."
  (let ((terms nil))
    ;; Root must be true
    (if *image-roots*
        (loop for (name exact minimum) in *image-roots*
              for entries = (gethash name universe)
              for matching = (if exact
                                 (remove-if-not (lambda (entry) (string= exact (car entry))) entries)
                                 entries)
              do (push (sat-or (mapcar #'sat-var
                                       (matching-versions matching name minimum)))
                       terms))
        (push (sat-var (pkg-var root-name root-version)) terms))
    ;; Pin installed systems (INSTALLED: the pins that hold)
    (unless force
      (dolist (pair installed)
        (let* ((name (car pair))
               (version (cdr pair))
               (entries (gethash name universe)))
          (when entries
            (push (sat-var (pkg-var name version)) terms)))))
    ;; For each package in universe
    (maphash
     (lambda (name entries)
       (let ((all-vars (mapcar (lambda (e) (pkg-var name (car e))) entries)))
         ;; Mutual exclusion: at most one version
         (loop for (v1 . rest) on all-vars
               do (dolist (v2 rest)
                    (push (sat-not (sat-and (list (sat-var v1) (sat-var v2)))) terms)))
         ;; Dependency implications
         (dolist (entry entries)
           (let* ((ver (car entry))
                  (config (cdr entry))
                  (entry-var (pkg-var name ver)))
             ;; An unreadable config is not evidence that a package has no dependencies.
             (when (and *image-roots* (not config))
               (push (sat-not (sat-var entry-var)) terms))
             (when config
               (dolist (dep (config-deps config))
                 (let* ((dn (asdf-primary-system-name (dep-name dep)))
                        (dv (dep-version dep))
                        (dep-entries (gethash dn universe)))
                   (when (if *image-roots*
                             (not (or (implementation-system-p (dep-name dep))
                                      (implementation-system-p dn)))
                             (and dep-entries
                                  (or (satisfying (if known
                                                      (funcall known dn)
                                                      (mapcar #'car dep-entries))
                                                  dv)
                                      (and (not (locally-met-p dn dv))
                                           ;; No version meets DV anywhere: the
                                           ;; OR is empty and forbids ENTRY-VAR.
                                           (pushnew (list name ver dn dv) *unmet-minimums*
                                                    :test #'equal)))))
                     (push (sat-imply (sat-var entry-var)
                                      (sat-or (mapcar #'sat-var
                                                      (matching-versions dep-entries dn dv))))
                           terms)))))))))
     universe)
    (sat-and terms)))


(defun matching-versions (entries dep-name version-constraint)
  "Return list of pkg-var strings for versions of DEP-NAME that satisfy VERSION-CONSTRAINT."
  (let ((result nil))
    (dolist (entry entries)
      (let ((ver (car entry)))
        (when (or (null version-constraint)
                  (version-satisfies-p ver version-constraint))
          (push (pkg-var dep-name ver) result))))
    (nreverse result)))

;;; Missing dependency detection

(defun find-missing-deps (universe &optional reached)
  "Return list of dep names referenced in configs but absent from UNIVERSE and ASDF.
   REACHED (a table of package names) limits the configs looked at."
  (let ((missing nil))
    (maphash (lambda (name entries)
               (when (or (null reached) (gethash name reached))
                 (dolist (entry entries)
                   (let ((config (cdr entry)))
                     (when config
                       (dolist (dep (config-deps config))
                         (let* ((dn (dep-name dep))
                                (pkg (asdf-primary-system-name dn)))
                           (unless (or (gethash pkg universe)
                                       (implementation-system-p dn)
                                       (implementation-system-p pkg)
                                       (asdf:find-system dn nil)
                                       (asdf:find-system pkg nil))
                             (pushnew dn missing :test #'string=)))))))))
             universe)
    missing))

;;; Main entry point

(defun held-pins (root-name root-pin installed states)
  "The pairs of INSTALLED still held at their installed version: the root's
   ROOT-PIN, and each package whose pin no dependent outgrew."
  (loop for pair in installed
        for (name . version) = pair
        for state = (gethash name states)
        when (if (string= name root-name)
                 (equal version root-pin)
                 (and state (equal version (pkg-state-pin state))))
          collect pair))

(defun seed-image-roots (states registries installed)
  "Load exact requests as single candidates. Let other roots participate
   in normal pinning and upgrades, including requirements between roots."
  (let ((fixed nil)
        (requests nil))
    (loop for (name exact minimum) in *image-roots*
          do (push (cons name minimum) requests)
             (when (and exact (not (gethash name states)))
               (let ((state (make-pkg-state name (list exact) (list exact))))
                 (setf (gethash name states) state)
                 (push (list state exact) fixed))))
    (dolist (group (group-by-state (load-versions fixed registries) states))
      (setf requests (nconc requests (entry-dependency-requests (car group) (cdr group)))))
    (expand-universe states requests registries installed nil)))

(defun solve-lazily (root-name root-version registries installed force)
  "Solve newest first, widening around conflicts. Returns
   (values solution universe), SOLUTION NIL when unsatisfiable."
  (let* ((states (make-hash-table :test 'equal))
         (installed-root (and (not force) (cdr (assoc root-name installed :test #'string=))))
         ;; An installed root is kept only at the version asked for: a
         ;; caller re-resolves an installed root because it is too old.
         (pinned (and installed-root (string= installed-root root-version) installed-root)))
    (if *image-roots*
        (seed-image-roots states registries installed)
        ;; The root is wanted at ROOT-VERSION exactly; its other versions only
        ;; tell a dependent asking for more that it can exist, which forbids that
        ;; dependent's version.
        (let* ((known (newest-first
                       (if pinned
                           (list pinned)
                           (adjoin root-version (fetch-available-versions root-name registries)
                                   :test #'string=))))
               (state (make-pkg-state root-name known (list (or pinned root-version)))))
          (setf (gethash root-name states) state)
          (expand-universe states
                           (entry-dependency-requests
                            root-name (load-versions (list (list state (or pinned root-version)))
                                                     registries))
                           registries installed force)))
    (loop
      (let* ((universe (universe-table states))
             (solution (sat-solve
                        (build-formula root-name root-version universe
                                       (unless *image-roots*
                                         (held-pins root-name pinned installed states))
                                       :force force
                                       :known (lambda (name)
                                                (let ((s (gethash name states)))
                                                  (and s (pkg-state-known s))))))))
        (when solution
          (return (values solution universe)))
        (let ((plan (widening-plan states)))
          (unless plan
            (return (values nil universe)))
          (let ((added (load-versions plan registries)))
            (expand-universe states
                             (loop for (name . entries) in (group-by-state added states)
                                   nconc (entry-dependency-requests name entries))
                             registries installed force)))))))

(defun selected-packages (solution reached)
  "True version bindings on paths from the requested roots."
  (loop for (var . true) in solution
        for pair = (and true (parse-pkg-var var))
        when (and pair (gethash (car pair) reached))
          collect pair))

(defun build-image-plan (requirements registries)
  "Resolve (name exact-version minimum) REQUIREMENTS together. Return each
   reached package, its version and its permitted registries, even on a warm store."
  (when requirements
    (ensure-http-backend)
    (let* ((*image-secondaries* (make-hash-table :test 'equal))
           (*image-roots* (loop for (name . constraint) in requirements
                                collect (cons (request-primary name) constraint)))
           (*resolution-cache* (make-resolution-cache)))
      (multiple-value-bind (solution universe)
          (solve-lazily nil nil registries (scan-installed-systems) nil)
        (unless solution
          (error 'dependency-resolution-error
                 :message (format nil "No complete private OCI solution for ~s" requirements)))
        (let ((reached (reachable-solution nil solution universe)))
          (loop for (name . tag) in (selected-packages solution reached)
                for allowed = (allowed-registries name registries)
                unless allowed
                  do (error 'dependency-resolution-error
                            :message (format nil "No permitted OCI registry for ~a" name))
                collect (list name tag allowed)))))))

(defun hinted-closure (names hints)
  "NAMES and what HINTS (DEPENDENCY-HINTS) say they reach."
  (let ((seen (make-hash-table :test 'equal))
        (queue (mapcar #'asdf-primary-system-name names)))
    (loop while queue
          do (let ((name (pop queue)))
               (unless (gethash name seen)
                 (setf (gethash name seen) t)
                 (dolist (dep (gethash name hints))
                   (push (asdf-primary-system-name dep) queue)))))
    (loop for name being the hash-keys of seen collect name)))

(defun note-dependency-hints (hints)
  "Add the dependencies of the configs this operation read to HINTS, and store
   them when that changes something."
  (let ((changed nil))
    (loop for (name) being the hash-keys of (resolution-cache-configs *resolution-cache*) using (hash-value config)
          when (typep config 'cl-system-config)
            do (let ((deps (sort (remove-duplicates (mapcar #'dep-name (config-deps config)) :test #'string=)
                                 #'string<))
                     (key (or (config-system-name config) name)))
                 (unless (and (nth-value 1 (gethash key hints)) (equal deps (gethash key hints)))
                   (setf (gethash key hints) deps
                         changed t))))
    (when changed (store-dependency-hints hints))))

(defun prefetch-resolution (requests registries &key force)
  "Read into the resolution cache what resolving REQUESTS ((name . minimum)
   ...) reads from REGISTRIES, for all of them together: the tag lists and
   the configs of every package they reach, level by level, each level one
   batch (EXPAND-UNIVERSE). Resolved one after another, each root pays the
   round trips of its own levels: the 13 roots of one walk took 44 s of a
   121 s install (#579). The packages they reached last time are asked for
   first, all at once (HINTED-CLOSURE, #638): the levels then find them
   read. Answers nothing: a lookup that fails is left to
   the resolution, which reports it. Does nothing without a resolution
   cache in effect."
  (when (and *resolution-cache* requests)
    (ignore-errors
      (ensure-http-backend)
      (let ((hints (dependency-hints)))
        (prefetch-versions (hinted-closure (mapcar #'car requests) hints) registries)
        (expand-universe (make-hash-table :test 'equal)
                         (loop for (name . minimum) in requests
                               collect (cons (asdf-primary-system-name name) minimum))
                         registries (scan-installed-systems) force)
        (note-dependency-hints hints)))
    nil))

(defun prefetch-versions (names registries)
  "Read into the resolution cache the version lists of the packages of NAMES,
   in a few batches, and what choosing among them reads. A resolution that
   finds them there asks nothing level by level (#638). NAMES may hold more
   than it needs. Answers nothing: a lookup that fails is left to the
   resolution, which reports it."
  (when (and *resolution-cache* (eq *version-lister* 'registry-versions))
    (let ((jobs (loop for name in (remove-duplicates (mapcar #'asdf-primary-system-name names)
                                                     :key #'oci-package-name :test #'string=)
                      unless (implementation-system-p name)
                        collect (cons name (allowed-registries name registries)))))
      (when (rest jobs)
        (prefetch-tag-lists jobs)
        (prefetch-anchors jobs)
        (prefetch-newest-configs jobs))))
  (values))

(defun build-install-plan (root-name root-version registries &key force)
  "Build a complete install plan for ROOT-NAME.
   ROOT-VERSION: specific version string or :latest (auto-discover).
   Returns (values plan missing-deps) where plan is alist ((name . version) ...)
   and missing-deps is a list of dep names not found in any registry or ASDF.
   Signals dependency-resolution-error on failure.
   Registry answers are cached for the enclosing WITH-RESOLUTION-CACHE."
  (with-resolution-cache ()
    (ensure-http-backend)
    (setf root-name (asdf-primary-system-name root-name))
    ;; Resolve :latest to actual version
    ;; the string \"latest\" too: for a package published at commit tags it
    ;; is the system-name anchor, never a version the solver knows (#269)
    (when (or (null root-version)
              (eq root-version :latest)
              (and (stringp root-version) (string-equal root-version "latest")))
      (let ((versions (fetch-available-versions root-name registries)))
        (unless versions
          (error 'dependency-resolution-error
                 :message (format nil "~a not found in any registry" root-name)))
        (setf root-version (select-preferred-version versions))))
    (let ((installed (scan-installed-systems))
          (*unmet-minimums* nil))
      (multiple-value-bind (solution universe)
          (solve-lazily root-name root-version registries installed force)
        (unless solution
          (error 'dependency-resolution-error
                 :message (format nil "Cannot satisfy dependencies for ~a ~a~:[~; (conflicts with installed systems; try :force t)~]~:{; ~a ~a needs ~a ~a, which no registry has~}"
                                  root-name root-version (and (not force) installed t)
                                  (reverse *unmet-minimums*))))
        (let ((reached (reachable-solution root-name solution universe)))
          (values (loop for (name . version) in (selected-packages solution reached)
                        unless (and (not force)
                                    (member version (installed-versions name) :test #'string=))
                          collect (cons name version))
                  (find-missing-deps universe reached)))))))
