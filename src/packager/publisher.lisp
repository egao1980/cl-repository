(defpackage :cl-repository-packager/publisher
  (:use :cl)
  (:import-from :cl-oci/runtime #:*quiet* #:*dry-run* #:msg)
  (:import-from :cl-oci-client/registry #:registry #:make-registry)
  (:import-from :cl-oci-client/push
                #:push-blob-check-and-push #:push-manifest #:mount-blob)
  (:import-from :cl-oci-client/pull #:pull-manifest #:pull-manifest-raw #:*pull-cache*)
  (:import-from :cl-oci-client/conditions #:registry-error #:not-found-error #:auth-error
                #:registry-transport-error)
  (:import-from :cl-oci/media-types
                #:+oci-image-manifest-v1+ #:+oci-image-index-v1+
                #:+oci-empty-config+ #:+cl-namespace-root-v1+
                #:+cl-system-name-anchor-v1+ #:+cl-system-name-config-v1+
                #:+cl-system-artifact-type+)
  (:import-from :cl-oci/annotations
                #:+ann-version+ #:+ann-title+ #:+ann-description+
                #:+cl-system-name+ #:+cl-alias-for+ #:+cl-provides+
                #:+cl-depends-on+ #:+cl-depends-on-versioned+)
  (:import-from :cl-oci/descriptor #:make-descriptor #:descriptor-digest
                #:descriptor-size #:descriptor-annotations)
  (:import-from :cl-oci/digest #:parse-digest #:format-digest #:compute-digest)
  (:import-from :cl-oci/manifest #:manifest #:manifest-layers #:manifest-annotations)
  (:import-from :cl-oci/config #:+role-source+)
  (:import-from :cl-oci/system-names #:oci-package-name #:slash-system-name-p)
  (:import-from :cl-repository-packager/build-matrix
                #:build-package #:package-spec-overlays #:overlay-key
                #:build-result #:build-result-index-json #:build-result-index-digest
                #:build-result-blobs #:build-result-manifests
                #:overlay-result #:overlay-result-blobs #:overlay-result-manifest
                #:package-spec #:package-spec-name #:package-spec-version
                #:package-spec-source-dir
                #:package-spec-provides #:package-spec-depends-on
                #:package-spec-description)
  (:import-from :cl-repository-packager/manifest-builder
                #:built-manifest #:built-manifest-json #:built-manifest-digest
                #:built-manifest-descriptor
                #:build-anchor-manifest #:build-image-index)
  (:import-from :cl-repository-packager/layer-builder
                #:layer-result #:layer-result-digest #:layer-result-size
                #:layer-result-role #:layer-result-title #:check-source-launchers)
  (:import-from :cl-oci/image-index #:image-index #:image-index-manifests
                #:image-index-annotations)
  (:import-from :babel #:string-to-octets)
  (:import-from :yason)
  (:export #:publish-package
           #:publish-full-package
           #:publish-overlay
           #:publish-system-name-anchors
           #:system-name-anchor-targets
           #:anchor-should-move-p
           #:fetch-source-layer-info
           #:spec-canonical-name
           #:spec-provides
           #:alias-tag-decision
           #:*force-aliases*))
(in-package :cl-repository-packager/publisher)

(defvar *force-aliases* nil
  "When true, PUBLISH-PACKAGE mounts its image under a provided name's tag
   even when that tag holds a third package (cl-repository#287). It never
   overwrites the provided name's own release. The environment variable
   CL_REPO_FORCE_ALIASES=1 has the same effect.")

(defun spec-canonical-name (spec)
  "The package's primary name: PACKAGE-SPEC-NAME when it is one of the
   provided non-slash names, else the first provided name. A caller that
   reorders provides (REMOVE-DUPLICATES keeps the last copy) does not move
   the primary to another repository (cl-repository#287)."
  (let ((name (package-spec-name spec))
        (provides (package-spec-provides spec)))
    (cond ((null provides) name)
          ((and name (not (slash-system-name-p name))
                (member name provides :test #'string=))
           name)
          (t (first provides)))))

(defun spec-provides (spec)
  "Provided names of SPEC with the canonical name first."
  (let ((canonical (spec-canonical-name spec))
        (provides (or (package-spec-provides spec)
                      (list (package-spec-name spec)))))
    (cons canonical (remove canonical provides :test #'string=))))

(defun %env-true-p (name)
  (let ((v (uiop:getenv name)))
    (and v (member (string-downcase v) '("1" "true" "yes") :test #'string=))))

(defun existing-tag-title (registry repo tag)
  "What REPO:TAG holds now. Returns (values STATE TITLE): STATE :ABSENT when
   the registry has no such tag (404, or the 401/403 GHCR answers for a
   repository that does not exist), :PRESENT with the image's
   org.opencontainers.image.title (NIL when it has none), or :UNKNOWN when
   the registry could not be asked."
  (handler-case
      (let ((*pull-cache* nil))
        (let* ((body (pull-manifest-raw registry repo tag))
               (json (yason:parse (etypecase body
                                    (string body)
                                    ((vector (unsigned-byte 8))
                                     (babel:octets-to-string body :encoding :utf-8)))))
               (ann (and (hash-table-p json) (gethash "annotations" json))))
          (values :present (and (hash-table-p ann) (gethash +ann-title+ ann)))))
    ((or not-found-error auth-error) () (values :absent nil))
    ((or registry-error registry-transport-error) () (values :unknown nil))))

(defun alias-tag-decision (state title canonical secondary &key force)
  "Whether a publish of CANONICAL may push its tag into SECONDARY's repo,
   given what that tag holds (STATE and TITLE from EXISTING-TAG-TITLE).
   Returns :PUSH, or :SKIP and a reason string. The secondary's own release
   (TITLE = SECONDARY) is never overwritten; another package's image, an
   untitled image or an unreadable tag is skipped unless FORCE."
  (cond ((eq state :absent) :push)
        ((and (eq state :present) title (string= title canonical)) :push)
        ((and (eq state :present) title (string= title secondary))
         (values :skip (format nil "it is ~a's own release" secondary)))
        (force :push)
        ((eq state :present)
         (values :skip (if title
                           (format nil "it holds the ~a package" title)
                           "it holds an image with no title annotation")))
        (t (values :skip "the registry did not say what it holds"))))

(defun published-index (registry repo tag)
  "Read the tag once, bypassing the pull cache. Return its index and exact digest."
  (let ((*pull-cache* nil))
    (multiple-value-bind (body status headers) (pull-manifest-raw registry repo tag)
      (declare (ignore status))
      (let ((index (cl-oci-client/pull:parse-manifest-body body headers)))
        (unless (typep index 'image-index)
          (error "~a:~a is not an image index." repo tag))
        (values index (format-digest (compute-digest
                                      (if (stringp body)
                                          (string-to-octets body :encoding :utf-8)
                                          body))))))))

(defun extend-release (reg namespace canonical repo tag spec)
  "Return just the additions to an existing release, or its digest if complete."
  (multiple-value-bind (index digest)
      ;; GHCR also answers with an authorization error for an absent repository.
      (handler-case (published-index reg repo tag)
        ((or not-found-error auth-error) () nil))
    (when index
      (let* ((ann (image-index-annotations index))
             (title (and ann (gethash +ann-title+ ann)))
             (old (rest (image-index-manifests index)))
             (missing (remove-if (lambda (overlay)
                                   (find (overlay-key overlay) old :key #'overlay-key :test #'equal))
                                 (package-spec-overlays spec))))
        ;; A canonical publish can take its own tag back from an alias (#287).
        (when (or (null title) (equal title (package-spec-name spec)))
          (when missing
            (let ((result (build-package spec :overlays missing :existing-index index
                                              :source-layer (fetch-source-layer-info
                                                             reg namespace canonical tag :index index))))
              (when (build-result-manifests result)
                (return-from extend-release result))))
          (msg "~&Keeping published ~a:~a (~a)~%" repo tag digest)
          (values nil digest))))))

(defun publish-package (registry namespace tag build-result spec
                        &key skip-catalog skip-existing (force-aliases *force-aliases*) strict third-party)
  "Publish a build result to an OCI registry with multi-system support.
   NIL for BUILD-RESULT builds SPEC on demand. With SKIP-EXISTING keep a
   versioned tag and its source, adding only missing platform overlays (#429).
   STRICT makes missing Windows launchers an error before pushing source.
   THIRD-PARTY exempts the source from this check.
   Pushes full package to primary repo, mounts blobs to secondary repos for
   each non-slash provided system name, creates system-name anchors and referrers.
   Slash secondaries stay in the primary tarball and the provides annotation.
   SPEC is a package-spec for metadata. NAMESPACE is the registry namespace.
   The primary repo is SPEC-CANONICAL-NAME's.
   A secondary repo whose TAG already holds another package is left alone
   with a warning (cl-repository#287); FORCE-ALIASES (or
   CL_REPO_FORCE_ALIASES=1) overrides that, except for the secondary's own
   release, which is never overwritten.
   System-name :latest anchors always go to the package repo (owning-repo token
   can write). SKIP-CATALOG skips only the shared <namespace>/catalog repo
   (cross-repo GITHUB_TOKENs get 403 there)."
  (let* ((provides (spec-provides spec))
         (canonical (first provides))
         (force (or force-aliases (%env-true-p "CL_REPO_FORCE_ALIASES")))
         (skipped '())
         (extending-p nil)
         (primary-repo (format nil "~a/~a" namespace (oci-package-name canonical)))
         (reg (etypecase registry
                (registry registry)
                (string (make-registry registry)))))
    (when (and skip-existing (not *dry-run*) (not (equal tag "latest")))
      (multiple-value-bind (addition digest) (extend-release reg namespace canonical primary-repo tag spec)
        (when digest (return-from publish-package digest))
        (when addition (setf build-result addition extending-p t))))
    ;; A prebuilt package can publish new source too. Only an extension
    ;; reuses the existing release's source layer.
    (unless extending-p
      (let ((dir (handler-case (package-spec-source-dir spec)
                   (unbound-slot () nil))))
        (when dir
          (check-source-launchers dir :strict strict :third-party third-party))))
    (unless build-result (setf build-result (build-package spec)))
    (when *dry-run*
      (msg "~&[dry-run] Would publish ~a:~a (~d blobs, ~d manifests, provides: ~{~a~^, ~})~%"
           primary-repo tag
           (length (build-result-blobs build-result))
           (length (build-result-manifests build-result))
           provides)
      (return-from publish-package (build-result-index-digest build-result)))
    ;; 1. Push all blobs to primary repo
    (msg "~&Publishing ~a:~a...~%" primary-repo tag)
    (dolist (blob-pair (build-result-blobs build-result))
      (let ((digest (car blob-pair))
            (data (cdr blob-pair)))
        (msg "~&  Pushing blob ~a (~d bytes)..." digest (length data))
        (multiple-value-bind (loc status) (push-blob-check-and-push reg primary-repo data digest)
          (declare (ignore loc))
          (msg (if (eq status :exists) " already exists~%" " done~%")))))
    ;; 2. Push each platform manifest to primary repo
    (dolist (bm (build-result-manifests build-result))
      (let ((digest (built-manifest-digest bm)))
        (msg "~&  Pushing manifest ~a..." digest)
        (push-manifest reg primary-repo digest (built-manifest-json bm)
                       :content-type +oci-image-manifest-v1+)
        (msg " done~%")))
    ;; 3. Push image index as the tag
    (msg "~&  Pushing index as ~a:~a..." primary-repo tag)
    (push-manifest reg primary-repo tag (build-result-index-json build-result)
                   :content-type +oci-image-index-v1+)
    (msg " done~%")
    (push-manifest reg primary-repo (build-result-index-digest build-result)
                   (build-result-index-json build-result)
                   :content-type +oci-image-index-v1+)
    (msg "~&  Published primary ~a:~a~%" primary-repo tag)
    ;; 4. Mount blobs + push manifests to secondary repos
    (dolist (secondary (rest provides))
      (if (slash-system-name-p secondary)
          (msg "~&  Skipping secondary repo for ~a (ASDF secondary; lives in ~a)~%"
               secondary primary-repo)
          (let ((sec-repo (format nil "~a/~a" namespace (oci-package-name secondary))))
            (multiple-value-bind (decision reason)
                (multiple-value-bind (state title) (existing-tag-title reg sec-repo tag)
                  (alias-tag-decision state title canonical secondary :force force))
              (cond
                ((eq decision :skip)
                 (push secondary skipped)
                 (msg "~&  Warning: not tagging ~a:~a for ~a: ~a. ~
                       Install ~a from ~a:~a.~%"
                      sec-repo tag canonical reason secondary primary-repo tag))
                (t
                 (msg "~&  Mounting to ~a..." sec-repo)
                 (dolist (blob-pair (build-result-blobs build-result))
                   (mount-blob reg sec-repo (car blob-pair) primary-repo))
                 (dolist (bm (build-result-manifests build-result))
                   (push-manifest reg sec-repo (built-manifest-digest bm) (built-manifest-json bm)
                                  :content-type +oci-image-manifest-v1+))
                 (push-manifest reg sec-repo tag (build-result-index-json build-result)
                                :content-type +oci-image-index-v1+)
                 (push-manifest reg sec-repo (build-result-index-digest build-result)
                                (build-result-index-json build-result)
                                :content-type +oci-image-index-v1+)
                 (msg " done~%")))))))
    ;; 5. System-name :latest lives on the package repo. Always write it.
    ;;    Non-fatal: the versioned tag is already published. A skipped
    ;;    secondary keeps its own :latest.
    (handler-case
        (publish-system-name-anchors reg namespace spec tag :skip skipped)
      (registry-error (e)
        (msg "~&  Warning: system-name anchor publishing failed (~a); package itself is published.~%"
             e)))
    ;; 6. Shared <namespace>/catalog is a different GHCR package. Most
    ;;    repos' GITHUB_TOKENs get 403. skip-catalog skips only this.
    (unless skip-catalog
      (handler-case
          (publish-catalog-entries reg namespace spec tag)
        (registry-error (e)
          (msg "~&  Warning: catalog publishing failed (~a); package itself is published.~%"
               e))))
    (msg "~&Published ~a:~a (digest: ~a, provides: ~{~a~^, ~})~%"
         primary-repo tag (build-result-index-digest build-result) provides)
    (build-result-index-digest build-result)))

(defun publish-full-package (registry-url namespace tag build-result spec
                             &key skip-catalog strict third-party)
  "High-level publish entry point. REGISTRY-URL is a string like \"http://localhost:5050\"."
  (publish-package registry-url namespace tag build-result spec
                   :skip-catalog skip-catalog :strict strict :third-party third-party))

(defun system-name-anchor-targets (namespace spec)
  "Package repos that receive a <repo>:latest system-name anchor.
   Slash secondaries stay in the primary tarball — no extra GHCR repo."
  (let ((provides (or (package-spec-provides spec)
                      (list (package-spec-name spec)))))
    (loop for name in provides
          unless (slash-system-name-p name)
            collect (format nil "~a/~a" namespace (oci-package-name name)))))

(defun publish-system-name-anchors (registry namespace spec tag &key skip)
  "Write <ns>/<system>:latest anchors and provider referrers for SPEC.
   These go to the package repo (writable by the owning-repo token).
   Names in SKIP (secondaries whose tag PUBLISH-PACKAGE left alone) are not
   touched. Does not touch the shared catalog repo."
  (let* ((provides (spec-provides spec))
         (canonical (first provides))
         (version (or (package-spec-version spec) tag)))
    (dolist (system-name provides)
      (unless (or (slash-system-name-p system-name)
                  (member system-name skip :test #'string=))
        (let* ((sys-repo (format nil "~a/~a" namespace (oci-package-name system-name)))
               (anchor-digest (ensure-system-name-anchor registry sys-repo system-name
                                                         canonical version)))
          (push-provider-referrer registry sys-repo anchor-digest spec tag)
          (msg "~&  Wrote ~a:latest~%" sys-repo))))))

(defun publish-catalog-entries (registry namespace spec tag)
  "Write shared <namespace>/catalog root + per-system catalog referrers."
  (let ((provides (spec-provides spec))
        (version (or (package-spec-version spec) tag))
        (root-digest (ensure-root-anchor registry namespace)))
    (dolist (system-name provides)
      (unless (slash-system-name-p system-name)
        (push-catalog-referrer registry namespace root-digest system-name version)))))

(defun publish-overlay (registry namespace system-name tag overlay-result &key skip-existing)
  "Add a platform overlay to an already-published package.
   Pulls the existing Image Index for SYSTEM-NAME:TAG, pushes the overlay blobs
   and manifest, updates the matching overlay descriptor in the index and re-pushes.
   With SKIP-EXISTING leave a matching overlay untouched.
   Returns the new index digest."
  (let* ((repo (format nil "~a/~a" namespace (oci-package-name system-name)))
         (reg (etypecase registry
                (registry registry)
                (string (make-registry registry))))
         (bm (overlay-result-manifest overlay-result)))
    (when *dry-run*
      (msg "~&[dry-run] Would add overlay to ~a:~a (~d blobs)~%"
           repo tag (length (overlay-result-blobs overlay-result)))
      (return-from publish-overlay (built-manifest-digest bm)))
    ;; 1. Pull existing image index
    (msg "~&Adding overlay to ~a:~a...~%" repo tag)
    (multiple-value-bind (existing-index digest) (published-index reg repo tag)
      (let ((key (overlay-key (built-manifest-descriptor bm))))
        (when (and skip-existing
                   (find key (rest (image-index-manifests existing-index)) :key #'overlay-key :test #'equal))
          (msg "~&Keeping existing overlay for ~a:~a (~a)~%" repo tag digest)
          (return-from publish-overlay digest)))
      ;; 2. Push overlay blobs
      (dolist (blob-pair (overlay-result-blobs overlay-result))
        (let ((digest (car blob-pair))
              (data (cdr blob-pair)))
          (msg "~&  Pushing blob ~a (~d bytes)..." digest (length data))
          (multiple-value-bind (loc status) (push-blob-check-and-push reg repo data digest)
            (declare (ignore loc))
            (msg (if (eq status :exists) " already exists~%" " done~%")))))
      ;; 3. Push overlay manifest
      (msg "~&  Pushing overlay manifest ~a..." (built-manifest-digest bm))
      (push-manifest reg repo (built-manifest-digest bm) (built-manifest-json bm)
                     :content-type +oci-image-manifest-v1+)
      (msg " done~%")
      ;; 4. Replace a matching overlay rather than appending a duplicate.
      (let* ((descriptor (built-manifest-descriptor bm))
             ;; The first descriptor is always the universal source, even when
             ;; an unqualified overlay also has no platform, name or implementation.
             (old (image-index-manifests existing-index))
             (retained (remove (overlay-key descriptor) (rest old)
                               :key #'overlay-key :test #'equal))
             (new-descriptors (cons (first old) (append retained (list descriptor))))
             (new-ann (image-index-annotations existing-index)))
        (multiple-value-bind (idx-json idx-digest idx-size)
            (build-image-index new-descriptors :annotations new-ann)
          (declare (ignore idx-size))
          (msg "~&  Pushing updated index as ~a:~a..." repo tag)
          (push-manifest reg repo tag idx-json :content-type +oci-image-index-v1+)
          (push-manifest reg repo idx-digest idx-json :content-type +oci-image-index-v1+)
          (msg " done~%")
          (msg "~&Overlay added to ~a:~a (new index digest: ~a)~%" repo tag idx-digest)
          idx-digest)))))

;;; --- Source layer info for OCI client compatibility ---

(defun fetch-source-layer-info (registry namespace system-name tag &key index)
  "Fetch source layer info from an existing package's universal manifest.
   Returns a LAYER-RESULT with NIL data (blob already in registry) suitable
   for passing to BUILD-OVERLAY :source-layer.
   This enables incremental overlays to include the source layer for standard
   OCI client compatibility (oras pull --platform ... gets all layers)."
  (let* ((repo (format nil "~a/~a" namespace (oci-package-name system-name)))
         (reg (etypecase registry
                (registry registry)
                (string (make-registry registry))))
         (index (or index (pull-manifest reg repo tag))))
    (unless (typep index 'image-index)
      (error "~a:~a is not an Image Index." repo tag))
    ;; Universal manifest is first in index (no platform), all its layers are source.
    (let* ((universal-desc (first (image-index-manifests index)))
           (universal-digest (format-digest (descriptor-digest universal-desc)))
           (universal-manifest (pull-manifest reg repo universal-digest))
           (layer-desc (first (manifest-layers universal-manifest))))
      (when layer-desc
        (make-instance 'layer-result
                       :data nil
                       :digest (format-digest (descriptor-digest layer-desc))
                       :size (descriptor-size layer-desc)
                       :role +role-source+
                       :title (when (descriptor-annotations layer-desc)
                                (gethash +ann-title+ (descriptor-annotations layer-desc))))))))

;;; --- Root anchor ---

(defun catalog-root-repo (namespace)
  "Build the per-project catalog repository path for NAMESPACE."
  (format nil "~a/catalog" namespace))

(defun ensure-root-anchor (registry namespace)
  "Ensure per-project catalog root anchor exists. Returns its digest string."
  (let ((root-repo (catalog-root-repo namespace)))
    (handler-case
        (let ((obj (pull-manifest registry root-repo "latest")))
          (declare (ignore obj))
          ;; Already exists -- HEAD to get digest
          (head-manifest-digest registry root-repo "latest"))
      (registry-error ()
        ;; Create it
        (msg "~&  Creating ~a:latest root anchor...~%" root-repo)
        (multiple-value-bind (bm config-octets config-digest)
            (build-anchor-manifest +cl-namespace-root-v1+)
          (push-blob-check-and-push registry root-repo config-octets config-digest)
          (push-manifest registry root-repo "latest" (built-manifest-json bm)
                         :content-type +oci-image-manifest-v1+)
          (push-manifest registry root-repo (built-manifest-digest bm) (built-manifest-json bm)
                         :content-type +oci-image-manifest-v1+)
          (built-manifest-digest bm))))))

;;; --- System-name anchor ---

(defun anchor-should-move-p (current-version new-version)
  "True when REPO:latest at CURRENT-VERSION may be repointed to NEW-VERSION.
   Publishing an older release (a rebuild of 0.2.0 after 0.2.1) must not move
   :latest backwards. Versions that are not dotted integers compare as unknown,
   and an unknown or missing current version always moves."
  (let ((current (and (stringp current-version) (uiop:parse-version current-version)))
        (new (and (stringp new-version) (uiop:parse-version new-version))))
    (not (and current new (uiop:version< new-version current-version)))))

(defun %current-anchor (registry repo)
  "Version annotation, digest and alias-for of REPO:latest, or NIL when absent."
  (handler-case
      (let ((obj (pull-manifest registry repo "latest")))
        (when (typep obj 'manifest)
          (let ((ann (manifest-annotations obj)))
            (when (hash-table-p ann)
              (values (gethash +ann-version+ ann)
                      (head-manifest-digest registry repo "latest")
                      (gethash +cl-alias-for+ ann))))))
    (registry-error () nil)))

(defun anchor-names-own-release-p (registry repo system-name current current-alias)
  "True when the anchor of REPO (SYSTEM-NAME's repository), at version CURRENT
   with alias-for CURRENT-ALIAS, names SYSTEM-NAME's own release: alias-for
   is SYSTEM-NAME and REPO:CURRENT holds SYSTEM-NAME's image. An anchor
   written before cl-repository#288 said alias-for blackboard-protocol,
   version 0.3.0, and blackboard-protocol:0.3.0 was capability-protocol's
   alias mount (#291)."
  (and current current-alias
       (string= (oci-package-name current-alias) (oci-package-name system-name))
       (multiple-value-bind (state title) (existing-tag-title registry repo current)
         (and (eq state :present) title
              (string= (oci-package-name title) (oci-package-name system-name))))))

(defun ensure-system-name-anchor (registry repo system-name canonical-name version)
  "Create/update system-name anchor at REPO:latest. Returns anchor digest.
   The anchor's alias-for is the OCI repository name of CANONICAL-NAME
   (OCI-PACKAGE-NAME: http2/core → http2, cl+ssl → cl-plus-ssl), which the
   client reads as a repository (#291).
   An own publish (SYSTEM-NAME = CANONICAL-NAME) leaves :latest alone only
   when it names a newer own release; an anchor naming another package's
   newer version is repointed (#291). A provider's publish leaves :latest
   alone when it names a newer version, or the secondary's own release
   (cl-repository#287). The digest of a kept anchor is returned (the
   provider referrer for VERSION still hangs off it)."
  (multiple-value-bind (current current-digest current-alias) (%current-anchor registry repo)
    (let ((own-publish (string= system-name canonical-name)))
      (when (and current current-digest (not (anchor-should-move-p current version))
                 (or (not own-publish)
                     (anchor-names-own-release-p registry repo system-name current current-alias)))
        (msg "~&  Keeping ~a:latest at ~a (publishing older ~a)~%" repo current version)
        (return-from ensure-system-name-anchor current-digest))
      (when (and current-digest (not own-publish)
                 (anchor-names-own-release-p registry repo system-name current current-alias))
        (msg "~&  Keeping ~a:latest (it names ~a's own release)~%" repo system-name)
        (return-from ensure-system-name-anchor current-digest))))
  (let* ((config-ht (make-hash-table :test 'equal))
         (_ (progn
              (setf (gethash "system-name" config-ht) system-name)
              (setf (gethash "alias-for" config-ht) (oci-package-name canonical-name))
              (setf (gethash "version" config-ht) version)))
         (config-json (with-output-to-string (s) (yason:encode config-ht s)))
         (config-octets (babel:string-to-octets config-json :encoding :utf-8))
         (ann (make-hash-table :test 'equal)))
    (declare (ignore _))
    (setf (gethash +cl-system-name+ ann) system-name)
    (setf (gethash +cl-alias-for+ ann) (oci-package-name canonical-name))
    (setf (gethash +ann-version+ ann) version)
    (multiple-value-bind (bm cfg-octets cfg-digest)
        (build-anchor-manifest +cl-system-name-anchor-v1+
                               :annotations ann
                               :config-data config-octets)
      (declare (ignore cfg-octets))
      (push-blob-check-and-push registry repo config-octets cfg-digest)
      (push-manifest registry repo "latest" (built-manifest-json bm)
                     :content-type +oci-image-manifest-v1+)
      (push-manifest registry repo (built-manifest-digest bm) (built-manifest-json bm)
                     :content-type +oci-image-manifest-v1+)
      (built-manifest-digest bm))))

;;; --- Referrers ---

(defun push-provider-referrer (registry repo anchor-digest spec tag)
  "Push a provider referrer into REPO with subject = anchor-digest."
  (let ((ann (make-hash-table :test 'equal))
        (subject-desc (make-descriptor :media-type +oci-image-manifest-v1+
                                       :digest (parse-digest anchor-digest)
                                       :size 0)))
    (setf (gethash +cl-system-name+ ann) (package-spec-name spec))
    (setf (gethash +ann-version+ ann) (or (package-spec-version spec) tag))
    (when (package-spec-provides spec)
      (setf (gethash +cl-provides+ ann)
            (format nil "~{~a~^,~}" (package-spec-provides spec))))
    (when (package-spec-depends-on spec)
      (setf (gethash +cl-depends-on+ ann)
            (format nil "~{~a~^,~}" (mapcar #'dep-name-string (package-spec-depends-on spec)))))
    (when (package-spec-description spec)
      (setf (gethash +ann-description+ ann) (package-spec-description spec)))
    (multiple-value-bind (bm config-octets config-digest)
        (build-anchor-manifest +cl-system-artifact-type+
                               :annotations ann
                               :subject subject-desc)
      (push-blob-check-and-push registry repo config-octets config-digest)
      (push-manifest registry repo (built-manifest-digest bm) (built-manifest-json bm)
                     :content-type +oci-image-manifest-v1+))))

(defun push-catalog-referrer (registry namespace root-digest system-name version)
  "Push a catalog referrer into the per-project catalog repo."
  (let* ((root-repo (catalog-root-repo namespace))
         (ann (make-hash-table :test 'equal))
         (subject-desc (make-descriptor :media-type +oci-image-manifest-v1+
                                        :digest (parse-digest root-digest)
                                        :size 0)))
    (setf (gethash +cl-system-name+ ann) system-name)
    (setf (gethash +ann-version+ ann) version)
    (multiple-value-bind (bm config-octets config-digest)
        (build-anchor-manifest +cl-system-name-anchor-v1+
                               :annotations ann
                               :subject subject-desc)
      (push-blob-check-and-push registry root-repo config-octets config-digest)
      (push-manifest registry root-repo (built-manifest-digest bm) (built-manifest-json bm)
                     :content-type +oci-image-manifest-v1+))))

;;; --- Helpers ---

(defun head-manifest-digest (registry repository reference)
  "HEAD a manifest and return its digest string."
  (handler-case
      (multiple-value-bind (body status headers)
          (cl-oci-client/registry:registry-request registry :head
                            (format nil "/v2/~a/manifests/~a" repository reference)
                            :accept +oci-image-manifest-v1+)
        (declare (ignore body status))
        (gethash "docker-content-digest" headers))
    (registry-error () nil)))

(defun dep-name-string (dep)
  "Extract dependency name as string from a string, a (name . version) cons or
   a (:feature expr dep)."
  (etypecase dep
    (string dep)
    (cons (cl-oci/config:dependency-name dep))
    (symbol (string-downcase (symbol-name dep)))))
