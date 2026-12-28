;;;; The source registry from the .asd lists of the installed versions (#638).
;;;;
;;;; ASDF's scan of a :tree lists every folder below it, source, tests and
;;;; docs included, and reads a .cl-source-registry.cache at the top of the
;;;; :tree only, never the one in each installed version. For a store of 965
;;;; versions that was 2.1 million file operations on Windows, 19 s, at every
;;;; start. What is in a version is known since its install: its .asd list and
;;;; its file manifest name the .asd files. So the store's :tree is given to
;;;; ASDF as an index: a directory that holds nothing but a
;;;; .cl-source-registry.cache with the .asd files a scan of the store finds.
;;;; ASDF itself still chooses between them, so the registry is the same.

(defpackage :cl-repository-client/store-index
  (:use :cl)
  (:import-from :cl-repository-client/installer #:systems-root)
  (:import-from :cl-repository-client/integrity #:load-manifest #:*manifest-filename*)
  (:import-from :cl-repository-client/lookups #:looking-up)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:with-data-syntax
                #:read-sexp-file)
  (:import-from :cl-oci/digest #:compute-digest #:format-digest)
  (:export #:initialize-registry
           #:registry-setup-form
           #:store-listing
           #:store-asds
           #:version-asds
           #:source-registry-function
           #:*index-registry*))
(in-package :cl-repository-client/store-index)

(defvar *index-registry* t
  "NIL: ASDF scans every :tree itself, as before #638.")

(defun source-registry-function (name)
  "The function NAME of ASDF/SOURCE-REGISTRY when this ASDF has it."
  (let* ((package (find-package "ASDF/SOURCE-REGISTRY"))
         (symbol (and package (find-symbol name package))))
    (and symbol (fboundp symbol) (symbol-function symbol))))

(defparameter +asd-list+ ".cl-source-registry.cache"
  "ASDF's name for the list of the .asd files in and below a directory.")

(defun write-date (path)
  "FILE-WRITE-DATE of PATH, or NIL. The cheapest question there is about a
   file on Windows: two operations at any depth, PROBE-FILE takes 14."
  (ignore-errors (file-write-date path)))

(defun read-asd-list (dir)
  "(values pathnames found) of the .asd list in DIR."
  (let* ((file (merge-pathnames +asd-list+ dir))
         (form (and (write-date file) (ignore-errors (read-sexp-file file)))))
    (if (and (consp form) (eq :source-registry-cache (first form)))
        (values (mapcar (lambda (name) (uiop:subpathname dir name)) (rest form)) t)
        (values nil nil))))

(defun manifest-asds (dir exclude)
  "(values pathnames found) of the .asd files DIR's file manifest names, those
   below a directory EXCLUDE names left out, as a :tree scan leaves them out."
  (let ((files (load-manifest dir)))
    (values (loop for (file) in files
                  when (and (uiop:string-suffix-p file ".asd")
                            (null (intersection (pathname-directory
                                                 (uiop:parse-unix-namestring file))
                                                exclude :test #'equal)))
                    collect (uiop:subpathname dir file))
            (and files t))))

(defun version-asds (dir exclude)
  "(values pathnames found): the .asd files in and below the installed version
   DIR, from its .asd list, else from its file manifest. FOUND is NIL, and
   only a scan can tell, when it has neither, when DIR itself changed after
   the manifest was written (a file added or deleted by hand) and when a
   listed file is gone."
  (let ((changed (write-date dir))
        (recorded (write-date (merge-pathnames *manifest-filename* dir))))
    (if (and changed recorded
             ;; the manifest's own rename changes DIR, at most a second later
             (<= changed (1+ recorded)))
        (multiple-value-bind (asds found) (read-asd-list dir)
          (unless found
            (multiple-value-setq (asds found) (manifest-asds dir exclude)))
          (if (and found (every #'write-date asds))
              (values asds t)
              (values nil nil)))
        (values nil nil))))

(defun scan-asds (dir exclude)
  "The .asd files ASDF's own :tree scan of DIR finds, in its order."
  (let ((asds '()))
    (funcall (source-registry-function "COLLECT-SUB*DIRECTORIES-ASD-FILES")
             dir :exclude exclude :collect (lambda (asd) (push asd asds)))
    (nreverse asds)))

(defun store-listing (root)
  "((package-directory version-directory ...) ...) of the install tree ROOT,
   listed once per operation."
  (looking-up ('store-listing (namestring root))
              (loop for package in (uiop:subdirectories root)
                    collect (cons package (uiop:subdirectories package)))))

(defun store-asds (root exclude)
  "The .asd files a :tree scan of the install tree ROOT finds, in its order:
   ROOT/PACKAGE/VERSION/, each version from VERSION-ASDS or a scan of it
   alone. As in ASDF a directory whose truename was met before is skipped (a
   provides link; Windows does not resolve a junction, so there its .asd
   files are listed under both names)."
  (let ((visited (make-hash-table :test #'equalp))
        (asds '()))
    (labels ((add (list) (setf asds (revappend list asds)))
             (own (dir) (add (uiop:directory-files dir "*.asd")))
             (new-p (dir)
               (let ((key (namestring (if (and (uiop:os-windows-p) (eq :sbcl (uiop:implementation-type))) dir (uiop:truename* dir)))))
                 (unless (or (member (car (last (pathname-directory dir))) exclude :test #'equal)
                             (gethash key visited))
                   (setf (gethash key visited) t)))))
      (own root)
      (loop for (package . versions) in (store-listing root)
                  do (when (new-p package)
                       (own package)
                       (dolist (version versions)
                         (when (new-p version)
                           (add (multiple-value-bind (listed found) (version-asds version exclude)
                                  (if found listed (scan-asds version exclude)))))))))
    (nreverse asds)))

;;; Index directories. Named by a digest, written once and never changed, so
;;; any number of cl-repo processes and the images they start can read them.

(defparameter +index-days+ 30
  "Index directories older than this are deleted when a new one is written. One
   that is still wanted is written again.")

(defun index-root ()
  (uiop:ensure-directory-pathname (uiop:xdg-cache-home "common-lisp" "cl-repo" "registry/")))

(defun index-directory (text)
  "The index directory for TEXT, a string that stands for its contents."
  (uiop:subpathname (index-root)
                    (format nil "~a/" (substitute #\- #\: (format-digest (compute-digest text))))))

(defun drop-old-indexes ()
  (let ((root (index-root))
        (limit (- (get-universal-time) (* +index-days+ 24 60 60))))
    (dolist (dir (uiop:subdirectories root))
      (let ((date (write-date (merge-pathnames +asd-list+ dir))))
        (when (and date (< date limit))
          (ignore-errors
           (uiop:delete-directory-tree dir :validate (lambda (d) (uiop:subpathp d root)))))))))

(defun young-index-p (dir)
  "True when DIR holds an index that DROP-OLD-INDEXES of another process will
   not delete soon. One in use is written again halfway through its days."
  (let ((date (write-date (merge-pathnames +asd-list+ dir))))
    (and date (< (- (get-universal-time) date) (* 1/2 +index-days+ 24 60 60)))))

(defun index-text (asds)
  "The .asd list naming ASDS by absolute pathname."
  (with-data-syntax
    (let ((*print-pretty* nil))
      (prin1-to-string (cons :source-registry-cache (mapcar #'pathname asds))))))

(defun write-index (dir text &key replace)
  "Write the .asd list TEXT into the index directory DIR, unless it is there
   and REPLACE is false. → DIR."
  (when (or replace (not (young-index-p dir)))
    (ensure-directories-exist dir)
    (with-atomic-output-file (out (merge-pathnames +asd-list+ dir))
      (write-string text out))
    (drop-old-indexes))
  dir)

(defun store-index (root exclude)
  (let ((text (index-text (store-asds root exclude))))
    (write-index (index-directory text) text)))

(defvar *settled-seconds* 120
  "How long the client's tree must have been unchanged to be indexed.")

(defun client-tree-index (tree exclude)
  "The index of the client's own tree TREE (NAME-VERSION directories), or NIL
   while it is being installed. It has no file manifests, and only an install
   of the client changes it. So the index is named by the directories in TREE
   and their dates, and TREE is scanned when there is none for them. An
   install makes a directory before the files below it: a directory younger
   than *SETTLED-SECONDS* may still be filled."
  (let* ((dirs (cons tree (uiop:subdirectories tree)))
         (dates (mapcar #'write-date dirs))
         (key (with-data-syntax
                (prin1-to-string
                 (list (namestring tree) exclude
                       (loop for dir in dirs
                             for date in dates
                             collect (cons (car (last (pathname-directory dir))) date))))))
         (dir (index-directory key)))
    (when (and (notany #'null dates)
               (< (reduce #'max dates) (- (get-universal-time) *settled-seconds*)))
      (multiple-value-bind (asds found) (read-asd-list dir)
        (if (and found (young-index-p dir) (every #'write-date asds))
            dir
            (write-index dir (index-text (scan-asds tree exclude)) :replace t))))))

;;; Registries

(defun form-exclusions (form)
  "The directory names the :tree entries of the :source-registry FORM leave
   out, or :UNKNOWN when FORM is not one written here: :also-exclude first,
   then the entries."
  (let ((names asdf/source-registry:*default-source-registry-exclusions*)
        (tree-seen nil))
    (dolist (entry (rest form) names)
      (case (and (consp entry) (first entry))
        (:tree (setf tree-seen t))
        (:also-exclude (when tree-seen (return :unknown))
         (setf names (append names (rest entry))))
        (:exclude (return :unknown))))))

(defun tree-index (dir exclude)
  "The index directory to scan in place of the :tree DIR, or NIL: DIR is
   neither the install tree nor the client's tree, or has a list of its own,
   which ASDF reads."
  (flet ((same-p (root)
           (and root (uiop:pathname-equal dir (uiop:ensure-directory-pathname root)))))
    (let ((store-p (same-p (systems-root)))
          (client-p (same-p (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST"))))
      (when (and (or store-p client-p)
                 (write-date dir)
                 (not (write-date (merge-pathnames +asd-list+ dir))))
        (if store-p
            (store-index dir exclude)
            (client-tree-index dir exclude))))))

(defun index-registry-p ()
  "CL_REPO_FULL_RESCAN (anything) leaves every scan to ASDF."
  (and *index-registry* (not (uiop:getenvp "CL_REPO_FULL_RESCAN"))))

(defun indexed-trees (form)
  "Alist entry of FORM → the entry to scan instead, for the :tree entries that
   have an index (TREE-INDEX). NIL when this ASDF reads no .asd lists. An
   index that cannot be made or written leaves the entry to ASDF."
  (let ((exclude (and (index-registry-p) (consp form) (eq :source-registry (first form))
                      (source-registry-function "PROCESS-SOURCE-REGISTRY-CACHE")
                      (source-registry-function "COLLECT-SUB*DIRECTORIES-ASD-FILES")
                      (form-exclusions form))))
    (when (consp exclude)
      (loop for entry in (remove-duplicates (rest form) :test #'equal)
            for index = (and (consp entry) (eq :tree (first entry))
                             (typep (second entry) '(or string pathname))
                             (ignore-errors
                              (tree-index (uiop:ensure-directory-pathname (second entry))
                                          exclude)))
            when index
              collect (cons entry (list :tree (namestring index)))))))

(defvar *indexed-trees* nil
  "(form . INDEXED-TREES) of the last INITIALIZE-REGISTRY, for
   REGISTRY-SETUP-FORM.")

(defun initialize-registry (form)
  "ASDF:INITIALIZE-SOURCE-REGISTRY of FORM, with the install tree and the
   client's tree read from their indexes. ASDF's parameter is FORM itself."
  (let ((trees (indexed-trees form)))
    (asdf:initialize-source-registry (sublis trees form :test #'equal))
    (setf *indexed-trees* (cons form trees)
          asdf/source-registry:*source-registry-parameter* form)))

(defun namestrings (form)
  "FORM with each pathname replaced by its namestring, so it prints readably."
  (cond ((pathnamep form) (namestring form))
        ((consp form) (cons (namestrings (car form)) (namestrings (cdr form))))
        (t form)))

(defun registry-setup-form (form)
  "The text of a form, readable before ASDF is loaded, that gives a fresh image
   the source registry INITIALIZE-REGISTRY just gave this one for FORM, from
   the same indexes. The image scans FORM itself when an index is gone or its
   ASDF reads none. Its parameter is FORM either way."
  (let ((form (namestrings form))
        (trees (if (equal form (namestrings (car *indexed-trees*)))
                   (namestrings (cdr *indexed-trees*))
                   (namestrings (indexed-trees form)))))
    (with-standard-io-syntax
      (let ((*print-readably* nil))
        (if trees
            (format nil "(let* ((form '~s) (trees '~s) (package (find-package \"ASDF/SOURCE-REGISTRY\")) (parameter (and package (find-symbol \"PROCESS-SOURCE-REGISTRY-CACHE\" package) (every (function probe-file) '~s) (find-symbol \"*SOURCE-REGISTRY-PARAMETER*\" package)))) (funcall (find-symbol \"INITIALIZE-SOURCE-REGISTRY\" \"ASDF\") (if parameter (sublis trees form :test (function equal)) form)) (when parameter (setf (symbol-value parameter) form)))"
                    form trees
                    (loop for (nil . (nil index)) in trees
                          collect (concatenate 'string index +asd-list+)))
            (format nil "(funcall (find-symbol \"INITIALIZE-SOURCE-REGISTRY\" \"ASDF\") '~s)"
                    form))))))
