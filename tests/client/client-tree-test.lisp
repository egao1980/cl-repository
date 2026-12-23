(defpackage :cl-repository-client/tests/client-tree-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory)
  (:import-from :cl-repository-test-support #:with-asdf-state)
  (:import-from :cl-repository-client/client-tree
                #:release-directory-name
                #:client-tree-copies
                #:install-client-tree-search
                #:*client-tree-copies*)
  (:import-from :cl-repository-client/asdf-integration
                #:refresh-own-copies
                #:registry-search
                #:own-copies-form
                #:*own-copies*
                #:*locked-versions*))
(in-package :cl-repository-client/tests/client-tree-test)

;;; cl-repository#207: ~/.cl-repository-client holds NAME-VERSION/
;;; directories, and upgrades stage additively, so a dependency can be there
;;; in several versions. Registered as one (:tree DEST), ASDF took the first
;;; .asd in path order: the client ran http-backend-async 0.2.28 although
;;; 0.2.32 was there.

(deftest-parametrize release-directory-names-split
    ((leaf name version)
     ("http-backend-async-0.2.32" "http-backend-async" "0.2.32")
     ("cl-base64-3.1" "cl-base64" "3.1")
     ("cl-oci-0.27.42" "cl-oci" "0.27.42")
     ("alexandria-20240503-8514d8e" "alexandria" "20240503-8514d8e")
     ("cl-stack-ssl-3.5.9.4" "cl-stack-ssl" "3.5.9.4")
     ("x2d-lib-2d-1.0" "x2d-lib-2d" "1.0")
     ("no-version" nil nil)
     ("cl+ssl-e9de2ca650137bc92d1ac32224165354b3bd820d" nil nil))
  (ok (equal (list name version)
             (multiple-value-bind (n v) (release-directory-name leaf) (list n v)))
      leaf))

(defun %tmp ()
  (uiop:ensure-directory-pathname
   (format nil "~a/cl-repo-207-~36r/" (uiop:temporary-directory)
           (random (expt 36 6) (make-random-state t)))))

(defun %write-asd (dir name version)
  (ensure-directories-exist dir)
  (with-open-file (o (merge-pathnames (format nil "~a.asd" name) dir)
                     :direction :output :if-exists :supersede)
    (format o "(defsystem ~s :version ~s)~%(defsystem ~s :version ~s)~%"
            name version (format nil "~a/tests" name) version)))

(defun %registry (&rest dirs)
  (asdf:initialize-source-registry
   `(:source-registry ,@(mapcar (lambda (d) (list :tree (namestring d))) dirs)
                      :ignore-inherited-configuration)))

(defun %true (p) (and p (uiop:truename* p)))

(deftest a-numbered-name-splits-where-its-asd-is
  (let* ((tmp (%tmp))
         (dir (merge-pathnames "cl-repo-207-a-0.2.32/" tmp)))
    (unwind-protect
        (progn
          (ok (equal '("cl-repo" "207-a-0.2.32")
                     (multiple-value-list (release-directory-name "cl-repo-207-a-0.2.32")))
              "without a directory, the first split")
          (%write-asd dir "cl-repo-207-a" "0.2.32")
          (ok (equal '("cl-repo-207-a" "0.2.32")
                     (multiple-value-list (release-directory-name "cl-repo-207-a-0.2.32" dir)))
              "the directory's NAME.asd decides"))
      (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore))))

(defmacro with-client-tree ((dest &rest vars) &body body)
  "BODY with DEST a fresh client tree and the registry, the own-copies state
   and ASDF's search functions restored afterwards."
  `(with-asdf-state ()
     (with-fixture (,dest scratch-directory)
       (let* ((cl-repository-client/installer::*systems-root* (merge-pathnames "no-systems/" ,dest))
              (*locked-versions* '())
              (*own-copies* '())
              (*client-tree-copies* '())
              (asdf:*system-definition-search-functions*
                (copy-list asdf:*system-definition-search-functions*))
              ,@vars)
         ,@body))))

(deftest issue-207-the-newest-release-in-the-client-tree-wins
  (with-client-tree (dest)
    (let ((newest-a (merge-pathnames "cl-repo-207-a-0.2.32/" dest))
          (fresh-c (merge-pathnames "cl-repo-207-c-0.2.0/" dest)))
      (%write-asd (merge-pathnames "cl-repo-207-a-0.2.28/" dest) "cl-repo-207-a" "0.2.28")
      (%write-asd newest-a "cl-repo-207-a" "0.2.32")
      ;; Another package's bundled stale copy of c, met before c's own.
      (%write-asd (merge-pathnames "cl-repo-207-b-1.0/" dest) "cl-repo-207-b" "1.0")
      (%write-asd (merge-pathnames "cl-repo-207-b-1.0/" dest) "cl-repo-207-c" "0.1.0")
      (%write-asd fresh-c "cl-repo-207-c" "0.2.0")
      (%registry dest)
      (ok (uiop:subpathp (%true (asdf/source-registry:sysdef-source-registry-search "cl-repo-207-a"))
                         (%true (merge-pathnames "cl-repo-207-a-0.2.28/" dest)))
          "precondition: the plain :tree resolves the oldest release")
      (let ((copies (client-tree-copies dest)))
        (ok (equal '("cl-repo-207-a" "cl-repo-207-c") (mapcar #'car copies))
            "the shadowed systems are mapped, in name order")
        (ok (equal (%true (merge-pathnames "cl-repo-207-a.asd" newest-a))
                   (%true (cdr (assoc "cl-repo-207-a" copies :test #'string=)))))
        (ok (equal (%true (merge-pathnames "cl-repo-207-c.asd" fresh-c))
                   (%true (cdr (assoc "cl-repo-207-c" copies :test #'string=))))
            "a bundled stale copy gives way to the own release"))
      (testing "the launcher's search function"
        (install-client-tree-search dest)
        (asdf:clear-system "cl-repo-207-a")
        (ok (equal "0.2.32" (asdf:component-version (asdf:find-system "cl-repo-207-a"))))
        (ok (equal "0.2.32" (asdf:component-version (asdf:find-system "cl-repo-207-a/tests")))
            "a secondary system follows its primary"))
      (testing "the client: refresh-own-copies maps the client tree too"
        (refresh-own-copies (merge-pathnames "no-systems/" dest) '() dest)
        (ok (null *client-tree-copies*) "the launcher's mapping is superseded")
        (ok (not (member 'cl-repository-client/client-tree::client-tree-search
                         asdf:*system-definition-search-functions*)))
        (ok (equal (%true (merge-pathnames "cl-repo-207-a.asd" newest-a))
                   (%true (registry-search "cl-repo-207-a/tests"))))
        (let* ((form (read-from-string (own-copies-form)))
               (asdf:*system-definition-search-functions* '()))
          (eval form)
          (ok (equal (%true (merge-pathnames "cl-repo-207-a.asd" newest-a))
                     (%true (funcall (first asdf:*system-definition-search-functions*)
                                     "cl-repo-207-a")))
              "a fresh image gets the same mapping"))))))

(deftest issue-207-the-running-client-and-a-checkout-are-left-alone
  (with-client-tree (dest (project (%tmp)))
    (let ((client (merge-pathnames "cl-repo-207-cli-0.1.0/" dest)))
      (unwind-protect
          (progn
            (%write-asd client "cl-repo-207-cli" "0.1.0")
            (%write-asd (merge-pathnames "cl-repo-207-cli-0.2.0/" dest) "cl-repo-207-cli" "0.2.0")
            (%write-asd (merge-pathnames "cl-repo-207-a-0.2.28/" dest) "cl-repo-207-a" "0.2.28")
            (%write-asd (merge-pathnames "cl-repo-207-a-0.2.32/" dest) "cl-repo-207-a" "0.2.32")
            (%write-asd project "cl-repo-207-a" "0.3.0")
            ;; As cl-repo.ros registers it: the client's own directory first.
            (%registry client dest)
            (ok (equal '("cl-repo-207-a") (mapcar #'car (client-tree-copies dest :keep (list client))))
                "a system the running client's directory provides keeps that copy")
            (%registry project client dest)
            (ok (null (client-tree-copies dest :keep (list client)))
                "a project checkout still shadows the client tree"))
        (uiop:delete-directory-tree project :validate t :if-does-not-exist :ignore)))))

(deftest issue-214-published-client-prefers-its-dependencies
  (with-client-tree (dest)
    (with-fixture (put cl-repository-test-support/fixtures:environment)
      (let* ((client (merge-pathnames "cl-oci-0.34.26/" dest))
             (snapshot (merge-pathnames "client-dependencies.txt" client))
             (name "dep-214")
             (tested (merge-pathnames "dep-214-1.1/" dest))
             (later (merge-pathnames "dep-214-1.2/" dest))
             (asd (merge-pathnames "dep-214.asd" tested)))
        (%write-asd client "cl-oci" "0.34.26")
        (%write-asd (merge-pathnames "dep-214-1.0/" dest) name "1.0")
        (%write-asd tested name "1.1")
        (%write-asd later name "1.2")
        (funcall put "CL_REPOSITORY_CLIENT_DIR" (uiop:native-namestring client))
        (%registry client dest)
        (flet ((record (version)
                 (with-open-file (out snapshot :direction :output :if-exists :supersede)
                   (format out "~A ~A~%" name version))))
          (record "1.1")
          (let ((copies (install-client-tree-search dest :keep (list client))))
            (ok (equal (%true asd) (%true (cdr (assoc name copies :test #'equal))))))
          (refresh-own-copies (merge-pathnames "no-systems/" dest) nil dest)
          (ok (equal (%true asd) (%true (registry-search name))))
          (record "1.10")
          (let ((copies (client-tree-copies dest :keep (list client))))
            (ok (equal (%true (merge-pathnames "dep-214.asd" later))
                       (%true (cdr (assoc name copies :test #'equal))))
                "an absent version falls back to the newest present")))))))

(deftest issue-233-own-copies-do-not-redirect-a-pinned-primary
  "REFRESH-OWN-COPIES put OWN-COPY-SEARCH in front of PINNED-SYSTEM-SEARCH:
   a pinned primary that *OWN-COPIES* mapped elsewhere resolved to that file."
  (let* ((asdf:*system-definition-search-functions* asdf:*system-definition-search-functions*)
         (cl-oci-client/pin::*pinned* nil)
         (dir (uiop:ensure-directory-pathname
               (format nil "~a/cl-repo-233-~36r/" (uiop:temporary-directory) (random (expt 36 6)))))
         (other (merge-pathnames "rove.asd" dir))
         (pinned (asdf:system-source-file (asdf:registered-system "rove"))))
    (ensure-directories-exist dir)
    (with-open-file (o other :direction :output :if-exists :supersede) (write-line "" o))
    (unwind-protect
         (cl-oci-client/pin:with-loaded-systems-pinned (:warn-shadowing nil)
           (cl-repository-client/asdf-integration:refresh-own-copies
            (merge-pathnames "none/" dir) nil nil)
           (let ((cl-repository-client/asdf-integration::*own-copies*
                   (list (cons "rove" (namestring other)))))
             (ok (uiop:pathname-equal
                  pinned
                  (some (lambda (f) (let ((x (funcall f "rove"))) (and (pathnamep x) x)))
                        asdf:*system-definition-search-functions*))
                 "the pinned rove.asd answers, not the own copy")
             (ok (< (position 'cl-oci-client/pin::pinned-system-search
                              asdf:*system-definition-search-functions*)
                    (position 'cl-repository-client/asdf-integration::own-copy-search
                              asdf:*system-definition-search-functions*))
                 "the pin comes first")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest install-search-after-pin-places-the-function
  (let ((asdf:*system-definition-search-functions* (list 'a 'cl-oci-client/pin::pinned-system-search 'b 'f)))
    (cl-oci-client/pin:install-search-after-pin 'f)
    (ok (equal (list 'a 'cl-oci-client/pin::pinned-system-search 'f 'b)
               asdf:*system-definition-search-functions*)
        "right after the pin, once"))
  (let ((asdf:*system-definition-search-functions* (list 'a 'b)))
    (cl-oci-client/pin:install-search-after-pin 'f)
    (ok (equal '(f a b) asdf:*system-definition-search-functions*) "first without a pin")))

#+sbcl
(deftest issue-250-the-launcher-loads-client-tree-before-the-client
  "roswell/cl-repo.ros loads version-utils.lisp and client-tree.lisp as source
   in an image without the client, then calls INSTALL-CLIENT-TREE-SEARCH.
   Since #233 client-tree.lisp named CL-OCI-CLIENT/PIN, which does not exist
   there: the load failed and the launcher stopped preferring the newest
   release of each dependency."
  (let* ((dest (%tmp))
         (script (merge-pathnames "launcher.lisp" dest)))
    (unwind-protect
         (progn
           (%write-asd (merge-pathnames "cl-repo-250-a-0.2.28/" dest) "cl-repo-250-a" "0.2.28")
           (%write-asd (merge-pathnames "cl-repo-250-a-0.2.32/" dest) "cl-repo-250-a" "0.2.32")
           (with-open-file (o script :direction :output :if-exists :supersede)
             (with-standard-io-syntax
               (let ((*print-readably* nil))
                 (format o "(require :asdf)~%")
                 (dolist (file '("src/client/version-utils.lisp" "src/client/client-tree.lisp"))
                   (format o "(load ~s)~%"
                           (uiop:native-namestring
                            (asdf:system-relative-pathname "cl-repository-client" file))))
                 (format o "(asdf:initialize-source-registry '(:source-registry (:tree ~s) :ignore-inherited-configuration))~%"
                         (uiop:native-namestring dest))
                 (format o "(funcall (find-symbol \"INSTALL-CLIENT-TREE-SEARCH\" \"CL-REPOSITORY-CLIENT/CLIENT-TREE\") ~s)~%"
                         (uiop:native-namestring dest))
                 (format o "(format t \"version ~~a~~%\" (asdf:component-version (asdf:find-system \"cl-repo-250-a\")))~%"))))
           (let ((out (uiop:run-program
                       (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                             "--core" (uiop:native-namestring sb-ext:*core-pathname*)
                             "--script" (uiop:native-namestring script))
                       :output :string :error-output :output :ignore-error-status t)))
             (ok (not (search "does not designate any package" out)) out)
             (ok (search "version 0.2.32" out) "the newest release wins in the launcher image")))
      (uiop:delete-directory-tree dest :validate t :if-does-not-exist :ignore))))
