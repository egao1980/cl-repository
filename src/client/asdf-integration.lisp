(defpackage :cl-repository-client/asdf-integration
  (:use :cl)
  (:import-from :cl-repository-client/installer #:systems-root #:install-truename
                #:install-result-path #:install-result-name #:install-result-fresh
                #:install-result-present)
  (:import-from :cl-repository-client/integrity #:load-manifest)
  (:import-from :cl-repository-client/version-utils #:select-preferred-version)
  (:import-from :cl-oci-client/pin #:install-search-after-pin)
  (:import-from :cl-repository-client/client-tree
                #:client-tree-copies #:client-tree-copy #:newest-release-directories
                #:uninstall-client-tree-search)
  (:export #:configure-asdf-source-registry
           #:note-installed-system
           #:settle-source-registry
           #:mark-source-registry-stale
           #:*incremental-registry*
           #:*full-scans*
           #:preferred-install-trees
           #:own-install-copies
           #:*own-copies*
           #:refresh-own-copies
           #:own-copy-search
           #:registry-search
           #:own-copies-form
           #:running-client-directories
           #:*locked-versions*
           #:load-system-init-files
           #:output-translations-form
           #:fasl-key
           #:fasl-lock-form
           #:quiet-deps-form
           #:abcl-jna-form))
(in-package :cl-repository-client/asdf-integration)

(defun registry-mentions-p (parameter directory)
  "True when the :source-registry form PARAMETER has a :tree or :directory entry
   for DIRECTORY."
  (and (consp parameter)
       (eq (first parameter) :source-registry)
       (some (lambda (entry)
               (and (consp entry)
                    (member (first entry) '(:tree :directory))
                    (typep (second entry) (quote (or string pathname)))
                    (uiop:pathname-equal (uiop:ensure-directory-pathname (second entry))
                                         (uiop:ensure-directory-pathname directory))))
             (rest parameter))))

(defun fasl-key-source ()
  "roswell/fasl-key.lisp of the cl-repository-client this image runs, or NIL."
  (let ((system (asdf:registered-system "cl-repository-client")))
    (and system
         (asdf:system-source-directory system)
         (probe-file (merge-pathnames "roswell/fasl-key.lisp"
                                      (asdf:system-source-directory system))))))

(defun fasl-key ()
  "This Lisp build's directory name in cl-repo's fasl root (#408):
   roswell/fasl-key.lisp's FASL-KEY, loaded when cl-repo.ros has not. The
   implementation identifier when this client has no such file."
  (unless (find-package "CL-REPO-FASL-KEY")
    (let ((file (fasl-key-source)))
      (when file
        (load file :verbose nil :print nil))))
  (if (find-package "CL-REPO-FASL-KEY")
      (funcall (find-symbol "FASL-KEY" "CL-REPO-FASL-KEY"))
      (uiop:implementation-identifier)))

(defun output-translations-form ()
  "A form, readable before ASDF or UIOP is loaded (it names them only through
   FIND-SYMBOL), that gives the image cl-repo's own fasl root:
   <XDG_CACHE_HOME>/common-lisp/cl-repo/<key>/. cl-repo images
   run without Quicklisp; fasls compiled where Quicklisp was loaded
   (#+quicklisp code, rove) broke them through the shared ~/.cache/common-lisp
   (#121). <key> names the image's Lisp build: the form loads
   roswell/fasl-key.lisp, so a child Lisp other than this one computes its
   own (#408). The child chooses the debugger suffix at compile time (#439). An image that has Quicklisp, or that ASDF_OUTPUT_TRANSLATIONS
   configures, keeps ASDF's default. roswell/cl-repo.ros and the ci action's
   run.lisp do the same for the client image."
  (let ((file (fasl-key-source)))
    `(unless (or (member :quicklisp *features*)
                 (funcall (find-symbol "GETENVP" "UIOP") "ASDF_OUTPUT_TRANSLATIONS"))
       ,@(when file
           `((unless (find-package "CL-REPO-FASL-KEY")
               (load ,(namestring file) :verbose nil :print nil))))
       (funcall (find-symbol "INITIALIZE-OUTPUT-TRANSLATIONS" "ASDF")
                (list :output-translations
                      ,@(if file
                            '((list (list (funcall (find-symbol "XDG-CACHE-HOME" "UIOP")
                                                   "common-lisp" "cl-repo/")
                                          :**/ :*.*.*) t)
                              (list t (list :function
                                            (find-symbol "TRANSLATE-OUTPUT" "CL-REPO-FASL-KEY"))))
                            '((list t (list (funcall (find-symbol "XDG-CACHE-HOME" "UIOP")
                                                     "common-lisp" "cl-repo" :implementation)
                                            :**/ :*.*.*))))
                      :inherit-configuration)))))

(defun fasl-lock-source ()
  "roswell/fasl-lock.lisp of the cl-repository-client this image runs, or NIL.
   REGISTERED-SYSTEM, not FIND-SYSTEM: no search, so no pin check."
  (let ((system (asdf:registered-system "cl-repository-client")))
    (and system
         (asdf:system-source-directory system)
         (probe-file (merge-pathnames "roswell/fasl-lock.lisp"
                                      (asdf:system-source-directory system))))))

(defun fasl-lock-form (&optional own-directories)
  "A form, readable before ASDF is loaded and run once it is, that loads
   roswell/fasl-lock.lisp into the image: its compiles and loads of the shared
   fasl root then hold a lock per fasl, so parallel cl-repo images do not
   delete each other's fasls mid-load (#162). With OWN-DIRECTORIES (the
   project's), a file of an installed system (the store, the client's tree)
   the image has loaded is settled: what other images do to its fasl or
   dependency record no longer compiles it again (#531). NIL when this client
   has no such file."
  (flet ((resolved (directories)
           ;; absolute and resolved, as ASDF names the files it loads
           (mapcar (lambda (dir)
                     (let ((dir (uiop:ensure-directory-pathname
                                 (merge-pathnames dir (uiop:getcwd)))))
                       (namestring (or (probe-file dir) dir))))
                   directories)))
    (let ((file (fasl-lock-source)))
      (when file
        `(progn
           (unless (find-package "CL-REPO-FASL-LOCK")
             (load ,(namestring file) :verbose nil :print nil))
           ,@(when own-directories
               `((setf (symbol-value (find-symbol "*OWN-DIRECTORIES*" "CL-REPO-FASL-LOCK"))
                       ',(resolved own-directories)
                       (symbol-value (find-symbol "*INSTALLED-DIRECTORIES*" "CL-REPO-FASL-LOCK"))
                       ',(resolved (remove nil (list (systems-root) (default-client-tree))))))))))))

(defun abcl-jna-source ()
  "roswell/abcl-jna.lisp of the cl-repository-client this image runs, or NIL."
  (let ((system (asdf:registered-system "cl-repository-client")))
    (and system
         (asdf:system-source-directory system)
         (probe-file (merge-pathnames "roswell/abcl-jna.lisp"
                                      (asdf:system-source-directory system))))))

(defun abcl-jna-form (&optional (file (abcl-jna-source)))
  "A form, readable before ASDF is loaded and run once it is, that on ABCL
   loads FILE (roswell/abcl-jna.lisp) and calls its ENSURE-JNA: JNA on the
   class path before cffi-abcl loads (#403). Other Lisps skip it when it
   runs. NIL when this client has no such file."
  (when file
    `(when (member :abcl *features*)
       (unless (find-package "CL-REPO-ABCL-JNA")
         (load ,(namestring file) :verbose nil :print nil))
       (funcall (find-symbol "ENSURE-JNA" "CL-REPO-ABCL-JNA")))))

(defun quiet-deps-source ()
  "roswell/quiet-deps.lisp of the cl-repository-client this image runs, or
   NIL."
  (let ((system (asdf:registered-system "cl-repository-client")))
    (and system
         (asdf:system-source-directory system)
         (probe-file (merge-pathnames "roswell/quiet-deps.lisp"
                                      (asdf:system-source-directory system))))))

(defun quiet-deps-form (own-directories)
  "A form, readable before ASDF is loaded and run once it is, that loads
   roswell/quiet-deps.lisp into the image and makes OWN-DIRECTORIES (the
   project's) its own: the compiles of every other Lisp file then print no
   compiler notes or style-warnings, real warnings still (#248). NIL when
   this client has no such file."
  (let ((file (quiet-deps-source)))
    (when file
      `(progn
         (unless (find-package "CL-REPO-QUIET-DEPS")
           (load ,(namestring file) :verbose nil :print nil))
         (setf (symbol-value (find-symbol "*OWN-DIRECTORIES*" "CL-REPO-QUIET-DEPS"))
               ',(mapcar (lambda (dir) (namestring (uiop:ensure-directory-pathname dir)))
                         own-directories))))))

(defvar *locked-versions* nil
  "Alist system → version from the project's cl-repo.lock (REGISTER-PROJECT
   sets it); PREFERRED-INSTALL-TREES prefers these versions.")

(defun dir-leaf (dir)
  (car (last (pathname-directory dir))))

(defun preferred-install-trees (root &optional locked)
  "A (:tree DIR) per installed system under ROOT with several versions: the
   version LOCKED (alist system → version) names, else the newest. ASDF takes
   the first .asd it meets in a :tree, in path order, so an installed 0.2.0
   would shadow 0.2.2 (mime-protocol then failed on serdes-protocol 0.2.0)."
  (loop for sys-dir in (ignore-errors (uiop:subdirectories root))
        for versions = (mapcar #'dir-leaf (uiop:subdirectories sys-dir))
        when (cdr versions)
          collect (let* ((locked-version (cdr (assoc (dir-leaf sys-dir) locked :test #'string-equal)))
                         (want (if (member locked-version versions :test #'equal)
                                   locked-version
                                   (select-preferred-version versions))))
                    (list :tree (namestring (merge-pathnames (format nil "~a/" want) sys-dir))))))

;;; Bundled .asd files (#199). An image packed from a multi-system repo
;;; carries every .asd of that repo, so an old sql-backend-postgres:0.1.0
;;; install also holds sql-protocol.asd 0.1.0. ASDF takes the first .asd a
;;; :tree scan meets, and a source-registry form selects directories, not
;;; files, so no entry order can prefer sql-protocol/0.2.0/sql-protocol.asd
;;; for one system and keep the bundled sibling .asd files for the others
;;; (babel-tests.asd lives only in babel/). A search function before the
;;; source registry maps exactly the systems that resolve into another
;;; install directory back to their own install.

(defun own-install-file (name sys-dir locked)
  "NAME.asd in the version of SYS-DIR (NAME's install directory) that LOCKED
   names, else the newest. NIL when that version has no NAME.asd."
  (let* ((versions (mapcar #'dir-leaf (uiop:subdirectories sys-dir)))
         (locked-version (cdr (assoc name locked :test #'string-equal)))
         (want (if (member locked-version versions :test #'equal)
                   locked-version
                   (and versions (select-preferred-version versions)))))
    (and want (probe-file (merge-pathnames (format nil "~a/~a.asd" want name) sys-dir)))))

(defun own-install-copy (name sys-dir root-true locked)
  "(NAME . namestring of its own installed .asd) when the current source
   registry resolves NAME to a .asd inside another install directory under
   ROOT-TRUE than SYS-DIR, NAME's own; else NIL. See OWN-INSTALL-COPIES."
  (let* ((found (asdf/source-registry:sysdef-source-registry-search name))
         ;; INSTALL-TRUENAME: on Windows a bundled copy reached through a
         ;; junction must not pass for the own install (#222)
         (found-true (and found (install-truename found)))
         (own (and found-true
                   (uiop:subpathp found-true root-true)
                   (not (uiop:subpathp found-true sys-dir))
                   (own-install-file name sys-dir locked))))
    (when (and own (not (redundant-copy-p found-true own)))
      (cons name (namestring own)))))

(defun own-install-copies (root &optional locked)
  "Alist primary system name → namestring of its own installed .asd, for each
   system under ROOT that the current source registry resolves to a .asd
   inside another install directory. A system resolved outside ROOT (the
   project checkout, CL_SOURCE_REGISTRY trees) is left alone: those shadow
   installed copies on purpose."
  (let ((root-true (uiop:truename* root)))
    (when root-true
      (loop for sys-dir in (uiop:subdirectories root-true)
            for copy = (own-install-copy (dir-leaf sys-dir) sys-dir root-true locked)
            when copy collect copy))))

(defun %file-octets (file)
  (with-open-file (in file :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length in) :element-type '(unsigned-byte 8))))
      (read-sequence v in)
      v)))

(defun redundant-copy-p (found own)
  "True when loading FOUND instead of OWN changes nothing: the .asd files are
   byte-identical, OWN's install has no native/ overlay (natives install
   into the system's own directory, not into the bundles), and, when both
   installs have file manifests, FOUND's install holds every file of OWN's
   byte for byte (#516: clack-handler-hunchentoot 0.5.0.1 bundles a
   clack-socket.asd identical to clack-socket 0.2.0's, from another commit).
   Such entries are dropped from *OWN-COPIES*, which a fresh image gets on
   its command line (#212: ~500 installs made it ~12 KB, a third of
   Windows' limit)."
  (let ((own-dir (uiop:pathname-directory-pathname own)))
    (and (not (probe-file (merge-pathnames "native/" own-dir)))
         (equalp (%file-octets found) (%file-octets own))
         (let ((found-files (load-manifest (uiop:pathname-directory-pathname found)))
               (own-files (load-manifest own-dir)))
           (or (not (and found-files own-files))
               (every (lambda (entry)
                        ;; the generated registry index describes the whole package
                        (or (equal (car entry) ".cl-source-registry.cache")
                            (member entry found-files :test #'equal)))
                      own-files))))))

(defvar *own-copies* '()
  "OWN-INSTALL-COPIES of the current source registry (REFRESH-OWN-COPIES).")

(defvar *own-copies-parts* nil
  "How REFRESH-OWN-COPIES built *OWN-COPIES*, for UPDATE-OWN-COPIES:
   (root-true locked install-part client-part client-context), the client
   context being (tree-true keep-true releases) or NIL.")

(defun own-copy-search (name)
  "ASDF search function: the own install of NAME's primary system when
   *OWN-COPIES* has one, else NIL (the source registry decides)."
  (let ((file (cdr (assoc (asdf:primary-system-name name) *own-copies* :test #'string=))))
    (and file (probe-file file))))

(defun registry-search (name)
  "The .asd a fresh image with the current registry loads for NAME:
   SYSDEF-SOURCE-REGISTRY-SEARCH with *OWN-COPIES* applied."
  (or (own-copy-search name)
      (asdf/source-registry:sysdef-source-registry-search name)))

(defun running-client-directories ()
  "The running client's own directories (CL_REPOSITORY_CLIENT_DIR, the
   source directory of cl-repository-client): CLIENT-TREE-COPIES leaves what
   they provide alone, so the client's systems stay one release."
  (remove-duplicates
   (remove nil
           (list (uiop:getenv-absolute-directory "CL_REPOSITORY_CLIENT_DIR")
                 (let ((system (asdf:registered-system "cl-repository-client")))
                   (and system (asdf:system-source-directory system)))))
   :test #'uiop:pathname-equal))

(defun default-client-tree ()
  "The client tree, CL_REPOSITORY_DEST (NAME-VERSION directories), or NIL."
  (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))

(defun refresh-own-copies (&optional (root (systems-root)) (locked *locked-versions*)
                             (client-tree (default-client-tree)))
  "Recompute *OWN-COPIES* for the current source registry and put
   OWN-COPY-SEARCH first among ASDF's search functions (after the pin, #233). Call after every
   INITIALIZE-SOURCE-REGISTRY. *OWN-COPIES* maps the install tree under ROOT
   (OWN-INSTALL-COPIES) and the client tree CLIENT-TREE (CLIENT-TREE-COPIES,
   published preference or newest release, #214). The launcher's own client tree
   mapping (INSTALL-CLIENT-TREE-SEARCH) is dropped: it was computed for the
   launcher's registry, not this one."
  (uninstall-client-tree-search)
  (let* ((root-true (and (probe-file root) (uiop:truename* root)))
         (install-part (and root-true (own-install-copies root locked)))
         (keep (running-client-directories))
         (client-context
           (and client-tree
                (not (uiop:pathname-equal (uiop:ensure-directory-pathname client-tree)
                                          (uiop:ensure-directory-pathname root)))
                (let ((tree-true (uiop:truename* (uiop:ensure-directory-pathname client-tree))))
                  (and tree-true
                       (list tree-true
                             (remove nil (mapcar (lambda (dir)
                                                   (uiop:truename* (uiop:ensure-directory-pathname dir)))
                                                 keep))
                             (newest-release-directories tree-true :keep keep))))))
         (client-part (and client-context
                           (client-tree-copies client-tree :keep keep
                                                           :releases (third client-context)))))
    (setf *own-copies-parts* (list root-true locked install-part client-part client-context)
          *own-copies* (append install-part client-part)))
  (install-search-after-pin 'own-copy-search)
  *own-copies*)

(defun update-own-copies (names)
  "Recompute the entries of *OWN-COPIES* for NAMES only: the systems of an
   install REGISTER-FRESH-INSTALL just registered, and its package. The
   other entries still hold: REFRESH-OWN-COPIES computed them for the same
   registry, and their answers did not change. Without such a mapping,
   REFRESH-OWN-COPIES."
  (destructuring-bind (&optional root-true locked install-part client-part client-context)
      *own-copies-parts*
    (declare (ignore locked))
    (if (null root-true)
        (refresh-own-copies)
        (let ((names (remove-duplicates names :test #'string=)))
          (dolist (name names)
            (setf install-part (remove name install-part :key #'car :test #'string=))
            ;; named as OWN-INSTALL-COPIES lists it: a provides link stays
            ;; a link (DIRECTORY-EXISTS-P would resolve it)
            (let ((sys-dir (merge-pathnames (format nil "~a/" name) root-true)))
              (when (uiop:directory-exists-p sys-dir)
                (let ((copy (own-install-copy name sys-dir root-true *locked-versions*)))
                  (when copy (setf install-part (append install-part (list copy))))))))
          (when client-context
            (destructuring-bind (tree-true keep-true releases) client-context
              (dolist (name names)
                (let ((entry (gethash name releases)))
                  (when entry
                    (setf client-part (remove name client-part :key #'car :test #'string=))
                    (let ((copy (client-tree-copy name entry tree-true keep-true)))
                      (when copy
                        (setf client-part (sort (cons copy client-part) #'string< :key #'car)))))))))
          (setf *own-copies-parts* (list root-true *locked-versions* install-part client-part
                                         client-context)
                *own-copies* (append install-part client-part))
          (install-search-after-pin 'own-copy-search)
          *own-copies*))))

;;; Locked installs (#430). The table above is what the client's own ASDF
;;; resolves wrongly. Another Lisp's ASDF scans the store in another order
;;; (CCL's 3.3.7 met cffi-grovel/0.24.1/cffi.asd first, SBCL's 3.3.1 the
;;; cffi-examples link to cffi's own install), so a child gets every locked
;;; system's own install as well, whatever its scan finds.

(defun resolved-outside-p (name root-true)
  "True when the current source registry resolves NAME outside ROOT-TRUE (the
   project checkout, CL_SOURCE_REGISTRY trees): those shadow installs on
   purpose."
  (let* ((found (asdf/source-registry:sysdef-source-registry-search name))
         (true (and found (install-truename found))))
    (and true (not (uiop:subpathp true root-true)))))

(defun locked-install-table (&optional (root (systems-root)) (locked *locked-versions*))
  "((name . version) ...): each system under ROOT whose package LOCKED (alist
   package → version) names and whose .asd that version's install holds:
   ROOT/NAME/VERSION/NAME.asd, NAME being the package or a provides link to
   it. A system the current registry resolves outside ROOT is left out."
  (let ((root-true (and locked (probe-file root) (uiop:truename* root))))
    (when root-true
      (loop for dir in (uiop:subdirectories root-true)
            for name = (dir-leaf dir)
            for owner-dir = (install-truename dir)
            for version = (and owner-dir
                               (cdr (assoc (dir-leaf owner-dir) locked :test #'string-equal)))
            when (and version
                      (probe-file (merge-pathnames (format nil "~a/~a.asd" version name) dir))
                      (not (resolved-outside-p name root-true)))
              collect (cons name version)))))

(defun own-copies-form (&key (locked *locked-versions*) (root (systems-root)))
  "A form string, readable before ASDF is loaded (it names ASDF only through
   FIND-SYMBOL), that gives a fresh image the same own-install mapping as
   *OWN-COPIES*, then the locked install of each system LOCKED names
   (LOCKED-INSTALL-TABLE, #430): ROOT/NAME/VERSION/NAME.asd, built in the
   child. Primary names only: a secondary (package-inferred foo/bar) is left
   to ASDF's own searches. NIL when there is nothing to map. Printed without
   *PRINT-READABLY*: SBCL base-strings print as #A(...) otherwise (#190)."
  (let* ((pinned (ignore-errors (locked-install-table root locked)))
         (root-true (and pinned (uiop:truename* root))))
    (when (or *own-copies* pinned)
      (with-standard-io-syntax
          (let ((*print-readably* nil))
            (format nil "(let ((s (find-symbol \"*SYSTEM-DEFINITION-SEARCH-FUNCTIONS*\" \"ASDF\")) (table (quote ~S)) (root ~S) (pinned (quote ~S))) (setf (symbol-value s) (cons (lambda (name) (let* ((primary (funcall (find-symbol \"PRIMARY-SYSTEM-NAME\" \"ASDF\") name)) (file (cdr (assoc primary table :test (function string=)))) (version (and (string= primary name) (cdr (assoc primary pinned :test (function string=)))))) (cond (file (probe-file file)) ((and root version) (probe-file (merge-pathnames (concatenate (quote string) primary \"/\" version \"/\" primary \".asd\") root)))))) (symbol-value s))))"
                    *own-copies* (and root-true (namestring root-true)) pinned))))))

(defun under-root-tree-p (entry root)
  "ENTRY is a (:tree DIR) strictly inside ROOT: a preference entry."
  (and (consp entry) (eq (first entry) :tree)
       (typep (second entry) '(or string pathname))
       (let ((dir (uiop:ensure-directory-pathname (second entry))))
         (and (uiop:subpathp dir root) (not (uiop:pathname-equal dir root))))))

(defun with-fresh-preferences (form root)
  "FORM with the preference entries before ROOT's :tree recomputed: a version
   installed since FORM was built must win over an older one too."
  (let ((root (uiop:ensure-directory-pathname root)))
    `(:source-registry
      ,@(loop for entry in (rest form)
              unless (under-root-tree-p entry root)
                if (and (consp entry) (member (first entry) '(:tree :directory))
                        (typep (second entry) '(or string pathname))
                        (uiop:pathname-equal (uiop:ensure-directory-pathname (second entry)) root))
                  append (append (preferred-install-trees root *locked-versions*) (list entry))
                else collect entry))))

;;; Incremental registration (cl-repository#299). A full scan walks every
;;; install's whole tree; after each install of a sync that made the sync
;;; quadratic (Windows meta E2E: 2156 s of 2998 s). An install into a new
;;; directory only adds .asd files, so the registry a full scan would build
;;; is the old one plus that directory's files, each placed by the rules
;;; ASDF's COMPUTE-SOURCE-REGISTRY applies: the first source-registry entry
;;; that has a name wins (the preference trees of PREFERRED-INSTALL-TREES
;;; come before the root's :tree), and within one :tree the shallowest
;;; .asd, then the first by namestring (PREFERRED-SOURCE-PATH-P).
;;;
;;; ASDF internals used, present in ASDF 3.2 to 3.3.7 (checked: 3.2.1,
;;; 3.3.1, 3.3.7): ASDF/SOURCE-REGISTRY:*SOURCE-REGISTRY* (the hash table name →
;;; .asd), FLATTEN-SOURCE-REGISTRY and COLLECT-SUB*DIRECTORIES-ASD-FILES
;;; (exported), PREFERRED-SOURCE-PATH-P (internal, looked up by name). When
;;; one is missing, or anything else makes the incremental answer uncertain,
;;; the store is scanned in full as before.

(defvar *incremental-registry* t
  "When true, NOTE-INSTALLED-SYSTEM registers a fresh install's directory
   alone where it can, and SETTLE-SOURCE-REGISTRY skips a full scan the
   registry does not need. The environment variable CL_REPO_FULL_RESCAN,
   set to anything, turns this off: every install scans the whole store
   again, as before 0.27.74.")

(defvar *full-scans* 0
  "Full scans of the install tree (CONFIGURE-ASDF-SOURCE-REGISTRY) this
   image made.")

(defstruct (registry-scan (:conc-name scan-))
  "The registry the last full scan built, kept current by incremental
   registrations. PARAMETER and TABLE are ASDF's *SOURCE-REGISTRY-PARAMETER*
   and *SOURCE-REGISTRY* then: when either changed, someone else
   re-initialized the registry. ROOT is the systems root as the source
   registry names it, SYSTEMS-ROOT as SYSTEMS-ROOT does. BEFORE: the
   (directory . recurse) entries ahead of the root's preference trees,
   PREFS those trees, EXCLUDE the root :tree's exclusions. STALE: something
   happened that only a full scan accounts for; SETTLE-SOURCE-REGISTRY
   makes one."
  parameter table root systems-root before prefs exclude stale)

(defvar *registry-scan* nil
  "The REGISTRY-SCAN of the current source registry, or NIL.")

(defun incremental-registry-p ()
  (and *incremental-registry* (not (uiop:getenvp "CL_REPO_FULL_RESCAN"))))

(defun %source-registry-function (name)
  "The function NAME of ASDF/SOURCE-REGISTRY when this ASDF has it."
  (let* ((package (find-package "ASDF/SOURCE-REGISTRY"))
         (symbol (and package (find-symbol name package))))
    (and symbol (fboundp symbol) (symbol-function symbol))))

(defun %within-p (path directory)
  "PATH is DIRECTORY or lies below it (names only; no file system access)."
  (and (uiop:subpathp path directory) t))

(defun %entry-covers-p (entry file)
  "FILE is one a scan of ENTRY, (directory . recurse), registers."
  (destructuring-bind (directory . recurse) entry
    (if recurse
        (%within-p file directory)
        (uiop:pathname-equal (uiop:pathname-directory-pathname file) directory))))

(defun make-scan-record (parameter root)
  "The REGISTRY-SCAN for the registry INITIALIZE-SOURCE-REGISTRY just built
   from PARAMETER, or NIL when its shape is one the incremental path does
   not follow: no :tree of ROOT, an earlier :tree around ROOT, a
   .cl-source-registry.cache in ROOT, an ASDF without the internals used."
  (let ((flatten (%source-registry-function "FLATTEN-SOURCE-REGISTRY"))
        (dir (uiop:ensure-directory-pathname root)))
    (when (and flatten
               (%source-registry-function "COLLECT-SUB*DIRECTORIES-ASD-FILES")
               (%source-registry-function "PREFERRED-SOURCE-PATH-P")
               (hash-table-p asdf/source-registry:*source-registry*)
               (not (probe-file (merge-pathnames ".cl-source-registry.cache" dir))))
      (let* ((entries (funcall flatten parameter))
             ;; FLATTEN-SOURCE-REGISTRY names a directory with its symlinks
             ;; resolved (/var/folders → /private/var/folders on macOS) when
             ;; ASDF's *RESOLVE-SYMLINKS* says so, and the registry's .asd
             ;; pathnames lie under that name
             (root-dir (find-if (lambda (candidate)
                                  (and candidate
                                       (find candidate entries :key #'first
                                                               :test #'uiop:pathname-equal)))
                                (list dir (uiop:truename* dir))))
             (start (and root-dir
                         (position-if (lambda (entry) (%within-p (first entry) root-dir)) entries)))
             (end (and start
                       (position-if (lambda (entry) (uiop:pathname-equal (first entry) root-dir))
                                    entries :start start)))
             (root-entry (and end (nth end entries))))
        (when (and root-entry
                   (getf (rest root-entry) :recurse)
                   ;; between START and END only preference trees
                   (loop for entry in (subseq entries start end)
                         always (and (getf (rest entry) :recurse)
                                     (%within-p (first entry) root-dir)))
                   ;; an earlier :tree around ROOT would scan it first
                   (loop for entry in (subseq entries 0 start)
                         never (and (getf (rest entry) :recurse)
                                    (%within-p root-dir (first entry)))))
          (make-registry-scan
           :parameter parameter
           :table asdf/source-registry:*source-registry*
           :root (first root-entry)
           :systems-root (namestring (uiop:ensure-directory-pathname (systems-root)))
           :before (loop for entry in (subseq entries 0 start)
                         collect (cons (first entry) (getf (rest entry) :recurse)))
           :prefs (mapcar #'first (subseq entries start end))
           :exclude (getf (rest root-entry) :exclude)))))))

(defun record-registry-scan (parameter root)
  (setf *registry-scan* (handler-case (make-scan-record parameter root)
                          (error () nil))))

(defun current-registry-scan ()
  "*REGISTRY-SCAN* when it still describes ASDF's source registry: nobody
   re-initialized or cleared it, and the systems root is the same."
  (let ((scan *registry-scan*))
    (and scan
         (eq (scan-table scan) asdf/source-registry:*source-registry*)
         (eq (scan-parameter scan) asdf/source-registry:*source-registry-parameter*)
         (equal (scan-systems-root scan)
                (namestring (uiop:ensure-directory-pathname (systems-root))))
         scan)))

(defun mark-source-registry-stale ()
  "Note that the source registry may differ from what a full scan gives:
   the next SETTLE-SOURCE-REGISTRY scans in full."
  (when *registry-scan*
    (setf (scan-stale *registry-scan*) t)))

(defun %depth (path)
  (length (pathname-directory path)))

(defun fresh-asd-wins-p (asd current scan directory prefer)
  "True when a full scan registers ASD, from the fresh install DIRECTORY,
   for its name rather than CURRENT, the registry's answer now (or NIL).
   Two .asd files of one depth in different packages are ordered by
   namestring; a provides link can give one of them another namestring in
   a full scan, so that choice marks SCAN stale."
  (let ((root (scan-root scan)))
    (cond ((null current) t)
          ((%within-p current root)
           (cond ((%within-p current directory)
                  (funcall prefer asd current))
                 ;; a preference tree comes before the root's :tree
                 ((some (lambda (pref) (%within-p current pref)) (scan-prefs scan))
                  nil)
                 (t
                  (when (= (%depth asd) (%depth current))
                    (setf (scan-stale scan) t))
                  (funcall prefer asd current))))
          ;; an entry before the root's (the project checkout) keeps it
          ((some (lambda (entry) (%entry-covers-p entry current)) (scan-before scan))
           nil)
          ;; CURRENT came from an entry after the root's
          (t t))))

(defun register-fresh-install (result)
  "Register the install RESULT made into a new directory, alone, and update
   *OWN-COPIES* for what changed. → true when done; NIL when only a full
   scan gives the right answer: no current REGISTRY-SCAN, an install over an
   existing tree or one that removed a provides link (INSTALL-RESULT-FRESH
   false), a package with several installed versions (its preference tree
   may change), a directory a :tree scan excludes."
  (let ((scan (and (incremental-registry-p) (current-registry-scan)))
        (prefer (%source-registry-function "PREFERRED-SOURCE-PATH-P"))
        (collect (%source-registry-function "COLLECT-SUB*DIRECTORIES-ASD-FILES"))
        (path (install-result-path result)))
    (when (and scan prefer collect path (install-result-fresh result))
      (let* ((relative (uiop:subpathp (uiop:ensure-directory-pathname path)
                                      (uiop:ensure-directory-pathname (systems-root))))
             (components (and relative (rest (pathname-directory relative)))))
        (when (and relative
                   (eq (first (pathname-directory relative)) :relative)
                   (= 2 (length components))
                   (every #'stringp components)
                   (notany (lambda (c) (member c (scan-exclude scan) :test #'equal)) components))
          (let* ((directory (merge-pathnames relative (scan-root scan)))
                 (versions (uiop:subdirectories (uiop:pathname-parent-directory-pathname directory))))
            (when (and (= 1 (length versions))
                       (uiop:pathname-equal (first versions) directory))
              ;; COLLECT reads the version's own ASDF cache just like a
              ;; full scan. A cache on the entire root still disables this.
              (let ((table (scan-table scan))
                    (asds '())
                    (names '()))
                (funcall collect directory :exclude (scan-exclude scan)
                                           :collect (lambda (asd) (push asd asds)))
                (dolist (asd (nreverse asds))
                  (let ((name (pathname-name asd)))
                    (when (fresh-asd-wins-p asd (gethash name table) scan directory prefer)
                      (setf (gethash name table) asd))
                    (push name names)))
                ;; a name whose answer did not change can still need an own
                ;; copy now: its package directory may be this one
                (update-own-copies (cons (install-result-name result) names))
                t))))))))

(defun registered-present-install-p (result)
  "True when RESULT changed nothing in the store (INSTALL-RESULT-PRESENT)
   and the source registry already finds its package's .asd in its tree."
  (let ((path (install-result-path result))
        (name (install-result-name result)))
    (and (install-result-present result) path name
         (let* ((file (registry-search name))
                (file (and file (install-truename file)))
                (dir (install-truename path)))
           (and file dir (uiop:subpathp file dir) t)))))

(defun note-installed-system (result)
  "Make the systems of the install RESULT findable: nothing when the tree
   already was the image and the registry finds the package there
   (INSTALL-RESULT-PRESENT, #550: a warm sync scanned the store once per
   qlfile entry), else register its new directory alone
   (REGISTER-FRESH-INSTALL), or scan the store in full
   (CONFIGURE-ASDF-SOURCE-REGISTRY) when that is the only way to get the
   answer a full scan gives. → :PRESENT, :INCREMENTAL or :FULL."
  (cond ((registered-present-install-p result) :present)
        ((register-fresh-install result) :incremental)
        (t (configure-asdf-source-registry) :full)))

(defun settle-source-registry ()
  "At the end of a batch of installs: scan the store in full unless the
   registry already is what a full scan gives, the last full scan plus
   incremental registrations (REGISTER-FRESH-INSTALL) with nothing left
   stale. A registry someone else initialized, or none, is scanned. → true
   when it scanned."
  (let ((scan (and (incremental-registry-p) (current-registry-scan))))
    (unless (and scan (not (scan-stale scan)))
      (configure-asdf-source-registry)
      t)))

(defun configure-asdf-source-registry ()
  "Put the cl-repository systems directory on the ASDF source registry and
   re-scan it, so systems installed since the last scan are found.
   Preserves existing programmatic configuration (e.g. Quicklisp paths).
   ASDF scans a :tree once, at INITIALIZE-SOURCE-REGISTRY, so this must
   re-initialize even when the tree is already registered (0.27.1 stopped
   doing that and lost every system a sync installed: \"rove is not in the
   registry\")."
  (let ((root (systems-root)))
    (when (probe-file root)
      (let* ((root-str (namestring root))
             (current asdf/source-registry:*source-registry-parameter*)
             (new-config
               (cond
                 ;; Already registered (register-project put it after the
                 ;; checkout): keep the order — prepending would shadow the
                 ;; system under test with an older installed copy — but
                 ;; re-scan.
                 ((registry-mentions-p current root) (with-fresh-preferences current root))
                 ((and (listp current) (eq (first current) :source-registry))
                  `(:source-registry ,@(preferred-install-trees root *locked-versions*)
                                     (:tree ,root-str) ,@(rest current)))
                 (t
                  `(:source-registry ,@(preferred-install-trees root *locked-versions*)
                                     (:tree ,root-str) :inherit-configuration)))))
        (asdf:initialize-source-registry new-config)
        (incf *full-scans*)
        (refresh-own-copies root)
        (record-registry-scan new-config root)))))

(defun load-system-init-files ()
  "Deprecated no-op, kept for one release for callers' scripts.
   cl-repo no longer writes or loads cl-repo-init.lisp: a package that ships
   native libraries loads them itself at ASDF load (absolute paths from its
   native/ directory), so (asdf:load-system \"foo\") is all a consumer needs."
  nil)
