(defpackage :cl-repository-client/lockfile
  (:use :cl)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:read-sexp-file)
  (:export #:lockfile-entry
           #:lockfile-entry-system
           #:lockfile-entry-version
           #:lockfile-entry-index-digest
           #:lockfile-entry-source-digest
           #:lockfile-entry-overlay-digest
           #:lockfile-entry-overlay-digests
           #:lockfile-entry-registry
           #:lockfile-entry-client-tree
           #:read-lockfile
           #:read-lockfile-inputs
           #:write-lockfile
           #:add-lockfile-entry
           #:lockfile-path))
(in-package :cl-repository-client/lockfile)

(defclass lockfile-entry ()
  ((system :type string :initarg :system :accessor lockfile-entry-system)
   (version :type string :initarg :version :accessor lockfile-entry-version)
   (index-digest :type string :initarg :index-digest :accessor lockfile-entry-index-digest)
   (source-digest :type (or null string) :initarg :source-digest
                  :accessor lockfile-entry-source-digest :initform nil)
   (overlay-digest :type (or null string) :initarg :overlay-digest
                   :accessor lockfile-entry-overlay-digest :initform nil)
   (overlay-digests :type list :initarg :overlay-digests
                    :accessor lockfile-entry-overlay-digests :initform nil)
   (registry :type string :initarg :registry :accessor lockfile-entry-registry)
   ;; #172: the project loads this package from the client's own tree
   ;; (CL_REPOSITORY_DEST), not the install tree. Written as :client-tree t;
   ;; a lock an older client wrote has no such key.
   (client-tree :initarg :client-tree :accessor lockfile-entry-client-tree :initform nil)))

(defun lockfile-path (&optional (directory (uiop:getcwd)))
  (merge-pathnames "cl-repo.lock" directory))

(defun entry-to-plist (entry)
  (let ((plist (list :system (lockfile-entry-system entry)
                     :version (lockfile-entry-version entry)
                     :index-digest (lockfile-entry-index-digest entry)
                     :registry (lockfile-entry-registry entry))))
    (when (lockfile-entry-source-digest entry)
      (setf plist (append plist (list :source-digest (lockfile-entry-source-digest entry)))))
    (when (lockfile-entry-overlay-digest entry)
      (setf plist (append plist (list :overlay-digest (lockfile-entry-overlay-digest entry)))))
    (when (lockfile-entry-overlay-digests entry)
      (setf plist (append plist (list :overlay-digests (lockfile-entry-overlay-digests entry)))))
    (when (lockfile-entry-client-tree entry)
      (setf plist (append plist (list :client-tree t))))
    plist))

(defun plist-to-entry (plist)
  (make-instance 'lockfile-entry
                 :system (getf plist :system)
                 :version (getf plist :version)
                 :index-digest (getf plist :index-digest)
                 :source-digest (getf plist :source-digest)
                 :overlay-digest (getf plist :overlay-digest)
                 :overlay-digests (getf plist :overlay-digests)
                 :registry (getf plist :registry)
                 :client-tree (and (getf plist :client-tree) t)))

(defun read-lockfile (&optional (path (lockfile-path)))
  "Read a lockfile, returning a list of LOCKFILE-ENTRY objects."
  (mapcar #'plist-to-entry (read-sexp-file path)))

;;; The inputs record (cl-repository#224): a second form after the entries,
;;; (:inputs (("name" "sha256:...") ...)), the digest of each project file the
;;; lock was resolved from. READ-LOCKFILE, here and in older clients, reads
;;; the first form only, so a lock with the record stays readable by them; a
;;; lock an older client writes has none.

(defun read-lockfile-inputs (&optional (path (lockfile-path)))
  "The inputs record of the lockfile at PATH: a list of (name digest), sorted
   by name, or :NONE when the lock has no record (an older client wrote it,
   or there is no lock). The reader does not evaluate (#. is refused)."
  (if (probe-file path)
      (with-open-file (s path :direction :input)
        (let ((*read-eval* nil)
              (eof '#:eof))
          (read s nil eof)
          (let ((form (read s nil eof)))
            (if (and (consp form)
                     (eq (first form) :inputs)
                     (listp (second form))
                     (every (lambda (pair)
                              (and (consp pair) (stringp (first pair))
                                   (consp (rest pair)) (stringp (second pair))))
                            (second form)))
                (second form)
                :none))))
      :none))

(defun write-lockfile (entries &optional (path (lockfile-path)) (inputs :none))
  "Write a lockfile from a list of LOCKFILE-ENTRY objects. INPUTS, a list of
   (name digest) (READ-LOCKFILE-INPUTS), is written after them unless :NONE."
  (with-atomic-output-file (s path)
    (format s ";;; cl-repo.lock -- auto-generated, do not edit~%")
    (let ((*print-case* :downcase))
      (prin1 (mapcar #'entry-to-plist entries) s)
      (terpri s)
      (unless (eq inputs :none)
        (format s ";;; the project files this lock was resolved from~%")
        (prin1 (list :inputs inputs) s)
        (terpri s)))))

(defun add-lockfile-entry (entry &optional (path (lockfile-path)))
  "Add or update a lockfile entry. The inputs record is kept."
  (let* ((entries (read-lockfile path))
         (existing (find (lockfile-entry-system entry) entries
                         :key #'lockfile-entry-system :test #'string=))
         (new-entries (if existing
                         (substitute entry existing entries)
                         (append entries (list entry)))))
    (write-lockfile new-entries path (read-lockfile-inputs path))
    new-entries))
