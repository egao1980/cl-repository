(defpackage :cl-repository-client/tests/own-overlay-test
  (:use :cl :rove))
(in-package :cl-repository-client/tests/own-overlay-test)

;;; cl-repository#506: the tested system's own published overlay. Contract:
;;; own-overlay-brief.md. The package does not exist before the feature, so
;;; it is reached at run time: the suite loads either way.

(defun %oo (name &rest args)
  (apply #'uiop:symbol-call :cl-repository-client/own-overlay name args))

(defun %oo-symbol (name)
  (uiop:find-symbol* name :cl-repository-client/own-overlay nil))

(defun %scratch (tag)
  (let ((dir (uiop:ensure-directory-pathname
              (format nil "~a/cl-repo-506-~a-~36r/" (uiop:temporary-directory) tag
                      (random (expt 36 6) (make-random-state t))))))
    (ensure-directories-exist dir)
    dir))

(defun %put (dir name text)
  (let ((file (merge-pathnames name dir)))
    (ensure-directories-exist file)
    (with-open-file (o file :direction :output :if-exists :supersede)
      (write-string text o))
    file))

(defun %text (dir name)
  (let ((file (probe-file (merge-pathnames name dir))))
    (and file (uiop:read-file-string file))))

(defparameter *native-asd*
  "#.(progn nil)
(defsystem \"oo-506\"
  :version \"1.2.3\"
  :defsystem-depends-on (\"cffi-grovel\" \"asdf-native\")
  :components ((:file \"package\")
               (:native-library \"uv\" :versions (\"1\"))
               (cffi-grovel:grovel-file \"grovel\")))
"
  "A checkout .asd with natives and a grovel file; #. as real ones have.")

(defparameter *plain-asd*
  "(defsystem \"oo-506\" :version \"1.2.3\" :components ((:file \"package\")))
")

(defun %install-tree ()
  "A fake install of oo-506 1.2.3 with its platform overlay."
  (let ((dir (%scratch "install")))
    (%put dir "oo-506.asd" *native-asd*)
    (%put dir "src/package.lisp" "(published source)")
    (%put dir "README.md" "published readme")
    (%put dir "native/libuv.1.dylib" "dylib bytes")
    (%put dir "native/uv.dll" "dll bytes")
    (%put dir "grovel-cache/grovel.cffi.lisp" "(grovel output)")
    dir))

(defun %checkout (asd)
  (let ((dir (%scratch "checkout")))
    (%put dir "oo-506.asd" asd)
    (%put dir "src/package.lisp" "(checkout source)")
    dir))

(defmacro with-dirs ((&rest bindings) &body body)
  `(let* ,bindings
     (unwind-protect (progn ,@body)
       (dolist (d (list ,@(mapcar #'first bindings)))
         (uiop:delete-directory-tree d :validate t :if-does-not-exist :ignore)))))

(defun %key-names (function-name)
  "Names (strings) of the keyword parameters of FUNCTION-NAME."
  (let ((list (uiop:symbol-call :sb-introspect :function-lambda-list function-name)))
    (mapcar (lambda (p)
              (let ((v (if (consp p) (first p) p)))
                (string (if (consp v) (first v) v))))
            (remove-if (lambda (p) (member p lambda-list-keywords))
                       (rest (member '&key list))))))

(deftest own-overlay-wanted-p-reads-the-asd-as-text
  (with-dirs ((dir (%scratch "wanted")))
    (ok (%oo :own-overlay-wanted-p (%put dir "a.asd" *native-asd*))
        "native-library and grovel-file: wanted (and #. is not evaluated)")
    (ok (%oo :own-overlay-wanted-p
             (%put dir "b.asd" "(defsystem \"b\" :components ((:CFFI-GROVEL-FILE \"g\")))"))
        "cffi-grovel, upper case: wanted")
    (ng (%oo :own-overlay-wanted-p (%put dir "c.asd" *plain-asd*)) "no natives: not wanted")
    (ng (%oo :own-overlay-wanted-p (merge-pathnames "missing.asd" dir)) "no file: not wanted")))

(deftest issue-596-custom-overlays-want-the-own-overlay
  "cl-repository#596: cl-stack-ssl names its natives in :overlays only."
  (with-dirs ((dir (%scratch "wanted")))
    (ok (%oo :own-overlay-wanted-p
             (%put dir "a.asd" "(defsystem \"a\" :properties (:cl-repo (:overlays ((:platform (:os \"linux\" :arch \"amd64\") :layers ((:role \"native-library\" :files ((\"lib/linux-amd64/libssl.so\" . \"libssl.so\")))))))))")))))

(deftest issue-571-client-sources-use-portable-external-formats
  "cl-repository#571: ABCL has no :latin-1 external format, and
   OWN-OVERLAY-WANTED-P failed every ABCL `ci install`. The client and its
   launcher helpers name the encoding :iso-8859-1, which every Lisp knows."
  (let* ((root (asdf:system-source-directory "cl-repository-client"))
         (files (append (directory (merge-pathnames "src/client/**/*.lisp" root))
                        (directory (merge-pathnames "roswell/*.lisp" root))))
         (bad (remove-if-not
               (lambda (f)
                 (search ":external-format :latin-1"
                         (uiop:read-file-string f :external-format :iso-8859-1)
                         :test #'char-equal))
               files)))
    (ok (> (length files) 10) "the sources were found")
    (ok (null bad) (format nil "no :latin-1 external format: ~s" bad))))

(deftest copy-own-overlay-fills-native-and-grovel-cache-only
  (with-dirs ((install (%install-tree)) (checkout (%checkout *native-asd*)))
    (let ((written (%oo :copy-own-overlay install checkout)))
      (ok (equal '("grovel-cache/grovel.cffi.lisp" "native/libuv.1.dylib" "native/uv.dll")
                 written)
          "the overlay files, sorted")
      (ok (equal "dylib bytes" (%text checkout "native/libuv.1.dylib")))
      (ok (equal "(grovel output)" (%text checkout "grovel-cache/grovel.cffi.lisp")))
      (ok (equal "(checkout source)" (%text checkout "src/package.lisp"))
          "sources stay the checkout's")
      (ok (null (%text checkout "README.md")) "nothing outside native/ and grovel-cache/")
      (let ((marker (and (probe-file (merge-pathnames ".cl-repo-own-overlay.sexp" checkout))
                         (with-open-file (in (merge-pathnames ".cl-repo-own-overlay.sexp" checkout))
                           (let ((*read-eval* nil)) (read in))))))
        (ok (equal (uiop:native-namestring install) (getf marker :from))
            "the marker names the install")
        (ok (equal written (getf marker :files)) "and lists the files"))
      (ok (null (%oo :copy-own-overlay install checkout)) "a second call writes nothing"))))

(deftest copy-own-overlay-never-overwrites
  (with-dirs ((install (%install-tree)) (checkout (%checkout *native-asd*)))
    (%put checkout "native/uv.dll" "locally built dll")
    (let ((written (%oo :copy-own-overlay install checkout)))
      (ok (equal '("grovel-cache/grovel.cffi.lisp" "native/libuv.1.dylib") written))
      (ok (equal "locally built dll" (%text checkout "native/uv.dll"))
          "the checkout's file is kept"))))

(deftest issue-595-what-the-checkout-builds-wins
  "cl-repository#595: published grovel output and libraries hid the ones of the
   checkout's own sources."
  (with-dirs ((install (%install-tree)) (checkout (%checkout *native-asd*)))
    (%put install "src/grovel.lisp" "(published grovel)")
    (%put checkout "src/grovel.lisp"
          (format nil "(published~c grovel)" #\Return))
    (ok (member "grovel-cache/grovel.cffi.lisp" (%oo :copy-own-overlay install checkout)
                :test #'string=)
        "the published grovel source, whatever its line endings: written")
    (ok (null (%oo :drop-outdated-overlay checkout)) "nothing outdated")
    (%put checkout "src/grovel.lisp" "(edited grovel)")
    (ok (equal '("grovel-cache/grovel.cffi.lisp") (%oo :drop-outdated-overlay checkout))
        "edited since: the published output goes")
    (ok (null (%text checkout "grovel-cache/grovel.cffi.lisp")))
    (ok (null (%oo :copy-own-overlay install checkout)) "and does not come back")
    (multiple-value-bind (os arch) (cl-repository-client/platform-resolver:detect-local-platform)
      (%put checkout (format nil "lib/~a-~a/libuv.1.dylib" os arch) "built here"))
    (%put checkout "native/uv.dll" "changed by hand")
    (ok (equal '("native/libuv.1.dylib") (%oo :drop-outdated-overlay checkout))
        "own libraries: the published ones go, a changed file stays")
    (ok (equal "changed by hand" (%text checkout "native/uv.dll")))
    (ok (equal '("native/uv.dll")
               (getf (%oo :own-overlay-marker checkout) :files))
        "the marker lists what is left")
    (ok (null (%oo :copy-own-overlay install checkout)))))

(deftest copy-own-overlay-with-nothing-to-copy-writes-no-marker
  (with-dirs ((install (%scratch "bare-install")) (checkout (%checkout *native-asd*)))
    (%put install "oo-506.asd" *native-asd*)
    (ok (null (%oo :copy-own-overlay install checkout)))
    (ok (null (probe-file (merge-pathnames ".cl-repo-own-overlay.sexp" checkout))))))

(deftest supply-own-overlay-installs-the-checkouts-version
  (with-dirs ((install (%install-tree)) (checkout (%checkout *native-asd*)))
    (let* ((calls '())
           (written (%oo :supply-own-overlay checkout "oo-506"
                         :install (lambda (name version)
                                    (push (list name version) calls)
                                    install))))
      (ok (equal '(("oo-506" "1.2.3")) calls) "asked for the checkout's name and .asd version")
      (ok (equal '("grovel-cache/grovel.cffi.lisp" "native/libuv.1.dylib" "native/uv.dll")
                 written))
      (ok (equal "dll bytes" (%text checkout "native/uv.dll"))))))

(deftest supply-own-overlay-skips-a-system-without-natives
  (with-dirs ((checkout (%checkout *plain-asd*)))
    (let ((called nil))
      (ok (null (%oo :supply-own-overlay checkout "oo-506"
                     :install (lambda (name version)
                                (declare (ignore name version))
                                (setf called t)
                                nil))))
      (ng called "no registry lookup"))))

(deftest supply-own-overlay-without-a-published-version-warns
  (with-dirs ((checkout (%checkout *native-asd*)))
    (let* ((type (%oo-symbol :own-overlay-unavailable))
           (seen nil)
           (result :unset))
      (ok (and type (subtypep type 'warning)) "own-overlay-unavailable is a warning")
      (handler-bind ((warning (lambda (c)
                                (when (and type (typep c type))
                                  (setf seen c)
                                  (muffle-warning c)))))
        (setf result (%oo :supply-own-overlay checkout "oo-506"
                          :install (lambda (name version) (declare (ignore name version)) nil))))
      (ok (null result) "nothing written")
      (ok seen "the warning was signalled")
      (when seen
        (ok (equal "oo-506" (funcall (%oo-symbol :own-overlay-unavailable-system) seen)))
        (ok (equal "1.2.3" (funcall (%oo-symbol :own-overlay-unavailable-version) seen))))
      (ok (null (probe-file (merge-pathnames "native/" checkout))) "no native/ made"))))

(deftest install-own-version-refuses-a-denied-system-already-installed
  "#559: source policy denies the system: an installed tree is not used."
  (with-dirs ((data (%scratch "data")))
    (let* ((cl-repository-client/installer:*systems-root* (merge-pathnames "systems/" data))
           (local (merge-pathnames "own-overlay/systems/oo-559/1.0.0/" data)))
      (%put local ".cl-repo-digest" "sha256:abc")
      (ok (cl-repository-client/installer:installed-index-digest local)
          "the fake install is recognised")
      (ok (equal (truename local)
                 (truename (%oo :install-own-version "oo-559" "1.0.0")))
          "allowed: the installed tree is used")
      (cl-repository-client/source-policy:with-policy-overrides (:deny '("oo-559"))
        (ok (null (%oo :install-own-version "oo-559" "1.0.0"))
            "denied: not used")))))

(deftest install-own-version-stays-out-of-the-systems-store
  "#594: the published copy is installed beside the systems store, in
   own-overlay/systems/, where no ASDF :tree scan finds it in place of the
   checkout. A copy in the systems store is not what it uses."
  (with-dirs ((data (%scratch "data")))
    (let* ((store (merge-pathnames "systems/" data))
           (cl-repository-client/installer:*systems-root* store)
           (cl-repository-client/quickload:*registries* '())
           (in-store (merge-pathnames "oo-594/1.0.0/" store))
           (own (merge-pathnames "own-overlay/systems/oo-594/1.0.0/" data)))
      (%put in-store ".cl-repo-digest" "sha256:abc")
      (ok (null (%oo :install-own-version "oo-594" "1.0.0"))
          "a tree in the systems store is not the own overlay's install")
      (%put own ".cl-repo-digest" "sha256:abc")
      (ok (equal (truename own) (truename (%oo :install-own-version "oo-594" "1.0.0")))
          "the tree beside the store is")
      (ok (equal (truename store)
                 (truename (cl-repository-client/installer:systems-root)))
          "the systems root is unchanged afterwards"))))

(deftest supply-own-overlay-continue-gives-no-unavailable-warning
  "#560: a handler that invokes CONTINUE (offline) gets no second warning."
  (with-dirs ((checkout (%checkout *native-asd*)))
    (let ((warnings '())
          (result :unset))
      (handler-bind ((warning (lambda (c) (push c warnings) (muffle-warning c)))
                     (error (lambda (e)
                              (let ((r (find-restart 'continue e)))
                                (when r (invoke-restart r))))))
        (setf result (%oo :supply-own-overlay checkout "oo-506"
                          :install (lambda (name version)
                                     (declare (ignore name version))
                                     (error "registry unreachable")))))
      (ok (null result) "nothing written")
      (ok (null warnings) (format nil "no warning: ~a" warnings)))))

#+sbcl
(deftest cmd-test-and-cmd-sync-take-own-overlay
  ;; run and bundle sync too: --no-own-overlay reaches them (#561)
  (dolist (cmd '(cl-repository-client/project:cmd-test cl-repository-client/project:cmd-sync
                 cl-repository-client/project:cmd-run cl-repository-client/bundle:cmd-bundle))
    (ok (member "OWN-OVERLAY" (%key-names cmd) :test #'string=)
        (format nil "~(~a~) takes :own-overlay" cmd))))
