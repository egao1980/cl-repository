(defpackage :cl-repository-packager/asdf-plugin
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg)
  (:import-from :cl-oci/system-names #:system-cl-repo-properties)
  (:import-from :cl-repository-packager/build-matrix
                #:package-spec #:parse-overlay-spec #:build-package #:build-result)
  (:export #:package-op
           #:auto-package-spec
           #:discover-provided-systems
           #:normalize-dep
           #:collect-external-depends-on
           #:test-system-name-p
           #:filter-publish-provides
           #:native-library-components
           #:check-native-libraries
           #:native-overlay-files
           #:derived-native-overlays
           #:merge-native-overlays
           #:package-depends-on))
(in-package :cl-repository-packager/asdf-plugin)

(defclass package-op (asdf:operation) ()
  (:documentation "ASDF operation to package a system as an OCI artifact."))

(defun gate-dep (feature dep)
  "DEP (a NORMALIZE-DEP form) under FEATURE too; NIL FEATURE leaves DEP as is.
   Gates combine with :and, so the result has one (:feature ...) at most."
  (let ((inner (cl-oci/config:dependency-feature dep)))
    (cond ((null feature) dep)
          ((null inner) (list :feature feature dep))
          ((equal inner feature) dep)
          (t (list :feature (list :and feature inner) (cl-oci/config:dependency-base dep))))))

(defun normalize-dep (dep)
  "Normalize an ASDF dependency spec, preserving version constraints.
   Plain deps -> string. (:version \"name\" \"ver\") -> (\"name\" . \"ver\").
   (:feature EXPR DEP) -> (:feature EXPR <normalized DEP>): the installing Lisp
   decides (#406). (:require MOD) -> NIL (dropped by callers that remove NIL)."
  (etypecase dep
    (string (string-downcase dep))
    (symbol (string-downcase (symbol-name dep)))
    (cons
     (case (first dep)
       (:version
        (cons (string-downcase (string (second dep))) (string (third dep))))
       (:feature
        ;; (:feature <expr> <dep>) — expr may be a list, e.g. (:or :win32 …)
        (let ((inner (normalize-dep (third dep))))
          (when inner (gate-dep (second dep) inner))))
       (:require
        nil)
       (t
        (string-downcase (string (second dep))))))))

(defun test-system-name-p (name)
  "True for ASDF names that look like test systems (not primary OCI packages)."
  (let* ((n (string-downcase name))
         (len (length n)))
    (flet ((suffixp (suffix)
             (let ((slen (length suffix)))
               (and (>= len slen)
                    (string= n suffix :start1 (- len slen))))))
      (or (search "/tests" n)
          (search "/test" n)
          (suffixp "-test")
          (suffixp "-tests")))))

(defun filter-publish-provides (system-name provides)
  "Provides written into the published package. Drops test systems.
   Slash secondaries stay in the list (they live in the primary tarball).
   SYSTEM-NAME comes first: PUBLISH-PACKAGE pushes to the first name's repo."
  (let* ((primary (string-downcase (string system-name)))
         (raw (or provides (list primary)))
         (cleaned (remove-if #'test-system-name-p
                             (mapcar (lambda (s) (string-downcase (string s))) raw))))
    (cons primary (remove primary cleaned :test #'string=))))

(defun normalize-metadata-string (value)
  "Coerce ASDF metadata (author/description) to a single-line string or NIL.
   Lists (common for :author) become comma-separated; required because OCI
   annotation values must be strings (GHCR rejects JSON arrays → MANIFEST_INVALID)."
  (cond
    ((null value) nil)
    ((stringp value)
     (let ((s (string-trim '(#\Space #\Tab #\Newline #\Return) value)))
       (when (plusp (length s))
         (with-output-to-string (out)
           (loop for c across s
                 do (write-char (if (member c '(#\Newline #\Return #\Tab)) #\Space c)
                                out))))))
    ((and (consp value) (every #'stringp value))
     (normalize-metadata-string (format nil "~{~a~^, ~}" value)))
    (t (normalize-metadata-string (princ-to-string value)))))

(defun discover-provided-systems (source-dir)
  "Scan SOURCE-DIR for top-level *.asd files and extract system names from defsystem forms.
   Returns a deduplicated list of system name strings (test systems omitted)."
  (let ((names nil)
        (*read-eval* nil)
        (*package* (find-package :cl-user)))
    (dolist (asd-path (directory (merge-pathnames "*.asd" source-dir)))
      (handler-case
          (with-open-file (s asd-path :direction :input :if-does-not-exist nil)
            (when s
              (loop for form = (read s nil :eof)
                    until (eq form :eof)
                    when (and (listp form)
                              (symbolp (first form))
                              (string-equal "DEFSYSTEM" (symbol-name (first form)))
                              (second form))
                      do (let ((name (etypecase (second form)
                                       (string (second form))
                                       (symbol (string-downcase (symbol-name (second form)))))))
                           (unless (test-system-name-p name)
                             (pushnew name names :test #'string=))))))
        (error () nil)))
    (nreverse names)))

(defun same-source-tree-p (system root-dir &optional root-name)
  "True when SYSTEM belongs to the package rooted at ROOT-DIR (named ROOT-NAME).
   A package-inferred child (rove/main) has no .asd of its own, so ASDF may give
   it no source directory: a secondary of ROOT-NAME is in-tree by name, and the
   component pathname stands in for the missing directory."
  (or (and root-name
           (string= (asdf:primary-system-name system) root-name))
      (let ((d (or (asdf:system-source-directory system)
                   (asdf:component-pathname system))))
        (and d root-dir
             (let ((d (uiop:ensure-directory-pathname (or (probe-file d) d)))
                   (r (uiop:ensure-directory-pathname (or (probe-file root-dir) root-dir))))
               (or (uiop:pathname-equal d r)
                   (uiop:subpathp d r)))))))

(defun collect-external-depends-on (system &key provides)
  "Walk SYSTEM and same-tree children (package-inferred). Return external deps,
   one per name (MERGE-DEP-LISTS).
   Drops in-tree names (rove/main) so OCI annotations list real packages (dissect).
   :defsystem-depends-on counts: a consumer cannot even read the .asd without it
   (cl-stack-brotli → asdf-native).
   PROVIDES: the package's systems. A sibling .asd in the tree whose primary
   is not among them is a package of its own, so it stays a dependency with
   its version floor (#331: json-backend-jzon → json-protocol). NIL: every
   in-tree system is part of the package.
   (:feature EXPR DEP) keeps its gate (#406); an in-tree child reached under a
   gate passes it on to its own dependencies."
  (let* ((root (asdf:system-source-directory system))
         (root-name (asdf:primary-system-name system))
         (provided (mapcar #'string-downcase provides))
         (seen (make-hash-table :test #'equal))
         (external '()))
    (labels ((own-package-p (child)
               (let ((primary (asdf:primary-system-name child)))
                 (and provided
                      (string/= primary root-name)
                      (not (member primary provided :test #'string=)))))
             (walk (sys gate)
               (let ((key (cons (string-downcase (asdf:component-name sys)) gate)))
                 (unless (gethash key seen)
                   (setf (gethash key seen) t)
                   (dolist (raw (append (asdf:system-defsystem-depends-on sys)
                                        (asdf:system-depends-on sys)))
                     (let ((dep (normalize-dep raw)))
                       (when dep
                         (let* ((dep (gate-dep gate dep))
                                (child (asdf:find-system (cl-oci/config:dependency-name dep) nil)))
                           (if (and child
                                    (same-source-tree-p child root root-name)
                                    (not (own-package-p child)))
                               (walk child (cl-oci/config:dependency-feature dep))
                               (push dep external))))))))))
      (walk system nil)
      (merge-dep-lists (nreverse external)))))

;;; Native overlays by convention: a platform's overlay is every file in its
;;; directory, lib/<os>-<arch>/ by default, shipped into native/ (what the CI
;;; native publish already does with artifact directories). Nothing to declare:
;;; platforms are the lib/<os>-<arch>/ directories present. Optional keys:
;;;   :native-platforms ("linux-amd64" ("darwin-arm64" . "out/mac/"))  ; strict list
;;;   :native-directory "build/{pair}/"                                 ; template
;;; A system with asdf-native (:native-library ...) components is checked: each
;;; platform must hold every non-optional library. asdf-native is reached via
;;; FIND-SYMBOL; the packaged system loaded it, the packager doesn't need it.

(defparameter +native-oses+ '("linux" "darwin" "windows" "freebsd"))

(defun %asdf-native (name)
  (let ((pkg (find-package "ASDF-NATIVE")))
    (and pkg (find-symbol name pkg))))

(defun native-library-components (system)
  "SYSTEM's asdf-native :NATIVE-LIBRARY components in load order (modules included)."
  (let ((class (let ((sym (%asdf-native "NATIVE-LIBRARY"))) (and sym (find-class sym nil)))))
    (when class
      (labels ((walk (c)
                 (loop for child in (asdf:component-children c)
                       if (typep child class) collect child
                       else if (typep child 'asdf:parent-component) append (walk child))))
        (walk system)))))

(defun %split-pair (pair)
  (let ((dash (position #\- pair)))
    (unless (and dash (member (subseq pair 0 dash) +native-oses+ :test #'string=))
      (error "Native platform ~S is not <os>-<arch> with os in ~{~A~^, ~}" pair +native-oses+))
    (values (subseq pair 0 dash) (subseq pair (1+ dash)))))

(defun %fill-pair (template pair)
  (multiple-value-bind (os arch) (%split-pair pair)
    (dolist (sub `(("{pair}" . ,pair) ("{os}" . ,os) ("{arch}" . ,arch)) template)
      (loop for at = (search (car sub) template)
            while at
            do (setf template (concatenate 'string (subseq template 0 at) (cdr sub)
                                           (subseq template (+ at (length (car sub))))))))))

(defun check-native-libraries (system pair files)
  "Signal an error unless FILES (file names) hold a variant of every
non-optional :NATIVE-LIBRARY component of SYSTEM for PAIR."
  (let ((names (%asdf-native "NATIVE-LIBRARY-NAMES"))
        (optional-p (%asdf-native "NATIVE-LIBRARY-OPTIONAL-P"))
        (os (intern (string-upcase (%split-pair pair)) :keyword)))
    (dolist (c (native-library-components system))
      (let ((wanted (funcall names c :os (if (member os '(:darwin :linux :windows)) os :unix))))
        (unless (or (some (lambda (w) (member w files :test #'string=)) wanted)
                    (and optional-p (funcall optional-p c)))
          (error "~A: ~A has no ~A (one of ~{~A~^, ~}); found ~{~A~^, ~}"
                 (asdf:component-name system) pair (asdf:component-name c) wanted files))))))

(defun native-overlay-files (system pair dir)
  "Files of DIR (non-recursive) as (absolute . file-name) pairs, checked
against SYSTEM's :NATIVE-LIBRARY components for PAIR."
  (let* ((files (uiop:directory-files (uiop:ensure-directory-pathname dir)))
         (pairs (loop for abs in files collect (cons (namestring abs) (file-namestring abs)))))
    (unless pairs (error "~A: no files under ~A for ~A" (asdf:component-name system) dir pair))
    (check-native-libraries system pair (mapcar #'cdr pairs))
    pairs))

(defun native-platform-directories (cl-repo source-dir)
  "→ list of (pair . directory) from :NATIVE-PLATFORMS, or discovered lib/<os>-<arch>/."
  (let ((declared (getf cl-repo :native-platforms))
        (template (getf cl-repo :native-directory)))
    (if declared
        (loop for entry in declared
              for pair = (if (consp entry) (car entry) entry)
              for dir = (merge-pathnames
                         (uiop:ensure-directory-pathname
                          (if (consp entry) (cdr entry) (%fill-pair (or template "lib/{pair}/") pair)))
                         source-dir)
              do (unless (uiop:directory-exists-p dir)
                   (error ":native-platforms lists ~A but ~A does not exist" pair (namestring dir)))
              collect (cons pair dir))
        (unless template
          (loop for dir in (uiop:subdirectories (merge-pathnames "lib/" source-dir))
                for name = (car (last (pathname-directory dir)))
                when (ignore-errors (%split-pair name) t)
                  collect (cons name dir))))))

(defun derived-native-overlays (system cl-repo source-dir)
  "Overlay plists (PARSE-OVERLAY-SPEC form) for SYSTEM's native platforms.
Only for systems with :native-library components or :native-platforms."
  (when (or (getf cl-repo :native-platforms) (native-library-components system))
    (loop for (pair . dir) in (native-platform-directories cl-repo source-dir)
          collect (multiple-value-bind (os arch) (%split-pair pair)
                    (list :platform (list :os os :arch arch)
                          :layers (list (list :role "native-library"
                                              :files (native-overlay-files system pair dir))))))))

(defun %overlay-key (o)
  (list (cl-repository-packager/build-matrix:overlay-spec-os o)
        (cl-repository-packager/build-matrix:overlay-spec-arch o)
        (cl-repository-packager/build-matrix:overlay-spec-os-version o)
        (cl-repository-packager/build-matrix::overlay-spec-lisp o)))

(defun %merge-layers (into from)
  "INTO's layers plus FROM's. A FROM layer with the same role and prefix as one
in INTO adds its files to it; a destination already present keeps INTO's file."
  (let ((result (mapcar #'copy-list into)))
    (dolist (layer from result)
      (let ((same (find-if (lambda (l) (and (equal (getf l :role) (getf layer :role))
                                            (equal (getf l :prefix) (getf layer :prefix))))
                           result)))
        (if same
            (setf (getf same :files)
                  (append (getf same :files)
                          (remove-if (lambda (f) (member (cdr f) (getf same :files)
                                                         :key #'cdr :test #'string=))
                                     (getf layer :files))))
            (setf result (append result (list layer))))))))

(defun merge-native-overlays (derived explicit)
  "Overlay specs: DERIVED (from :native-library platform directories) with
EXPLICIT :overlays folded in. An unnamed explicit overlay for a derived
platform adds its layers to that overlay (headers, data files, extra
libraries); any other explicit overlay (another platform, a named flavour such
as cuda) is kept as its own overlay."
  (let ((result (copy-list derived)))
    (dolist (e explicit result)
      (let ((d (and (null (cl-repository-packager/build-matrix:overlay-spec-name e))
                    (find (%overlay-key e) result
                          :key (lambda (o) (and (null (cl-repository-packager/build-matrix:overlay-spec-name o))
                                                (%overlay-key o)))
                          :test #'equal))))
        (if d
            (setf (cl-repository-packager/build-matrix:overlay-spec-layers d)
                  (%merge-layers (cl-repository-packager/build-matrix::effective-overlay-layers d)
                                 (cl-repository-packager/build-matrix::effective-overlay-layers e)))
            (setf result (append result (list e))))))))

(defun merge-dep-lists (&rest lists)
  "The deps of LISTS (NORMALIZE-DEP forms) in order, one per name: a
   (name . version) wins over a bare name, the higher version over a lower.
   Feature gates (#406): a plain entry beats a gated one, two different gates
   join with :or."
  (let ((out '()))
    (dolist (dep (apply #'append lists))
      (let* ((name (cl-oci/config:dependency-name dep))
             (old (find name out :key #'cl-oci/config:dependency-name :test #'string=)))
        (if (null old)
            (push dep out)
            (let* ((old-version (cl-oci/config:dependency-version old))
                   (version (cl-oci/config:dependency-version dep))
                   (version (if (and version
                                     (or (null old-version) (uiop:version< old-version version)))
                                version
                                old-version))
                   (old-gate (cl-oci/config:dependency-feature old))
                   (gate (cl-oci/config:dependency-feature dep))
                   (gate (cond ((or (null old-gate) (null gate)) nil)
                               ((equal old-gate gate) gate)
                               (t (list :or old-gate gate))))
                   (merged (gate-dep gate (if version (cons name version) name))))
              (setf out (substitute merged old out :test #'equal))))))
    (nreverse out)))

(defun install-with-systems (system cl-repo)
  "The secondary systems of SYSTEM's .asd whose dependencies the package
   carries too (#164), from :cl-repo (:install (:with NAMES)). NAMES is a
   list of system names, or :ALL for every secondary system ASDF knows of
   SYSTEM's primary that is not a test system. Unfindable names are skipped
   with a warning."
  (let* ((primary (asdf:primary-system-name system))
         (with (getf (getf cl-repo :install) :with))
         (names (if (eq with :all)
                    (loop for n in (asdf:registered-systems)
                          when (and (string/= n primary)
                                    (string= (asdf:primary-system-name n) primary)
                                    (not (test-system-name-p n)))
                            collect n)
                    (mapcar (lambda (n) (string-downcase (string n)))
                            (uiop:ensure-list with)))))
    (loop for n in names
          for sys = (asdf:find-system n nil)
          if sys collect sys
            else do (msg "~&; cl-repo: :install :with ~a is not findable; skipping~%" n))))

(defun provided-siblings (system provides)
  "The sibling primary systems of SYSTEM's package: each name of PROVIDES
   that is a primary system other than SYSTEM's, found in SYSTEM's source
   tree (a same-tree .asd mounted into the package). Test systems are left
   out."
  (let ((root (asdf:system-source-directory system))
        (own (asdf:primary-system-name system)))
    (loop for name in provides
          for n = (string-downcase (string name))
          for sibling = (and (string/= n own)
                             (string= n (asdf:primary-system-name n))
                             (not (test-system-name-p n))
                             (asdf:find-system n nil))
          when (and sibling (same-source-tree-p sibling root))
            collect sibling)))

(defun package-depends-on (system-name provides)
  "The dependencies of the package built from SYSTEM-NAME that provides
   PROVIDES: the external ones of its primary, of SYSTEM-NAME when it is a
   secondary (#184), of the :cl-repo (:install (:with ...)) systems (#164),
   and of each sibling .asd the package provides (PROVIDED-SIBLINGS, #551:
   cli-protocol mounted cli-backend-clingon and lost clingon). Siblings
   outside PROVIDES stay dependencies (#331). Call it again when the
   provides list is narrowed after AUTO-PACKAGE-SPEC."
  (let* ((requested (asdf:find-system system-name))
         (secondary (unless (string= (asdf:primary-system-name requested)
                                     (asdf:component-name requested))
                      requested))
         (system (if secondary
                     (asdf:find-system (asdf:primary-system-name requested))
                     requested))
         (extra-roots (remove-duplicates
                       (append (when secondary (list secondary))
                               (install-with-systems system (system-cl-repo-properties system))
                               (provided-siblings system provides)))))
    (apply #'merge-dep-lists
           (mapcar (lambda (root) (collect-external-depends-on root :provides provides))
                   (cons system extra-roots)))))

(defun auto-package-spec (system-name &key (derive-native-overlays t))
  "Auto-generate a package-spec by introspecting a loaded ASDF system.
   Reads OCI packaging metadata from the system's :properties under :cl-repo.

   Provides resolution order:
     1. Explicit :cl-repo :provides from .asd :properties
     2. Auto-discovered from *.asd files in source-dir
     3. Fallback: (list system-name)

   Native overlays: the ones derived from the platform directories
   (DERIVED-NATIVE-OVERLAYS; skipped when DERIVE-NATIVE-OVERLAYS is NIL, as the
   CI native publish builds them from artifact directories), with explicit
   :overlays merged in (MERGE-NATIVE-OVERLAYS).

   Dependencies: the external ones of the system, and of the secondary
   systems :cl-repo (:install (:with ...)) names (INSTALL-WITH-SYSTEMS, #164).
   SYSTEM-NAME may be a secondary system: the package is its primary's, with
   the secondary's dependencies too (#184)."
  (let* ((requested (asdf:find-system system-name))
         ;; A secondary system (frugal-uuid/non-frugal) is packaged as its
         ;; primary: a slash name is no package name, and the client refuses
         ;; to install it (#184). Its dependencies come along.
         (secondary (unless (string= (asdf:primary-system-name requested)
                                     (asdf:component-name requested))
                      requested))
         (system (if secondary
                     (asdf:find-system (asdf:primary-system-name requested))
                     requested))
         (cl-repo (system-cl-repo-properties system))
         (source-dir (asdf:system-source-directory system))
         (name (asdf:component-name system))
         (provides (or (getf cl-repo :provides)
                       ;; Directory order is arbitrary. The packaged system
                       ;; comes first: PUBLISH-PACKAGE pushes to the first
                       ;; name's repo (json-protocol#19 pushed every sibling
                       ;; to json-backend-jzon).
                       (let ((found (when source-dir (discover-provided-systems source-dir))))
                         (when found
                           (if (member name found :test #'string-equal)
                               (cons name (remove name found :test #'string-equal))
                               found)))
                       (list name)))
         (depends-on (package-depends-on system-name provides)))
    (when (and secondary
               (not (member (asdf:component-name secondary) provides :test #'string-equal)))
      (setf provides (append provides (list (asdf:component-name secondary)))))
    (make-instance 'package-spec
                   :name (asdf:component-name system)
                   :version (asdf:component-version system)
                   :source-dir source-dir
                   :license (asdf:system-licence system)
                   :description (normalize-metadata-string (asdf:system-description system))
                   ;; ASDF :author may be a list (esrap) — OCI annotations require strings.
                   :author (normalize-metadata-string (asdf:system-author system))
                   :depends-on depends-on
                   :provides provides
                   :cffi-libraries (or (getf cl-repo :cffi-libraries)
                                       (mapcar #'asdf:component-name
                                               (native-library-components system)))
                   ;; Derived :native-library overlays, with explicit :overlays
                   ;; merged into the same platform or added (other platforms,
                   ;; named flavours, generic files).
                   :overlays (merge-native-overlays
                              (when derive-native-overlays
                                (mapcar #'parse-overlay-spec
                                        (derived-native-overlays system cl-repo source-dir)))
                              (mapcar #'parse-overlay-spec (getf cl-repo :overlays))))))

(defmethod asdf:perform ((op package-op) (system asdf:system))
  (let* ((spec (auto-package-spec (asdf:component-name system)))
         (result (build-package spec)))
    (msg "~&Package built: ~a~%  Index digest: ~a~%  Blobs: ~d~%  Manifests: ~d~%"
            (asdf:component-name system)
            (cl-repository-packager/build-matrix:build-result-index-digest result)
            (length (cl-repository-packager/build-matrix:build-result-blobs result))
            (length (cl-repository-packager/build-matrix:build-result-manifests result)))
    result))
