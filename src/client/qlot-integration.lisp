(defpackage :cl-repository-client/qlot-integration
  (:use :cl)
  (:export #:qlot-entry
           #:qlot-entry-kind
           #:qlot-entry-name
           #:qlot-entry-ref
           #:qlot-entry-raw
           #:qlot-entry-snapshot
           #:resolve-qlot-path
           #:read-qlfile-with-path
           #:read-qlfile-lock-with-path
           #:parse-qlot-line
           #:read-qlfile
           #:read-qlfile-lock
           #:locked-qlfile-entries
           #:build-qlot-sync-plan
           #:qlot-installable-entry-p))
(in-package :cl-repository-client/qlot-integration)

(defstruct qlot-entry
  "Parsed qlot dependency entry. SNAPSHOT is true when REF is the commit a
   qlot lock recorded for an entry that asked for no ref, tag or branch."
  kind
  name
  ref
  raw
  snapshot)

(defun whitespace-char-p (ch)
  (or (char= ch #\Space) (char= ch #\Tab)))

(defun split-whitespace (line)
  "Split LINE by whitespace into tokens."
  (let ((tokens nil)
        (start nil))
    (labels ((flush (end)
               (when start
                 (push (subseq line start end) tokens)
                 (setf start nil))))
      (loop for i from 0 below (length line)
            for ch = (char line i)
            do (if (whitespace-char-p ch)
                   (flush i)
                   (unless start
                     (setf start i))))
      (flush (length line)))
    (nreverse tokens)))

(defun strip-comments (line)
  "Remove qlot-style comments from LINE."
  (let ((pos (position #\# line)))
    (if pos
        (subseq line 0 pos)
        line)))

(defun parse-qlot-line (line)
  "Parse one qlfile line into a QLOT-ENTRY or NIL."
  (let* ((content (string-trim '(#\Space #\Tab #\Newline #\Return)
                               (strip-comments line))))
    (when (> (length content) 0)
      (let* ((tokens (split-whitespace content))
             (kind-token (string-downcase (first tokens))))
        (cond
          ;; Qlot's default distribution directive is not a package (#476).
          ;; Reject unsupported snapshots before building an install plan.
          ((and (string= kind-token "ql") (string-equal (second tokens) ":all"))
           (unless (and (null (cdddr tokens))
                        (or (null (third tokens)) (string-equal (third tokens) ":latest")))
             (error "Unsupported Qlot distribution directive: ~a" content))
           nil)
          ;; ql alexandria
          ((string= kind-token "ql")
           (make-qlot-entry :kind :ql
                            :name (second tokens)
                            :ref (third tokens)
                            :raw content))
          ;; github owner/repo [ref]
          ((string= kind-token "github")
           (make-qlot-entry :kind :github
                            :name (second tokens)
                            :ref (third tokens)
                            :raw content))
          ;; git https://... [ref]
          ((string= kind-token "git")
           (make-qlot-entry :kind :git
                            :name (second tokens)
                            :ref (third tokens)
                            :raw content))
          ;; dist <name> <url> — sets the dist used by later ql lines.
          ((or (string= kind-token "dist")
               (string= kind-token "source"))
           (make-qlot-entry :kind :dist
                            :name (second tokens)
                            :ref (or (third tokens) (second tokens))
                            :raw content))
          ;; http <url> [name]
          ((string= kind-token "http")
           (make-qlot-entry :kind :http
                            :name (or (third tokens) (second tokens))
                            :ref (second tokens)
                            :raw content))
          ;; local <path>
          ((string= kind-token "local")
           (make-qlot-entry :kind :local
                            :name (second tokens)
                            ;; qlot: local <name> <path>; a lone token is both.
                            :ref (or (third tokens) (second tokens))
                            :raw content))
          ;; A reader form is a qlfile.lock sexp, not a system name.
          ((and (plusp (length kind-token)) (char= (char kind-token 0) #\())
           nil)
          ;; Bare symbol line => Quicklisp system shorthand.
          (t
           (make-qlot-entry :kind :ql
                            :name (first tokens)
                            :ref (second tokens)
                            :raw content)))))))

(defun parse-qlot-lock-line (line)
  "Parse one qlfile.lock line into a QLOT-ENTRY or NIL.
Supports qlot-like source lines and relaxed plain forms."
  (let ((entry (parse-qlot-line line)))
    (when entry
      ;; qlfile.lock is pin-oriented: bare ql entries without ref are low quality.
      (when (and (eq (qlot-entry-kind entry) :ql)
                 (null (qlot-entry-ref entry)))
        (setf (qlot-entry-ref entry) "latest"))
      entry)))

(defun normalize-directory-pathname (path)
  "Normalize PATH into a directory pathname."
  (let ((pn (pathname path)))
    (if (or (pathname-name pn) (pathname-type pn))
        (make-pathname :name nil :type nil :defaults pn)
        pn)))

(defun parent-directory-pathname (dir)
  "Return parent directory pathname for DIR, or NIL at root."
  (let* ((norm (normalize-directory-pathname dir))
         (parts (pathname-directory norm)))
    (when (and (listp parts)
               (member (first parts) '(:absolute :relative))
               (> (length parts) 1))
      (make-pathname :directory (butlast parts)
                     :name nil
                     :type nil
                     :defaults norm))))

(defun find-nearest-file-upward (filename &optional (start-dir (uiop:getcwd)))
  "Find FILENAME at START-DIR or nearest parent directory."
  (let ((dir (normalize-directory-pathname start-dir)))
    (loop
      for candidate = (merge-pathnames filename dir)
      when (probe-file candidate) do (return candidate)
      do (let ((parent (parent-directory-pathname dir)))
           (if (or (null parent)
                   (equal (namestring parent) (namestring dir)))
               (return nil)
               (setf dir parent))))))

(defun resolve-qlot-path (explicit-path filename)
  "Resolve qlot file path.
If EXPLICIT-PATH is provided, require it to exist.
Otherwise infer by nearest-parent lookup from CWD."
  (if explicit-path
      (let ((pn (pathname explicit-path)))
        (unless (probe-file pn)
          (error "~a not found: ~a" filename pn))
        pn)
      (or (find-nearest-file-upward filename)
          (error "~a not found in current or parent directories" filename))))

(defun read-qlfile-with-path (&optional path)
  "Read qlfile and return (values entries resolved-path)."
  (let ((resolved-path (resolve-qlot-path path "qlfile")))
  (let ((entries nil))
      (with-open-file (stream resolved-path :direction :input)
      (loop for line = (read-line stream nil nil)
            while line
            do (let ((entry (parse-qlot-line line)))
                 (when entry
                   (push entry entries)))))
      (values (nreverse entries) resolved-path))))

(defun read-qlfile (&optional path)
  "Read qlfile and return parsed QLOT-ENTRY list."
  (nth-value 0 (read-qlfile-with-path path)))

(defun lock-class-kind (class)
  "Map a qlot lock class name to a qlot-entry kind."
  (let ((name (string-upcase (string class))))
    (cond
      ((string= name "SOURCE-QL") :ql)
      ((string= name "SOURCE-DIST") :dist)
      ((string= name "SOURCE-GITHUB") :github)
      ((string= name "SOURCE-GIT") :git)
      ((string= name "SOURCE-HTTP") :http)
      ((string= name "SOURCE-LOCAL") :local)
      (t nil))))

(defun github-lock-ref (version initargs)
  "The ref of a github lock entry; second value true when it is only the
   commit qlot resolved (\"github-<sha>\"), not one the qlfile asked for."
  (let ((asked (or (getf initargs :ref) (getf initargs :tag) (getf initargs :branch))))
    (cond (asked (values asked nil))
          ((and (stringp version) (> (length version) 7)
                (string-equal version "github-" :end1 7))
           (values (subseq version 7) t))
          (t (values nil nil)))))

(defun parse-qlot-lock-cons (form)
  "Parse one qlot qlfile.lock cons: (\"name\" :class source-ql :version ...)."
  (let* ((project (first form))
         (body (rest form))
         (kind (lock-class-kind (getf body :class)))
         (version (getf body :version))
         (init (getf body :initargs)))
    (when kind
      (case kind
        (:dist (make-qlot-entry :kind :dist
                                :name (or (getf init :distribution) project)
                                :ref (getf init :distribution)
                                :raw (prin1-to-string form)))
        (:github (multiple-value-bind (ref snapshot)
                     (github-lock-ref (and (stringp version) version) init)
                   (make-qlot-entry :kind :github
                                    :name (or (getf init :repos) project)
                                    :ref ref
                                    :snapshot snapshot
                                    :raw (prin1-to-string form))))
        (:git (make-qlot-entry :kind :git
                               :name (or (getf init :url) (getf init :remote) project)
                               :ref (or (getf init :ref) (and (stringp version) version))
                               :raw (prin1-to-string form)))
        (:http (make-qlot-entry :kind :http
                                :name project
                                :ref (or (getf init :url) (and (stringp version) version))
                                :raw (prin1-to-string form)))
        (:local (make-qlot-entry :kind :local
                                 :name (or (getf init :path) project)
                                 :ref (or (getf init :path) project)
                                 :raw (prin1-to-string form)))
        (t (make-qlot-entry :kind kind
                            :name project
                            :ref (and (stringp version) version)
                            :raw (prin1-to-string form)))))))

(defun strip-qlot-package-prefixes (text)
  "Drop qlot/source/<pkg>: so the lock can be read without those packages."
  (let ((from 0)
        (pieces nil))
    (loop for pos = (search "qlot/source/" text :start2 from)
          while pos
          do (push (subseq text from pos) pieces)
             (let ((colon (position #\: text :start (+ pos (length "qlot/source/")))))
               (setf from (if colon (1+ colon) (length text))))
          finally (push (subseq text from) pieces))
    (apply #'concatenate 'string (nreverse pieces))))

(defun sexp-lock-file-p (path)
  (with-open-file (in path)
    (loop for line = (read-line in nil nil)
          while line
          for trimmed = (string-trim '(#\Space #\Tab) line)
          unless (or (zerop (length trimmed)) (char= (char trimmed 0) #\#))
            return (char= (char trimmed 0) #\())))

(defun read-sexp-lock-entries (path)
  (let ((text (strip-qlot-package-prefixes (uiop:read-file-string path)))
        (entries nil))
    (with-input-from-string (stream text)
      (let ((*read-eval* nil))
        (loop for form = (read stream nil :eof)
              until (eq form :eof)
              do (let ((entry (maybe-entry-from-lock-form form)))
                   (when entry
                     (push entry entries))))))
    (nreverse entries)))

(defun maybe-entry-from-lock-form (form)
  "Parse an s-expression lock FORM into QLOT-ENTRY or NIL."
  (cond
    ((and (consp form) (stringp (first form)) (getf (rest form) :class))
     (parse-qlot-lock-cons form))
    ;; plist-style: (:kind :github :name "foo/bar" :ref "abc")
    ((and (listp form) (keywordp (first form)))
     (let* ((kind (getf form :kind (getf form :source)))
            (name (or (getf form :name) (getf form :project) (getf form :system)))
            (ref (or (getf form :ref) (getf form :revision) (getf form :version))))
       (when (and kind name)
         (make-qlot-entry :kind (intern (string-upcase (string kind)) :keyword)
                          :name name
                          :ref ref
                          :raw (prin1-to-string form)))))
    ;; pair-style: ("github" "foo/bar" "sha")
    ((and (listp form) (>= (length form) 2))
     (let* ((kind-raw (first form))
            (kind-token (string-downcase (string kind-raw)))
            (kind (cond
                    ((string= kind-token "ql") :ql)
                    ((string= kind-token "github") :github)
                    ((string= kind-token "git") :git)
                    ((string= kind-token "http") :http)
                    ((string= kind-token "local") :local)
                    ((string= kind-token "dist") :dist)
                    (t nil))))
       (when kind
         (make-qlot-entry :kind kind
                          :name (string (second form))
                          :ref (when (third form) (string (third form)))
                          :raw (prin1-to-string form)))))
    (t nil)))

(defun read-qlfile-lock-with-path (&optional path)
  "Read qlfile.lock and return (values entries resolved-path).
Supports qlot's sexp lock, line-oriented locks, and simple s-expression locks."
  (let ((resolved-path (resolve-qlot-path path "qlfile.lock")))
    (if (sexp-lock-file-p resolved-path)
        (let ((entries (read-sexp-lock-entries resolved-path)))
          (if entries
              (values entries resolved-path)
              (error "Could not parse qlfile.lock format at ~a" resolved-path)))
        (let ((entries nil))
          (with-open-file (stream resolved-path :direction :input)
            (loop for line = (read-line stream nil nil)
                  while line
                  do (let ((entry (parse-qlot-lock-line line)))
                       (when entry
                         (push entry entries)))))
          (if entries
              (values (nreverse entries) resolved-path)
              (error "Could not parse qlfile.lock format at ~a" resolved-path))))))

(defun read-qlfile-lock (&optional path)
  "Read qlfile.lock and return parsed QLOT-ENTRY list."
  (nth-value 0 (read-qlfile-lock-with-path path)))

;;; qlot writes qlfile.lock from the qlfile; an entry later dropped from the
;;; qlfile stays in a lock nobody ran `qlot update` on (cl-repository's own
;;; lock kept `archive` that way). The qlfile decides what is installed.
(defun locked-qlfile-entries (qlfile-entries lock-entries)
  "The entries a project with both a qlfile and a qlfile.lock installs.
   LOCK-ENTRIES' dist entries come first: they name the dist the ql entries
   come from. Then each of QLFILE-ENTRIES in order, as its lock entry (same
   kind and name, so the version the lock pinned) when the lock has one.
   A lock entry the qlfile no longer names is dropped; a qlfile entry the
   lock lacks is installed unpinned."
  (let ((locked (make-hash-table :test 'equal))
        (dists (remove :dist lock-entries :key #'qlot-entry-kind :test-not #'eq)))
    (dolist (entry lock-entries)
      (unless (gethash (qlot-entry-key entry) locked)
        (setf (gethash (qlot-entry-key entry) locked) entry)))
    (append dists
            (loop for entry in qlfile-entries
                  for lock = (gethash (qlot-entry-key entry) locked)
                  unless (and lock (member lock dists))
                    collect (or lock entry)))))

(defun qlot-kind-rank (kind)
  "Stable rank for deterministic sync planning."
  (case kind
    (:ql 0)
    (:github 1)
    (:git 2)
    (:http 3)
    (:local 4)
    (:dist 5)
    (t 9)))

(defun qlot-entry-key (entry)
  "Deterministic dedupe key for ENTRY."
  (format nil "~a|~a" (string-downcase (symbol-name (qlot-entry-kind entry)))
          (string-downcase (or (qlot-entry-name entry) ""))))

(defun dedupe-qlot-entries (entries)
  "Deduplicate entries by kind+name, preferring entries with explicit ref."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (entry entries)
      (let* ((key (qlot-entry-key entry))
             (existing (gethash key table)))
        (setf (gethash key table)
              (cond
                ((null existing) entry)
                ((and (qlot-entry-ref entry) (null (qlot-entry-ref existing))) entry)
                (t existing)))))
    (loop for value being the hash-values of table collect value)))

(defun qlot-entry< (left right)
  "Deterministic ordering for sync plan."
  (let ((lr (qlot-kind-rank (qlot-entry-kind left)))
        (rr (qlot-kind-rank (qlot-entry-kind right))))
    (if (/= lr rr)
        (< lr rr)
        (string< (string-downcase (or (qlot-entry-name left) ""))
                 (string-downcase (or (qlot-entry-name right) ""))))))

(defun build-qlot-sync-plan (entries)
  "Normalize and deterministically order qlot ENTRIES."
  (sort (dedupe-qlot-entries entries) #'qlot-entry<))

(defun qlot-installable-entry-p (entry)
  "Return T when ENTRY maps directly to cl-repo install."
  (eq (qlot-entry-kind entry) :ql))
