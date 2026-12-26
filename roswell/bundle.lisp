;;;; The image side of `cl-repo bundle` (cl-repository#321). SBCL only.
;;;;
;;;; Loaded as source into a fresh image once the project's system has loaded.
;;;; SAVE copies the native libraries the image opened from the install tree
;;;; or the checkout into the bundle's lib/ (next to the executable on
;;;; Windows), then saves an executable with UIOP:DUMP-IMAGE. When the
;;;; executable starts, an init hook opens every library again in the order
;;;; SBCL itself would reopen them (cl-repository#351): a copied one from the
;;;; bundle, any other one (a system library, opened by name or from an OS
;;;; directory) as the build named it. ASDF's dump hook clears its
;;;; configuration, so the executable never looks at the build machine's
;;;; source registry.
;;;;
;;;; Links between libraries (cl-repository#350, #353):
;;;; - macOS: a copied library's non-OS dependencies are copied too and linked
;;;;   as @loader_path/<file>; the runtime's (Homebrew zstd) as
;;;;   @executable_path/lib/<file>, on a patched copy of the runtime that the
;;;;   save prepends. install_name_tool + an ad hoc codesign.
;;;; - Linux: a copied library's non-OS dependencies are copied too and opened
;;;;   first, by absolute path: the dynamic linker then finds them by soname.
;;;;   The runtime's get $ORIGIN/lib through patchelf when it is installed.
;;;; - Windows: the libraries sit next to the executable, where Windows looks.

(defpackage :cl-repo-bundle
  (:use :cl)
  (:export #:save #:copied-library-p #:library-directory-name
           #:reopen-order #:os-library-p #:parse-otool-dependencies
           #:parse-ldd-dependencies #:dependencies-first))

(in-package :cl-repo-bundle)

(defvar *libraries* '()
  "What the executable opens at start, in order: (FILE-NAME COPIED-P ORIGINAL).
   FILE-NAME is the bundled file name when COPIED-P, else the build's
   designator. ORIGINAL is the namestring the build opened.")

(defparameter *os-library-prefixes*
  '("/usr/lib/" "/usr/lib64/" "/lib/" "/lib64/" "/System/" "/usr/libexec/")
  "Directories of the OS's own libraries: such a library is opened from the
   same path on the target, never copied.")

(defun library-directory-name ()
  "Where the bundle keeps its libraries, relative to the executable: Windows
   finds a DLL's own dependencies next to the executable."
  (if (uiop:os-windows-p) "" "lib/"))

(defun os-library-p (namestring)
  "T when NAMESTRING is in one of the OS's library directories."
  (if (uiop:os-windows-p)
      (and (search ":\\windows\\" (string-downcase namestring)) t)
      (some (lambda (prefix) (uiop:string-prefix-p prefix namestring))
            *os-library-prefixes*)))

(defun copied-library-p (namestring)
  "T when the library at NAMESTRING goes into the bundle: an absolute path
   outside the OS's library directories (the install tree, the checkout, a
   package manager's prefix). A bare name is the dynamic linker's to find."
  (and (stringp namestring)
       (uiop:absolute-pathname-p (uiop:parse-native-namestring namestring))
       (not (os-library-p namestring))
       (probe-file namestring)
       t))

(defun shared-objects ()
  "The image's shared objects in the order SBCL reopens them at start (the
   order of SB-ALIEN::*SHARED-OBJECTS*): (namestring . object). That is the
   build's load order; the first library to define a symbol wins it, so the
   bundle keeps it (macOS: Security.framework brings LibreSSL, #351)."
  (loop for obj in sb-alien::*shared-objects*
        for name = (or (ignore-errors (sb-alien::shared-object-namestring obj))
                       (ignore-errors (namestring (sb-alien::shared-object-pathname obj))))
        when name collect (cons name obj)))

(defun reopen-order ()
  "The namestrings of the image's shared objects in the order the executable
   opens them."
  (mapcar #'car (shared-objects)))

;;; --- Tools -------------------------------------------------------------------

(defun tool (name)
  "The absolute path of the program NAME on PATH, or NIL."
  (let ((path (uiop:getenv "PATH")))
    (when path
      (loop for dir in (uiop:split-string path :separator (string (uiop:inter-directory-separator)))
            for file = (and (plusp (length dir))
                            (probe-file (merge-pathnames name (uiop:ensure-directory-pathname dir))))
            when file return (uiop:native-namestring file)))))

(defun run (&rest command)
  "Run COMMAND; its output on success, NIL (and a warning) on failure."
  (multiple-value-bind (out err code)
      (uiop:run-program command :output :string :error-output :string
                                :ignore-error-status t)
    (if (eql code 0)
        out
        (progn (warn "cl-repo bundle: ~{~a~^ ~} failed: ~a" command (string-trim '(#\Newline) err))
               nil))))

(defun parse-otool-dependencies (text)
  "The install names `otool -L` lists in TEXT (the first line is the file)."
  (loop for line in (rest (uiop:split-string text :separator '(#\Newline)))
        for trimmed = (string-trim '(#\Space #\Tab) line)
        for paren = (search " (" trimmed)
        when (and paren (plusp paren))
          collect (subseq trimmed 0 paren)))

(defun parse-ldd-dependencies (text)
  "((soname . path) ...) from `ldd` output TEXT, for the lines that resolve to
   a file."
  (loop for line in (uiop:split-string text :separator '(#\Newline))
        for arrow = (search " => " line)
        for rest = (and arrow (string-trim '(#\Space #\Tab) (subseq line (+ arrow 4))))
        for paren = (and rest (search " (" rest))
        for path = (and rest (if paren (subseq rest 0 paren) rest))
        when (and path (plusp (length path)) (char= (char path 0) #\/))
          collect (cons (string-trim '(#\Space #\Tab) (subseq line 0 arrow)) path)))

(defun dependencies-first (names deps)
  "NAMES in the order given, each preceded by the names DEPS (a function of a
   name) returns for it that came later or not at all, recursively."
  (let ((done '()) (out '()))
    (labels ((visit (name trail)
               (unless (or (member name done :test #'equal)
                           (member name trail :test #'equal))
                 (dolist (d (funcall deps name))
                   (visit d (cons name trail)))
                 (push name done)
                 (push name out))))
      (dolist (n names) (visit n '())))
    (nreverse out)))

;;; --- Copying -------------------------------------------------------------------

(defvar *copied* '()
  "Files copied into the bundle: (truename-string . bundled file name).")

(defvar *linked* '()
  "Files whose macOS links LINK-MACOS has handled.")

(defun copy-into (source lib-dir &optional (name (file-namestring source)))
  "Copy SOURCE into LIB-DIR as NAME unless the same file is there already.
   Returns the bundled file name."
  (let* ((true (uiop:native-namestring (truename source)))
         (known (or (cdr (assoc true *copied* :test #'string=))
                    ;; already in the bundle: a bundled library's $ORIGIN
                    ;; or @loader_path dependency resolves to its neighbour
                    (and (probe-file lib-dir)
                         (equal (uiop:pathname-directory-pathname (truename source))
                                (truename lib-dir))
                         (file-namestring (truename source))))))
    (or known
        (let ((target (merge-pathnames name lib-dir)))
          (ensure-directories-exist target)
          (uiop:copy-file true target)
          (push (cons true name) *copied*)
          name))))

(defun macos-dependency-source (dep from-dir)
  "The file a dependency install name DEP of a library in FROM-DIR names, or
   NIL when it is the OS's or not there."
  (let ((file (cond ((or (uiop:string-prefix-p "@loader_path/" dep)
                         (uiop:string-prefix-p "@rpath/" dep)
                         (uiop:string-prefix-p "@executable_path/" dep))
                     (merge-pathnames (subseq dep (1+ (position #\/ dep))) from-dir))
                    ((os-library-p dep) nil)
                    (t (uiop:parse-native-namestring dep)))))
    (and file (probe-file file))))

(defun link-macos (file from-dir lib-dir prefix)
  "Copy FILE's non-OS dependencies (found from FROM-DIR, the directory of its
   original) into LIB-DIR and point FILE at them as PREFIX<name>; each copied
   dependency gets the same treatment. Ad hoc signs what changed."
  (when (member (uiop:native-namestring file) *linked* :test #'string=)
    (return-from link-macos))
  (push (uiop:native-namestring file) *linked*)
  (let ((otool (tool "otool")) (int (tool "install_name_tool")) (codesign (tool "codesign")))
    (unless (and otool int)
      (warn "cl-repo bundle: no otool/install_name_tool (Xcode command line tools); links of ~a stay as built"
            (file-namestring file))
      (return-from link-macos))
    (let* ((text (run otool "-L" (uiop:native-namestring file)))
           (id (let ((d (run otool "-D" (uiop:native-namestring file))))
                 (and d (second (uiop:split-string (string-trim '(#\Newline) d)
                                                   :separator '(#\Newline))))))
           (changes '()))
      (dolist (dep (and text (parse-otool-dependencies text)))
        (unless (equal dep id)
          (let ((source (macos-dependency-source dep from-dir)))
            (when (and source (not (os-library-p (uiop:native-namestring source))))
              (let* ((name (copy-into source lib-dir (file-namestring (uiop:parse-native-namestring dep))))
                     (want (concatenate 'string "@loader_path/" name)))
                (link-macos (merge-pathnames name lib-dir)
                            (uiop:pathname-directory-pathname (truename source))
                            lib-dir "@loader_path/")
                (let ((want (if (string= prefix "@loader_path/") want (concatenate 'string prefix name))))
                  (unless (string= dep want)
                    (push (list "-change" dep want) changes))))))))
      ;; A copied library's own name: no build-machine path left in the bundle.
      (let ((own (concatenate 'string "@loader_path/" (file-namestring file))))
        (when (and id (not (string= id own)))
          (push (list "-id" own) changes)))
      (when changes
        (apply #'run int (append (reduce #'append (reverse changes))
                                 (list (uiop:native-namestring file))))
        (when codesign
          (run codesign "-f" "-s" "-" (uiop:native-namestring file)))))))

(defun linux-dependencies (file)
  "Non-OS libraries FILE needs, as `ldd` resolves them: ((soname . path) ...)."
  (let* ((ldd (tool "ldd"))
         (text (and ldd (run ldd (uiop:native-namestring file)))))
    (remove-if (lambda (entry) (os-library-p (cdr entry)))
               (and text (parse-ldd-dependencies text)))))

(defun bundle-linux-dependencies (lib-dir)
  "Copy the non-OS dependencies of the copied libraries into LIB-DIR. Returns
   (bundled-name . bundled names it needs) for every copied library, the new
   ones included."
  (let ((needs '()) (queue (mapcar #'cdr *copied*)))
    (loop while queue
          do (let* ((name (pop queue))
                    (deps (loop for (soname . path) in (linux-dependencies (merge-pathnames name lib-dir))
                                collect (copy-into path lib-dir soname))))
               (dolist (d deps)
                 (unless (or (assoc d needs :test #'string=) (string= d name)
                             (member d queue :test #'string=))
                   (push d queue)))
               (push (cons name deps) needs)))
    needs))

;;; --- The runtime (#353) ----------------------------------------------------------

(defvar *patched-runtime* nil
  "The runtime copy the save prepends, when the runtime's links were changed.")

(defun runtime-namestring ()
  (and sb-ext:*runtime-pathname* (uiop:native-namestring sb-ext:*runtime-pathname*)))

(defun bundle-runtime-dependencies (lib-dir output)
  "Copy the libraries the SBCL runtime links from outside the OS into LIB-DIR
   and save from a copy of the runtime that finds them there. Returns the
   copied names."
  (let ((runtime (runtime-namestring))
        (before (mapcar #'cdr *copied*)))
    (when (and runtime (probe-file runtime))
      (cond
        ((uiop:os-macosx-p)
         (let* ((otool (tool "otool"))
                (deps (and otool (let ((text (run otool "-L" runtime)))
                                   (and text (parse-otool-dependencies text)))))
                (outside (remove-if-not (lambda (d) (macos-dependency-source d (uiop:pathname-directory-pathname runtime)))
                                        deps)))
           (when outside
             (let ((copy (make-pathname :name (format nil ".~a-runtime" (pathname-name output))
                                        :type nil :defaults output)))
               (uiop:copy-file runtime copy)
               (link-macos copy (uiop:pathname-directory-pathname (truename runtime))
                           lib-dir "@executable_path/lib/")
               (setf *patched-runtime* copy)))))
        ((uiop:os-windows-p) nil)
        (t
         (let ((outside (linux-dependencies runtime)))
           (when outside
             (dolist (entry outside)
               (copy-into (cdr entry) lib-dir (car entry)))
             (let ((patchelf (tool "patchelf")))
               (if patchelf
                   (let ((copy (make-pathname :name (format nil ".~a-runtime" (pathname-name output))
                                              :type nil :defaults output)))
                     (uiop:copy-file runtime copy)
                     (when (run patchelf "--set-rpath" "$ORIGIN/lib" (uiop:native-namestring copy))
                       (setf *patched-runtime* copy)))
                   (warn "cl-repo bundle: the SBCL runtime links ~{~a~^, ~} from outside the OS; copied to lib/, but without patchelf the executable still looks for them where the build machine has them"
                         (mapcar #'cdr outside))))))))
      (when *patched-runtime*
        ;; The runtime save-lisp-and-die prepends (runtime.c, save.c); a
        ;; malloc'd string, which the save's GC leaves alone.
        (setf (sb-alien:extern-alien "sbcl_runtime" sb-alien:system-area-pointer)
              (sb-alien:alien-sap (sb-alien:make-alien-string
                                   (uiop:native-namestring *patched-runtime*))))))
    (set-difference (mapcar #'cdr *copied*) before :test #'string=)))

;;; --- Bundling -----------------------------------------------------------------

(defun bundle-libraries (lib-dir)
  "Copy the libraries to bundle into LIB-DIR and record what the executable
   opens at start. Every shared object is marked not to be reopened by SBCL's
   own start-up, which knows only the build's paths. Returns the copied files."
  (setf *libraries* '())
  (dolist (entry (shared-objects))
    (destructuring-bind (name . obj) entry
      (setf (sb-alien::shared-object-dont-save obj) t)
      (if (copied-library-p name)
          (push (list (copy-into (probe-file name) lib-dir) t name) *libraries*)
          (push (list name nil name) *libraries*))))
  (setf *libraries* (nreverse *libraries*))
  (cond
    ((uiop:os-macosx-p)
     (dolist (entry *libraries*)
       (destructuring-bind (file copied original) entry
         (when copied
           (link-macos (merge-pathnames file lib-dir)
                       (uiop:pathname-directory-pathname (truename original))
                       lib-dir "@loader_path/")))))
    ((uiop:os-windows-p) nil)
    (t
     ;; Open a copied library's dependencies before it, by absolute path.
     (let* ((needs (bundle-linux-dependencies lib-dir))
            (order (dependencies-first
                    (mapcar #'first *libraries*)
                    (lambda (name) (cdr (assoc name needs :test #'string=))))))
       (setf *libraries*
             (loop for name in order
                   collect (or (find name *libraries* :key #'first :test #'string=)
                               (list name t name)))))))
  (reverse (mapcar #'cdr *copied*)))

(defun licence-files (root)
  "The licence and notice files of the package at ROOT, as (relative namestring
   . file): LICENSE*, LICENCE*, COPYING*, COPYRIGHT*, NOTICE* and THIRD-PARTY*
   at the root, and everything under LICENSES/."
  (flet ((named-p (name prefixes)
           (let ((name (substitute #\- #\_ (string-upcase name))))
             (some (lambda (p) (uiop:string-prefix-p p name)) prefixes)))
         (entry (file)
           (cons (uiop:unix-namestring (uiop:enough-pathname file root)) file)))
    (let ((files (loop for file in (uiop:directory-files root)
                       when (named-p (file-namestring file)
                                     '("LICENSE" "LICENCE" "COPYING" "COPYRIGHT" "NOTICE" "THIRD-PARTY"))
                         collect (entry file))))
      (dolist (dir (uiop:subdirectories root))
        (when (named-p (first (last (pathname-directory dir))) '("LICENSES" "LICENCES"))
          (uiop:collect-sub*directories
           dir (constantly t) (constantly t)
           (lambda (sub)
             (dolist (file (uiop:directory-files sub))
               (push (entry file) files))))))
      (sort files #'string< :key #'car))))

(defun library-owner (file)
  "The package the library FILE (a truename) came with, as (name . root): the
   innermost directory that holds FILE among those of the registered systems
   and its Homebrew keg (Cellar/<name>/<version>/). NIL when there is none."
  (let ((owner nil) (depth 0)
        (keg (member "Cellar" (pathname-directory file) :test #'equal)))
    (when (third keg)
      (let ((directory (append (ldiff (pathname-directory file) keg) (subseq keg 0 3))))
        (setf depth (length directory)
              owner (cons (second keg)
                          (make-pathname :name nil :type nil :version nil
                                         :directory directory :defaults file)))))
    (dolist (name (asdf:registered-systems) owner)
      (let* ((system (asdf:registered-system name))
             (dir (and system (asdf:system-source-directory system)))
             (root (and dir (uiop:probe-file* dir :truename t))))
        (when (and root (uiop:subpathp file root))
          (let ((length (length (pathname-directory root)))
                (primary (asdf:primary-system-name name)))
            (when (or (> length depth)
                      (and (= length depth) (string< primary (car owner))))
              (setf owner (cons primary root) depth length))))))))

(defun bundle-licences (directory)
  "Copy the licence and notice files that travel with the copied libraries into
   DIRECTORY, one subdirectory per package (#580). Returns the package names,
   and the bundled names of the libraries that came with no such file."
  (let ((owners '()) (without '()))
    (loop for (true . name) in (reverse *copied*)
          for owner = (library-owner (uiop:parse-native-namestring true))
          for files = (and owner (licence-files (cdr owner)))
          do (cond ((null files) (push name without))
                   ((not (member (car owner) owners :test #'string=))
                    (push (car owner) owners)
                    (loop for (relative . file) in files
                          for target = (merge-pathnames
                                        (uiop:parse-unix-namestring relative)
                                        (uiop:subpathname directory (car owner) :type :directory))
                          do (ensure-directories-exist target)
                             (uiop:copy-file file target)))))
    (values (nreverse owners) (nreverse without))))

(defun executable-directory ()
  (uiop:pathname-directory-pathname
   (or sb-ext:*runtime-pathname* (first sb-ext:*posix-argv*))))

(defun substitute-strings (map tree)
  "TREE with every string that is a key of MAP (an alist) replaced."
  (cond ((stringp tree) (or (cdr (assoc tree map :test #'string=)) tree))
        ((consp tree) (cons (substitute-strings map (car tree))
                            (substitute-strings map (cdr tree))))
        (t tree)))

(defun repoint-cffi-libraries (map)
  "CFFI's records of the copied libraries name the bundled files: their
   handle and pathname, and a spec that named the build's path, so a library
   that reloads itself (cl+ssl:reload) opens the bundled copy (#350)."
  (let* ((package (find-package "CFFI"))
         (table (and package (find-symbol "*FOREIGN-LIBRARIES*" package))))
    (when (and table (boundp table) (hash-table-p (symbol-value table)))
      (flet ((slot (name) (find-symbol name package)))
        (loop for lib being the hash-values of (symbol-value table)
              do (ignore-errors
                  (dolist (name '("HANDLE" "PATHNAME"))
                    (let ((slot (slot name)))
                      (when (and slot (slot-boundp lib slot) (slot-value lib slot))
                        (let ((new (cdr (assoc (uiop:native-namestring (slot-value lib slot)) map
                                               :test #'string=))))
                          (when new
                            (setf (slot-value lib slot) (pathname new)))))))
                  (let ((spec (slot "SPEC")))
                    (when (and spec (slot-boundp lib spec))
                      (setf (slot-value lib spec)
                            (substitute-strings map (slot-value lib spec)))))))))))

(defun reopen-libraries ()
  "The executable's first init hook: open the libraries again, the bundled ones
   from its own directory, and point CFFI at them. CFFI's search path becomes
   that directory."
  (let ((dir (merge-pathnames (library-directory-name) (executable-directory)))
        (map '()))
    (let ((dirs (and (find-package "CFFI")
                     (find-symbol "*FOREIGN-LIBRARY-DIRECTORIES*" "CFFI"))))
      (when (and dirs (boundp dirs))
        (setf (symbol-value dirs) (list dir))))
    (loop for (file copied original) in *libraries*
          for path = (if copied (uiop:native-namestring (merge-pathnames file dir)) file)
          do (sb-int:with-float-traps-masked (:overflow :invalid :divide-by-zero :inexact :underflow)
               (sb-alien:load-shared-object path :dont-save t))
             (when (and copied original)
               (push (cons original path) map)))
    (repoint-cffi-libraries map)))

(defun fatal-exit-1 (condition)
  "An unhandled serious condition in the entry point: print it and a backtrace
   on stderr, exit 1 (#352; UIOP's own handler exits 99)."
  (ignore-errors
   (format *error-output* "~&Fatal condition:~%~A~%" condition)
   (uiop:print-condition-backtrace condition :stream *error-output*)
   (finish-output *standard-output*)
   (finish-output *error-output*))
  (uiop:quit 1 nil))

(defun entry-function (function)
  "FUNCTION, called with unhandled serious conditions exiting 1."
  (lambda ()
    (handler-bind ((serious-condition #'fatal-exit-1))
      (funcall function))))

(defun save (&key entry-point output compression)
  "Copy the native libraries next to OUTPUT and save an executable there whose
   start calls ENTRY-POINT (a function designator string, \"pkg:fn\"). Returns
   only by error: UIOP:DUMP-IMAGE ends the image."
  (let* ((output (uiop:ensure-absolute-pathname output))
         (lib-dir (merge-pathnames (library-directory-name)
                                   (uiop:pathname-directory-pathname output)))
         (function (uiop:ensure-function entry-point)))
    (setf *copied* '() *linked* '() *patched-runtime* nil)
    (let ((copied (bundle-libraries lib-dir))
          (runtime (bundle-runtime-dependencies lib-dir output)))
      (format t "~&; cl-repo: ~D native librar~:@P bundled~{~%;   ~a~}~%"
              (length copied) copied)
      (when runtime
        (format t "~&; cl-repo: the SBCL runtime links~{ ~a~}: copied, linked from lib/~%" runtime)))
    (multiple-value-bind (owners without)
        (bundle-licences (merge-pathnames "licenses/" (uiop:pathname-directory-pathname output)))
      (when owners
        (format t "~&; cl-repo: licence and notice files of~{ ~a~^,~} in licenses/~%" owners))
      (when without
        (warn "cl-repo bundle: no licence or notice file found for ~{~a~^, ~}; check what its licence asks for before you ship the bundle"
              without)))
    (when (and compression (not (member :sb-core-compression *features*)))
      (warn "cl-repo: this SBCL has no core compression (:sb-core-compression); the executable is not compressed")
      (setf compression nil))
    (setf sb-ext:*init-hooks*
          (cons 'reopen-libraries (remove 'reopen-libraries sb-ext:*init-hooks*)))
    (setf uiop:*image-entry-point* (entry-function function)
          ;; Exit when the entry point returns: 0 for a true result, 1 for
          ;; NIL; an unhandled error prints a backtrace and exits 1.
          uiop:*lisp-interaction* nil)
    (finish-output)
    (uiop:dump-image (uiop:native-namestring output)
                     :executable t
                     :compression (and compression t))))
