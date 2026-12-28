;;;; cl-repo prune (cl-repository#245).
;;;;
;;;; The systems store (~/.local/share/cl-repository/systems/NAME/VERSION/)
;;;; keeps every version ever installed: on one machine 139 of 516 systems
;;;; had several, 828 MB of 1.2 GB. PRUNE-PLAN works out which version
;;;; directories nothing uses any more; CMD-PRUNE reports them, and deletes
;;;; them only when asked (--delete). With them go the provides links only
;;;; those versions needed, the digest cache entries for their directories,
;;;; and their fasls under cl-repo's fasl root.
;;;;
;;;; Trees a repair swapped out (cl-repository#283) wait in replaced/ beside
;;;; the store, so a process that had loaded them kept its files; prune
;;;; removes them, and staging/ trees a failed install left behind a day ago.
;;;;
;;;; The client's own release store (~/.cl-repository-client.releases/,
;;;; which install.sh prunes) is a different tree and is never touched here.

(defpackage :cl-repository-client/prune
  (:use :cl)
  (:import-from :cl-oci/runtime #:*dry-run*)
  (:import-from :cl-repository-client/atomic-file #:sorted-subdirectories)
  (:import-from :cl-repository-client/blob-store #:old-blobs)
  (:import-from :cl-repository-client/installer
                #:systems-root #:provides-link-target #:remove-directory-link
                #:safe-path-component-p #:replaced-root #:staging-root)
  (:import-from :cl-repository-client/lookups #:forget-lookups)
  (:import-from :cl-repository-client/version-utils #:select-preferred-version)
  (:import-from :cl-repository-client/lockfile
                #:read-lockfile #:lockfile-entry-system #:lockfile-entry-version)
  (:import-from :cl-repository-client/qlot-integration
                #:read-qlfile #:read-qlfile-lock #:qlot-entry-name #:qlot-entry-ref)
  (:import-from :cl-repository-client/client-tree #:release-directory-name)
  (:import-from :cl-repository-client/asdf-integration #:fasl-key)
  (:import-from :cl-repository-client/project #:client-source-tree)
  (:import-from :cl-repository-client/own-overlay #:own-overlay-systems-root)
  (:export #:keep-reason
           #:locked-versions-in
           #:client-release-versions
           #:prune-plan
           #:prune-plan-versions
           #:prune-plan-links
           #:prune-plan-fasls
           #:prune-plan-kept
           #:prune-plan-replaced
           #:prune-plan-own-overlays
           #:pruned-version
           #:pruned-version-system
           #:pruned-version-version
           #:pruned-version-path
           #:pruned-version-bytes
           #:fasl-directories
           #:*fasl-root*
           #:apply-prune-plan
           #:cmd-prune))
(in-package :cl-repository-client/prune)

;;; The rule

(defun keep-reason (system version &key newest recent locked client)
  "Why SYSTEM VERSION stays in the store, or NIL when prune may delete it.
   NEWEST is SYSTEM's newest installed version (what ASDF prefers, so what a
   project with no lock loads: :depends-on gives minimums only). RECENT is
   the version installed last: for commit versions (cl+ssl d7a92f9…, e9de2ca…)
   \"newest\" says little, and the last install is what the last sync wanted.
   LOCKED and
   CLIENT are lists of (system . version): what lock files and qlfiles name,
   and the releases the running client is made of.
   This is the whole keep/delete rule. Rules belong in the logic family
   (policy-protocol); cl-repository's move there is deferred, so the rule is
   kept small and in this one function."
  (let ((pair (cons system version)))
    (cond ((equal version newest) :newest)
          ((equal version recent) :recent)
          ((member pair locked :test #'equalp) :locked)
          ((member pair client :test #'equalp) :client)
          (t nil))))

;;; What is in use

(defun %lock-pairs (path)
  (ignore-errors
    (mapcar (lambda (e) (cons (lockfile-entry-system e) (lockfile-entry-version e)))
            (read-lockfile path))))

(defun %qlot-pairs (entries)
  "(name . ref) for each qlot entry with a ref, and the ref without a
   leading v (a tag v1.2 installs as 1.2)."
  (loop for e in entries
        for name = (qlot-entry-name e)
        for ref = (qlot-entry-ref e)
        when (and (stringp name) (stringp ref) (plusp (length ref)))
          collect (cons name ref)
          and when (and (> (length ref) 1) (char-equal (char ref 0) #\v)
                        (digit-char-p (char ref 1)))
                collect (cons name (subseq ref 1))))

(defun locked-versions-in (place)
  "The (system . version) pairs PLACE pins: PLACE is a lock file (cl-repo.lock
   or qlfile.lock) or a project directory (its cl-repo.lock, qlfile.lock and
   qlfile). A file that does not parse pins nothing."
  (let* ((path (uiop:probe-file* place)))
    (cond
      ((null path) nil)
      ((uiop:directory-pathname-p path)
       (flet ((at (name) (uiop:probe-file* (merge-pathnames name path))))
         (append (let ((f (at "cl-repo.lock"))) (and f (%lock-pairs f)))
                 (let ((f (at "qlfile.lock")))
                   (and f (%qlot-pairs (ignore-errors (read-qlfile-lock f)))))
                 (let ((f (at "qlfile")))
                   (and f (%qlot-pairs (ignore-errors (read-qlfile f))))))))
      ((string-equal (file-namestring path) "qlfile.lock")
       (%qlot-pairs (ignore-errors (read-qlfile-lock path))))
      ((string-equal (file-namestring path) "qlfile")
       (%qlot-pairs (ignore-errors (read-qlfile path))))
      (t (%lock-pairs path)))))

(defun client-release-versions ()
  "(name . version) of each NAME-VERSION directory beside the running client
   (its release directory) and in CL_REPOSITORY_DEST."
  (let ((dirs (remove-duplicates
               (remove nil
                       (list (let ((tree (ignore-errors (client-source-tree))))
                               (and tree (uiop:pathname-parent-directory-pathname
                                          (uiop:ensure-directory-pathname tree))))
                             (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")))
               :test #'uiop:pathname-equal)))
    (loop for dir in dirs
          append (loop for sub in (ignore-errors (uiop:subdirectories dir))
                       for leaf = (car (last (pathname-directory sub)))
                       for (name version) = (and (stringp leaf)
                                                 (multiple-value-list
                                                  (release-directory-name leaf sub)))
                       when version collect (cons name version)))))

;;; The store

(defstruct pruned-version system version path bytes)

(defstruct prune-plan
  versions   ; PRUNED-VERSION list, to delete
  links      ; (link-name . package-name), provides links only they needed
  fasls      ; fasl directories of the deleted versions
  kept       ; alist reason -> count
  replaced
  own-overlays) ; PRUNED-VERSION list under OWN-OVERLAY-SYSTEMS-ROOT, to delete

(defun %leaf (dir) (car (last (pathname-directory dir))))

(defun %visible-name-p (name)
  (and (stringp name) (safe-path-component-p name) (char/= (char name 0) #\.)))

(defun directory-bytes (dir)
  "Total size of the files under DIR. Links to directories are not followed."
  (let ((total 0))
    (labels ((walk (d)
               (dolist (f (ignore-errors (uiop:directory-files d)))
                 (incf total (or (ignore-errors
                                  (with-open-file (s f :element-type '(unsigned-byte 8))
                                    (file-length s)))
                                 0)))
               (dolist (sub (ignore-errors (uiop:subdirectories d)))
                 (when (%real-directory-p sub (merge-pathnames (format nil "~a/" (%leaf sub)) d))
                   (walk sub)))))
      (walk dir))
    total))

(defun %real-directory-p (dir expected)
  "DIR's truename is EXPECTED's own (DIR is no link to elsewhere)."
  (let ((true (uiop:truename* dir))
        (parent (uiop:truename* (uiop:pathname-parent-directory-pathname
                                 (uiop:ensure-directory-pathname expected)))))
    (and true parent
         (uiop:pathname-equal true (merge-pathnames (format nil "~a/" (%leaf expected)) parent)))))

(defun package-directories (root)
  "(name . directory) of each package directory of ROOT: real directories,
   not provides links."
  (loop for dir in (ignore-errors (sorted-subdirectories root))
        for name = (%leaf dir)
        when (and (%visible-name-p name) (null (provides-link-target name)))
          collect (cons name (merge-pathnames (format nil "~a/" name) root))))

(defun version-directories (package-dir)
  "(version . directory) of the version directories of PACKAGE-DIR."
  (loop for dir in (ignore-errors (sorted-subdirectories package-dir))
        for version = (%leaf dir)
        for path = (merge-pathnames (format nil "~a/" version) package-dir)
        when (and (%visible-name-p version) (%real-directory-p dir path))
          collect (cons version path)))

(defun %asd-names (dir)
  (mapcar (lambda (p) (string-downcase (pathname-name p)))
          (ignore-errors (directory (merge-pathnames "*.asd" dir)))))

(defvar *fasl-root* nil
  "cl-repo's fasl root, <XDG_CACHE_HOME>/common-lisp/cl-repo/, one directory
   per implementation below it. NIL: that default.")

(defun %fasl-root ()
  (uiop:ensure-directory-pathname (or *fasl-root* (uiop:xdg-cache-home "common-lisp" "cl-repo"))))

(defun fasl-directories (dir)
  "Existing fasl directories of source directory DIR, one per implementation
   under the fasl root. The path below the implementation's directory is
   what this image's output translations give DIR; when they send fasls
   elsewhere (ASDF_OUTPUT_TRANSLATIONS, a Quicklisp image) the fasls are
   not ours and NIL is returned."
  (let* ((root (%fasl-root))
         (own (merge-pathnames (format nil "~a/" (fasl-key)) root))
         (mapped (ignore-errors (asdf:apply-output-translations
                                 (or (uiop:truename* dir)
                                     (uiop:ensure-directory-pathname dir)))))
         (below (and mapped (uiop:subpathp mapped own))))
    (when below
      (loop for impl in (ignore-errors (uiop:subdirectories root))
            for fasl = (merge-pathnames below impl)
            when (uiop:directory-exists-p fasl)
              collect fasl))))

(defparameter *staging-age* (* 24 60 60)
  "Seconds after which a staging tree counts as abandoned: an install that
   is still extracting has written it more recently.")

(defun replaced-trees (&key (now (get-universal-time)))
  "PRUNED-VERSIONs of the trees a repair moved to replaced/NAME/VERSION-STAMP/
   (#283), and of staging/ trees older than *STAGING-AGE* (an install that
   failed before its swap). Its version is the directory's name."
  (append
   (loop for pkg in (ignore-errors (uiop:subdirectories (replaced-root)))
         for name = (%leaf pkg)
         when (%visible-name-p name)
           append (loop for dir in (ignore-errors (uiop:subdirectories pkg))
                        for leaf = (%leaf dir)
                        when (%visible-name-p leaf)
                          collect (make-pruned-version :system name :version leaf :path dir
                                                       :bytes (directory-bytes dir))))
   (loop for dir in (ignore-errors (uiop:subdirectories (staging-root)))
         for leaf = (%leaf dir)
         for date = (ignore-errors (file-write-date dir))
         when (and (%visible-name-p leaf) date (> (- now date) *staging-age*))
           collect (make-pruned-version :system "staging" :version leaf :path dir
                                        :bytes (directory-bytes dir)))))

(defun superseded-own-overlays ()
  "PRUNED-VERSIONs of the trees INSTALL-OWN-VERSION left in own-overlay/systems/
   (#594) that are not their system's newest. A checkout that still wants one
   downloads it again."
  (loop for (name . directory) in (package-directories (own-overlay-systems-root))
        for versions = (version-directories directory)
        for newest = (select-preferred-version (mapcar #'car versions))
        append (loop for (version . path) in versions
                     unless (equal version newest)
                       collect (make-pruned-version :system name :version version :path path
                                                    :bytes (directory-bytes path)))))

(defun prune-plan (&key (root (systems-root)) locked (client (client-release-versions)))
  "What prune would delete in the store at ROOT, a PRUNE-PLAN. LOCKED and
   CLIENT are (system . version) lists (KEEP-REASON)."
  (let* ((root (uiop:ensure-directory-pathname root))
         ;; PROVIDES-LINK-TARGET looks under the installer's root.
         (cl-repository-client/installer::*systems-root* root)
         (doomed '()) (links '()) (fasls '()) (kept '()))
    (when (uiop:directory-exists-p root)
      (dolist (pkg (package-directories root))
        (destructuring-bind (name . pkg-dir) pkg
          (let* ((versions (version-directories pkg-dir))
                 (newest (select-preferred-version (mapcar #'car versions)))
                 (recent (car (first (sort (copy-list versions) #'>
                                           :key (lambda (v)
                                                  (or (ignore-errors (file-write-date (cdr v)))
                                                      0))))))
                 (gone '()) (stay '()))
            (dolist (v versions)
              (let ((reason (keep-reason name (car v) :newest newest :recent recent
                                                      :locked locked
                                                      :client client)))
                (if reason
                    (progn (push (cdr v) stay)
                           (let ((cell (assoc reason kept)))
                             (if cell (incf (cdr cell)) (push (cons reason 1) kept))))
                    (push v gone))))
            (when gone
              (dolist (v gone)
                (push (make-pruned-version :system name :version (car v) :path (cdr v)
                                           :bytes (directory-bytes (cdr v)))
                      doomed)
                (dolist (f (fasl-directories (cdr v))) (push f fasls)))
              ;; Provides links (systems/X -> systems/NAME/) only gone versions
              ;; had an X.asd for.
              (let* ((before (reduce #'union (mapcar (lambda (v) (%asd-names (cdr v))) versions)
                                     :initial-value '()))
                     (after (reduce #'union (mapcar #'%asd-names stay) :initial-value '()))
                     (lost (set-difference (set-difference before after :test #'string=)
                                           (list (string-downcase name)) :test #'string=))
                     (true (uiop:truename* pkg-dir)))
                (dolist (x lost)
                  (let ((target (and (%visible-name-p x) (provides-link-target x))))
                    (when (and target true (uiop:pathname-equal target true))
                      (push (cons x name) links))))))))))
    (make-prune-plan :versions (sort doomed (lambda (a b)
                                              (or (string< (pruned-version-system a)
                                                           (pruned-version-system b))
                                                  (and (string= (pruned-version-system a)
                                                                (pruned-version-system b))
                                                       (cl-repository-client/version-utils:version<
                                                        (pruned-version-version a)
                                                        (pruned-version-version b))))))
                     :links (nreverse links)
                     :fasls (nreverse fasls)
                     :kept (sort kept #'string< :key #'car)
                     :replaced (replaced-trees) :own-overlays (superseded-own-overlays))))

;;; Deleting

(defun %delete-tree (dir under)
  (unwind-protect
       (uiop:delete-directory-tree (uiop:ensure-directory-pathname dir)
                                   :validate (lambda (p) (uiop:subpathp p under))
                                   :if-does-not-exist :ignore)
    (forget-lookups)))

(defun apply-prune-plan (plan &key (root (systems-root)))
  "Delete what PLAN names: its version directories (only under ROOT), its
   provides links, its fasl directories (only under the fasl root)."
  (let* ((root (uiop:ensure-directory-pathname root))
         (cl-repository-client/installer::*systems-root* root)
         (fasl-root (%fasl-root)))
    (dolist (v (prune-plan-versions plan))
      (%delete-tree (pruned-version-path v) root))
    (dolist (v (prune-plan-replaced plan))
      (%delete-tree (pruned-version-path v)
                    (uiop:pathname-parent-directory-pathname root)))
    (dolist (v (prune-plan-own-overlays plan))
      (%delete-tree (pruned-version-path v) (own-overlay-systems-root)))
    (dolist (link (prune-plan-links plan))
      (ignore-errors (remove-directory-link (car link))))
    (dolist (f (prune-plan-fasls plan))
      (%delete-tree f fasl-root))
    plan))

;;; The command

(defun %size (bytes)
  (cond ((>= bytes (expt 1024 3)) (format nil "~,1f GB" (/ bytes (expt 1024.0 3))))
        ((>= bytes (expt 1024 2)) (format nil "~,1f MB" (/ bytes (expt 1024.0 2))))
        ((>= bytes 1024) (format nil "~,1f KB" (/ bytes 1024.0)))
        (t (format nil "~d B" bytes))))

(defun %fasl-bytes (plan)
  (reduce #'+ (prune-plan-fasls plan) :key #'directory-bytes))

(defun report-prune-plan (plan deleting &optional (stream *standard-output*))
  (let* ((versions (prune-plan-versions plan))
         (bytes (reduce #'+ versions :key #'pruned-version-bytes))
         (systems (remove-duplicates (mapcar #'pruned-version-system versions) :test #'string=))
         (fasl-bytes (%fasl-bytes plan)))
    (dolist (name systems)
      (let ((mine (remove name versions :key #'pruned-version-system :test-not #'string=)))
        (format stream "~&  ~a: ~{~a~^ ~}  (~a)~%" name
                (mapcar #'pruned-version-version mine)
                (%size (reduce #'+ mine :key #'pruned-version-bytes)))))
    (dolist (link (prune-plan-links plan))
      (format stream "~&  provides link ~a -> ~a~%" (car link) (cdr link)))
    (let ((replaced (prune-plan-replaced plan)))
      (dolist (v replaced)
        (format stream "~&  ~:[replaced~;abandoned~] tree ~a ~a  (~a)~%"
                (equal (pruned-version-system v) "staging")
                (pruned-version-system v) (pruned-version-version v)
                (%size (pruned-version-bytes v))))
      (when replaced
        (format stream "~&~:[Would remove~;Removed~] ~d replaced tree~:p (~a).~%"
                deleting (length replaced)
                (%size (reduce #'+ replaced :key #'pruned-version-bytes)))))
    (let ((own (prune-plan-own-overlays plan)))
      (dolist (v own)
        (format stream "~&  own-overlay tree ~a ~a  (~a)~%"
                (pruned-version-system v) (pruned-version-version v)
                (%size (pruned-version-bytes v))))
      (when own
        (format stream "~&~:[Would remove~;Removed~] ~d own-overlay tree~:p (~a).~%"
                deleting (length own) (%size (reduce #'+ own :key #'pruned-version-bytes)))))
    (format stream "~&~:[Would remove~;Removed~] ~d version~:p of ~d system~:p (~a)~
                    ~@[, ~d provides link~:p~]~@[, ~a of fasls~].~%"
            deleting (length versions) (length systems) (%size bytes)
            (let ((n (length (prune-plan-links plan)))) (and (plusp n) n))
            (and (plusp fasl-bytes) (%size fasl-bytes)))
    (format stream "~&Kept:~{ ~a ~(~a~)~^,~}.~%"
            (loop for (reason . n) in (prune-plan-kept plan) append (list n reason)))
    (unless (or deleting (and (null versions) (null (prune-plan-replaced plan))
                              (null (prune-plan-own-overlays plan))))
      (format stream "~&Run cl-repo prune --delete to remove them.~%"))))

(defun %mirrored-directory (parts)
  "The absolute directory whose fasls ASDF mirrors under PARTS. On Windows the
   first part is the drive letter (C/Users/..., #528)."
  (let ((drive (and (uiop:os-windows-p) (stringp (first parts))
                    (= 1 (length (first parts))) (alpha-char-p (char (first parts) 0)))))
    (if drive
        (uiop:parse-native-namestring
         (format nil "~a:/~{~a/~}" (first parts) (rest parts)))
        (make-pathname :directory (cons :absolute parts)))))

(defun %orphan-source-p (parts)
  "Only trust an absolute mirror below an available filesystem root."
  (let* ((top (first parts))
         (depth (cond ((member top '("Volumes" "mnt" "media" "net") :test #'string-equal) 2)
                      ((and (equal top "run") (equal (second parts) "media")) 4)
                      (t 1))))
    (and (> (length parts) depth)
         (every #'stringp parts)
         (handler-case
             (and (probe-file (%mirrored-directory (subseq parts 0 depth)))
                  (not (probe-file (%mirrored-directory parts))))
           (file-error () nil)))))

(defun %cache-children (dir)
  "Do not walk a link out of this cache. Some Lisps return resolved paths."
  (loop for child in (ignore-errors (uiop:subdirectories dir))
        when (and (uiop:pathname-equal dir (uiop:pathname-parent-directory-pathname child))
                  (uiop:pathname-equal child (uiop:truename* child)))
          collect child))

(defun %orphan-files (dir)
  "Keep unrecognized files, including links that resolve outside DIR."
  (loop for file in (ignore-errors (uiop:directory-files dir))
        for type = (pathname-type file)
        when (and type (or (member type '("fasl" "fas" "abcl" "fasc" "fsl") :test #'string-equal)
                           (uiop:string-suffix-p type "fsl"))
                  (uiop:pathname-equal dir (uiop:pathname-directory-pathname file))
                  (uiop:pathname-equal file (uiop:truename* file)))
          collect file))

(defun %prune-orphan-fasls (deleting stream)
  "Walk the cl-repo and plain ASDF mirrors separately, deepest first.
   Delete individual compiled files only, never recursively delete a mirror."
  (let* ((root (uiop:truename* (%fasl-root)))
         (parent (uiop:truename* (uiop:pathname-parent-directory-pathname (%fasl-root))))
         (count 0))
    (labels ((walk (dir parts label)
               (dolist (child (%cache-children dir))
                 (walk child (append parts (list (%leaf child))) label))
               (when (%orphan-source-p parts)
                 (let ((files (%orphan-files dir)))
                   (when files
                     (let ((bytes (loop for f in files
                                        sum (with-open-file (in f :element-type '(unsigned-byte 8)
                                                                  :if-does-not-exist nil)
                                              (if in (file-length in) 0)))))
                       (when (and deleting (%orphan-source-p parts))
                         (dolist (f files) (delete-file f))
                         (ignore-errors (uiop:delete-empty-directory dir)))
                       (incf count)
                       (format stream "~&  ~a orphan fasls ~a (~a)~%" label dir (%size bytes))))))))
      (when (and root parent (uiop:pathname-equal root (merge-pathnames
                                                        (format nil "~a/" (%leaf (%fasl-root))) parent)))
        (dolist (impl (%cache-children root)) (walk impl nil "cl-repo")))
      (when (and parent (equal "cl-repo" (%leaf (%fasl-root))))
        (dolist (impl (%cache-children parent))
          (when (some (lambda (prefix) (uiop:string-prefix-p prefix (%leaf impl)))
                      '("sbcl-" "ccl-" "ecl-" "abcl-" "clisp-" "cmucl-" "lispworks-" "allegro-"))
            (walk impl nil "ASDF")))))
    (when (and (plusp count) (not deleting))
      (format stream "~&Run cl-repo prune --delete to remove orphan fasls.~%"))))

(defvar *temporary-directories* nil
  "Where ABCL images keep their copies of fasls. NIL: UIOP's temporary
   directory, and off Windows /tmp, Java's.")

(defun %temporary-directories ()
  (or *temporary-directories*
      (remove-duplicates (list* (uiop:temporary-directory)
                                (unless (uiop:os-windows-p) (list #p"/tmp/")))
                         :test #'uiop:pathname-equal)))

(defun %abcl-copy-p (name suffix)
  "Whether NAME is cl-repo-<digits> and SUFFIX. A name with a process id,
   cl-repo-<pid>-<digits>.abcl, is not: a later ABCL image deletes it once
   that process is gone."
  (let ((start (length "cl-repo-"))
        (end (- (length name) (length suffix))))
    (and (uiop:string-prefix-p "cl-repo-" name)
         (uiop:string-suffix-p name suffix)
         (< start end)
         (every #'digit-char-p (subseq name start end)))))

(defun %abandoned-abcl-copies (directory)
  "The files ABCL images of clients up to 0.51.0 left in DIRECTORY (#626):
   cl-repo-<digits>.abcl made more than a week ago, as its image may still
   load classes from it, and its empty .bak; and each .bak alone. A copy has
   its fasl's date; its .bak has the date it was made."
  (let ((old (- (get-universal-time) (* 7 24 60 60)))
        (names (make-hash-table :test #'equal)))
    (dolist (file (ignore-errors (uiop:directory* (merge-pathnames "cl-repo-*.*" directory))))
      (setf (gethash (file-namestring file) names) file))
    (flet ((abandoned-p (name)
             (cond ((%abcl-copy-p name ".abcl")
                    (let ((made (uiop:safe-file-write-date
                                 (gethash (concatenate 'string name ".bak") names
                                          (gethash name names)))))
                      (and made (< made old))))
                   ((%abcl-copy-p name ".abcl.bak") :bak))))
      (loop for name being the hash-keys of names using (hash-value file)
            for abandoned = (abandoned-p name)
            when (if (eq abandoned :bak)
                     (let ((copy (subseq name 0 (- (length name) (length ".bak")))))
                       (or (not (gethash copy names)) (abandoned-p copy)))
                     abandoned)
              collect file))))

(defun %prune-abcl-copies (deleting stream)
  "Report the copies %ABANDONED-ABCL-COPIES finds; delete them when DELETING."
  (dolist (directory (%temporary-directories))
    (let ((files (%abandoned-abcl-copies directory)))
      (when files
        (format stream "~&  ~d abandoned ABCL file~:p in ~a (~a)~%"
                (length files) (uiop:native-namestring directory)
                (%size (loop for file in files sum (%file-bytes file))))
        (if deleting
            (dolist (file files)
              ;; another user's file in a shared directory stays
              (ignore-errors (delete-file file)))
            (format stream "~&Run cl-repo prune --delete to remove them.~%"))))))

(defun %file-bytes (file)
  (or (ignore-errors
        (with-open-file (in file :element-type '(unsigned-byte 8)) (file-length in)))
      0))

(defparameter *kept-layer-age* (* 30 24 3600)
  "Seconds after which prune drops a layer from cl-repo's own store.")

(defun %prune-kept-layers (deleting stream)
  "Report the layers pulled more than *KEPT-LAYER-AGE* ago; delete them when DELETING."
  (let ((files (old-blobs *kept-layer-age*)))
    (when files
      (format stream "~&  ~d downloaded layer~:p older than ~d days (~a)~%"
              (length files) (floor *kept-layer-age* (* 24 3600))
              (%size (loop for file in files sum (%file-bytes file))))
      (if deleting
          (dolist (file files)
            ;; another cl-repo may have deleted it
            (uiop:delete-file-if-exists file))
          (format stream "~&Run cl-repo prune --delete to remove them.~%")))))

(defun cmd-prune (&key delete locks (directory (uiop:getcwd)) (stream *standard-output*))
  "cl-repo prune: report the store's superseded versions, delete them with
   DELETE (never under --dry-run). Kept: each system's newest version, the
   versions DIRECTORY's cl-repo.lock / qlfile.lock / qlfile and each of
   LOCKS (files or project directories) name, and the running client's
   releases."
  (let* ((directory (uiop:ensure-directory-pathname directory))
         (locked (loop for place in (cons directory
                                          (mapcar (lambda (p)
                                                    (merge-pathnames (uiop:parse-native-namestring p)
                                                                     directory))
                                                  locks))
                       append (locked-versions-in place)))
         (plan (prune-plan :locked locked))
         (deleting (and delete (not *dry-run*))))
    (when deleting
      (apply-prune-plan plan))
    (report-prune-plan plan deleting stream)
    (%prune-orphan-fasls deleting stream)
    (%prune-abcl-copies deleting stream)
    (%prune-kept-layers deleting stream)
    plan))
