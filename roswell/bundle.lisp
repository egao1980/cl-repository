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
;;;; - Windows: the libraries sit next to the executable, where Windows looks;
;;;;   the DLLs they import from their own directory come along.
;;;;
;;;; Helper programs and data files beside a copied library in its package's
;;;; native/ (or lib/<os>-<arch>/) go beside the copy. bundle.sexp lists what
;;;; the bundle holds. On Windows :GUI saves for the GUI subsystem: started
;;;; without standard handles, SBCL gives the program NUL streams, and the
;;;; first init hook puts the log file in their place when there is one.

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

(defvar *log-file* nil
  "What the executable writes its output to when Windows starts it without
   standard handles: (FILE . BUNDLE-NAME), or NIL.")

(defvar *log* nil "The open log file, kept from the garbage collector.")

(defvar *helpers* '()
  "The helper programs in the bundle: (relative namestring . original file).")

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

(defun runtime-namestring ()
  (and sb-ext:*runtime-pathname* (uiop:native-namestring sb-ext:*runtime-pathname*)))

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

;;; --- Windows: what a PE file says --------------------------------------------

(defun call-with-pe-header (file function)
  "Call FUNCTION on a reader of FILE, the offset of its PE optional header, and
   the lists (address size offset) of its sections. The reader takes a position
   and a size in bytes. NIL when FILE is no PE file, or is cut short."
  (with-open-file (in file :element-type '(unsigned-byte 8))
    (labels ((get-uint (at size)
               (file-position in at)
               (loop for shift from 0 below (* 8 size) by 8
                     sum (ash (read-byte in) shift))))
      (handler-case
          (when (= #x5a4d (get-uint 0 2))
            (let ((pe (get-uint #x3c 4)))
              (when (= #x4550 (get-uint pe 4))
                (let* ((optional (+ pe 24))
                       (table (+ optional (get-uint (+ pe 20) 2))))
                  (funcall function #'get-uint optional
                           (loop repeat (get-uint (+ pe 6) 2)
                                 for section from table by 40
                                 collect (list (get-uint (+ section 12) 4)
                                               (get-uint (+ section 16) 4)
                                               (get-uint (+ section 20) 4))))))))
        (end-of-file () nil)))))

(defun pe-subsystem (file)
  "The subsystem in FILE's PE header (2 GUI, 3 console), or NIL."
  (call-with-pe-header file (lambda (get-uint optional sections)
                              (declare (ignore sections))
                              (funcall get-uint (+ optional 68) 2))))

(defun pe-imports (file)
  "The names of the DLLs the PE file FILE imports (not the delay-loaded ones)."
  (call-with-pe-header
   file
   (lambda (get-uint optional sections)
     (flet ((offset (address)
              (loop for (start size offset) in sections
                    when (< -1 (- address start) size)
                      return (+ offset (- address start))))
            (text (at)
              (coerce (loop for i from at
                            for code = (funcall get-uint i 1)
                            until (zerop code) collect (code-char code))
                      'string)))
       ;; The import directory is the second data directory; PE32+ (#x20b)
       ;; has its data directories 16 bytes further on than PE32.
       (let* ((directories (+ optional (if (= #x20b (funcall get-uint optional 2)) 112 96)))
              (table (offset (funcall get-uint (+ directories 8) 4))))
         (when table
           (loop for descriptor from table by 20
                 for name = (offset (funcall get-uint (+ descriptor 12) 4))
                 while name collect (text name))))))))

(defun windows-dll-p (name)
  "T when Windows itself has the DLL NAME: an API set, or a file in System32."
  (let ((root (uiop:getenv-absolute-directory "SystemRoot")))
    (or (some (lambda (prefix) (uiop:string-prefix-p prefix (string-downcase name)))
              '("api-ms-" "ext-ms-"))
        (and root
             (uiop:file-exists-p (uiop:subpathname root (concatenate 'string "System32/" name)))
             t))))

(defun bundle-windows-dependencies (lib-dir)
  "Copy into LIB-DIR the DLLs that the copied libraries, the helper programs and
   the runtime import and that lie in the importing file's own directory, and
   what those import. Returns the names found neither there nor in Windows."
  (let ((missing '())
        (queue (append (mapcar #'car *copied*)
                       (mapcar (lambda (helper) (uiop:native-namestring (cdr helper))) *helpers*)
                       (list (runtime-namestring)))))
    (loop while queue
          do (let ((file (uiop:parse-native-namestring (pop queue))))
               (dolist (name (and (uiop:file-exists-p file) (pe-imports file)))
                 (unless (find name *copied* :key #'cdr :test #'string-equal)
                   (let ((source (find name (uiop:directory-files (uiop:pathname-directory-pathname file))
                                       :key #'file-namestring :test #'string-equal)))
                     (cond (source
                            (copy-into source lib-dir)
                            (push (uiop:native-namestring (truename source)) queue))
                           ((not (windows-dll-p name))
                            (pushnew name missing :test #'string-equal))))))))
    (nreverse missing)))

;;; --- The runtime (#353) ----------------------------------------------------------

(defvar *patched-runtime* nil
  "The runtime copy the save prepends, when the runtime's links were changed.")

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

;;; --- Files beside the libraries (#350) --------------------------------------

(defparameter *build-file-types*
  '("c" "cc" "cpp" "cxx" "h" "hh" "hpp" "hxx" "m" "mm" "rs" "def" "cmake" "pc"
    "a" "la" "lib" "exp" "o" "obj" "pdb" "ilk")
  "Types of files in a native directory that only a build needs.")

(defun licence-name-p (name)
  "T when NAME is a licence or notice file's: LICENSE*, LICENCE*, COPYING*,
   COPYRIGHT*, NOTICE*, THIRD-PARTY*."
  (let ((name (substitute #\- #\_ (string-upcase name))))
    (some (lambda (prefix) (uiop:string-prefix-p prefix name))
          '("LICENSE" "LICENCE" "COPYING" "COPYRIGHT" "NOTICE" "THIRD-PARTY"))))

(defun program-file-p (file)
  "How FILE starts: :BINARY for a PE, ELF or Mach-O file, :SCRIPT for #!, NIL
   for anything else."
  (with-open-file (in file :element-type '(unsigned-byte 8))
    (let* ((head (make-array 4 :element-type '(unsigned-byte 8) :initial-element 0))
           (end (read-sequence head in)))
      (loop for (kind . magic) in '((:binary #x4d #x5a) (:binary #x7f #x45 #x4c #x46)
                                    (:binary #xcf #xfa #xed #xfe) (:binary #xca #xfe #xba #xbe)
                                    (:script #x23 #x21))
            when (and (<= (length magic) end) (every #'= magic head))
              return kind))))

(defun native-directory-p (directory)
  "T when DIRECTORY is where a package keeps its natives: native/ (an installed
   overlay) or lib/<os>-<arch>/ (built in the checkout), in a loaded system."
  (destructuring-bind (&optional last parent &rest more) (reverse (pathname-directory directory))
    (declare (ignore more))
    (and (or (equal last "native")
             (and (equal parent "lib") (stringp last) (find #\- last)))
         (library-owner directory)
         t)))

(defun files-beside (directory)
  "The files of the native directory DIRECTORY and its subdirectories, as (kind
   relative-namestring file) in name order. Kind is :library, :licence, :helper
   or :data; what only a build needs and hidden files are left out."
  (let ((files '()))
    (flet ((hidden-p (name) (uiop:string-prefix-p "." name))
           (kind (file)
             (let ((name (string-downcase (file-namestring file)))
                   (type (string-downcase (or (pathname-type file) ""))))
               (cond ((or (member type '("dll" "so" "dylib") :test #'string=)
                          (search ".so." name))
                      :library)
                     ((licence-name-p name) :licence)
                     ((member type *build-file-types* :test #'string=) nil)
                     ((program-file-p file) :helper)
                     (t :data)))))
      (uiop:collect-sub*directories
       directory (constantly t)
       (lambda (sub)
         (let ((name (first (last (pathname-directory sub)))))
           (not (or (hidden-p name) (uiop:string-suffix-p name ".dSYM")))))
       (lambda (sub)
         (dolist (file (uiop:directory-files sub))
           (let ((kind (and (not (hidden-p (file-namestring file))) (kind file))))
             (when kind
               (push (list kind (uiop:unix-namestring (uiop:enough-pathname file directory)) file)
                     files)))))))
    (sort files #'string< :key #'second)))

(defun bundle-companions (lib-dir)
  "Copy the helper programs and data files beside the copied libraries, in their
   packages' native directories, into LIB-DIR under the same relative names.
   Returns the names of the helpers, of the data files, and of the libraries
   there that are not in the bundle."
  (let ((seen '()) (left-out '()))
    (dolist (directory (remove-duplicates
                        (loop for (true) in (reverse *copied*)
                              collect (uiop:pathname-directory-pathname
                                       (uiop:parse-native-namestring true)))
                        :test #'equal :from-end t))
      (when (native-directory-p directory)
        (loop for (kind name file) in (files-beside directory)
              for target = (uiop:subpathname lib-dir name)
              do (case kind
                   (:library
                    (unless (assoc (uiop:native-namestring (truename file)) *copied* :test #'string=)
                      (push name left-out)))
                   ((:helper :data)
                    (if (find name seen :key #'second :test #'string-equal)
                        (warn "cl-repo bundle: two packages have a file ~a beside their libraries; ~a is left out"
                              name (uiop:native-namestring file))
                        (progn
                          (push (list kind name file) seen)
                          (ensure-directories-exist target)
                          (uiop:copy-file file target)
                          (when (and (eq kind :helper) (not (uiop:os-windows-p)) (tool "chmod"))
                            (run (tool "chmod") "755" (uiop:native-namestring target))))))))))
    (setf seen (nreverse seen)
          *helpers* (loop for (kind name file) in seen
                          when (eq kind :helper) collect (cons name file)))
    (values (mapcar #'car *helpers*)
            (loop for (kind name) in seen when (eq kind :data) collect name)
            (nreverse left-out))))

(defun link-helpers (lib-dir)
  "Make the helper programs in LIB-DIR find their non-OS libraries there, copying
   the ones that are not there yet. Windows looks beside the program itself."
  (loop for (name . source) in *helpers*
        for file = (uiop:subpathname lib-dir name)
        ;; A program in a subdirectory keeps its links.
        unless (or (uiop:os-windows-p) (find #\/ name)
                   (eq :script (program-file-p file)))
          do (if (uiop:os-macosx-p)
                 (link-macos file (uiop:pathname-directory-pathname (truename source))
                             lib-dir "@loader_path/")
                 ;; `ldd` lists the dependencies of the dependencies too.
                 (let ((outside (remove-if (lambda (path)
                                             (uiop:subpathp (truename path) (truename lib-dir)))
                                           (linux-dependencies file) :key #'cdr))
                       (patchelf (tool "patchelf")))
                   (loop for (soname . path) in outside do (copy-into path lib-dir soname))
                   (when (and outside
                              (not (and patchelf
                                        ;; RPATH, which the dependencies inherit
                                        (run patchelf "--force-rpath" "--set-rpath" "$ORIGIN"
                                             (uiop:native-namestring file)))))
                     (warn "cl-repo bundle: the helper ~a links ~{~a~^, ~} from outside the OS; copied to lib/, but without patchelf it still looks for them where the build machine has them"
                           name (mapcar #'cdr outside)))))))

(defun licence-files (root &optional native-directory)
  "The licence and notice files of the package at ROOT, as (relative namestring
   . file): the ones LICENCE-NAME-P takes at the root and in NATIVE-DIRECTORY,
   and everything under LICENSES/."
  (flet ((entry (file)
           (cons (uiop:unix-namestring (uiop:enough-pathname file root)) file)))
    (let ((files (loop for file in (uiop:directory-files root)
                       when (licence-name-p (file-namestring file))
                         collect (entry file))))
      (dolist (dir (uiop:subdirectories root))
        (when (let ((name (string-upcase (first (last (pathname-directory dir))))))
                (or (uiop:string-prefix-p "LICENSES" name) (uiop:string-prefix-p "LICENCES" name)))
          (uiop:collect-sub*directories
           dir (constantly t) (constantly t)
           (lambda (sub)
             (dolist (file (uiop:directory-files sub))
               (push (entry file) files))))))
      (when native-directory
        (loop for (kind nil file) in (files-beside native-directory)
              when (eq kind :licence) do (push (entry file) files)))
      (sort files #'string< :key #'car))))

(defun bundle-licences (directory)
  "Copy the licence and notice files that travel with the copied libraries into
   DIRECTORY, one subdirectory per package (#580). Returns the package names,
   the bundled names of the libraries that came with no such file, and the
   copied files, relative to DIRECTORY."
  (let ((owners '()) (without '()) (copied '()))
    (loop for (true . name) in (reverse *copied*)
          for library = (uiop:parse-native-namestring true)
          for owner = (library-owner library)
          for native = (uiop:pathname-directory-pathname library)
          for files = (and owner (licence-files (cdr owner)
                                                (and (native-directory-p native) native)))
          do (cond ((null files) (push name without))
                   ((not (member (car owner) owners :test #'string=))
                    (push (car owner) owners)
                    (loop for (relative . file) in files
                          for target = (merge-pathnames
                                        (uiop:parse-unix-namestring relative)
                                        (uiop:subpathname directory (car owner) :type :directory))
                          do (ensure-directories-exist target)
                             (uiop:copy-file file target)
                             (push (format nil "~a/~a" (car owner) relative) copied)))))
    (values (nreverse owners) (nreverse without) (nreverse copied))))

(defun write-manifest (directory manifest)
  "Write the plist MANIFEST to bundle.sexp in DIRECTORY, a key and its value per
   line, for READ with the standard syntax."
  (with-open-file (out (merge-pathnames "bundle.sexp" directory)
                       :direction :output :if-exists :supersede :external-format :utf-8)
    (with-standard-io-syntax
        ;; Readably, SBCL prints a base string as #A(... BASE-CHAR . "...").
        (let ((*print-readably* nil))
          (format out "(~{~s ~s~^~% ~})~%" manifest)))))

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

(defun log-pathname (file name)
  "Where the log FILE of the bundle NAME goes: an absolute FILE as it is, any
   other in the user's application data, %LOCALAPPDATA%\\NAME\\."
  (let ((path (uiop:parse-native-namestring file)))
    (if (uiop:absolute-pathname-p path)
        path
        (merge-pathnames path (uiop:subpathname (uiop:xdg-data-home) name :type :directory)))))

#+win32
(defun standard-handle-p (number)
  "T when the process has the standard handle NUMBER (-11 output, -12 error)."
  (let ((handle (sb-alien:alien-funcall
                 (sb-alien:extern-alien "GetStdHandle" (function sb-alien:long-long sb-alien:unsigned-int))
                 (ldb (byte 32 0) number))))
    ;; FILE_TYPE_UNKNOWN, 0: none, or one that is closed.
    (plusp (sb-alien:alien-funcall
            (sb-alien:extern-alien "GetFileType" (function sb-alien:unsigned-int sb-alien:long-long))
            handle))))

#+win32
(defun open-log ()
  "The executable's first init hook on Windows: standard output and error go to
   the log file where the process has no handle for them (a GUI program started
   from the desktop). SBCL has given it NUL streams by now; they stay when the
   log cannot be opened."
  (let ((output (standard-handle-p -11)) (error (standard-handle-p -12)))
    (unless (or (null *log-file*) (and output error))
      (ignore-errors
        (let ((path (log-pathname (car *log-file*) (cdr *log-file*))))
          (ensure-directories-exist path)
          (setf *log* (open path :direction :output :if-exists :append :if-does-not-exist :create
                                 :external-format :utf-8))
          (let ((stream (sb-sys:make-fd-stream (sb-sys:fd-stream-fd *log*)
                                               :output t :buffering :line :external-format :utf-8
                                               :name "log file")))
            (unless output
              (setf sb-sys:*stdout* stream
                    sb-sys:*tty* (make-two-way-stream sb-sys:*stdin* stream)))
            (unless error
              (setf sb-sys:*stderr* stream))))))))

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

(defun save (&key entry-point output compression gui log-file name system os arch)
  "Copy the native libraries next to OUTPUT and save an executable there whose
   start calls ENTRY-POINT (a function designator string, \"pkg:fn\"). GUI: for
   Windows' GUI subsystem; LOG-FILE: see OPEN-LOG. NAME, SYSTEM, OS and ARCH go
   into bundle.sexp. Returns only by error: UIOP:DUMP-IMAGE ends the image."
  (let* ((output (uiop:ensure-absolute-pathname output))
         (directory (uiop:pathname-directory-pathname output))
         (lib-dir (merge-pathnames (library-directory-name) directory))
         (function (uiop:ensure-function entry-point))
         (manifest '()))
    (setf *copied* '() *linked* '() *helpers* '() *patched-runtime* nil)
    (bundle-libraries lib-dir)
    (multiple-value-bind (helpers data left-out) (bundle-companions lib-dir)
      (link-helpers lib-dir)
      (when (uiop:os-windows-p)
        (let ((missing (bundle-windows-dependencies lib-dir)))
          (when missing
            (warn "cl-repo bundle: the bundled libraries import ~{~a~^, ~}, found neither beside them nor in Windows; the target machine must have them"
                  missing))))
      (let ((copied (reverse (mapcar #'cdr *copied*)))
            (runtime (bundle-runtime-dependencies lib-dir output)))
        (format t "~&; cl-repo: ~D native librar~:@P bundled~{~%;   ~a~}~%"
                (length copied) copied)
        (when runtime
          (format t "~&; cl-repo: the SBCL runtime links~{ ~a~}: copied, linked from lib/~%" runtime))
        (format t "~@[~&; cl-repo: helper programs beside them:~{ ~a~}~%~]" helpers)
        (format t "~@[~&; cl-repo: data files beside them:~{ ~a~}~%~]" data)
        (format t "~@[~&; cl-repo: libraries beside them that the program did not open, left out:~{ ~a~}~%~]"
                (remove-if (lambda (name) (find name *copied* :key #'cdr :test #'string-equal))
                           left-out)))
      (flet ((in-bundle (names)
               (loop for name in names
                     collect (concatenate 'string (library-directory-name) name))))
        (setf manifest (list :libraries (in-bundle (reverse (mapcar #'cdr *copied*)))
                             :helpers (in-bundle helpers)
                             :data (in-bundle data)))))
    (multiple-value-bind (owners without files)
        (bundle-licences (merge-pathnames "licenses/" directory))
      (when owners
        (format t "~&; cl-repo: licence and notice files of~{ ~a~^,~} in licenses/~%" owners))
      (when without
        (warn "cl-repo bundle: no licence or notice file found for ~{~a~^, ~}; check what its licence asks for before you ship the bundle"
              without))
      (setf manifest (append manifest
                             (list :licenses (loop for file in files
                                                   collect (concatenate 'string "licenses/" file))))))
    (when (and compression (not (member :sb-core-compression *features*)))
      (warn "cl-repo: this SBCL has no core compression (:sb-core-compression); the executable is not compressed")
      (setf compression nil))
    (write-manifest directory
                    (list* :bundle-format 1
                           :name name
                           :system system
                           :version (and system (asdf:component-version (asdf:find-system system)))
                           :executable (file-namestring output)
                           :application-type (if gui :gui :console)
                           :os os
                           :arch arch
                           :lisp (list :type (lisp-implementation-type)
                                       :version (lisp-implementation-version))
                           manifest))
    (setf *log-file* (and log-file (cons log-file name)))
    (setf sb-ext:*init-hooks*
          (append #+win32 '(open-log) '(reopen-libraries)
                  (remove 'open-log (remove 'reopen-libraries sb-ext:*init-hooks*))))
    (setf uiop:*image-entry-point* (entry-function function)
          ;; Exit when the entry point returns: 0 for a true result, 1 for
          ;; NIL; an unhandled error prints a backtrace and exits 1.
          uiop:*lisp-interaction* nil)
    (finish-output)
    (apply #'uiop:dump-image (uiop:native-namestring output)
           :executable t
           :compression (and compression t)
           ;; UIOP has the argument on Windows only.
           (and gui (uiop:os-windows-p) '(:application-type :gui)))))
