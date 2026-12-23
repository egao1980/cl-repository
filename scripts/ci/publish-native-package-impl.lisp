;;; Loaded after ensure-packager.lisp — packager/oci-client packages exist.
;;;
;;; Packaging metadata comes from the staged .asd via auto-package-spec
;;; (:version :description :license :depends-on + :properties :cl-repo).
;;; Artifact lib/ + grovel/ supply absolute overlay file lists (Lisp source
;;; stays source-only in the tarball).

(defun env (name &optional default)
  (or (uiop:getenv name) default))

(defun split-ws (s)
  (when (and s (plusp (length s)))
    (loop for start = 0 then (1+ end)
          for end = (position #\Space s :start start)
          for part = (string-trim '(#\Space #\Tab) (subseq s start end))
          unless (string= part "") collect part
          while end)))

(defun absolute-layer-files (dir)
  "Non-recursive files under DIR as (absolute-namestring . file-namestring) pairs."
  (let ((files (uiop:directory-files dir)))
    (unless files
      (error "No files under ~a" dir))
    (loop for abs in files
          collect (cons (namestring abs) (file-namestring abs)))))

(defun default-grovel-root (lib-root)
  "Sibling grovel/ next to lib/ (…/lib → …/grovel)."
  (merge-pathnames
   "grovel/"
   (uiop:pathname-parent-directory-pathname (uiop:ensure-directory-pathname lib-root))))

(defun load-system-asd (name source-dir)
  "Register SOURCE-DIR and load NAME.asd so auto-package-spec can introspect.
   Prepend to the programmatic registry built by ensure-packager
   (CL_REPOSITORY_DEST tree + configure-asdf-source-registry) — it is not
   reachable via :inherit-configuration since setup-lisp stopped exporting
   CL_SOURCE_REGISTRY, and :defsystem-depends-on (cffi-grovel, …) must still
   resolve while NAME.asd is read."
  (let* ((source-dir (uiop:ensure-directory-pathname source-dir))
         (asd (merge-pathnames (format nil "~a.asd" name) source-dir))
         (current asdf/source-registry:*source-registry-parameter*))
    (unless (probe-file asd)
      (error "No ~a (expected ~a.asd under PKG_SOURCE_DIR)" asd name))
    (asdf:initialize-source-registry
     `(:source-registry
       (:directory ,source-dir)
       ,@(if (and (listp current) (eq (first current) :source-registry))
             (rest current)
             '(:inherit-configuration))))
    (asdf:load-asd asd)
    (asdf:find-system name t)))

(defun %packager-fn (name)
  "NAME's function in the packager's asdf-plugin, or NIL. This script comes
from cl-repository@main; the packager it drives may be older (ci-base image,
a pinned packager-version), so newer entry points are looked up, not read."
  (let ((sym (find-symbol name :cl-repository-packager/asdf-plugin)))
    (and sym (fboundp sym) (symbol-function sym))))

(defun build-artifact-overlays (system lib-root grovel-root platforms-file)
  (loop for line in (uiop:read-file-lines platforms-file)
        for slash = (position #\/ line)
        when slash
          collect
          (let* ((os (subseq line 0 slash))
                 (arch (subseq line (1+ slash)))
                 (prefix (format nil "~a-~a" os arch))
                 (lib-dir (merge-pathnames (format nil "~a/" prefix) lib-root))
                 (grovel-dir (merge-pathnames (format nil "~a/" prefix) grovel-root))
                 (native-pairs (absolute-layer-files lib-dir))
                 (layers (let ((check (%packager-fn "CHECK-NATIVE-LIBRARIES")))
                           (when check
                             (funcall check system prefix (mapcar #'cdr native-pairs)))
                           (list (list :role "native-library" :files native-pairs)))))
            (when (uiop:directory-exists-p grovel-dir)
              (setf layers
                    (append layers
                            (list (list :role "cffi-grovel-output"
                                        :files (absolute-layer-files grovel-dir))))))
            (make-instance 'cl-repository-packager/build-matrix:overlay-spec
              :os os :arch arch
              :layers layers))))

(defun apply-env-overrides (spec)
  "Optional PKG_* overrides; leave .asd values when env empty."
  (let ((version (env "PKG_VERSION"))
        (description (env "PKG_DESCRIPTION"))
        (license (env "PKG_LICENSE"))
        (depends-on (split-ws (env "PKG_DEPENDS_ON" "")))
        (provides (split-ws (env "PKG_PROVIDES" "")))
        (cffi-libs (split-ws (env "PKG_CFFI_LIBS" ""))))
    (when (and version (plusp (length version)))
      (setf (cl-repository-packager/build-matrix:package-spec-version spec) version))
    (when (and description (plusp (length description)))
      (setf (cl-repository-packager/build-matrix:package-spec-description spec) description))
    (when (and license (plusp (length license)))
      (setf (cl-repository-packager/build-matrix::package-spec-license spec) license))
    (when depends-on
      (setf (cl-repository-packager/build-matrix:package-spec-depends-on spec) depends-on))
    (when provides
      (setf (cl-repository-packager/build-matrix:package-spec-provides spec) provides))
    (when cffi-libs
      (setf (cl-repository-packager/build-matrix::package-spec-cffi-libraries spec) cffi-libs)))
  spec)

(let ((name (env "PKG_NAME")))
  (unless (and name (plusp (length name)))
    (error "PKG_NAME required"))
  (unless (env "PKG_SOURCE_DIR")
    (error "PKG_SOURCE_DIR required (env prefix dropped? do not comment inside VAR=val \\)"))
  (unless (env "LIB_ROOT")
    (error "LIB_ROOT required"))
  (let* ((source-dir (uiop:ensure-directory-pathname (env "PKG_SOURCE_DIR")))
         (lib-root (uiop:ensure-directory-pathname (env "LIB_ROOT")))
         (grovel-root (uiop:ensure-directory-pathname
                       (or (env "GROVEL_ROOT")
                           (namestring (default-grovel-root lib-root)))))
         (platforms-file (env "PLATFORMS_FILE" "/tmp/platforms.txt"))
         (registry-url (env "REGISTRY_URL"))
         (namespace (env "OCI_NAMESPACE"))
         (skip-catalog (string-equal "true" (env "SKIP_CATALOG" "true")))
         (use-auth (string= "ghcr.io" (env "OCI_REGISTRY")))
         (auth (when use-auth
                 (cl-oci-client/auth:make-auth-config
                  :username (env "GITHUB_ACTOR")
                  :password (env "GITHUB_TOKEN"))))
         (reg (if use-auth
                  (cl-oci-client/registry:make-registry registry-url :auth auth)
                  (cl-oci-client/registry:make-registry registry-url))))
    ;; :defsystem-depends-on (asdf-native, cffi-grovel) load while NAME.asd is
    ;; read: install them from OCI first.
    (let ((f (find-symbol "ENSURE-DEFSYSTEM-DEPENDS-ON" :cl-repo)))
      (when (and f (fboundp f)) (funcall f source-dir)))
    (let* ((system (load-system-asd name source-dir))
           ;; Each platform's artifact directory must hold the system's
           ;; :native-library components (asdf-native), if it declares any.
           (overlays (build-artifact-overlays system lib-root grovel-root platforms-file))
           (spec (apply-env-overrides
                  ;; Older packagers have neither derivation nor the keyword.
                  (if (%packager-fn "DERIVED-NATIVE-OVERLAYS")
                      (funcall (%packager-fn "AUTO-PACKAGE-SPEC") name :derive-native-overlays nil)
                      (cl-repository-packager/asdf-plugin:auto-package-spec name)))))
      (unless overlays (error "No overlays built from ~a" platforms-file))
      ;; Staging tree is the publish source. Artifact layers are the platform
      ;; overlays; explicit .asd :overlays fold in (same platform: extra layers
      ;; such as headers or data files, a destination the artifacts already
      ;; ship is skipped; named flavours and other platforms: their own overlay).
      (setf (cl-repository-packager/build-matrix:package-spec-source-dir spec) source-dir)
      (setf (cl-repository-packager/build-matrix:package-spec-overlays spec)
            (let ((merge (%packager-fn "MERGE-NATIVE-OVERLAYS")))
              (if merge
                  (funcall merge overlays
                           (cl-repository-packager/build-matrix:package-spec-overlays spec))
                  overlays)))
      (unless (cl-repository-packager/build-matrix:package-spec-version spec)
        (error "Package ~a has no :version in .asd and PKG_VERSION unset" name))
      (let ((force (string-equal "true" (env "FORCE_PUBLISH" "false")))
            (version (cl-repository-packager/build-matrix:package-spec-version spec)))
        (format t "~%Publishing ~a:~a (auto-package-spec + artifact overlays) overlays=~{~a~^,~}~%"
                name version (uiop:read-file-lines platforms-file))
        ;; A pinned older packager predates the incremental publish API.
        (if (eq :external (nth-value 1 (find-symbol "OVERLAY-KEY" :cl-repository-packager/build-matrix)))
            (cl-repository-packager/publisher:publish-package
             reg namespace version nil spec :skip-catalog skip-catalog :skip-existing (not force))
            (progn
              (warn "Old packager: release reuse is unavailable. Upgrade packager-tag to latest.")
              (cl-repository-packager/publisher:publish-package
               reg namespace version (cl-repository-packager/build-matrix:build-package spec)
               spec :skip-catalog skip-catalog)))
        (format t "Published ~a:~a to ~a/~a~%" name version registry-url namespace)))))
