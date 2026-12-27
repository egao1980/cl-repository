(defpackage :cl-repository-client/tests/installer-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture #:deffixture #:yield)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory #:scratch-store)
  (:import-from :cl-repository-client/installer #:system-install-path #:role-subdirectory
                #:drop-sibling-asds #:provides-link-target #:claim-system-directory
                #:drop-stale-provides-links #:parse-directory-links #:directory-link-failed)
  (:import-from :cl-oci/config #:make-cl-system-config)
  (:import-from :flexi-streams))
(in-package :cl-repository-client/tests/installer-test)

(deftest install-path-construction
  (let ((path (system-install-path "alexandria" "1.4")))
    (ok (search "alexandria" (namestring path)))
    (ok (search "1.4" (namestring path)))))

(deftest install-path-rejects-traversal
  (ok (signals (system-install-path "../evil" "1.0")))
  (ok (signals (system-install-path "alexandria" "../../etc")))
  (ok (signals (system-install-path "a/b" "1.0")))
  (ok (signals (system-install-path ".." "1.0")))
  (ok (signals (system-install-path "" "1.0"))))

;;; --- tar extraction safety ---

(defun make-tar-header (name size &key (type (char-code #\0)) prefix (magic "ustar"))
  "Build a minimal 512-byte tar header with its checksum, for tests.
   PREFIX goes in the ustar prefix field (345-499); MAGIC at 257 (NIL: none)."
  (let ((header (make-array 512 :element-type '(unsigned-byte 8) :initial-element 0))
        (name-bytes (babel:string-to-octets name :encoding :utf-8))
        (size-bytes (babel:string-to-octets (format nil "~11,'0o " size) :encoding :ascii)))
    (replace header name-bytes :start1 0)
    (replace header size-bytes :start1 124)
    (setf (aref header 156) type)
    (when magic
      (replace header (babel:string-to-octets magic :encoding :ascii) :start1 257))
    (when prefix
      (replace header (babel:string-to-octets prefix :encoding :utf-8) :start1 345))
    (fill header (char-code #\Space) :start 148 :end 156)
    (replace header (babel:string-to-octets (format nil "~6,'0o" (reduce #'+ header)) :encoding :ascii)
             :start1 148)
    (setf (aref header 154) 0)
    header))

(defun make-tar-bytes (entries)
  "Build raw tar bytes from ENTRIES, a list of (name . content-string).
   A NAME that is a cons (prefix . name) fills the ustar prefix field."
  (flexi-streams:with-output-to-sequence (out)
    (dolist (entry entries)
      (let* ((content (babel:string-to-octets (cdr entry) :encoding :utf-8))
             (size (length content))
             (name (car entry)))
        (write-sequence (if (consp name)
                            (make-tar-header (cdr name) size :prefix (car name))
                            (make-tar-header name size))
                        out)
        (write-sequence content out)
        (let ((pad (mod (- 512 (mod size 512)) 512)))
          (write-sequence (make-array pad :element-type '(unsigned-byte 8)
                                          :initial-element 0)
                          out))))
    ;; End-of-archive: two zero blocks
    (write-sequence (make-array 1024 :element-type '(unsigned-byte 8) :initial-element 0)
                    out)))

(defmacro with-temp-extract-dir ((dir) &body body)
  `(with-fixture (,dir scratch-directory) ,@body))

(defun extract-tar-bytes (bytes dir)
  (flexi-streams:with-input-from-sequence (in bytes)
    (cl-repository-client/installer::extract-tar-stream in dir)))

(deftest extract-tar-normal-entries
  (with-temp-extract-dir (dir)
    (extract-tar-bytes (make-tar-bytes '(("hello.lisp" . "(defun hi ())")
                                         ("sub/file.txt" . "content")))
                       dir)
    (ok (uiop:file-exists-p (merge-pathnames "hello.lisp" dir)))
    (ok (uiop:file-exists-p (merge-pathnames "sub/file.txt" dir)))))

(deftest extract-tar-ustar-prefix-joined
  ;; #392: a name over 100 bytes is split into prefix/name by the packager.
  (with-temp-extract-dir (dir)
    (let* ((prefix (format nil "pkg-1.0/~a" (make-string 60 :initial-element #\d)))
           (name (format nil "~a/file.lisp" (make-string 70 :initial-element #\e))))
      (flexi-streams:with-input-from-sequence
          (in (make-tar-bytes `(((,prefix . ,name) . "(x)"))))
        (cl-repository-client/installer::extract-tar-stream in dir :strip-prefix "pkg-1.0/"))
      (ok (uiop:file-exists-p
           (merge-pathnames (format nil "~a/~a" (subseq prefix 8) name) dir)))
      (ok (not (uiop:file-exists-p (merge-pathnames name dir)))))))

(deftest extract-tar-prefix-ignored-without-ustar-magic
  ;; Pre-POSIX headers have no prefix field: bytes 345+ are not a path.
  (with-temp-extract-dir (dir)
    (let ((header (make-tar-header "plain.lisp" 3 :prefix "junk" :magic nil)))
      (extract-tar-bytes
       (concatenate '(vector (unsigned-byte 8)) header
                    (babel:string-to-octets "(x)" :encoding :utf-8)
                    (make-array (+ 509 1024) :element-type '(unsigned-byte 8)
                                             :initial-element 0))
       dir)
      (ok (uiop:file-exists-p (merge-pathnames "plain.lisp" dir))))))

(deftest extract-tar-ustar-prefix-rejects-traversal
  (with-temp-extract-dir (dir)
    (ok (signals (extract-tar-bytes
                  (make-tar-bytes '(((".." . "escape.txt") . "pwned")))
                  dir)))))

(deftest extract-tar-rejects-parent-traversal
  (with-temp-extract-dir (dir)
    (ok (signals (extract-tar-bytes
                  (make-tar-bytes '(("../escape.txt" . "pwned")))
                  dir)))
    (ok (not (uiop:file-exists-p (merge-pathnames "../escape.txt" dir))))))

(deftest extract-tar-rejects-absolute-path
  (with-temp-extract-dir (dir)
    (ok (signals (extract-tar-bytes
                  (make-tar-bytes '(("/tmp/cl-repo-absolute-escape" . "pwned")))
                  dir)))))

(deftest extract-tar-rejects-nested-dotdot
  (with-temp-extract-dir (dir)
    (ok (signals (extract-tar-bytes
                  (make-tar-bytes '(("safe/../../escape.txt" . "pwned")))
                  dir)))))

(deftest role-subdirectory-mapping
  (ok (null (cl-repository-client/installer::role-subdirectory "source")))
  (ok (string= (cl-repository-client/installer::role-subdirectory "native-library") "native"))
  (ok (string= (cl-repository-client/installer::role-subdirectory "cffi-grovel-output") "grovel-cache"))
  (ok (string= (cl-repository-client/installer::role-subdirectory "headers") "headers"))
  (ok (string= (cl-repository-client/installer::role-subdirectory "documentation") "docs")))

(defun read-init-file (path)
  "Read PATH as a string."
  (with-open-file (s path :direction :input)
    (let ((buf (make-string (file-length s))))
      (subseq buf 0 (read-sequence buf s)))))

(defun init-file-parses-p (path)
  "Verify the generated init file is a sequence of readable Lisp forms."
  (with-open-file (s path :direction :input)
    (let ((*read-eval* nil) (*package* (find-package :cl-user)))
      (handler-case
          (loop for form = (read s nil :eof) until (eq form :eof) finally (return t))
        (error () nil)))))

(deftest shared-library-pathname-detection
  (ok (cl-repository-client/installer::shared-library-pathname-p #p"/x/libssl.so"))
  (ok (cl-repository-client/installer::shared-library-pathname-p #p"/x/libssl.so.3"))
  (ok (cl-repository-client/installer::shared-library-pathname-p #p"/x/libssl.dylib"))
  (ok (cl-repository-client/installer::shared-library-pathname-p #p"/x/libssl-3-x64.dll"))
  (ng (cl-repository-client/installer::shared-library-pathname-p #p"/x/README.md"))
  (ng (cl-repository-client/installer::shared-library-pathname-p #p"/x/libssl.a")))

;;; --- sibling .asd files (#117) ---

(defun touch (dir name)
  (with-open-file (s (merge-pathnames name dir) :direction :output :if-exists :supersede)
    (write-line "(defsystem \"x\")" s)))

(defun asd-names (dir)
  (sort (mapcar #'pathname-name (directory (merge-pathnames "*.asd" dir))) #'string<))

(deftest drop-sibling-asds-keeps-the-package-systems
  (with-temp-extract-dir (dir)
    (dolist (f '("cli-protocol.asd" "cli-backend-clingon.asd" "cli-backend-adopt.asd"
                 "cli-backend-clingon-tests.asd" "README.md"))
      (touch dir f))
    (let ((deleted (drop-sibling-asds dir "cli-backend-clingon" '("cli-backend-clingon"))))
      (ok (equal '("cli-backend-adopt" "cli-protocol")
                 (sort (mapcar #'pathname-name deleted) #'string<)))
      (ok (equal '("cli-backend-clingon" "cli-backend-clingon-tests") (asd-names dir))
          "the own .asd and the test .asd stay")
      (ok (probe-file (merge-pathnames "README.md" dir))))))

(deftest drop-sibling-asds-honours-provides
  (with-temp-extract-dir (dir)
    (dolist (f '("capability-protocol.asd" "blackboard-protocol.asd")) (touch dir f))
    (ok (null (drop-sibling-asds dir "capability-protocol"
                                 '("capability-protocol" "blackboard-protocol"
                                   "capability-protocol/tests"))))
    (ok (equal '("blackboard-protocol" "capability-protocol") (asd-names dir)))))

(deftest drop-sibling-asds-without-provides-keeps-all
  (with-temp-extract-dir (dir)
    (dolist (f '("a.asd" "b.asd")) (touch dir f))
    (ok (null (drop-sibling-asds dir "a" nil)))
    (ok (equal '("a" "b") (asd-names dir)))))

(deftest drop-sibling-asds-keeps-a-renamed-package
  "A package published under another name than its .asd (cl-calc → cl-calc-e2e)."
  (with-temp-extract-dir (dir)
    (touch dir "cl-calc.asd")
    (ok (null (drop-sibling-asds dir "cl-calc-e2e" '("cl-calc-e2e"))))
    (ok (equal '("cl-calc") (asd-names dir)))))

;;; --- stale provides links (#124, #128) ---

(deffixture linked-store (scratch-store)
  (yield scratch-store)
  ;; Remove links before the scratch store cleans up its directory.
  (let ((cl-repository-client/installer::*systems-root* scratch-store))
    (dolist (dir (uiop:subdirectories scratch-store))
      (let ((name (car (last (pathname-directory dir)))))
        (when (provides-link-target name)
          (cl-repository-client/installer::remove-directory-link name))))))

(defmacro with-temp-systems-root ((root) &body body)
  ;; A fixture's setup bindings do not extend into the test body.
  `(with-fixture (,root linked-store)
     (let ((cl-repository-client/installer::*systems-root* ,root))
       ,@body)))

(defun link (root name target)
  (cl-repository-client/installer::make-directory-link
   (merge-pathnames name root)
   (merge-pathnames (format nil "~a/" target) root)))

(defun installed (root name version &rest asds)
  (let ((dir (merge-pathnames (format nil "~a/~a/" name version) root)))
    (ensure-directories-exist dir)
    (dolist (a asds) (touch dir (format nil "~a.asd" a)))
    dir))

(deftest claim-system-directory-replaces-a-provides-link
  "json-backend-yason -> json-protocol/ (from a json-protocol that carried
   yason): installing json-backend-yason must not write into json-protocol/."
  (with-temp-systems-root (root)
    (let ((proto (installed root "json-protocol" "0.2.1" "json-protocol")))
      (link root "json-backend-yason" "json-protocol")
      (ok (provides-link-target "json-backend-yason"))
      (ok (claim-system-directory "json-backend-yason") "the link is reported")
      (ng (provides-link-target "json-backend-yason"))
      (let ((dir (system-install-path "json-backend-yason" "0.2.1")))
        (ensure-directories-exist dir)
        (touch dir "json-backend-yason.asd")
        (ok (null (drop-sibling-asds dir "json-backend-yason" '("json-backend-yason")))))
      (ok (equal '("json-protocol") (asd-names proto))
          "json-protocol's version directory is untouched")
      (ok (equal '("json-backend-yason")
                 (asd-names (system-install-path "json-backend-yason" "0.2.1"))))
      (ok (null (claim-system-directory "json-backend-yason"))
          "a real directory is left alone"))))

(deftest issue-139-verify-checks-package-names-and-provides
  (with-temp-systems-root (root)
    (let ((damaged (installed root "json-protocol" "0.2.1" "json-backend-yason"))
          (good (installed root "other" "1.0" "other" "extra")))
      (cl-repository-client/integrity:record-file-manifest damaged)
      (cl-repository-client/integrity:record-file-manifest good)
      (link root "gone" "other")
      (link root "extra" "other")
      (let ((results (cl-repository-client/commands:cmd-verify)))
        (flet ((status (name)
                 (let ((item (find name results :test #'equal
                                                :key #'cl-repository-client/integrity:verification-result-name)))
                   (when item (cl-repository-client/integrity:verification-result-status item)))))
          (ok (eq :missing-asd (status "json-protocol")) "The wrong manifest matches its files")
          (ok (eq :stale-link (status "gone")) "No version provides this alias")
          (ok (eq :ok (status "other")))
          (ng (status "extra") "A valid link does not duplicate its target")))
      (ok (= 1 (length (cl-repository-client/commands:cmd-verify :system-name "gone")))))))

(deftest drop-stale-provides-links-removes-names-no-longer-provided
  "html-backend-plump 0.1.0 provided html-protocol; 0.1.1 does not."
  (with-temp-systems-root (root)
    (let ((plump (installed root "html-backend-plump" "0.1.1" "html-backend-plump")))
      (installed root "other" "1.0" "other")
      (link root "html-protocol" "html-backend-plump")
      (link root "html-backend-plump-extra" "html-backend-plump")
      (link root "unrelated" "other")
      (ok (equal '("html-protocol")
                 (drop-stale-provides-links "html-backend-plump"
                                            '("html-backend-plump"
                                              "html-backend-plump-extra"))))
      (ng (probe-file (merge-pathnames "html-protocol/" root)))
      (ok (provides-link-target "html-backend-plump-extra") "a name still provided keeps its link")
      (ok (provides-link-target "unrelated") "another package's link stays")
      (ok (equal '("html-backend-plump") (asd-names plump)) "the target is untouched")
      (ok (null (drop-stale-provides-links "html-backend-plump" nil))
          "unknown provides removes nothing"))))

(deftest drop-sibling-asds-never-deletes-through-a-link
  "html-protocol -> html-backend-plump/: the two packages must not delete each
   other's .asd in the shared directory."
  (with-temp-systems-root (root)
    (let ((shared (installed root "html-backend-plump" "0.1.1"
                             "html-backend-plump" "html-protocol")))
      (link root "html-protocol" "html-backend-plump")
      (ok (null (drop-sibling-asds (system-install-path "html-protocol" "0.1.1")
                                   "html-protocol" '("html-protocol"))))
      (ok (equal '("html-backend-plump" "html-protocol") (asd-names shared))))))

(deftest a-stale-provides-link-is-not-an-install
  "#148: yaml-protocol -> json-protocol/ is left from a json-protocol that
   carried yaml-protocol. json-protocol's versions are not yaml-protocol's:
   it is not installed, so the walk installs the real package."
  (with-temp-systems-root (root)
    (installed root "json-protocol" "0.2.3" "json-protocol")
    (installed root "cffi" "0.24.1" "cffi" "cffi-toolchain")
    (link root "yaml-protocol" "json-protocol")
    (link root "cffi-toolchain" "cffi")
    (ng (cl-repository-client/quickload::system-already-installed-p "yaml-protocol"))
    (ng (cl-repository-client/quickload:installed-system-version "yaml-protocol"))
    (ok (cl-repository-client/quickload::system-already-installed-p "cffi-toolchain")
        "a link whose target defines the name still counts")
    (ok (equal "0.24.1"
               (cl-repository-client/quickload:installed-system-version "cffi-toolchain")))
    (ok (equal "0.2.3"
               (cl-repository-client/quickload:installed-system-version "json-protocol")))))

(deftest still-missing-message-names-an-install-without-its-asd
  (with-temp-systems-root (root)
    (installed root "json-protocol" "0.2.1" "json-backend-yason")
    (installed root "fine" "1.0" "fine")
    (let ((m (cl-repository-client/quickload::still-missing-message
              '("json-protocol" "nowhere" "fine")
              '(("fine" . "2.0")))))
      (ok (search "the install of json-protocol 0.2.1 did not produce json-protocol.asd" m) m)
      (ok (search "system nowhere is not in the registry" m) m)
      (ok (search "system fine 1.0 is installed" m) m)
      (ng (search "json-protocol is not in the registry" m) m))))

(deftest still-missing-message-names-a-secondary-below-its-floor
  "#308: lisp-mcp 0.7.7 defines lisp-mcp/agent at 0.7.4. A 0.7.7 floor on the
   secondary names its own version, not the package's."
  (with-temp-systems-root (root)
    (let ((dir (merge-pathnames "lisp-mcp/0.7.7/" root)))
      (ensure-directories-exist dir)
      (with-open-file (s (merge-pathnames "lisp-mcp.asd" dir) :direction :output)
        (write-string "(defsystem \"lisp-mcp\" :version \"0.7.7\")
(defsystem \"lisp-mcp/agent\" :version \"0.7.4\")" s))
      (let ((m (cl-repository-client/quickload::still-missing-message
                '("lisp-mcp/agent") '(("lisp-mcp/agent" . "0.7.7")))))
        (ok (search "system lisp-mcp/agent is 0.7.4 in lisp-mcp 0.7.7" m) m)
        (ok (search "below the required 0.7.7" m) m)
        (ng (search "ASDF does not find" m) m)))))

(deftest client-tree-package-reads-the-package-directory
  "cl-repository#167: install.sh puts the client's dependencies in
   CL_REPOSITORY_DEST as <package>-<version>/ (the packager's tar prefix).
   CLIENT-TREE-PACKAGE reads package and version from it, so a sync can
   compare the client's copy with the newest published version."
  (with-temp-systems-root (root)
    (let ((dest (merge-pathnames "client-dest/" root))
          (old (uiop:getenv "CL_REPOSITORY_DEST"))
          (cl-repository-client/installer::*systems-root* (merge-pathnames "systems/" root)))
      (flet ((asd (package-dir name)
               (let ((dir (merge-pathnames package-dir dest)))
                 (ensure-directories-exist dir)
                 (touch dir (format nil "~a.asd" name))
                 (merge-pathnames (format nil "~a.asd" name) dir)))
             (package-of (file)
               (multiple-value-bind (package version)
                   (cl-repository-client/installer:client-tree-package file)
                 (and package (list package version)))))
        (let ((http (asd "http-protocol-0.4.2/" "http-protocol"))
              (utf (asd "trivial-utf-8-0.1/" "trivial-utf-8"))
              (cffi (asd "cffi-grovel-0.24.1/" "cffi"))
              (latest (asd "cl-utilities-latest/" "cl-utilities"))
              (nested (asd "foo-1.0.0-rc.1/sub/" "bar"))
              (installed (installed (cl-repository-client/installer:systems-root)
                                    "http-protocol" "0.4.3" "http-protocol")))
          (asd "cffi-grovel-0.24.1/" "cffi-grovel")
          (setf (process-protocol:environment-variable "CL_REPOSITORY_DEST") (namestring dest))
          (unwind-protect
              (progn
                (ok (equal '("http-protocol" "0.4.2") (package-of http)))
                (ok (equal '("trivial-utf-8" "0.1") (package-of utf))
                    "a digit after a hyphen in the package name")
                (ok (equal '("cffi-grovel" "0.24.1") (package-of cffi))
                    "a system of another name in the package")
                (ok (equal '("cl-utilities" "latest") (package-of latest)) "the tag latest")
                (ok (equal '("foo" "1.0.0-rc.1") (package-of nested))
                    "a hyphen in the version, an .asd below the package directory")
                (ok (null (package-of (merge-pathnames "http-protocol.asd" installed)))
                    "the install tree is not the client's tree")
                (ok (null (package-of (merge-pathnames "elsewhere/x.asd" root)))
                    "nor is a file outside CL_REPOSITORY_DEST")
                (setf (process-protocol:environment-variable "CL_REPOSITORY_DEST") "")
                (ok (null (package-of http)) "no CL_REPOSITORY_DEST, no client tree"))
            (setf (process-protocol:environment-variable "CL_REPOSITORY_DEST") (or old ""))))))))

;;; --- links on Windows and ECL (#222) ---

(deftest issue-222-dir-al-output-names-junctions-and-their-targets
  "SBCL's TRUENAME does not resolve a Windows junction, so provides links are
   read from `dir /AL`. Junctions and directory symlinks count; file
   symlinks and the summary lines do not."
  (let ((text (format nil "~{~a~c~%~}"
                      (loop for line in
                            '(" Volume in drive C has no label."
                              ""
                              " Directory of C:\\Users\\r\\systems"
                              ""
                              "11/28/2026  03:12 PM    <JUNCTION>     sql-protocol [C:\\Users\\r\\systems\\sql-backend-postgres\\]"
                              "11/28/2026  03:12 PM    <SYMLINKD>     babel-streams [C:\\Users\\r\\systems\\babel]"
                              "11/28/2026  03:12 PM    <SYMLINK>      notes.txt [x.txt]"
                              "               0 File(s)              0 bytes")
                            append (list line #\Return)))))
    (ok (equal '(("sql-protocol" . "C:\\Users\\r\\systems\\sql-backend-postgres\\")
                 ("babel-streams" . "C:\\Users\\r\\systems\\babel"))
               (parse-directory-links text)))
    (ok (null (parse-directory-links "File Not Found")) "no links: dir says so")))

(deftest issue-222-a-failed-link-command-is-a-typed-error
  "Link tools run with their error output merged into the output, so ECL 26
   sees the real exit code; a failure says what the tool printed."
  (with-temp-systems-root (root)
    (ok (uiop:directory-exists-p root) "precondition: an empty install tree")
    (let ((e (handler-case (progn (cl-repository-client/installer::remove-directory-link
                                   "not-a-link-anywhere")
                                  nil)
               (directory-link-failed (e) e))))
      (ok e "DIRECTORY-LINK-FAILED")
      (ok (and e (not (eql 0 (cl-repository-client/installer::directory-link-failed-code e))))))))

(deftest issue-216-a-version-less-package-installs-as-its-tag
  "cl-repository#216: cl+ssl's .asd has no :version and it is published at
   commit tags. Pulled by one, it installed as latest, and cl-repo.lock then
   recorded version latest, which names the system-name anchor. The tag it
   was pulled by is its version now; latest only for a pull by latest or by
   a digest."
  (let ((install-version (symbol-function 'cl-repository-client/installer::install-version)))
    (ok (equal "1.2.3" (funcall install-version "1.2.3" "d7a92f9")) "a config :version wins")
    (ok (equal "d7a92f9ed0cbae10f07b1b9a9c3c5cc179798748"
               (funcall install-version nil "d7a92f9ed0cbae10f07b1b9a9c3c5cc179798748"))
        "no :version: the commit tag")
    (ok (equal "latest" (funcall install-version nil "latest")) "pulled by latest")
    (ok (equal "latest" (funcall install-version nil "sha256:0123abcd")) "pulled by a digest")
    (ok (equal "latest" (funcall install-version nil nil)) "no tag"))
  (testing "latest is older than any version"
    (ok (cl-repository-client/version-utils:version< "latest" "d7a92f9"))
    (ok (not (cl-repository-client/version-utils:version< "d7a92f9" "latest")))
    (ok (cl-repository-client/version-utils:version< "latest" "0.1"))
    (ok (not (cl-repository-client/version-utils:version< "latest" "latest")))
    (ok (equal "e9de2ca" (cl-repository-client/version-utils:select-preferred-version
                          '("latest" "e9de2ca"))))))

;;; --- #226: an install directory records its index digest ---

(defun %touch (path text)
  (ensure-directories-exist path)
  (with-open-file (o path :direction :output :if-exists :supersede) (write-string text o)))

(deftest issue-226-install-directory-digest
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "xml-protocol" "0.1.0")))
      (ensure-directories-exist dir)
      (ok (null (cl-repository-client/installer:installed-index-digest dir)) "an old tree records none")
      (cl-repository-client/installer::record-installed-index-digest dir "sha256:old")
      (ok (equal "sha256:old" (cl-repository-client/installer:installed-index-digest dir)))
      (ok (not (member ".cl-repo-digest" (cl-repository-client/integrity::collect-files dir)
                       :test #'string=))
          "verify does not count it as a file of the system"))))

#-windows
(deftest issue-525-a-digest-another-install-recorded-is-not-written-again
  "#525: two installs of one package into the shared store both recorded
   its digest at the end, and one failed on the other's file. A tree that
   records the digest already is left alone: here its directory is read-only,
   and recording the same digest still succeeds; another digest is written."
  (with-temp-systems-root (root)
    (let* ((dir (system-install-path "dissect" "1.0.0"))
           (file (merge-pathnames ".cl-repo-digest" dir)))
      (ensure-directories-exist dir)
      (cl-repository-client/installer::record-installed-index-digest dir "sha256:one")
      (let ((date (file-write-date file)))
        (unwind-protect
             (progn
               (uiop:run-program (list "chmod" "555" (uiop:native-namestring dir)))
               (ok (null (handler-case
                             (progn (cl-repository-client/installer::record-installed-index-digest
                                     dir "sha256:one")
                               nil)
                           (error (e) (princ-to-string e))))
                   "the same digest: nothing to write")
               (ok (= date (file-write-date file)) "the file is untouched")
               (ok (handler-case
                       (progn (cl-repository-client/installer::record-installed-index-digest
                               dir "sha256:two")
                         nil)
                     (file-error () t))
                   "another digest is written (and fails here, read-only)"))
          (uiop:run-program (list "chmod" "755" (uiop:native-namestring dir))))
        (cl-repository-client/installer::record-installed-index-digest dir "sha256:two")
        (ok (equal "sha256:two" (cl-repository-client/installer:installed-index-digest dir)))))))

(deftest issue-515-the-image-of-a-tag-already-installed-is-not-pulled
  "#515: an install of name:version pulled and extracted every layer again
   when the tree already was that image. A tree that records the digest the
   registry serves and passes verify is the result as it is; another digest,
   a changed file or a repair pulls."
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "ws515" "0.8.0"))
          (present 'cl-repository-client/installer::installed-image-result))
      (%touch (merge-pathnames "ws515.asd" dir) "(defsystem \"ws515\")")
      (cl-repository-client/integrity:record-file-manifest dir)
      (cl-repository-client/installer::record-installed-index-digest dir "sha256:aa")
      (let ((*standard-output* (make-broadcast-stream)))
        (let ((result (funcall present "https://r" "egao1980/cl-systems/ws515" "0.8.0" "sha256:aa" nil)))
          (ok result "the recorded image is the result")
          (ok (and result (uiop:pathname-equal dir (cl-repository-client/installer:install-result-path result))))
          (ok (and result (equal "sha256:aa" (cl-repository-client/installer:install-result-index-digest result)))))
        (ok (null (funcall present "https://r" "egao1980/cl-systems/ws515" "0.8.0" "sha256:bb" nil))
            "a republished tag pulls")
        (ok (null (let ((cl-repository-client/installer::*replace-install* t))
                    (funcall present "https://r" "egao1980/cl-systems/ws515" "0.8.0" "sha256:aa" nil)))
            "a repair pulls")
        (%touch (merge-pathnames "ws515.asd" dir) "(defsystem \"ws515\" :version \"edited\")")
        (ok (null (funcall present "https://r" "egao1980/cl-systems/ws515" "0.8.0" "sha256:aa" nil))
            "a changed file pulls")))))

(deftest issue-638-an-installed-package-with-a-plus-is-found
  "cl+ssl's repository is cl-plus-ssl, its directory cl+ssl: every sync
   installed it again."
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "cl+six" "1.0")))
      (%touch (merge-pathnames "cl+six.asd" dir) "(defsystem \"cl+six\")")
      (cl-repository-client/integrity:record-file-manifest dir)
      (cl-repository-client/installer::record-installed-index-digest dir "sha256:aa")
      (let* ((*standard-output* (make-broadcast-stream))
             (result (cl-repository-client/installer::installed-image-result
                      "https://r" "egao1980/cl-systems/cl-plus-six" "1.0" "sha256:aa" nil)))
        (ok result)
        (ok (and result (equal "cl+six" (cl-repository-client/installer:install-result-name result))))
        (ok (and result (uiop:pathname-equal dir (cl-repository-client/installer:install-result-path result))))
        (ok (null (cl-repository-client/installer::installed-image-result
                   "https://r" "egao1980/cl-systems/cl-plus-six" "1.0" "sha256:bb" nil))
            "a republished tag still pulls")))))

(defun %install-into (name version digest files &key fail)
  "CALL-WITH-INSTALL-DIRECTORY writing FILES (names) as the extraction
   would; FAIL signals before it returns. → the directory written to."
  (cl-repository-client/installer::call-with-install-directory
   name version digest
   (lambda (target)
     (dolist (f files) (%touch (merge-pathnames f target) "new"))
     (when fail (error "extraction failed"))
     target)))

(defun %replaced-trees (name)
  (uiop:subdirectories (merge-pathnames (format nil "~a/" name)
                                        (cl-repository-client/installer:replaced-root))))

(deftest issue-283-a-stale-tree-is-swapped-not-emptied
  "#226 emptied a stale tree in place before extracting: a process that had
   loaded it lost its files mid-load. Now the new image goes to a fresh
   sibling and is swapped in; the old tree waits in replaced/."
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "xml-protocol" "0.1.0")))
      (%touch (merge-pathnames "xml-backend-native.asd" dir) "old")
      (cl-repository-client/installer::record-installed-index-digest dir "sha256:old")
      (ok (uiop:pathname-equal dir (%install-into "xml-protocol" "0.1.0" "sha256:old"
                                                  '("xml-protocol.asd")))
          "the same digest extracts in place")
      (ok (probe-file (merge-pathnames "xml-backend-native.asd" dir)))
      (let ((written (%install-into "xml-protocol" "0.1.0" "sha256:new" '("xml-protocol.asd"))))
        (ok (not (uiop:subpathp written root)) "another digest extracts outside the :tree"))
      (ng (probe-file (merge-pathnames "xml-backend-native.asd" dir))
          "the dropped file is gone from the install directory")
      (ok (probe-file (merge-pathnames "xml-protocol.asd" dir)))
      (ok (equal "sha256:new" (cl-repository-client/installer:installed-index-digest dir)))
      (let ((aside (%replaced-trees "xml-protocol")))
        (ok (= 1 (length aside)) "the old tree is kept aside")
        (ok (and aside (probe-file (merge-pathnames "xml-backend-native.asd" (first aside))))
            "with its files")
        (ok (and aside (not (uiop:subpathp (first aside) root))) "outside the :tree"))
      (ok (null (uiop:subdirectories (cl-repository-client/installer:staging-root)))
          "nothing is left in staging"))))

(deftest issue-283-a-failed-replacing-install-keeps-the-old-tree
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "xml-protocol" "0.1.0")))
      (%touch (merge-pathnames "xml-protocol.asd" dir) "old")
      (cl-repository-client/installer::record-installed-index-digest dir "sha256:old")
      (ok (signals (%install-into "xml-protocol" "0.1.0" "sha256:new" '("xml-protocol.asd")
                                  :fail t)))
      (ok (equal "sha256:old" (cl-repository-client/installer:installed-index-digest dir))
          "the old tree is still in place")
      (ok (null (%replaced-trees "xml-protocol")))
      (ok (null (uiop:subdirectories (cl-repository-client/installer:staging-root)))
          "the staging tree is gone"))))

(deftest issue-283-a-tree-without-a-digest-is-replaced-only-on-repair
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "cffi" "0.24.1")))
      (%touch (merge-pathnames "cffi-grovel.asd" dir) "old")
      (%install-into "cffi" "0.24.1" "sha256:new" '("cffi.asd"))
      (ok (probe-file (merge-pathnames "cffi-grovel.asd" dir))
          "no record: an install extracts over it, as before")
      (let ((cl-repository-client/installer:*replace-install* t))
        (%install-into "cffi" "0.24.1" "sha256:new" '("cffi.asd")))
      (ng (probe-file (merge-pathnames "cffi-grovel.asd" dir)) "a repair replaces it")
      (ok (equal "sha256:new" (cl-repository-client/installer:installed-index-digest dir)))
      (let ((cl-repository-client/installer:*replace-install* t))
        (ok (uiop:pathname-equal dir (%install-into "cffi" "0.24.1" "sha256:new" '("cffi.asd")))
            "a tree that records the digest is that image: no swap, even on repair"))
      (ok (= 1 (length (%replaced-trees "cffi")))))))

(deftest issue-434-new-installs-are-invisible-until-complete
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "race" "1.0")))
      (ok (signals (%install-into "race" "1.0" "sha256:first" '("partial.txt") :fail t)))
      (ng (probe-file dir) "A failed extraction must not look like an installed version")
      (let ((written (%install-into "race" "1.0" "sha256:first" '("race.asd"))))
        (ng (uiop:subpathp written root) "ASDF cannot see an extraction in progress"))
      (ok (probe-file (merge-pathnames "race.asd" dir)))
      (ng (probe-file (merge-pathnames "partial.txt" dir)))
      (ok (equal "sha256:first" (cl-repository-client/installer:installed-index-digest dir)))
      (ng (uiop:subdirectories (cl-repository-client/installer:staging-root))))))

(deftest issue-226-lock-entry-wants-its-digest
  (with-temp-systems-root (root)
    (let ((dir (system-install-path "xml-protocol" "0.1.0")))
      (ensure-directories-exist dir)
      (flet ((installed-p (digest)
               (cl-repository-client/sync-lock::lock-entry-installed-p
                (make-instance 'cl-repository-client/lockfile:lockfile-entry
                               :system "xml-protocol" :version "0.1.0"
                               :index-digest digest :registry "https://fake.test"))))
        (ok (installed-p "sha256:new") "no record: counts, as before")
        (cl-repository-client/installer::record-installed-index-digest dir "sha256:old")
        (ng (installed-p "sha256:new") "the tree holds another digest")
        (ok (installed-p "sha256:old"))
        (ok (installed-p "") "a lock entry with no digest takes any tree")))))

(deftest issue-226-mixed-lines-error-names-the-tree
  (with-temp-systems-root (root)
    (let ((text (princ-to-string
                 (make-condition 'cl-repository-client/sync-lock::mixed-package-lines
                                 :conflicts (list (list :package "xml-protocol" :version "0.1.0"
                                                        :system "xml-backend-native" :carried "0.1.0"
                                                        :loaded "0.1.1" :from "xml-backend-native"
                                                        :from-version "0.1.1"))))))
      (ok (search "xml-protocol 0.1.0 carries xml-backend-native 0.1.0" text))
      (ok (search (uiop:native-namestring (system-install-path "xml-protocol" "0.1.0")) text)
          "the stale tree is named"))))

(deftest issue-294-the-systems-store-follows-xdg-data-home
  (let ((saved (uiop:getenv "XDG_DATA_HOME"))
        (cl-repository-client/installer::*systems-root* nil))
    (unwind-protect
         (progn
           (let ((home (merge-pathnames "cl-repo-xdg-294/" (uiop:temporary-directory))))
             (setf (process-protocol:environment-variable "XDG_DATA_HOME") (uiop:native-namestring home))
             (ok (uiop:pathname-equal (cl-repository-client/installer:systems-root)
                                      (merge-pathnames "cl-repository/systems/" home))
                 "under XDG_DATA_HOME"))
           (setf (process-protocol:environment-variable "XDG_DATA_HOME") "")
           (ok (equal (cl-repository-client/installer:systems-root)
                      (merge-pathnames ".local/share/cl-repository/systems/"
                                       (user-homedir-pathname)))
               "~/.local/share when it is unset")
           (let ((cl-repository-client/installer::*systems-root* #p"/elsewhere/"))
             (ok (equal #p"/elsewhere/" (cl-repository-client/installer:systems-root))
                 "a bound root wins")))
      (setf (process-protocol:environment-variable "XDG_DATA_HOME") (or saved "")))))
