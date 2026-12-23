(defpackage :cl-repository-packager/build-matrix
  (:use :cl)
  (:import-from :cl-oci/platform #:make-platform)
  (:import-from :cl-oci/annotations
                #:+ann-title+ #:+ann-version+ #:+ann-licenses+ #:+ann-description+
                #:+ann-created+ #:+ann-authors+ #:+ann-source+ #:+ann-revision+
                #:+cl-implementation+ #:+cl-overlay-name+ #:+cl-layer-roles+ #:+cl-depends-on+
                #:+cl-depends-on-versioned+ #:+cl-provides+)
  (:import-from :cl-oci/config #:+role-source+ #:+role-native-library+
                #:+role-cffi-grovel-output+ #:+role-cffi-wrapper+ #:+role-headers+
                #:+role-documentation+ #:+role-static-library+ #:+role-build-script+)
  (:import-from :cl-repository-packager/layer-builder
                #:build-layer-from-directory #:build-layer-from-files
                #:layer-result #:layer-result-data #:layer-result-digest
                #:layer-result-size #:layer-result-role #:layer-result-title)
  (:import-from :cl-repository-packager/manifest-builder
                #:build-config-blob #:build-manifest-for-layers #:build-image-index
                #:built-manifest #:built-manifest-descriptor)
  (:import-from :cl-oci/image-index)
  (:import-from :cl-oci/descriptor)
  (:export #:package-spec
           #:define-package-spec
           #:package-spec-name
           #:package-spec-version
           #:package-spec-source-dir
           #:package-spec-description
           #:package-spec-source-url
           #:package-spec-revision
           #:package-spec-depends-on
           #:package-spec-provides
           #:package-spec-overlays
           #:overlay-spec
           #:overlay-key
           #:overlay-spec-os
           #:overlay-spec-arch
           #:overlay-spec-os-version
           #:overlay-spec-lisp
           #:overlay-spec-name
           #:overlay-spec-native-paths
           #:overlay-spec-layers
           #:parse-overlay-spec
           #:build-package
           #:build-overlay
           #:overlay-result
           #:overlay-result-blobs
           #:overlay-result-manifest
           #:build-result
           #:build-result-index-json
           #:build-result-index-digest
           #:build-result-blobs
           #:build-result-manifests))
(in-package :cl-repository-packager/build-matrix)

(defclass package-spec ()
  ((name :type string :initarg :name :accessor package-spec-name)
   (version :type (or null string) :initarg :version :accessor package-spec-version :initform nil)
   (source-dir :type pathname :initarg :source-dir :accessor package-spec-source-dir)
   (source-url :type (or null string) :initarg :source-url :accessor package-spec-source-url
               :initform nil)
   (revision :type (or null string) :initarg :revision :accessor package-spec-revision
             :initform nil)
   (license :type (or null string) :initarg :license :accessor package-spec-license :initform nil)
   (description :type (or null string) :initarg :description :accessor package-spec-description
                :initform nil)
   (author :type (or null string) :initarg :author :accessor package-spec-author :initform nil)
   (depends-on :type list :initarg :depends-on :accessor package-spec-depends-on :initform nil)
   (provides :type list :initarg :provides :accessor package-spec-provides :initform nil)
   (cffi-libraries :type list :initarg :cffi-libraries :accessor package-spec-cffi-libraries
                   :initform nil)
   (grovel-systems :type list :initarg :grovel-systems :accessor package-spec-grovel-systems
                   :initform nil)
   (header-paths :type list :initarg :header-paths :accessor package-spec-header-paths :initform nil)
   (build-requires :type list :initarg :build-requires :accessor package-spec-build-requires
                   :initform nil)
   (overlays :type list :initarg :overlays :accessor package-spec-overlays :initform nil)))

(defclass overlay-spec ()
  ((platform-os :type (or null string) :initarg :os :accessor overlay-spec-os :initform nil)
   (platform-arch :type (or null string) :initarg :arch :accessor overlay-spec-arch :initform nil)
   (platform-os-version :type (or null string) :initarg :os-version :accessor overlay-spec-os-version
                        :initform nil)
   (lisp :type (or null string) :initarg :lisp :accessor overlay-spec-lisp :initform nil)
   (name :type (or null string) :initarg :name :accessor overlay-spec-name :initform nil)
   (native-paths :type list :initarg :native-paths :accessor overlay-spec-native-paths :initform nil)
   (layers :type list :initarg :layers :accessor overlay-spec-layers :initform nil)
   (run-groveler :type boolean :initarg :run-groveler :accessor overlay-spec-run-groveler
                 :initform nil)
   (cffi-wrapper-systems :type list :initarg :cffi-wrapper-systems
                         :accessor overlay-spec-cffi-wrapper-systems :initform nil)))

(defclass build-result ()
  ((index-json :type string :initarg :index-json :accessor build-result-index-json)
   (index-digest :type string :initarg :index-digest :accessor build-result-index-digest)
   (blobs :type list :initarg :blobs :accessor build-result-blobs)
   (manifests :type list :initarg :manifests :accessor build-result-manifests)))

(defclass overlay-result ()
  ((blobs :type list :initarg :blobs :accessor overlay-result-blobs
          :documentation "List of (digest . octets) pairs for the overlay.")
   (manifest :type built-manifest :initarg :manifest :accessor overlay-result-manifest
             :documentation "The built overlay manifest.")))

(defun dep-flat-name (dep)
  "Extract flat name from a dependency (string, cons or (:feature ...))."
  (cl-oci/config:dependency-name dep))

(defun dep-versioned-string (dep)
  "Format a dependency with version constraint and feature gate: \"name\",
   \"name@>=ver\", \"name@>=ver;feature=(:or :win32 :windows)\" (#406)."
  (let ((version (cl-oci/config:dependency-version dep))
        (feature (cl-oci/config:dependency-feature dep)))
    (format nil "~a~@[@>=~a~]~@[;feature=~a~]"
            (cl-oci/config:dependency-name dep)
            version
            (and feature
                 (with-standard-io-syntax (string-downcase (prin1-to-string feature)))))))

(defmacro setf-when (place value)
  "SETF PLACE to VALUE only when VALUE is non-nil (VALUE evaluated once)."
  (let ((v (gensym "VAL")))
    `(let ((,v ,value))
       (when ,v (setf ,place ,v)))))

(defun comma-join (items &optional (key #'identity))
  "Join (KEY ITEM) of ITEMS into a comma-separated string."
  (format nil "~{~a~^,~}" (mapcar key items)))

(defun make-annotations (spec)
  "Build OCI annotation hash-table from a package-spec."
  (let ((ann (make-hash-table :test 'equal)))
    (setf (gethash +ann-title+ ann) (package-spec-name spec))
    (setf (gethash +ann-created+ ann) (format-iso-time))
    (setf-when (gethash +ann-version+ ann) (package-spec-version spec))
    (setf-when (gethash +ann-licenses+ ann) (package-spec-license spec))
    ;; Annotation values must be strings — never pass lists through to YASON.
    (setf-when (gethash +ann-description+ ann)
               (let ((d (package-spec-description spec)))
                 (if (stringp d) d (and d (princ-to-string d)))))
    (setf-when (gethash +ann-authors+ ann)
               (let ((a (package-spec-author spec)))
                 (cond ((null a) nil)
                       ((stringp a) a)
                       ((consp a) (format nil "~{~a~^, ~}" a))
                       (t (princ-to-string a)))))
    (setf-when (gethash +ann-source+ ann) (package-spec-source-url spec))
    (setf-when (gethash +ann-revision+ ann) (package-spec-revision spec))
    (when (package-spec-depends-on spec)
      (setf (gethash +cl-depends-on+ ann)
            (comma-join (package-spec-depends-on spec) #'dep-flat-name))
      (setf (gethash +cl-depends-on-versioned+ ann)
            (comma-join (package-spec-depends-on spec) #'dep-versioned-string)))
    (when (package-spec-provides spec)
      (setf (gethash +cl-provides+ ann) (comma-join (package-spec-provides spec))))
    ann))

(defun overlay-key-parts (overlay)
  "os, arch, and lisp that are present, joined. A lisp-only overlay is just the lisp."
  (format nil "~{~a~^-~}"
          (remove-if (lambda (part) (or (null part) (string= part "")))
                     (list (overlay-spec-os overlay)
                           (overlay-spec-arch overlay)
                           (overlay-spec-lisp overlay)))))

(defun overlay-platform (overlay)
  "OCI platform for OVERLAY, or NIL when both os and arch are unset.
   A lisp-only overlay must not carry a platform object: that would make it
   look like the universal manifest to clients that only check platform."
  (let ((os (overlay-spec-os overlay))
        (arch (overlay-spec-arch overlay)))
    (when (or (and os (plusp (length os)))
              (and arch (plusp (length arch))))
      (make-platform :os os
                     :architecture arch
                     :os-version (overlay-spec-os-version overlay)))))

(defun make-overlay-annotations (overlay layers)
  "Build the OCI annotation hash-table for a platform OVERLAY manifest over LAYERS."
  (let ((ann (make-hash-table :test 'equal))
        (key (overlay-key-parts overlay))
        (name (overlay-spec-name overlay)))
    (setf-when (gethash +cl-implementation+ ann) (overlay-spec-lisp overlay))
    (when (and name (plusp (length name)) (not (string-equal name key)))
      (setf (gethash +cl-overlay-name+ ann) name))
    (when (and key (plusp (length key)) (or (null name) (string-equal name key)))
      (setf (gethash +cl-overlay-name+ ann) key))
    (setf (gethash +cl-layer-roles+ ann) (comma-join layers #'layer-result-role))
    ann))

(defun format-iso-time ()
  (multiple-value-bind (sec min hr day mon yr)
      (decode-universal-time (get-universal-time) 0)
    (format nil "~4,'0d-~2,'0d-~2,'0dT~2,'0d:~2,'0d:~2,'0dZ" yr mon day hr min sec)))

(defun role-default-subdirectory (role)
  "Return default overlay subdirectory for ROLE, or NIL for package root."
  (cond
    ((string= role +role-native-library+) "native/")
    ((string= role +role-static-library+) "native/")
    ((string= role +role-cffi-wrapper+) "native/")
    ((string= role +role-cffi-grovel-output+) "grovel-cache/")
    ((string= role +role-headers+) "headers/")
    ((string= role +role-documentation+) "docs/")
    ((string= role +role-build-script+) nil)
    (t nil)))

(defun ensure-trailing-slash (string)
  "Ensure STRING ends with '/'."
  (if (and (> (length string) 0)
           (char= (char string (1- (length string))) #\/))
      string
      (concatenate 'string string "/")))

(defun normalize-role (role)
  "Normalize ROLE to a lowercase string."
  (etypecase role
    (string role)
    (symbol (string-downcase (symbol-name role)))))

(defun normalize-overlay-file-entry (entry)
  "Normalize overlay file ENTRY into (source . destination)."
  (etypecase entry
    (string (cons entry (file-namestring (pathname entry))))
    (pathname (let ((namestr (namestring entry)))
                (cons namestr (file-namestring entry))))
    (cons (cons (etypecase (car entry)
                  (string (car entry))
                  (pathname (namestring (car entry))))
                (etypecase (cdr entry)
                  (string (cdr entry))
                  (pathname (namestring (cdr entry))))))))

(defun normalize-overlay-layer (layer)
  "Normalize a user-provided overlay layer plist."
  (let* ((role-raw (getf layer :role))
         (files-raw (getf layer :files))
         (prefix-raw (getf layer :prefix)))
    (unless role-raw
      (error "Overlay layer is missing required :role key: ~s" layer))
    (unless files-raw
      (error "Overlay layer is missing required :files key: ~s" layer))
    (list :role (normalize-role role-raw)
          :files (mapcar #'normalize-overlay-file-entry files-raw)
          :prefix (when prefix-raw
                    (etypecase prefix-raw
                      (string prefix-raw)
                      (pathname (namestring prefix-raw)))))))

(defun normalize-overlay-layers (overlay-plist)
  "Normalize overlay-plist to a list of layer plists.
   Legacy :native-paths is converted into a single native-library layer."
  (let* ((layers-raw (getf overlay-plist :layers))
         (native-paths (getf overlay-plist :native-paths))
         (normalized-layers (when layers-raw
                              (mapcar #'normalize-overlay-layer layers-raw)))
         (legacy-layer
           (when native-paths
             (list (list :role +role-native-library+
                         :files (mapcar #'normalize-overlay-file-entry native-paths)
                         :prefix nil)))))
    (append normalized-layers legacy-layer)))

(defun effective-overlay-layers (overlay)
  "Return normalized layers for OVERLAY, preserving legacy native-path behavior.
   This covers direct make-instance usage where :layers may be unset."
  (let ((layers (overlay-spec-layers overlay)))
    (if layers
        layers
        (let ((native-paths (overlay-spec-native-paths overlay)))
          (when native-paths
            (list (list :role +role-native-library+
                        :files (mapcar #'normalize-overlay-file-entry native-paths)
                        :prefix nil)))))))

(defun parse-overlay-spec (plist)
  "Parse an overlay spec from a plist like (:platform (:os \"linux\" :arch \"amd64\") ...)."
  (let ((plat (getf plist :platform)))
    (make-instance 'overlay-spec
                   :name (getf plist :name)
                   :os (getf plat :os)
                   :arch (getf plat :arch)
                   :os-version (getf plat :os-version)
                   :lisp (getf plat :lisp)
                   :native-paths (getf plist :native-paths)
                   :layers (normalize-overlay-layers plist)
                   :run-groveler (getf plist :run-groveler)
                   :cffi-wrapper-systems (getf plist :cffi-wrapper-systems))))

(defun overlay-layer-tar-prefix (base-prefix layer)
  "Compute TAR prefix for an overlay layer."
  (let ((explicit-prefix (getf layer :prefix))
        (role-prefix (role-default-subdirectory (getf layer :role))))
    (cond
      (explicit-prefix
       (let ((prefix (etypecase explicit-prefix
                       (string explicit-prefix)
                       (pathname (namestring explicit-prefix)))))
         (concatenate 'string base-prefix
                      (ensure-trailing-slash (string-left-trim "/" prefix)))))
      (role-prefix (concatenate 'string base-prefix role-prefix))
      (t base-prefix))))

(defun resolve-overlay-source-path (source &key source-dir)
  "Resolve SOURCE (string/pathname) to a pathname."
  (etypecase source
    (pathname source)
    (string (if source-dir
                (merge-pathnames source source-dir)
                (pathname source)))))

(defun materialize-overlay-layer (layer &key source-dir)
  "Expand directory entries to the files inside them. Drop paths that are not on disk.
   Returns a layer plist, or NIL when nothing can be packed."
  (let ((files nil))
    (dolist (mapping (getf layer :files))
      (let ((path (resolve-overlay-source-path (car mapping) :source-dir source-dir)))
        (cond
          ((uiop:directory-exists-p path)
           (dolist (file (uiop:directory-files path))
             (push (cons (namestring file) (file-namestring file)) files)))
          ((probe-file path)
           (push mapping files)))))
    (when files
      (list :role (getf layer :role)
            :files (nreverse files)
            :prefix (getf layer :prefix)))))

(defun build-layer-from-overlay-layer (overlay-layer tar-prefix &key source-dir)
  "Build a layer-result from normalized OVERLAY-LAYER."
  (let* ((role (getf overlay-layer :role))
         (file-maps (getf overlay-layer :files))
         (pairs (mapcar (lambda (mapping)
                          (let ((src (car mapping))
                                (dst (cdr mapping)))
                            (cons dst (resolve-overlay-source-path src :source-dir source-dir))))
                        file-maps)))
    (build-layer-from-files pairs role
                            :tar-prefix (overlay-layer-tar-prefix tar-prefix overlay-layer))))

(defmacro define-package-spec (name &rest args)
  "Define a package specification for OCI packaging."
  `(make-instance 'package-spec
                  :name ,name
                  :version ,(getf args :version)
                  :source-dir ,(or (getf args :source-dir) `(uiop:getcwd))
                  :source-url ,(getf args :source-url)
                  :revision ,(getf args :revision)
                  :license ,(getf args :license)
                  :description ,(getf args :description)
                  :author ,(getf args :author)
                  :depends-on (list ,@(getf args :depends-on))
                  :provides (list ,@(getf args :provides))
                  :cffi-libraries ',(getf args :cffi-libraries)
                  :grovel-systems (list ,@(getf args :grovel-systems))
                  :header-paths (list ,@(getf args :header-paths))
                  :build-requires ',(getf args :build-requires)
                  :overlays (mapcar #'parse-overlay-spec ',(getf args :overlays))))

(defun build-package (spec &key (overlays (package-spec-overlays spec)) existing-index source-layer)
  "Build a package, or extend EXISTING-INDEX with OVERLAYS using the
   published SOURCE-LAYER. Only new blobs and manifests need uploading."
  (when (and existing-index (null source-layer))
    (error "Extending a release requires its published source layer."))
  (let ((all-blobs nil)
        (all-manifests nil)
        (manifest-descriptors (when existing-index
                                (reverse (cl-oci/image-index:image-index-manifests existing-index))))
        (ann (if existing-index (cl-oci/image-index:image-index-annotations existing-index)
                 (make-annotations spec))))
    ;; 1. Build source layer (with OCICL-compatible root directory prefix)
    (let* ((tar-prefix (format nil "~a-~a/"
                               (package-spec-name spec)
                               (or (package-spec-version spec) "latest")))
           (source-layer (or source-layer (build-layer-from-directory
                                           (package-spec-source-dir spec) +role-source+
                                           :tar-prefix tar-prefix))))
      (unless existing-index
        (setf (layer-result-title source-layer)
              (format nil "~a-~a.tar.gz"
                      (package-spec-name spec)
                      (or (package-spec-version spec) "latest")))
        (push (cons (layer-result-digest source-layer) (layer-result-data source-layer)) all-blobs)
        ;; 2. Build universal config + manifest
        (multiple-value-bind (cfg-octets cfg-digest cfg-size)
            (build-config-blob (package-spec-name spec)
                               :version (package-spec-version spec)
                               :depends-on (package-spec-depends-on spec)
                               :provides (package-spec-provides spec)
                               :layers (list source-layer)
                               :cffi-libraries (package-spec-cffi-libraries spec)
                               :grovel-systems (package-spec-grovel-systems spec)
                               :build-requires (package-spec-build-requires spec))
          (push (cons cfg-digest cfg-octets) all-blobs)
          (let ((bm (build-manifest-for-layers cfg-octets cfg-digest cfg-size
                                               (list source-layer)
                                               :annotations ann)))
            (push bm all-manifests)
            (push (built-manifest-descriptor bm) manifest-descriptors))))
      ;; 3. Build overlay manifests for each platform
      ;; Each overlay includes the source layer so that standard OCI clients
      ;; (oras pull --platform linux/amd64) get a complete, self-contained artifact.
      ;; The source blob is content-addressable -- the registry stores it once.
      (dolist (overlay overlays)
        (let ((ready (remove nil
                             (mapcar (lambda (layer)
                                       (materialize-overlay-layer
                                        layer :source-dir (package-spec-source-dir spec)))
                                     (effective-overlay-layers overlay)))))
          (when ready
            (let ((overlay-layers nil)
                  (plat (overlay-platform overlay)))
              ;; Source layer first (same blob as universal, deduped by registry)
              (push source-layer overlay-layers)
              ;; Overlay layers from unified spec (including legacy native-path fallback)
              (dolist (overlay-layer ready)
                (let ((layer (build-layer-from-overlay-layer
                              overlay-layer tar-prefix
                              :source-dir (package-spec-source-dir spec))))
                  (push layer overlay-layers)
                  (push (cons (layer-result-digest layer) (layer-result-data layer)) all-blobs)))
              ;; Build overlay config + manifest
              (setf overlay-layers (nreverse overlay-layers))
              (multiple-value-bind (cfg-octets cfg-digest cfg-size)
                  (build-config-blob (package-spec-name spec)
                                     :version (package-spec-version spec)
                                     :depends-on (package-spec-depends-on spec)
                                     :provides (package-spec-provides spec)
                                     :layers overlay-layers
                                     :cffi-libraries (package-spec-cffi-libraries spec))
                (push (cons cfg-digest cfg-octets) all-blobs)
                (let ((bm (build-manifest-for-layers cfg-octets cfg-digest cfg-size
                                                     overlay-layers
                                                     :annotations (make-overlay-annotations
                                                                   overlay overlay-layers)
                                                     :platform plat)))
                  (push bm all-manifests)
                  (push (built-manifest-descriptor bm) manifest-descriptors)))))))
      ;; 4. Build Image Index
      (multiple-value-bind (idx-json idx-digest idx-size)
          (build-image-index (nreverse manifest-descriptors) :annotations ann)
        (declare (ignore idx-size))
        (make-instance 'build-result
                       :index-json idx-json
                       :index-digest idx-digest
                       :blobs (nreverse all-blobs)
                       :manifests (nreverse all-manifests))))))

(defun build-overlay (system-name overlay &key version source-layer)
  "Build a single platform overlay without the universal manifest.
   OVERLAY is an overlay-spec. SOURCE-LAYER, when provided, is a layer-result
   for the source layer to include in the overlay manifest for OCI client
   compatibility (the blob is already in the registry, no re-upload needed).
   Returns an OVERLAY-RESULT."
  (let* ((blobs nil)
         (overlay-layers nil)
         (tar-prefix (format nil "~a-~a/" system-name (or version "latest")))
         (plat (overlay-platform overlay)))
    ;; Source layer first (if available) for OCI client compat
    (when source-layer
      (push source-layer overlay-layers))
    (dolist (overlay-layer (effective-overlay-layers overlay))
      (let ((layer (build-layer-from-overlay-layer overlay-layer tar-prefix)))
        (push layer overlay-layers)
        (push (cons (layer-result-digest layer) (layer-result-data layer)) blobs)))
    (let ((real-layers (if source-layer
                           (nreverse overlay-layers)
                           (progn
                             (unless overlay-layers
                               (error "Overlay for ~a/~a has no layers to build."
                                      (overlay-spec-os overlay) (overlay-spec-arch overlay)))
                             (nreverse overlay-layers)))))
      (multiple-value-bind (cfg-octets cfg-digest cfg-size)
          (build-config-blob system-name :version version :layers real-layers)
        (push (cons cfg-digest cfg-octets) blobs)
        (let ((bm (build-manifest-for-layers cfg-octets cfg-digest cfg-size
                                             real-layers
                                             :annotations (make-overlay-annotations
                                                           overlay real-layers)
                                             :platform plat)))
          (make-instance 'overlay-result
                         :blobs (nreverse blobs)
                         :manifest bm))))))

(defun overlay-key (overlay)
  "The platform, implementation and flavour of a spec or published descriptor.
   The generated default name follows MAKE-OVERLAY-ANNOTATIONS."
  (multiple-value-bind (platform annotations)
      (etypecase overlay
        (overlay-spec
         (values (overlay-platform overlay) (make-overlay-annotations overlay nil)))
        (cl-oci/descriptor:descriptor
         (values (cl-oci/descriptor:descriptor-platform overlay)
                 (cl-oci/descriptor:descriptor-annotations overlay))))
    (list (when platform (cl-oci/platform:platform-os platform))
          (when platform (cl-oci/platform:platform-architecture platform))
          (when platform (cl-oci/platform:platform-os-version platform))
          (when platform (cl-oci/platform:platform-variant platform))
          (when annotations (gethash +cl-implementation+ annotations))
          (when annotations (gethash +cl-overlay-name+ annotations)))))
