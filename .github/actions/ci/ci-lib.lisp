;;;; Shared helpers for canned CI (no cl-repo: symbols — safe to load before the client).
;;;;
;;;; .asd convention:
;;;;   :properties (:cl-repo (:ci (:with (...) :sources (...) :also-tests t
;;;;                               :load-before-test (...) :record-versions (...))))
;;;;
;;;; Optional hooks (after client load): scripts/ci/{pre,post}-{install,test,publish}.lisp

(defpackage :cl-repository-ci-lib
  (:use :cl)
  (:export #:nonempty-env
           #:split-ws
           #:test-system-name-p
           #:secondary-system-name-p
           #:discover-primary-systems
           #:discover-primary-system
           #:system-cl-repo-properties
           #:system-ci-plist
           #:ci-also-tests
           #:ci-with
           #:ci-sources
           #:ci-load-before-test
           #:ci-record-versions
           #:hooks-directory
           #:hook-file
           #:classpath-entries
           #:discover-asd-system-names
           #:clear-checkout-systems
           #:discover-asd-system-versions
           #:publish-provides
           #:primary-asd-files
           #:own-provides
           #:sibling-asd-files
           #:check-publish-version
           #:publish-version-mismatch
           #:stage-line
           #:log-stage
           #:fasl-key
           #:client-fasl-directory
           #:client-fasl-translations
           #:call-keeping-loaded-systems
           #:load-keeping-loaded-systems
           #:client-tree-mode
           #:apply-client-tree-mode
           #:*extra-with*
           #:*extra-sources*
           #:publish-force-p
           #:publish-skip-p))
(in-package :cl-repository-ci-lib)

(defvar *extra-with* nil
  "Hook-supplied extra systems, merged into :ci :with.")

(defvar *extra-sources* nil
  "Hook-supplied source pins, merged into :ci :sources.")

(defvar *stage-start* nil
  "Universal time of the previous LOG-STAGE call, for its elapsed seconds.")

(defun stage-line (stage &key detail (time (get-universal-time)) since)
  "One log line for the start of CI STAGE: UTC timestamp, the stage, DETAIL,
   and the seconds since SINCE (the previous stage) when given. A hung job
   then shows in its log where it stopped (cl-repository#135)."
  (multiple-value-bind (s m h day mon year) (decode-universal-time time 0)
    (format nil "; ci: [~4,'0d-~2,'0d-~2,'0dT~2,'0d:~2,'0d:~2,'0dZ] stage ~a~@[ (~a)~]~@[, previous stage took ~ds~]"
            year mon day h m s stage detail (and since (- time since)))))

(defun log-stage (stage &optional detail)
  "Print STAGE-LINE for STAGE and flush, so the line is in the job log
   before the stage starts its work."
  (let ((now (get-universal-time)))
    (format t "~&~a~%" (stage-line stage :detail detail :time now :since *stage-start*))
    (setf *stage-start* now)
    (finish-output)))

(defun nonempty-env (name)
  (let ((v (uiop:getenv name)))
    (when (and v (plusp (length (string-trim '(#\Space #\Tab #\Newline #\Return) v))))
      (string-trim '(#\Space #\Tab #\Newline #\Return) v))))

(defun split-ws (s)
  (when (and s (plusp (length s)))
    (loop for start = 0 then (1+ end)
          for end = (position-if (lambda (c) (member c '(#\Space #\Tab #\, #\Newline)))
                                 s :start start)
          for part = (string-trim '(#\Space #\Tab #\,) (subseq s start end))
          unless (string= part "") collect part
          while end)))

(defun test-system-name-p (name)
  "True for ASDF names that look like test systems."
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

(defun secondary-system-name-p (name)
  "Skip test systems and slash-names (foo/tests, foo/conformance)."
  (or (test-system-name-p name)
      (find #\/ name)))

(defun defsystem-name (form)
  (when (and (listp form)
             (symbolp (first form))
             (string-equal "DEFSYSTEM" (symbol-name (first form)))
             (second form))
    (etypecase (second form)
      (string (second form))
      (symbol (string-downcase (symbol-name (second form)))))))

(defun discover-asd-system-names (source-dir)
  "All defsystem names from top-level *.asd under SOURCE-DIR."
  (let ((names nil)
        (*read-eval* nil)
        (*package* (find-package :cl-user))
        (dir (uiop:ensure-directory-pathname source-dir)))
    (dolist (asd-path (directory (merge-pathnames "*.asd" dir)))
      (handler-case
          (with-open-file (s asd-path :direction :input :if-does-not-exist nil)
            (when s
              (loop for form = (read s nil :eof)
                    until (eq form :eof)
                    for name = (defsystem-name form)
                    when name do (pushnew name names :test #'string=))))
        (error () nil)))
    (nreverse names)))

(defun defsystem-version (form)
  "The literal :version string of a defsystem FORM, or NIL (absent or computed)."
  (loop for (key value) on (cddr form) by #'cddr
        when (eq key :version)
          return (and (stringp value) value)))

(defun discover-asd-system-versions (source-dir)
  "Alist (name . version) for every defsystem in the top-level *.asd under
   SOURCE-DIR. VERSION is the literal :version string, or NIL."
  (let ((pairs nil)
        (*read-eval* nil)
        (*package* (find-package :cl-user))
        (dir (uiop:ensure-directory-pathname source-dir)))
    (dolist (asd-path (directory (merge-pathnames "*.asd" dir)))
      (handler-case
          (with-open-file (s asd-path :direction :input :if-does-not-exist nil)
            (when s
              (loop for form = (read s nil :eof)
                    until (eq form :eof)
                    for name = (defsystem-name form)
                    when (and name (not (assoc name pairs :test #'string-equal)))
                      do (push (cons name (defsystem-version form)) pairs))))
        (error () nil)))
    (nreverse pairs)))

(defun publish-provides (system version provides declared-versions)
  "Provides for publishing SYSTEM at VERSION. SYSTEM comes first: the publisher
   pushes to the repo of the first name and mounts the rest. A sibling system
   whose .asd declares a different :version is its own release: mounting it at
   VERSION would make <sibling>:VERSION carry a mismatched .asd and break
   (:version \"sibling\" VERSION). DECLARED-VERSIONS is the
   DISCOVER-ASD-SYSTEM-VERSIONS alist. Returns (values kept dropped)."
  (let ((kept (list system))
        (dropped nil))
    (dolist (name provides)
      (unless (string-equal name system)
        (let ((declared (cdr (assoc name declared-versions :test #'string-equal))))
          (if (and declared version
                   (not (find #\/ name))
                   (string/= declared version))
              (push name dropped)
              (push name kept)))))
    (values (nreverse kept) (nreverse dropped))))

(defun primary-asd-files (source-dir)
  "Top-level *.asd files under SOURCE-DIR that define a primary system (not a
   test or slash secondary)."
  (let ((*read-eval* nil)
        (*package* (find-package :cl-user))
        (dir (uiop:ensure-directory-pathname source-dir)))
    (loop for asd-path in (directory (merge-pathnames "*.asd" dir))
          when (handler-case
                   (with-open-file (s asd-path :direction :input :if-does-not-exist nil)
                     (and s
                          (loop for form = (read s nil :eof)
                                until (eq form :eof)
                                thereis (let ((name (defsystem-name form)))
                                          (and name (not (secondary-system-name-p name)))))))
                 (error () nil))
            collect asd-path)))

(defun own-provides (system provides &key explicit-system declared-provides source-dir)
  "Provides for publishing SYSTEM from a checkout. When the job names
   EXPLICIT-SYSTEM, the .asd declares no :cl-repo :provides (DECLARED-PROVIDES)
   and SOURCE-DIR has several primary .asd files, keep only SYSTEM and its
   slash secondaries: each sibling is published by its own job, and mounting
   same-version siblings makes the matrix jobs overwrite each other's tags
   (cl-repository#109). Otherwise PROVIDES is kept as is.
   Returns (values kept dropped)."
  (if (and explicit-system
           (null declared-provides)
           source-dir
           (> (length (primary-asd-files source-dir)) 1))
      (let ((prefix (format nil "~a/" (string-downcase system)))
            (kept nil)
            (dropped nil))
        (dolist (name provides)
          (if (or (string-equal name system)
                  (and (> (length name) (length prefix))
                       (string-equal prefix name :end2 (length prefix))))
              (push name kept)
              (push name dropped)))
        (values (nreverse kept) (nreverse dropped)))
      (values provides nil)))

(defun sibling-asd-files (source-dir provides)
  "Top-level .asd files of SOURCE-DIR that define none of PROVIDES (a test
   .asd excepted): siblings published as packages of their own. Shipping
   them puts a copy of the sibling, as it was at this commit, into the
   package, and that stale copy can shadow the sibling's own package in the
   client's systems :tree (cl-repository#117)."
  (let* ((own (mapcar #'string-downcase provides))
         (asds (directory (merge-pathnames "*.asd" (uiop:ensure-directory-pathname source-dir))))
         (own-p (lambda (asd) (member (string-downcase (pathname-name asd)) own :test #'string=))))
    ;; A package named otherwise than its .asd (no own .asd) keeps them all.
    (when (some own-p asds)
      (loop for asd in asds
            unless (or (funcall own-p asd)
                       (test-system-name-p (pathname-name asd)))
              collect asd))))

(define-condition publish-version-mismatch (error)
  ((system :initarg :system :reader publish-version-mismatch-system)
   (requested :initarg :requested :reader publish-version-mismatch-requested)
   (declared :initarg :declared :reader publish-version-mismatch-declared))
  (:report (lambda (c s)
             (format s "Refusing to publish ~a:~a: its .asd declares :version ~s. ~
                        The tag must match the .asd, or (:version ~s ~s) fails to load. ~
                        Bump the .asd or leave the version input empty."
                     (publish-version-mismatch-system c)
                     (publish-version-mismatch-requested c)
                     (publish-version-mismatch-declared c)
                     (publish-version-mismatch-system c)
                     (publish-version-mismatch-requested c)))))

(defun check-publish-version (system requested declared)
  "Signal PUBLISH-VERSION-MISMATCH when the REQUESTED tag differs from the
   DECLARED .asd :version. An .asd without :version may be tagged freely."
  (when (and requested declared (string/= requested declared))
    (restart-case
        (error 'publish-version-mismatch
               :system system :requested requested :declared declared)
      (continue ()
        :report "Publish with the requested tag anyway."
        nil)))
  (or requested declared))

(defun clear-checkout-systems (&optional (source-dir (uiop:getcwd)))
  "Drop ASDF registrations so the next find-system re-reads checkout asds."
  (dolist (name (discover-asd-system-names source-dir))
    (asdf:clear-system name)))

(defun discover-primary-systems (source-dir)
  "Primary system names from top-level *.asd under SOURCE-DIR (tests/secondaries omitted)."
  (remove-if #'secondary-system-name-p (discover-asd-system-names source-dir)))

(defun discover-primary-system (&optional (source-dir (uiop:getcwd)))
  "Pick the unique primary system, or the one matching the directory name."
  (let* ((dir (uiop:ensure-directory-pathname source-dir))
         (names (discover-primary-systems dir))
         (dir-name (car (last (pathname-directory dir)))))
    (cond
      ((null names)
       (error "No primary ASDF system in ~a (*.asd). Set input system / CL_REPO_SYSTEM."
              dir))
      ((= (length names) 1)
       (first names))
      ((and dir-name (find dir-name names :test #'string-equal))
       (find dir-name names :test #'string-equal))
      (t
       (error "Ambiguous checkout systems ~s in ~a. Set input system / CL_REPO_SYSTEM."
              names dir)))))

(defun system-cl-repo-properties (system)
  "Extract :cl-repo from SYSTEM's :properties (plist or alist). The same as
   cl-oci/system-names:system-cl-repo-properties: this file loads before
   the client, so it keeps its own copy, through ASDF's exported reader."
  (let ((props (asdf/component:component-properties system)))
    (etypecase (first props)
      (keyword (getf props :cl-repo))
      (cons (cdr (assoc :cl-repo props :test #'eq)))
      (null nil))))

(defun system-ci-plist (system-or-name)
  "Return the :cl-repo :ci plist, or NIL. A name is looked up with the
   systems this image runs kept (CALL-KEEPING-LOADED-SYSTEMS, the checkout
   left out): reading the project's .asd loads its :defsystem-depends-on, and
   unpinned cffi 0.24.1.86 from the install tree was loaded over the
   client's 0.24.1 (EXPORT name conflicts in CFFI)."
  (let* ((system (if (typep system-or-name 'asdf:system)
                     system-or-name
                     (call-keeping-loaded-systems
                      (lambda () (asdf:find-system system-or-name))
                      :except (list (uiop:getcwd)))))
         (cl-repo (system-cl-repo-properties system)))
    (getf cl-repo :ci)))

(defun ci-also-tests (ci)
  (getf ci :also-tests t))

(defun ci-with (ci &optional extra)
  (delete-duplicates
   (append (mapcar (lambda (s) (string-downcase (string s)))
                   (uiop:ensure-list (getf ci :with)))
           (mapcar (lambda (s) (string-downcase (string s)))
                   (uiop:ensure-list extra))
           (mapcar (lambda (s) (string-downcase (string s)))
                   (uiop:ensure-list *extra-with*)))
   :test #'string=))

(defun ci-sources (ci)
  (append (copy-list (getf ci :sources))
          (copy-list *extra-sources*)))

(defun ci-load-before-test (ci)
  (mapcar (lambda (s) (string-downcase (string s)))
          (uiop:ensure-list (getf ci :load-before-test))))

(defun ci-record-versions (ci)
  "List of (system-name . env-var) from :record-versions."
  (loop for entry in (getf ci :record-versions)
        collect (etypecase entry
                  (cons (cons (string-downcase (string (car entry)))
                              (string (cdr entry)))))))

(defun classpath-entries (&optional (classpath (nonempty-env "CLASSPATH"))
                                    (windows (uiop:os-windows-p)))
  "Existing jar/dir entries of CLASSPATH, in order (colon-, or on Windows
   semicolon-separated).
   Roswell starts ABCL with `java -jar abcl.jar`, which ignores both -cp and
   the CLASSPATH variable, so consumer jobs that export CLASSPATH (JNA for
   CFFI) never reached the JVM; run.lisp feeds these to java:add-to-classpath."
  (when classpath
    (loop for entry in (uiop:split-string classpath
                                          :separator (list (if windows #\; #\:)))
          when (and (plusp (length entry)) (probe-file entry))
            collect (namestring (probe-file entry)))))

(defun hooks-directory ()
  (uiop:ensure-directory-pathname
   (or (nonempty-env "CL_REPO_CI_HOOKS_DIR")
       (merge-pathnames "scripts/ci/" (uiop:getcwd)))))

(defun hook-file (phase)
  (merge-pathnames (format nil "~a.lisp" phase) (hooks-directory)))

;;; The directory name of this Lisp build in a fasl root (cl-repository#408):
;;; roswell/fasl-key.lisp of the repository this action comes from, the
;;; same file cl-repo.ros loads. The implementation identifier without it.

(defvar *fasl-key-file*
  (let ((dir (and *load-truename* (uiop:pathname-directory-pathname *load-truename*))))
    (when dir
      (dotimes (i 3) (setf dir (uiop:pathname-parent-directory-pathname dir)))
      (merge-pathnames "roswell/fasl-key.lisp" dir)))
  "roswell/fasl-key.lisp three directories above this file (.github/actions/ci/).")

(defun fasl-key ()
  "This Lisp build's directory name in a fasl root: ecl-26.5.5-unknown-macosx-arm64-3fb08e56,
   sbcl-2.6.11-macosx-arm64."
  (unless (find-package "CL-REPO-FASL-KEY")
    (when (and *fasl-key-file* (probe-file *fasl-key-file*))
      (load *fasl-key-file* :verbose nil :print nil)))
  (if (find-package "CL-REPO-FASL-KEY")
      (funcall (find-symbol "FASL-KEY" "CL-REPO-FASL-KEY"))
      (uiop:implementation-identifier)))

;;; Prebuilt client trees (cl-repo-bin, setup-client). The tree carries its
;;; compiled fasls in _fasl/<fasl-key>/, beside the sources,
;;; with the mtimes they were built with. The translation below maps the tree
;;; there wherever it was extracted, so a Lisp of the same build loads
;;; them as they are and any other Lisp compiles into its own subdirectory.

(defun client-fasl-directory (client-dir)
  "The _fasl/<fasl-key>/ directory of the client tree
   CLIENT-DIR, or NIL when CLIENT-DIR is empty or has no _fasl/ (a tree
   pulled from source). CLIENT-DIR is taken by its truename: the registry
   finds the tree's systems by their truenames (/private/var for /var on
   macOS), and a translation matches only the same spelling."
  (when (and client-dir (plusp (length (string client-dir))))
    (let ((fasl (uiop:directory-exists-p
                 (merge-pathnames "_fasl/" (uiop:ensure-directory-pathname client-dir)))))
      (when fasl
        (merge-pathnames (format nil "~a/" (fasl-key))
                         (uiop:ensure-directory-pathname (truename fasl)))))))

(defun client-fasl-translations (client-dir)
  "ASDF output-translation entries that put the fasls of the prebuilt client
   tree CLIENT-DIR into its own _fasl/ directory; NIL for a source tree."
  (let ((fasl (client-fasl-directory client-dir)))
    (when fasl
      (let ((root (uiop:ensure-directory-pathname
                   (truename (uiop:ensure-directory-pathname client-dir)))))
        (list (list (list root :**/ :*.*.*)
                    (list fasl :**/ :*.*.*)))))))


(defun call-keeping-loaded-systems (thunk &key except)
  "Call THUNK while every system this image already runs resolves to the .asd
   it was loaded from (cl-oci-client/pin), systems under the EXCEPT
   directories left out. The install tree can hold a newer copy of a system
   the client runs (fast-http 0.3.1 over the client's 0.3.0). A FIND-SYSTEM
   that reads that .asd registers the system anew, no longer loaded, and a
   LOAD-SYSTEM then compiles it over the live code: incompatible DEFSTRUCT
   (cl-repository#370). So the scope must cover the dependency walk as well
   as the load. A client without the pin calls THUNK plainly."
  (let* ((pkg (find-package "CL-OCI-CLIENT/PIN"))
         (call (and pkg (find-symbol "CALL-WITH-LOADED-SYSTEMS-PINNED" pkg))))
    (if (and call (fboundp call))
        (funcall call thunk :except except :warn-shadowing nil)
        (funcall thunk))))

(defun load-keeping-loaded-systems (names)
  "ASDF:LOAD-SYSTEM each of NAMES inside CALL-KEEPING-LOADED-SYSTEMS. → T."
  (call-keeping-loaded-systems
   (lambda () (dolist (name names t) (asdf:load-system name)))))

;;; cl-repository#375: cl-repo.lock locks a package from the client's own
;;; tree at another version than the runner's client holds. CI takes the
;;; client's copy (accept) and leaves the committed lock as it is.

(defun client-tree-mode (&optional (value (nonempty-env "CL_REPO_CLIENT_TREE")))
  "The mode CL_REPO_CLIENT_TREE (VALUE) names: :INSTALL, :ACCEPT or :ERROR.
   Unset or empty: :ACCEPT, the CI default. Anything else signals an error."
  (let ((value (and value (string-trim '(#\Space #\Tab #\Newline #\Return) value))))
    (cond ((or (null value) (zerop (length value))) :accept)
          ((string-equal value "install") :install)
          ((string-equal value "accept") :accept)
          ((string-equal value "error") :error)
          (t (error "CL_REPO_CLIENT_TREE (client-tree input) takes install, accept or error, not ~s"
                    value)))))

(defun apply-client-tree-mode (&optional (mode (client-tree-mode))
                               &key (package "CL-REPOSITORY-CLIENT/SYNC-LOCK"))
  "Set the loaded client's *CLIENT-TREE-DRIFT* to MODE. With :ACCEPT also set
   *CLIENT-TREE-ACCEPT-WRITES-LOCK* to NIL: the sync uses the client's copy
   and does not write cl-repo.lock. By name: an older client lacks them.
   → MODE, or NIL when the client has no *CLIENT-TREE-DRIFT*."
  (let* ((pkg (find-package package))
         (drift (and pkg (find-symbol "*CLIENT-TREE-DRIFT*" pkg)))
         (writes (and pkg (find-symbol "*CLIENT-TREE-ACCEPT-WRITES-LOCK*" pkg))))
    (when (and drift (boundp drift))
      (setf (symbol-value drift) mode)
      (when (and writes (boundp writes))
        (setf (symbol-value writes) (not (eq mode :accept))))
      (format t "~&; ci: client-tree ~(~a~)~:[~; (cl-repo.lock is not written)~]~%"
              mode (and (eq mode :accept) writes (boundp writes)))
      mode)))

;;; cl-repository#426: the build is not byte-reproducible, so pushing a
;;; version again changes its digest and clients that hold it warn. The
;;; publish phase skips a tag the registry already has; force republishes.

(defun publish-force-p (&optional (value (nonempty-env "CL_REPO_PUBLISH_FORCE")))
  "True when CL_REPO_PUBLISH_FORCE (VALUE) is true, 1 or yes. Unset, empty,
   false, 0 or no: NIL. Anything else signals an error."
  (let ((value (and value (string-trim '(#\Space #\Tab #\Newline #\Return) value))))
    (cond ((or (null value) (zerop (length value))) nil)
          ((member value '("true" "1" "yes") :test #'string-equal) t)
          ((member value '("false" "0" "no") :test #'string-equal) nil)
          (t (error "CL_REPO_PUBLISH_FORCE (force input) takes true or false, not ~s" value)))))

(defun publish-skip-p (repository version &key exists-p (force (publish-force-p)))
  "True when REPOSITORY:VERSION is already on the registry and FORCE is off:
   the publish phase then pushes nothing. EXISTS-P is called with REPOSITORY
   and VERSION. A failing check publishes, as before the check existed."
  (cond (force
         (format t "~&; ci: force: publishing ~a:~a even if it is on the registry~%"
                 repository version)
         nil)
        ((handler-case (funcall exists-p repository version)
           (error (e)
             (format t "~&; ci: could not check ~a:~a on the registry (~a); publishing~%"
                     repository version e)
             nil))
         (format t "~&; ci: ~a:~a is already on the registry: not publishing it again ~
                    (force input to republish)~%"
                 repository version)
         t)))
