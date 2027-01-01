(defpackage :cl-repository-client/tests/sync-lock-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory #:environment #:function-stubs)
  (:import-from :cl-repository-test-support #:call-with-asdf-state)
  (:import-from :cl-repository-client/project #:cmd-sync #:cmd-test #:cmd-lock-project
                #:not-a-project)
  (:import-from :cl-repository-client/sync-lock
                #:lockfile-not-current #:lockfile-stale-reason #:closure-packages
                #:closure-line-conflicts #:lockfile-tag-moved #:lockfile-tag-superseded
                #:project-inputs
                #:closure-client-packages #:client-tree-version-mismatch
                #:client-tree-version-mismatch-system #:client-tree-version-mismatch-locked
                #:client-tree-version-mismatch-client #:install-locked-version
                #:use-client-version #:*client-tree-drift*
                #:*client-tree-accept-writes-lock*
                #:*accepted-client-packages*
                #:*refused-client-packages*
                #:client-release-below-floor
                #:locked-releases-below-floor
                #:locked-releases-below-floor-releases)
  (:import-from :cl-repository-client/commands #:lockfile-digest-mismatch)
  (:import-from :cl-repository-client/lockfile
                #:lockfile-entry #:read-lockfile #:write-lockfile #:read-lockfile-inputs
                #:lockfile-entry-system #:lockfile-entry-version
                #:lockfile-entry-index-digest #:lockfile-entry-registry
                #:lockfile-entry-client-tree)
  (:import-from :cl-repository-client/installer #:make-install-result #:system-install-path)
  (:import-from :cl-oci/config #:cl-system-config))
(in-package :cl-repository-client/tests/sync-lock-test)

;;; A project synced against a fake registry (cl-repository#155). The
;;; project depends on lk-a, which needs lk-b (1.0 and 2.0 published), and
;;; its :ci :with installs lk-c. A sync that resolves asks the version
;;; lister and the config fetcher, and reinstalls the :with extra (always
;;; forced); a sync from a current cl-repo.lock asks neither. Installs are
;;; fake: an .asd in the install tree. A request that reaches the network
;;; is an error.

(defparameter *spec*
  '(("cl-repo-lk-a" ("1.0" "cl-repo-lk-b"))
    ("cl-repo-lk-b" ("1.0") ("2.0"))
    ("cl-repo-lk-c" ("1.0"))))

(defparameter *fake-systems* '("cl-repo-lk-a" "cl-repo-lk-b" "cl-repo-lk-c"))

(defparameter *project* "cl-repo-lk-proj")

(defstruct calls (listings 0) (fetches 0) (tag-lists 0) (installs '()) (network 0))

(defvar *calls*)

(defun spec-versions (name)
  (cdr (assoc name *spec* :test #'string=)))

(defun spec-deps (name version)
  (cdr (assoc version (spec-versions name) :test #'string=)))

(defun fake-digest (name version)
  (format nil "sha256:~a-~a" name version))

(defun repository-name (repository)
  (subseq repository (1+ (position #\/ repository :from-end t))))

(defvar *bundles* '()
  "((package version) (system version) ...): the other .asd files the fake
   image of PACKAGE VERSION carries, as an image packed from a multi-system
   checkout does (sql-backend-postgres:0.1.0 carries sql-protocol.asd, #222).")

(defun fake-install (url repository reference &key type (record t))
  (declare (ignore type))
  (let* ((name (repository-name repository))
         (dir (system-install-path name reference)))
    (push (cons name reference) (calls-installs *calls*))
    (ensure-directories-exist dir)
    (with-open-file (o (merge-pathnames (format nil "~a.asd" name) dir)
                       :direction :output :if-exists :supersede)
      (format o "(defsystem ~s :version ~s :depends-on ~s)~%"
              name reference (spec-deps name reference)))
    (loop for (system version) in (cdr (assoc (list name reference) *bundles* :test #'equal))
          do (with-open-file (o (merge-pathnames (format nil "~a.asd" system) dir)
                                :direction :output :if-exists :supersede)
               (format o "(defsystem ~s :version ~s)~%" system version)))
    ;; the installer records the digest in the directory (.cl-repo-digest, #226)
    (when record
      (cl-repository-client/installer::record-installed-index-digest dir (fake-digest name reference)))
    (make-install-result :path dir :name name :version reference
                         :index-digest (fake-digest name reference) :registry-url url)))

(defun fake-head (registry repository reference)
  "HEAD of the fake registry: every tag names its FAKE-DIGEST."
  (declare (ignore registry))
  (let ((headers (make-hash-table :test 'equal)))
    (setf (gethash "docker-content-digest" headers)
          (fake-digest (repository-name repository) reference))
    (values 200 headers)))

(defun fake-manifest (registry repository reference)
  (declare (ignore registry))
  (let ((headers (make-hash-table :test 'equal)))
    (setf (gethash "docker-content-digest" headers)
          (fake-digest (repository-name repository) reference))
    (values (babel:string-to-octets "{}") 200 headers)))

(defmacro with-stubs ((&rest pairs) &body body)
  "Run BODY with each (SYMBOL FUNCTION) of PAIRS as SYMBOL's definition."
  (let ((stub (gensym "STUB")))
    `(with-fixture (,stub function-stubs)
       ,@(loop for (name replacement) in pairs
               collect `(funcall ,stub ',name ,replacement))
       ,@body)))

(deftest issue-478-fixtures-clean-up-on-nonlocal-exit
  (let* ((name "CL_REPO_FIXTURE_478")
         (before (uiop:getenv name))
         (original (fdefinition 'spec-versions))
         (temp nil))
    (ok (eq :done
            (catch 'leave
              (with-fixture (dir scratch-directory)
                (setf temp dir)
                (with-fixture (put environment)
                  (funcall put name "one")
                  (funcall put name "two")
                  (with-stubs ((spec-versions (constantly :stub)))
                    (ok (eq :stub (funcall (fdefinition 'spec-versions) "ignored")))
                    (ok (equal "two" (uiop:getenv name)))
                    (throw 'leave :done)))))))
    (ok (and temp (not (probe-file temp))))
    (ok (equal before (uiop:getenv name)))
    (ok (eq original (fdefinition 'spec-versions)))))

(defun write-project (dir &key description (newline (string #\Newline)))
  "The project's .asd. DESCRIPTION is an edit that keeps the dependencies;
   NEWLINE the line end it is written with."
  (with-open-file (o (merge-pathnames (format nil "~a.asd" *project*) dir)
                     :direction :output :if-exists :supersede)
    (format o "(defsystem ~s~@[ :description ~s~] :depends-on (\"cl-repo-lk-a\") ~
               :properties (:cl-repo (:ci (:with (\"cl-repo-lk-c\")))))~a"
            *project* description newline)))

(defun touch-project (dir)
  "Rewrite the project's .asd with the same bytes a second after the lock
   (file write dates count whole seconds): only its write date changes, as
   in a fresh checkout."
  (sleep 1.1)
  (write-project dir))

(defvar *edits* 0)

(defun change-project (dir)
  "Edit the project's .asd (a new :description, the same dependencies)."
  (write-project dir :description (format nil "edit ~d" (incf *edits*))))

(defun forget-systems ()
  (dolist (name (cons *project* *fake-systems*))
    (asdf:clear-system name)))

(defun call-with-fake-registry (thunk)
  (call-with-asdf-state
   (lambda ()
     (with-fixture (root scratch-directory)
       (with-fixture (put environment)
         (let ((dir (merge-pathnames "proj/" root))
               (*calls* (make-calls)))
           (ensure-directories-exist dir)
           (ensure-directories-exist (merge-pathnames "systems/" root))
           (write-project dir)
           (let ((cl-repository-client/installer::*systems-root* (merge-pathnames "systems/" root))
                 (cl-repository-client/quickload:*registries* '(("https://fake.test" :namespace "ns")))
                 (cl-repository-client/commands:*default-registry* "https://fake.test")
                 (cl-repository-client/commands:*default-namespace* "ns")
                 (cl-repository-client/protected-systems::*loaded-systems-snapshot*
                   (make-hash-table :test 'equal))
                 (cl-repository-client/quickload::*config-loaded* t)
                 (cl-repository-client/project:*sync-with* nil)
                 (cl-repository-client/project:*use-lockfile* t)
                 (cl-repository-client/asdf-integration:*locked-versions* nil)
                 (cl-repository-client/sync-lock:*accepted-client-packages* '())
                 (*refused-client-packages* '())
                 (cl-repository-client/constraint-builder:*resolution-cache* nil)
                 (cl-oci-client/pull:*pull-cache* nil)
                 (cl-repository-client/constraint-builder::*version-lister*
                   (lambda (name registries)
                     (declare (ignore registries))
                     (incf (calls-listings *calls*))
                     (mapcar #'car (spec-versions name))))
                 (cl-repository-client/constraint-builder::*config-fetcher*
                   (lambda (name version registries)
                     (declare (ignore registries))
                     (incf (calls-fetches *calls*))
                     (and (assoc version (spec-versions name) :test #'string=)
                          (make-instance 'cl-system-config :system-name name :version version
                                                           :depends-on (spec-deps name version)))))
                 (cl-oci/runtime:*quiet* t))
             (funcall put "CL_REPO_CONFIG_CACHE" "off")
             (with-stubs ((cl-repository-client/installer:install-system #'fake-install)
                          (cl-oci-client/pull:pull-manifest-raw #'fake-manifest)
                          (cl-oci-client/content-discovery:list-tags
                           (lambda (registry repository &rest keys)
                             (declare (ignore registry keys))
                             (incf (calls-tag-lists *calls*))
                             (mapcar #'car (spec-versions (repository-name repository)))))
                          (cl-oci-client/registry:registry-request
                           (lambda (&rest args)
                             (incf (calls-network *calls*))
                             (error "network request in a test: ~s" args)))
                          (cl-oci-client/registry:registry-request-batch
                           (lambda (&rest args)
                             (incf (calls-network *calls*))
                             (error "network request in a test: ~s" args))))
               (funcall thunk dir)))))))))

(defmacro with-fake-registry ((dir) &body body)
  `(call-with-fake-registry (lambda (,dir) ,@body)))

(defun sync (dir &rest keys)
  "CMD-SYNC of DIR, as a fresh `cl-repo sync` (nothing registered from an
   earlier one). → what it asked of the fake registry."
  (setf *calls* (make-calls))
  (forget-systems)
  (apply #'cmd-sync :directory dir keys)
  *calls*)

(defun lock-of (dir)
  (mapcar (lambda (e)
            (list (lockfile-entry-system e) (lockfile-entry-version e)
                  (lockfile-entry-index-digest e) (lockfile-entry-registry e)))
          (read-lockfile (merge-pathnames "cl-repo.lock" dir))))

(defun lock-date (dir)
  (file-write-date (merge-pathnames "cl-repo.lock" dir)))

(defparameter *closure-lock*
  '(("cl-repo-lk-a" "1.0" "sha256:cl-repo-lk-a-1.0" "https://fake.test")
    ("cl-repo-lk-b" "2.0" "sha256:cl-repo-lk-b-2.0" "https://fake.test")
    ("cl-repo-lk-c" "1.0" "sha256:cl-repo-lk-c-1.0" "https://fake.test")))

(defun resolved-p (calls)
  "Something was looked up: a version listing (resolution) or a tag listing
   (an install that picks the newest tag)."
  (plusp (+ (calls-listings calls) (calls-tag-lists calls))))

(defun quiet-p (calls)
  "Nothing was resolved, listed or requested."
  (and (zerop (calls-listings calls)) (zerop (calls-fetches calls))
       (zerop (calls-tag-lists calls)) (zerop (calls-network calls))))

(deftest sync-writes-the-closure-to-the-lock
  (with-fake-registry (dir)
    (let ((calls (sync dir)))
      (ok (resolved-p calls) "no lock: resolved")
      (ok (equal *closure-lock* (lock-of dir))
          "every package of the closure, the :with extra and the transitive lk-b included,
           with the digests of its install")
      (ok (null (lockfile-stale-reason dir)) "the lock is current"))))

(deftest cmd-lock-in-a-project-writes-its-closure
  "#159: `cl-repo lock` in a project locks the dependency closure. An
   installed system outside it, and a lock an older `cl-repo lock` wrote
   with every installed system, leave no entry."
  (with-fake-registry (dir)
    (preinstall-with-version-file "cl-repo-lk-zz" "9.9")
    (setf *calls* (make-calls))
    (forget-systems)
    (cmd-lock-project :directory dir)
    (ok (equal *closure-lock* (lock-of dir)) "no lock: the closure")
    (write-lockfile (cons (make-instance 'lockfile-entry
                                         :system "cl-repo-lk-zz" :version "9.9"
                                         :index-digest "sha256:zz"
                                         :registry "https://fake.test")
                          (read-lockfile (merge-pathnames "cl-repo.lock" dir)))
                    (merge-pathnames "cl-repo.lock" dir))
    (setf *calls* (make-calls))
    (forget-systems)
    (cmd-lock-project :directory dir)
    (ok (equal *closure-lock* (lock-of dir)) "an every-installed lock: the closure")
    (ok (null (lockfile-stale-reason dir)) "the lock is current")))

;;; cl-repository#601: the closure for the lock was walked again after the
;;; sync's pin had ended. Reading an .asd there loaded its
;;; :defsystem-depends-on, the locked versions, over the client's own systems.
(deftest issue-601-cmd-lock-walks-the-closure-with-the-clients-systems-pinned
  (with-fake-registry (dir)
    (sync dir)
    (let ((walk #'cl-repository-client/project:project-closure)
          (pinned '()))
      (with-stubs ((cl-repository-client/project:project-closure
                    (lambda (&rest args)
                      (push (and (cl-oci-client/pin:pinned-system-p "alexandria") t) pinned)
                      (apply walk args))))
        (cmd-lock-project :directory dir))
      (ok (<= 2 (length pinned)) "the sync and the lock both walk")
      (ok (every #'identity pinned)))))

(deftest a-current-lock-is-installed-without-resolving
  (with-fake-registry (dir)
    (sync dir)
    (let ((date (lock-date dir))
          (calls (sync dir)))
      (ok (quiet-p calls) "no version listing, config or tag listing")
      (ok (null (calls-installs calls)) "the forced :with extra is not reinstalled")
      (ok (= date (lock-date dir)) "the lock is left as it is"))
    (testing "cl-repo test"
      (setf *calls* (make-calls))
      (forget-systems)
      (cmd-test :directory dir :pre-test (lambda () nil))
      (ok (quiet-p *calls*)))
    (testing "an empty install tree is installed at the locked versions, by tag"
      (dolist (name *fake-systems*)
        (uiop:delete-directory-tree
         (merge-pathnames (format nil "~a/" name) (cl-repository-client/installer:systems-root))
         :validate t))
      (let ((calls (sync dir)))
        (ok (quiet-p calls))
        (ok (equal '(("cl-repo-lk-a" . "1.0") ("cl-repo-lk-b" . "2.0") ("cl-repo-lk-c" . "1.0"))
                   (sort (copy-list (calls-installs calls)) #'string< :key #'car)))
        (ok (equal *closure-lock* (lock-of dir)))))))

(deftest the-registry-loads-the-locked-version
  "lk-b 1.0 locked while 2.0 is newer: a sync installs 1.0 next to 2.0 and
   the registry resolves to it, so the lock stays current."
  (with-fake-registry (dir)
    (sync dir)
    (write-lockfile (mapcar (lambda (e)
                              (if (string= (lockfile-entry-system e) "cl-repo-lk-b")
                                  (make-instance 'lockfile-entry
                                                 :system "cl-repo-lk-b" :version "1.0"
                                                 :index-digest "sha256:cl-repo-lk-b-1.0"
                                                 :registry "https://fake.test")
                                  e))
                            (read-lockfile (merge-pathnames "cl-repo.lock" dir)))
                    (merge-pathnames "cl-repo.lock" dir))
    (let ((calls (sync dir)))
      (ok (quiet-p calls))
      (ok (equal '(("cl-repo-lk-b" . "1.0")) (calls-installs calls)))
      (ok (equal '(("cl-repo-lk-b" . "1.0")) (closure-packages '("cl-repo-lk-b")))
          "what a fresh image under this registry loads"))))

(deftest a-newer-asd-keeps-the-lock-current
  "cl-repository#224: a write date is no content. After a checkout the .asd
   can be newer than the lock: the lock stays current."
  (with-fake-registry (dir)
    (sync dir)
    (touch-project dir)
    (ok (> (file-write-date (merge-pathnames (format nil "~a.asd" *project*) dir)) (lock-date dir))
        "precondition: the .asd is newer than the lock")
    (ok (null (lockfile-stale-reason dir)) "the lock is current")
    (let ((date (lock-date dir))
          (calls (sync dir)))
      (ok (quiet-p calls) "nothing resolved")
      (ok (= date (lock-date dir)) "and the lock not rewritten"))
    (ok (quiet-p (sync dir :locked t)) "--locked installs from it")))

(deftest a-crlf-checkout-keeps-the-lock-current
  "core.autocrlf: the same .asd with CRLF line ends is the same input."
  (with-fake-registry (dir)
    (sync dir)
    (write-project dir :newline (coerce '(#\Return #\Newline) 'string))
    (ok (null (lockfile-stale-reason dir)))))

(deftest an-older-asd-that-changed-makes-the-lock-stale
  "cl-repository#224: the lock newer than an edited .asd (checkout order)
   is stale all the same."
  (with-fake-registry (dir)
    (sync dir)
    (change-project dir)
    (let ((path (merge-pathnames "cl-repo.lock" dir)))
      (sleep 1.1)
      (write-lockfile (read-lockfile path) path (read-lockfile-inputs path)))
    (ok (< (file-write-date (merge-pathnames (format nil "~a.asd" *project*) dir)) (lock-date dir))
        "precondition: the lock is newer than the .asd")
    (ok (equal (format nil "~a.asd changed" *project*) (lockfile-stale-reason dir))
        (format nil "stale: ~a" (lockfile-stale-reason dir)))
    (ok (resolved-p (sync dir)) "resolved again")
    (ok (null (lockfile-stale-reason dir)))))

(deftest a-changed-input-file-set-makes-the-lock-stale
  (with-fake-registry (dir)
    (sync dir)
    (let ((conf (merge-pathnames "cl-repo.conf" dir)))
      (with-open-file (o conf :direction :output :if-exists :supersede)
        (write-line "(:registries ())" o))
      (ok (equal "cl-repo.conf was added" (lockfile-stale-reason dir)))
      (delete-file conf)
      (ok (null (lockfile-stale-reason dir)) "and current again without it"))
    (let ((other (merge-pathnames "other.asd" dir))
          (path (merge-pathnames "cl-repo.lock" dir)))
      (with-open-file (o other :direction :output)
        (write-line "(defsystem \"other\")" o))
      ;; the lock as a sync with other.asd present records it
      (write-lockfile (read-lockfile path) path (project-inputs dir))
      (ok (null (lockfile-stale-reason dir)) "precondition: other.asd recorded")
      (delete-file other))
    (ok (equal "other.asd was removed" (lockfile-stale-reason dir)))))

(deftest a-lock-without-an-inputs-record-is-current-and-gets-one
  "cl-repository#224: a lock an older client wrote records no inputs. It is
   current when the other checks pass; a sync from it adds the record and
   keeps the entries, --locked leaves the file as it is."
  (with-fake-registry (dir)
    (sync dir)
    (let ((path (merge-pathnames "cl-repo.lock" dir)))
      (write-lockfile (read-lockfile path) path)
      (ok (eq :none (read-lockfile-inputs path)) "precondition: no record")
      (touch-project dir)
      (multiple-value-bind (reason unrecorded) (lockfile-stale-reason dir)
        (ok (null reason))
        (ok (eq :unrecorded unrecorded)))
      (ok (quiet-p (sync dir :locked t)) "--locked installs from it")
      (ok (eq :none (read-lockfile-inputs path)) "and does not write it")
      (ok (quiet-p (sync dir)) "a sync installs from it")
      (ok (equal (project-inputs dir) (read-lockfile-inputs path)) "and records the inputs")
      (ok (equal *closure-lock* (lock-of dir)) "the entries unchanged"))))

(deftest a-changed-asd-makes-the-lock-stale
  (with-fake-registry (dir)
    (sync dir)
    (change-project dir)
    (ok (search ".asd changed" (lockfile-stale-reason dir)))
    (let ((before (read-lockfile-inputs (merge-pathnames "cl-repo.lock" dir)))
          (calls (sync dir)))
      (ok (resolved-p calls) "resolved again")
      (ok (and (not (equal before (project-inputs dir)))
               (equal (project-inputs dir) (read-lockfile-inputs (merge-pathnames "cl-repo.lock" dir))))
          "and the lock rewritten, with the edited .asd's record")
      (ok (equal *closure-lock* (lock-of dir)))
      (ok (null (lockfile-stale-reason dir))))))

(deftest a-lock-that-misses-a-package-is-not-current
  (with-fake-registry (dir)
    (sync dir)
    (write-lockfile (remove "cl-repo-lk-b" (read-lockfile (merge-pathnames "cl-repo.lock" dir))
                            :key #'lockfile-entry-system :test #'string=)
                    (merge-pathnames "cl-repo.lock" dir))
    (ok (resolved-p (sync dir)) "resolved")
    (ok (equal *closure-lock* (lock-of dir)) "and the missing package locked")))

(deftest locked-fails-instead-of-resolving
  (with-fake-registry (dir)
    (ok (signals (sync dir :locked t) 'lockfile-not-current) "no lock")
    (ok (quiet-p *calls*))
    (sync dir)
    (ok (quiet-p (sync dir :locked t)) "a current lock is installed")
    (change-project dir)
    (let ((e (handler-case (progn (sync dir :locked t) nil)
               (lockfile-not-current (e) e))))
      (ok e "a stale lock")
      (ok (and e (search ".asd changed" (princ-to-string e))) "says why"))
    (ok (quiet-p *calls*) "nothing resolved")
    (ok (signals (sync dir :locked t :lock nil) 'error) "--locked with --no-lock")))

(deftest no-lock-resolves-and-leaves-the-lock-alone
  (with-fake-registry (dir)
    (sync dir)
    (change-project dir)
    (let* ((leaked '())
           (date (lock-date dir))
           (before (lock-of dir))
           (calls (let ((cl-repository-client/quickload:*install-recorder*
                         (lambda (result) (push result leaked))))
                    (sync dir :lock nil))))
      (ok (resolved-p calls))
      (ok (= date (lock-date dir)) "not rewritten")
      (ok (equal before (lock-of dir)))
      (ok (calls-installs calls) "the :with extra was installed")
      (ok (null leaked) "and not added to a lock (the current directory's) either"))))

(deftest a-moved-tag-is-not-installed
  (with-fake-registry (dir)
    (sync dir)
    (uiop:delete-directory-tree
     (merge-pathnames "cl-repo-lk-c/" (cl-repository-client/installer:systems-root)) :validate t)
    (write-lockfile (mapcar (lambda (e)
                              (if (string= (lockfile-entry-system e) "cl-repo-lk-c")
                                  (make-instance 'lockfile-entry
                                                 :system "cl-repo-lk-c" :version "1.0"
                                                 :index-digest "sha256:published-again"
                                                 :registry "https://fake.test")
                                  e))
                            (read-lockfile (merge-pathnames "cl-repo.lock" dir)))
                    (merge-pathnames "cl-repo.lock" dir))
    ;; the fake registry answers the pinned digest too, with content that
    ;; hashes to another one: no install of it (#324 pulls a moved release
    ;; tag's pin only when its content matches)
    (ok (signals (sync dir) 'lockfile-digest-mismatch))
    (ok (null (calls-installs *calls*)))))

(deftest a-package-no-registry-answers-for-gets-an-empty-digest
  ;; REMOTE-DIGEST returns a single NIL when no registry has the tag (a
  ;; quicklisp "latest" package): the entry still comes out, digest "".
  ;; 0.27.32 failed every sync with "invalid number of arguments: 1" here.
  (with-stubs ((cl-repository-client/sync-lock::local-digest
                (lambda (package version) (declare (ignore package version)) nil))
               (cl-repository-client/sync-lock::remote-digest
                (lambda (package version) (declare (ignore package version)) nil)))
    (let ((e (cl-repository-client/sync-lock::lock-entry "cl-utilities" "latest")))
      (ok (equal "cl-utilities" (lockfile-entry-system e)))
      (ok (equal "latest" (lockfile-entry-version e)))
      (ok (equal "" (lockfile-entry-index-digest e)))
      (ok (equal "" (lockfile-entry-registry e))))))

(deftest issue-163-an-unreproducible-lock-entry-does-not-kill-a-fresh-sync
  "cl-repository#163: `cl-repo install cl-utilities` pulls its only tag, a
   commit sha, into cl-utilities/latest/, and the next sync locks it as
   (:version \"latest\" :index-digest \"\" :registry \"\"). On a machine
   without that directory the sync from the lock pulled the tag latest,
   which no registry has, and NOT-FOUND killed the job (http-protocol CI)."
  (with-fake-registry (dir)
    (sync dir)
    (let ((lock (merge-pathnames "cl-repo.lock" dir))
          (pulled '()))
      (write-lockfile (append (read-lockfile lock)
                              (list (make-instance 'lockfile-entry
                                                   :system "cl-repo-lk-u" :version "latest"
                                                   :index-digest "" :registry "")))
                      lock)
      (with-stubs ((cl-repository-client/installer:install-system
                    (lambda (url repository reference &key type)
                      (push (cons (repository-name repository) reference) pulled)
                      (if (string= reference "latest")
                          (error 'cl-oci-client/conditions:not-found-error
                                 :url (format nil "~a/v2/~a/manifests/latest" url repository))
                          (fake-install url repository reference :type type)))))
        (let ((err (handler-case (progn (sync dir) nil)
                     (cl-oci-client/conditions:not-found-error (e) e))))
          (ok (null err) (format nil "the sync does not die with ~a" err))
          (ok (not (member '("cl-repo-lk-u" . "latest") pulled :test #'equal))
              "the tag latest is not pulled"))))))

(deftest issue-165-a-missing-minimum-is-not-reported-as-a-missing-system
  "cl-repository#165: the project needs cl-repo-lk-b >= 3.0 and the registry
   has 1.0 and 2.0. The sync fails, as it should, but it said the system is
   not in the registry at all (cl-stack-code#52: agent-tools 0.4.1 required,
   0.4.0 published)."
  (with-fake-registry (dir)
    (with-open-file (o (merge-pathnames (format nil "~a.asd" *project*) dir)
                       :direction :output :if-exists :supersede)
      (format o "(defsystem ~s :depends-on ((:version \"cl-repo-lk-b\" \"3.0\")))~%" *project*))
    (let ((message (handler-case (progn (sync dir) nil)
                     (error (e) (princ-to-string e)))))
      (ok message "the sync fails")
      (ok (and message (not (search "not in the registry" message)))
          (format nil "not \"not in the registry\": ~a" message))
      (ok (and message (search "3.0" message) (search "2.0" message))
          "it names the minimum and the newest version the registry has"))))

(deftest issue-167-sync-resolves-to-the-newest-published-version
  "cl-repository#167: lk-b 1.0 is already installed (another project, a
   `cl-repo install`), the registry has 1.0 and 2.0, there is no lock. The
   sync kept 1.0, so two machines resolve one .asd differently. README:
   resolution starts from the newest acceptable version of each package."
  (with-fake-registry (dir)
    (fake-install "https://fake.test" "ns/cl-repo-lk-b" "1.0")
    (sync dir)
    (ok (equal '("cl-repo-lk-b" "2.0" "sha256:cl-repo-lk-b-2.0" "https://fake.test")
               (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))
        (format nil "the lock has the newest published lk-b: ~s"
                (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=)))
    (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))
        "and a fresh image loads it")))

(deftest issue-167-a-client-tree-package-resolves-to-the-newest-published-version
  "cl-repository#167, a copy in the client's tree: the project needs lk-b,
   and lk-b 1.0 sits in CL_REPOSITORY_DEST (~/.cl-repository-client, where
   the client keeps its own alexandria, http-protocol 0.4.2,
   http-backend-async 0.2.27, ...). The registry has 1.0 and 2.0, there is
   no lock. The sync installs and locks nothing of lk-b, and the fresh image
   loads the client's 1.0. End to end with client 0.27.34 (PR 174) in a
   fresh HOME, `(defsystem \"px167\" :depends-on (\"http-protocol\"))`:
   `cl-repo sync` wrote cl-repo.lock (0 packages), and `cl-repo ros` loaded
   http-protocol 0.4.2 from ~/.cl-repository-client/http-protocol-0.4.2/
   while GHCR publishes 0.4.3."
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-b"))
    (let* ((dest (merge-pathnames "client-dest/" (uiop:pathname-parent-directory-pathname dir)))
           (lk-b (merge-pathnames "cl-repo-lk-b-1.0/" dest))
           (old-dest (uiop:getenv "CL_REPOSITORY_DEST")))
      (ensure-directories-exist lk-b)
      (with-open-file (o (merge-pathnames "cl-repo-lk-b.asd" lk-b)
                         :direction :output :if-exists :supersede)
        (format o "(defsystem \"cl-repo-lk-b\" :version \"1.0\")~%"))
      (setf (process-protocol:environment-variable "CL_REPOSITORY_DEST") (namestring dest))
      (unwind-protect
          (progn
            (sync dir)
            (ok (equal '("cl-repo-lk-b" "2.0" "sha256:cl-repo-lk-b-2.0" "https://fake.test")
                       (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))
                (format nil "the lock has the newest published lk-b (lock: ~s)" (lock-of dir)))
            (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))
                (format nil "and a fresh image loads it, not ~a"
                        (asdf/source-registry:sysdef-source-registry-search "cl-repo-lk-b"))))
        (setf (process-protocol:environment-variable "CL_REPOSITORY_DEST") (or old-dest ""))))))

(deftest issue-167-a-client-tree-package-at-the-newest-version-is-not-installed-again
  "cl-repository#167, the other side: the client's tree has lk-b 2.0, the
   newest the registry publishes. The sync uses that copy and installs
   nothing of lk-b (locking such copies is #172)."
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-b"))
    (let* ((dest (merge-pathnames "client-dest/" (uiop:pathname-parent-directory-pathname dir)))
           (lk-b (merge-pathnames "cl-repo-lk-b-2.0/" dest))
           (old-dest (uiop:getenv "CL_REPOSITORY_DEST")))
      (ensure-directories-exist lk-b)
      (with-open-file (o (merge-pathnames "cl-repo-lk-b.asd" lk-b)
                         :direction :output :if-exists :supersede)
        (format o "(defsystem \"cl-repo-lk-b\" :version \"2.0\")~%"))
      (setf (process-protocol:environment-variable "CL_REPOSITORY_DEST") (namestring dest))
      (unwind-protect
          (let ((calls (sync dir)))
            (ok (null (assoc "cl-repo-lk-b" (calls-installs calls) :test #'string=))
                (format nil "lk-b is not installed: ~s" (calls-installs calls)))
            (ok (uiop:pathname-equal
                 (merge-pathnames "cl-repo-lk-b.asd" (uiop:truename* lk-b))
                 (uiop:truename* (asdf/source-registry:sysdef-source-registry-search
                                  "cl-repo-lk-b")))
                "the project registry still finds the client's copy"))
        (setf (process-protocol:environment-variable "CL_REPOSITORY_DEST") (or old-dest ""))))))

(deftest issue-169-a-sync-for-a-fresh-image-does-not-say-it-runs-the-client-copy
  "cl-repository#169: the client image runs lk-b 1.0, the project needs
   lk-b >= 2.0 and its lock has 2.0. `cl-repo ros`, `run` and `test` sync in
   the client image, then start a fresh image, which loads the locked 2.0
   (first check). The sync from the lock still warned
   LOADED-SYSTEM-SHADOWS-NEWER: \"this image will not load 2.0. Code that
   needs 2.0 runs against the older copy\", the opposite of what then
   happens (second check)."
  (with-fake-registry (dir)
    (with-open-file (o (merge-pathnames (format nil "~a.asd" *project*) dir)
                       :direction :output :if-exists :supersede)
      (format o "(defsystem ~s :depends-on (\"cl-repo-lk-a\" (:version \"cl-repo-lk-b\" \"2.0\")))~%"
              *project*))
    (sync dir)
    (let* ((client (merge-pathnames "client/" (uiop:pathname-parent-directory-pathname dir)))
           (project-registry asdf:*source-registry-parameter*)
           (warnings '())
           (asdf/session:*asdf-session* nil))
      ;; the client's own copy of lk-b, 1.0, loaded in this image from its tree
      (ensure-directories-exist client)
      (with-open-file (o (merge-pathnames "cl-repo-lk-b.asd" client)
                         :direction :output :if-exists :supersede)
        (format o "(defsystem \"cl-repo-lk-b\" :version \"1.0\")~%"))
      (asdf:clear-system "cl-repo-lk-b")
      (asdf:initialize-source-registry
       `(:source-registry (:directory ,(namestring client)) :ignore-inherited-configuration))
      (asdf:load-system "cl-repo-lk-b")
      (asdf:initialize-source-registry project-registry)
      (ok (equal "1.0" (asdf:component-version (asdf:registered-system "cl-repo-lk-b")))
          "this image runs the client's lk-b 1.0")
      (let ((cl-oci-client/pin::*pinned* nil)
            (cl-oci-client/pin::*checked* nil))
        (handler-bind ((cl-oci-client/pin:loaded-system-shadows-newer
                         (lambda (w) (push w warnings) (muffle-warning w))))
          (asdf:clear-system *project*)
          (asdf:clear-system "cl-repo-lk-a")
          (cmd-sync :directory dir)))
      (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))
          "the image cl-repo ros / run / test starts loads the locked 2.0")
      (ok (null warnings)
          (format nil "the sync does not warn that the project runs the client's 1.0: ~{~a~^; ~}"
                  warnings)))))

(deftest issue-170-a-qlfile-only-project-gets-the-closure-of-its-entries
  "cl-repository#170: a directory with only a qlfile (`ql cl-repo-lk-a`) is a
   project. The sync installed and locked lk-a alone, not lk-b it depends
   on, and `cl-repo run` then failed with Component not found
   (python-to-cl CI, `ql cl-blog`). A qlfile entry is installed by
   CMD-INSTALL, which records no digest, so the lock asks the registry for
   it with a HEAD: the fake registry answers that one."
  (with-fake-registry (dir)
    (delete-file (merge-pathnames (format nil "~a.asd" *project*) dir))
    (with-open-file (o (merge-pathnames "qlfile" dir) :direction :output :if-exists :supersede)
      (write-line "ql cl-repo-lk-a" o))
    (with-stubs ((cl-oci-client/pull:head-manifest
                  (lambda (registry repository reference)
                    (declare (ignore registry))
                    (let ((headers (make-hash-table :test 'equal)))
                      (setf (gethash "docker-content-digest" headers)
                            (fake-digest (repository-name repository) reference))
                      (values 200 headers)))))
      (let ((calls (sync dir)))
        (ok (assoc "cl-repo-lk-b" (calls-installs calls) :test #'string=)
            (format nil "lk-b is installed (installs: ~s)" (calls-installs calls)))
        (ok (equal '("cl-repo-lk-a" "cl-repo-lk-b") (mapcar #'first (lock-of dir)))
            (format nil "and locked beside lk-a (lock: ~s)" (lock-of dir)))))))

;;; Edge cases of the fixes for #163, #165, #167 and #170

(defun lock-entry-for (system version digest registry)
  (make-instance 'lockfile-entry :system system :version version
                                 :index-digest digest :registry registry))

(defun add-lock-entry (dir entry)
  (let ((lock (merge-pathnames "cl-repo.lock" dir)))
    (write-lockfile (append (read-lockfile lock) (list entry)) lock)))

(defun write-asd (dir depends-on)
  (with-open-file (o (merge-pathnames (format nil "~a.asd" *project*) dir)
                     :direction :output :if-exists :supersede)
    (format o "(defsystem ~s :depends-on ~s)~%" *project* depends-on)))

(defun write-text (path text)
  (with-open-file (o path :direction :output :if-exists :supersede)
    (write-string text o)))

(defun preinstall (name version)
  "Install NAME VERSION as an earlier sync or `cl-repo install` would have,
   its digest recorded."
  (fake-install "https://fake.test" (format nil "ns/~a" name) version))

(defun not-found-for-latest (registry repository reference)
  "PULL-MANIFEST-RAW of a registry that has no tag latest."
  (if (string= reference "latest")
      (error 'cl-oci-client/conditions:not-found-error
             :url (format nil "https://fake.test/v2/~a/manifests/latest" repository))
      (fake-manifest registry repository reference)))

(deftest a-locked-latest-with-a-digest-is-pulled-by-its-digest
  "cl-repository#163: a package with no :version installs as \"latest\" from
   another tag (cl-utilities: its one tag is a commit). Once the install
   recorded its digest the lock entry has one, and a fresh machine, which has
   no tag latest to pull, pulls the digest. Nothing is resolved."
  (with-fake-registry (dir)
    (sync dir)
    (add-lock-entry dir (lock-entry-for "cl-repo-lk-u" "latest"
                                        (fake-digest "cl-repo-lk-u" "latest") "https://fake.test"))
    (let ((pulled '()))
      (with-stubs ((cl-oci-client/pull:pull-manifest-raw #'not-found-for-latest)
                   (cl-repository-client/installer:install-system
                    (lambda (url repository reference &key type)
                      (push reference pulled)
                      ;; installed under the config's version, as the installer does
                      (fake-install url repository
                                    (if (search "sha256:" reference) "latest" reference)
                                    :type type))))
        (let ((calls (sync dir)))
          (ok (quiet-p calls) "the lock is current: nothing resolved")
          (ok (equal (list (fake-digest "cl-repo-lk-u" "latest")) pulled)
              (format nil "pulled by its digest: ~s" pulled))
          (ok (uiop:directory-exists-p (system-install-path "cl-repo-lk-u" "latest"))))))))

(deftest an-installed-entry-without-a-source-keeps-the-lock-current
  "cl-repository#163: the machine that has cl-utilities/latest/ installed
   needs nothing from a registry, so the entry without registry or digest is
   no reason to resolve there."
  (with-fake-registry (dir)
    (sync dir)
    (fake-install "https://fake.test" "ns/cl-repo-lk-u" "latest")
    (add-lock-entry dir (lock-entry-for "cl-repo-lk-u" "latest" "" ""))
    (let ((calls (sync dir)))
      (ok (quiet-p calls) "nothing resolved, listed or requested")
      (ok (null (calls-installs calls)) "nothing installed"))))

(deftest locked-fails-on-an-entry-it-cannot-install
  "cl-repository#163: under --locked an entry with no registry or digest that
   is not installed makes the lock not current, and says which; it is not
   pulled as a tag."
  (with-fake-registry (dir)
    (sync dir)
    (add-lock-entry dir (lock-entry-for "cl-repo-lk-u" "latest" "" ""))
    (let ((e (handler-case (progn (sync dir :locked t) nil)
               (lockfile-not-current (e) e))))
      (ok e "LOCKFILE-NOT-CURRENT")
      (ok (and e (search "no registry or digest for cl-repo-lk-u latest" (princ-to-string e)))
          (format nil "says why: ~a" e))
      (ok (quiet-p *calls*) "nothing resolved or pulled"))))

(deftest a-missing-minimum-installs-nothing-of-an-older-version
  "cl-repository#165: the project needs lk-a >= 2.0 and only lk-a 1.0, which
   needs lk-b, is published. The sync installed lk-b, a dependency of the
   version it then rejected, before it failed. It signals
   UNSATISFIED-DEPENDENCIES and installs nothing."
  (with-fake-registry (dir)
    (write-asd dir '((:version "cl-repo-lk-a" "2.0")))
    (let ((e (handler-case (progn (sync dir) nil)
               (cl-repository-client/quickload:unsatisfied-dependencies (e) e))))
      (ok e "UNSATISFIED-DEPENDENCIES")
      (ok (and e (equal '(("cl-repo-lk-a" . "2.0"))
                        (cl-repository-client/quickload:unsatisfied-dependencies-systems e)))
          "names the system and its minimum")
      (ok (and e (search "cl-repo-lk-a 2.0 or later is required; the registry has 1.0"
                         (princ-to-string e)))
          (format nil "~a" e))
      (ok (null (calls-installs *calls*))
          (format nil "nothing installed: ~s" (calls-installs *calls*)))))
  (testing "a system with no published version at all is not in the registry"
    (with-fake-registry (dir)
      (write-asd dir '((:version "cl-repo-lk-zz" "1.0")))
      (let ((message (handler-case (progn (sync dir) nil)
                       (error (e) (princ-to-string e)))))
        (ok (and message (search "system cl-repo-lk-zz is not in the registry" message))
            (format nil "~a" message))))))

(deftest a-locked-older-version-stays-when-the-lock-is-stale
  "cl-repository#167: the newest published version is for packages the lock
   does not hold. A lock that holds lk-b 1.0 and goes stale (the .asd
   changed) resolves again, and lk-b stays at 1.0."
  (with-fake-registry (dir)
    (sync dir)
    (write-lockfile (mapcar (lambda (e)
                              (if (string= (lockfile-entry-system e) "cl-repo-lk-b")
                                  (lock-entry-for "cl-repo-lk-b" "1.0"
                                                  (fake-digest "cl-repo-lk-b" "1.0")
                                                  "https://fake.test")
                                  e))
                            (read-lockfile (merge-pathnames "cl-repo.lock" dir)))
                    (merge-pathnames "cl-repo.lock" dir))
    (sync dir)
    (change-project dir)
    (let ((calls (sync dir)))
      (ok (resolved-p calls) "resolved")
      (ok (equal '("cl-repo-lk-b" "1.0" "sha256:cl-repo-lk-b-1.0" "https://fake.test")
                 (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))
          (format nil "lk-b stays locked at 1.0: ~s" (assoc "cl-repo-lk-b" (lock-of dir)
                                                           :test #'string=))))))

(deftest issue-428-two-projects-keep-both-locked-versions
  "A second project can sync a newer version in the same store while
   the first project is still reading its older install."
  (with-fake-registry (first)
    (let ((second (merge-pathnames "second/" (uiop:pathname-parent-directory-pathname first)))
          (name "cl-repo-lk-b"))
      (ensure-directories-exist second)
      (flet ((pin (dir version)
               (write-asd dir (list name))
               (write-lockfile (list (lock-entry-for name version (fake-digest name version)
                                                     "https://fake.test"))
                               (merge-pathnames "cl-repo.lock" dir)))
             (present (version)
               (probe-file (merge-pathnames "cl-repo-lk-b.asd" (system-install-path name version)))))
        (pin first "1.0")
        (pin second "2.0")
        (sync first)
        (ok (present "1.0"))
        (sync second)
        (ok (present "1.0") "The earlier project still has its files before any re-sync")
        (ok (present "2.0"))
        (dolist (dir (list first second))
          (ok (null (calls-installs (sync dir :locked t))) "Neither lock needs a reinstall")
          (ok (equal (if (eq dir first) "1.0" "2.0")
                     (cdr (assoc name (closure-packages (list name)) :test #'equal)))))))))

(deftest issue-400-first-sync-loads-only-the-required-extension
  (with-fake-registry (dir)
    (let* ((name "cl-repo-lk-b")
           (old (merge-pathnames "cl-repo-lk-b.asd" (system-install-path name "1.0")))
           (marker (merge-pathnames "old-extension-loaded" dir))
           (asd (merge-pathnames (format nil "~a.asd" *project*) dir)))
      (preinstall name "1.0")
      (with-open-file (out old :direction :output :if-exists :supersede)
        (format out "(defsystem ~s :version \"1.0\" :perform (asdf:load-op (o c) (with-open-file (s ~s :direction :output :if-exists :supersede))))~%" name (namestring marker)))
      (with-open-file (out asd :direction :output :if-exists :supersede)
        (format out "(defsystem ~s :defsystem-depends-on (~s) :depends-on ((:version ~s \"2.0\")))~%"
                *project* name name))
      (let ((failure (handler-case (progn (sync dir) nil) (error (e) (princ-to-string e)))))
        (ng (probe-file marker) "The preliminary closure scan never loads the old extension")
        (ng failure (or failure "First sync succeeds"))
        (unless failure
          (ok (equal "2.0" (second (assoc name (lock-of dir) :test #'equal)))))))))

(deftest an-unreachable-registry-keeps-the-installed-version
  "cl-repository#167: when no registry can be asked for lk-b's versions, the
   installed 1.0 stays, as before, and the sync succeeds."
  (with-fake-registry (dir)
    (dolist (name *fake-systems*)
      (preinstall name "1.0"))
    (let ((cl-repository-client/constraint-builder::*version-lister*
            (lambda (name registries)
              (declare (ignore registries))
              (error 'cl-repository-client/constraint-builder:system-lookup-error
                     :name name :failures nil))))
      (sync dir))
    (ok (equal "1.0" (second (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=)))
        (format nil "lk-b 1.0 kept: ~s" (lock-of dir)))))

(deftest a-qlfile-entry-beside-an-asd-gets-its-closure
  "cl-repository#170: the project's .asd needs lk-c, and its qlfile adds lk-a,
   which needs lk-b. lk-b is installed and locked too, and the next sync
   installs from that lock."
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-c"))
    (with-open-file (o (merge-pathnames "qlfile" dir) :direction :output :if-exists :supersede)
      (write-line "ql cl-repo-lk-a" o))
    (let ((calls (sync dir)))
      (ok (assoc "cl-repo-lk-b" (calls-installs calls) :test #'string=)
          (format nil "lk-b is installed (installs: ~s)" (calls-installs calls)))
      (ok (equal '("cl-repo-lk-a" "cl-repo-lk-b" "cl-repo-lk-c") (mapcar #'first (lock-of dir)))
          (format nil "and locked (lock: ~s)" (lock-of dir))))
    (ok (quiet-p (sync dir)) "the next sync installs from the lock")))

;;; #222: a stale lock mixes package lines

(defparameter *lines-spec-1*
  '(("cl-repo-ml-pg" ("1.0" "cl-repo-ml-proto"))
    ("cl-repo-ml-proto" ("1.0"))))

(defparameter *lines-spec-2*
  '(("cl-repo-ml-pg" ("1.0" "cl-repo-ml-proto") ("2.0" (:version "cl-repo-ml-proto" "2.0")))
    ("cl-repo-ml-proto" ("1.0") ("2.0"))
    ("cl-repo-ml-duck" ("1.0" (:version "cl-repo-ml-proto" "2.0")))))

(defmacro with-line-registry ((dir) &body body)
  "The fake registry with *LINES-SPEC-1*: the project needs cl-repo-ml-pg,
   whose image 1.0 carries cl-repo-ml-proto.asd 1.0 (sql-backend-postgres
   0.1.0 and sql-protocol). The project is not synced yet."
  `(let ((*spec* *lines-spec-1*)
         (*fake-systems* '("cl-repo-ml-pg" "cl-repo-ml-proto" "cl-repo-ml-duck"))
         (*bundles* '((("cl-repo-ml-pg" "1.0") ("cl-repo-ml-proto" "1.0")))))
     (with-fake-registry (,dir)
       ;; a mixed closure asks the registry which image each carrier's tag
       ;; names (#283): the one installed
       (with-stubs ((cl-oci-client/pull:head-manifest #'fake-head))
         (write-asd ,dir '("cl-repo-ml-pg"))
         ,@body))))

(defun lock-versions (dir)
  (mapcar (lambda (entry) (cons (first entry) (second entry))) (lock-of dir)))

(deftest issue-222-a-stale-lock-does-not-keep-an-old-multi-system-line
  "cl-repository#222 (sql-orm): the lock pinned sql-backend-postgres 0.1.0,
   whose image carries sql-protocol.asd 0.1.0. The project then added
   sql-backend-duckdb, which needs sql-protocol 0.2.0. The sync installed
   sql-protocol 0.2.0 and kept the locked backend 0.1.0: two package lines in
   one image, and on Windows the bundled sql-backend-sqlite3 0.1.0 loaded
   without its driver. The carrier is resolved again now."
  (with-line-registry (dir)
    (sync dir)
    (ok (equal "1.0" (cdr (assoc "cl-repo-ml-pg" (lock-versions dir) :test #'string=)))
        (format nil "precondition, the old lock: ~s" (lock-versions dir)))
    (setf *spec* *lines-spec-2*)
    (write-asd dir '("cl-repo-ml-pg" "cl-repo-ml-duck"))
    (sync dir)
    (ok (equal '(("cl-repo-ml-duck" . "1.0") ("cl-repo-ml-pg" . "2.0") ("cl-repo-ml-proto" . "2.0"))
               (lock-versions dir))
        (format nil "one line per package: ~s" (lock-versions dir)))
    (ok (null (closure-line-conflicts '("cl-repo-ml-pg" "cl-repo-ml-proto" "cl-repo-ml-duck")))
        "what a fresh image loads mixes nothing")))

(deftest issue-222-a-current-lock-that-mixes-lines-is-not-current
  "The lock the macOS job of sql-orm wrote: the old carrier at 1.0 next to
   the own package of what it carries at 2.0. No .asd is newer and every
   package is locked, but the set is mixed: --locked refuses it, a sync
   resolves the carrier again."
  (with-line-registry (dir)
    (sync dir)
    (setf *spec* *lines-spec-2*)
    (write-asd dir '("cl-repo-ml-pg" "cl-repo-ml-duck"))
    (sync dir)
    (write-lockfile (list (make-instance 'lockfile-entry
                                         :system "cl-repo-ml-duck" :version "1.0"
                                         :index-digest "sha256:cl-repo-ml-duck-1.0"
                                         :registry "https://fake.test")
                          (make-instance 'lockfile-entry
                                         :system "cl-repo-ml-pg" :version "1.0"
                                         :index-digest "sha256:cl-repo-ml-pg-1.0"
                                         :registry "https://fake.test")
                          (make-instance 'lockfile-entry
                                         :system "cl-repo-ml-proto" :version "2.0"
                                         :index-digest "sha256:cl-repo-ml-proto-2.0"
                                         :registry "https://fake.test"))
                    (merge-pathnames "cl-repo.lock" dir))
    (ok (null (lockfile-stale-reason dir)) "precondition: the inputs did not change")
    (let ((e (handler-case (progn (sync dir :locked t) nil)
               (lockfile-not-current (e) e))))
      (ok e "--locked: not current")
      (ok (and e (search "mixes package lines" (princ-to-string e)))
          (format nil "and says why: ~a" e)))
    (sync dir)
    (ok (equal '(("cl-repo-ml-duck" . "1.0") ("cl-repo-ml-pg" . "2.0") ("cl-repo-ml-proto" . "2.0"))
               (lock-versions dir))
        (format nil "resolved to one line: ~s" (lock-versions dir)))))

;;; #222: a lock pinning a mutable tag (http2 locked fiasco latest)

(deftest issue-222-a-moved-latest-tag-installs-the-locked-digest
  (let* ((body (babel:string-to-octets "{\"schemaVersion\":2}"))
         (locked (cl-oci/digest:format-digest (cl-oci/digest:compute-digest body)))
         (served t)
         (entry (make-instance 'lockfile-entry :system "cl-repo-ml-fiasco" :version "latest"
                                               :index-digest locked :registry "https://fake.test")))
    (with-stubs ((cl-repository-client/commands:verify-lockfile-entry-digest
                  (lambda (entry registry repository version)
                    (declare (ignore registry repository))
                    (error 'lockfile-digest-mismatch
                           :system (lockfile-entry-system entry) :version version
                           :expected (lockfile-entry-index-digest entry)
                           :actual "sha256:republished")))
                 (cl-oci-client/pull:pull-manifest-raw
                  (lambda (registry repository reference)
                    (declare (ignore registry repository))
                    (if (and served (string= reference locked))
                        (values body 200 (make-hash-table :test 'equal))
                        (error 'cl-oci-client/conditions:not-found-error :status 404)))))
      (ok (equal locked (cl-repository-client/sync-lock::entry-reference
                         entry nil "ns/cl-repo-ml-fiasco" "latest"))
          "latest moved, the registry still serves the locked digest: that is pulled")
      (setf served nil)
      (ok (signals (cl-repository-client/sync-lock::entry-reference
                    entry nil "ns/cl-repo-ml-fiasco" "latest")
                   'lockfile-tag-moved)
          "the locked digest is gone: LOCKFILE-TAG-MOVED")
      (setf served t)
      (ok (equal locked (cl-repository-client/sync-lock::entry-reference
                         (make-instance 'lockfile-entry :system "cl-repo-ml-fiasco" :version "1.0"
                                                        :index-digest locked :registry "https://fake.test")
                         nil "ns/cl-repo-ml-fiasco" "1.0"))
          "a release tag published again: the locked digest is pulled (#324)"))))

(deftest issue-222-a-lock-whose-latest-tag-moved-away-is-resolved-again
  (with-fake-registry (dir)
    (sync dir)
    (with-stubs ((cl-repository-client/sync-lock:install-lockfile-entries
                  (lambda (entries)
                    (declare (ignore entries))
                    (error 'lockfile-tag-moved :system "cl-repo-lk-c" :version "latest"
                                               :expected "sha256:old" :actual "sha256:new"))))
      (let ((e (handler-case (progn (sync dir :locked t) nil)
                 (lockfile-not-current (e) e))))
        (ok e "--locked: the lock is not current")
        (ok (and e (search "published again" (princ-to-string e))) (format nil "~a" e)))
      (ok (resolved-p (sync dir)) "a sync resolves instead of failing")
      (ok (equal *closure-lock* (lock-of dir)) "and rewrites the lock"))))

;;; #368: two locks pin one version at two digests (a stale one from before
;;; the tag was published again, a fresh one). Each sync swapped the shared
;;; install tree to its own digest, back and forth.

(defparameter *stale-b-body* (babel:string-to-octets "{\"stale\":\"cl-repo-lk-b\"}"))

(defun stale-b-digest ()
  (cl-oci/digest:format-digest (cl-oci/digest:compute-digest *stale-b-body*)))

(defun call-with-republished-b (dir thunk)
  "DIR's lock pins cl-repo-lk-b 2.0 at a stale digest the registry still
   serves; the tag now names sha256:new-b, and the install tree holds that
   image, as another project's sync left it."
  (sync dir)
  (let ((lock (merge-pathnames "cl-repo.lock" dir)))
    (write-lockfile (mapcar (lambda (e)
                              (if (string= (lockfile-entry-system e) "cl-repo-lk-b")
                                  (lock-entry-for "cl-repo-lk-b" "2.0" (stale-b-digest)
                                                  "https://fake.test")
                                  e))
                            (read-lockfile lock))
                    lock
                    (read-lockfile-inputs lock)))
  (cl-repository-client/installer::record-installed-index-digest
   (system-install-path "cl-repo-lk-b" "2.0") "sha256:new-b")
  (with-stubs ((cl-oci-client/pull:pull-manifest-raw
                (lambda (registry repository reference)
                  (cond ((string= reference (stale-b-digest))
                         (values *stale-b-body* 200 (make-hash-table :test 'equal)))
                        ((and (string= (repository-name repository) "cl-repo-lk-b")
                              (string= reference "2.0"))
                         (let ((headers (make-hash-table :test 'equal)))
                           (setf (gethash "docker-content-digest" headers) "sha256:new-b")
                           (values (babel:string-to-octets "{}") 200 headers)))
                        (t (fake-manifest registry repository reference))))))
    (with-stubs ((cl-oci-client/registry:registry-request-batch
                  ;; HEADs of the tags: the republished lk-b 2.0 names new-b
                  (lambda (requests &rest keys)
                    (declare (ignore keys))
                    (loop for (nil nil path) in requests
                          for parts = (uiop:split-string path :separator "/")
                          for name = (nth 3 parts)
                          for tag = (car (last parts))
                          collect (let ((headers (make-hash-table :test 'equal)))
                                    (setf (gethash "docker-content-digest" headers)
                                          (if (and (string= name "cl-repo-lk-b") (string= tag "2.0"))
                                              "sha256:new-b"
                                              (fake-digest name tag)))
                                    (list nil 200 headers))))))
      (funcall thunk))))

(defun b-installs (calls)
  (remove "cl-repo-lk-b" (calls-installs calls) :key #'car :test-not #'string=))

(deftest issue-368-a-stale-pin-does-not-swap-back-the-tree-the-tag-names
  (with-fake-registry (dir)
    (call-with-republished-b
     dir
     (lambda ()
       (let ((calls (sync dir)))
         (ok (null (b-installs calls))
             (format nil "the tree that holds the tag's image stays: ~s" (b-installs calls)))
         (ok (equal "sha256:new-b"
                    (lockfile-entry-index-digest
                     (find "cl-repo-lk-b" (read-lockfile (merge-pathnames "cl-repo.lock" dir))
                           :key #'lockfile-entry-system :test #'string=)))
             "the lock is resolved again and pins the tag's image")
         (ok (equal "sha256:new-b" (cl-repository-client/installer::installed-index-digest
                                    (system-install-path "cl-repo-lk-b" "2.0")))
             "the install tree still records the tag's image"))))))

(deftest issue-368-locked-reports-a-stale-pin-instead-of-swapping
  (with-fake-registry (dir)
    (call-with-republished-b
     dir
     (lambda ()
       (let ((e (handler-case (progn (sync dir :locked t) nil)
                  (lockfile-not-current (e) e))))
         (ok e "--locked: the lock is not current")
         (ok (and e (search "published again" (princ-to-string e))) (format nil "~a" e))
         (ok (null (b-installs *calls*)) "nothing pulled")
         (ok (signals (cl-repository-client/sync-lock::entry-reference
                       (lock-entry-for "cl-repo-lk-b" "2.0" (stale-b-digest) "https://fake.test")
                       nil "ns/cl-repo-lk-b" "2.0")
                      'lockfile-tag-superseded)
             "LOCKFILE-TAG-SUPERSEDED"))))))

(deftest issue-368-a-directory-without-a-project-touches-no-lock
  (with-fake-registry (dir)
    (sync dir)
    (let ((bare (merge-pathnames "bare/" dir)))
      (ensure-directories-exist bare)
      (uiop:copy-file (merge-pathnames "cl-repo.lock" dir) (merge-pathnames "cl-repo.lock" bare))
      (uiop:delete-directory-tree (merge-pathnames "systems/" (uiop:pathname-parent-directory-pathname dir))
                                  :validate t)
      (setf *calls* (make-calls))
      (let ((e (handler-case (progn (cmd-sync :directory bare) nil)
                 (not-a-project (e) e))))
        (ok e "NOT-A-PROJECT")
        (ok (and e (search "no .asd and no qlfile" (princ-to-string e))) (format nil "~a" e))
        (ok (null (calls-installs *calls*)) "nothing installed from the lock")))))

(deftest issue-216-a-latest-install-is-locked-at-the-anchors-release
  "cl-repository#216: cl+ssl has no :version and is published at commit
   tags, with a system-name anchor at latest. An older client installed it
   as cl+ssl/latest/; with no digest on record, the sync locked it with the
   anchor's digest, and a locked install failed on the anchor. The digest is
   the one of the release the anchor names now. The install stays where it
   is: 0.27.49 resolved it again at the newest commit as a minimum, which a
   copy without a :version, already loaded in the client, never met, and
   the sync failed."
  (let ((*spec* '(("cl-repo-lk-a" ("1.0" "cl-repo-lk-b"))
                  ("cl-repo-lk-b" ("c0ffee1"))
                  ("cl-repo-lk-c" ("1.0"))))
        (heads '()))
    (with-fake-registry (dir)
      ;; an earlier client's install, its digest not on record
      (fake-install "https://fake.test" "ns/cl-repo-lk-b" "latest" :record nil)
      (with-stubs ((cl-repository-client/quickload::find-via-anchor
                    (lambda (registry repository)
                      (declare (ignore registry))
                      (and (string= (repository-name repository) "cl-repo-lk-b")
                           (values repository "c0ffee1"))))
                   (cl-oci-client/pull:head-manifest
                    (lambda (registry repository reference)
                      (declare (ignore registry))
                      (push (cons (repository-name repository) reference) heads)
                      (let ((headers (make-hash-table :test 'equal)))
                        (setf (gethash "docker-content-digest" headers)
                              (fake-digest (repository-name repository) reference))
                        (values 200 headers))))
                   ;; the config store kept what latest named when it was read: the anchor
                   ;; (0.27.50 still locked cl+ssl with it)
                   (cl-repository-client/config-store:stored-entry
                    (lambda (registry-url repository tag)
                      (declare (ignore registry-url))
                      (and (string= (repository-name repository) "cl-repo-lk-b")
                           (string= tag "latest")
                           (list :digest "sha256:the-anchor" :config "{}")))))
        (sync dir))
      (let ((entry (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=)))
        (ok (equal '("cl-repo-lk-b" "latest" "sha256:cl-repo-lk-b-c0ffee1" "https://fake.test")
                   entry)
            (format nil "the anchor's release digest, not the anchor's: ~s" entry)))
      (ok (member '("cl-repo-lk-b" . "c0ffee1") heads :test #'equal)
          "the release the anchor names is asked for")
      (ok (not (member '("cl-repo-lk-b" . "latest") heads :test #'equal))
          "the anchor's own digest is not")
      (ok (null (assoc "cl-repo-lk-b" (calls-installs *calls*) :test #'string=))
          "the latest install is not resolved again"))))

(defun %stub-tags-and-heads (tags)
  "Stubs for REMOTE-DIGEST: one fake registry with TAGS, no anchor, and a
   HEAD that answers for every tag in TAGS with sha256:<tag>."
  (list (cons 'cl-repository-client/sync-lock::package-registries
              (lambda (p) (declare (ignore p)) '(("https://fake.test" :namespace "ns"))))
        (cons 'cl-repository-client/registry-auth:pull-registry (lambda (u) u))
        (cons 'cl-repository-client/quickload::find-via-anchor
              (lambda (r repo) (declare (ignore r repo)) nil))
        (cons 'cl-repository-client/constraint-builder:list-tags/retry
              (lambda (r repo &rest k) (declare (ignore r repo k)) tags))
        (cons 'cl-oci-client/pull:head-manifest
              (lambda (r repo ref) (declare (ignore r repo))
                (if (member ref tags :test #'string=)
                    (let ((h (make-hash-table :test 'equal)))
                      (setf (gethash "docker-content-digest" h) (format nil "sha256:~a" ref))
                      (values 200 h))
                    (values 404 nil))))))

(defun %call-with-stubbed (stubs fn)
  (let ((saved (mapcar (lambda (s) (cons (car s) (fdefinition (car s)))) stubs)))
    (unwind-protect
         (progn (dolist (s stubs) (setf (fdefinition (car s)) (cdr s)))
                (funcall fn))
      (dolist (s saved) (setf (fdefinition (car s)) (cdr s))))))

(deftest issue-236-latest-without-tag-or-anchor-locks-the-only-tag
  "An old client installed cl-utilities as latest. The registry has neither a
   latest tag nor an anchor, only one commit tag: the lock gets its digest,
   which a fresh machine pulls (ENTRY-REFERENCE falls back to the digest)."
  (%call-with-stubbed
   (%stub-tags-and-heads '("dce2d2f"))
   (lambda ()
     (multiple-value-bind (digest url)
         (cl-repository-client/sync-lock::remote-digest "cl-utilities" "latest")
       (ok (equal "sha256:dce2d2f" digest))
       (ok (equal "https://fake.test" url)))))
  (%call-with-stubbed
   (%stub-tags-and-heads '("dce2d2f" "0a1b2c3"))
   (lambda ()
     (ok (null (cl-repository-client/sync-lock::remote-digest "cl-utilities" "latest"))
         "several commit tags have no order: no digest"))))

;;; #283: a stale installed tree is repaired on sync. The registry is
;;; scripted at the HTTP request: the install that repairs the tree is the
;;; real one (manifest, config and layer pulled, extracted beside the old
;;; tree, swapped in). cffi 0.24.1, installed on 2026-11-22 by a client that
;;; recorded no digest, still held cffi-grovel.asd; the current image leaves
;;; it to the cffi-grovel package, and every sync failed with "mixes
;;; package lines" until the tree was deleted by hand.

(defparameter *real-install-system* (fdefinition 'cl-repository-client/installer:install-system))
(defparameter *real-pull-manifest-raw* (fdefinition 'cl-oci-client/pull:pull-manifest-raw))

(defun %crc32 (octets)
  (let ((crc #xffffffff))
    (loop for byte across octets
          do (setf crc (logxor crc byte))
             (dotimes (bit 8)
               (setf crc (if (logbitp 0 crc) (logxor #xedb88320 (ash crc -1)) (ash crc -1)))))
    (logxor crc #xffffffff)))

(defun %le (value width)
  (let ((out (make-array width :element-type '(unsigned-byte 8))))
    (dotimes (i width out) (setf (aref out i) (ldb (byte 8 (* 8 i)) value)))))

(defun %gzip (payload)
  "PAYLOAD as a gzip member of stored deflate blocks."
  (let ((blocks (loop for start from 0 below (max 1 (length payload)) by 65535
                      for end = (min (length payload) (+ start 65535))
                      collect (concatenate '(vector (unsigned-byte 8))
                                           (%le (if (= end (length payload)) 1 0) 1)
                                           (%le (- end start) 2)
                                           (%le (logxor #xffff (- end start)) 2)
                                           (subseq payload start end)))))
    (apply #'concatenate '(vector (unsigned-byte 8))
           #(31 139 8 0 0 0 0 0 0 255)
           (append blocks (list (%le (%crc32 payload) 4) (%le (length payload) 4))))))

(defun %tar (entries)
  "Tar octets of ENTRIES, (name . text)."
  (flexi-streams:with-output-to-sequence (out)
    (loop for (name . text) in entries
          for content = (babel:string-to-octets text :encoding :utf-8)
          for header = (make-array 512 :element-type '(unsigned-byte 8) :initial-element 0)
          do (replace header (babel:string-to-octets name :encoding :utf-8))
             (replace header (babel:string-to-octets (format nil "~11,'0o " (length content))
                                                     :encoding :ascii)
                      :start1 124)
             (progn
               (setf (aref header 156) (char-code #\0))
               (fill header 32 :start 148 :end 156)
               (replace header (babel:string-to-octets (format nil "~6,'0o" (reduce #'+ header))
                                                       :encoding :ascii)
                        :start1 148)
               (setf (aref header 154) 0))
             (write-sequence header out)
             (write-sequence content out)
             (write-sequence (make-array (mod (- 512 (mod (length content) 512)) 512)
                                         :element-type '(unsigned-byte 8) :initial-element 0)
                             out))
    (write-sequence (make-array 1024 :element-type '(unsigned-byte 8) :initial-element 0) out)))

(defun %sha (octets)
  (cl-oci/digest:format-digest (cl-oci/digest:compute-digest octets)))

(defun %json-octets (text) (babel:string-to-octets text :encoding :utf-8))

(defun scripted-image (name version files &key provides)
  "→ (values manifest-digest routes): the image NAME:VERSION in namespace ns,
   one layer holding FILES ((relative-name . text)) under NAME-VERSION/.
   ROUTES are ((path body content-type) ...)."
  (let* ((config (%json-octets
                  (cl-oci/serialization:to-json
                   (make-instance 'cl-system-config :system-name name :version version
                                                    :provides (or provides (list name))))))
         (layer (%gzip (%tar (loop for (file . text) in files
                                   collect (cons (format nil "~a-~a/~a" name version file) text)))))
         (manifest (%json-octets
                    (format nil "{\"schemaVersion\":2,~
                                 \"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",~
                                 \"config\":{\"mediaType\":\"application/vnd.common-lisp.system.config.v1+json\",~
                                 \"digest\":\"~a\",\"size\":~d},~
                                 \"layers\":[{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar+gzip\",~
                                 \"digest\":\"~a\",\"size\":~d}]}"
                            (%sha config) (length config) (%sha layer) (length layer))))
         (repo (format nil "ns/~a" name)))
    (values (%sha manifest)
            (list (list (format nil "/v2/~a/manifests/~a" repo version) manifest
                        "application/vnd.oci.image.manifest.v1+json")
                  (list (format nil "/v2/~a/blobs/~a" repo (%sha config)) config
                        "application/octet-stream")
                  (list (format nil "/v2/~a/blobs/~a" repo (%sha layer)) layer
                        "application/octet-stream")))))

(defun scripted-request (routes requests)
  "A REGISTRY-REQUEST over ROUTES (SCRIPTED-IMAGE); each request's (method
   path) is pushed to the cell REQUESTS."
  (lambda (registry method path &rest keys)
    (declare (ignore registry keys))
    (push (list method path) (car requests))
    (let ((route (assoc path routes :test #'string=)))
      (unless route
        (error 'cl-oci-client/conditions:not-found-error :status 404))
      (destructuring-bind (body content-type) (rest route)
        (let ((headers (make-hash-table :test 'equal)))
          (setf (gethash "content-type" headers) content-type
                (gethash "docker-content-digest" headers) (%sha body))
          (values (if (eq method :head) nil body) 200 headers))))))

(defun write-tree (name version files &key digest)
  "An installed tree systems/NAME/VERSION/ holding FILES, recording DIGEST."
  (let ((dir (system-install-path name version)))
    (loop for (file . text) in files
          do (let ((path (merge-pathnames file dir)))
               (ensure-directories-exist path)
               (with-open-file (o path :direction :output :if-exists :supersede)
                 (write-string text o))))
    (when digest
      (cl-repository-client/installer::record-installed-index-digest dir digest))
    dir))

(defparameter *repair-spec*
  '(("cl-repo-rp-car" ("1.0" "cl-repo-rp-sib"))
    ("cl-repo-rp-sib" ("1.0"))))

(defparameter *car-files*
  '(("cl-repo-rp-car.asd"
     . "(defsystem \"cl-repo-rp-car\" :version \"1.0\" :depends-on (\"cl-repo-rp-sib\"))")))

(defparameter *sib-files*
  '(("cl-repo-rp-sib.asd" . "(defsystem \"cl-repo-rp-sib\" :version \"1.0\")")))

(defmacro with-repair-registry ((dir routes requests) &body body)
  "The fake registry with *REPAIR-SPEC*, the project needing cl-repo-rp-car,
   and the real install over REGISTRY-REQUEST scripted with ROUTES (a place
   BODY may set). REQUESTS: a cell whose car lists the requests sent."
  `(let ((*spec* *repair-spec*)
         (*fake-systems* '("cl-repo-rp-car" "cl-repo-rp-sib"))
         (,requests (list nil))
         (,routes '()))
     (with-fake-registry (,dir)
       ;; a minimum the stale copy (no :version) does not meet: the sync
       ;; installs cl-repo-rp-sib, as ws-parity's did cffi-grovel
       (write-asd ,dir '("cl-repo-rp-car" (:version "cl-repo-rp-sib" "1.0")))
       (with-stubs ((cl-repository-client/installer:install-system *real-install-system*)
                    (cl-oci-client/pull:pull-manifest-raw *real-pull-manifest-raw*)
                    (cl-oci-client/registry:registry-request
                     (lambda (&rest args)
                       (apply (scripted-request ,routes ,requests) args))))
         ,@body))))

(defun stale-car-tree ()
  "systems/cl-repo-rp-car/1.0/ as an old client left it: no recorded digest,
   and cl-repo-rp-sib.asd 0.9, which the current image leaves to its own
   package (cffi 0.24.1 and cffi-grovel.asd, xml-protocol 0.1.0 and
   xml-backend-native.asd). The project needs cl-repo-rp-sib 1.0."
  (write-tree "cl-repo-rp-car" "1.0"
              (append *car-files*
                      '(("cl-repo-rp-sib.asd" . "(defsystem \"cl-repo-rp-sib\" :version \"0.9\")")))))

(deftest issue-283-sync-repairs-a-stale-tree
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (car-digest car-routes) (scripted-image "cl-repo-rp-car" "1.0" *car-files*)
      (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        (setf routes (append car-routes sib-routes))
        (let ((old (stale-car-tree))
)
          (ok (null (handler-case (progn (sync dir) nil)
                      (error (e) (princ-to-string e))))
              "sync succeeds")
          (ng (probe-file (merge-pathnames "cl-repo-rp-sib.asd" old))
              "the stale .asd is gone from the install directory")
          (ok (probe-file (merge-pathnames "cl-repo-rp-car.asd" old)))
          (ok (equal car-digest (cl-repository-client/installer:installed-index-digest old))
              "the tree records the digest the registry serves")
          (let ((aside (uiop:subdirectories
                        (merge-pathnames "cl-repo-rp-car/"
                                         (cl-repository-client/installer:replaced-root)))))
            (ok (= 1 (length aside)) "the old tree is kept aside")
            (ok (and aside (probe-file (merge-pathnames "cl-repo-rp-sib.asd" (first aside))))
                "with its files, for a process that loaded them"))
          (ok (member '(:get "/v2/ns/cl-repo-rp-car/manifests/1.0") (car requests) :test #'equal)
              "the image was pulled again")
          (ok (equal car-digest
                     (third (find "cl-repo-rp-car" (lock-of dir) :key #'first :test #'string=)))
              "and locked at its digest"))))))

(deftest issue-283-an-unreachable-registry-keeps-the-error
  (with-repair-registry (dir routes requests)
    (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
      (setf routes sib-routes)          ; the registry has no cl-repo-rp-car
      (let ((old (stale-car-tree))
)
        (let ((e (handler-case (progn (sync dir) nil)
                   (cl-repository-client/sync-lock:mixed-package-lines (e) e))))
          (ok e "MIXED-PACKAGE-LINES")
          (ok (and e (search (uiop:native-namestring old) (princ-to-string e)))
              "naming the tree"))
        (ok (probe-file (merge-pathnames "cl-repo-rp-sib.asd" old)) "the tree is left as it was")
        (ok (null (uiop:subdirectories (cl-repository-client/installer:replaced-root))))))))

(deftest issue-283-a-tree-at-the-served-digest-is-not-pulled-again
  "When the tree already holds the image the registry serves, pulling again
   changes nothing: the error stays, nothing is pulled."
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (car-digest car-routes)
        (scripted-image "cl-repo-rp-car" "1.0"
                        (append *car-files*
                                '(("cl-repo-rp-sib.asd"
                                   . "(defsystem \"cl-repo-rp-sib\" :version \"0.9\")"))))
      (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        (setf routes (append car-routes sib-routes))
        (let ((old (stale-car-tree))
)
          (cl-repository-client/installer::record-installed-index-digest old car-digest)
          (ok (signals (sync dir) 'cl-repository-client/sync-lock:mixed-package-lines))
          (ng (member '(:get "/v2/ns/cl-repo-rp-car/manifests/1.0") (car requests)
                      :test #'equal)
              "no pull"))))))

(deftest issue-283-a-tag-naming-another-packages-image-is-no-repair
  "ghcr.io's cffi:0.24.1 named the cffi-grovel image. Pulling it again
   installed cffi-grovel, not cffi: the cffi tree is not repaired, the error
   stays, and cffi-grovel's tree, which already held that image, is not
   swapped."
  (with-repair-registry (dir routes requests)
    (let* ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*)))
           (as-car (mapcar (lambda (route)
                             (let* ((path (first route))
                                    (at (search "ns/cl-repo-rp-sib/" path)))
                               (cons (concatenate 'string (subseq path 0 at) "ns/cl-repo-rp-car/"
                                                  (subseq path (+ at (length "ns/cl-repo-rp-sib/"))))
                                     (rest route))))
                           sib-routes)))
      (setf routes (append sib-routes as-car))
      (let ((old (stale-car-tree)))
        (ok (signals (sync dir) 'cl-repository-client/sync-lock:mixed-package-lines))
        (ok (member '(:get "/v2/ns/cl-repo-rp-car/manifests/1.0") (car requests) :test #'equal)
            "the tag was pulled")
        (ok (probe-file (merge-pathnames "cl-repo-rp-sib.asd" old)) "the car tree is as it was")
        (ok (null (uiop:subdirectories (cl-repository-client/installer:replaced-root)))
            "no tree was swapped")))))

;;; A stale tree of a direct dependency (#295). woo:0.12.0 was published
;;; again; the installed woo/0.12.0 held the old image, which still carried
;;; clack-handler-woo.asd at the same version. Nothing mixed lines, so the
;;; sync kept the tree and never installed clack-handler-woo's own package.

(defun batch-over (routes requests)
  "A REGISTRY-REQUEST-BATCH over the scripted registry: each answer a list
   of values, or the condition."
  (lambda (batch)
    (mapcar (lambda (request)
              (handler-case (multiple-value-list
                             (apply (scripted-request (funcall routes) requests) request))
                (error (e) e)))
            batch)))

(defun old-car-tree (digest)
  "systems/cl-repo-rp-car/1.0/ from an older image of the tag, recording
   DIGEST: it carries cl-repo-rp-sib.asd 1.0, which the project needs."
  (write-tree "cl-repo-rp-car" "1.0" (append *car-files* *sib-files*) :digest digest))

(defun sib-dir ()
  (system-install-path "cl-repo-rp-sib" "1.0"))

(deftest issue-295-sync-repairs-a-stale-direct-dependency
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (car-digest car-routes) (scripted-image "cl-repo-rp-car" "1.0" *car-files*)
      (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        (setf routes (append car-routes sib-routes))
        (with-stubs ((cl-oci-client/registry:registry-request-batch
                      (batch-over (lambda () routes) requests)))
          (let ((old (old-car-tree "sha256:0ld")))
            (ok (null (handler-case (progn (sync dir) nil)
                        (error (e) (princ-to-string e))))
                "sync succeeds")
            (ok (equal car-digest (cl-repository-client/installer:installed-index-digest old))
                "the tree records the digest the registry serves")
            (ng (probe-file (merge-pathnames "cl-repo-rp-sib.asd" old))
                "the old image's cl-repo-rp-sib.asd is gone")
            (ok (member '(:head "/v2/ns/cl-repo-rp-car/manifests/1.0") (car requests)
                        :test #'equal)
                "the tag was asked for with a HEAD")
            (ok (probe-file (merge-pathnames "cl-repo-rp-sib.asd" (sib-dir)))
                "cl-repo-rp-sib is installed from its own package")
            (let ((lock (lock-of dir)))
              (ok (equal car-digest
                         (third (find "cl-repo-rp-car" lock :key #'first :test #'string=)))
                  "the lock records the served digest")
              (ok (find "cl-repo-rp-sib" lock :key #'first :test #'string=)
                  "and cl-repo-rp-sib"))
            (ok (= 1 (length (uiop:subdirectories
                              (merge-pathnames "cl-repo-rp-car/"
                                               (cl-repository-client/installer:replaced-root)))))
                "the old tree is kept aside")))))))

(deftest issue-295-a-tree-at-the-served-digest-is-not-asked-again
  "A tree that records what this sync pulled, or the digest the HEAD
   gives, stays; a second sync asks nothing that would pull it."
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (car-digest car-routes) (scripted-image "cl-repo-rp-car" "1.0" *car-files*)
      (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        (setf routes (append car-routes sib-routes))
        (with-stubs ((cl-oci-client/registry:registry-request-batch
                      (batch-over (lambda () routes) requests)))
          (write-tree "cl-repo-rp-car" "1.0" *car-files* :digest car-digest)
          (ok (null (handler-case (progn (sync dir) nil)
                      (error (e) (princ-to-string e)))))
          (ng (member '(:get "/v2/ns/cl-repo-rp-car/manifests/1.0") (car requests)
                      :test #'equal)
              "no pull of the tree that holds the served image"))))))

(defun stale-lock (dir entries)
  "cl-repo.lock with ENTRIES ((system version digest) ...), its inputs
   record not the project's: the sync resolves, the entries pin."
  (write-lockfile (loop for (system version digest) in entries
                        collect (lock-entry-for system version digest "https://fake.test"))
                  (merge-pathnames "cl-repo.lock" dir)
                  '(("other.asd" "sha256:0"))))

(deftest issue-295-a-lock-pinned-digest-is-kept
  "The registry's tag moved on, but cl-repo.lock pins the digest the tree
   holds: nothing is asked or pulled, and the lock keeps it."
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (pinned) (scripted-image "cl-repo-rp-car" "1.0"
                                                  (append *car-files* *sib-files*))
      (let ((car-routes (nth-value 1 (scripted-image "cl-repo-rp-car" "1.0" *car-files*)))
            (sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        (setf routes (append car-routes sib-routes))
        (with-stubs ((cl-oci-client/registry:registry-request-batch
                      (batch-over (lambda () routes) requests)))
          (let ((old (old-car-tree pinned)))
            (stale-lock dir `(("cl-repo-rp-car" "1.0" ,pinned)))
            (ok (null (handler-case (progn (sync dir) nil)
                        (error (e) (princ-to-string e))))
                "sync succeeds")
            (ok (equal pinned (cl-repository-client/installer:installed-index-digest old))
                "the tree keeps the pinned image")
            (ng (find-if (lambda (r) (search "cl-repo-rp-car/manifests" (second r)))
                         (car requests))
                "the tag was neither asked for nor pulled")
            (ok (equal pinned
                       (third (find "cl-repo-rp-car" (lock-of dir) :key #'first :test #'string=)))
                "the lock keeps the pinned digest")))))))

(deftest issue-295-a-tree-off-its-lock-pin-gets-the-pinned-image
  "The tree records another digest than the lock's pin: the pinned image
   is pulled by its digest, not the tag's current one."
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (pinned pinned-routes)
        (scripted-image "cl-repo-rp-car" "1.0" *car-files*)
      (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        ;; the tag itself now names nothing here; the pin is served by digest
        (setf routes (append (cons (list (format nil "/v2/ns/cl-repo-rp-car/manifests/~a" pinned)
                                         (second (first pinned-routes))
                                         (third (first pinned-routes)))
                                   (rest pinned-routes))
                             sib-routes))
        (with-stubs ((cl-oci-client/registry:registry-request-batch
                      (batch-over (lambda () routes) requests)))
          (let ((old (old-car-tree "sha256:0ld")))
            (stale-lock dir `(("cl-repo-rp-car" "1.0" ,pinned)))
            (ok (null (handler-case (progn (sync dir) nil)
                        (error (e) (princ-to-string e))))
                "sync succeeds")
            (ok (member (list :get (format nil "/v2/ns/cl-repo-rp-car/manifests/~a" pinned))
                        (car requests) :test #'equal)
                "pulled by the pinned digest")
            (ok (equal pinned (cl-repository-client/installer:installed-index-digest old)))
            (ok (probe-file (merge-pathnames "cl-repo-rp-sib.asd" (sib-dir)))
                "cl-repo-rp-sib is installed from its own package")))))))

;;; #324: cffi:0.24.1 was published again (the old image was cffi-grovel's).
;;; A stale lock kept the old pin, pulled it back over the fixed tree, and
;;; wrote it to the new lock; `cl-repo sbcl` then failed on the mismatch.

(deftest issue-324-a-republished-tag-wins-over-the-old-pin
  "The tree holds what the tag serves now, the stale lock pins an older
   image of the same release: nothing is pulled, the new lock records the
   served digest."
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (car-digest car-routes) (scripted-image "cl-repo-rp-car" "1.0" *car-files*)
      (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        (setf routes (append car-routes sib-routes))
        (with-stubs ((cl-oci-client/registry:registry-request-batch
                      (batch-over (lambda () routes) requests)))
          (let ((tree (write-tree "cl-repo-rp-car" "1.0" *car-files* :digest car-digest)))
            (stale-lock dir '(("cl-repo-rp-car" "1.0" "sha256:0ld-image")))
            (ok (null (handler-case (progn (sync dir) nil)
                        (error (e) (princ-to-string e))))
                "sync succeeds")
            (ng (find-if (lambda (r) (search "sha256:0ld-image" (second r))) (car requests))
                "the old pin is not pulled")
            (ok (equal car-digest (cl-repository-client/installer:installed-index-digest tree))
                "the tree keeps the served image")
            (ok (equal car-digest
                       (third (find "cl-repo-rp-car" (lock-of dir) :key #'first :test #'string=)))
                "the lock records the served digest")))))))

(deftest issue-324-a-tree-off-both-gets-the-served-image
  "The tree holds neither the old pin nor what the tag serves: the served
   image is pulled by the tag."
  (with-repair-registry (dir routes requests)
    (multiple-value-bind (car-digest car-routes) (scripted-image "cl-repo-rp-car" "1.0" *car-files*)
      (let ((sib-routes (nth-value 1 (scripted-image "cl-repo-rp-sib" "1.0" *sib-files*))))
        (setf routes (append car-routes sib-routes))
        (with-stubs ((cl-oci-client/registry:registry-request-batch
                      (batch-over (lambda () routes) requests)))
          (let ((old (old-car-tree "sha256:0ther")))
            (stale-lock dir '(("cl-repo-rp-car" "1.0" "sha256:0ld-image")))
            (ok (null (handler-case (progn (sync dir) nil)
                        (error (e) (princ-to-string e))))
                "sync succeeds")
            (ok (member '(:get "/v2/ns/cl-repo-rp-car/manifests/1.0") (car requests)
                        :test #'equal)
                "pulled by the tag")
            (ok (equal car-digest (cl-repository-client/installer:installed-index-digest old)))
            (ok (equal car-digest
                       (third (find "cl-repo-rp-car" (lock-of dir) :key #'first :test #'string=)))
                "the lock records the served digest")))))))

;;; Imports that share a checkout (cl-stack-systems#96) each ship it whole:
;;; clack-handler-woo's image carries woo.asd and woo's sources, byte for
;;; byte what woo's own image holds. ASDF finding woo there is one line.

(deftest shared-checkout-installs-mix-no-lines
  (let* ((root (uiop:ensure-directory-pathname
                (format nil "~a/cl-repo-sc-~36r/" (uiop:temporary-directory)
                        (random (expt 36 8) (make-random-state t)))))
         (cl-repository-client/installer::*systems-root* (merge-pathnames "systems/" root))
         (cl-oci/runtime:*quiet* t))
    (flet ((tree (package version &optional (source "(in-package :woo)"))
             (let ((dir (system-install-path package version)))
               (ensure-directories-exist dir)
               (with-open-file (o (merge-pathnames "woo.asd" dir) :direction :output)
                 (write-line "(defsystem \"woo\" :version \"0.12.0\")" o))
               (with-open-file (o (ensure-directories-exist (merge-pathnames "src/woo.lisp" dir))
                                  :direction :output :if-exists :supersede)
                 (write-line source o))
               (cl-repository-client/integrity:record-file-manifest dir)
               dir)))
      (unwind-protect
           (let ((same #'cl-repository-client/sync-lock::same-install-files-p))
             (tree "clack-handler-woo" "2ef0d22")
             (tree "woo" "0.12.0")
             (ok (funcall same "clack-handler-woo" "2ef0d22" "woo" "0.12.0")
                 "the same checkout: one line")
             ;; the bundle keeps a sibling's .asd the own install dropped
             (let ((dir (system-install-path "clack-handler-woo" "2ef0d22")))
               (with-open-file (o (merge-pathnames "clack-handler-woo.asd" dir) :direction :output)
                 (write-line "(defsystem \"clack-handler-woo\")" o))
               (cl-repository-client/integrity:record-file-manifest dir))
             (ok (funcall same "clack-handler-woo" "2ef0d22" "woo" "0.12.0")
                 "more files in the bundle: still one line")
             (ng (funcall same "woo" "0.12.0" "clack-handler-woo" "2ef0d22")
                 "a file of the own install the bundle lacks: two lines")
             (tree "woo" "0.13.0" "(in-package :woo) ; newer")
             (ng (funcall same "clack-handler-woo" "2ef0d22" "woo" "0.13.0")
                 "other sources: two lines")
             (ensure-directories-exist (merge-pathnames "native/" (system-install-path "woo" "0.12.0")))
             (ng (funcall same "clack-handler-woo" "2ef0d22" "woo" "0.12.0")
                 "the own install has natives the bundle lacks")
             (ng (funcall same "clack-handler-woo" "2ef0d22" "lev" "0.1.0")
                 "no manifest to compare"))
        (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore)))))

;;; cl-repository#362: an installed copy below the floor whose .asd reads
;;; its :version from a file (usocket: (:read-file-form "version.sexp"))

(defun preinstall-with-version-file (name version)
  "NAME VERSION in the install tree, its .asd taking :version from
   version.sexp, as usocket's does."
  (let ((dir (system-install-path name version)))
    (ensure-directories-exist dir)
    (with-open-file (o (merge-pathnames (format nil "~a.asd" name) dir)
                       :direction :output :if-exists :supersede)
      (format o "(defsystem ~s :version (:read-file-form \"version.sexp\"))~%" name))
    (with-open-file (o (merge-pathnames "version.sexp" dir)
                       :direction :output :if-exists :supersede)
      (format o "~s~%" version))))

(defun call-with-client-copy (dir name version thunk)
  "Run THUNK while this image runs the client's own NAME VERSION, loaded
   from a tree beside the project DIR, as the client runs usocket."
  (let ((client (merge-pathnames "client/" (uiop:pathname-parent-directory-pathname dir)))
        (project-registry asdf:*source-registry-parameter*)
        (asdf/session:*asdf-session* nil))
    (ensure-directories-exist client)
    (with-open-file (o (merge-pathnames (format nil "~a.asd" name) client)
                       :direction :output :if-exists :supersede)
      (format o "(defsystem ~s :version ~s)~%" name version))
    (asdf:clear-system name)
    (asdf:initialize-source-registry
     `(:source-registry (:directory ,(namestring client)) :ignore-inherited-configuration))
    (asdf:load-system name)
    (asdf:initialize-source-registry project-registry)
    (let ((cl-oci-client/pin::*pinned* nil)
          (cl-oci-client/pin::*checked* nil))
      (handler-bind ((cl-oci-client/pin:loaded-system-shadows-newer #'muffle-warning))
        (funcall thunk)))))

(deftest issue-362-an-install-below-the-floor-pulls-the-newer-version
  "cl-repository#362: the project needs (:version \"usocket\" \"0.9.0\"), the
   store has usocket 0.8.9 and the registry 0.9.0; the client runs its own
   0.9.0. The installed .asd reads :version from version.sexp, so the check
   of the copy a fresh image loads found no literal version and took the
   client's 0.9.0 as enough: nothing was pulled, and the sync failed with
   \"0.8.9 is installed but below the required 0.9.0\"."
  (with-fake-registry (dir)
    (write-asd dir '((:version "cl-repo-lk-b" "2.0")))
    (preinstall-with-version-file "cl-repo-lk-b" "1.0")
    (call-with-client-copy
     dir "cl-repo-lk-b" "2.0"
     (lambda ()
       (setf *calls* (make-calls))
       (asdf:clear-system *project*)
       (let ((error (handler-case (progn (cmd-sync :directory dir) nil)
                      (error (e) e))))
         (ok (null error) (format nil "the sync passes: ~a" error))
         (ok (member '("cl-repo-lk-b" . "2.0") (calls-installs *calls*) :test #'equal)
             (format nil "2.0 is pulled (installs: ~s)" (calls-installs *calls*)))
         (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))
             "a fresh image loads 2.0"))))))

(deftest issue-362-an-install-below-an-unpublished-floor-names-the-published-versions
  "cl-repository#362: as above, with a floor of 3.0 that no published
   version meets. The sync fails and names what the registry has."
  (with-fake-registry (dir)
    (write-asd dir '((:version "cl-repo-lk-b" "3.0")))
    (preinstall-with-version-file "cl-repo-lk-b" "1.0")
    (call-with-client-copy
     dir "cl-repo-lk-b" "2.0"
     (lambda ()
       (setf *calls* (make-calls))
       (asdf:clear-system *project*)
       (let ((e (handler-case (progn (cmd-sync :directory dir) nil)
                  (cl-repository-client/quickload:unsatisfied-dependencies (e) e))))
         (ok e "UNSATISFIED-DEPENDENCIES")
         (ok (and e (equal '(("cl-repo-lk-b" . "3.0"))
                           (cl-repository-client/quickload:unsatisfied-dependencies-systems e)))
             "names the system and its floor")
         (ok (and e (search "published versions: 1.0, 2.0" (princ-to-string e)))
             (format nil "names the published versions: ~a" e))
         (ok (null (calls-installs *calls*))
             (format nil "nothing installed: ~s" (calls-installs *calls*))))))))

;;; cl-repository#367: as #362, with a plain older version, and with a
;;; commit-tag install whose .asd gives no :version (cl-utilities dce2d2f).

(defun preinstall-plain (name tag &optional version)
  "NAME in the install tree under TAG, its .asd with VERSION (or none)."
  (let ((dir (system-install-path name tag)))
    (ensure-directories-exist dir)
    (with-open-file (o (merge-pathnames (format nil "~a.asd" name) dir)
                       :direction :output :if-exists :supersede)
      (if version
          (format o "(defsystem ~s :version ~s)~%" name version)
          (format o "(defsystem ~s)~%" name)))))

(defun %issue-367 (dir tag version &key client)
  (write-asd dir '((:version "cl-repo-lk-b" "2.0")))
  (preinstall-plain "cl-repo-lk-b" tag version)
  (flet ((run ()
           (setf *calls* (make-calls))
           (asdf:clear-system *project*)
           (let ((error (handler-case (progn (cmd-sync :directory dir) nil)
                          (error (e) e))))
             (ok (null error) (format nil "the sync passes: ~a" error))
             (ok (member '("cl-repo-lk-b" . "2.0") (calls-installs *calls*) :test #'equal)
                 (format nil "2.0 is pulled (installs: ~s)" (calls-installs *calls*))))))
    (if client
        (call-with-client-copy dir "cl-repo-lk-b" "2.0" #'run)
        (run))))

(deftest issue-367-an-older-plain-install-pulls-the-floor
  (with-fake-registry (dir) (%issue-367 dir "1.0" "1.0")))

(deftest issue-367-an-older-plain-install-with-a-client-copy-pulls-the-floor
  (with-fake-registry (dir) (%issue-367 dir "1.0" "1.0" :client t)))

(deftest issue-367-a-commit-tag-install-pulls-the-floor
  (with-fake-registry (dir) (%issue-367 dir "dce2d2f" nil)))

(deftest issue-367-a-commit-tag-install-with-a-client-copy-pulls-the-floor
  (with-fake-registry (dir) (%issue-367 dir "dce2d2f" nil :client t)))

(deftest issue-367-an-older-unversioned-install-with-a-client-copy-pulls-the-floor
  "trivial-garbage: installed under 0.21, its .asd with no :version."
  (with-fake-registry (dir) (%issue-367 dir "1.0" nil :client t)))

;;; Client-tree packages in the lock (#172, #182). The client keeps its own
;;; dependencies in CL_REPOSITORY_DEST/NAME-VERSION/ (alexandria, babel,
;;; http-protocol, ...). A project whose closure loads one from there gets
;;; a lock entry for it, at the client's version, marked :client-tree t.
;;; A later sync checks the entry against the client that runs: another
;;; version there signals CLIENT-TREE-VERSION-MISMATCH, with restarts to
;;; install the locked version into the install tree or to take the
;;; client's copy into the lock.

(defun write-client-package (dest name version &optional depends-on)
  "DEST/NAME-VERSION/NAME.asd, as setup-client.sh extracts a package."
  (let ((dir (merge-pathnames (format nil "~a-~a/" name version) dest)))
    (ensure-directories-exist dir)
    (with-open-file (o (merge-pathnames (format nil "~a.asd" name) dir)
                       :direction :output :if-exists :supersede)
      (format o "(defsystem ~s :version ~s :depends-on ~s)~%" name version depends-on))
    dir))

(defun fake-batch (batch)
  "REGISTRY-REQUEST-BATCH of the fake registry: each HEAD of a tag answers
   with its FAKE-DIGEST."
  (mapcar (lambda (request)
            (destructuring-bind (registry method path &rest keys) request
              (declare (ignore registry method keys))
              ;; /v2/ns/NAME/manifests/REF
              (let* ((parts (uiop:split-string path :separator "/"))
                     (name (nth 3 parts))
                     (ref (nth 5 parts))
                     (headers (make-hash-table :test 'equal)))
                (setf (gethash "docker-content-digest" headers) (fake-digest name ref))
                (list nil 200 headers))))
          batch))

(defun call-with-client-tree (dir packages thunk)
  "Run THUNK (with the client tree DEST) while CL_REPOSITORY_DEST names a
   client tree beside the project DIR that holds PACKAGES, each (name
   version depends-on). The registry answers HEADs."
  (let ((dest (merge-pathnames "client-dest/" (uiop:pathname-parent-directory-pathname dir))))
    (ensure-directories-exist dest)
    (loop for (name version depends-on) in packages
       do (write-client-package dest name version depends-on))
    (with-fixture (put environment)
      (funcall put "CL_REPOSITORY_DEST" (namestring dest))
      (with-stubs ((cl-oci-client/pull:head-manifest #'fake-head)
                   (cl-oci-client/registry:registry-request-batch #'fake-batch))
        (funcall thunk dest)))))

(defmacro with-client-tree ((dir dest &rest packages) &body body)
  `(call-with-client-tree ,dir (quote ,packages)
                          (lambda (,dest) (declare (ignorable ,dest)) ,@body)))

(deftest issue-475-lock-keeps-keyword-dependencies-of-a-pinned-system
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-b"))
    (with-client-tree (dir dest ("cl-repo-lk-b" "1.0") ("cl-repo-lk-c" "1.0"))
      (forget-systems)
      (cl-repository-client/project:register-project dir)
      (asdf:load-system "cl-repo-lk-b")
      (preinstall "cl-repo-lk-c" "1.0")
      (let ((*spec* (acons "cl-repo-lk-b" '(("1.0") ("2.0" :cl-repo-lk-c)) *spec*)))
        (preinstall "cl-repo-lk-b" "2.0")
        (cmd-sync :directory dir)
        (ok (equal '("cl-repo-lk-b" "cl-repo-lk-c") (mapcar #'first (lock-of dir)))
            "A fresh image needs the keyword dependency even when the client already has it")))))

(deftest issue-464-qlfile-walks-the-installed-root-not-the-pinned-client
  (with-fake-registry (dir)
    (delete-file (merge-pathnames (format nil "~a.asd" *project*) dir))
    (with-open-file (out (merge-pathnames "qlfile" dir) :direction :output)
      (write-line "ql cl-repo-lk-b 2.0" out))
    (with-client-tree (dir dest ("cl-repo-lk-b" "1.0"))
      (forget-systems)
      (cl-repository-client/project:register-project dir)
      (asdf:load-system "cl-repo-lk-b")
      (let ((*spec* (acons "cl-repo-lk-b"
                           '(("1.0") ("2.0" "cl-repo-lk-c" (:feature :common-lisp "cl-repo-lk-a")))
                           (acons "cl-repo-lk-a" '(("1.0")) *spec*))))
        (cmd-sync :directory dir)
        (ok (assoc "cl-repo-lk-c" (calls-installs *calls*) :test #'string=))
        (ok (assoc "cl-repo-lk-a" (calls-installs *calls*) :test #'string=))
        (ok (equal '("cl-repo-lk-a" "cl-repo-lk-b" "cl-repo-lk-c")
                   (mapcar #'first (lock-of dir))))
        (ok (equal "1.0" (asdf:component-version (asdf:registered-system "cl-repo-lk-b"))))))))

(deftest issue-404-an-asd-load-keeps-the-running-client-system
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "1.0"))
      (forget-systems)
      (cl-repository-client/project:register-project dir)
      (asdf:load-system "cl-repo-lk-b")
      (let ((loaded (asdf:registered-system "cl-repo-lk-b"))
            (cl-repository-client/project:*reload-unsafe-systems* '("cl-repo-lk-b")))
        (with-open-file (out (merge-pathnames "cl-repo-lk-b.asd" dir)
                             :direction :output)
          (write-line "(defsystem \"cl-repo-lk-b\" :version \"2.0\" :depends-on (\"cl-repo-lk-c\"))" out))
        (with-open-file (out (merge-pathnames (format nil "~a.asd" *project*) dir)
                             :direction :output :if-exists :supersede)
          (format out "(asdf:load-system \"cl-repo-lk-b\")~%(defsystem ~s)~%" *project*))
        (cmd-sync :directory dir)
        (ok (eq loaded (asdf:registered-system "cl-repo-lk-b"))
            "Loading the extension keeps the client's registered object and callbacks")
        (ok (assoc "cl-repo-lk-c" (lock-of dir) :test #'equal)
            "The project copy still decides the dependencies for the child")))))

(deftest issue-404-resolve-the-definition-dependency-on-first-sync
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "1.0"))
      (with-open-file (out (merge-pathnames (format nil "~a.asd" *project*) dir)
                           :direction :output :if-exists :supersede)
        (format out "(defsystem ~s :defsystem-depends-on (\"cl-repo-lk-b\"))~%" *project*))
      (sync dir)
      (ok (equal "2.0" (second (assoc "cl-repo-lk-b" (lock-of dir) :test #'equal)))
          "An unversioned extension follows the same resolution policy as runtime dependencies")
      (ok (null (calls-installs (sync dir :locked t)))))))

(defun replace-client-package (dest name old new)
  "The client tree DEST now holds NAME NEW in place of NAME OLD, as after a
   client upgrade."
  (uiop:delete-directory-tree (merge-pathnames (format nil "~a-~a/" name old) dest)
                              :validate t)
  (write-client-package dest name new))

(defun lock-entry-of (dir system)
  (find system (read-lockfile (merge-pathnames "cl-repo.lock" dir))
        :key #'lockfile-entry-system :test #'string=))

(defun client-tree-lock-p (dir system)
  (let ((entry (lock-entry-of dir system)))
    (and entry (lockfile-entry-client-tree entry))))

(defun sync-error (dir &rest keys)
  "The condition SYNC signals, or NIL."
  (handler-case (progn (apply #'sync dir keys) nil)
    (error (e) e)))

(deftest issue-172-a-client-tree-package-is-locked-with-a-marker
  "The client's tree has lk-b 2.0, the newest the registry publishes. The
   sync uses that copy, installs nothing of it, and locks it at 2.0 with
   :client-tree t and the digest its tag names."
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-b"))
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (let ((calls (sync dir)))
        (ok (null (assoc "cl-repo-lk-b" (calls-installs calls) :test #'string=))
            (format nil "lk-b is not installed: ~s" (calls-installs calls)))
        (ok (equal '("cl-repo-lk-b" "2.0" "sha256:cl-repo-lk-b-2.0" "https://fake.test")
                   (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))
            (format nil "the lock has lk-b 2.0 (lock: ~s)" (lock-of dir)))
        (ok (client-tree-lock-p dir "cl-repo-lk-b") "marked as the client's")
        (ok (search ":client-tree t" (uiop:read-file-string (merge-pathnames "cl-repo.lock" dir)))
            "written as :client-tree t")
        (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-client-packages '("cl-repo-lk-b")))
            "the closure loads it from the client's tree")))))

(deftest issue-434-another-sync-installs-after-the-scan
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "1.0"))
      (cl-repository-client/project:register-project dir)
      (cl-repository-client/asdf-integration:configure-asdf-source-registry)
      (ok (equal '(("cl-repo-lk-b" . "1.0")) (closure-client-packages '("cl-repo-lk-b"))))
      ;; The other process publishes its install after our registry scan,
      ;; just before we check which entries of the plan are on disk.
      (with-stubs ((cl-repository-client/constraint-builder:build-install-plan
                    (lambda (&rest args)
                      (declare (ignore args))
                      (fake-install "https://fake.test" "ns/cl-repo-lk-b" "2.0")
                      '(("cl-repo-lk-b" . "2.0")))))
        (cl-repository-client/quickload:ensure-systems "cl-repo-lk-b" :minimum "2.0"))
      (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b"))))
      (ok (= 1 (length (calls-installs *calls*))) "The second sync does not pull again"))))

(deftest issue-172-a-lock-with-a-client-tree-entry-is-current
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-b"))
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (sync dir)
      (let ((before (uiop:read-file-string (merge-pathnames "cl-repo.lock" dir)))
            (calls (sync dir :locked t)))
        (ok (quiet-p calls) "nothing resolved")
        (ok (null (calls-installs calls)) "nothing installed")
        (ok (equal before (uiop:read-file-string (merge-pathnames "cl-repo.lock" dir)))
            "the lock is unchanged")))))

(deftest issue-172-an-old-lock-without-the-client-entry-gets-it
  "A lock an older client wrote has no entry for client-tree packages. It
   stays current; a sync adds the entries, --locked leaves the file alone."
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-b"))
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (sync dir)
      (ok (client-tree-lock-p dir "cl-repo-lk-b") "lk-b is locked")
      (let ((lock (merge-pathnames "cl-repo.lock" dir)))
        (write-lockfile (remove "cl-repo-lk-b" (read-lockfile lock)
                                :key #'lockfile-entry-system :test #'string=)
                        lock (read-lockfile-inputs lock))
        (let ((calls (sync dir :locked t)))
          (ok (quiet-p calls) "--locked: current, nothing resolved")
          (ng (lock-entry-of dir "cl-repo-lk-b") "--locked: the file stays as it is"))
        (let ((calls (sync dir)))
          (ok (quiet-p calls) "current, nothing resolved")
          (ok (client-tree-lock-p dir "cl-repo-lk-b") "the entry was added"))))))

(deftest issue-172-a-machine-without-the-client-copy-installs-the-locked-entry
  (with-fake-registry (dir)
    (write-asd dir '("cl-repo-lk-b"))
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (sync dir)
      (uiop:delete-directory-tree (merge-pathnames "cl-repo-lk-b-2.0/" dest) :validate t)
      (let ((calls (sync dir :locked t)))
        (ok (quiet-p calls) "nothing resolved")
        (ok (member '("cl-repo-lk-b" . "2.0") (calls-installs calls) :test #'equal)
            (format nil "lk-b 2.0 is installed from the lock: ~s" (calls-installs calls)))
        (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))
            "and loaded from the install tree")))))

(defun %drifted (dir dest)
  "Lock lk-b 2.0 from the client tree, then give the client 1.0 instead."
  (write-asd dir '("cl-repo-lk-b"))
  (sync dir)
  (replace-client-package dest "cl-repo-lk-b" "2.0" "1.0"))

(defun run-sync-error (dir &rest keys)
  "SYNC-ERROR in a process of its own: no client release accepted or refused yet."
  (setf *accepted-client-packages* '()
        *refused-client-packages* '())
  (apply #'sync-error dir keys))

(deftest issue-182-another-client-copy-than-the-locked-one-signals
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (dolist (locked '(nil t))
        (let ((restarts '())
              (seen nil))
          (handler-case
              (handler-bind ((client-tree-version-mismatch
                               (lambda (c)
                                 (setf seen c
                                       restarts (mapcar #'restart-name (compute-restarts c))))))
                (sync dir :locked locked))
            (error () nil))
          (ok (typep seen 'client-tree-version-mismatch)
              (format nil "~:[a sync~;--locked~] signals CLIENT-TREE-VERSION-MISMATCH" locked))
          (when seen
            (ok (equal (list "cl-repo-lk-b" "2.0" "1.0")
                       (list (client-tree-version-mismatch-system seen)
                             (client-tree-version-mismatch-locked seen)
                             (client-tree-version-mismatch-client seen)))
                "it names the package, the locked and the client's version")
            (ok (search "--client-tree" (princ-to-string seen)) "the report says what to do"))
          (ok (and (member 'install-locked-version restarts)
                   (member 'use-client-version restarts))
              (format nil "both restarts are offered: ~s" restarts)))))))

(deftest issue-182-install-locked-version-installs-the-lock
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (handler-bind ((client-tree-version-mismatch
                       (lambda (c) (declare (ignore c)) (invoke-restart 'install-locked-version))))
        (let ((calls (sync dir)))
          (ok (quiet-p calls) "nothing resolved")
          (ok (member '("cl-repo-lk-b" . "2.0") (calls-installs calls) :test #'equal)
              (format nil "lk-b 2.0 is installed: ~s" (calls-installs calls)))))
      (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))
          "the project loads the locked 2.0 from the install tree")
      (ok (equal "2.0" (lockfile-entry-version (lock-entry-of dir "cl-repo-lk-b")))
          "the lock still says 2.0"))))

(deftest issue-182-use-client-version-updates-the-lock
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (handler-bind ((client-tree-version-mismatch
                       (lambda (c) (declare (ignore c)) (invoke-restart 'use-client-version))))
        (let ((calls (sync dir)))
          (ok (null (calls-installs calls)) "nothing installed")))
      (ok (equal '("cl-repo-lk-b" "1.0" "sha256:cl-repo-lk-b-1.0" "https://fake.test")
                 (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))
          (format nil "the lock has the client's 1.0: ~s" (lock-of dir)))
      (ok (client-tree-lock-p dir "cl-repo-lk-b") "still marked")
      (ok (equal '(("cl-repo-lk-b" . "1.0")) (closure-client-packages '("cl-repo-lk-b")))
          "the project loads the client's copy"))))

(deftest issue-182-the-client-tree-option-picks-a-restart
  "`--client-tree install|accept` (CL_REPO_CLIENT_TREE) sets
   *CLIENT-TREE-DRIFT*: the CLI has no debugger to choose a restart in."
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (let ((*client-tree-drift* :install))
        (ok (null (sync-error dir)) "install: no error")
        (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))))))
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (let ((*client-tree-drift* :accept))
        (ok (null (sync-error dir)) "accept: no error")
        (ok (equal "1.0" (lockfile-entry-version (lock-entry-of dir "cl-repo-lk-b"))))))))

(deftest issue-375-ci-accept-uses-the-client-copy-and-keeps-the-lock
  "cl-repository#375: the ci action runs with accept and
   *CLIENT-TREE-ACCEPT-WRITES-LOCK* NIL. A lock written with another client
   neither fails the sync nor installs the locked version: the project
   loads the client's copy, and cl-repo.lock stays as committed."
  (dolist (locked '(nil t))
    (with-fake-registry (dir)
      (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
        (%drifted dir dest)
        (let* ((path (merge-pathnames "cl-repo.lock" dir))
               (before (uiop:read-file-string path))
               (*client-tree-drift* :accept)
               (*client-tree-accept-writes-lock* nil))
          (dotimes (run 2)
            (let ((calls nil) (err nil))
              (handler-case (setf calls (sync dir :locked locked))
                (error (e) (setf err e)))
              (ok (null err) (format nil "~:[sync~;--locked~] run ~d: no error (~a)" locked run err))
              (ok (null (calls-installs calls))
                  (format nil "nothing installed: ~s" (calls-installs calls)))
              (ok (equal before (uiop:read-file-string path))
                  "cl-repo.lock is left as it was")))
          (ok (equal '(("cl-repo-lk-b" . "1.0")) (closure-client-packages '("cl-repo-lk-b")))
              "the project loads the client's copy"))))))

(deftest issue-457-accept-prefers-client-even-with-warm-store
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (preinstall "cl-repo-lk-b" "2.0")
      (let* ((path (merge-pathnames "cl-repo.lock" dir))
             (before (uiop:read-file-string path))
             (*client-tree-drift* :accept)
             (*client-tree-accept-writes-lock* nil))
        (ok (null (calls-installs (sync dir :locked t))))
        (ok (equal before (uiop:read-file-string path)))
        (ok (equal '(("cl-repo-lk-b" . "1.0"))
                   (closure-client-packages '("cl-repo-lk-b")))
            "a cached locked version cannot shadow the accepted client")))))

(deftest issue-182-a-resolving-sync-checks-the-old-lock-too
  "The project's .asd changed, so the lock is resolved again: the client's
   lk-b 1.0 does not silently replace the locked 2.0."
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (with-open-file (o (merge-pathnames (format nil "~a.asd" *project*) dir)
                         :direction :output :if-exists :supersede)
        (format o "(defsystem ~s :description \"edited\" :depends-on (\"cl-repo-lk-b\"))~%" *project*))
      (ok (typep (sync-error dir) 'client-tree-version-mismatch)))))

(deftest issue-182-a-client-package-over-a-replaced-dependency-is-installed-too
  "cl-repository#182: lk-u (newest, in the client's tree) needs lk-b, and the
   client's lk-b 1.0 is older than the published 2.0, which the sync puts
   in the install tree (#167). The project image would compile the client's
   lk-u, at its one fasl path, against lk-b 2.0, and the client would load
   that fasl against its own 1.0. lk-u goes into the install tree too, at
   the client's version."
  (with-fake-registry (dir)
    (let ((*spec* (append *spec* '(("cl-repo-lk-u" ("1.0" "cl-repo-lk-b"))))))
      (write-asd dir '("cl-repo-lk-u"))
      (with-client-tree (dir dest ("cl-repo-lk-b" "1.0") ("cl-repo-lk-u" "1.0" ("cl-repo-lk-b")))
        (let ((calls (sync dir)))
          (ok (member '("cl-repo-lk-b" . "2.0") (calls-installs calls) :test #'equal)
              (format nil "lk-b 2.0 is installed (#167): ~s" (calls-installs calls)))
          (ok (member '("cl-repo-lk-u" . "1.0") (calls-installs calls) :test #'equal)
              (format nil "and lk-u 1.0 too: ~s" (calls-installs calls))))
        (ok (equal '(("cl-repo-lk-b" . "2.0") ("cl-repo-lk-u" . "1.0"))
                   (closure-packages '("cl-repo-lk-u" "cl-repo-lk-b")))
            "the project loads both from the install tree")
        (ok (null (closure-client-packages '("cl-repo-lk-u" "cl-repo-lk-b")))
            "and nothing from the client's tree")
        (ng (client-tree-lock-p dir "cl-repo-lk-u") "lk-u is an install-tree entry")))))

(deftest issue-172-the-running-clients-own-package-is-left-alone
  "cl-stack's pins-test depends on the client itself (cl-oci-0.31.0/ in the
   client's tree, CL_REPOSITORY_CLIENT_DIR). 0.31.0 locked it and, since it
   needs a dependency the project loads from the install tree, tried to
   install cl-oci 0.31.0 from cl-systems, which does not publish it: 404,
   the sync failed. The running client is the tool: it gets no lock entry
   and is never installed for the project."
  (with-fake-registry (dir)
    (let ((*spec* (append *spec* '(("cl-repo-lk-own" ("1.0" "cl-repo-lk-b"))))))
      (write-asd dir '("cl-repo-lk-own"))
      (with-client-tree (dir dest ("cl-repo-lk-b" "1.0") ("cl-repo-lk-own" "1.0" ("cl-repo-lk-b")))
        (let ((old (uiop:getenv "CL_REPOSITORY_CLIENT_DIR")))
          (setf (process-protocol:environment-variable "CL_REPOSITORY_CLIENT_DIR")
                (namestring (merge-pathnames "cl-repo-lk-own-1.0/" dest)))
          (unwind-protect
               (progn
                 (let ((error (sync-error dir)))
                   (ok (null error) (format nil "the sync passes: ~a" error)))
                 (ok (null (assoc "cl-repo-lk-own" (calls-installs *calls*) :test #'string=))
                     (format nil "the client's own package is not installed: ~s"
                             (calls-installs *calls*)))
                 (ng (lock-entry-of dir "cl-repo-lk-own") "nor locked"))
            (setf (process-protocol:environment-variable "CL_REPOSITORY_CLIENT_DIR") (or old ""))))))))

(defun call-with-own-client-over-an-old-lock (thunk &key (project '("cl-repo-lk-own")))
  "cl-repository#564: the project (PROJECT's dependencies) loads the running
   client's own package lk-own, built on the client's lk-b 2.0, and
   cl-repo.lock locks lk-b 1.0 as an install-tree entry (an old lock).
   THUNK gets the project directory."
  (with-fake-registry (dir)
    (let ((*spec* (append *spec* '(("cl-repo-lk-own" ("1.0" "cl-repo-lk-b"))))))
      (write-asd dir project)
      (with-client-tree (dir dest ("cl-repo-lk-b" "2.0") ("cl-repo-lk-own" "1.0" ("cl-repo-lk-b")))
        (let ((old (uiop:getenv "CL_REPOSITORY_CLIENT_DIR")))
          (setf (process-protocol:environment-variable "CL_REPOSITORY_CLIENT_DIR")
                (namestring (merge-pathnames "cl-repo-lk-own-1.0/" dest)))
          (unwind-protect
               (progn
                 (sync dir)
                 (let ((lock (merge-pathnames "cl-repo.lock" dir)))
                   (write-lockfile (cons (lock-entry-for "cl-repo-lk-b" "1.0" "sha256:cl-repo-lk-b-1.0"
                                                         "https://fake.test")
                                         (remove "cl-repo-lk-b" (read-lockfile lock)
                                                 :key #'lockfile-entry-system :test #'string=))
                                   lock (read-lockfile-inputs lock)))
                 (funcall thunk dir))
            (setf (process-protocol:environment-variable "CL_REPOSITORY_CLIENT_DIR") (or old ""))))))))

(deftest issue-564-an-old-locked-release-beside-the-clients-own-package-signals
  (dolist (locked '(nil t))
    (call-with-own-client-over-an-old-lock
     (lambda (dir)
       (let ((error (sync-error dir :locked locked)))
         (ok (typep error 'client-tree-version-mismatch)
             (format nil "~:[a sync~;--locked~] signals CLIENT-TREE-VERSION-MISMATCH: ~a" locked error))
         (when (typep error 'client-tree-version-mismatch)
           (ok (equal '("cl-repo-lk-b" "1.0" "2.0")
                      (list (client-tree-version-mismatch-system error)
                            (client-tree-version-mismatch-locked error)
                            (client-tree-version-mismatch-client error))))))))))

(deftest issue-564-accept-takes-the-clients-release
  (call-with-own-client-over-an-old-lock
   (lambda (dir)
     (let ((*client-tree-drift* :accept))
       (ok (null (sync-error dir)) "accept: no error"))
     (ok (equal '("cl-repo-lk-b" "2.0" "sha256:cl-repo-lk-b-2.0" "https://fake.test")
                (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))
         (format nil "the lock has the client's 2.0: ~s" (lock-of dir)))
     (ok (client-tree-lock-p dir "cl-repo-lk-b") "marked as the client's")
     (ok (equal '(("cl-repo-lk-b" . "2.0"))
                (closure-client-packages '("cl-repo-lk-own" "cl-repo-lk-b")))
         "the project loads the client's 2.0")
     ;; the next run, without the accept of this one
     (setf *accepted-client-packages* '())
     (ok (null (sync-error dir)) "the next sync passes by default")
     (ok (equal '(("cl-repo-lk-b" . "2.0"))
                (append (closure-packages '("cl-repo-lk-own" "cl-repo-lk-b"))
                        (closure-client-packages '("cl-repo-lk-own" "cl-repo-lk-b"))))
         "and loads 2.0, the client's release (installed from the lock)"))))

(deftest issue-564-ci-accept-loads-the-clients-release-and-keeps-the-lock
  (dolist (locked '(nil t))
    (call-with-own-client-over-an-old-lock
     (lambda (dir)
       (let* ((path (merge-pathnames "cl-repo.lock" dir))
              (before (uiop:read-file-string path))
              (*client-tree-drift* :accept)
              (*client-tree-accept-writes-lock* nil))
         (ok (null (sync-error dir :locked locked)) "no error")
         (ok (equal before (uiop:read-file-string path)) "cl-repo.lock is left as it was")
         (ok (equal '(("cl-repo-lk-b" . "2.0"))
                    (closure-client-packages '("cl-repo-lk-own" "cl-repo-lk-b")))
             "the project loads the client's 2.0"))))))

(deftest issue-564-without-the-clients-own-package-the-old-lock-stands
  "A closure that does not load the running client's own package keeps the
   locked lk-b 1.0: nothing of the client's is built against it."
  (call-with-own-client-over-an-old-lock
   (lambda (dir)
     (write-asd dir '("cl-repo-lk-b"))
     (let ((lock (merge-pathnames "cl-repo.lock" dir)))
       (write-lockfile (list (lock-entry-for "cl-repo-lk-b" "1.0" "sha256:cl-repo-lk-b-1.0"
                                             "https://fake.test"))
                       lock (project-inputs dir)))
     (ok (null (sync-error dir :locked t)) "no error")
     (ok (equal '(("cl-repo-lk-b" . "1.0")) (closure-packages '("cl-repo-lk-b")))
         "the project loads the locked 1.0"))))

(defmacro with-floor-above-the-client ((dir dest depends-on &rest client-packages) &body body)
  "A project with DEPENDS-ON, its lock written while the client had lk-b 2.0;
   then the client has lk-b 1.0 (cl-repository#620)."
  `(with-fake-registry (,dir)
     (with-client-tree (,dir ,dest ("cl-repo-lk-b" "2.0") ,@client-packages)
       (write-asd ,dir ,depends-on)
       (sync ,dir)
       (replace-client-package ,dest "cl-repo-lk-b" "2.0" "1.0")
       ,@body)))

(deftest issue-620-accept-installs-what-the-clients-release-is-too-old-for
  "cl-repository#620: the project asks for lk-b 2.0, the lock has it, the
   client's own tree has 1.0. Accept is not possible: 2.0 is installed."
  (dolist (writes '(nil t))
    (dolist (locked '(nil t))
      (with-floor-above-the-client (dir dest '((:version "cl-repo-lk-b" "2.0")))
        (let ((*client-tree-drift* :accept)
              (*client-tree-accept-writes-lock* writes)
              (before (lock-of dir)))
          (dotimes (run 2)
            (let ((err (run-sync-error dir :locked locked)))
              (ok (null err) (format nil "locked ~a, run ~d: no error (~a)" locked run err)))
            (ok (equal (and (zerop run) '(("cl-repo-lk-b" . "2.0"))) (calls-installs *calls*))
                (format nil "run ~d installs lk-b 2.0 once: ~s" run (calls-installs *calls*)))
            (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b")))
                "the project loads 2.0 from the install tree"))
          (ok (equal before (lock-of dir)) "the lock keeps 2.0"))))))

(deftest issue-620-a-floor-of-a-dependency-counts-too
  "cl-repository#620: lk-a, not the project, asks for lk-b 2.0."
  (let ((*spec* '(("cl-repo-lk-a" ("1.0" (:version "cl-repo-lk-b" "2.0")))
                  ("cl-repo-lk-b" ("1.0") ("2.0")))))
    (with-floor-above-the-client (dir dest '("cl-repo-lk-a"))
      (let ((*client-tree-drift* :accept)
            (*client-tree-accept-writes-lock* nil))
        (let ((err (run-sync-error dir :locked t)))
          (ok (null err) (format nil "no error (~a)" err)))
        (ok (equal '(("cl-repo-lk-a" . "1.0") ("cl-repo-lk-b" . "2.0"))
                   (closure-packages '("cl-repo-lk-a" "cl-repo-lk-b")))
            "lk-b 2.0 comes from the install tree")))))

(deftest issue-620-a-raised-floor-over-a-client-tree-entry-resolves
  "cl-repository#620: the lock has the client's lk-b 1.0, then the project
   asks for 2.0. Accept puts the client's locked releases first, and the
   installed 2.0 stayed hidden behind the client's 1.0."
  (with-fake-registry (dir)
    (with-client-tree (dir dest ("cl-repo-lk-b" "2.0"))
      (%drifted dir dest)
      (let ((*client-tree-drift* :accept))
        (ok (null (run-sync-error dir)) "accept takes the client's 1.0")
        (ok (equal "1.0" (second (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))))
        (write-asd dir '((:version "cl-repo-lk-b" "2.0")))
        (let ((err (run-sync-error dir)))
          (ok (null err) (format nil "the raised floor resolves (~a)" err)))
        (ok (equal "2.0" (second (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=))))
        (ng (client-tree-lock-p dir "cl-repo-lk-b"))
        (ok (equal '(("cl-repo-lk-b" . "2.0")) (closure-packages '("cl-repo-lk-b"))))))))

(deftest issue-620-a-resolved-version-is-not-swapped-for-an-older-client-release
  "cl-repository#620 as reported: the project loads the running client's own
   package, an old lock has lk-b 1.0, the client's tree 2.0, and the project
   now asks for 3.0. The sync installs 3.0; accept took the client's 2.0."
  (let ((*spec* '(("cl-repo-lk-a" ("1.0" "cl-repo-lk-b"))
                  ("cl-repo-lk-b" ("1.0") ("2.0") ("3.0")))))
    (dolist (mode '(:accept :error))
      (call-with-own-client-over-an-old-lock
       (lambda (dir)
         (write-asd dir '("cl-repo-lk-own" (:version "cl-repo-lk-b" "3.0")))
         (let ((*client-tree-drift* mode))
           (dotimes (run 2)
             (let ((err (run-sync-error dir)))
               (ok (null err) (format nil "~(~a~), run ~d: no error (~a)" mode run err)))
             (ok (equal "3.0" (second (assoc "cl-repo-lk-b" (lock-of dir) :test #'string=)))
                 (format nil "the lock has 3.0: ~s" (lock-of dir)))
             (ok (equal '(("cl-repo-lk-b" . "3.0")) (closure-packages '("cl-repo-lk-b")))
                 "the project loads 3.0"))))))))

(deftest issue-620-an-error-names-the-floor
  (let ((*client-tree-drift* :accept)
        (*client-tree-accept-writes-lock* nil))
    (with-floor-above-the-client (dir dest '((:version "cl-repo-lk-b" "2.0")))
      (with-stubs ((cl-repository-client/installer:install-system
                    (lambda (&rest args)
                      (declare (ignore args))
                      (error 'cl-oci-client/conditions:registry-unreachable
                             :url "https://fake.test"))))
        (let ((err (run-sync-error dir :locked t)))
          (ok (typep err 'client-release-below-floor) (format nil "~s" (type-of err)))
          (dolist (part '("cl-repo-lk-b 2.0" "1.0"))
            (ok (search part (princ-to-string err)) (format nil "~a in: ~a" part err)))))))
  (testing "the mismatch, when nothing picks a restart"
    (with-floor-above-the-client (dir dest '((:version "cl-repo-lk-b" "2.0")))
      (let ((offered nil) (report nil))
        (handler-bind ((client-tree-version-mismatch
                         (lambda (c)
                           (setf report (princ-to-string c)
                                 offered (list (find-restart 'install-locked-version c)
                                               (find-restart 'use-client-version c)))
                           (install-locked-version c))))
          (sync dir))
        (ok (first offered) "install-locked-version is offered")
        (ng (second offered) "use-client-version is not")
        (ok (search "requires cl-repo-lk-b 2.0" report) report)
        (ng (search "accept" report) "accept is not suggested")))))

(deftest issue-620-client-packages-over-the-installed-dependency-are-installed-too
  "cl-repository#620 with #182: the client's lk-u is built on the client's
   lk-b 1.0. With lk-b 2.0 installed the project takes its lk-u from the
   install tree as well, in accept mode too: one image, one tree for both."
  (let ((*spec* (append *spec* '(("cl-repo-lk-u" ("1.0" "cl-repo-lk-b"))))))
    (with-floor-above-the-client (dir dest '("cl-repo-lk-u" (:version "cl-repo-lk-b" "2.0"))
                                      ("cl-repo-lk-u" "1.0" ("cl-repo-lk-b")))
      (let ((*client-tree-drift* :accept)
            (*client-tree-accept-writes-lock* nil))
        (dotimes (run 2)
          (let ((err (run-sync-error dir :locked t)))
            (ok (null err) (format nil "run ~d: no error (~a)" run err)))
          (ok (null (closure-client-packages '("cl-repo-lk-u" "cl-repo-lk-b")))
              "nothing comes from the client's tree")
          (ok (equal '(("cl-repo-lk-b" . "2.0") ("cl-repo-lk-u" . "1.0"))
                     (closure-packages '("cl-repo-lk-u" "cl-repo-lk-b")))))))))

(deftest issue-620-a-floor-an-accepted-client-release-brings
  "cl-repository#620 with #564: accept takes the client's lk-a 2.0 for the
   locked 1.0. Only 2.0 asks for lk-b 2.0, which the client's lk-b 1.0, taken
   in the same pass, does not meet: lk-b 2.0 is installed after all."
  (let ((*spec* '(("cl-repo-lk-a" ("1.0" "cl-repo-lk-b") ("2.0" (:version "cl-repo-lk-b" "2.0")))
                  ("cl-repo-lk-b" ("1.0") ("2.0")))))
    (call-with-own-client-over-an-old-lock
     (lambda (dir)
       (let ((dest (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))
             (lock (merge-pathnames "cl-repo.lock" dir)))
         (write-client-package dest "cl-repo-lk-a" "2.0" '((:version "cl-repo-lk-b" "2.0")))
         (replace-client-package dest "cl-repo-lk-b" "2.0" "1.0")
         (write-lockfile (loop for (name version) in '(("cl-repo-lk-a" "1.0") ("cl-repo-lk-b" "2.0"))
                               collect (lock-entry-for name version (fake-digest name version)
                                                       "https://fake.test"))
                         lock (read-lockfile-inputs lock))
         (let* ((*client-tree-drift* :accept)
                (*client-tree-accept-writes-lock* nil)
                (err (run-sync-error dir :locked t)))
           (ok (null err) (format nil "no error (~a)" err)))
         (ok (equal '(("cl-repo-lk-a" . "2.0") ("cl-repo-lk-b" . "2.0"))
                    (closure-packages '("cl-repo-lk-a" "cl-repo-lk-b")))
             "lk-b 2.0 from the install tree, and the client's lk-a version beside it (#182)")))
     :project '("cl-repo-lk-own" "cl-repo-lk-a"))))

;;; cl-repository#624: the lock is below a floor of the client's own system.

(defun call-with-an-old-lock-below-the-clients-floors (thunk &key part)
  "CALL-WITH-OWN-CLIENT-OVER-AN-OLD-LOCK where the client's lk-own asks for
   lk-b 2.0 and lk-a 1.5, the client has lk-a 2.0 and lk-b 2.0, and the lock
   has 1.0 of both. With PART the project loads lk-own/part, which has the
   same dependencies without the floors."
  (let ((*spec* '(("cl-repo-lk-a" ("1.0") ("2.0"))
                  ("cl-repo-lk-b" ("1.0") ("2.0")))))
    (call-with-own-client-over-an-old-lock
     (lambda (dir)
       (let* ((dest (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))
              (lock (merge-pathnames "cl-repo.lock" dir))
              (own (write-client-package dest "cl-repo-lk-own" "1.0"
                                         '((:version "cl-repo-lk-b" "2.0")
                                           (:version "cl-repo-lk-a" "1.5")))))
         (write-client-package dest "cl-repo-lk-a" "2.0")
         (when part
           (with-open-file (o (merge-pathnames "cl-repo-lk-own.asd" own)
                              :direction :output :if-exists :append)
             (format o "(defsystem ~s :depends-on ~s)~%"
                     "cl-repo-lk-own/part" '("cl-repo-lk-a" "cl-repo-lk-b")))
           (write-asd dir '("cl-repo-lk-own/part")))
         (write-lockfile (loop for name in '("cl-repo-lk-a" "cl-repo-lk-b")
                               collect (lock-entry-for name "1.0" (fake-digest name "1.0")
                                                       "https://fake.test"))
                         lock (project-inputs dir))
         ;; ASDF read the lk-own of the first sync
         (asdf:clear-system "cl-repo-lk-own")
         (funcall thunk dir))))))

(deftest issue-624-a-lock-below-the-clients-floors-is-refused
  "In the default mode and with --client-tree install, which used to install
   the locked versions and leave a failed build."
  (dolist (part '(nil t))
    (dolist (mode '(:error :install))
      (dolist (locked '(nil t))
        (call-with-an-old-lock-below-the-clients-floors
         (lambda (dir)
           (let* ((*client-tree-drift* mode)
                  (before (uiop:read-file-string (merge-pathnames "cl-repo.lock" dir)))
                  (err (run-sync-error dir :locked locked)))
             (ok (typep err 'locked-releases-below-floor)
                 (format nil "part ~a, ~(~a~), locked ~a: ~a" part mode locked err))
             (when (typep err 'locked-releases-below-floor)
               (ok (equal '(("cl-repo-lk-a" "1.0" "2.0" "1.5") ("cl-repo-lk-b" "1.0" "2.0" "2.0"))
                          (locked-releases-below-floor-releases err))
                   "every package, with its locked, client's and needed version")
               (dolist (phrase '("cl-repo-lk-a 1.0 (needed: 1.5 or newer, the client has 2.0); cl-repo-lk-b"
                                 "run again with --client-tree accept"))
                 (ok (search phrase (princ-to-string err)) phrase)))
             (ok (equal before (uiop:read-file-string (merge-pathnames "cl-repo.lock" dir)))
                 "the lock is as it was")))
         :part part)))))

(deftest issue-624-accept-takes-the-clients-releases
  (dolist (locked '(nil t))
    (call-with-an-old-lock-below-the-clients-floors
     (lambda (dir)
       (let ((*client-tree-drift* :accept))
         (ok (null (run-sync-error dir :locked locked)) "accept: no error"))
       (dolist (name '("cl-repo-lk-a" "cl-repo-lk-b"))
         (ok (equal "2.0" (second (assoc name (lock-of dir) :test #'string=)))
             (format nil "~a is locked at the client's 2.0" name)))
       (let ((*client-tree-drift* :error))
         (ok (null (run-sync-error dir)) "the refreshed lock passes by default"))))))

(deftest issue-624-without-a-lock-the-sync-resolves
  (call-with-an-old-lock-below-the-clients-floors
   (lambda (dir)
     (delete-file (merge-pathnames "cl-repo.lock" dir))
     (dotimes (run 2)
       (let ((err (run-sync-error dir)))
         (ok (null err) (format nil "run ~d: no error (~a)" run err)))))))

(deftest issue-624-a-resolving-sync-goes-past-the-old-versions
  "The project's .asd changed too, so the sync resolves: the old lock's
   versions below the floors are not installed again after it."
  (dolist (mode '(:error :install))
    (call-with-an-old-lock-below-the-clients-floors
     (lambda (dir)
       (write-asd dir '("cl-repo-lk-own" "cl-repo-lk-b"))
       (let* ((*client-tree-drift* mode)
              (err (run-sync-error dir)))
         (ok (null err) (format nil "~(~a~): no error (~a)" mode err)))
       (dolist (name '("cl-repo-lk-a" "cl-repo-lk-b"))
         (ok (equal "2.0" (second (assoc name (lock-of dir) :test #'string=)))
             (format nil "~(~a~): ~a resolves to 2.0: ~s" mode name (lock-of dir))))))))

(deftest issue-182-a-client-package-the-registry-lacks-stays-in-the-client-tree
  "Moving a client-tree package over a replaced dependency into the install
   tree pulls it by its tag. A registry without that tag leaves the
   client's copy in use, with a warning: the sync does not fail on it."
  (with-fake-registry (dir)
    (let ((*spec* (append *spec* '(("cl-repo-lk-u" ("1.0" "cl-repo-lk-b"))))))
      (write-asd dir '("cl-repo-lk-u"))
      (with-client-tree (dir dest ("cl-repo-lk-b" "1.0") ("cl-repo-lk-u" "1.0" ("cl-repo-lk-b")))
        (with-stubs ((cl-repository-client/installer:install-system
                      (lambda (url repository reference &key type)
                        (if (string= (repository-name repository) "cl-repo-lk-u")
                            (error 'cl-oci-client/conditions:not-found-error
                                   :url (format nil "https://fake.test/v2/~a/manifests/~a"
                                                repository reference))
                            (fake-install url repository reference :type type)))))
          (let ((error (sync-error dir)))
            (ok (null error) (format nil "the sync passes: ~a" error))))
        (ok (equal '(("cl-repo-lk-u" . "1.0")) (closure-client-packages '("cl-repo-lk-u")))
            "lk-u still loads from the client's tree")))))

;;; Feature-gated dependencies for another Lisp (#469). The project needs
;;; lk-e on a Lisp with :cl-repo-fakelisp ("fakelisp/1.0", whose features
;;; the stub reports) and lk-s elsewhere, the running Lisp included.

(defvar *feature-asks* 0)

(defparameter *gated-deps*
  '("cl-repo-lk-a"
    (:feature :cl-repo-fakelisp "cl-repo-lk-e")
    (:feature (:not :cl-repo-fakelisp) "cl-repo-lk-s")))

(defun fake-lisp-features (spec)
  (incf *feature-asks*)
  (let ((family (cl-repository-client/target-lisps:lisp-spec-family spec))
        ;; UIOP asks *FEATURES* for the system at run time
        (os (intersection '(:unix :darwin :linux :windows :os-unix :os-macosx :os-windows) *features*)))
    (cond ((string= family "fakelisp")
           `(:features (:cl-repo-fakelisp :common-lisp ,@os)
             :systems ("asdf" "cl-repo-fakelisp-ffi" "uiop")
             :packages ("COMMON-LISP" "CL" "CL-REPO-FAKELISP-GRAY")))
          ((string= family "otherlisp")
           `(:features (:common-lisp ,@os) :systems ("asdf" "uiop") :packages ("COMMON-LISP" "CL")))
          (t (error 'cl-repository-client/target-lisps:lisp-features-unavailable
                    :lisp spec :reason "no such Lisp in the test")))))

(defun call-with-fake-lisp (dir thunk)
  (let ((*spec* (append *spec* '(("cl-repo-lk-s" ("1.0")) ("cl-repo-lk-e" ("1.0")))))
        (*fake-systems* (append *fake-systems* '("cl-repo-lk-s" "cl-repo-lk-e")))
        (*feature-asks* 0)
        (cl-repository-client/target-lisps:*lisp-probe-function* #'fake-lisp-features)
        (cl-repository-client/target-lisps:*lisp-features-directory*
          (merge-pathnames "lisp-features/" (uiop:pathname-parent-directory-pathname dir))))
    (cl-repository-client/target-lisps:clear-lisp-features-cache)
    (unwind-protect
         (progn (write-asd dir *gated-deps*)
           (funcall thunk))
      (forget-systems)
      (cl-repository-client/target-lisps:clear-lisp-features-cache))))

(defmacro with-fake-lisp ((dir) &body body)
  `(with-fake-registry (,dir)
     (call-with-fake-lisp ,dir (lambda () ,@body))))

(defun lock-lisps (dir system)
  (let ((entry (lock-entry-of dir system)))
    (and entry (cl-repository-client/lockfile:lockfile-entry-lisps entry))))

(defun recorded-lisps (dir)
  (let ((record (cl-repository-client/lockfile:read-lockfile-lisps
                 (merge-pathnames "cl-repo.lock" dir))))
    (if (listp record) (mapcar #'car record) record)))

(defun installed-p (calls name)
  (and (assoc name (calls-installs calls) :test #'string=) t))

(deftest issue-469-a-sync-for-the-running-lisp-is-unchanged
  "No --lisp: only the running Lisp's gated dependency, and a lock with no
   Lisps record and no :lisps entries, as before."
  (with-fake-lisp (dir)
    (let ((calls (sync dir :lisp :local)))
      (ok (installed-p calls "cl-repo-lk-s") "lk-s installed")
      (ng (installed-p calls "cl-repo-lk-e") "lk-e not")
      (ok (equal '("cl-repo-lk-a" "cl-repo-lk-b" "cl-repo-lk-s") (mapcar #'first (lock-of dir)))
          (format nil "lock: ~s" (lock-of dir)))
      (ok (eq :none (recorded-lisps dir)) "no Lisps record")
      (ok (notany (lambda (s) (lock-lisps dir s)) '("cl-repo-lk-a" "cl-repo-lk-s"))
          "no :lisps entries")
      (ok (zerop *feature-asks*) "no Lisp asked"))))

(deftest issue-469-a-sync-for-another-lisp-locks-what-its-features-select
  "--lisp fakelisp/1.0: the union of both Lisps' dependencies, each gated
   one marked with the Lisp that needs it; the lock is then current for
   either Lisp."
  (with-fake-lisp (dir)
    (let ((calls (sync dir :lisp "fakelisp/1.0"))
          (running (cl-repository-client/target-lisps:running-lisp-family)))
      (ok (installed-p calls "cl-repo-lk-e") "lk-e installed for fakelisp")
      (ok (installed-p calls "cl-repo-lk-s") "lk-s installed for the running Lisp")
      (ok (equal '("cl-repo-lk-a" "cl-repo-lk-b" "cl-repo-lk-e" "cl-repo-lk-s")
                 (mapcar #'first (lock-of dir)))
          (format nil "lock: ~s" (lock-of dir)))
      (ok (equal '("fakelisp") (lock-lisps dir "cl-repo-lk-e")) "lk-e is fakelisp's")
      (ok (equal (list running) (lock-lisps dir "cl-repo-lk-s")) "lk-s the running Lisp's")
      (ok (null (lock-lisps dir "cl-repo-lk-a")) "lk-a both")
      (ok (equal (list running "fakelisp") (recorded-lisps dir)) "both recorded")
      (ok (= 1 *feature-asks*) "fakelisp asked once")
      (ok (quiet-p (sync dir :lisp :local)) "current for the running Lisp")
      (ok (quiet-p (sync dir :lisp "fakelisp/1.0" :locked t)) "and for fakelisp"))))

(deftest issue-469-a-target-lisps-own-systems-are-present
  "A gated dependency on a system the target Lisp ships (miser-ffi on
   Miser; here cl-repo-fakelisp-ffi) is present for it: not installed, not
   locked, and its name kept in the Lisps record."
  (with-fake-lisp (dir)
    (write-asd dir (append *gated-deps* '((:feature :cl-repo-fakelisp "cl-repo-fakelisp-ffi"))))
    (let ((calls (sync dir :lisp "fakelisp/1.0")))
      (ok (null (sync-error dir)) "the sync passes")
      (ok (installed-p calls "cl-repo-lk-e") "lk-e installed for fakelisp")
      (ng (installed-p calls "cl-repo-fakelisp-ffi") "its own system not installed")
      (ng (lock-entry-of dir "cl-repo-fakelisp-ffi") "nor locked")
      (ok (member "cl-repo-fakelisp-ffi"
                  (cl-repository-client/target-lisps:target-systems
                   (find "fakelisp" (cl-repository-client/lockfile:read-lockfile-lisps
                                     (merge-pathnames "cl-repo.lock" dir))
                         :key #'first :test #'string=))
                  :test #'string=)
          "the record names it")
      (ok (quiet-p (sync dir :lisp "fakelisp/1.0" :locked t)) "the lock is current"))
    (ng (cl-repository-client/protected-systems:implementation-system-p "cl-repo-fakelisp-ffi")
        "outside the run: not the running Lisp's")))

(deftest issue-469-a-lock-resolved-without-the-target-lisp-is-not-current
  "A lock resolved for the running Lisp alone is not current for --lisp
   fakelisp: --locked says so; a plain sync resolves and adds lk-e."
  (with-fake-lisp (dir)
    (sync dir :lisp :local)
    (let ((e (handler-case (progn (sync dir :lisp "fakelisp/1.0" :locked t) nil)
               (lockfile-not-current (e) e))))
      (ok e "--locked fails")
      (ok (and e (search "not fakelisp" (princ-to-string e)))
          (format nil "and says why: ~a" e)))
    (let ((calls (sync dir :lisp "fakelisp/1.0")))
      (ok (resolved-p calls) "resolved")
      (ok (installed-p calls "cl-repo-lk-e") "lk-e installed")
      (ok (lock-entry-of dir "cl-repo-lk-e") "and locked"))))

(deftest issue-469-a-resolving-sync-keeps-the-lisps-the-lock-was-resolved-for
  "The .asd changes after a fakelisp sync; a sync for the running Lisp
   resolves again for both, from the features the lock recorded, without
   asking fakelisp."
  (with-fake-lisp (dir)
    (sync dir :lisp "fakelisp/1.0")
    (write-asd dir (reverse *gated-deps*))
    (cl-repository-client/target-lisps:clear-lisp-features-cache)
    (setf *feature-asks* 0)
    (progn
      (ok (lockfile-stale-reason dir) "the lock is stale")
      (sync dir :lisp :local)
      (ok (null (lockfile-stale-reason dir)) "and written again"))
    (ok (equal '("fakelisp") (lock-lisps dir "cl-repo-lk-e")) "lk-e still locked for fakelisp")
    (ok (member "fakelisp" (recorded-lisps dir) :test #'string=) "fakelisp still recorded")
    (ok (zerop *feature-asks*) "from the lock's record")))

(deftest issue-469-a-sync-from-the-lock-installs-this-runs-lisps-only
  "On a machine without the installs, a sync for the running Lisp from a
   lock for both installs lk-s and not lk-e; a fakelisp sync installs lk-e
   from the lock, resolving nothing."
  (with-fake-lisp (dir)
    (sync dir :lisp "fakelisp/1.0")
    ;; Empty the store populated by the target sync. The client's own
    ;; store starts empty and must stay free of the target-only package.
    (let ((cl-repository-client/target-lisps:*install-target*
            (second (cl-repository-client/target-lisps:run-targets "fakelisp/1.0"))))
      (dolist (name '("cl-repo-lk-e" "cl-repo-lk-s"))
        (uiop:delete-directory-tree
         (uiop:pathname-parent-directory-pathname (system-install-path name "1.0"))
         :validate t :if-does-not-exist :ignore)))
    (let ((calls (sync dir :lisp :local)))
      (ok (not (resolved-p calls)) "from the lock")
      (ok (installed-p calls "cl-repo-lk-s") "lk-s installed")
      (ng (installed-p calls "cl-repo-lk-e") "lk-e not"))
    (let ((calls (sync dir :lisp "fakelisp/1.0")))
      (ok (not (resolved-p calls)) "from the lock")
      (ok (installed-p calls "cl-repo-lk-e") "lk-e installed"))))

(deftest issue-469-test-with-lisp-syncs-for-that-lisp
  "`cl-repo test --lisp fakelisp/1.0`: the sync before the suite installs
   and locks fakelisp's dependencies. The test image is not started."
  (with-fake-lisp (dir)
    (setf *calls* (make-calls))
    (forget-systems)
    (let ((started '()))
      (with-stubs ((cl-repository-client/project::run-test-image
                    (lambda (command &rest args)
                      (declare (ignore args))
                      (push command started)
                      t)))
        (let ((cl-repository-client/project:*test-in-subprocess* t))
          (cmd-test :directory dir :lisp "fakelisp/1.0")))
      (ok (equal '("ros" "-L" "fakelisp/1.0") (subseq (first started) 0 3))
          (format nil "the image starts on fakelisp: ~s" started)))
    (ok (installed-p *calls* "cl-repo-lk-e") "lk-e installed")
    (ok (equal '("fakelisp") (lock-lisps dir "cl-repo-lk-e")) "and locked for fakelisp")))

;;; A client that only hosts (#630): it runs on one Lisp, projects belong to
;;; another (*PROJECT-LISP*, here fakelisp/1.0).

(defmacro with-hosted-client ((dir) &body body)
  `(with-fake-lisp (,dir)
     (let ((cl-repository-client/target-lisps:*project-lisp* "fakelisp/1.0"))
       ,@body)))

(deftest issue-630-a-hosted-client-locks-for-the-project-lisp-alone
  "The sync installs and locks what the project's Lisp selects, into the
   default store, and the lock names no Lisp: the file a client running on
   that Lisp writes."
  (with-hosted-client (dir)
    (let ((calls (sync dir)))
      (ok (installed-p calls "cl-repo-lk-e") "lk-e installed")
      (ng (installed-p calls "cl-repo-lk-s") "lk-s, the hosting Lisp's, not")
      (ok (equal '("cl-repo-lk-a" "cl-repo-lk-b" "cl-repo-lk-e") (mapcar #'first (lock-of dir)))
          (format nil "lock: ~s" (lock-of dir)))
      (ok (eq :none (recorded-lisps dir)) "no Lisps record")
      (ok (null (lock-lisps dir "cl-repo-lk-e")) "no :lisps entries")
      (ok (quiet-p (sync dir :locked t)) "the lock is current")
      (ok (quiet-p (sync dir :lisp :local :locked t)) "a bare --lisp is the project's Lisp"))))

(deftest issue-630-the-project-lisps-own-systems-are-present
  "A system the project's Lisp ships is neither installed nor locked."
  (with-hosted-client (dir)
    (write-asd dir (append *gated-deps* '((:feature :cl-repo-fakelisp "cl-repo-fakelisp-ffi"))))
    (let ((calls (sync dir)))
      (ok (null (sync-error dir)) "the sync passes")
      (ng (installed-p calls "cl-repo-fakelisp-ffi") "not installed")
      (ng (lock-entry-of dir "cl-repo-fakelisp-ffi") "nor locked"))))

(deftest issue-630-a-hosted-client-and-another-lisp
  "--lisp otherlisp/1.0: the union of the project's Lisp and that one; the
   hosting Lisp is in neither the lock nor its record."
  (with-hosted-client (dir)
    (sync dir :lisp "otherlisp/1.0")
    (ok (equal '("fakelisp" "otherlisp") (recorded-lisps dir))
        (format nil "~s" (recorded-lisps dir)))
    (ok (equal '("fakelisp") (lock-lisps dir "cl-repo-lk-e")))
    (ok (equal '("otherlisp") (lock-lisps dir "cl-repo-lk-s")))))

(deftest issue-630-a-hosted-client-tests-on-the-project-lisp
  "`cl-repo test` with no --lisp starts the project's Lisp through ros, also
   for a spec of the hosting Lisp's own family."
  (with-hosted-client (dir)
    (setf *calls* (make-calls))
    (forget-systems)
    (let ((started '()))
      (with-stubs ((cl-repository-client/project::run-test-image
                    (lambda (command &rest args)
                      (declare (ignore args))
                      (push command started)
                      t)))
        (let ((cl-repository-client/project:*test-in-subprocess* t))
          (cmd-test :directory dir)))
      (ok (equal '("ros" "-L" "fakelisp/1.0") (subseq (first started) 0 3))
          (format nil "~s" started)))
    (ng (cl-repository-client/target-lisps:running-lisp-p
         (string-downcase (symbol-name (uiop:implementation-type))))
        "no spec names the hosting Lisp: it runs no project code")
    (ok (equal "fakelisp" (nth-value 2 (cl-repository-client/platform-resolver:detect-local-platform)))
        "overlays are chosen for the project's Lisp")))

(deftest issue-630-a-project-lisp-that-cannot-be-asked-is-an-error
  "No guess from the hosting Lisp's features."
  (with-hosted-client (dir)
    (let ((cl-repository-client/target-lisps:*project-lisp* "nolisp/1.0"))
      (ok (signals (sync dir) 'cl-repository-client/target-lisps:lisp-features-unavailable)))))

(deftest issue-630-inferred-dependencies-are-the-project-lisps
  "ASDF reads the DEFPACKAGE of a package-inferred system's files with the
   hosting Lisp's features (rove: dissect off SBCL). The walk takes the
   project Lisp's reading of it."
  (with-hosted-client (dir)
    (write-text (merge-pathnames "cl-repo-lk-pi.asd" dir)
                "(defsystem \"cl-repo-lk-pi\" :class :package-inferred-system :depends-on (\"cl-repo-lk-pi/main\"))")
    (write-text (merge-pathnames "main.lisp" dir)
                (format nil "(defpackage :cl-repo-lk-pi/main (:use :cl)~%  ~
                             #+cl-repo-fakelisp (:import-from :cl-repo-lk-e)~%  ~
                             #+cl-repo-fakelisp (:import-from :cl-repo-fakelisp-gray)~%  ~
                             #-cl-repo-fakelisp (:import-from :cl-repo-lk-s))"))
    (asdf:load-asd (merge-pathnames "cl-repo-lk-pi.asd" dir))
    (unwind-protect
         (let* ((asdf/session:*asdf-session* nil) ; the test-op's session keeps what FIND-SYSTEM answered
                (closure (nth-value 2 (cl-repository-client/quickload::collect-missing-asdf-deps
                                       '("cl-repo-lk-pi/main")))))
           (ok (member "cl-repo-lk-e" closure :test #'string=) (format nil "~s" closure))
           (ng (member "cl-repo-lk-s" closure :test #'string=) "nothing of the hosting Lisp")
           (ng (member "cl-repo-fakelisp-gray" closure :test #'string=) "a package of the project's Lisp is no system"))
      (asdf:clear-system "cl-repo-lk-pi/main")
      (asdf:clear-system "cl-repo-lk-pi"))))

(deftest issue-630-a-lock-has-one-layout
  "The bytes of a lock do not depend on the pretty printer of the Lisp that
   writes it."
  (let ((digest (format nil "sha256:~64,,,'aa" "")))
    (ok (equal (format nil "((:system \"rove\" :version \"0.16.3\" :index-digest~%  ~
                            \"~a\"~%  :registry \"https://ghcr.io\")~% (:system \"b\" :version \"1\"))~%~
                            (:inputs~% ((\"ip-protocol.asd\"~%   \"~a\")))"
                       digest digest)
               (with-output-to-string (s)
                 (cl-repository-client/atomic-file:with-data-syntax
                   (prin1 `((:system "rove" :version "0.16.3" :index-digest ,digest
                             :registry "https://ghcr.io")
                            (:system "b" :version "1"))
                          s)
                   (terpri s)
                   (prin1 `(:inputs (("ip-protocol.asd" ,digest))) s)))))))

(deftest issue-469-install-with-lisp-walks-that-lisps-dependencies
  "`cl-repo install lk-g --lisp fakelisp/1.0`: lk-g's gated dependencies
   for both Lisps; without --lisp, the running Lisp's only. Run in DIR:
   install adds to the cl-repo.lock of the current directory."
  (with-fake-lisp (dir)
    (uiop:with-current-directory (dir)
      (let ((*spec* (append *spec* `(("cl-repo-lk-g" ("1.0" ,@(rest *gated-deps*))))))
            (*fake-systems* (append *fake-systems* '("cl-repo-lk-g"))))
        (setf *calls* (make-calls))
        (cl-repository-client/commands:cmd-install "cl-repo-lk-g" :dependencies t)
        (ok (installed-p *calls* "cl-repo-lk-s") "lk-s installed")
        (ng (installed-p *calls* "cl-repo-lk-e") "lk-e not, without --lisp")
        (forget-systems)
        (asdf:clear-system "cl-repo-lk-g")
        (setf *calls* (make-calls))
        (cl-repository-client/commands:cmd-install "cl-repo-lk-g" :dependencies t
                                                                  :lisp "fakelisp/1.0")
        (ok (installed-p *calls* "cl-repo-lk-e") "lk-e installed with --lisp")
        (asdf:clear-system "cl-repo-lk-g")))))

(deftest issue-469-target-lisps
  "Gates hold when one target's features satisfy them; package configs
   list the union; `ros -L` names the Lisp of `cl-repo run`; features are
   asked once and kept per versioned Lisp; a Lisp that cannot be asked
   signals, and USE-RUNNING-LISP resolves for the running Lisp."
  (let ((cl-repository-client/target-lisps:*target-lisps*
          (list (cl-repository-client/target-lisps:make-target "a" '(:x))
                (cl-repository-client/target-lisps:make-target "b" '(:y)))))
    (ok (cl-repository-client/target-lisps:dependency-feature-p :y))
    (ok (cl-repository-client/target-lisps:dependency-feature-p '(:not :x)) "b lacks :x")
    (ng (cl-repository-client/target-lisps:dependency-feature-p :z))
    (ok (equal '("p" "s" "q" "r")
               (cl-repository-client/target-lisps:target-dependencies
                '((:feature :x "p") (:feature :y "q") (:feature (:not :x) "r") "s")))))
  (ok (equal "ecl/26.5.5" (cl-repository-client/target-lisps:command-roswell-lisp
                           '("ros" "-L" "ecl/26.5.5" "+Q" "run"))))
  (ok (null (cl-repository-client/target-lisps:command-roswell-lisp '("ros" "run" "--" "-L" "x"))))
  (ok (null (cl-repository-client/target-lisps:command-roswell-lisp '("sbcl" "-L" "x"))))
  (let* ((root (uiop:ensure-directory-pathname
                (format nil "~a/cl-repo-469-~36r/" (uiop:temporary-directory)
                        (random (expt 36 8) (make-random-state t)))))
         (*feature-asks* 0)
         (cl-repository-client/target-lisps:*lisp-probe-function* #'fake-lisp-features)
         (cl-repository-client/target-lisps:*lisp-features-directory* root))
    (unwind-protect
         (progn
           (cl-repository-client/target-lisps:clear-lisp-features-cache)
           (ok (equal (let ((*feature-asks* 0)) (getf (fake-lisp-features "fakelisp/1.0") :features))
                      (cl-repository-client/target-lisps:lisp-features "fakelisp/1.0")))
           (cl-repository-client/target-lisps:lisp-features "fakelisp/1.0")
           (cl-repository-client/target-lisps:clear-lisp-features-cache)
           (cl-repository-client/target-lisps:lisp-features "fakelisp/1.0")
           (ok (= 1 *feature-asks*) "asked once: then the process, then the disk")
           (cl-repository-client/target-lisps:lisp-features "fakelisp")
           (cl-repository-client/target-lisps:clear-lisp-features-cache)
           (cl-repository-client/target-lisps:lisp-features "fakelisp")
           (ok (= 3 *feature-asks*) "no version: not kept on disk")
           (ok (signals (cl-repository-client/target-lisps:run-targets "nolisp/1.0")
                        'cl-repository-client/target-lisps:lisp-features-unavailable))
           (ok (equal (list (cl-repository-client/target-lisps:running-lisp-family))
                      (mapcar #'car
                              (handler-bind ((cl-repository-client/target-lisps:lisp-features-unavailable
                                               (lambda (c)
                                                 (declare (ignore c))
                                                 (invoke-restart 'cl-repository-client/target-lisps:use-running-lisp))))
                                (cl-repository-client/target-lisps:run-targets "nolisp/1.0"))))
               "USE-RUNNING-LISP: the running Lisp alone"))
      (cl-repository-client/target-lisps:clear-lisp-features-cache)
      (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))

(deftest issue-306-target-sync-keeps-the-host-store-intact
  (with-fake-lisp (dir)
    (let* ((arch (if (equal "amd64" (cl-repository-client/platform-resolver:detect-local-arch))
                     :arm64 :x86-64))
           (cl-repository-client/target-lisps:*lisp-probe-function*
             (lambda (spec)
               (let ((probe (fake-lisp-features spec)))
                 (list :features (list* :linux arch (getf probe :features))
                       :systems (getf probe :systems)))))
           (local (system-install-path "cl-repo-lk-a" "1.0"))
           (other nil))
      (sync dir :lisp :local)
      (with-stubs ((cl-repository-client/installer:install-system
                    (lambda (url repo tag &rest keys)
                      (when (equal (repository-name repo) "cl-repo-lk-a")
                        (setf other (system-install-path "cl-repo-lk-a" tag)))
                      (apply #'fake-install url repo tag keys))))
        (sync dir :lisp "fakelisp/1.0"))
      (ok (and other (probe-file other) (not (uiop:pathname-equal other local)))
          "the target has its own install of the same package version")
      (ok (probe-file local) "the running Lisp keeps its original copy")
      (ok (quiet-p (sync dir :lisp "fakelisp/1.0" :locked t)) "reuse the target store")
      (ok (quiet-p (sync dir :lisp :local :locked t)) "reuse the local store"))))

(deftest issue-472-read-dependencies-for-each-target
  (with-fake-lisp (dir)
    (with-open-file (out (merge-pathnames (format nil "~a.asd" *project*) dir)
                         :direction :output :if-exists :supersede)
      (format out "(defsystem ~s :depends-on (\"cl-repo-lk-a\" ~
                   #+cl-repo-fakelisp (:version :cl-repo-lk-e \"1.0\") ~
                   #-cl-repo-fakelisp \"cl-repo-lk-s\" ~
                   #+cl-repo-fakelisp (:feature (:not :cl-repo-fakelisp) \"never\")))~%" *project*))
    (let ((calls (sync dir :lisp "fakelisp/1.0")))
      (ok (installed-p calls "cl-repo-lk-e") "the other Lisp sees its positive branch")
      (ok (installed-p calls "cl-repo-lk-s") "the client sees its negative branch")
      (ok (equal '("fakelisp") (lock-lisps dir "cl-repo-lk-e")))
      (ok (equal (list (cl-repository-client/target-lisps:running-lisp-family))
                 (lock-lisps dir "cl-repo-lk-s")))
      (ng (lock-entry-of dir "never") "nested gates must hold on the same Lisp")
      (ok (quiet-p (sync dir :lisp "fakelisp/1.0" :locked t))))))

(deftest issue-472-install-selects-the-target-lisp-on-the-same-machine
  (let* ((local (system-install-path "demo" "1.0"))
         (cl-repository-client/target-lisps:*install-target*
           (cl-repository-client/target-lisps:make-target "fakelisp" *features*)))
    (ng (uiop:pathname-equal local (system-install-path "demo" "1.0")))
    (with-stubs ((cl-oci-client/pull:pull-manifest-raw
                  (lambda (&rest args)
                    (declare (ignore args))
                    (values "{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[]}"
                            200 (make-hash-table :test #'equal))))
                 (cl-repository-client/platform-resolver:resolve-manifests
                  (lambda (index &key implementation &allow-other-keys)
                    (declare (ignore index))
                    (throw 'selected implementation))))
      (ok (equal "fakelisp"
                 (catch 'selected
                   (cl-repository-client/installer:install-system "https://fake.test" "ns/demo" "1.0")))))))

(deftest issue-472-read-conditionals-in-an-installed-dependency
  (with-fake-lisp (dir)
    (write-asd dir '("cl-repo-lk-a"))
    (with-stubs ((cl-repository-client/installer:install-system
                  (lambda (url repo tag &rest keys)
                    (prog1 (apply #'fake-install url repo tag keys)
                      (when (equal (repository-name repo) "cl-repo-lk-a")
                        (with-open-file (out (merge-pathnames "cl-repo-lk-a.asd"
                                                              (system-install-path "cl-repo-lk-a" tag))
                                             :direction :output :if-exists :supersede)
                          (format out "(defsystem \"cl-repo-lk-a\" :version ~s :depends-on ~
                                       (\"cl-repo-lk-b\" #+cl-repo-fakelisp \"cl-repo-lk-e\"))~%" tag)))))))
      (let ((calls (sync dir :lisp "fakelisp/1.0")))
        (ok (installed-p calls "cl-repo-lk-e"))
        (ok (equal '("fakelisp") (lock-lisps dir "cl-repo-lk-e")))
        (ok (quiet-p (sync dir :lisp "fakelisp/1.0" :locked t)))))))

(deftest issue-577-builtin-systems-from-lisp-home
  "The running SBCL's contribs come from process-protocol:lisp-home, not
   SBCL_HOME: the saved image's home is set by use-lisp-runtime."
  #+sbcl
  (if (not (process-protocol:lisp-home))
      (skip "this SBCL has no home with contribs")
      (with-fixture (put environment)
        (funcall put "SBCL_HOME" "")
        (let ((systems (cl-repository-client/target-lisps:target-systems
                        (cl-repository-client/target-lisps:running-target t))))
          (ok (member "sb-cover" systems :test #'string=) (format nil "~s" systems))
          (ok (member "asdf" systems :test #'string=)))))
  #-sbcl (skip "SBCL contribs"))

;;; A target platform and the exported closure (#657). lk-s is for SBCL and the
;;; other Lisps of this machine, lk-e for a Lisp in a browser.

(defparameter *target-deps*
  '("cl-repo-lk-a"
    (:feature (:and :miser :emscripten :wasm32) "cl-repo-lk-e")
    (:feature (:not :emscripten) "cl-repo-lk-s")))

(defparameter *wasm* "emscripten/wasm32")

(defmacro with-target-project ((dir) &body body)
  `(with-fake-lisp (,dir)
     (write-asd ,dir *target-deps*)
     ,@body))

(defun call-with-native-package (name thunk)
  "THUNK, with a package NAME whose .asd has an asdf-native component."
  (with-stubs ((cl-repository-client/installer:install-system
                (lambda (url repo tag &rest keys)
                  (let ((result (apply #'fake-install url repo tag keys)))
                    (when (equal name (repository-name repo))
                      (write-text (merge-pathnames (format nil "~a.asd" name)
                                                   (system-install-path name tag))
                                  (format nil "(defsystem ~s :version ~s :components ((:module \"m\" :components ((:native-library \"z\")))))"
                                          name tag)))
                    result))))
    (funcall thunk)))

(deftest issue-657-a-target-resolves-for-that-platform-alone
  (with-target-project (dir)
    (let ((calls (sync dir :target *wasm*)))
      (ok (installed-p calls "cl-repo-lk-e") "what the target's features ask for")
      (ng (installed-p calls "cl-repo-lk-s") "and nothing for this machine's Lisp")
      (ok (equal '("miser-emscripten-wasm32") (recorded-lisps dir)))
      (ok (zerop *feature-asks*) "no Lisp is asked")
      (ok (quiet-p (sync dir :target *wasm* :locked t)) "the lock is current for it")
      (ok (signals (sync dir :lisp :local :locked t) 'lockfile-not-current)
          "and not for the running Lisp"))))

(deftest issue-657-one-lock-for-this-machine-and-a-target
  (with-target-project (dir)
    (sync dir :lisp :local)
    (sync dir :target *wasm*)
    (let ((running (cl-repository-client/target-lisps:running-lisp-family)))
      (ok (equal '("miser-emscripten-wasm32") (lock-lisps dir "cl-repo-lk-e")))
      (ok (equal (list running) (lock-lisps dir "cl-repo-lk-s")))
      (ok (null (lock-lisps dir "cl-repo-lk-a")) "both"))
    (ok (quiet-p (sync dir :lisp :local :locked t)))
    (ok (quiet-p (sync dir :target *wasm* :locked t)))))

(deftest issue-657-a-target-has-its-own-store
  (with-target-project (dir)
    (let ((cl-repository-client/target-lisps:*install-target*
            (cl-repository-client/target-lisps:platform-target *wasm*)))
      (ok (search "/targets/emscripten-wasm32-miser/systems/"
                  (namestring (system-install-path "cl-repo-lk-a" "1.0"))))
      (ok (equal '("emscripten" "wasm32" "miser")
                 (multiple-value-list (cl-repository-client/installer::install-platform)))))))

(deftest issue-657-unknown-targets
  (with-target-project (dir)
    (ok (signals (sync dir :target "emscripten/amd64")
                 'cl-repository-client/target-lisps:unknown-target))
    (ok (signals (sync dir :target *wasm* :lisp "ccl-bin/1.14")
                 'cl-repository-client/target-lisps:unknown-target))
    (ok (equal "ecl" (cl-repository-client/target-lisps:target-lisp
                      (cl-repository-client/target-lisps:platform-target *wasm* "ecl/26.5.5"))))))

(deftest issue-657-a-package-with-natives-is-refused
  (with-target-project (dir)
    (call-with-native-package
     "cl-repo-lk-b"
     (lambda ()
       (let ((condition (handler-case (progn (sync dir :target *wasm*) nil)
                          (cl-repository-client/source-export:target-natives-missing (c) c)))
             (export (merge-pathnames "../export/" dir)))
         (ok condition "no overlay for the target")
         (ok (equal '("cl-repo-lk-b" "2.0")
                    (butlast (first (cl-repository-client/source-export:target-natives-missing-packages
                                     condition)))))
         (ok (search "cl-repo-lk-b 2.0: system cl-repo-lk-b builds the native component z"
                     (princ-to-string condition)))
         (ok (signals (sync dir :target *wasm* :export export)
                      'cl-repository-client/source-export:target-natives-missing))
         (ng (probe-file export) "nothing is exported")
         (handler-bind ((cl-repository-client/source-export:target-natives-missing #'continue))
           (sync dir :target *wasm* :export export))
         (ok (probe-file (merge-pathnames "cl-repo-lk-b/cl-repo-lk-b.asd" export))
             "CONTINUE takes its Lisp sources")
         (ok (sync dir :lisp :local) "this machine's sync does not care"))))))

(deftest issue-657-a-package-with-overlays-for-other-platforms-is-refused
  (with-target-project (dir)
    (with-stubs ((cl-repository-client/installer:install-system
                  (lambda (url repo tag &rest keys)
                    (let ((result (apply #'fake-install url repo tag keys)))
                      (when (equal "cl-repo-lk-a" (repository-name repo))
                        (cl-repository-client/installer::record-missing-overlay
                         (system-install-path "cl-repo-lk-a" tag)
                         (make-instance 'cl-oci/image-index:image-index
                                        :manifests
                                        (list (make-instance
                                               'cl-oci/descriptor:descriptor
                                               :media-type "m" :size 1 :digest "sha256:00"
                                               :platform (make-instance 'cl-oci/platform:platform
                                                                        :os "linux" :architecture "amd64"))))
                         '() "emscripten" "wasm32"))
                      result))))
      (ok (search "cl-repo-lk-a 1.0: it has overlays for linux/amd64"
                  (handler-case (progn (sync dir :target *wasm*) "")
                    (cl-repository-client/source-export:target-natives-missing (c)
                      (princ-to-string c))))))))

(deftest issue-657-native-components-follow-the-features
  (let ((form '(defsystem "x" :components
                ((:file "a") (:native-library "z" :if-feature (:not :emscripten))))))
    (let ((*features* '(:emscripten)))
      (ng (cl-repository-client/source-export:native-component-p form)))
    (let ((*features* '()))
      (ok (equal "z" (cl-repository-client/source-export:native-component-p form))))))

(deftest issue-657-the-closure-as-a-directory
  (with-target-project (dir)
    (let* ((export (merge-pathnames "../out/systems/" dir))
           (record (merge-pathnames "closure.sexp" export)))
      ;; a test system's dependency is no part of a build
      (write-text (merge-pathnames (format nil "~a.asd" *project*) dir)
                  (format nil "(defsystem ~s :depends-on ~s)~%(defsystem \"~a/tests\" :depends-on (\"cl-repo-lk-c\"))~%"
                          *project* *target-deps* *project*))
      (sync dir :target *wasm* :export export)
      (let ((plist (cl-repository-client/atomic-file:read-sexp-file record)))
        (ok (equal '("cl-repo-lk-a" "cl-repo-lk-b" "cl-repo-lk-e")
                   (mapcar (lambda (p) (getf p :name)) (getf plist :packages))))
        (ok (equal (list *wasm* "miser" (list *project*))
                   (list (getf plist :target) (getf plist :lisp) (getf plist :roots))))
        (ok (equal (list "2.0" (fake-digest "cl-repo-lk-b" "2.0"))
                   (let ((b (second (getf plist :packages))))
                     (list (getf b :version) (getf b :digest))))))
      (ok (probe-file (merge-pathnames "cl-repo-lk-a/cl-repo-lk-a.asd" export)))
      (ng (probe-file (merge-pathnames "cl-repo-lk-a/.cl-repo-digest" export)))
      (ng (search (namestring (uiop:truename* dir)) (uiop:read-file-string record))
          "no path of this machine")
      (let ((mine (merge-pathnames "cl-repo-lk-a/mark" export)))
        (write-text mine "x")
        (sync dir :target *wasm* :export export)
        (ok (probe-file mine) "the same packages: left as it is")
        (sync dir :lisp :local :export export)
        (ng (probe-file mine) "another closure replaces it")
        (ok (probe-file (merge-pathnames "cl-repo-lk-s/cl-repo-lk-s.asd" export)))
        (ng (probe-file (merge-pathnames "cl-repo-lk-e/" export))))
      (write-text (merge-pathnames "notes.txt" export) "mine")
      (ok (signals (sync dir :target *wasm* :export export)
                   'cl-repository-client/source-export:export-directory-in-use))
      (ok (probe-file (merge-pathnames "cl-repo-lk-s/cl-repo-lk-s.asd" export))
          "nothing of it is touched"))))

(deftest issue-657-one-tree-defines-a-system-once
  (with-target-project (dir)
    (let ((export (merge-pathnames "../out/" dir)))
      (sync dir :target *wasm*)
      (let* ((cl-repository-client/target-lisps:*install-target*
               (cl-repository-client/target-lisps:platform-target *wasm*))
             (a (system-install-path "cl-repo-lk-a" "1.0")))
        (write-text (merge-pathnames "cl-repo-lk-b.asd" a)
                    "(defsystem \"cl-repo-lk-b\" :version \"2.0\")")
        (write-text (merge-pathnames "cl-repo-lk-extra.asd" a)
                    "(defsystem \"cl-repo-lk-extra\" :version \"0.1\")"))
      (sync dir :target *wasm* :locked t :export export)
      (ok (probe-file (merge-pathnames "cl-repo-lk-b/cl-repo-lk-b.asd" export)))
      (ng (probe-file (merge-pathnames "cl-repo-lk-a/cl-repo-lk-b.asd" export))
          "a system with a package of its own comes from there alone")
      (ok (probe-file (merge-pathnames "cl-repo-lk-a/cl-repo-lk-extra.asd" export))
          "another stays"))))
