(defpackage :cl-repository-client/target-lisps
  (:use :cl)
  (:import-from :cl-oci/config #:active-dependencies)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:read-sexp-file)
  (:export #:lisp-spec-family
           #:lisp-spec-version
           #:running-lisp-p
           #:running-lisp-family
           #:running-target
           #:make-target
           #:target-family
           #:target-features
           #:target-systems
           #:target-record-p
           #:lisp-probe
           #:lisp-features
           #:lisp-builtin-systems
           #:*lisp-probe-function*
           #:*lisp-features-directory*
           #:clear-lisp-features-cache
           #:lisp-features-unavailable
           #:lisp-features-unavailable-lisp
           #:lisp-features-unavailable-reason
           #:use-running-lisp
           #:*install-target*
           #:*target-lisps*
           #:run-targets
           #:target-families
           #:dependency-feature-p
           #:target-dependencies
           #:target-builtin-system-p
           #:command-roswell-lisp
           #:*project-lisp*
           #:client-lisp-family
           #:running-features
           #:*project-lisp-version*
           #:project-package-p
           #:target-platform
           #:target-lisp
           #:target-record
           #:platform-target
           #:target-platforms
           #:unknown-target
           #:unknown-target-name
           #:unknown-target-reason
           #:cross-build-p))
(in-package :cl-repository-client/target-lisps)

;;; Feature-gated dependencies (cl-repository#469). A (:feature EXPR DEP)
;;; entry of :depends-on applies to the Lisps whose *FEATURES* satisfy EXPR.
;;; The client runs on one Lisp and may resolve for another: `cl-repo test
;;; --lisp ecl/26.5.5` loads the project on ECL, so the sync must install
;;; what ECL's features select. A target is (family :features F :systems S):
;;; the family as LISP-SPEC-FAMILY names it ("ecl"), the Lisp's *FEATURES*,
;;; and the systems it ships (miser-ffi on Miser, as sb-posix on SBCL),
;;; which no registry holds. A Lisp other than the running one is asked for
;;; both once (LISP-PROBE).
;;;
;;; A hosted client (*PROJECT-LISP*, #630) runs on a Lisp that is there to
;;; run cl-repo only. "The running Lisp" below is then the project's Lisp:
;;; the hosting one is no target and runs no project code.

(defun lisp-spec-family (spec)
  "\"ccl-bin/1.14\" -> \"ccl\": the Roswell name without version or -bin."
  (let ((name (string-downcase (subseq spec 0 (or (position #\/ spec) (length spec))))))
    (if (uiop:string-suffix-p name "-bin")
        (subseq name 0 (- (length name) 4))
        name)))

(defun lisp-spec-version (spec)
  "\"ccl-bin/1.14\" -> \"1.14\"; NIL without a version."
  (let ((slash (position #\/ spec)))
    (and slash (< (1+ slash) (length spec)) (subseq spec (1+ slash)))))

(defparameter *family-types* '(("allegro" . :acl) ("cmucl" . :cmu))
  "Families whose UIOP:IMPLEMENTATION-TYPE is not their name.")

(defvar *project-lisp* nil
  "The Roswell Lisp projects run on (\"sbcl-bin/system\") when the client is
   hosted by another Lisp, or NIL: the client's own. roswell/cl-repo names it
   in CL_REPO_PROJECT_LISP; cl-repo.ros sets this.")

(defvar *project-lisp-version* nil
  "The version *PROJECT-LISP* has now, when its name does not say it: Roswell's
   \"system\" is whatever sbcl is on PATH. CL_REPO_PROJECT_LISP_VERSION.")

(defun running-lisp-p (spec)
  "True when SPEC names the running Lisp: same implementation, and its
   version (when SPEC has one) is in LISP-IMPLEMENTATION-VERSION. Never in a
   hosted client (*PROJECT-LISP*): every project Lisp starts through ros."
  (let* ((family (lisp-spec-family spec))
         (type (or (cdr (assoc family *family-types* :test #'string=))
                   (intern (string-upcase family) :keyword)))
         (version (lisp-spec-version spec)))
    (and (null *project-lisp*)
         (eq type (uiop:implementation-type))
         (or (null version) (search version (lisp-implementation-version)))
         t)))

(defun client-lisp-family ()
  "The family of the Lisp this process is, hosting or not."
  (let ((type (uiop:implementation-type)))
    (cond ((car (rassoc type *family-types*)))
          (type (string-downcase (symbol-name type)))
          (t (let ((name (lisp-implementation-type)))
               (string-downcase (subseq name 0 (or (position #\Space name) (length name)))))))))

(defun running-lisp-family ()
  "The family of the running Lisp, as LISP-SPEC-FAMILY names its Roswell Lisp;
   the project's Lisp in a hosted client."
  (if *project-lisp*
      (lisp-spec-family *project-lisp*)
      (client-lisp-family)))

(defun make-target (family features &optional systems)
  (list family :features features :systems systems))

(defun target-family (target) (first target))
(defun target-features (target) (getf (rest target) :features))
(defun target-systems (target) (getf (rest target) :systems))

(defun target-platform (target)
  "The platform (\"emscripten/wasm32\") TARGET was named for, or NIL for a
   Lisp of this machine."
  (getf (rest target) :platform))

(defun target-lisp (target)
  "The Lisp of TARGET, as overlays name it. Its family, except for a target
   platform: there the family names the platform too."
  (or (getf (rest target) :lisp) (target-family target)))

(defun target-record (target)
  "TARGET as cl-repo.lock keeps it: keywords only, another image need not
   have a feature's package (cffi-features:darwin)."
  (append (make-target (target-family target)
                       (remove-if-not #'keywordp (target-features target))
                       (target-systems target))
          (when (target-platform target)
            (list :platform (target-platform target) :lisp (target-lisp target)))))

(defun target-record-p (target)
  "True when TARGET reads as a target: a family, keyword features, system names."
  (and (consp target) (stringp (first target))
       (listp (rest target)) (evenp (length (rest target)))
       (let ((features (target-features target))
             (systems (target-systems target)))
         (and (listp features) (every #'keywordp features)
              (listp systems) (every #'stringp systems)))))

(defun running-builtin-systems ()
  "The systems the running Lisp ships: asdf, uiop, and SBCL's contribs."
  (append '("asdf" "uiop")
          #+sbcl
          (let ((home (process-protocol:lisp-home)))
            (when home
              (let ((contrib (merge-pathnames "contrib/" home)))
                (sort (remove-duplicates
                       (mapcar #'pathname-name
                               (append (uiop:directory-files contrib "*.asd")
                                       (directory (merge-pathnames "*/*.asd" contrib))))
                       :test #'string=)
                      #'string<))))))

(defun probed-target (spec)
  "The Roswell Lisp SPEC as a target, as it reports itself (LISP-PROBE)."
  (let ((probe (lisp-probe spec)))
    (make-target (lisp-spec-family spec) (getf probe :features) (getf probe :systems))))

(defun running-target (&optional systems)
  "The running Lisp as a target, its *FEATURES* live. SYSTEMS true: with
   the systems it ships too, as a lock records it. In a hosted client the
   project's Lisp, with its systems: this process does not have them."
  (if *project-lisp*
      (probed-target *project-lisp*)
      (make-target (running-lisp-family) *features*
                   (and systems (running-builtin-systems)))))

(defun running-features ()
  "The features of the running Lisp (RUNNING-TARGET)."
  (target-features (running-target)))

;;; Asking another Lisp

(define-condition lisp-features-unavailable (error)
  ((lisp :initarg :lisp :reader lisp-features-unavailable-lisp)
   (reason :initarg :reason :reader lisp-features-unavailable-reason))
  (:report (lambda (c s)
             (format s "cl-repo: cannot read the features of ~a: ~a"
                     (lisp-features-unavailable-lisp c) (lisp-features-unavailable-reason c))))
  (:documentation "The Roswell Lisp a run targets (--lisp, CL_REPOSITORY_LISP,
   `ros -L`) did not report its *FEATURES*. USE-RUNNING-LISP resolves the
   feature-gated dependencies for the running Lisp alone."))

(defparameter *features-marker* "cl-repo-features:"
  "Printed before the probe's answer, so Roswell's own output is skipped.")

(defun features-form ()
  "What the asked Lisp runs: load ASDF, keep only the source registry the
   Lisp ships (no user or environment configuration), and print its
   features, the systems that registry and ASDF's preloaded ones name, and
   its packages (nicknames too)."
  (format nil "(progn (require \"asdf\") ~
               (funcall (find-symbol \"INITIALIZE-SOURCE-REGISTRY\" \"ASDF\") ~
                        (quote (:source-registry :ignore-inherited-configuration))) ~
               (let ((names (copy-list (funcall (find-symbol \"REGISTERED-SYSTEMS\" \"ASDF\"))))) ~
                 (maphash (lambda (k v) (declare (ignore v)) (pushnew k names :test (function string=))) ~
                          (symbol-value (find-symbol \"*SOURCE-REGISTRY*\" \"ASDF\"))) ~
                 (terpri) (write-string ~s) ~
                 (prin1 (list :features (remove-if-not (function keywordp) *features*) ~
                              :systems (sort names (function string<)) ~
                              :packages (loop for p in (list-all-packages) ~
                                              collect (package-name p) ~
                                              append (package-nicknames p)))) ~
                 (terpri) (finish-output)))"
          *features-marker*))

(defun probe-plist-p (form)
  (and (consp form) (evenp (length form))
       (let ((features (getf form :features :none))
             (systems (getf form :systems))
             ;; Kept before #630: asked again
             (packages (getf form :packages :none)))
         (and (listp features) (every #'keywordp features)
              (listp systems) (every #'stringp systems)
              (listp packages) (every #'stringp packages)))))

(defun parse-features-output (output)
  "The plist (:features F :systems S) after *FEATURES-MARKER* in OUTPUT, or NIL."
  (let ((at (search *features-marker* output :from-end t)))
    (when at
      (let ((form (ignore-errors
                    (let ((*read-eval* nil)
                          (*package* (find-package :keyword)))
                      (read-from-string output t nil :start (+ at (length *features-marker*)))))))
        (and (probe-plist-p form) form)))))

(defun ask-lisp-features (spec)
  "Start the Roswell Lisp SPEC (`ros -L SPEC +Q`) and read its *FEATURES*
   (keywords only) and the systems it ships (FEATURES-FORM): a plist
   (:features F :systems S). Failure signals LISP-FEATURES-UNAVAILABLE."
  (multiple-value-bind (output code)
      (handler-case
          (multiple-value-bind (out err code)
              (uiop:run-program (list "ros" "-L" spec "+Q" "-e" (features-form) "-q")
                                :output :string :error-output :output
                                :input nil :ignore-error-status t)
            (declare (ignore err))
            (values out code))
        (error (e)
          (error 'lisp-features-unavailable :lisp spec :reason (princ-to-string e))))
    (or (parse-features-output output)
        (error 'lisp-features-unavailable
               :lisp spec
               :reason (format nil "`ros -L ~a` exited ~a without its feature list: ~a"
                               spec code
                               (string-trim '(#\Space #\Newline #\Return)
                                            (subseq output (max 0 (- (length output) 300)))))))))

(defvar *lisp-probe-function* 'ask-lisp-features
  "Function (spec) → (:features F :systems S) of the Roswell Lisp SPEC.
   Tests stub it.")

(defvar *lisp-features-directory* nil
  "Where the features of versioned Lisps are kept between runs; NIL: the
   XDG cache, cl-repository/lisp-features/.")

(defvar *lisp-features-cache* (make-hash-table :test 'equal)
  "spec → its probe plist, for this process.")

(defun clear-lisp-features-cache ()
  (clrhash *lisp-features-cache*))

(defun lisp-features-file (spec)
  "The file the features of the versioned SPEC are kept in, or NIL when
   SPEC names no version: Roswell's default version of a Lisp can change, and
   so can its \"system\" one, kept under the version it has now when that is
   known (*PROJECT-LISP-VERSION*)."
  (let* ((version (lisp-spec-version spec))
         (now (and (equal spec *project-lisp*) *project-lisp-version*))
         (key (cond ((equal version "system") (and now (format nil "~a ~a" spec now)))
                    (version spec))))
    (when key
      (merge-pathnames (format nil "~a.sexp"
                               (substitute-if #\_ (lambda (c) (find c "/\\: ")) key))
                       (or *lisp-features-directory*
                           (uiop:xdg-cache-home "cl-repository" "lisp-features/"))))))

(defun read-kept-features (spec)
  (let ((file (lisp-features-file spec)))
    (when (and file (probe-file file))
      (let ((form (ignore-errors (read-sexp-file file))))
        (and (probe-plist-p form) form)))))

(defun keep-features (spec probe)
  (let ((file (lisp-features-file spec)))
    (when file
      (ignore-errors
       (ensure-directories-exist file)
       (with-atomic-output-file (s file)
         (with-standard-io-syntax
           (let ((*print-readably* nil))
             (prin1 probe s)
             (terpri s))))))))

(defun lisp-probe (spec)
  "(:features F :systems S) of the Roswell Lisp SPEC (\"ecl/26.5.5\"), asked
   once per process (*LISP-PROBE-FUNCTION*). A SPEC with a version is kept
   on disk too (*LISP-FEATURES-DIRECTORY*): it does not change. Failure
   signals LISP-FEATURES-UNAVAILABLE."
  (or (gethash spec *lisp-features-cache*)
      (setf (gethash spec *lisp-features-cache*)
            (or (read-kept-features spec)
                (let ((probe (funcall *lisp-probe-function* spec)))
                  (keep-features spec probe)
                  probe)))))

(defun lisp-features (spec)
  "*FEATURES* of the Roswell Lisp SPEC (LISP-PROBE)."
  (getf (lisp-probe spec) :features))

(defun lisp-builtin-systems (spec)
  "The systems the Roswell Lisp SPEC ships (LISP-PROBE)."
  (getf (lisp-probe spec) :systems))

(defun project-package-p (name)
  "True when the project's Lisp of a hosted client has the package NAME from
   the start (sb-gray): no system defines it, as ASDF knows there."
  (member name (getf (lisp-probe *project-lisp*) :packages) :test #'string-equal))

;;; The Lisps a resolution is for

(defvar *target-lisps* nil
  "The Lisps feature-gated dependencies are resolved for: targets (family
   :features F :systems S). A gated dependency applies when its feature
   expression holds on one of them. NIL: the running Lisp alone.")

(defvar *install-target* nil
  "The other Lisp this invocation will run, or NIL for the client itself.
   Unlike *TARGET-LISPS*, this never includes targets remembered by the lock.")

(defun run-targets (spec)
  "The targets of a run for SPEC, a Roswell Lisp name or NIL: the running
   Lisp, and SPEC's Lisp when it is another implementation. When it cannot
   be asked, USE-RUNNING-LISP leaves it out."
  (let ((running (running-target)))
    (if (or (null spec) (running-lisp-p spec)
            (string= (lisp-spec-family spec) (target-family running)))
        (list running)
        (restart-case (list running (probed-target spec))
          (use-running-lisp ()
            :report "Resolve feature-gated dependencies for the running Lisp alone."
            (list running))))))

;;; A platform to build for (#657). `--target emscripten/wasm32` names it, for
;;; no Lisp on this machine can be asked: the tables below stand in for its
;;; *FEATURES*. The Lisp's row is what the Lisp itself reports, less what
;;; belongs to the platform.

(defparameter *platform-rows*
  '(("emscripten/wasm32" "miser" :emscripten :wasm32 :unix :os-unix)
    ("android/arm64" "ecl" :android :unix :os-unix :arm64 :aarch64)
    ("ios/arm64" "ecl" :ios :darwin :unix :os-unix :os-macosx :arm64 :aarch64)
    ("linux/amd64" "sbcl" :linux :unix :os-unix :x86-64 :x86_64)
    ("linux/arm64" "sbcl" :linux :unix :os-unix :arm64 :aarch64)
    ("darwin/amd64" "sbcl" :darwin :bsd :unix :os-unix :os-macosx :x86-64 :x86_64)
    ("darwin/arm64" "sbcl" :darwin :bsd :unix :os-unix :os-macosx :arm64 :aarch64)
    ("windows/amd64" "sbcl" :windows :win32 :mswindows :os-windows :x86-64 :x86_64))
  "(platform default-lisp feature ...) of each target platform.")

(defparameter *lisp-rows*
  '(("miser" (:asdf3.3 :asdf3.2 :asdf3.1 :asdf3 :asdf2 :asdf :asdf-unicode
              :miser :ansi-cl :common-lisp :64-bit :little-endian :ieee-floating-point
              :package-local-nicknames :unicode)
     ("asdf" "asdf-package-system" "miser-concurrency" "miser-deflate" "miser-ffi"
      "miser-fiber" "miser-gray" "miser-prof" "miser-socket" "miser-term" "miser-thread"
      "uiop"))
    ("ecl" (:asdf3.1 :asdf3 :asdf2 :asdf :asdf-package-system :asdf-unicode
            :ecl :common :ansi-cl :common-lisp :clos :clos-streams :gray-streams-module
            :ffi :dffi :little-endian :ieee-floating-point :long-float :long-long
            :package-local-nicknames :unicode)
     ("asdf" "asdf-package-system" "cmp" "sockets" "uiop")))
  "(lisp features systems) of the Lisps that a target can be built for and
that cannot be asked. The running Lisp describes itself.")

(define-condition unknown-target (error)
  ((name :initarg :name :reader unknown-target-name)
   (reason :initarg :reason :reader unknown-target-reason))
  (:documentation "--target names a platform, or --lisp with it a Lisp, that cl-repo has no
   features for.")
  (:report (lambda (c stream)
             (format stream "cl-repo: cannot build for ~a: ~a"
                     (unknown-target-name c) (unknown-target-reason c)))))

(defun target-platforms ()
  "The names --target takes."
  (mapcar #'first *platform-rows*))

(defun platform-target (platform &optional lisp)
  "The target of a build for PLATFORM (\"emscripten/wasm32\"), an os/arch as the
   overlays of a package name it. LISP: the family of the Lisp it is for
   (\"miser\", a Roswell name's version does not count), by default the one
   that runs there. Its :emscripten, :wasm32 ... decide the feature-gated
   dependencies, and os and arch the overlays. Its family, the lock's name
   for it, is LISP-OS-ARCH. UNKNOWN-TARGET when there is no such row."
  (destructuring-bind (&optional name default &rest own)
      (assoc platform *platform-rows* :test #'string-equal)
    (unless name
      (error 'unknown-target :name platform
                             :reason (format nil "--target takes ~{~a~^, ~}" (target-platforms))))
    (let* ((lisp (if lisp (lisp-spec-family lisp) default))
           (row (rest (assoc lisp *lisp-rows* :test #'string=)))
           (any (reduce #'union *platform-rows* :key #'cddr)))
      (unless row
        (unless (string= lisp (running-lisp-family))
          (error 'unknown-target :name (format nil "~a on ~a" lisp platform)
                                 :reason (format nil "its features are not known. --lisp takes ~a~{, ~a~}"
                                                 (running-lisp-family) (mapcar #'first *lisp-rows*))))
        (setf row (list (set-difference (running-features) any)
                        (target-systems (running-target t)))))
      (append (make-target (format nil "~a-~a" lisp (substitute #\- #\/ name))
                           (append own (first row)) (second row))
              (list :platform name :lisp lisp)))))

(defun cross-build-p ()
  "True when this run installs for a target platform (PLATFORM-TARGET):
   nothing this process or the client's own tree has counts as present."
  (and *install-target* (target-platform *install-target*) t))

(defun target-feature-sets ()
  (if *target-lisps* (mapcar #'target-features *target-lisps*) (list (running-features))))

(defun target-families ()
  "The families of *TARGET-LISPS*."
  (if *target-lisps* (mapcar #'target-family *target-lisps*) (list (running-lisp-family))))

(defun dependency-feature-p (expression)
  "True when the feature EXPRESSION of a (:feature EXPRESSION DEP) holds on
   one of the target Lisps (*TARGET-LISPS*)."
  (some (lambda (features)
          (let ((*features* features))
            (uiop:featurep expression)))
        (target-feature-sets)))

(defun target-dependencies (deps)
  "DEPS, a :depends-on list of a package config, that apply to one of the
   target Lisps, without their gates (ACTIVE-DEPENDENCIES of each)."
  (let ((out '()))
    (dolist (features (target-feature-sets) (nreverse out))
      (dolist (dep (active-dependencies deps features))
        (pushnew dep out :test #'equal)))))

(defun target-builtin-system-p (name)
  "True when a target Lisp other than this process ships the system NAME
   (miser-ffi on Miser): present for it, never looked up in a registry."
  (let ((name (string-downcase (string name)))
        (own (client-lisp-family)))
    (some (lambda (target)
            (and (string/= (target-family target) own)
                 (member name (target-systems target) :test #'string=)))
          *target-lisps*)))

(defun command-roswell-lisp (argv)
  "The Lisp a `ros` command line ARGV starts: the value of its -L or --lisp
   option before any --, or NIL."
  (when (and argv (stringp (first argv))
             (string-equal (pathname-name (first argv)) "ros"))
    (loop for (arg next) on (rest argv)
          until (equal arg "--")
          when (and next (member arg '("-L" "--lisp") :test #'string=))
            return next)))
