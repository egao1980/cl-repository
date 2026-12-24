(defpackage :cl-repository-client/digest-cache
  (:use :cl)
  (:import-from :cl-repository-client/installer #:systems-root)
  (:import-from :cl-repository-client/atomic-file #:with-atomic-output-file #:with-data-syntax
                #:read-sexp-file)
  (:export #:*installed-digests*
           #:digest-already-installed-p
           #:record-installed-digest
           #:load-digest-cache
           #:save-digest-cache))
(in-package :cl-repository-client/digest-cache)

(defvar *installed-digests* (make-hash-table :test 'equal)
  "Maps manifest digest string -> install path for dedup across load-system calls.")

(defun cache-file-path ()
  (merge-pathnames ".digest-cache.sexp" (systems-root)))

(defun digest-already-installed-p (digest)
  "Return install path if DIGEST was already installed, NIL otherwise."
  (gethash digest *installed-digests*))

(defun record-installed-digest (digest path)
  "Record that DIGEST was installed at PATH. A directory holds one install:
   a digest recorded for PATH before (the tag was pushed again) goes (#263)."
  (let ((path (namestring path)))
    (loop for old being the hash-keys of *installed-digests* using (hash-value where)
          when (and (equal where path) (not (equal old digest)))
            collect old into stale
          finally (dolist (key stale) (remhash key *installed-digests*)))
    (setf (gethash digest *installed-digests*) path))
  (save-digest-cache))

(defun load-digest-cache ()
  "Load digest cache from disk."
  (handler-case
      (let ((data (read-sexp-file (cache-file-path))))
        (when (listp data)
          (clrhash *installed-digests*)
          (dolist (pair data)
            (setf (gethash (car pair) *installed-digests*) (cdr pair)))))
    (error () nil)))

(defun %portable-string (x)
  "X as a (simple-array character (*)) when it is a string: SBCL's NAMESTRING
   returns a base-string, which WRITE :READABLY T prints as #A((n) BASE-CHAR
   . \"...\"). Only SBCL reads that back; ECL, CCL and ABCL started with an
   empty cache (#231)."
  (if (stringp x) (coerce x '(simple-array character (*))) x))

(defun save-digest-cache ()
  "Persist digest cache to disk, as plain strings any Lisp reads (#231)."
  (let ((path (cache-file-path)))
    (ensure-directories-exist path)
    (handler-case
        (with-atomic-output-file (s path)
          (with-data-syntax
              (let ((entries nil))
                (maphash (lambda (k v)
                           (push (cons (%portable-string k) (%portable-string v)) entries))
                         *installed-digests*)
                (write entries :stream s :readably t))))
      (error () nil))))
