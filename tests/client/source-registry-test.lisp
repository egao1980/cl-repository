(defpackage :cl-repository-client/tests/source-registry-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-store)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/asdf-integration
                #:configure-asdf-source-registry #:note-installed-system
                #:registry-search #:*full-scans* #:*incremental-registry* #:*locked-versions*)
  (:import-from :cl-repository-client/installer
                #:make-install-result #:install-result-name #:install-truename)
  (:import-from :cl-repository-client/quickload #:ensure-systems)
  ;; the fake and scripted registries of the sync tests
  (:import-from :cl-repository-client/tests/sync-lock-test
                #:*spec* #:*fake-systems* #:with-fake-registry #:with-stubs
                #:scripted-image #:scripted-request #:write-tree
                #:*real-install-system* #:*real-pull-manifest-raw*))
(in-package :cl-repository-client/tests/source-registry-test)

;;; #299: every install scanned the whole store again (a full
;;; INITIALIZE-SOURCE-REGISTRY of the systems :tree), so a sync of n
;;; packages made O(n) full scans: 2998 s for the Windows meta E2E. An
;;; install into a new directory is now registered alone, with the answer a
;;; full scan gives, and the batch scans in full only when it must.

(defparameter *root-package* "cl-repo-ir-root")

(defparameter *packages*
  (loop for i from 1 to 12 collect (format nil "cl-repo-ir-p~2,'0d" i)))

(defun asd-text (name version &optional depends-on)
  (format nil "(defsystem ~s :version ~s :depends-on ~s)" name version depends-on))

(defun package-files (name)
  "The files of NAME's image. Two packages carry the same test system, as
   lack, lack-util and lack-component all carry lack-test.asd."
  (append (list (cons (format nil "~a.asd" name)
                      (asd-text name "1.0" (and (string= name *root-package*) *packages*))))
          (when (member name '("cl-repo-ir-p03" "cl-repo-ir-p07") :test #'string=)
            (list (cons "cl-repo-ir-shared-tests.asd"
                        (asd-text "cl-repo-ir-shared-tests" "1.0"))))))

(defun all-names ()
  (list* *root-package* "cl-repo-ir-shared-tests" *packages*))

(defun registry-answers (names)
  "NAME → the truename of the .asd a fresh image loads for NAME."
  (mapcar (lambda (name)
            (let ((file (registry-search name)))
              (cons name (and file (namestring (install-truename file))))))
          names))

(defun call-with-scripted-store (fn)
  "Call FN in a fake registry whose installs are real: each package of
   *PACKAGES* and *ROOT-PACKAGE* (which needs them all) is an image the
   scripted registry serves at 1.0."
  (let ((*spec* (cons (list *root-package* (cons "1.0" *packages*))
                      (mapcar (lambda (p) (list p (list "1.0"))) *packages*)))
        (*fake-systems* (list* "cl-repo-ir-shared-tests" *root-package* *packages*))
        (routes (loop for name in (cons *root-package* *packages*)
                      append (nth-value 1 (scripted-image name "1.0" (package-files name))))))
    (with-fake-registry (dir)
      (declare (ignore dir))
      (with-stubs ((cl-repository-client/installer:install-system *real-install-system*)
                   (cl-oci-client/pull:pull-manifest-raw *real-pull-manifest-raw*)
                   (cl-oci-client/registry:registry-request
                    (lambda (&rest args)
                      (apply (scripted-request routes (list nil)) args))))
        ;; no cl-repo.lock in the directory the tests run in
        (let ((cl-repository-client/quickload::*install-recorder* (constantly nil)))
          (funcall fn))))))

(defun install-batch ()
  "ENSURE-SYSTEMS of *ROOT-PACKAGE*, one batch of 13 installs. → (values
   (name . found-right-after-its-install) for each install, the number of
   full INITIALIZE-SOURCE-REGISTRY calls, the registry's answers after the
   batch, and those of a full scan after it)."
  (let ((found '())
        (scans 0)
        (note (fdefinition 'note-installed-system))
        (initialize (fdefinition 'asdf:initialize-source-registry)))
    (with-stubs ((note-installed-system
                  (lambda (result)
                    (prog1 (funcall note result)
                      ;; before the batch ends: the next install has not started.
                      ;; Inside an ASDF session (the test-op running this
                      ;; suite) FIND-SYSTEM remembers the NIL of a lookup
                      ;; before the install; ENSURE-SYSTEM-DEPENDENCIES clears
                      ;; its targets for that reason, and so does this check.
                      (let ((name (install-result-name result)))
                        (asdf:clear-system name)
                        (push (cons name (and (registry-search name)
                                              (asdf:find-system name nil)
                                              t))
                              found)))))
                 (asdf:initialize-source-registry
                  (lambda (&rest args)
                    (incf scans)
                    (apply initialize args))))
      (ensure-systems (list *root-package*)))
    (let ((after (registry-answers (all-names))))
      (configure-asdf-source-registry)
      (values (nreverse found) scans after (registry-answers (all-names))))))

(deftest issue-299-each-install-is-findable-before-the-batch-ends
  (call-with-scripted-store
   (lambda ()
     (multiple-value-bind (found scans after full) (install-batch)
       (declare (ignore scans))
       (ok (= 13 (length found)) "one batch installed the root and its 12 dependencies")
       (ok (every #'cdr found)
           (format nil "each found by FIND-SYSTEM right after its own install: ~s"
                   (remove-if #'cdr found)))
       (ok (every #'cdr after) "every system resolves after the batch")
       (ok (equal after full) "the same answers as a full scan of the store")))))

(deftest issue-299-full-scans-per-batch-are-constant
  (call-with-scripted-store
   (lambda ()
     (multiple-value-bind (found scans) (install-batch)
       ;; the image's registry is not one this client scanned: the first
       ;; install scans it; the two packages that both carry
       ;; cl-repo-ir-shared-tests.asd leave a name order to settle
       (ok (= 13 (length found)))
       (ok (<= scans 2)
           (format nil "13 installs made ~d full scans" scans)))))
  (call-with-scripted-store
   (lambda ()
     (let ((*incremental-registry* nil))
       (multiple-value-bind (found scans) (install-batch)
         (ok (= 13 (length found)))
         (ok (> scans 13)
             (format nil "without incremental registration, one scan per install: ~d" scans)))))))

;;; Two installed versions and a lock pin: the preference tree of the
;;; locked version comes before the root's :tree. A fresh package that
;;; carries its own copy of the system must not change the answer.

(defmacro with-temp-store ((root) &body body)
  `(with-asdf-state ()
     (with-fixture (,root scratch-store)
       (let ((cl-repository-client/installer::*systems-root* ,root))
         ,@body))))

(defun x-files (version)
  (list (cons "cl-repo-ir-x.asd" (asd-text "cl-repo-ir-x" version))))

(defun carrier-files (name)
  "NAME's image, which also carries a copy of cl-repo-ir-x 3.0."
  (list (cons (format nil "~a.asd" name) (asd-text name "1.0"))
        (cons "cl-repo-ir-x.asd" (asd-text "cl-repo-ir-x" "3.0"))))

(defun installed-version (file)
  (and file (car (last (pathname-directory file)))))

(deftest issue-299-incremental-keeps-the-preferred-version
  (loop for (lock expected) in '(("1.0" "1.0") (nil "2.0"))
        do (loop for carrier in '("cl-repo-ir-z" "cl-repo-ir-a") ; after x, and before it
                 do (with-temp-store (root)
                      (write-tree "cl-repo-ir-x" "1.0" (x-files "1.0"))
                      (write-tree "cl-repo-ir-x" "2.0" (x-files "2.0"))
                      (let ((*locked-versions* (and lock (list (cons "cl-repo-ir-x" lock))))
                            (case (format nil "lock ~a, carrier ~a" lock carrier)))
                        (configure-asdf-source-registry)
                        (let* ((dir (write-tree carrier "1.0" (carrier-files carrier)))
                               (how (note-installed-system
                                     (make-install-result :path dir :name carrier :version "1.0"
                                                          :fresh t)))
                               (incremental (registry-answers (list "cl-repo-ir-x" carrier))))
                          (ok (eq :incremental how) (format nil "~a: registered alone" case))
                          (ok (equal expected (installed-version
                                               (cdr (assoc "cl-repo-ir-x" incremental
                                                           :test #'string=))))
                              (format nil "~a: cl-repo-ir-x resolves to ~a" case expected))
                          (configure-asdf-source-registry)
                          (ok (equal incremental
                                     (registry-answers (list "cl-repo-ir-x" carrier)))
                              (format nil "~a: what a full scan gives" case))))))))

(deftest issue-299-a-second-version-is-scanned-in-full
  "A package installed next to another version of itself can change which
   version the preference tree names: that takes a full scan."
  (with-temp-store (root)
    (write-tree "cl-repo-ir-x" "1.0" (x-files "1.0"))
    (let ((*locked-versions* (list (cons "cl-repo-ir-x" "1.0"))))
      (configure-asdf-source-registry)
      (let* ((before *full-scans*)
             (dir (write-tree "cl-repo-ir-x" "2.0" (x-files "2.0")))
             (how (note-installed-system
                   (make-install-result :path dir :name "cl-repo-ir-x" :version "2.0" :fresh t))))
        (ok (eq :full how))
        (ok (= (1+ before) *full-scans*))
        (ok (equal "1.0" (installed-version (registry-search "cl-repo-ir-x")))
            "the locked version")))))

(deftest issue-299-a-reinstall-is-scanned-in-full
  (with-temp-store (root)
    (configure-asdf-source-registry)
    (let ((dir (write-tree "cl-repo-ir-z" "1.0" (carrier-files "cl-repo-ir-z"))))
      (ok (eq :full (note-installed-system
                     (make-install-result :path dir :name "cl-repo-ir-z" :version "1.0"
                                          :fresh nil))))
      (ok (registry-search "cl-repo-ir-z")))))

(deftest issue-550-an-unchanged-install-scans-nothing
  "A warm sync of a qlfile installed each entry again: the tree already was
   the image (INSTALL-RESULT-PRESENT), yet every entry scanned the whole
   store, 92% of a 215 s sync of cl-repository. A registry that already
   finds the package there is left alone; one that does not scans."
  (with-temp-store (root)
    (let ((dir (write-tree "cl-repo-ir-z" "1.0" (carrier-files "cl-repo-ir-z"))))
      (configure-asdf-source-registry)
      (let ((before *full-scans*))
        (ok (eq :present (note-installed-system
                          (make-install-result :path dir :name "cl-repo-ir-z" :version "1.0"
                                               :present t :fresh nil))))
        (ok (= before *full-scans*) "no scan"))
      (let ((other (write-tree "cl-repo-ir-y" "1.0" (list (cons "cl-repo-ir-y.asd"
                                                                (asd-text "cl-repo-ir-y" "1.0"))))))
        (ok (null (registry-search "cl-repo-ir-y")) "another process installed it after the scan")
        (ok (member (note-installed-system
                     (make-install-result :path other :name "cl-repo-ir-y" :version "1.0"
                                          :present t :fresh nil))
                    '(:incremental :full))
            "registered")
        (ok (registry-search "cl-repo-ir-y"))))))

(defun call-with-client-copy (fn)
  (let* ((*root-package* "demo-launcher-339")
         (*packages* (list "demo-dependency-339"))
         (dep (first *packages*)))
    (call-with-scripted-store
     (lambda ()
       (with-fixture (client cl-repository-test-support/fixtures:scratch-directory)
         (let ((asd (merge-pathnames (format nil "~a.asd" dep) client)))
           (with-open-file (out asd :direction :output)
             (write-string (asd-text dep "0.9") out))
           (unwind-protect
                (progn
                  (asdf:initialize-source-registry
                   (list :source-registry (list :tree client) :ignore-inherited-configuration))
                  (asdf:load-asd asd)
                  (setf (gethash dep cl-repo:*loaded-systems-snapshot*) t)
                  (funcall fn *root-package* dep))
             (asdf:clear-system dep)
             (asdf:clear-system *root-package*))))))))

(deftest install-closure-for-fresh-image
  (call-with-client-copy
   (lambda (root dep)
     (declare (ignore root))
     (let ((dir (cl-repo:system-install-path dep "1.0")))
       (ok (equal "0.9" (asdf:component-version (asdf:find-system dep))))
       (ensure-systems (list dep))
       (ng (probe-file dir) "normal installs respect the host copy")
       (ok (equal (list dep) (apply #'ensure-systems (list (list dep) :for-image :fresh))))
       (ok (probe-file (merge-pathnames "demo-dependency-339.asd" dir))))))
  (call-with-client-copy
   (lambda (root dep)
     (let* ((dir (write-tree root "1.0" (package-files root)))
            (dep-dir (cl-repo:system-install-path dep "1.0"))
            (options (list (list root) :for-image :fresh)))
       (multiple-value-bind (names form) (apply #'ensure-systems options)
         (ok (equal names (list root)))
         (ok (probe-file dep-dir) "complete the already installed root")
         (ok (eq :source-registry (first form)))
         (ok (member :ignore-inherited-configuration form))
         (with-stubs ((cl-repo:install-system
                       (lambda (&rest args) (error "Warm request fetched ~S" args))))
           (ok (equal form (nth-value 1 (apply #'ensure-systems options)))))
         (write-tree dep "2.0" (list (cons (format nil "~a.asd" dep) (asd-text dep "2.0"))))
         (asdf:clear-system dep)
         (asdf:clear-system root)
         (asdf:initialize-source-registry form)
         (ok (uiop:subpathp (asdf:system-source-file (asdf:find-system root)) (truename dir)))
         (ok (uiop:subpathp (asdf:system-source-file (asdf:find-system dep)) (truename dep-dir))
             "ignore other versions, even when added after resolution")
         (ok (equal "1.0" (asdf:component-version (asdf:find-system dep)))))))))

(deftest issue-645-the-dependencies-of-a-new-client
  (call-with-client-copy
   (lambda (root dep)
     (with-fixture (tree cl-repository-test-support/fixtures:scratch-directory)
       (flet ((names () (sort (mapcar (lambda (d) (car (last (pathname-directory d)))) (uiop:subdirectories tree))
                              #'string<))
              (package-directory (name) (format nil "~a-1.0" name)))
         (ok (= 2 (cl-repo:cmd-client-deps tree (list root))))
         (ok (equal (sort (list (package-directory root) (package-directory dep)) #'string<) (names))
             "complete, though this image runs a copy of the dependency; nothing else stays")
         (ok (probe-file (merge-pathnames (format nil "~a/~a.asd" (package-directory dep) dep) tree)))
         (ng (uiop:directory-exists-p (cl-repo:system-install-path root "1.0")) "not into the user's store")
         (ok (eql 0 (cl-repo:cmd-client-deps tree (list root))) "what is there stays")
         (let ((before (names)))
           (ok (signals (cl-repo:cmd-client-deps tree (list root "no-such-package-645"))))
           (ok (equal before (names)) "an error leaves no half-built store")))))))
