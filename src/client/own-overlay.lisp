(defpackage :cl-repository-client/own-overlay
  (:use :cl)
  (:import-from :cl-oci/runtime #:msg)
  (:import-from :cl-oci-client/conditions #:registry-error)
  (:import-from :cl-repository-client/registry-auth #:absent-package-error-p)
  (:import-from :cl-oci/system-names #:oci-package-name)
  (:import-from :cl-repository-client/installer
                #:install-system #:install-result-path #:system-install-path
                #:installed-index-digest #:*systems-root* #:store-directory)
  (:import-from :cl-repository-client/quickload #:*registries*)
  (:import-from :cl-repository-client/registry-entry #:registry-url #:registry-namespace #:registry-type)
  (:import-from :cl-repository-client/source-policy #:system-denied-p #:registry-allowed-p)
  (:import-from :cl-repository-client/dep-satisfy #:asd-form-version)
  (:import-from :cl-repository-client/platform-resolver #:detect-local-platform)
  (:import-from :cl-repository-client/asd-text #:find-defsystem-span #:plist-value-span)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:read-sexp-file)
  (:export #:own-overlay-wanted-p
           #:copy-own-overlay
           #:drop-outdated-overlay
           #:supply-own-overlay
           #:install-own-version
           #:own-overlay-systems-root
           #:own-overlay-unavailable
           #:own-overlay-unavailable-system
           #:own-overlay-unavailable-version
           #:+own-overlay-marker+))

(in-package :cl-repository-client/own-overlay)

;;; cl-repository#506: a checkout of a system with natives gets the files
;;; its own published version carries (native/, grovel-cache/), so a clean
;;; clone runs without the C toolchain.

(defparameter +own-overlay-marker+ ".cl-repo-own-overlay.sexp"
  "The checkout file that lists what COPY-OWN-OVERLAY wrote.")

(defparameter +overlay-directories+ '("native/" "grovel-cache/")
  "The install subdirectories copied into the checkout; nothing else is.")

(defparameter +native-needles+
  '(":native-library" "grovel-file" "cffi-grovel"
    ;; :role of a layer in :cl-repo :overlays (#596)
    "\"native-library\""))

(define-condition own-overlay-unavailable (warning)
  ((system :initarg :system :reader own-overlay-unavailable-system)
   (version :initarg :version :initform nil :reader own-overlay-unavailable-version))
  (:report (lambda (c s)
             (format s "~a ~:[(no literal :version)~;~:*~a~] has no published native ~
                        libraries or grovel files for this platform; the test goes on ~
                        without them"
                     (own-overlay-unavailable-system c)
                     (own-overlay-unavailable-version c))))
  (:documentation "SUPPLY-OWN-OVERLAY found no published copy of the checkout's
   exact version. Signalled with WARN: MUFFLE-WARNING silences it."))

(defun own-overlay-wanted-p (asd-file)
  "True when the text of ASD-FILE mentions :native-library, grovel-file,
   cffi-grovel or an overlay layer of role \"native-library\" (any case).
   Reads text only: never READs or loads the file. False for a missing file."
  (let ((file (probe-file asd-file)))
    (and file
         (not (uiop:directory-pathname-p file))
         ;; ISO-8859-1 never fails to decode, and the needles are ASCII.
         ;; Every Lisp knows this name; ABCL has no :latin-1 (#571).
         (let ((text (uiop:read-file-string file :external-format :iso-8859-1)))
           (and (some (lambda (needle) (search needle text :test #'char-equal))
                      +native-needles+)
                t)))))

(defun overlay-files (install-dir)
  "Relative paths (strings, / separators) of the files under INSTALL-DIR's
   overlay directories, sorted. Built from names, so a /var → /private/var
   truename never leaks into them."
  (let ((found '()))
    (labels ((walk (dir prefix)
               (dolist (file (uiop:directory-files dir))
                 (push (concatenate 'string prefix (file-namestring file)) found))
               (dolist (sub (uiop:subdirectories dir))
                 (walk sub (concatenate 'string prefix
                                        (car (last (pathname-directory sub))) "/")))))
      (dolist (sub +overlay-directories+)
        (let ((root (uiop:subpathname install-dir sub)))
          (when (uiop:directory-exists-p root)
            (walk root sub)))))
    (sort found #'string<)))

(defun copy-octets (from to)
  "Copy FROM's bytes to TO when TO does not exist. True when written. A
   failed copy leaves no partial file: WITH-OPEN-FILE closes TO with :ABORT
   on a non-local exit."
  (with-open-file (out to :direction :output :element-type '(unsigned-byte 8)
                          :if-exists nil :if-does-not-exist :create)
    (when out
      (with-open-file (in from :element-type '(unsigned-byte 8))
        (uiop:copy-stream-to-stream in out :element-type '(unsigned-byte 8)))
      t)))

(defun own-overlay-marker (checkout)
  "CHECKOUT's marker, (:from <install dir> :files (...)), or NIL."
  (let ((marker (read-sexp-file (merge-pathnames +own-overlay-marker+ checkout))))
    (and (listp marker) marker)))

(defun same-octets-p (a b)
  "True when the files A and B exist and hold the same bytes."
  (with-open-file (x a :element-type '(unsigned-byte 8) :if-does-not-exist nil)
    (with-open-file (y b :element-type '(unsigned-byte 8) :if-does-not-exist nil)
      (and x y
           (= (file-length x) (file-length y))
           (loop with p = (make-array 65536 :element-type '(unsigned-byte 8))
                 with q = (make-array 65536 :element-type '(unsigned-byte 8))
                 for n = (read-sequence p x)
                 for m = (read-sequence q y)
                 always (and (= n m) (not (mismatch p q :end1 n :end2 m)))
                 until (< n 65536))))))

(defun same-text-p (a b)
  "True when the files A and B exist and differ in line endings at most."
  (flet ((text (file)
           (and (probe-file file)
                (remove #\Return (uiop:read-file-string file :external-format :iso-8859-1)))))
    (let ((a (text a)) (b (text b)))
      (and a b (string= a b)))))

(defun source-files-named (name root)
  "Relative paths (strings) of the files NAME below ROOT, outside the overlay
   directories."
  (labels ((walk (dir prefix)
             (append (when (probe-file (uiop:subpathname dir name))
                       (list (concatenate 'string prefix name)))
                     (loop for sub in (uiop:subdirectories dir)
                           for path = (concatenate 'string prefix
                                                   (car (last (pathname-directory sub))) "/")
                           unless (member path +overlay-directories+ :test #'string=)
                             append (walk sub path)))))
    (walk (uiop:ensure-directory-pathname root) "")))

(defun built-here-reason (file install checkout)
  "Why CHECKOUT is better off without the published overlay file FILE of
   INSTALL, a phrase, or NIL (#595). native/ gives way to libraries the
   checkout built (lib/<os>-<arch>/), and grovel-cache/NAME.cffi.lisp to a
   NAME.lisp that is not the published one: its grovel output is another."
  (cond
    ((uiop:string-prefix-p "native/" file)
     (multiple-value-bind (os arch) (detect-local-platform)
       (let ((built (format nil "lib/~a-~a/" os arch)))
         (when (uiop:directory-files (uiop:subpathname checkout built))
           (format nil "the checkout has its own ~a" built)))))
    ((uiop:string-suffix-p file ".cffi.lisp")
     (let* ((name (subseq file (1+ (position #\/ file :from-end t))
                          (- (length file) (length ".cffi.lisp"))))
            (changed (find-if-not (lambda (source)
                                    (same-text-p (uiop:subpathname install source)
                                                 (uiop:subpathname checkout source)))
                                  (source-files-named (format nil "~a.lisp" name) install))))
       (when changed
         (format nil "~a differs from the published one" changed))))))

(defun drop-outdated-overlay (checkout)
  "Delete the overlay files an earlier COPY-OWN-OVERLAY wrote to CHECKOUT that
   have since a BUILT-HERE-REASON. Only a file that still is the published one
   byte for byte goes. → the relative paths deleted."
  (let* ((checkout (uiop:ensure-directory-pathname checkout))
         (marker (own-overlay-marker checkout))
         (install (and marker (uiop:parse-native-namestring (getf marker :from)
                                                            :ensure-directory t)))
         (dropped (and install
                       (uiop:directory-exists-p install)
                       (loop for file in (getf marker :files)
                             for target = (uiop:subpathname checkout file)
                             for reason = (built-here-reason file install checkout)
                             when (and reason
                                       (same-octets-p target (uiop:subpathname install file)))
                               collect file
                               and do (delete-file target)
                                      (msg "~&; cl-repo: ~a removed: ~a~%" file reason)))))
    (when dropped
      (write-own-overlay-marker checkout install
                                (set-difference (getf marker :files) dropped :test #'string=)))
    dropped))

(defun write-own-overlay-marker (checkout install-dir files)
  "Make CHECKOUT's marker list FILES, from INSTALL-DIR; no FILES, no marker."
  (let ((marker (merge-pathnames +own-overlay-marker+ checkout)))
    (if files
        (with-atomic-output-file (out marker)
          (with-standard-io-syntax
              ;; plain "..." for a base-string namestring, not #A((n) base-char . ...)
              (let ((*print-readably* nil))
                (prin1 (list :from (uiop:native-namestring install-dir)
                             :files (sort (remove-duplicates files :test #'string=) #'string<))
                       out)
                (terpri out))))
        (uiop:delete-file-if-exists marker))))

(defun copy-own-overlay (install-dir checkout)
  "Copy every file under INSTALL-DIR's native/ and grovel-cache/ to the same
   relative place in CHECKOUT when CHECKOUT has no file there and builds none
   of its own (BUILT-HERE-REASON); an existing file is never overwritten.
   Records what was written in CHECKOUT's .cl-repo-own-overlay.sexp, (:from
   \"<install dir>\" :files (...)), merged with what an earlier call listed.
   → the relative paths written (strings, / separators, sorted); NIL, and no
   marker, when nothing was copied."
  (let* ((install (uiop:ensure-directory-pathname install-dir))
         (checkout (uiop:ensure-directory-pathname checkout))
         (written
           (loop for rel in (overlay-files install)
                 for target = (uiop:subpathname checkout rel)
                 for reason = (and (not (probe-file target))
                                   (built-here-reason rel install checkout))
                 when reason
                   do (msg "~&; cl-repo: published ~a not written: ~a~%" rel reason)
                 unless (or reason (probe-file target))
                   when (progn (ensure-directories-exist target)
                          (copy-octets (uiop:subpathname install rel) target))
                     collect rel)))
    (when written
      (write-own-overlay-marker checkout install
                                (append (getf (own-overlay-marker checkout) :files) written)))
    written))

(defun checkout-version (asd name)
  "The literal :version string of NAME in ASD, read as data; NIL when none."
  (or (asd-form-version asd name)
      ;; the reader gave up (a package prefix this image lacks): the text
      (let ((text (uiop:read-file-string asd)))
        (multiple-value-bind (start end) (find-defsystem-span text name)
          (when start
            (multiple-value-bind (vs ve) (plist-value-span text start end ":version" :skip 2)
              (when (and vs (< (1+ vs) ve)
                         (char= (char text vs) #\")
                         (char= (char text (1- ve)) #\"))
                (subseq text (1+ vs) (1- ve)))))))))

(defun own-overlay-systems-root ()
  "Where INSTALL-OWN-VERSION installs: own-overlay/systems/ beside the
   systems store. The systems store is an ASDF :tree, and a copy of the
   system under test there shadowed the checkout in a later ASDF load
   (#594); this directory is not searched."
  (store-directory "own-overlay/systems"))

(defun install-own-version (name version)
  "The default INSTALL of SUPPLY-OWN-OVERLAY: install NAME at exactly
   VERSION (its platform overlay included) from the registries source policy
   allows, through INSTALL-SYSTEM as dependencies are, and return the install
   directory. The install goes to OWN-OVERLAY-SYSTEMS-ROOT, outside the
   systems store, so no ASDF search finds it in place of the checkout (#594).
   NIL when no registry has that tag. Not recorded in cl-repo.lock.
   A tree already installed there is used with no network call.
   Needs *REGISTRIES* (CMD-SYNC fills it)."
  (check-type name string)
  (check-type version string)
  (let* ((*systems-root* (own-overlay-systems-root))
         (package (oci-package-name name))
         (local (system-install-path package version)))
    (cond
      ;; denied first: an installed tree of a denied system is not used (#559)
      ((system-denied-p name) nil)
      ((and (uiop:directory-exists-p local) (installed-index-digest local)) local)
      (t
       (dolist (entry *registries* nil)
         (let ((url (registry-url entry))
               (ns (registry-namespace entry))
               (type (registry-type entry)))
           (when (registry-allowed-p name url)
             (let ((result (handler-case
                               (install-system url (if (eq type :ocicl)
                                                       package
                                                       (format nil "~a/~a" ns package))
                                               version :type type)
                             (registry-error (e)
                               (if (absent-package-error-p e) nil (error e))))))
               (when result
                 (return (install-result-path result)))))))))))

(defun supply-own-overlay (checkout system &key (install #'install-own-version))
  "Give CHECKOUT the published natives of its primary system SYSTEM
   (CHECKOUT/<system>.asd). When OWN-OVERLAY-WANTED-P is false: NIL, INSTALL
   is not called. Otherwise call INSTALL with SYSTEM and the .asd's literal
   :version, and COPY-OWN-OVERLAY from the directory it returns. INSTALL
   returning NIL (or no literal :version): warn OWN-OVERLAY-UNAVAILABLE, write
   nothing, NIL. Restart CONTINUE around INSTALL goes on without the natives
   and without that warning (the handler reported why). → the relative paths
   written, as COPY-OWN-OVERLAY."
  (check-type system string)
  (let* ((checkout (uiop:ensure-directory-pathname checkout))
         (asd (merge-pathnames (format nil "~a.asd" system) checkout)))
    (when (own-overlay-wanted-p asd)
      (let* ((version (checkout-version asd system))
             (dir (and version
                       (restart-case (funcall install system version)
                         (continue ()
                           :report "Go on without the system's own published natives."
                           ;; the handler that chose this said why: no second
                           ;; warning that nothing is published (#560)
                           (return-from supply-own-overlay nil))))))
        (cond (dir (copy-own-overlay dir checkout))
              (t (warn 'own-overlay-unavailable :system system :version version)
                 nil))))))
