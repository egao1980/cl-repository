(defpackage :cl-repository-client/sync-lock
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg)
  (:import-from :cl-oci/system-names #:oci-package-name)
  (:import-from :cl-repository-client/registry-auth #:pull-registry)
  (:import-from :cl-oci-client/pull #:head-manifest #:*pull-cache* #:*default-accept*)
  (:import-from :cl-oci-client/registry #:registry-request-batch #:registry-url)
  (:import-from :cl-oci-client/conditions #:registry-error #:registry-transport-error
                #:not-found-error #:credentials-rejected)
  (:import-from :cl-repository-client/installer
                #:systems-root #:system-install-path #:install-system #:installed-package
                #:install-result-path #:install-result-name #:install-result-version
                #:install-result-index-digest #:install-result-source-digest
                #:install-result-overlay-digest #:install-result-overlay-digests
                #:install-result-registry-url #:provides-link-target #:installed-index-digest
                #:*replace-install* #:install-swap-failed
                #:client-tree-package #:split-package-directory)
  (:import-from :cl-repository-client/lockfile
                #:lockfile-entry #:lockfile-path #:read-lockfile-inputs
                #:lockfile-entry-system #:lockfile-entry-version
                #:lockfile-entry-index-digest #:lockfile-entry-registry
                #:lockfile-entry-client-tree)
  (:import-from :cl-repository-client/protected-systems #:implementation-system-p)
  (:import-from :cl-repository-client/asdf-integration #:registry-search
                #:running-client-directories)
  (:import-from :cl-repository-client/integrity #:load-manifest)
  (:import-from :cl-repository-client/lookups #:looking-up)
  (:import-from :cl-repository-client/dep-satisfy #:asd-form-version #:asd-defsystem-form
                #:asdf-dep-spec)
  (:import-from :cl-repository-client/version-utils #:version<)
  (:import-from :cl-oci/digest #:format-digest #:compute-digest)
  (:import-from :cl-oci-client/pull #:pull-manifest-raw)
  (:import-from :cl-repository-client/config-store #:stored-entry)
  (:import-from :cl-repository-client/source-policy #:system-denied-p #:registry-allowed-p)
  (:import-from :cl-repository-client/quickload #:*registries* #:record-lockfile-entry)
  (:import-from :cl-repository-client/registry-entry #:registry-namespace)
  (:import-from :cl-repository-client/constraint-builder #:list-tags/retry #:choosable-tags
                #:known-tag-digest #:note-tag-digest #:prefetch-versions)
  (:import-from :cl-repository-client/commands
                #:verify-lockfile-entry-digest #:*default-namespace* #:lockfile-digest-mismatch
                #:lockfile-digest-mismatch-actual)
  (:export #:lockfile-not-current
           #:closure-client-packages
           #:client-tree-lock-entries
           #:client-tree-entry-satisfied-p
           #:client-tree-unlocked
           #:client-tree-drift
           #:client-tree-version-mismatch
           #:client-tree-version-mismatch-system
           #:client-tree-version-mismatch-locked
           #:client-tree-version-mismatch-client
           #:install-locked-version
           #:use-client-version
           #:*client-tree-drift*
           #:*client-tree-accept-writes-lock*
           #:settle-client-tree-drift
           #:client-copies-over-replaced
           #:project-inputs
           #:lockfile-not-current-path
           #:lockfile-not-current-reason
           #:lockfile-stale-reason
           #:closure-packages
           #:closure-lock-entries
           #:lockfile-closure-gap
           #:lockfile-policy-gap
           #:lockfile-reproduction-gap
           #:install-lockfile-entries
           #:lockfile-entry-unavailable
           #:lockfile-entry-unavailable-system
           #:closure-line-conflicts
           #:line-conflict-package
           #:describe-line-conflict
           #:lockfile-line-gap
           #:mixed-package-lines
           #:mixed-package-lines-conflicts
           #:repair-installed-tree
           #:repair-stale-line-trees
           #:refresh-stale-installs
           #:mutable-tag-p
           #:lockfile-tag-moved
           #:lockfile-tag-moved-system
           #:lockfile-tag-superseded
           #:lockfile-tag-superseded-directory
           #:*accepted-client-packages*
           #:*refused-client-packages*
           #:refuse-client-package
           #:client-releases-below
           #:client-release-below-floor
           #:locked-releases-below-floor
           #:locked-releases-below-floor-releases
           #:file-content-digest))
(in-package :cl-repository-client/sync-lock)

;;; cl-repo.lock as the record of a project's dependency closure: the
;;; package and version each system the closure needs is loaded from, as
;;; the project registry (and so the test image) resolves it. A sync that
;;; resolves writes it; a sync that finds it current installs from it.

(define-condition lockfile-not-current (error)
  ((path :initarg :path :reader lockfile-not-current-path)
   (reason :initarg :reason :reader lockfile-not-current-reason))
  (:documentation
   "A sync or test with --locked found cl-repo.lock missing, resolved from
    other inputs (.asd, qlfile, qlfile.lock, cl-repo.conf content), or not
    locking the dependency closure, and was not allowed to resolve.")
  (:report (lambda (c s)
             (format s "cl-repo: ~a is not current: ~a. ~
                        Run cl-repo sync without --locked to resolve and rewrite it."
                     (uiop:native-namestring (lockfile-not-current-path c))
                     (lockfile-not-current-reason c)))))

(define-condition lockfile-entry-unavailable (error)
  ((system :initarg :system :reader lockfile-entry-unavailable-system)
   (version :initarg :version :reader lockfile-entry-unavailable-version)
   (registry :initarg :registry :reader lockfile-entry-unavailable-registry :initform nil)
   (cause :initarg :cause :reader lockfile-entry-unavailable-cause :initform nil))
  (:documentation
   "A sync from cl-repo.lock needs an entry that is not installed, and its
    registry gave no answer (CAUSE, a REGISTRY-TRANSPORT-ERROR: unreachable,
    or a transfer that kept failing). Not an absent package or tag: nothing
    was learnt about it.")
  (:report (lambda (c s)
             (format s "cl-repo: ~a ~a (cl-repo.lock) is not installed, and ~
                        ~:[its registry~;~:*~a~] could not be asked for it: ~a"
                     (lockfile-entry-unavailable-system c)
                     (lockfile-entry-unavailable-version c)
                     (lockfile-entry-unavailable-registry c)
                     (lockfile-entry-unavailable-cause c)))))

(defun project-input-files (directory)
  "The files the dependencies of the project in DIRECTORY are declared in or
   resolved under: its top-level .asd files (with their :cl-repo extras),
   qlfile, qlfile.lock and cl-repo.conf (registries, source policy), sorted
   by name."
  (let ((dir (uiop:ensure-directory-pathname directory)))
    (sort (append (uiop:directory-files dir "*.asd")
                  (remove-if-not #'probe-file
                                 (mapcar (lambda (name) (merge-pathnames name dir))
                                         '("qlfile" "qlfile.lock" "cl-repo.conf"))))
          #'string< :key #'file-namestring)))

(defun file-content-digest (file)
  "sha256 digest string of FILE's bytes, CRLF read as LF: a checkout with
   core.autocrlf (Windows) has the same content as one without."
  (let* ((octets (with-open-file (s file :element-type '(unsigned-byte 8))
                   (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8))))
                     (subseq v 0 (read-sequence v s)))))
         (n (length octets))
         (out (make-array n :element-type '(unsigned-byte 8) :fill-pointer 0)))
    (dotimes (i n)
      (let ((b (aref octets i)))
        (unless (and (= b 13) (< (1+ i) n) (= (aref octets (1+ i)) 10))
          (vector-push b out))))
    (format-digest (compute-digest (coerce out '(simple-array (unsigned-byte 8) (*)))))))

(defun project-inputs (directory)
  "The inputs record of the project in DIRECTORY: (name digest) of each of
   its PROJECT-INPUT-FILES, by content. cl-repo.lock records it when it is
   written; the lock is current only while it is the same (#224). File write
   dates play no part: a checkout gives every file a new one."
  (mapcar (lambda (file) (list (file-namestring file) (file-content-digest file)))
          (project-input-files directory)))

(defun inputs-change (recorded current)
  "A phrase naming the first file that differs between the inputs records
   RECORDED and CURRENT, or NIL when they are the same."
  (or (loop for (name digest) in current
            for old = (assoc name recorded :test #'string=)
            unless old return (format nil "~a was added" name)
            unless (string= digest (second old)) return (format nil "~a changed" name))
      (loop for (name) in recorded
            unless (assoc name current :test #'string=)
              return (format nil "~a was removed" name))))

(defun lockfile-stale-reason (directory)
  "NIL when DIRECTORY has a cl-repo.lock whose inputs record (the content
   digests of the .asd files, qlfile, qlfile.lock and cl-repo.conf it was
   resolved from) matches the project's files now. Otherwise why not, a
   phrase. A lock an older client wrote has no record: it is not stale on
   that account (NIL, and :UNRECORDED as the second value), and the other
   checks of SYNC-FROM-LOCKFILE decide; a sync that uses it records the
   inputs."
  (let ((lock (lockfile-path (uiop:ensure-directory-pathname directory))))
    (if (not (probe-file lock))
        "there is no cl-repo.lock"
        (let ((recorded (handler-case (read-lockfile-inputs lock)
                          ((or reader-error end-of-file) (e)
                            (return-from lockfile-stale-reason
                              (format nil "it cannot be read (~a)" e))))))
          (if (eq recorded :none)
              (values nil :unrecorded)
              (inputs-change recorded (project-inputs directory)))))))

;;; The closure's packages

(defun closure-packages (names)
  "Alist (package . version), sorted by package, of the installed packages a
   fresh image under the current source registry loads the systems NAMES (a
   dependency closure) from. A system the implementation provides, or one
   found outside the install tree (the project, the client's own trees,
   CL_SOURCE_REGISTRY trees), has no package."
  (let ((packages '()))
    (dolist (name names)
      (unless (implementation-system-p name)
        (multiple-value-bind (package version)
            (installed-package (registry-search name))
          (when (and package (not (assoc package packages :test #'string=)))
            (push (cons package version) packages)))))
    (sort packages #'string< :key #'car)))

;;; Digests for new entries, from what is already known

(defun package-registries (package)
  "The *REGISTRIES* entries source policy lets PACKAGE come from."
  (remove-if-not (lambda (entry) (registry-allowed-p package (first entry))) *registries*))

(defun package-repository (entry package)
  (format nil "~a/~a" (registry-namespace entry) (oci-package-name package)))

(defun cached-digest (package version)
  "The index digest the install of PACKAGE VERSION came from, as its
   directory records it (.cl-repo-digest, #226), or NIL. A directory without
   one (a client before 0.27.56 installed it) gets the registry's answer."
  (let ((dir (system-install-path package version)))
    (and (uiop:directory-exists-p dir) (installed-index-digest dir))))

(defun local-digest (package version)
  "(values digest registry-url) of PACKAGE VERSION from what is on disk: the
   install directory's record (CACHED-DIGEST), else the config store (the tag
   when resolution read it). NIL when neither has it.
   The config store is not asked for a mutable tag (latest): what it holds
   for one is what the tag named when it was read, a system-name anchor for
   cl+ssl, whose digest a locked install cannot use (#216). REMOTE-DIGEST
   follows the anchor instead."
  (let ((registries (package-registries package)))
    (let ((digest (cached-digest package version)))
      (when digest
        (return-from local-digest (values digest (first (first registries))))))
    (unless (mutable-tag-p version)
      (dolist (entry registries nil)
        (let ((stored (stored-entry (first entry) (package-repository entry package) version)))
          (when stored
            (return (values (getf stored :digest) (first entry)))))))))

(defun remote-digest (package version)
  "(values digest registry-url repository reference type) of PACKAGE VERSION
   from a HEAD of the tag in the first registry that answers with one, or
   NIL. REPOSITORY and REFERENCE are what to pull it by, TYPE the registry's. Refused credentials
   (CREDENTIALS-REJECTED) signal: they are not an absent tag.
   At latest a registry may hold a system-name anchor, which has no layers:
   locked, its digest could not be installed (cl+ssl, #216). The anchor's
   digest is never the answer: the release it names is.
   With no anchor and no latest tag, an old install at latest came from the
   package's only release tag (cl-utilities, #236): that tag's digest is the
   answer. Several commit tags have no order, so then there is none."
  (dolist (entry (package-registries package) nil)
    (handler-case
        (let* ((registry (pull-registry (first entry)))
               (repository (package-repository entry package))
               (reference version))
          (when (mutable-tag-p version)
            (multiple-value-bind (alias-repository target)
                (cl-repository-client/quickload::find-via-anchor registry repository)
              (if target
                  (setf repository alias-repository
                        reference target)
                  (let ((tags (list-tags/retry registry repository)))
                    (unless (member version tags :test #'string-equal)
                      (let ((choice (choosable-tags registry repository tags)))
                        (when (and choice (null (rest choice)))
                          (setf reference (first choice)))))))))
          (multiple-value-bind (status headers) (head-manifest registry repository reference)
            (let ((digest (and status (= status 200) headers
                               (gethash "docker-content-digest" headers))))
              (when digest
                (return (values digest (first entry) repository reference
                                (getf (rest entry) :type :cl-repo)))))))
      (credentials-rejected (e) (error e))
      ((or registry-error registry-transport-error) () nil))))

(defun same-version-p (version entry-version)
  (equal version (princ-to-string entry-version)))

(defun lock-entry (package version &key installs previous)
  "The lock entry of PACKAGE VERSION, with the first digest known of: this
   sync's install of it (INSTALLS, INSTALL-RESULTs), the old lock's entry
   (PREVIOUS), or the digest its installed tree records when that is
   another one, the digest cache or config store (LOCAL-DIGEST). Only a
   package the old lock did not have at VERSION is asked of a registry
   (REMOTE-DIGEST); with no answer its digest is \"\"."
  (let ((installed (find-if (lambda (r)
                              (and (equal (install-result-name r) package)
                                   (same-version-p version (install-result-version r))
                                   (install-result-index-digest r)))
                            installs))
        (old (find-if (lambda (e)
                        (and (equal (lockfile-entry-system e) package)
                             (same-version-p version (lockfile-entry-version e))))
                      previous)))
    ;; URL optional: REMOTE-DIGEST returns a single NIL when no registry answers
    (flet ((entry (digest &optional url)
             (make-instance 'lockfile-entry
                            :system package :version version
                            :index-digest (or digest "") :registry (or url ""))))
      (cond
       (installed
        (make-instance 'lockfile-entry
                       :system package :version version
                       :index-digest (install-result-index-digest installed)
                       :source-digest (install-result-source-digest installed)
                       :overlay-digest (install-result-overlay-digest installed)
                       :overlay-digests (install-result-overlay-digests installed)
                       :registry (or (install-result-registry-url installed) "")))
       ;; the old pin, while the tree still holds it: a tree that records
       ;; another digest took a republished tag (#324)
       ((and old (plusp (length (lockfile-entry-index-digest old))))
        (let ((have (installed-index-digest (system-install-path package version))))
          (if (or (null have) (equal have (lockfile-entry-index-digest old)))
              old
              (entry have (lockfile-entry-registry old)))))
       (t
        (multiple-value-bind (digest url) (local-digest package version)
          (cond (digest (entry digest url))
                (old old)
                (t (multiple-value-bind (digest url) (remote-digest package version)
                     (entry digest url))))))))))

(defun closure-lock-entries (names &key installs previous)
  "Lock entries, sorted, for the packages the dependency closure NAMES is
   loaded from: those in the install tree (CLOSURE-PACKAGES), at the
   versions the registry resolves, and those in the client's own tree
   (CLOSURE-CLIENT-PACKAGES), marked :CLIENT-TREE (#172). Digests come from
   INSTALLS and PREVIOUS before anything is asked of a registry (LOCK-ENTRY,
   CLIENT-TREE-LOCK-ENTRIES)."
  (let* ((installed (loop for (package . version) in (closure-packages names)
                          collect (lock-entry package version :installs installs
                                                              :previous previous)))
         (client (remove-if (lambda (pair)
                              (find (car pair) installed :key #'lockfile-entry-system
                                                         :test #'string=))
                            (closure-client-packages names))))
    (sort (append installed (client-tree-lock-entries client :previous previous))
          #'string< :key #'lockfile-entry-system)))

;;; Is a lock current?

(defun lockfile-closure-gap (entries names)
  "NIL when ENTRIES lock every package the closure NAMES is loaded from, at
   the version the registry resolves. Otherwise what they do not, a phrase."
  (let ((gaps (loop for (package . version) in (closure-packages names)
                    for entry = (find package entries :key #'lockfile-entry-system
                                                      :test #'string=)
                    unless (and entry (same-version-p version (lockfile-entry-version entry)))
                      collect (if entry
                                  (format nil "~a ~a (locked: ~a)"
                                          package version (lockfile-entry-version entry))
                                  (format nil "~a ~a" package version)))))
    (when gaps
      (format nil "it does not lock ~{~a~^, ~}" gaps))))

(defun lockfile-policy-gap (entries)
  "NIL when source policy lets every entry of ENTRIES come from its registry.
   Otherwise which it does not, a phrase."
  (let ((denied (loop for entry in entries
                      for name = (lockfile-entry-system entry)
                      for url = (lockfile-entry-registry entry)
                      when (or (system-denied-p name)
                               (and (plusp (length url)) (not (registry-allowed-p name url))))
                        collect name)))
    (when denied
      (format nil "source policy does not allow ~{~a~^, ~}" denied))))

(defun unreproducible-entry-p (entry)
  "True when ENTRY records neither an index digest nor a registry: nothing
   says where its version came from. A local-only install writes one
   (`cl-repo install cl-utilities` put its only tag, a commit, in
   cl-utilities/latest/, and no registry has a tag latest: #163)."
  (and (zerop (length (or (lockfile-entry-index-digest entry) "")))
       (zerop (length (or (lockfile-entry-registry entry) "")))))

(defun lockfile-reproduction-gap (entries)
  "NIL when every entry of ENTRIES that is not installed can be installed
   from what it records. Otherwise which cannot, a phrase. An entry like that
   which is installed is no gap: this machine needs nothing from a registry."
  (let ((lost (loop for entry in entries
                    when (and (unreproducible-entry-p entry)
                              (not (lock-entry-installed-p entry))
                              (not (client-tree-entry-satisfied-p entry)))
                      collect (format nil "~a ~a" (lockfile-entry-system entry)
                                      (lockfile-entry-version entry)))))
    (when lost
      (format nil "it records no registry or digest for ~{~a~^, ~}, not installed here" lost))))

;;; Package lines (#222). An image packed from a multi-system checkout
;;; carries every .asd of that checkout: sql-backend-postgres:0.1.0 holds
;;; sql-protocol.asd and sql-backend-sqlite3.asd 0.1.0. A lock that pins it
;;; keeps it while the closure moves on: a new dependency pulls sql-protocol
;;; 0.2.0, which loads from its own package (#199), next to a backend built
;;; against 0.1.0. Nothing fails until the code meets, or, where the install
;;; tree resolved the bundled copy instead, never: sql-orm's Windows job
;;; loaded sql-backend-sqlite3 0.1.0 without its driver. Such a carrier is
;;; a stale line; the sync resolves it again (as a lock entry below a floor
;;; gives way, #196).

(defun line-conflict-package (conflict)
  "The stale carrier CONFLICT (CLOSURE-LINE-CONFLICTS) names: the package to resolve again."
  (getf conflict :package))

(defun describe-line-conflict (conflict)
  "CONFLICT (CLOSURE-LINE-CONFLICTS) as a phrase."
  (destructuring-bind (&key package version system carried loaded from from-version own
                       &allow-other-keys)
      conflict
    (if own
        (format nil "~a loads from ~a ~a (~a), not from its own package ~a ~a"
                system package version (or loaded "no :version") system own)
        (format nil "~a ~a carries ~a ~a, which loads at ~a from ~a ~a"
                package version system carried loaded from from-version))))

(defun install-asd-names (package version)
  "Lowercased names of the top-level .asd files of the install of PACKAGE VERSION."
  (let ((dir (system-install-path package (princ-to-string version))))
    (mapcar (lambda (file) (string-downcase (pathname-name file)))
            (directory (merge-pathnames "*.asd" dir)))))

(defun same-install-files-p (package version other other-version)
  "True when the install PACKAGE VERSION holds every file of the install
   OTHER OTHER-VERSION, byte for byte by their file manifests
   (.cl-repo-manifest.sexp), and OTHER's has no native/ overlay. Imports
   that share a checkout ship it whole: dbi's image of fukamachi/cl-dbi
   carries dbd-sqlite3.asd and its sources at the commit dbd-sqlite3's own
   image is built from. The own install keeps only its own .asd files (the
   others are not provided), so PACKAGE's may hold more. ASDF finding the
   system there loads what its own install holds; it mixes no lines. With
   no manifest to compare, NIL."
  (let* ((dir (system-install-path package (princ-to-string version)))
         (other-dir (system-install-path other (princ-to-string other-version)))
         (files (load-manifest dir))
         (other-files (load-manifest other-dir)))
    (and files other-files
         (not (probe-file (merge-pathnames "native/" other-dir)))
         ;; The generated registry index describes the whole package.
         ;; Its digest differs when the bundle retains sibling definitions.
         (every (lambda (entry)
                  (or (equal (car entry) ".cl-source-registry.cache")
                      (member entry files :test #'equal)))
                other-files))))

(defun closure-line-conflicts (names &key locked)
  "Where the dependency closure NAMES mixes package lines, plists that say so:
   - (:package P :version V :system S :carried CV :loaded LV :from Q
     :from-version QV): the closure loads P from its install P V, which also
     carries S.asd at :version CV, while S loads at LV from the install Q QV;
   - (:package P :version V :system S :loaded LV :own OV): S loads from the
     install P V although LOCKED (alist package → version, as
     *LOCKED-VERSIONS*) holds S's own package at OV, installed here.
   P is the stale line either way. The second needs P V's install to hold
   other files than S's own (SAME-INSTALL-FILES-P): the same checkout shipped
   by both is one line. Only differing :version strings (ASD-FORM-VERSION)
   count: a package that provides S at S's own version (cffi-grovel and
   cffi) mixes nothing. A system loaded outside the install tree (the
   project, CL_SOURCE_REGISTRY, the client's trees) shadows on purpose."
  (let* ((packages (closure-packages names))
         (carried (mapcar (lambda (p) (cons p (install-asd-names (car p) (cdr p)))) packages))
         (conflicts '()))
    (dolist (system (remove-duplicates (mapcar #'asdf:primary-system-name names)
                                       :test #'string=))
      (unless (implementation-system-p system)
        (let ((file (registry-search system)))
          (multiple-value-bind (from from-version) (installed-package file)
            (when from
              (let ((loaded (asd-form-version file system))
                    (own (cdr (assoc system locked :test #'string-equal))))
                (when (and (string/= from system) own
                           (not (provides-link-target system))
                           (uiop:directory-exists-p
                            (system-install-path system (princ-to-string own)))
                           (not (same-install-files-p from from-version
                                                      system (princ-to-string own))))
                  (push (list :package from :version from-version :system system
                              :loaded loaded :own (princ-to-string own))
                        conflicts))
                (loop for ((package . version) . asds) in carried
                      when (and (string/= package from)
                                (member system asds :test #'string=))
                        do (let ((other (asd-form-version
                                         (merge-pathnames (format nil "~a.asd" system)
                                                          (system-install-path package version))
                                         system)))
                             (when (and other loaded (string/= other loaded))
                               (push (list :package package :version version :system system
                                           :carried other :loaded loaded
                                           :from from :from-version from-version)
                                     conflicts))))))))))
    (nreverse conflicts)))

(defun lockfile-line-gap (names &key locked)
  "NIL when the closure NAMES mixes no package lines (CLOSURE-LINE-CONFLICTS).
   Otherwise where it does, a phrase."
  (let ((conflicts (closure-line-conflicts names :locked locked)))
    (when conflicts
      (format nil "it mixes package lines: ~{~a~^; ~}"
              (mapcar #'describe-line-conflict conflicts)))))

(define-condition mixed-package-lines (error)
  ((conflicts :initarg :conflicts :reader mixed-package-lines-conflicts
              :documentation "CLOSURE-LINE-CONFLICTS plists."))
  (:documentation
   "The dependency closure still mixes package lines after the stale lines
    were resolved again (#222): the newest published carrier still bundles
    another version of a system, or a system loads from another package
    than its own installed one. The lock would record a set no fresh image
    loads consistently.")
  (:report (lambda (c s)
             (let ((conflicts (mixed-package-lines-conflicts c)))
               (format s "cl-repo: the dependency closure mixes package lines: ~{~a~^; ~}~
                          ~@[~%Installed trees of the stale lines: ~{~a~^, ~}. cl-repo pulls ~
                          such a tree again when its registry serves another image for ~
                          the tag (#283); these were not repaired: the registry did not ~
                          answer, or the image it serves for the tag mixes the lines ~
                          itself or is another package's.~]"
                       (mapcar #'describe-line-conflict conflicts)
                       (remove-duplicates
                        (mapcar (lambda (k)
                                  (uiop:native-namestring
                                   (system-install-path (getf k :package)
                                                        (princ-to-string (getf k :version)))))
                                conflicts)
                        :test #'string=))))))

;;; Repairing a stale tree (#283). A tree whose recorded index digest is not
;;; the one its registry serves for the tag now, or that records none (a
;;; client before 0.27.56 installed it), may be an older image of the tag:
;;; cffi 0.24.1 from 2026-11-22 still held cffi-grovel.asd, which the
;;; current image leaves to the cffi-grovel package. Such a tree is pulled
;;; again beside the old one and swapped in (INSTALL-SYSTEM under
;;; *REPLACE-INSTALL*); the old tree waits for cl-repo prune.

(defun repair-installed-tree (package version)
  "Pull the installed tree of PACKAGE VERSION again when it does not record
   the index digest its registry now serves for the tag (REMOTE-DIGEST).
   → true when the tree was replaced and now records that digest. NIL when
   there is no such tree, no registry answers, the tree already holds that
   digest (a pull would change nothing), or the pull fails or still yields
   another digest; each is logged."
  (let* ((version (princ-to-string version))
         (dir (system-install-path package version)))
    (when (uiop:directory-exists-p dir)
      (multiple-value-bind (serves url repository reference type)
          (handler-case (remote-digest package version)
            ((or registry-error registry-transport-error) (e)
              (msg "~&; cl-repo: could not ask the registry for ~a ~a: ~a~%" package version e)
              nil))
        (cond
          ((null serves)
           (msg "~&; cl-repo: no registry answered for ~a ~a; ~a stays as it is~%"
                package version (uiop:native-namestring dir))
           nil)
          ((equal (installed-index-digest dir) serves) nil)
          (t (pull-tree-again package version serves url repository reference type)))))))

(defun pull-tree-again (package version serves url repository reference type
                        &key (why "serves"))
  "Install REPOSITORY at REFERENCE from URL over the installed tree of
   PACKAGE VERSION, which does not record SERVES, the digest it should hold:
   a fresh sibling swapped in, the old tree moved to replaced/
   (*REPLACE-INSTALL*). WHY says where SERVES comes from, for the log
   (\"serves\": the registry's tag; \"is locked at\": cl-repo.lock).
   → true when the tree now records SERVES; NIL when the pull fails, yields
   another digest, or installs another package's image; each is logged."
  (let ((dir (system-install-path package version)))
    (msg "~&; cl-repo: ~a records ~:[no digest~;~:*~a~], ~a ~a ~a for ~a ~a; ~
          pulling it again~%"
         (uiop:native-namestring dir) (installed-index-digest dir)
         (if (equal why "serves") url package) why serves package version)
    (handler-case
        (let ((result (let ((*replace-install* t))
                        (install-system url repository reference :type type)))
              (now (installed-index-digest dir)))
          (record-lockfile-entry result)
          (cond ((not (uiop:pathname-equal (install-result-path result) dir))
                 ;; the tag names another package's image (cffi:0.24.1
                 ;; is the cffi-grovel image): nothing to repair from
                 (msg "~&; cl-repo: ~a ~a in ~a is the image of ~a ~a, not of ~a; ~
                       ~a stays as it is~%"
                      package version url (install-result-name result)
                      (install-result-version result) package
                      (uiop:native-namestring dir))
                 nil)
                ((equal now serves) t)
                (t (msg "~&; cl-repo: ~a still records ~a after the pull, not ~a~%"
                        (uiop:native-namestring dir) now serves)
                   nil)))
      ((or registry-error registry-transport-error install-swap-failed) (e)
        (msg "~&; cl-repo: could not pull ~a ~a again: ~a~%" package version e)
        nil))))

(defun repair-stale-line-trees (conflicts)
  "REPAIR-INSTALLED-TREE for the stale carrier of each of CONFLICTS
   (CLOSURE-LINE-CONFLICTS). → the packages whose trees were replaced."
  (let ((trees (remove-duplicates
                (mapcar (lambda (c) (cons (getf c :package) (princ-to-string (getf c :version))))
                        conflicts)
                :test #'equal)))
    (loop for (package . version) in trees
          when (repair-installed-tree package version)
            collect package)))

;;; Stale trees of the closure (#295). A tag published again leaves the
;;; installed tree at the old image: woo 0.12.0 still held
;;; clack-handler-woo.asd, so clack-handler-woo counted as present and was
;;; never installed from its own package, and nothing mixed lines to say so.
;;; Each installed tree of the closure that records a digest is compared with
;;; the one it should hold: the lock's, when cl-repo.lock pins the package at
;;; that version (a pin wins over the tag until the lock is updated), else
;;; the one the registry serves for the tag. The registry is asked with one
;;; batch of HEADs, and not at all where this operation already pulled the tag.

(defun pulled-tag-digest (url repository reference)
  "The digest this operation's pull of REFERENCE (*PULL-CACHE*) gave, or NIL."
  (let ((answer (and *pull-cache*
                     (gethash (list (registry-url (pull-registry url)) repository reference)
                              *pull-cache*))))
    (when answer
      (destructuring-bind (body &optional status headers) answer
        (and (eql status 200)
             (or (and (hash-table-p headers) (gethash "docker-content-digest" headers))
                 (and body (plusp (length body))
                      (format-digest (compute-digest
                                      (coerce body '(simple-array (unsigned-byte 8) (*))))))))))))

(defun served-digests (pairs)
  "For PAIRS ((package . version) ...): a list in their order of
   (digest url repository type), what the first registry source policy lets
   each come from serves for the tag, or NIL where it gave no answer. Tags
   this operation pulled already are not asked again; the rest go in one
   batch of HEADs."
  (let* ((jobs (loop for (package . version) in pairs
                     for entry = (first (package-registries package))
                     collect (and entry
                                  (list package version (first entry)
                                        (package-repository entry package)
                                        (getf (rest entry) :type :cl-repo)))))
         (known (loop for job in jobs
                      collect (and job (destructuring-bind (p v url repo type) job
                                         (declare (ignore p))
                                         (let ((d (or (pulled-tag-digest url repo v) (known-tag-digest url repo v))))
                                           (and d (list d url repo type)))))))
         (ask (loop for job in jobs
                    for have in known
                    when (and job (null have)) collect job))
         (answers (and ask
                       (handler-case
                           (registry-request-batch
                            (loop for (nil version url repo) in ask
                                  collect (list (pull-registry url) :head
                                                (format nil "/v2/~a/manifests/~a" repo version)
                                                :accept *default-accept*)))
                         (error (e)
                           (msg "~&; cl-repo: could not ask the registry for installed ~
                                 trees: ~a~%" e)
                           nil)))))
    (loop for job in jobs
          for have in known
          collect (cond (have)
                        ((null job) nil)
                        (t (let* ((at (position job ask :test #'eq))
                                  (answer (and at (nth at answers))))
                             (when (and (consp answer) (eql 200 (second answer))
                                        (hash-table-p (third answer)))
                               (let ((digest (gethash "docker-content-digest" (third answer))))
                                 (and digest
                                      (destructuring-bind (p v url repo type) job
                                        (declare (ignore p))
                                        (list (note-tag-digest url repo v digest) url repo type)))))))))))

(defun refresh-stale-installs (names &key previous installs checked)
  "Pull again each installed tree of the packages the closure NAMES loads
   from (CLOSURE-PACKAGES) that records an index digest other than the one
   it should hold: the digest of PREVIOUS's entry (the old cl-repo.lock) at
   that version, pulled by that digest, else what the registry serves for
   the tag (SERVED-DIGESTS). A release tag the registry now serves at
   another digest than PREVIOUS pins was published again: what it serves
   wins, as for a tag the old lock lacks (#324: the old cffi 0.24.1 pin was
   the cffi-grovel image). Trees this sync installed (INSTALLS), those that
   record no digest, and mutable tags (latest) without a lock pin are left
   alone. CHECKED, an EQUAL hash table, holds the trees already compared;
   each is compared once. → the packages whose trees were replaced."
  (let ((locked '()) (asked '()))
    (loop for (package . version) in (closure-packages names)
          for version-string = (princ-to-string version)
          for key = (cons package version-string)
          for dir = (system-install-path package version-string)
          for have = (installed-index-digest dir)
          for old = (find-if (lambda (e)
                               (and (equal (lockfile-entry-system e) package)
                                    (same-version-p version-string (lockfile-entry-version e))
                                    (plusp (length (or (lockfile-entry-index-digest e) "")))))
                             previous)
          unless (or (and checked (gethash key checked))
                     (null have)
                     (find-if (lambda (r) (uiop:pathname-equal (install-result-path r) dir))
                              installs))
            do (when checked (setf (gethash key checked) t))
               (cond (old (unless (equal have (lockfile-entry-index-digest old))
                            (push (cons key old) locked)))
                     ((not (mutable-tag-p version-string)) (push key asked))))
    (setf asked (nreverse asked)
          locked (nreverse locked))
    ;; What the resolution after this asks for level by level is the version
    (let* ((release (remove-if (lambda (k) (mutable-tag-p (cdr k)))
                               (mapcar #'car locked)))
           (served-release (and release (served-digests release)))
           (served-asked (served-digests asked)))
      ;; What the resolution after this would ask for level by level is mostly the
      ;; versions of these packages (#638).
      (when (or asked locked)
        (prefetch-versions names *registries*))
      (flet ((republished (key entry)
               ;; what the registry serves for KEY's release tag, when that
               ;; is not the digest ENTRY pins
               (let* ((at (position key release :test #'equal))
                      (served (and at (nth at served-release))))
                 (and served
                      (not (equal (first served) (lockfile-entry-index-digest entry)))
                      served))))
        (append
         (loop for (key . entry) in locked
               for (package . version) = key
               for served = (republished key entry)
               when (if served
                        (destructuring-bind (digest url repository type) served
                          (msg "~&; cl-repo: ~a ~a was published again (~a); ~
                                taking it over the locked ~a~%"
                               package version digest (lockfile-entry-index-digest entry))
                          (and (not (equal digest (installed-index-digest
                                                   (system-install-path package version))))
                               (pull-tree-again package version digest url repository
                                                version type)))
                        (multiple-value-bind (url repository type) (entry-source entry)
                          (let ((digest (lockfile-entry-index-digest entry)))
                            (pull-tree-again package version digest url repository digest type
                                             :why "is locked at"))))
                 collect package)
         (loop for (package . version) in asked
               for served in served-asked
               when (and served
                         (not (equal (first served) (installed-index-digest
                                                     (system-install-path package version))))
                         (destructuring-bind (digest url repository type) served
                           (pull-tree-again package version digest url repository version type)))
                 collect package))))))

;;; Installing a lock

(defun entry-source (entry)
  "(values registry-url repository type) to install ENTRY from: its registry
   (with that registry's namespace when it is configured), else the first one
   source policy allows."
  (let* ((name (lockfile-entry-system entry))
         (url (or (lockfile-entry-registry entry) ""))
         (chosen (cond ((find url *registries* :key #'first :test #'string=))
                       ((plusp (length url)) (list url :namespace *default-namespace*))
                       (t (first (package-registries name))))))
    (unless chosen
      (error "cl-repo: no registry to install ~a from" name))
    (values (first chosen) (package-repository chosen name)
            (getf (rest chosen) :type :cl-repo))))

(defun lock-entry-installed-p (entry)
  "True when ENTRY's version is in the install tree, from the digest ENTRY
   records when the directory says which it holds: a tag pushed again names
   another digest, and the old tree is not the locked install (#226). A
   directory a client before 0.27.56 installed records none and counts."
  (let ((dir (system-install-path (lockfile-entry-system entry)
                                  (princ-to-string (lockfile-entry-version entry))))
        (locked (or (lockfile-entry-index-digest entry) "")))
    (and (uiop:directory-exists-p dir)
         (let ((have (installed-index-digest dir)))
           (or (zerop (length locked)) (null have) (equal have locked))))))

(defun mutable-tag-p (version)
  "True when VERSION is a tag that moves by design: latest, which a package
   whose .asd has no :version is published and installed as (fiasco). A
   release tag (1.0.2) that names another digest was published again."
  (string-equal (princ-to-string version) "latest"))

(define-condition lockfile-tag-moved (error)
  ((system :initarg :system :reader lockfile-tag-moved-system)
   (version :initarg :version :reader lockfile-tag-moved-version)
   (expected :initarg :expected :reader lockfile-tag-moved-expected)
   (actual :initarg :actual :reader lockfile-tag-moved-actual))
  (:documentation
   "A cl-repo.lock entry records a digest its tag no longer names (latest,
    or a release published again), and the registry no longer serves that
    digest: the lock cannot be installed as written. A sync resolves again;
    --locked reports the lock not current (#222: http2's lock pinned fiasco
    latest; #324).")
  (:report (lambda (c s)
             (format s "~a ~a was published again (~a); the locked ~a is gone"
                     (lockfile-tag-moved-system c) (lockfile-tag-moved-version c)
                     (lockfile-tag-moved-actual c) (lockfile-tag-moved-expected c)))))

(define-condition lockfile-tag-superseded (lockfile-tag-moved)
  ((directory :initarg :directory :reader lockfile-tag-superseded-directory))
  (:documentation
   "A cl-repo.lock entry pins a release that was published again, and the
    shared install tree already holds the image its tag names now (another
    project's sync put it there). Pulling the pin would swap that tree back,
    and the other project's next sync would swap it again (#368): the lock is
    stale, as when the pinned digest is gone (LOCKFILE-TAG-MOVED). A sync
    resolves again and pins the tag's image; --locked reports the lock not
    current.")
  (:report (lambda (c s)
             (format s "~a ~a was published again (~a) and ~a holds that image; ~
                        the lock pins ~a"
                     (lockfile-tag-moved-system c) (lockfile-tag-moved-version c)
                     (lockfile-tag-moved-actual c)
                     (uiop:native-namestring (lockfile-tag-superseded-directory c))
                     (lockfile-tag-moved-expected c)))))

(defun locked-digest-reference (entry registry repository moved)
  "The digest ENTRY records, to pull ENTRY by now that its tag names
   another one (MOVED, the LOCKFILE-DIGEST-MISMATCH): the locked manifest
   when the registry still serves it and its content hashes to that digest,
   so the install is still the locked one. A digest the registry no longer
   has signals LOCKFILE-TAG-MOVED; content that hashes to another digest,
   LOCKFILE-DIGEST-MISMATCH."
  (let* ((digest (lockfile-entry-index-digest entry))
         (body (handler-case (pull-manifest-raw registry repository digest)
                 (not-found-error ()
                   (error 'lockfile-tag-moved
                          :system (lockfile-entry-system entry)
                          :version (lockfile-entry-version entry)
                          :expected digest
                          :actual (lockfile-digest-mismatch-actual
                                   moved)))))
         (actual (format-digest (compute-digest body))))
    (unless (string= actual digest)
      (error 'lockfile-digest-mismatch
             :system (lockfile-entry-system entry) :version (lockfile-entry-version entry)
             :expected digest :actual actual))
    (msg "~&; cl-repo: ~a ~a now names ~a; installing the locked ~a~%"
         (lockfile-entry-system entry) (lockfile-entry-version entry)
         (lockfile-digest-mismatch-actual moved) digest)
    digest))

(defun entry-reference (entry registry repository version)
  "The reference to pull ENTRY by: VERSION, its tag, once the registry has
   shown that the tag still names the digest ENTRY records
   (LOCKFILE-DIGEST-MISMATCH otherwise). When the registry has no such tag and
   ENTRY records a digest, the digest itself: a package whose .asd has no
   :version is installed as \"latest\", which need not be a tag (#163).
   A tag that moved, latest (#222) or a release published again (#324), is
   no mismatch: the locked digest is pulled while the registry serves it
   (LOCKED-DIGEST-REFERENCE), and LOCKFILE-TAG-MOVED says when it does not.
   When the install tree already holds the image the tag names now, the pin
   is not pulled over it: LOCKFILE-TAG-SUPERSEDED (#368)."
  (let ((digest (or (lockfile-entry-index-digest entry) "")))
    (block found
      (handler-bind ((not-found-error
                      (lambda (e)
                        (declare (ignore e))
                        (when (plusp (length digest))
                          (msg "~&; cl-repo: no tag ~a for ~a; pulling ~a~%"
                               version (lockfile-entry-system entry) digest)
                          (return-from found digest))))
                     (lockfile-digest-mismatch
                       (lambda (e)
                         ;; the install tree holds the tag's image already (another
                         ;; project's sync): pulling the pin swaps it back (#368)
                         (let ((dir (system-install-path (lockfile-entry-system entry)
                                                         (princ-to-string version))))
                           (when (and (uiop:directory-exists-p dir)
                                      (equal (installed-index-digest dir)
                                             (lockfile-digest-mismatch-actual e)))
                             (error 'lockfile-tag-superseded
                                    :system (lockfile-entry-system entry)
                                    :version (lockfile-entry-version entry)
                                    :expected digest :actual (lockfile-digest-mismatch-actual e)
                                    :directory dir)))
                         ;; a release tag published again too (#324): the
                         ;; lock pins the old image, pulled by its digest
                         (when (plusp (length digest))
                           (return-from found
                             (locked-digest-reference entry registry repository e))))))
        (verify-lockfile-entry-digest entry registry repository version)
        version))))

(defun install-lockfile-entries (entries)
  "Install each entry of ENTRIES whose version is not in the install tree, by
   its tag, once the registry has shown that the tag still names the digest
   the entry records, else by that digest: when the tag moved or is missing
   (ENTRY-REFERENCE). Nothing is resolved and no
   tag is listed. A registry that gives no answer (REGISTRY-TRANSPORT-ERROR,
   such as REGISTRY-UNREACHABLE) signals LOCKFILE-ENTRY-UNAVAILABLE naming
   the entry. → the INSTALL-RESULTs."
  (loop for entry in entries
        unless (lock-entry-installed-p entry)
          collect (multiple-value-bind (url repo type) (entry-source entry)
                    (let ((version (princ-to-string (lockfile-entry-version entry)))
                          (registry (pull-registry url)))
                      (msg "~&; cl-repo: installing ~a ~a from cl-repo.lock~%"
                           (lockfile-entry-system entry) version)
                      (handler-case
                          (let ((result (install-system url repo
                                                        (entry-reference entry registry repo version)
                                                        :type type)))
                            result)
                        (registry-transport-error (e)
                          (error 'lockfile-entry-unavailable
                                 :system (lockfile-entry-system entry) :version version
                                 :registry url :cause e)))))))

;;; Client-tree packages (#172, #182). The client keeps its own
;;; dependencies in CL_REPOSITORY_DEST/NAME-VERSION/ (alexandria, babel,
;;; http-protocol, ...), and the project registry searches that tree after
;;; the install tree. A package the closure loads from there is locked like
;;; any other, at the client's version, marked :client-tree t, and is not
;;; copied into the install tree. A sync then checks each such entry
;;; against the client that runs: another version there would load
;;; silently, so it signals CLIENT-TREE-VERSION-MISMATCH. A machine whose
;;; client lacks the package installs the entry like any other.

(defun client-tree-root ()
  "The client's own tree, CL_REPOSITORY_DEST, or NIL."
  (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))

(defun client-tree-package-names ()
  "Names of the packages the client's tree holds a release of
   (NAME-VERSION directories, SPLIT-PACKAGE-DIRECTORY)."
  (let ((root (client-tree-root)))
    (when root
      (remove-duplicates
       (loop for dir in (ignore-errors (uiop:subdirectories root))
             for leaf = (car (last (pathname-directory dir)))
             for name = (and (stringp leaf) (split-package-directory leaf dir))
             when name collect name)
       :test #'string=))))

(defun client-own-file-p (file)
  "True when FILE lies in one of the running client's own directories
   (RUNNING-CLIENT-DIRECTORIES): the client package itself
   (~/.cl-repository-client/cl-oci-0.31.0/). The client is the tool that
   runs the sync, not a dependency to lock or install for the project, and
   cl-systems does not publish it."
  (when file
    (let ((directories (running-client-directories)))
      (looking-up ('client-own-file-p (namestring file) (mapcar #'namestring directories))
                  (let ((true (uiop:truename* file)))
                    (and true
                         (some (lambda (dir)
                                 (let ((dir-true (uiop:truename* (uiop:ensure-directory-pathname dir))))
                                   (and dir-true (uiop:subpathp true dir-true))))
                               directories)
                         t))))))

(defun dependency-client-package (name)
  "(values package version) of the client-tree package a fresh image under
   the current source registry loads NAME from (CLIENT-TREE-PACKAGE), or
   NIL: NAME loads from elsewhere, or from the running client's own
   package (CLIENT-OWN-FILE-P)."
  (let ((file (registry-search name)))
    (unless (client-own-file-p file)
      (client-tree-package file))))

(defun closure-client-packages (names)
  "Alist (package . version), sorted by package, of the client-tree packages
   (CLIENT-TREE-PACKAGE) a fresh image under the current source registry
   loads the systems NAMES (a dependency closure) from. The running
   client's own package is left out (CLIENT-OWN-FILE-P)."
  (let ((packages '()))
    (dolist (name names)
      (unless (implementation-system-p name)
        (multiple-value-bind (package version) (dependency-client-package name)
          (when (and package (not (assoc package packages :test #'string=)))
            (push (cons package version) packages)))))
    (sort packages #'string< :key #'car)))

(defun client-tree-lock-entries (pairs &key previous)
  "Lock entries, marked :CLIENT-TREE, for PAIRS ((package . version) ...),
   packages the closure loads from the client's tree. The digest and
   registry are PREVIOUS's (the old lock's) for the package at that
   version, else what the registry serves for the tag: one batch of HEADs
   (SERVED-DIGESTS), REMOTE-DIGEST for latest. They let a machine whose
   client lacks the package install it. No answer leaves them empty."
  (flet ((prior (package version)
           (find-if (lambda (e)
                      (and (equal (lockfile-entry-system e) package)
                           (same-version-p version (lockfile-entry-version e))
                           (plusp (length (or (lockfile-entry-index-digest e) "")))))
                    previous)))
    (let* ((ask (remove-if (lambda (pair)
                             (or (prior (car pair) (cdr pair)) (mutable-tag-p (cdr pair))))
                           pairs))
           (served (and ask (served-digests ask))))
      (loop for (package . version) in pairs
            for old = (prior package version)
            collect (multiple-value-bind (digest url)
                        (cond (old (values (lockfile-entry-index-digest old)
                                           (lockfile-entry-registry old)))
                              ((mutable-tag-p version) (remote-digest package version))
                              (t (let ((answer (nth (position (cons package version) ask
                                                              :test #'equal)
                                                    served)))
                                   (values (first answer) (second answer)))))
                      (make-instance 'lockfile-entry
                                     :system package :version version
                                     :index-digest (or digest "") :registry (or url "")
                                     :client-tree t))))))

(defun install-tree-holds-p (package)
  "True when the install tree has any version of PACKAGE."
  (let ((dir (merge-pathnames (format nil "~a/" package) (systems-root))))
    (and (uiop:directory-exists-p dir)
         (uiop:subdirectories dir)
         t)))

(defun client-tree-entry-satisfied-p (entry)
  "True when ENTRY is a :CLIENT-TREE entry the client's tree serves on this
   machine: the client holds a release of its package and either the install
   tree has none or the registry prefers the client (#457). Which release the client holds is checked
   later (CLIENT-TREE-DRIFT). Otherwise the entry is installed like any
   other, as on a machine whose client lacks the package."
  (let ((package (lockfile-entry-system entry)))
    (and (lockfile-entry-client-tree entry)
         (or (not (install-tree-holds-p package))
             (equal package (dependency-client-package package)))
         (member package (client-tree-package-names) :test #'string=)
         t)))

(defun client-tree-unlocked (names entries)
  "(package . version) of each package the closure NAMES loads from the
   client's tree that ENTRIES do not lock at all: a lock an older client
   wrote."
  (remove-if (lambda (pair)
               (find (car pair) entries :key #'lockfile-entry-system :test #'string=))
             (closure-client-packages names)))

(defun client-tree-version (package)
  "The version of PACKAGE's newest release in the client's own tree, or NIL."
  (let ((root (client-tree-root)))
    (when root
      (cdr (gethash package (cl-repository-client/client-tree:newest-release-directories root))))))

(defun closure-loads-running-client-p (names)
  "True when the closure NAMES loads a system from the running client's own
   package (CLIENT-OWN-FILE-P): cl-stack's pins-test depends on cl-oci-client."
  (some (lambda (name)
          (and (not (implementation-system-p name))
               (client-own-file-p (registry-search name))))
        names))

(defun own-client-drift (names entries)
  "(package locked-version client-version) for each package the closure NAMES
   loads from the install tree, at a version ENTRIES lock, while the closure
   also loads the running client's own package and the client's tree holds
   another release of that package (#564). The client's own code was built
   against the client's release: a locked encoding-protocol 0.12.0 beside
   cl-oci-client 0.35.0 (built on 0.19.0) fails to compile."
  (when (closure-loads-running-client-p names)
    (let ((result '()))
      (dolist (name names)
        (unless (implementation-system-p name)
          (let ((package (installed-package (registry-search name))))
            (when (and package (not (assoc package result :test #'string=)))
              (let ((entry (find package entries :key #'lockfile-entry-system :test #'string=))
                    (client (client-tree-version package)))
                (when (and entry client
                           (not (same-version-p client (lockfile-entry-version entry))))
                  (push (list package (princ-to-string (lockfile-entry-version entry)) client)
                        result)))))))
      (sort result #'string< :key #'car))))

(defun client-tree-drift (names entries)
  "(package locked-version client-version) for each package the closure
   NAMES loads from the client's tree that ENTRIES lock at another version,
   and each one OWN-CLIENT-DRIFT finds: a locked release that would load
   beside the running client's own package, which needs the client's one."
  (let ((drift (loop for (package . version) in (closure-client-packages names)
                     for entry = (find package entries :key #'lockfile-entry-system :test #'string=)
                     when (and entry (not (same-version-p version (lockfile-entry-version entry))))
                       collect (list package (princ-to-string (lockfile-entry-version entry)) version))))
    (dolist (more (own-client-drift names entries))
      (unless (assoc (first more) drift :test #'string=)
        (push more drift)))
    (sort drift #'string< :key #'car)))

(define-condition client-tree-version-mismatch (error)
  ((system :initarg :system :reader client-tree-version-mismatch-system)
   (locked :initarg :locked :reader client-tree-version-mismatch-locked)
   (client :initarg :client :reader client-tree-version-mismatch-client)
   (floor :initarg :floor :initform nil :reader client-tree-version-mismatch-floor
          :documentation "(name . version), a :version floor of the closure the client's release does not meet, or NIL."))
  (:documentation
   "cl-repo.lock locks a package at one version, and the project would load
    another one from the running client's own tree (#172, #182): the
    client was upgraded, or the lock comes from a machine with another
    client. Restarts: INSTALL-LOCKED-VERSION puts the locked version into
    the install tree, which the project registry searches first;
    USE-CLIENT-VERSION takes the client's copy and writes it into the lock.
    With a FLOOR the client's release does not meet there is no
    USE-CLIENT-VERSION (#620).")
  (:report (lambda (c s)
             (let ((system (client-tree-version-mismatch-system c))
                   (locked (client-tree-version-mismatch-locked c))
                   (client (client-tree-version-mismatch-client c))
                   (floor (client-tree-version-mismatch-floor c)))
               (format s "cl-repo.lock locks ~a ~a, but the client's own tree has ~a ~a, ~
                          which the project would load instead~:[~*~*~;, and the project ~
                          requires ~a ~a or newer~]. Run again with ~
                          --client-tree install (install ~a ~a for the project)~@[ or ~
                          --client-tree accept (use ~a and update cl-repo.lock)~]; ~
                          CL_REPO_CLIENT_TREE sets the same."
                       system locked system client
                       floor (car floor) (cdr floor)
                       system locked (and (null floor) client))))))

(defvar *client-tree-drift* :error
  "What a sync does about a CLIENT-TREE-VERSION-MISMATCH no handler takes:
   :ERROR lets it go up (the CLI exits with its report), :INSTALL invokes
   INSTALL-LOCKED-VERSION, :ACCEPT USE-CLIENT-VERSION. The CLI sets it from
   --client-tree or CL_REPO_CLIENT_TREE.")

(defvar *client-tree-accept-writes-lock* t
  "True: USE-CLIENT-VERSION writes the client's version into cl-repo.lock.
   NIL: the sync uses the client's copy and leaves the lock as it is. The
   ci action binds NIL (cl-repository#375): CI takes the runner's client
   and does not change the committed lock.")

(defun install-locked-version (&optional condition)
  "Invoke the INSTALL-LOCKED-VERSION restart of CONDITION
   (CLIENT-TREE-VERSION-MISMATCH), when there is one."
  (let ((restart (find-restart 'install-locked-version condition)))
    (when restart (invoke-restart restart))))

(defun use-client-version (&optional condition)
  "Invoke the USE-CLIENT-VERSION restart of CONDITION
   (CLIENT-TREE-VERSION-MISMATCH), when there is one."
  (let ((restart (find-restart 'use-client-version condition)))
    (when restart (invoke-restart restart))))

(defvar *accepted-client-packages* '()
  "Alist package → version of the client releases USE-CLIENT-VERSION took in
   this process (#564). The project registry prefers them and locks them at
   that version (REGISTER-PROJECT), whatever cl-repo.lock says: with
   *CLIENT-TREE-ACCEPT-WRITES-LOCK* NIL (CI) the file keeps the old version.")

(defun accept-client-package (package version)
  "Record that this process takes the client's PACKAGE VERSION
   (*ACCEPTED-CLIENT-PACKAGES*)."
  (setf *accepted-client-packages*
        (acons package version (remove package *accepted-client-packages*
                                       :key #'car :test #'string=))))

(defvar *refused-client-packages* '()
  "Names of the packages whose release in the client's own tree this process
   does not let the project registry put before the install tree: a :version
   floor asks for more (#620), or the package is installed too because a
   dependency of it is (#182).")

(defun refuse-client-package (package &key keep-version)
  "Record that the project loads PACKAGE from the install tree
   (*REFUSED-CLIENT-PACKAGES*), at the version USE-CLIENT-VERSION took with
   KEEP-VERSION."
  (unless keep-version
    (setf *accepted-client-packages*
          (remove package *accepted-client-packages* :key #'car :test #'string=)))
  (pushnew package *refused-client-packages* :test #'string=))

(defun client-releases-below (minimums)
  "Alist package → (name . minimum): the packages whose release in the
   client's own tree is older than one of MINIMUMS, an alist system name →
   version (#620). As in ASDF, a system with no :version meets any."
  (let* ((root (client-tree-root))
         (releases (and root (cl-repository-client/client-tree:newest-release-directories root)))
         (result '()))
    (when releases
      (loop for (name . minimum) in minimums
            for loaded = (dependency-client-package name)
            for primary = (asdf:primary-system-name name)
            for file = (if loaded
                           (registry-search name)
                           (let ((dir (car (gethash primary releases))))
                             (and dir (probe-file (merge-pathnames (format nil "~a.asd" primary) dir)))))
            for have = (and file (asd-form-version file name))
            for package = (or loaded primary)
            when (and have (version< have minimum)
                      (not (assoc package result :test #'string=)))
              do (push (list* package name minimum) result)))
    result))

(define-condition client-release-below-floor (error)
  ((floor :initarg :floor :reader client-release-below-floor-floor
          :documentation "(name . version), the floor.")
   (package :initarg :package :reader client-release-below-floor-package)
   (client :initarg :client :reader client-release-below-floor-client)
   (locked :initarg :locked :reader client-release-below-floor-locked)
   (cause :initarg :cause :reader client-release-below-floor-cause))
  (:documentation
   "The project needs a newer release than the client's own tree has, and the
    one cl-repo.lock names cannot be installed (#620).")
  (:report (lambda (c s)
             (format s "The project requires ~a ~a or newer. The client's own tree has ~a ~a, ~
                        and ~a ~a (cl-repo.lock) could not be installed: ~a"
                     (car (client-release-below-floor-floor c))
                     (cdr (client-release-below-floor-floor c))
                     (client-release-below-floor-package c)
                     (client-release-below-floor-client c)
                     (client-release-below-floor-package c)
                     (client-release-below-floor-locked c)
                     (client-release-below-floor-cause c)))))

(defun install-over-client-release (entry client floor)
  "INSTALL-LOCKFILE-ENTRIES of ENTRY, which the project loads in place of the
   client's release CLIENT. With FLOOR ((name . version), #620) the client's
   is no fallback: a failure signals CLIENT-RELEASE-BELOW-FLOOR."
  (if floor
      (handler-case (install-lockfile-entries (list entry))
        ((and error (not lockfile-tag-moved)) (e)
          (error 'client-release-below-floor
                 :floor floor :package (lockfile-entry-system entry) :client client
                 :locked (princ-to-string (lockfile-entry-version entry)) :cause e)))
      (install-lockfile-entries (list entry))))

(define-condition locked-releases-below-floor (error)
  ((releases :initarg :releases :reader locked-releases-below-floor-releases
             :documentation "(package locked client minimum) of each one."))
  (:documentation
   "cl-repo.lock locks packages below a :version floor of what the project
    loads, the running client's own systems included, and the client's
    releases meet the floors: the lock is old, and INSTALL-LOCKED-VERSION
    could only end in a failed build (#624). Restart: USE-CLIENT-VERSION
    takes the client's release of each and writes it into the lock.")
  (:report (lambda (c s)
             (format s "cl-repo.lock is too old for what this project loads: ~:{~a ~a ~
                        (needed: ~*~a or newer, ~2:*the client has ~a~*)~:^; ~}. Refresh the ~
                        lock: run again with --client-tree accept (takes the client's ~
                        versions and updates cl-repo.lock), or delete cl-repo.lock and run ~
                        cl-repo sync (resolves every package again)."
                     (locked-releases-below-floor-releases c)))))

(defun own-client-minimums (names)
  "Alist system name → version: the :version floors in the .asd files of the
   running client's own systems that the closure NAMES loads a part of.
   cl-stack's pins-test loads cl-oci-client/http, whose inferred dependencies
   have no floors; those are in cl-oci-client's :depends-on, which the walk
   does not reach."
  (loop for primary in (remove-duplicates (mapcar #'asdf:primary-system-name names)
                                          :test #'string=)
        for file = (and (not (implementation-system-p primary)) (registry-search primary))
        for depends-on = (and (client-own-file-p file)
                              (getf (cddr (asd-defsystem-form file primary)) :depends-on))
        when (listp depends-on)
          append (loop for dep in depends-on
                       for (name minimum) = (multiple-value-list (asdf-dep-spec dep))
                       when (and name minimum)
                         collect (cons name minimum))))

(defun highest-minimum (package minimums)
  "The highest version MINIMUMS (alist system name → version) has for PACKAGE, or NIL."
  (let ((highest nil))
    (loop for (name . minimum) in minimums
          when (and (string= name package) (or (null highest) (version< highest minimum)))
            do (setf highest minimum))
    highest))

(defun locked-releases-below (drifts minimums below)
  "(package locked client minimum) for each of DRIFTS (CLIENT-TREE-DRIFT) whose
   locked version is older than the floor MINIMUMS has for the package.
   Packages in BELOW (CLIENT-RELEASES-BELOW) are left out: the client's
   release does not meet the floor either, and the sync resolves."
  (loop for (package locked client) in drifts
        for minimum = (highest-minimum package minimums)
        when (and minimum
                  (not (mutable-tag-p locked))
                  (version< locked minimum)
                  (not (assoc package below :test #'string=)))
          collect (list package locked client minimum)))

(defun settle-client-tree-drift (names entries &key minimums resolved)
  "Signal CLIENT-TREE-VERSION-MISMATCH for each CLIENT-TREE-DRIFT of the
   closure NAMES against ENTRIES (lock entries), with the restarts
   INSTALL-LOCKED-VERSION (install the entry: the install tree is searched
   first) and USE-CLIENT-VERSION (replace the entry with the client's
   version, ACCEPT-CLIENT-PACKAGE). *CLIENT-TREE-DRIFT* picks one when no
   handler does.
   MINIMUMS, an alist system name → version, are the closure's :version
   floors. A client release below one is never taken (#620): :ACCEPT installs
   the locked version. When that is below the floor too, or the project
   already loads an installed one, there is nothing to settle here.
   Locked versions below a floor the client's releases meet are never
   installed (#624): LOCKED-RELEASES-BELOW-FLOOR names them all before
   anything is installed. RESOLVED (ENTRIES are the old lock, after a
   resolving sync): they are left as the sync resolved them.
   → (values entries reregister accepted): ENTRIES with the accepted ones
   replaced; REREGISTER true when something was installed, accepted or refused
   (register the project again); ACCEPTED true when an entry changed (write
   the lock, unless *CLIENT-TREE-ACCEPT-WRITES-LOCK* is NIL)."
  (let* ((installed nil) (accepted nil)
         (drifts (client-tree-drift names entries))
         (below (and drifts (client-releases-below minimums)))
         (loaded (and below (closure-client-packages names)))
         (outdated (and drifts
                        (locked-releases-below drifts
                                               (append (own-client-minimums names) minimums)
                                               below))))
    (flet ((entry-of (package)
             (find package entries :key #'lockfile-entry-system :test #'string=))
           (take-client-version (entry client)
             (let ((package (lockfile-entry-system entry)))
               (msg "~&; cl-repo: cl-repo.lock locks ~a ~a; taking the client's ~a~:[ ~
                     (cl-repo.lock left as it is)~;~]~%"
                    package (lockfile-entry-version entry) client
                    *client-tree-accept-writes-lock*)
               (setf entries (substitute (first (client-tree-lock-entries
                                                 (list (cons package client))))
                                         entry entries)
                     accepted t
                     ;; the registry takes the client's release from now on
                     installed t)
               (accept-client-package package client))))
      (when outdated
        (setf drifts (remove-if (lambda (drift) (assoc (first drift) outdated :test #'string=))
                                drifts))
        (when (or (not resolved) (eq *client-tree-drift* :accept))
          (restart-case
              (handler-bind ((locked-releases-below-floor
                               (lambda (c)
                                 (when (eq *client-tree-drift* :accept)
                                   (use-client-version c)))))
                (error 'locked-releases-below-floor :releases outdated))
            (use-client-version ()
              :report "Use the client's releases and write them into cl-repo.lock."
              (loop for (package nil client) in outdated
                    do (take-client-version (entry-of package) client))))))
      (dolist (drift drifts)
        (destructuring-bind (package locked client) drift
          (let ((entry (entry-of package))
                (floor (cdr (assoc package below :test #'string=))))
            (when floor
              (refuse-client-package package)
              (setf installed t))
            (unless (and floor
                         (or (version< locked (cdr floor))
                             (not (assoc package loaded :test #'string=))))
              (restart-case
                  (handler-bind ((client-tree-version-mismatch
                                   (lambda (c)
                                     (case *client-tree-drift*
                                       (:install (install-locked-version c))
                                       (:accept (if floor
                                                    (install-locked-version c)
                                                    (use-client-version c)))))))
                    (error 'client-tree-version-mismatch
                           :system package :locked locked :client client :floor floor))
                (install-locked-version ()
                  :report (lambda (s)
                            (format s "Install ~a ~a, as cl-repo.lock says, for the project."
                                    package locked))
                  (msg "~&; cl-repo: cl-repo.lock locks ~a ~a, the client's tree has ~a~
                        ~:[~*~*~;, below the required ~a ~a~]; installing ~a for the project~%"
                       package locked client floor (car floor) (cdr floor) locked)
                  (install-over-client-release entry client floor)
                  (setf installed t))
                (use-client-version ()
                  :test (lambda (c) (declare (ignore c)) (null floor))
                  :report (lambda (s)
                            (format s "Use the client's ~a ~a and write it into cl-repo.lock."
                                    package client))
                  (take-client-version entry client))))))))
    (values entries installed accepted)))

;;; A client-tree package over a replaced dependency (#182). The client
;;; process and the images it starts share one fasl root, so a system in
;;; the client's tree has one fasl path for all of them. When the project
;;; loads a client-tree package U whose dependency D it loads from the
;;; install tree (a newer D, #167, or one the lock pins), while the client
;;; loads its own D, the project image rewrites U's fasl compiled against
;;; its D, and the client then loads that fasl against the other one. U goes
;;; into the install tree too, at the client's version: its own path.

(defun dependency-spec-name (spec)
  "The system name a :depends-on SPEC names, or NIL."
  (cond ((or (stringp spec) (symbolp spec)) (asdf:coerce-name spec))
        ((and (consp spec) (eq (first spec) :version)) (dependency-spec-name (second spec)))
        ((and (consp spec) (eq (first spec) :feature)) (dependency-spec-name (third spec)))
        (t nil)))

(defun dependency-names (name)
  "Primary names of the systems NAME's registered definition depends on."
  (let ((system (asdf:registered-system name)))
    (when system
      (remove-duplicates
       (loop for spec in (asdf:system-depends-on system)
             for dep = (ignore-errors (dependency-spec-name spec))
             when dep collect (asdf:primary-system-name dep))
       :test #'string=))))

(defun client-copies-over-replaced (names)
  "(package . version), sorted, of each package the closure NAMES loads from
   the client's tree with a system that depends on a system the closure
   loads from the install tree while the client's tree holds a release of
   that system's package too (#182)."
  (let ((client-packages (client-tree-package-names))
        (result '()))
    (when client-packages
      (dolist (name names)
        (unless (implementation-system-p name)
          (multiple-value-bind (package version) (dependency-client-package name)
            (when (and package
                       (not (assoc package result :test #'string=))
                       (some (lambda (dep)
                               (and (not (implementation-system-p dep))
                                    (let ((from (installed-package (registry-search dep))))
                                      (and from
                                           (member from client-packages :test #'string=)))))
                             (dependency-names name)))
              (push (cons package version) result))))))
    (sort result #'string< :key #'car)))
