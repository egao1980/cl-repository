(defpackage :cl-repository-client/installer
  (:use :cl)
  (:import-from :babel #:octets-to-string #:string-to-octets)
  (:import-from :flexi-streams)
  (:import-from :compression-protocol)
  (:import-from :compression-backend-chipz)
  (:import-from :cl-oci/runtime #:*quiet* #:*dry-run* #:msg)
  (:import-from :cl-oci-client/registry #:registry)
  (:import-from :cl-repository-client/registry-auth #:pull-registry)
  (:import-from :cl-oci-client/pull #:pull-manifest-raw #:parse-manifest-body #:pull-blob
                #:pull-blob-to-file #:*pull-cache* #:prefetch-blobs #:take-pulled-blob)
  (:import-from :cl-oci/digest #:format-digest #:parse-digest #:compute-digest #:verify-digest
                #:verify-file-digest #:digest-hex
                #:make-digester #:digester-update #:digester-digest)
  (:import-from :cl-oci/descriptor #:descriptor #:descriptor-digest #:descriptor-media-type
                #:descriptor-size #:descriptor-annotations)
  (:import-from :cl-oci/manifest #:manifest #:manifest-layers #:manifest-config
                #:manifest-artifact-type #:manifest-annotations)
  (:import-from :cl-oci/media-types #:+cl-system-name-anchor-v1+)
  (:import-from :cl-oci/image-index #:image-index)
  (:import-from :cl-oci/config #:cl-system-config #:config-system-name #:config-layer-roles
                #:config-provides #:config-version #:config-cffi-libraries)
  (:import-from :cl-oci/serialization #:from-json)
  (:import-from :cl-oci/annotations #:+ann-title+ #:+ann-version+ #:+cl-alias-for+)
  (:import-from :yason)
  (:import-from :cl-repository-client/target-lisps
                #:*install-target* #:target-features #:target-lisp)
  (:import-from :cl-repository-client/platform-resolver
                #:features-os #:features-arch #:detect-local-platform
                #:resolve-manifests #:index-platforms #:missing-platform-overlay)
  (:import-from :cl-repository-client/integrity #:record-file-manifest
                #:verify-installed-system #:verification-result-status)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:read-sexp-file)
  (:import-from :cl-repository-client/lookups #:looking-up #:forget-lookups)
  (:import-from :cl-repository-client/blob-store #:stored-blob #:store-blob #:stored-octets)
  (:import-from :cffi)
  (:export #:install-system
           #:*replace-install*
           #:replaced-root
           #:staging-root
           #:install-swap-failed
           #:install-swap-failed-directory
           #:install-result
           #:make-install-result
           #:install-result-path
           #:install-result-name
           #:install-result-version
           #:install-result-index-digest
           #:install-result-source-digest
           #:install-result-overlay-digest
           #:install-result-overlay-digests
           #:install-result-registry-url
           #:install-result-fresh
           #:extract-layer
           #:extract-layer-stripping-prefix
           #:compute-strip-prefix
           #:systems-root
           #:system-install-path
           #:installed-package
           #:installed-index-digest
           #:install-truename
           #:parse-directory-links
           #:directory-link-failed
           #:*requested-overlay*
           #:create-provides-symlinks
           #:drop-sibling-asds
           #:provides-link-target
           #:remove-directory-link
           #:safe-path-component-p
           #:claim-system-directory
           #:drop-stale-provides-links
           #:parse-ocicl-layer-info
           #:split-package-directory
           #:client-tree-package
           #:install-result-present
           #:call-with-layer-queue
           #:install-layer-jobs
           #:*systems-root*
           #:store-directory
           #:rename-directory
           #:installed-missing-overlay))
(in-package :cl-repository-client/installer)

(defvar *systems-root* nil
  "Root directory for installed systems, or NIL for the default one
   (DEFAULT-SYSTEMS-ROOT), found when it is asked for: a saved image must
   not keep the home or XDG_DATA_HOME of the machine that built it.")

(defun default-systems-root ()
  "<XDG_DATA_HOME>/cl-repository/systems/, XDG_DATA_HOME being
   ~/.local/share/ when unset or not absolute (#294)."
  (merge-pathnames "cl-repository/systems/"
                   (or (uiop:getenv-absolute-directory "XDG_DATA_HOME")
                       (merge-pathnames ".local/share/" (user-homedir-pathname)))))

(defun install-platform ()
  "The requested Lisp determines both the store and the native manifest."
  (unless *install-target*
    (return-from install-platform (detect-local-platform)))
  (let ((features (target-features *install-target*))
        (family (target-lisp *install-target*)))
    (unless (and (plusp (length family))
                 (every (lambda (c) (or (alphanumericp c) (find c "-_"))) family))
      (error "Invalid Lisp family ~s" family))
    (multiple-value-bind (os arch) (detect-local-platform)
      (values (or (features-os features) os) (or (features-arch features) arch) family))))

(defun systems-root ()
  ;; Keep the target outside the default ASDF :tree, with its own staging
  ;; directories, aliases and digest cache.
  (let ((root (or *systems-root* (default-systems-root))))
    (if *install-target*
        (multiple-value-bind (os arch implementation) (install-platform)
          (merge-pathnames (format nil "targets/~a-~a-~a/systems/" os arch implementation)
                           (uiop:pathname-parent-directory-pathname root)))
        root)))

(defun safe-path-component-p (string)
  "T when STRING is safe to use as a single directory component under
   *systems-root*: non-empty, no path separators, not a dot-only name."
  (and (stringp string)
       (plusp (length string))
       (not (find #\/ string))
       (not (find #\\ string))
       (not (find #\Null string))
       (not (every (lambda (ch) (char= ch #\.)) string)))) ; rejects "." and ".."

(defun check-path-component (string what)
  "Signal an error unless STRING is a safe path component. Returns STRING.
   Guards against traversal via registry-controlled names/versions."
  (unless (safe-path-component-p string)
    (error "Unsafe ~a ~s: must be a single path component" what string))
  string)

(defun system-install-path (name version)
  "Path where a system version gets installed."
  (check-path-component name "system name")
  (check-path-component version "version")
  (merge-pathnames (format nil "~a/~a/" name version) (systems-root)))

;;; #226: an install directory records the index digest it was installed
;;; from. A tag pushed again (xml-protocol:0.1.0) names another digest; the
;;; old tree, with an .asd the new image no longer carries, then no longer
;;; counts as the locked install.

(defparameter +installed-digest-file+ ".cl-repo-digest")

(defun installed-index-digest (dir)
  "The index digest the install directory DIR was installed from, or NIL when
   DIR records none (installed by a client before 0.27.56). Another process
   may be replacing the file (a rename over it): a read that finds it gone
   or locked is tried again a few times before the answer is NIL (#525)."
  (let ((file (merge-pathnames +installed-digest-file+ (uiop:ensure-directory-pathname dir))))
    (loop for attempt from 1
          do (handler-case
                 (return
                  (with-open-file (in file :if-does-not-exist nil)
                    (when in
                      (let ((text (string-trim '(#\Space #\Tab #\Newline #\Return)
                                               (or (read-line in nil) ""))))
                        (and (plusp (length text)) text)))))
               (file-error (e)
                 (when (>= attempt 5)
                   (error e))
                 (sleep 0.1))))))

(defun record-installed-index-digest (dir digest)
  "Record DIGEST in DIR's +INSTALLED-DIGEST-FILE+. A DIR that records it
   already is left alone, and a write that fails while another process
   records the same digest counts as done: two installs of one package into
   the shared store write the same file at once, and on Windows one of them
   failed with the file missing (#525)."
  (unless (equal digest (installed-index-digest dir))
    (handler-case
        (with-atomic-output-file
            (out (merge-pathnames +installed-digest-file+ (uiop:ensure-directory-pathname dir)))
          (write-string digest out))
      (file-error (e)
        (unless (equal digest (installed-index-digest dir))
          (error e))))))

;;; #657: an install for another Lisp or platform says that its package has
;;; native overlays and none of them is the target's.

(defparameter +missing-overlay-file+ ".cl-repo-no-overlay.sexp")

(defun record-missing-overlay (dir index overlay-descs os arch)
  "Record in DIR, the tree of an install for *INSTALL-TARGET*, the platforms
   INDEX has overlays for when OVERLAY-DESCS holds none for OS/ARCH."
  (when (and *install-target*
             (missing-platform-overlay index overlay-descs :os os :arch arch))
    (with-atomic-output-file (out (merge-pathnames +missing-overlay-file+ dir))
      (with-standard-io-syntax
          (prin1 (mapcar (lambda (platform) (coerce platform '(simple-array character (*))))
                         (index-platforms index))
                 out)))))

(defun installed-missing-overlay (dir)
  "The platforms the package installed in DIR has native overlays for, when it
   was installed without the one of its target. NIL otherwise."
  (let ((file (probe-file (merge-pathnames +missing-overlay-file+
                                           (uiop:ensure-directory-pathname dir)))))
    (and file (read-sexp-file file))))

;;; #283: a tree that is not the image of its tag any more is installed
;;; again beside the old one and swapped in. Emptying it in place (#226)
;;; pulled files out from under a process that had loaded it, and a tree
;;; that records no digest (installed before 0.27.56) was never repaired:
;;; cffi 0.24.1 kept a cffi-grovel.asd the current image no longer has.
;;; The new tree is extracted under staging/, outside the systems :tree, so
;;; no ASDF scan sees it half written; the old one is renamed to
;;; replaced/NAME/VERSION-STAMP/ and the new one into its place, two
;;; renames on one file system. Files a process has open stay readable,
;;; mapped libraries stay mapped; `cl-repo prune` removes the old tree.

(defvar *replace-install* nil
  "True while a stale tree is repaired (REPAIR-INSTALLED-TREE): an install
   over an existing directory goes through a fresh sibling even when the
   directory records no digest, or the one being installed.")

(defun store-directory (leaf)
  "LEAF/ beside the systems root, as .../cl-repository/replaced/: outside
   the systems :tree, so no ASDF scan finds its .asd files."
  (merge-pathnames (format nil "~a/" leaf)
                   (uiop:pathname-parent-directory-pathname
                    (uiop:ensure-directory-pathname (systems-root)))))

(defun replaced-root ()
  "Where replaced install trees wait for `cl-repo prune`."
  (store-directory "replaced"))

(defun staging-root ()
  "Where a replacing install extracts before it is swapped in."
  (store-directory "staging"))

(defun install-stamp ()
  "A name part no two installs share: UTC time and a random suffix."
  (multiple-value-bind (s mi h d mo y) (decode-universal-time (get-universal-time) 0)
    (format nil "~4,'0d~2,'0d~2,'0dT~2,'0d~2,'0d~2,'0dZ-~36r"
            y mo d h mi s (random (expt 36 4) (make-random-state t)))))

(defun replace-install-p (dir index-digest)
  "True when an install of INDEX-DIGEST into DIR goes through a fresh
   sibling: DIR exists and records another digest, or records none under
   *REPLACE-INSTALL*. A tree that records INDEX-DIGEST is that image
   already and is never swapped: the registry's cffi:0.24.1 named the
   cffi-grovel image, and a repair of cffi swapped cffi-grovel's tree for an
   identical one."
  (and (uiop:directory-exists-p dir)
       (let ((have (installed-index-digest dir)))
         (if have
             (and index-digest (not (equal have index-digest)))
             *replace-install*))))

(define-condition install-swap-failed (error)
  ((directory :initarg :directory :reader install-swap-failed-directory)
   (cause :initarg :cause :reader install-swap-failed-cause))
  (:documentation
   "The fresh tree of a replacing install could not be put in place of the
    old one. The old tree stays where it was.")
  (:report (lambda (c s)
             (format s "cl-repo: could not replace ~a with a fresh install: ~a"
                     (uiop:native-namestring (install-swap-failed-directory c))
                     (install-swap-failed-cause c)))))

(defun rename-directory (from to)
  (rename-file (uiop:ensure-directory-pathname from) (uiop:ensure-directory-pathname to)))

(defun swap-install-directory (staging dir name version)
  "Put the tree STAGING in place of DIR, the install directory of NAME
   VERSION. DIR is moved to replaced/NAME/VERSION-STAMP/ first and kept
   there. When STAGING cannot follow it, DIR is moved back and
   INSTALL-SWAP-FAILED is signalled. → where the old tree went."
  (let ((aside (merge-pathnames (format nil "~a/~a-~a/" name version (install-stamp))
                                (replaced-root))))
    (ensure-directories-exist (uiop:pathname-parent-directory-pathname aside))
    (handler-case (rename-directory dir aside)
      (error (e) (error 'install-swap-failed :directory dir :cause e)))
    (handler-case (rename-directory staging dir)
      (error (e)
        (handler-case (rename-directory aside dir)
          (error (back)
            (msg "~&; cl-repo: could not move ~a back to ~a: ~a~%"
                 (uiop:native-namestring aside) (uiop:native-namestring dir) back)))
        (error 'install-swap-failed :directory dir :cause e)))
    aside))

(defvar *written-digests* nil
  "While an install extracts its layers (CALL-WITH-INSTALL-DIRECTORY): an
   EQUALP table, namestring of each file written to (namestring . digest),
   the digest (\"sha256:...\") computed as the file was written, or
   (namestring . NIL) once two names that differ only in case were written:
   one file where the file system ignores case. RECORD-FILE-MANIFEST takes
   these digests (WRITTEN-DIGEST) and does not read the files again: reading
   2638 files back was 6 s of a 73 s install (#579). NIL elsewhere.")

(defun note-written-digest (path digest)
  "Note DIGEST, a string, as that of the file just written at PATH."
  (when *written-digests*
    (let* ((name (namestring path))
           (known (gethash name *written-digests*)))
      (setf (gethash name *written-digests*)
            (cons name (and (or (null known)
                                (and (cdr known) (string= name (car known))))
                            digest))))))

(defun written-digest (path)
  "The digest noted for the file PATH as this install wrote it, or NIL."
  (when *written-digests*
    (let* ((name (namestring path))
           (known (gethash name *written-digests*)))
      (and known (string= name (car known)) (cdr known)))))

(defvar *private-tree* nil
  "True while an install extracts into a staging tree of its own: nothing reads
   it before one rename publishes it whole, so its files are written in place.")

(defun call-with-install-directory (name version index-digest fn)
  "Extract new and replacement versions outside the scanned systems tree.
   Publish a complete version with its digest in one rename. Existing
   compatible installations still accept overlays and repairs in place.
   The digests of the files FN extracts are kept for its file manifest
   (*WRITTEN-DIGESTS*)."
  (let* ((dir (system-install-path name version))
         (existing (uiop:directory-exists-p dir))
         (*written-digests* (make-hash-table :test 'equalp)))
    (when (and existing (not (replace-install-p dir index-digest)))
      (return-from call-with-install-directory
        (unwind-protect (funcall fn dir)
          (forget-lookups))))
    (let ((staging (merge-pathnames (format nil "~a-~a-~a/" name version (install-stamp))
                                    (staging-root))))
      (unwind-protect
           (progn
             (ensure-directories-exist staging)
             (multiple-value-prog1 (let ((*private-tree* t)) (funcall fn staging))
               (when index-digest
                 (record-installed-index-digest staging index-digest))
               (cond
                 (existing
                  (let ((aside (swap-install-directory staging dir name version)))
                    (msg "~&; cl-repo: replaced ~a; the old tree is in ~a until cl-repo prune~%"
                         (uiop:native-namestring dir) (uiop:native-namestring aside))))
                 (t
                  (ensure-directories-exist (uiop:pathname-parent-directory-pathname dir))
                  (handler-case (rename-directory staging dir)
                    (file-error (e)
                      ;; A concurrent sync can win the rename. Only its
                      ;; complete, matching image satisfies this install.
                      (unless (and index-digest
                                   (equal index-digest (installed-index-digest dir)))
                        (error e))))))))
        (forget-lookups)
        (when (probe-file staging)
          (uiop:delete-directory-tree staging
                                      :validate (lambda (p) (uiop:subpathp p (staging-root)))
                                      :if-does-not-exist :ignore))))))

(defun installed-package (file)
  "(values package version) of the install directory systems/PACKAGE/VERSION/
   that FILE lies in, reached through a provides link or not. NIL for a file
   outside the install tree."
  (when file
    (looking-up ('installed-package (namestring file) (namestring (systems-root)))
                (let ((root (uiop:truename* (systems-root)))
                      (true (install-truename file)))
                  (when (and root true (uiop:subpathp true root))
                    (let ((below (nthcdr (length (pathname-directory root)) (pathname-directory true))))
                      (when (and (stringp (first below)) (stringp (second below)))
                        (values (first below) (second below)))))))))

(defun split-package-directory (name directory)
  "(values package version) of the client-tree directory NAME,
   \"<package>-<version>\" as setup-client.sh extracts a package tarball (the
   packager's prefix, COMPUTE-STRIP-PREFIX). The version starts with a digit
   or is latest. A package name can hold a hyphen and a digit
   (trivial-utf-8-0.1), so the split whose package has an .asd in DIRECTORY
   wins, else the first one. NIL when NAME has no such split."
  (let ((splits (loop for i = (position #\- name) then (position #\- name :start (1+ i))
                      while i
                      for package = (subseq name 0 i)
                      for version = (subseq name (1+ i))
                      when (and (plusp (length package))
                                (plusp (length version))
                                (or (digit-char-p (char version 0))
                                    (string= version "latest")))
                        collect (cons package version))))
    (let ((split (or (find-if (lambda (split)
                                (uiop:probe-file*
                                 (merge-pathnames (format nil "~a.asd" (car split)) directory)))
                              splits)
                     (first splits))))
      (when split
        (values (car split) (cdr split))))))

(defun client-tree-package (file)
  "(values package version) of the directory CL_REPOSITORY_DEST/PACKAGE-VERSION/
   that FILE lies in: the client's own tree, where install.sh (setup-client.sh)
   puts the client's dependencies (~/.cl-repository-client/http-protocol-0.4.2/).
   The project registry searches it after the install tree. NIL for a file
   outside that tree, or in the install tree (INSTALLED-PACKAGE)."
  (let ((dest (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")))
    (when (and dest file)
      (looking-up ('client-tree-package (namestring file) (namestring dest)
                   (namestring (systems-root)))
                  (let* ((root (uiop:truename* dest))
                         (true (and root (uiop:truename* file))))
                    (when (and true (uiop:subpathp true root) (not (installed-package file)))
                      (let ((top (nth (length (pathname-directory root)) (pathname-directory true))))
                        (when (stringp top)
                          (split-package-directory
                           top (make-pathname :directory (append (pathname-directory root) (list top))
                                              :name nil :type nil :version nil :defaults root))))))))))

(defstruct install-result
  "Result of installing a system, carrying path and digest info for lockfile.
   FRESH is true when the install only added files to the store: its
   directory did not exist before and no provides link was removed. Then
   registering that directory brings the source registry up to date
   (NOTE-INSTALLED-SYSTEM); otherwise the store is scanned again in full.
   PRESENT is true when the tree already was the image
   (INSTALLED-IMAGE-RESULT): nothing in the store changed (#550)."
  path name version index-digest source-digest overlay-digest overlay-digests registry-url
  fresh present)

(defun repository-basename (repository)
  "Last path segment of an OCI repository, e.g. \"cl-systems/alexandria\" -> \"alexandria\"."
  (let ((pos (position #\/ repository :from-end t)))
    (if pos (subseq repository (1+ pos)) repository)))

(defun pull-verified-blob (registry repository descriptor)
  "The octets of the blob named by DESCRIPTOR, its size and digest checked: kept
   from an earlier install (STORED-OCTETS), or pulled, and kept.
   Signals an error on mismatch."
  (let ((digest (descriptor-digest descriptor)))
    (or (stored-octets digest)
        (let ((blob (pull-blob registry repository (format-digest digest)))
              (expected-size (descriptor-size descriptor)))
          (when (and expected-size (/= (length blob) expected-size))
            (error "Blob size mismatch for ~a: expected ~d bytes, got ~d"
                   (format-digest digest) expected-size (length blob)))
          (verify-digest blob digest)
          (store-blob digest blob)
          blob))))

(defun pull-manifest (registry repository digest)
  "The manifest DIGEST (a string) of REPOSITORY, parsed: kept from an earlier
   install, or pulled, and kept (#638). A digest never names other content, so
   nothing is asked for a kept one."
  (let* ((parsed (parse-digest digest))
         (kept (stored-octets parsed))
         (no-headers (make-hash-table :test 'equal)))
    (if kept
        (parse-manifest-body kept no-headers)
        ;; checked against its digest there
        (multiple-value-bind (body status headers) (pull-manifest-raw registry repository digest)
          (declare (ignore status))
          (when (typep body '(vector (unsigned-byte 8)))
            (store-blob parsed body))
          (parse-manifest-body body (if (hash-table-p headers) headers no-headers))))))

(defun blob-download-path (digest)
  "Where a layer blob is written while it is pulled:
   STAGING-ROOT/blob-HEX-TIME-RANDOM/layer.blob, outside the scanned systems
   tree and on the store's file system. Two installs of one layer do not
   share it, and a directory a killed process left is one of the staging
   trees `cl-repo prune` removes after a day."
  (merge-pathnames (format nil "blob-~a-~d-~d/layer.blob" (digest-hex digest)
                           (get-universal-time)
                           (random 1000000 (make-random-state t)))
                   (staging-root)))

;;; Layers pulled ahead (#579). One layer after another cost a registry
;;; round trip each, 0.35 s a package. The installs of a plan say which
;;; layers they will pull (INSTALL-LAYER-JOBS), and the first one asked for
;;; brings a window of the next ones with it, several requests at a time.

(defparameter *layer-window* 64
  "How many queued layers one pull brings: the one asked for and the next.")

(defparameter *layer-window-octets* (* 64 1024 1024)
  "Most octets one window of queued layers holds, by their descriptors.")

(defparameter *queued-layer-max* (* 32 1024 1024)
  "Largest layer that is queued, in octets. A larger one, or one of unknown
   size, is pulled to a file when its install asks for it (#526).")

(defvar *layer-queue* '()
  "((registry repository descriptor) ...): the layers the installs in
   progress pull, in their order, not yet pulled (CALL-WITH-LAYER-QUEUE).")

(defvar *pulled-layers* '()
  "The jobs of *LAYER-QUEUE* whose layers are in *PULL-CACHE*, not yet taken.")

(defun layer-job-digest (job)
  (format-digest (descriptor-digest (third job))))

(defvar *layer-jobs* nil
  "The jobs function of CALL-WITH-LAYER-QUEUE until it is called, then NIL.")

(defun call-with-layer-queue (jobs thunk)
  "Call THUNK, a run of installs, with JOBS: a function of no arguments that
   returns ((registry repository descriptor) ...), the layers they pull, in
   order (INSTALL-LAYER-JOBS). It is called when the first layer is asked
   for: a run that installs nothing reads nothing.
   When an install asks for a queued layer, it is pulled together with the
   ones queued after it, *LAYER-WINDOW* layers and *LAYER-WINDOW-OCTETS* at
   most, several requests at a time (PREFETCH-BLOBS); each waits in
   *PULL-CACHE* until its install takes it. A layer over *QUEUED-LAYER-MAX*
   is not queued. Nothing is queued without *PULL-CACHE* or for a single
   job. A layer pulled and not taken is dropped at the end. Returns THUNK's
   values."
  (let ((*layer-jobs* (and *pull-cache* jobs))
        (*layer-queue* '())
        (*pulled-layers* '()))
    (unwind-protect (funcall thunk)
      (dolist (job *pulled-layers*)
        (take-pulled-blob (first job) (second job) (layer-job-digest job))))))

(defun take-queued-layer (repository digest)
  "The octets of the layer DIGEST (a string) of REPOSITORY when it is queued
   or came with an earlier window, else NIL. A queued one is pulled now,
   with the window after it; queued layers before it were not asked for
   (their packages are installed) and leave the queue."
  (when *layer-jobs*
    ;; the first layer asked for: now the queue is worth its manifests
    (let ((jobs (funcall (shiftf *layer-jobs* nil))))
      (setf *layer-queue* (and (cdr jobs)
                               (remove-if-not (lambda (job)
                                                (let ((size (descriptor-size (third job))))
                                                  (and size (<= size *queued-layer-max*)
                                                       ;; kept from an earlier install (#638)
                                                       (not (stored-blob (descriptor-digest (third job)))))))
                                              jobs)))))
  (when (and *pull-cache* (or *layer-queue* *pulled-layers*))
    (flet ((job-p (job)
             (and (string= repository (second job))
                  (string= digest (layer-job-digest job)))))
      (let ((tail (member-if #'job-p *layer-queue*)))
        (when tail
          (let ((window (loop with octets = 0
                              for job in tail
                              for count from 0
                              for size = (descriptor-size (third job))
                              while (and (< count *layer-window*)
                                         (or (zerop count)
                                             (<= (+ octets size) *layer-window-octets*)))
                              do (incf octets size)
                              collect job)))
            (setf *layer-queue* (nthcdr (length window) tail)
                  *pulled-layers* (append window *pulled-layers*))
            (handler-case
                (prefetch-blobs (loop for job in window
                                      collect (list (first job) (second job)
                                                    (layer-job-digest job))))
              ;; Pulling ahead only saves time. When the batch as a whole
              ;; fails, nothing more is queued and each layer goes through
              ;; its own pull, which reports what is wrong with it.
              (error ()
                (setf *layer-queue* '()))))))
      (let ((job (find-if #'job-p *pulled-layers*)))
        (when job
          (setf *pulled-layers* (remove job *pulled-layers* :count 1))
          (take-pulled-blob (first job) repository digest))))))

(defun call-with-verified-layer (registry repository descriptor fn)
  "Call FN with the layer DESCRIPTOR names, its size and digest checked:
   the pathname of the file it is kept in (STORED-BLOB) or pulled to
   (PULL-BLOB-TO-FILE), or its octets when it was pulled with its queue
   (CALL-WITH-LAYER-QUEUE). A pulled layer is kept (STORE-BLOB). One that is
   not queued is never held in the heap whole (#526: llama-cpp's
   windows-amd64 layer is 989 MB). Returns FN's values."
  (let* ((digest (descriptor-digest descriptor))
         (expected-size (descriptor-size descriptor))
         (kept (stored-blob digest)))
    (flet ((check-size (size)
             (when (and expected-size (/= size expected-size))
               (error "Blob size mismatch for ~a: expected ~d bytes, got ~d"
                      (format-digest digest) expected-size size))))
      (if kept
          (funcall fn kept)
          (let ((octets (take-queued-layer repository (format-digest digest))))
            (if octets
                (progn
                  (check-size (length octets))
                  (verify-digest octets digest)
                  (store-blob digest octets)
                  (funcall fn octets))
                (let ((path (blob-download-path digest)))
                  (unwind-protect
                       (progn
                         (check-size (pull-blob-to-file registry repository (format-digest digest) path))
                         (verify-file-digest path digest)
                         (store-blob digest path)
                         (funcall fn path))
                    (uiop:delete-directory-tree (uiop:pathname-directory-pathname path)
                                                :validate (lambda (p) (uiop:subpathp p (staging-root)))
                                                :if-does-not-exist :ignore)))))))))

(defvar *requested-overlay* nil
  "Named overlay installed on top of the automatic stack. NIL keeps named overlays out.")

(defun repository-tree (repository reference)
  "(values name directory) of the install directory that holds, or would hold,
   REPOSITORY's REFERENCE. The repository of cl+ssl is named cl-plus-ssl
   (OCI-PACKAGE-NAME), its directory cl+ssl: looked for only under the
   repository's name, it was installed again by every sync (#638)."
  (let* ((basename (repository-basename repository))
         (decoded (cl-ppcre:regex-replace-all "-plus-" basename "+"))
         (directory (system-install-path decoded reference)))
    (if (and (string/= decoded basename) (uiop:directory-exists-p directory))
        (values decoded directory)
        (values basename (system-install-path basename reference)))))

(defun installed-image-result (registry-url repository reference index-digest obj)
  "The INSTALL-RESULT of the tree that already is the image of REFERENCE,
   or NIL. That tree is systems/NAME/REFERENCE/ (REPOSITORY-TREE), records
   INDEX-DIGEST, the digest the registry serves now, and
   passes VERIFY-INSTALLED-SYSTEM. Its layers are not pulled or extracted
   again (#515): a sync installed 63 such packages again, 24 s each. Not
   for a repair (*REPLACE-INSTALL*), a named overlay, an OCICL package or a
   digest reference."
  (when (and index-digest
             (not *replace-install*)
             (null *requested-overlay*)
             (stringp reference)
             (not (find #\: reference))
             (safe-path-component-p reference)
             (safe-path-component-p (repository-basename repository)))
    (multiple-value-bind (name dir) (repository-tree repository reference)
      (when (and (uiop:directory-exists-p dir)
                 (equal index-digest (installed-index-digest dir))
                 (eq :ok (verification-result-status (verify-installed-system dir))))
        (multiple-value-bind (source overlays)
            (if (typep obj 'image-index) (install-manifests obj) (values nil nil))
          (let ((overlay-digests (mapcar (lambda (desc) (format-digest (descriptor-digest desc)))
                                         overlays)))
            (msg "~&; cl-repo: ~a ~a is installed from ~a already~%" name reference index-digest)
            (make-install-result :path dir
                                 :name name
                                 :version reference
                                 :index-digest index-digest
                                 :source-digest (and source (format-digest (descriptor-digest source)))
                                 :overlay-digest (car (last overlay-digests))
                                 :overlay-digests overlay-digests
                                 :registry-url registry-url
                                 :present t
                                 :fresh nil)))))))

(defun pull-install-image (registry repository reference)
  "What REFERENCE of REPOSITORY names, pulled and parsed: (values object
   index-digest), the object an IMAGE-INDEX or a MANIFEST."
  (multiple-value-bind (body status headers)
      (pull-manifest-raw registry repository reference)
    (declare (ignore status))
    (let* ((index-digest (or (gethash "docker-content-digest" headers)
                             (format-digest (compute-digest body))))
           (json-str (etypecase body
                       (string body)
                       ((vector (unsigned-byte 8))
                        (babel:octets-to-string body :encoding :utf-8))))
           (json (yason:parse json-str))
           (media-type (or (gethash "content-type" headers) "")))
      (values (cond
                ((or (search "image.index" media-type)
                     (search "manifest.list" media-type)
                     (equalp (gethash "mediaType" json)
                             "application/vnd.oci.image.index.v1+json"))
                 (from-json 'image-index json))
                (t (from-json 'manifest json)))
              index-digest))))

(defun install-system (registry-url repository reference &key (type :cl-repo))
  "Install a CL system from an OCI registry.
   TYPE is :cl-repo (default) or :ocicl for OCICL-format packages.
   Respects *dry-run* and *quiet*.  Returns an INSTALL-RESULT."
  (let ((reg (pull-registry registry-url)))
    (msg "~&Pulling ~a:~a from ~a...~%" repository reference registry-url)
    (when *dry-run*
      (msg "~&[dry-run] Would install ~a:~a~%" repository reference)
      (return-from install-system
        (make-install-result :path (system-install-path (repository-basename repository)
                                                        reference)
                             :registry-url registry-url)))
    (multiple-value-bind (obj index-digest) (pull-install-image reg repository reference)
      (let ((present (and (not (eq type :ocicl))
                          (installed-image-result registry-url repository reference index-digest obj))))
        (when present
          (return-from install-system present))
        (let ((result (if (eq type :ocicl)
                          (install-from-ocicl-manifest reg repository obj reference registry-url)
                          (etypecase obj
                            (image-index (install-from-index reg repository obj registry-url
                                                             :tag reference :index-digest index-digest))
                            (manifest (install-from-manifest reg repository obj registry-url
                                                             :tag reference :index-digest index-digest))))))
          (setf (install-result-index-digest result) index-digest)
          (when (and index-digest (install-result-path result)
                     (uiop:directory-exists-p (install-result-path result)))
            (record-installed-index-digest (install-result-path result) index-digest))
          result)))))

(defun compute-strip-prefix (name version)
  "Compute the tarball prefix that the packager uses: \"<name>-<version>/\"."
  (format nil "~a-~a/" name (or version "latest")))

(defun install-version (config-version tag)
  "The version a package installs as, its install directory and lock entry:
   the :version of its config. A package whose .asd has none (cl+ssl, published
   at commit tags) installs as the tag it was pulled by, unless that is
   latest or a digest: then latest. Installed as latest from a commit tag,
   cl-repo.lock recorded cl+ssl at version latest, whose tag is the
   system-name anchor, and a locked install then failed on it (#216)."
  (cond (config-version)
        ((and (stringp tag) (plusp (length tag))
              (not (string-equal tag "latest"))
              (not (find #\: tag)))
         tag)
        (t "latest")))

(defun install-manifests (index)
  "Resolve the overlay stack and report missing platforms for the same target."
  (multiple-value-bind (os arch implementation) (install-platform)
    (multiple-value-bind (source overlays)
        (resolve-manifests index :overlay *requested-overlay*
                                 :os os :arch arch :implementation implementation)
      (values source overlays os arch))))

(defun install-layer-jobs (registry-url repository reference &key (type :cl-repo))
  "((registry repository descriptor) ...): the layers INSTALL-SYSTEM of
   REFERENCE pulls into a new directory, in its order, for
   CALL-WITH-LAYER-QUEUE. NIL for what is not installed so (a dry run, a
   repair, an OCICL package, a version directory that exists: the image may
   be installed already, #515) and when the image cannot be read: the
   install reports that. The manifests come from *PULL-CACHE* where the
   resolution left them. An overlay's layer that the universal manifest has
   too is listed once."
  (unless (or *dry-run* *replace-install* (eq type :ocicl))
    (handler-case
        (let ((reg (pull-registry registry-url))
              (name (repository-basename repository)))
          (unless (and (stringp reference)
                       (safe-path-component-p reference)
                       (safe-path-component-p name)
                       (uiop:directory-exists-p (system-install-path name reference)))
            (flet ((layers (descriptor)
                     (manifest-layers
                      (pull-manifest reg repository
                                     (format-digest (descriptor-digest descriptor)))))
                   (digest (descriptor)
                     (format-digest (descriptor-digest descriptor))))
              (let* ((obj (pull-install-image reg repository reference))
                     (found (etypecase obj
                              (manifest (manifest-layers obj))
                              (image-index
                               (multiple-value-bind (universal overlays) (install-manifests obj)
                                 (let ((all (and universal (copy-list (layers universal)))))
                                   (dolist (overlay overlays all)
                                     (dolist (layer (layers overlay))
                                       (unless (member (digest layer) all
                                                       :key #'digest :test #'string=)
                                         (setf all (append all (list layer))))))))))))
                (loop for descriptor in found
                      collect (list reg repository descriptor))))))
      (error () nil))))

(defun install-from-index (registry repository index registry-url &key tag index-digest)
  "Install from an image index - resolve platform and pull appropriate manifests.
   *REQUESTED-OVERLAY* names an opt-in overlay (cuda) placed on top of the automatic stack."
  (multiple-value-bind (universal-desc overlay-descs os arch) (install-manifests index)
    (let* ((source-digest (when universal-desc
                            (format-digest (descriptor-digest universal-desc))))
           (overlay-digests (mapcar (lambda (desc)
                                      (format-digest (descriptor-digest desc)))
                                    overlay-descs))
           ;; Top of the stack is the most specific overlay. Single-slot readers
           ;; still see that digest; the lock records the whole stack.
           (overlay-digest (car (last overlay-digests)))
           (universal-manifest
             (when universal-desc
               (pull-manifest registry repository source-digest)))
           (config-json (when universal-manifest
                          (pull-verified-blob registry repository
                                              (manifest-config universal-manifest))))
           (config (when config-json
                     (from-json 'cl-system-config
                                (babel:octets-to-string config-json :encoding :utf-8))))
           (name (if config (config-system-name config) repository))
           (version (install-version (and config (cl-oci/config:config-version config)) tag))
           ;; the packager's prefix names the config's version, latest when it has none
           (strip-prefix (compute-strip-prefix name (and config (cl-oci/config:config-version config))))
           (install-dir (system-install-path name version))
           (fresh (not (uiop:directory-exists-p install-dir)))
           (dropped nil))
      ;; A provides link systems/NAME -> systems/OTHER/ would put this install
      ;; in OTHER's directory (#124, #128).
      (when (claim-system-directory name)
        (setf fresh nil))
      (call-with-install-directory
       name version index-digest
       (lambda (target)
         ;; Extract universal layers (strip OCICL-compatible prefix)
         (when universal-manifest
           (dolist (layer-desc (manifest-layers universal-manifest))
             (call-with-verified-layer registry repository layer-desc
                                       (lambda (file)
                                         (extract-layer-stripping-prefix file target strip-prefix)))))
         ;; Extract overlay layers -- skip source-role layers (already extracted
         ;; from universal manifest above; overlays include them for OCI client compat).
         ;; Non-source layers use the same OCICL prefix (e.g. "name-ver/native/..."),
         ;; so strip-prefix extraction puts files in the right subdirectory.
         (dolist (overlay-desc overlay-descs)
           (let* ((overlay-manifest
                    (pull-manifest registry repository
                                   (format-digest (descriptor-digest overlay-desc))))
                  (overlay-config-json
                    (pull-verified-blob registry repository
                                        (manifest-config overlay-manifest)))
                  (overlay-config
                    (when overlay-config-json
                      (from-json 'cl-system-config
                                 (babel:octets-to-string overlay-config-json :encoding :utf-8)))))
             (dolist (layer-desc (manifest-layers overlay-manifest))
               (let* ((layer-digest-str (format-digest (descriptor-digest layer-desc)))
                      (role (or (when overlay-config
                                  (gethash layer-digest-str
                                           (config-layer-roles overlay-config)))
                                (when config
                                  (gethash layer-digest-str
                                           (config-layer-roles config))))))
                 (unless (string= role "source")
                   (call-with-verified-layer registry repository layer-desc
                                             (lambda (file)
                                               (extract-layer-stripping-prefix file target strip-prefix))))))))
         (when config
           (drop-sibling-asds target name (config-provides config)))
         (record-missing-overlay target index overlay-descs os arch)
         (record-file-manifest target :known-digest #'written-digest)))
      ;; Create symlinks for provided system names
      (when config
        (setf dropped (drop-stale-provides-links name (config-provides config)))
        (create-provides-symlinks name (config-provides config)))
      (let ((missing (missing-platform-overlay index overlay-descs :os os :arch arch)))
        (when missing
          (msg "~&; cl-repo: ~a ~a has no overlay for ~a (it has ~{~a~^, ~}): ~
                its native libraries come from the system~%"
               name version missing (index-platforms index))))
      (msg "~&Installed ~a ~a to ~a~%" name version install-dir)
      (make-install-result :path install-dir
                           :name name
                           :version version
                           :source-digest source-digest
                           :overlay-digest overlay-digest
                           :overlay-digests overlay-digests
                           :registry-url registry-url
                           :fresh (and fresh (null dropped))))))

(defun install-from-manifest (registry repository manifest registry-url &key tag index-digest)
  "Install from a single manifest (no index)."
  (when (and (null (manifest-layers manifest))
             (let ((at (manifest-artifact-type manifest)))
               (and at (string= at +cl-system-name-anchor-v1+))))
    ;; Name the release the anchor points at, so the caller can ask for it (#269).
    (let* ((ann (manifest-annotations manifest))
           (target (and ann (gethash +ann-version+ ann)))
           (alias (and ann (gethash +cl-alias-for+ ann))))
      (if target
          (error "~a:latest is a system-name anchor (no layers) for ~@[~a ~]~a. ~
                  Use that version tag (~a) instead." repository alias target target)
          (error "~a:latest is a system-name anchor (no layers). ~
                  Use an explicit version tag instead." repository))))
  (let* ((config-json (pull-verified-blob registry repository (manifest-config manifest)))
         (config (from-json 'cl-system-config
                            (babel:octets-to-string config-json :encoding :utf-8)))
         (name (config-system-name config))
         (version (install-version (cl-oci/config:config-version config) tag))
         (strip-prefix (compute-strip-prefix name (cl-oci/config:config-version config)))
         (install-dir (system-install-path name version))
         (fresh (not (uiop:directory-exists-p install-dir))))
    ;; as in INSTALL-FROM-INDEX: a provides link here would misplace it
    (when (claim-system-directory name)
      (setf fresh nil))
    (call-with-install-directory
     name version index-digest
     (lambda (target)
       (dolist (layer-desc (manifest-layers manifest))
         (call-with-verified-layer registry repository layer-desc
                                   (lambda (file)
                                     (extract-layer-stripping-prefix file target strip-prefix))))
       (drop-sibling-asds target name (config-provides config))
       (record-file-manifest target :known-digest #'written-digest)))
    (when (drop-stale-provides-links name (config-provides config))
      (setf fresh nil))
    (create-provides-symlinks name (config-provides config))
    (msg "~&Installed ~a ~a to ~a~%" name version install-dir)
    (make-install-result :path install-dir
                         :name name
                         :version version
                         :source-digest nil
                         :registry-url registry-url
                         :fresh fresh)))

;;; --- OCICL compatibility ---

(defun parse-ocicl-layer-info (title)
  "Parse an OCICL layer title annotation like \"alexandria-20240503-8514d8e.tar.gz\"
   into (values system-name version strip-prefix).
   Version segment starts with an 8-digit date after a dash.
   Returns NIL if TITLE is NIL."
  (when title
    (let ((base (if (search ".tar.gz" title)
                    (subseq title 0 (search ".tar.gz" title))
                    title)))
      (let ((version-pos nil))
        ;; Scan for a dash followed by 8 digits (date like 20240503)
        (loop for i from 0 below (length base)
              when (and (char= (char base i) #\-)
                        (< (+ i 8) (length base))
                        (every #'digit-char-p (subseq base (1+ i) (+ i 9))))
                do (setf version-pos i) (return))
        (if version-pos
            (values (subseq base 0 version-pos)
                    (subseq base (1+ version-pos))
                    (format nil "~a/" base))
            (values base "latest" (format nil "~a/" base)))))))

(defun install-from-ocicl-manifest (registry repository manifest reference registry-url)
  "Install from an OCICL-format manifest. Skips empty config, strips tarball prefix."
  (let* ((layers (manifest-layers manifest))
         (layer-desc (first layers))
         (ann (when layer-desc (descriptor-annotations layer-desc)))
         (title (when ann (gethash +ann-title+ ann))))
    (multiple-value-bind (name version strip-prefix)
        (parse-ocicl-layer-info title)
      (let* ((name (or name (repository-basename repository)))
             (version (or version reference))
             (install-dir (system-install-path name version)))
        (claim-system-directory name)
        (ensure-directories-exist (merge-pathnames "x" install-dir))
        (dolist (ld layers)
          (call-with-verified-layer registry repository ld
                                    (lambda (file)
                                      (if strip-prefix
                                          (extract-layer-stripping-prefix file install-dir strip-prefix)
                                          (extract-layer file install-dir)))))
        (record-file-manifest install-dir)
        (msg "~&Installed ~a ~a to ~a (ocicl)~%" name version install-dir)
        (make-install-result :path install-dir
                             :name name
                             :version version
                             :registry-url registry-url)))))

(defun extract-layer-stripping-prefix (tar-gz-data target-dir prefix)
  "Extract a tar+gzip layer to TARGET-DIR, stripping PREFIX from entry names."
  (extract-tar-stream tar-gz-data target-dir :strip-prefix prefix :format :tar.gz))

(define-condition directory-link-failed (error)
  ((command :initarg :command :reader directory-link-failed-command)
   (code :initarg :code :reader directory-link-failed-code)
   (output :initarg :output :reader directory-link-failed-output :initform ""))
  (:documentation
   "A link tool (ln, rm, mklink, rmdir) run on a provides link exited with
    CODE; OUTPUT is what it printed, error output included.")
  (:report (lambda (c s)
             (format s "cl-repo: ~{~a~^ ~} exited with ~a~@[: ~a~]"
                     (directory-link-failed-command c)
                     (directory-link-failed-code c)
                     (let ((out (string-trim '(#\Space #\Newline #\Return)
                                             (directory-link-failed-output c))))
                       (and (plusp (length out)) out))))))

(defvar *directory-links* (make-hash-table :test 'equal)
  "Windows: directory namestring → its links, (name . target) as `dir /AL`
   lists them (WINDOWS-DIRECTORY-LINKS). Cleared whenever this client makes
   or removes a link.")

(defun run-link-command (command)
  "Run COMMAND, a link tool, with its output and error output collected in
   one string; DIRECTORY-LINK-FAILED when it exits other than 0. With
   :ERROR-OUTPUT T (or :STRING) ECL 26 reports every exit as a failure, even
   0, so a multi-system package made none of its links, and the `rm` of a
   stale provides link failed the install (#222, the ECL job). → the output."
  (clrhash *directory-links*)
  (multiple-value-bind (output error-output code)
      (uiop:run-program command :output :string :error-output :output
                                :ignore-error-status t)
    (declare (ignore error-output))
    (unless (eql code 0)
      (error 'directory-link-failed :command command :code code :output (or output "")))
    output))

(defmacro link-call-done-p (function &rest arguments)
  "True when the C library's FUNCTION (symlink, unlink) answers 0 for the
   strings ARGUMENTS. Starting ln took 120 ms, 2.4 s of the links of 153
   packages (#642). NIL on Windows, and where CFFI cannot make the call or it
   failed: the command then does it, or says what is wrong."
  #+windows (declare (ignore function arguments))
  #+windows nil
  #-windows
  `(handler-case
       (zerop (cffi:foreign-funcall ,function ,@(loop for a in arguments append (list :string a)) :int))
     (error () nil)))

(defun make-directory-link (link-path target-dir)
  "Create a directory symlink/junction LINK-PATH -> TARGET-DIR (portable)."
  (let ((link (uiop:native-namestring link-path))
        (target (uiop:native-namestring target-dir)))
    (unwind-protect
         (unless (link-call-done-p "symlink" target link)
           (run-link-command (if (uiop:os-windows-p)
                                 (list "cmd" "/c" "mklink" "/J" link target)
                                 (list "ln" "-s" target link))))
      (forget-lookups))))

(defun system-name-directory (name)
  "systems/NAME/ under *SYSTEMS-ROOT*, as named (links not followed)."
  (merge-pathnames (format nil "~a/" name) (systems-root)))

;;; Links on Windows (#222). There TRUENAME does not resolve a junction
;;; (SBCL asks GetFullPathName, which leaves reparse points alone), so the
;;; junction systems/sql-protocol -> sql-backend-postgres/ looked like a
;;; directory of its own: CLAIM-SYSTEM-DIRECTORY kept it, sql-protocol 0.2.0
;;; was extracted into sql-backend-postgres/0.2.0/ (next to the
;;; sql-backend-sqlite3 0.2.0 install that had gone there the same way), and
;;; DROP-SIBLING-ASDS then deleted that sql-backend-sqlite3.asd. ASDF loaded
;;; the bundled sql-backend-sqlite3 0.1.0, with no sql-backend-dbi, silently.
;;; `dir /AL` lists a directory's junctions and directory symlinks with their
;;; targets and needs no privilege.

(defun parse-directory-links (text)
  "Alist (name . target-namestring) of the <JUNCTION> and <SYMLINKD> lines
   of TEXT, the output of `dir /AL`: \"... <JUNCTION>     name [target]\"."
  (let ((links '()))
    (with-input-from-string (in text)
      (loop for raw = (read-line in nil)
            while raw
            do (let* ((line (string-right-trim '(#\Return #\Space #\Tab) raw))
                      (tag (or (search "<JUNCTION>" line) (search "<SYMLINKD>" line))))
                 (when tag
                   (let* ((rest (string-left-trim '(#\Space #\Tab)
                                                  (subseq line (+ tag (length "<JUNCTION>")))))
                          (open (search " [" rest)))
                     (when (and open (plusp open)
                                (char= (char rest (1- (length rest))) #\]))
                       (push (cons (subseq rest 0 open)
                                   (subseq rest (+ open 2) (1- (length rest))))
                             links)))))))
    (nreverse links)))

(defun windows-directory-links (directory)
  "Alist (name . target directory pathname) of the links directly in
   DIRECTORY, from `dir /AL`, cached until this client changes a link. NIL
   when there are none (dir then says File Not Found and exits 1)."
  (let ((key (namestring (uiop:ensure-directory-pathname directory))))
    (multiple-value-bind (links found) (gethash key *directory-links*)
      (if found
          links
          (setf (gethash key *directory-links*)
                (mapcar (lambda (link)
                          (cons (car link)
                                (uiop:ensure-directory-pathname
                                 (uiop:parse-native-namestring (cdr link)))))
                        (parse-directory-links
                         (or (uiop:run-program
                              (list "cmd" "/c" "dir" "/AL" (uiop:native-namestring key))
                              :output :string :error-output nil :ignore-error-status t)
                             ""))))))))

(defun install-truename (path)
  "The truename of PATH with a link in the install tree resolved, Windows
   junctions too (WINDOWS-DIRECTORY-LINKS): systems/X/1.0/x.asd under the
   link systems/X -> systems/P/ is systems/P/1.0/x.asd. NIL when PATH does
   not exist."
  (let ((true (uiop:truename* path)))
    (if (and true (uiop:os-windows-p))
        (let ((root (uiop:truename* (systems-root))))
          (if (and root (uiop:subpathp true root))
              (let* ((below (nthcdr (length (pathname-directory root)) (pathname-directory true)))
                     (target (and (stringp (first below))
                                  (cdr (assoc (first below) (windows-directory-links root)
                                              :test #'string-equal)))))
                (if target
                    (merge-pathnames (make-pathname :directory (cons :relative (rest below))
                                                    :name (pathname-name true)
                                                    :type (pathname-type true)
                                                    :version nil
                                                    :defaults target)
                                     target)
                    true))
              true))
        true)))

(defun provides-link-target (name)
  "When systems/NAME is a link (a provides alias) to another directory, the
   truename of that directory; NIL when it is a real directory or absent.
   On Windows TRUENAME does not resolve the junction; `dir /AL` names its
   target (WINDOWS-DIRECTORY-LINKS, #222)."
  (if (uiop:os-windows-p)
      (let ((target (cdr (assoc name (windows-directory-links (systems-root))
                                :test #'string-equal))))
        (and target (or (uiop:truename* target) target)))
      (let ((real (ignore-errors (truename (system-name-directory name))))
            (root (ignore-errors (truename (systems-root)))))
        (when (and real root
                   (not (uiop:pathname-equal
                         real (merge-pathnames (format nil "~a/" name) root))))
          real))))

(defun remove-directory-link (name)
  "Remove the link systems/NAME itself, never what it points at."
  (let ((link (concatenate 'string (uiop:native-namestring (systems-root)) name)))
    (unwind-protect
         (unless (link-call-done-p "unlink" link)
           (run-link-command (if (uiop:os-windows-p)
                                 (list "cmd" "/c" "rmdir" link)
                                 (list "rm" link))))
      (forget-lookups))))

(defun claim-system-directory (name)
  "Make systems/NAME a directory of package NAME's own before installing into
   it. A provides link left there by another package (json-backend-yason ->
   json-protocol/, from a json-protocol that once carried yason) would send
   this install into that package's version directory (#124, #128).
   → the link's old target, or NIL when there was no link."
  (check-path-component name "system name")
  (let ((target (provides-link-target name)))
    (when target
      (remove-directory-link name)
      (msg "~&  Removed provides link ~a -> ~a (~a is a package of its own)~%"
           name (car (last (pathname-directory target))) name)
      target)))

(defun drop-stale-provides-links (canonical-name provides)
  "Remove the links systems/X -> systems/CANONICAL-NAME/ for names X that this
   version of the package no longer provides (an older version did, #128).
   Only when PROVIDES is known. → the removed names."
  (when provides
    (let ((own (cons (string-downcase canonical-name)
                     (mapcar #'string-downcase provides)))
          (canonical (ignore-errors (truename (system-name-directory canonical-name))))
          (removed nil))
      (when canonical
        (dolist (dir (ignore-errors (uiop:subdirectories (systems-root))))
          (let ((x (car (last (pathname-directory dir)))))
            (when (and (stringp x)
                       (safe-path-component-p x)
                       (not (member (string-downcase x) own :test #'string=)))
              (let ((target (provides-link-target x)))
                (when (and target (uiop:pathname-equal target canonical))
                  (remove-directory-link x)
                  (push x removed)
                  (msg "~&  Removed provides link ~a -> ~a (no longer provided)~%"
                       x canonical-name)))))))
      (nreverse removed))))

(defun test-asd-name-p (name)
  "NAME (an .asd file name) looks like a test system's: never a package of its
   own, so the packager leaves it out of provides."
  (let* ((n (string-downcase name))
         (len (length n)))
    (flet ((suffixp (suffix)
             (and (>= len (length suffix))
                  (string= n suffix :start1 (- len (length suffix))))))
      (or (suffixp "-test") (suffixp "-tests")))))

(defun drop-sibling-asds (install-dir name provides)
  "Delete the top-level .asd files of INSTALL-DIR that define none of the
   package's systems (NAME and PROVIDES). A package built from a checkout
   with several .asd files carries its siblings' .asd files, as they were at
   that commit; those siblings are packages of their own, and a stale copy
   here would shadow the real one in the systems :tree (cl-repository#117).
   Only when PROVIDES is known (a package without it keeps every file) and
   one of the package's own .asd files is there (a package published under
   another name than its .asd keeps it); never a test .asd. → the deleted
   pathnames."
  (let* ((own (cons (string-downcase name)
                    (mapcar #'string-downcase provides)))
         (asds (directory (merge-pathnames "*.asd" install-dir)))
         (deleted nil))
    ;; A directory reached through another package's provides link holds that
    ;; package's files: never delete there (#128).
    (when (and (uiop:subpathp install-dir (system-name-directory name))
               (provides-link-target name))
      (msg "~&  Warning: ~a is reached through a provides link; keeping its .asd files~%"
           install-dir)
      (return-from drop-sibling-asds nil))
    (when (and provides
               (some (lambda (asd)
                       (member (string-downcase (pathname-name asd)) own :test #'string=))
                     asds))
      (dolist (asd asds)
        (let ((file (string-downcase (pathname-name asd))))
          (unless (or (member file own :test #'string=)
                      (test-asd-name-p file))
            (delete-file asd)
            (push asd deleted)
            (msg "~&  Dropped sibling ~a.asd (not a system of ~a)~%" file name))))
      (nreverse deleted))))

(defun create-provides-symlinks (canonical-name provides)
  "Create symlinks for provided system names that differ from the canonical name.
   E.g., systems/cffi-toolchain -> systems/cffi"
  (when provides
    (let ((canonical-dir (merge-pathnames (format nil "~a/" canonical-name) (systems-root))))
      (dolist (provided provides)
        (unless (or (string= provided canonical-name)
                    ;; Provides names come from remote config -- never let them
                    ;; escape *systems-root* via separators or dot components.
                    (not (safe-path-component-p provided)))
          (let ((link-path (merge-pathnames (format nil "~a" provided) (systems-root))))
            (unless (probe-file link-path)
              (handler-case
                  (progn
                    (ensure-directories-exist (systems-root))
                    (make-directory-link link-path canonical-dir)
                    (msg "~&  Symlink ~a -> ~a~%" provided canonical-name))
                (error (e)
                  (msg "~&  Warning: could not create symlink ~a: ~a~%" provided e))))))))))

(defun role-subdirectory (role)
  "Map a layer role to its extraction subdirectory."
  (cond
    ((or (null role) (string= role "source")) nil)
    ((string= role "native-library") "native")
    ((string= role "static-library") "native")
    ((string= role "cffi-grovel-output") "grovel-cache")
    ((string= role "cffi-wrapper") "native")
    ((string= role "headers") "headers")
    ((string= role "documentation") "docs")
    ((string= role "build-script") nil)
    (t nil)))

(defun extract-layer (tar-gz-data target-dir)
  "Extract a tar+gzip layer, octets or the pathname of a pulled layer
   (#526), to TARGET-DIR."
  (extract-tar-stream tar-gz-data target-dir :format :tar.gz))

(defun safe-tar-entry-name-p (name)
  "T when tar entry NAME is safe to extract under a target directory:
   relative, no .. components, and free of characters that could redirect
   the resulting pathname (backslash, NUL, wildcards, leading ~)."
  (and (plusp (length name))
       (char/= (char name 0) #\/)
       (char/= (char name 0) #\~)
       (not (find-if (lambda (ch) (member ch '(#\\ #\Null #\* #\? #\[))) name))
       (loop for start = 0 then (1+ end)
             for end = (or (position #\/ name :start start) (length name))
             never (string= name ".." :start1 start :end1 end)
             until (>= end (length name)))))

(defun install-file-from-stream (path stream size)
  "Copy the next SIZE octets of STREAM to PATH, in chunks: a layer carries
   native libraries of a gigabyte, and holding one whole (twice, to compare
   it with the file on disk) ran a 4 GB client out of heap (#507). The copy
   goes to a temp file renamed over PATH, never written in place:
   :supersede truncates the same inode and rewrote the code pages of a
   shared library this image had mapped (a sync that re-extracted
   cl-stack-brotli after the HTTP layer had loaded libbrotli corrupted the
   process, MEMORY-FAULT in dlopen). Identical content leaves PATH alone.
   A new file of a *PRIVATE-TREE* needs no temp: that took 0.27 ms a file
   against 0.07 (#638).
   During an install the digest of the octets is noted for the file
   manifest (*WRITTEN-DIGESTS*).
   Signals an error when STREAM ends before SIZE octets."
  (let ((buffer (make-array (min size 65536) :element-type '(unsigned-byte 8)))
        (digester (and *written-digests* (make-digester))))
    (flet ((copy (out)
             (loop with left = size
                   while (plusp left)
                   do (let* ((want (min left (length buffer)))
                             (got (read-sequence buffer stream :end want)))
                        (when (< got want)
                          (error "Layer ends inside ~a: ~d of ~d octets"
                                 (uiop:native-namestring path) (- size (- left got)) size))
                        (write-sequence buffer out :end got)
                        (when digester
                          (digester-update digester buffer :end got))
                        (decf left got)))))
      (if (and *private-tree* (not (probe-file path)))
          (with-open-file (out path :direction :output :element-type '(unsigned-byte 8))
            (copy out))
          (with-atomic-output-file (out path :element-type '(unsigned-byte 8) :keep-identical t)
            (copy out))))
    (when digester
      (note-written-digest path (format-digest (digester-digest digester))))))

(defun extract-tar-stream (source target-dir &key strip-prefix (format :tar))
  "Extract the tar entries of SOURCE to TARGET-DIR, one entry at a time:
   compression-protocol:map-archive-stream (#519). SOURCE is a binary input
   stream, a pathname or octets; FORMAT :tar or :tar.gz.
   When STRIP-PREFIX is given, remove that prefix from each entry name.
   Signals an error on entries that would escape TARGET-DIR (tar slip).
   Entries whose mode has an execute bit come out executable (#388).
   A directory is created once per call, not once per file in it:
   ENSURE-DIRECTORIES-EXIST probes every component of the path (#579)."
  (let ((executables '())
        (directories (make-hash-table :test 'equal)))
    (flet ((ensure-directory (path)
             ;; PATH: a file in the directory, or the directory itself
             (let ((key (directory-namestring path)))
               (unless (gethash key directories)
                 (ensure-directories-exist path)
                 (setf (gethash key directories) t)))))
      (compression-protocol:do-archive-stream ((entry stream) source :format format)
        (let* ((raw-name (compression-protocol:archive-entry-name entry))
               (name (if (and strip-prefix
                              (>= (length raw-name) (length strip-prefix))
                              (string= raw-name strip-prefix :end1 (length strip-prefix)))
                         (subseq raw-name (length strip-prefix))
                         raw-name)))
          (when (and (plusp (length name))
                     (not (string= name "./"))
                     (not (safe-tar-entry-name-p name)))
            (error "Refusing to extract unsafe tar entry ~s (path traversal?)" raw-name))
          (cond ((or (zerop (length name)) (string= name "./")))
                ((or (compression-protocol:archive-entry-directory-p entry)
                     (char= (char name (1- (length name))) #\/))
                 (ensure-directory
                  (merge-pathnames (format nil "~a/" (string-right-trim "/" name)) target-dir)))
                (t
                 (let ((path (merge-pathnames name target-dir))
                       (mode (compression-protocol:archive-entry-mode entry)))
                   (ensure-directory path)
                   (install-file-from-stream
                    path stream (compression-protocol:archive-entry-uncompressed-size entry))
                   (when (and mode (logtest #o111 mode))
                     (push path executables))))))))
    (mark-executable (nreverse executables))))

(defun mark-executable (paths)
  "Give PATHS their execute bits: 755 less the umask. A file written through a
   temp and a rename has the process default mode (0644), so an executable from
   a layer (a native overlay's protoc) needs its bit put back (#388). No-op on
   Windows. chmod(2) itself: starting a chmod process took 120 ms, and 27 of
   the 152 packages of an install need one (#638). The command remains for a
   Lisp whose CFFI cannot make the call."
  #+windows (declare (ignore paths))
  #-windows
  (when paths
    (let* ((names (mapcar #'uiop:native-namestring paths))
           (left (handler-case
                     (let ((umask (cffi:foreign-funcall "umask" :unsigned-int #o022 :unsigned-int)))
                       (cffi:foreign-funcall "umask" :unsigned-int umask :unsigned-int)
                       (remove-if (lambda (name)
                                    (zerop (cffi:foreign-funcall "chmod" :string name
                                                                         :unsigned-int (logandc2 #o755 umask) :int)))
                                  names))
                   (error () names))))
      (loop for rest = left then (nthcdr 200 rest)
            while rest
            do (uiop:run-program (list* "chmod" "+x" (subseq rest 0 (min 200 (length rest))))
                                 :output :string :error-output :output))))
  nil)

(defun shared-library-pathname-p (path)
  "True if PATH looks like a loadable shared library (.so/.so.*/.dylib/.dll)."
  (let ((s (file-namestring path)))
    (and (plusp (length s))
         (or (and (>= (length s) 3) (string-equal ".so" s :start2 (- (length s) 3)))
             (search ".so." s :test #'char-equal)
             (and (>= (length s) 6) (string-equal ".dylib" s :start2 (- (length s) 6)))
             (and (>= (length s) 4) (string-equal ".dll" s :start2 (- (length s) 4)))))))
