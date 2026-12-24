(defpackage :cl-repository-client/tests/lockfile-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/lockfile
                #:lockfile-entry #:lockfile-entry-system #:lockfile-entry-version
                #:lockfile-entry-index-digest #:lockfile-entry-source-digest
                #:lockfile-entry-overlay-digest #:lockfile-entry-registry
                #:lockfile-entry-client-tree
                #:read-lockfile #:write-lockfile #:add-lockfile-entry
                #:read-lockfile-inputs)
  (:import-from :cl-repository-client/installer
                #:install-result #:make-install-result
                #:install-result-path #:install-result-name #:install-result-version
                #:install-result-index-digest #:install-result-source-digest
                #:install-result-overlay-digest #:install-result-registry-url))
(in-package :cl-repository-client/tests/lockfile-test)

(deftest lockfile-round-trip
  (let ((entries (list (make-instance 'lockfile-entry
                                      :system "alexandria"
                                      :version "1.4"
                                      :index-digest "sha256:aaa"
                                      :registry "ghcr.io/cl-systems")
                       (make-instance 'lockfile-entry
                                      :system "cffi"
                                      :version "0.24.1"
                                      :index-digest "sha256:bbb"
                                      :source-digest "sha256:ccc"
                                      :registry "ghcr.io/cl-systems")))
        (tmp-path (merge-pathnames "cl-repo-test.lock" (uiop:temporary-directory))))
    (unwind-protect
         (progn
           (write-lockfile entries tmp-path)
           (let ((loaded (read-lockfile tmp-path)))
             (ok (= (length loaded) 2))
             (ok (string= (lockfile-entry-system (first loaded)) "alexandria"))
             (ok (string= (lockfile-entry-version (second loaded)) "0.24.1"))))
      (when (probe-file tmp-path) (delete-file tmp-path)))))

(deftest issue-517-data-files-ignore-the-callers-io-syntax
  "cl-repository#517: the client runs in a user's image too. A lock and a
   config written and read with *PRINT-LENGTH* 2, *PRINT-LEVEL* 1,
   *READ-BASE* 16 and another *PACKAGE* give the same data and the same
   file text as under standard syntax."
  (let* ((dir (uiop:ensure-directory-pathname
               (format nil "~a/cl-repo-517-~36r/" (uiop:temporary-directory)
                       (random (expt 36 6) (make-random-state t)))))
         (entries (loop for (system version) in '(("alexandria" "1.4") ("babel" "0.5.0")
                                                  ("cffi" "0.24.1") ("usocket" "10"))
                        collect (make-instance 'lockfile-entry :system system :version version
                                                               :index-digest "sha256:aaa"
                                                               :registry "https://ghcr.io")))
         (inputs '(("a.asd" "sha256:1") ("b.asd" "sha256:2") ("c.asd" "sha256:3")))
         (config '(:default-source :oci
                   :registries (("https://ghcr.io" :namespace "egao1980/cl-systems"))
                   :rules ((:deny "a") (:deny "b") (:allow "c"))
                   :retries 10))
         (scratch (or (find-package "CL-REPO-517-SCRATCH")
                      (make-package "CL-REPO-517-SCRATCH" :use '()))))
    (ensure-directories-exist dir)
    (flet ((write-both (lock conf)
             (write-lockfile entries lock inputs)
             (cl-repository-client/config:write-config config conf))
           (read-both (lock conf)
             (list (mapcar (lambda (e) (list (lockfile-entry-system e) (lockfile-entry-version e)))
                           (read-lockfile lock))
                   (read-lockfile-inputs lock)
                   (cl-repository-client/config:read-config conf))))
      (unwind-protect
           (let* ((lock (merge-pathnames "std.lock" dir))
                  (conf (merge-pathnames "std.conf" dir))
                  (odd-lock (merge-pathnames "odd.lock" dir))
                  (odd-conf (merge-pathnames "odd.conf" dir))
                  (expected (progn (with-standard-io-syntax (write-both lock conf))
                              (with-standard-io-syntax (read-both lock conf)))))
             (let ((*print-length* 2) (*print-level* 1) (*print-base* 16) (*print-radix* t)
                   (*print-case* :capitalize) (*print-pretty* nil) (*print-circle* t)
                   (*read-base* 16) (*package* scratch))
               (write-both odd-lock odd-conf)
               (ok (equal expected (read-both odd-lock odd-conf)) "same data back")
               (ok (equal expected (read-both lock conf)) "the standard files read the same"))
             (ok (equal (uiop:read-file-string lock) (uiop:read-file-string odd-lock))
                 "same lock text")
             (ok (equal (uiop:read-file-string conf) (uiop:read-file-string odd-conf))
                 "same config text"))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest lockfile-add-entry
  (let ((tmp-path (merge-pathnames "cl-repo-add-test.lock" (uiop:temporary-directory))))
    (unwind-protect
         (progn
           ;; Start fresh
           (when (probe-file tmp-path) (delete-file tmp-path))
           ;; Add first entry
           (add-lockfile-entry
            (make-instance 'lockfile-entry
                           :system "alexandria"
                           :version "1.4"
                           :index-digest "sha256:aaa"
                           :registry "ghcr.io")
            tmp-path)
           (let ((loaded (read-lockfile tmp-path)))
             (ok (= (length loaded) 1))
             (ok (string= (lockfile-entry-system (first loaded)) "alexandria")))
           ;; Add second entry
           (add-lockfile-entry
            (make-instance 'lockfile-entry
                           :system "cl-ppcre"
                           :version "2.1.1"
                           :index-digest "sha256:bbb"
                           :registry "ghcr.io")
            tmp-path)
           (let ((loaded (read-lockfile tmp-path)))
             (ok (= (length loaded) 2)))
           ;; Update existing entry (same system, new version)
           (add-lockfile-entry
            (make-instance 'lockfile-entry
                           :system "alexandria"
                           :version "1.5"
                           :index-digest "sha256:ccc"
                           :registry "ghcr.io")
            tmp-path)
           (let ((loaded (read-lockfile tmp-path)))
             (ok (= (length loaded) 2) "Count stays 2 after update")
             (let ((alex (find "alexandria" loaded
                               :key #'lockfile-entry-system :test #'string=)))
               (ok (string= (lockfile-entry-version alex) "1.5"))
               (ok (string= (lockfile-entry-index-digest alex) "sha256:ccc")))))
      (when (probe-file tmp-path) (delete-file tmp-path)))))

(deftest lockfile-inputs-record
  "cl-repository#224: the inputs record is a second form. READ-LOCKFILE, and
   an older client's (the first form only), read the entries as before."
  (let ((path (merge-pathnames "cl-repo-inputs-test.lock" (uiop:temporary-directory)))
        (inputs '(("foo.asd" "sha256:aaa") ("qlfile" "sha256:bbb")))
        (entry (make-instance 'lockfile-entry :system "alexandria" :version "1.4"
                                              :index-digest "sha256:idx" :registry "ghcr.io")))
    (unwind-protect
         (progn
           (write-lockfile (list entry) path)
           (ok (eq :none (read-lockfile-inputs path)) "no record written")
           (write-lockfile (list entry) path inputs)
           (ok (equal inputs (read-lockfile-inputs path)) "the record round-trips")
           (ok (equal '((:system "alexandria" :version "1.4" :index-digest "sha256:idx"
                         :registry "ghcr.io"))
                      (with-open-file (s path)
                        (let ((*read-eval* nil)) (read s))))
               "an older client's read: the first form, the entries alone")
           (ok (equal '("alexandria") (mapcar #'lockfile-entry-system (read-lockfile path))))
           (add-lockfile-entry (make-instance 'lockfile-entry :system "cffi" :version "0.24.1"
                                                              :index-digest "sha256:c"
                                                              :registry "ghcr.io")
                               path)
           (ok (equal inputs (read-lockfile-inputs path)) "ADD-LOCKFILE-ENTRY keeps it")
           (write-lockfile (list entry) path '())
           (ok (null (read-lockfile-inputs path)) "an empty record is a record"))
      (when (probe-file path) (delete-file path)))
    (ok (eq :none (read-lockfile-inputs (merge-pathnames "does-not-exist.lock"
                                                          (uiop:temporary-directory))))
        "no lock: no record")))

(deftest issue-469-lockfile-lisps-record
  "cl-repository#469: the Lisps a lock was resolved for, with their features,
   are a record after the inputs; an entry only some of them need names
   them. Both round-trip, the entries stay readable as before, and
   ADD-LOCKFILE-ENTRY keeps the record."
  (let ((path (merge-pathnames "cl-repo-lisps-test.lock" (uiop:temporary-directory)))
        (inputs '(("foo.asd" "sha256:aaa")))
        (lisps '(("sbcl" :features (:sbcl :unix) :systems nil)
                 ("ecl" :features (:ecl :unix) :systems ("asdf" "uiop" "sockets"))))
        (entry (make-instance 'lockfile-entry :system "cl-unicode" :version "0.3.2"
                                              :index-digest "sha256:idx" :registry "ghcr.io"
                                              :lisps '("ecl"))))
    (unwind-protect
         (progn
           (write-lockfile (list entry) path inputs)
           (ok (eq :none (cl-repository-client/lockfile:read-lockfile-lisps path))
               "no record written")
           (write-lockfile (list entry) path inputs lisps)
           (ok (equal lisps (cl-repository-client/lockfile:read-lockfile-lisps path))
               "the record round-trips")
           (ok (equal inputs (read-lockfile-inputs path)) "the inputs record still reads")
           (ok (equal '("ecl") (cl-repository-client/lockfile:lockfile-entry-lisps
                                (first (read-lockfile path))))
               "the entry's :lisps round-trips")
           (add-lockfile-entry (make-instance 'lockfile-entry :system "cffi" :version "0.24.1"
                                                              :index-digest "sha256:c"
                                                              :registry "ghcr.io")
                               path)
           (ok (equal lisps (cl-repository-client/lockfile:read-lockfile-lisps path))
               "ADD-LOCKFILE-ENTRY keeps it")
           (ok (null (cl-repository-client/lockfile:lockfile-entry-lisps
                      (second (read-lockfile path))))
               "an entry every Lisp needs has none"))
      (when (probe-file path) (delete-file path)))))

(deftest lockfile-read-missing
  (testing "Reading a non-existent lockfile returns NIL"
    (ok (null (read-lockfile (merge-pathnames "does-not-exist.lock" (uiop:temporary-directory)))))))

(deftest lockfile-preserves-optional-digests
  (testing "Source and overlay digests round-trip correctly"
    (let ((tmp-path (merge-pathnames "cl-repo-digest-test.lock" (uiop:temporary-directory))))
      (unwind-protect
           (progn
             (write-lockfile
              (list (make-instance 'lockfile-entry
                                   :system "cffi"
                                   :version "0.24.1"
                                   :index-digest "sha256:idx"
                                   :source-digest "sha256:src"
                                   :overlay-digest "sha256:ovl"
                                   :registry "ghcr.io"))
              tmp-path)
             (let* ((loaded (read-lockfile tmp-path))
                    (entry (first loaded)))
               (ok (string= (lockfile-entry-source-digest entry) "sha256:src"))
               (ok (string= (lockfile-entry-overlay-digest entry) "sha256:ovl"))))
        (when (probe-file tmp-path) (delete-file tmp-path))))))

(deftest verify-lockfile-entry-digest-no-digest
  (testing "verify-lockfile-entry-digest no-ops on an entry without a digest.
            Regression: commands.lisp must import lockfile-entry-index-digest, otherwise
            this call hits an undefined function the moment the accessor is invoked."
    (let ((entry (make-instance 'lockfile-entry
                                :system "alexandria"
                                :version "1.4"
                                :index-digest ""
                                :registry "ghcr.io")))
      ;; Empty digest -> early return, registry is never contacted.
      (ok (null (cl-repository-client/commands::verify-lockfile-entry-digest
                 entry "ghcr.io" "cl-systems/alexandria" "1.4"))))))

(deftest install-result-struct
  (testing "install-result carries all digest fields"
    (let ((r (make-install-result :path #p"/tmp/test/"
                                  :name "alexandria"
                                  :version "1.4"
                                  :index-digest "sha256:idx"
                                  :source-digest "sha256:src"
                                  :overlay-digest "sha256:ovl"
                                  :registry-url "ghcr.io")))
      (ok (string= (install-result-name r) "alexandria"))
      (ok (string= (install-result-version r) "1.4"))
      (ok (string= (install-result-index-digest r) "sha256:idx"))
      (ok (string= (install-result-source-digest r) "sha256:src"))
      (ok (string= (install-result-overlay-digest r) "sha256:ovl"))
      (ok (string= (install-result-registry-url r) "ghcr.io"))
      (ok (install-result-path r)))))

(deftest lockfile-client-tree-marker-round-trip
  "#172: an entry for a package the client's own tree provides is written
   with :client-tree t; an entry without the key (an older lock) reads as
   NIL."
  (let ((tmp-path (merge-pathnames "cl-repo-client-tree-test.lock" (uiop:temporary-directory))))
    (unwind-protect
         (progn
           (write-lockfile (list (make-instance 'lockfile-entry
                                                :system "alexandria" :version "1.0.1"
                                                :index-digest "sha256:aaa" :registry "https://ghcr.io"
                                                :client-tree t)
                                 (make-instance 'lockfile-entry
                                                :system "cffi" :version "0.24.1"
                                                :index-digest "sha256:bbb" :registry "https://ghcr.io"))
                           tmp-path)
           (let ((text (uiop:read-file-string tmp-path))
                 (loaded (read-lockfile tmp-path)))
             (ok (search ":client-tree t" text))
             (ok (lockfile-entry-client-tree (first loaded)))
             (ng (lockfile-entry-client-tree (second loaded)))
             (ng (search ":client-tree" text :start2 (1+ (search ":client-tree" text)))
                 "only the marked entry carries the key")))
      (when (probe-file tmp-path) (delete-file tmp-path)))))
