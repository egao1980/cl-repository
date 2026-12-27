(defpackage :cl-repository-client/atomic-file
  (:use :cl)
  (:export #:with-atomic-output-file
           #:with-data-syntax
           #:read-sexp-file
           #:read-sexp-forms
           #:temp-file-name-p
           #:remove-stale-temp-files
           #:sorted-subdirectories))
(in-package :cl-repository-client/atomic-file)

(defun sorted-subdirectories (directory)
  "The subdirectories of DIRECTORY by name: DIRECTORY sorts them on SBCL, not
   on every Lisp, and what cl-repo prints is the same on each."
  (sort (copy-list (uiop:subdirectories directory)) #'string< :key #'namestring))

(defvar *stale-temp-age* 3600
  "Seconds after which a temp file of the current naming scheme counts as left
   by a dead writer. A younger one may belong to a concurrent install.")

(defun temp-file-name (path)
  "The temp file a write of PATH goes through, next to PATH.
   The temp keeps PATH's type, the marker goes in the name. RENAME-FILE merges
   the new name with the old one, so a type-less target (LICENSE, VERSION)
   given a temp named LICENSE.tmp-N took the type \"tmp-N\": the rename went
   nowhere, the file was never written, and the temp stayed (cl-repo
   0.27.4-0.27.5)."
  (make-pathname :name (format nil ".~a.tmp-~d-~d"
                               (pathname-name path)
                               (get-universal-time)
                               (random 1000000 (make-random-state t)))
                 :type (pathname-type path)
                 :defaults path))

(defun rename-target (path temp)
  "PATH as the target of renaming TEMP. RENAME-FILE merges the target with
   TEMP's truename, so a NIL name or type of PATH can be filled in from it.
   ABCL reparses the temp .rove.tmp-T-N as name .rove, type tmp-T-N: a
   type-less bin/rove landed on bin/rove.tmp-T-N (cl-repository#477). CCL
   parses .gitignore as name NIL, type gitignore: it landed on the temp's name.
   There the missing part is made :UNSPECIFIC; ECL refuses :UNSPECIFIC, and
   where the merge already gives PATH, PATH is used as it is."
  (if (equal (namestring (merge-pathnames path (truename temp)))
             (namestring path))
      path
      (make-pathname :name (or (pathname-name path) :unspecific)
                     :type (or (pathname-type path) :unspecific)
                     :defaults path)))

(defun same-file-octets-p (a b)
  "True when files A and B hold the same octets. Compared in chunks: a layer
   carries native libraries of a gigabyte (#507). B is opened first: when it
   does not exist (a fresh install) A, a file just written, is not opened at
   all. The first open of a new file is slow where an on-access scanner
   reads it (8 ms a file on Windows, #579)."
  (with-open-file (in-b b :element-type '(unsigned-byte 8) :if-does-not-exist nil)
    (when in-b
      (with-open-file (in-a a :element-type '(unsigned-byte 8) :if-does-not-exist nil)
        (and in-a
             (= (file-length in-a) (file-length in-b))
             (let ((buf-a (make-array 65536 :element-type '(unsigned-byte 8)))
                   (buf-b (make-array 65536 :element-type '(unsigned-byte 8))))
               (loop
                 (let ((n-a (read-sequence buf-a in-a))
                       (n-b (read-sequence buf-b in-b)))
                   (unless (and (= n-a n-b) (not (mismatch buf-a buf-b :end1 n-a :end2 n-b)))
                     (return nil))
                   (when (< n-a (length buf-a))
                     (return t))))))))))

(defun replace-file (temp path &key (rename #'uiop:rename-file-overwriting-target))
  "Rename TEMP onto PATH. Windows does not rename over a file a program has open
   (a library this image loaded), yet lets such a file be renamed: when RENAME
   signals and PATH is there, PATH goes aside under a temp name first and is
   deleted if it can be, else by a later REMOVE-STALE-TEMP-FILES (#528). The
   first error is signalled again when that does not work either, with PATH
   back in its place."
  (flet ((rename-to (from to)
           (funcall rename from (rename-target to from))))
    (handler-case (rename-to temp path)
      (error (e)
        (let ((aside (temp-file-name path)))
          (unless (and (probe-file path)
                       (ignore-errors (rename-to path aside) t))
            (error e))
          (handler-case (rename-to temp path)
            (error ()
              (ignore-errors (rename-to aside path))
              (error e)))
          (ignore-errors (delete-file aside)))))))

(defun call-with-atomic-output-file (path thunk &key (element-type 'character) keep-identical)
  "Call THUNK with an output stream to a temp file, then rename onto PATH.
   Prevents concurrent writers from corrupting PATH and readers from seeing
   partial writes. The rename gives PATH a new inode: a process that has the
   old file open or mapped (a loaded shared library) keeps its contents.
   KEEP-IDENTICAL true: when PATH already holds the temp's octets, the temp is
   deleted and PATH left as it is (same inode, same mtime).
   When THUNK or the rename does not complete, the temp is deleted."
  (let* ((path (pathname path))
         (temp (temp-file-name path))
         (done nil))
    (unwind-protect
         (progn
           (with-open-file (s temp :direction :output :if-exists :supersede
                                   :element-type element-type)
             (funcall thunk s))
           (unless (and keep-identical (same-file-octets-p temp path))
             (replace-file temp path)
             (setf done t)))
      (unless done
        (ignore-errors (delete-file temp))))))

(defmacro with-atomic-output-file ((stream path &key (element-type ''character) keep-identical)
                                   &body body)
  "Like WITH-OPEN-FILE for output, but writes atomically via temp file + rename.
   KEEP-IDENTICAL: see CALL-WITH-ATOMIC-OUTPUT-FILE."
  `(call-with-atomic-output-file ,path (lambda (,stream) ,@body)
                                 :element-type ,element-type
                                 :keep-identical ,keep-identical))

(defun %digits-p (string start end)
  (and (< start end)
       (loop for i from start below end always (digit-char-p (char string i)))))

(defun %temp-marker (string)
  "When STRING ends in .tmp-<time>-<random>, the position of \".tmp-\" and
   the time; else NIL."
  (let ((pos (search ".tmp-" string :from-end t)))
    (when pos
      (let ((dash (position #\- string :start (+ pos 5))))
        (when (and dash
                   (%digits-p string (+ pos 5) dash)
                   (%digits-p string (1+ dash) (length string)))
          (values pos (parse-integer string :start (+ pos 5) :end dash)))))))

(defun temp-file-name-p (filename &key (now (get-universal-time)) (age *stale-temp-age*))
  "True when FILENAME (name and type, no directory) is a temp file of
   WITH-ATOMIC-OUTPUT-FILE older than AGE seconds, which no writer will rename
   any more. Both schemes count: <file>.tmp-<time>-<n> (cl-repo 0.27.4-0.27.5,
   whose rename never happened for a type-less LICENSE) and the current
   .<name>.tmp-<time>-<n>[.<type>] (its writer died before deleting it).
   A younger temp may belong to a concurrent install and is kept."
  (let ((time (or (nth-value 1 (%temp-marker filename))
                  ;; the current scheme keeps the target's type after the marker
                  (let ((dot (position #\. filename :from-end t)))
                    (and dot (nth-value 1 (%temp-marker (subseq filename 0 dot))))))))
    (and time (> (- now time) age))))

(defun remove-stale-temp-files (directory)
  "Delete the temp files TEMP-FILE-NAME-P recognises under DIRECTORY,
   recursively. Returns the number deleted."
  (let ((count 0))
    (labels ((walk (dir)
               (dolist (file (uiop:directory-files dir))
                 (when (temp-file-name-p (file-namestring file))
                   (when (ignore-errors (delete-file file))
                     (incf count))))
               (dolist (sub (uiop:subdirectories dir))
                 (walk sub))))
      (when (probe-file directory)
        (walk (uiop:ensure-directory-pathname directory))))
    count))

(defvar *data-pprint-dispatch*
  (let ((table (copy-pprint-dispatch nil)))
    (set-pprint-dispatch 'cons (lambda (stream list) (pprint-fill stream list)) 10 table)
    table)
  "Lists are filled, whatever they start with. The standard tables lay out a
   list as a call in ways that differ between Lisps, and a lock file is the
   same bytes from each (#630).")

(defmacro with-data-syntax (&body body)
  "Run BODY with fixed reader and printer variables for cl-repo's data files
   (cl-repo.lock, cl-repo.conf, file manifests, caches), whatever the
   caller's are: the client also runs inside a user's image, where
   *PRINT-LENGTH* or *PRINT-LEVEL* would write a lock that cannot be read
   back, and *READ-BASE* or *PACKAGE* would change what is read (#517).
   Standard syntax (package CL-USER), no read-time evaluation, lowercase
   symbols, pretty printing at a right margin of 80, not readably."
  `(with-standard-io-syntax
       (let ((*read-eval* nil)
             (*print-readably* nil)
             (*print-case* :downcase)
             (*print-pretty* t)
             (*print-right-margin* 80)
             (*print-pprint-dispatch* *data-pprint-dispatch*))
         ,@body)))

(defun read-sexp-file (path)
  "READ the first form from PATH WITH-DATA-SYNTAX, so with *READ-EVAL*
   disabled. Returns NIL if the file is missing or empty.
   Use for local data files (lockfiles, caches, manifests) whose contents
   must never execute code via #. reader macros."
  (first (read-sexp-forms path :count 1)))

(defun read-sexp-forms (path &key count)
  "The forms of PATH, read WITH-DATA-SYNTAX (no read-time evaluation): all
   of them, or the first COUNT. NIL if the file is missing or empty."
  (when (probe-file path)
    (with-open-file (s path :direction :input)
      (with-data-syntax
          (loop with eof = '#:eof
                for n from 0
                for form = (if (and count (>= n count)) eof (read s nil eof))
                until (eq form eof)
                collect form)))))
