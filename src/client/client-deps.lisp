(defpackage :cl-repository-client/client-deps
  (:use :cl)
  (:import-from :cl-repository-client/installer #:*systems-root* #:rename-directory)
  (:import-from :cl-repository-client/quickload #:ensure-systems #:*install-recorder*)
  (:export #:cmd-client-deps))
(in-package :cl-repository-client/client-deps)

;;; #645: install.sh pulled the ~80 packages under a new client one after
;;; another, several oras processes each: almost six minutes. The client that is
;;; already installed does it in one resolution, with parallel downloads and the
;;; layer cache, in about ten seconds.

(defun cmd-client-deps (directory names)
  "cl-repo client-deps: put NAMES and all they depend on into DIRECTORY as
   NAME-VERSION/, the client tree setup-client.sh builds. What this client runs
   on or the user has installed does not count as there: the tree must be
   complete. A package DIRECTORY has already is left alone. Packages appear only
   when all of them are installed; an error leaves DIRECTORY as it was.
   → the number of packages added."
  (let* ((directory (uiop:ensure-directory-pathname (merge-pathnames directory (uiop:getcwd))))
         ;; inside DIRECTORY: a package gets to its place with a rename
         (store (merge-pathnames ".client-deps/" directory))
         (*systems-root* (merge-pathnames "systems/" store))
         ;; not a project's install: no cl-repo.lock
         (*install-recorder* (constantly nil))
         (added 0))
    (ensure-directories-exist *systems-root*)
    (unwind-protect
         (let ((registry (nth-value 1 (ensure-systems names :for-image :fresh))))
           (dolist (tree (remove-if-not #'consp registry) added)
             (let* ((installed (uiop:ensure-directory-pathname (second tree)))
                    (path (last (pathname-directory installed) 2))
                    (place (merge-pathnames (make-pathname :directory (list :relative (format nil "~{~a~^-~}" path)))
                                            directory)))
               (unless (uiop:directory-exists-p place)
                 (rename-directory installed place)
                 (incf added)))))
      (uiop:delete-directory-tree store :validate (lambda (p) (uiop:subpathp p directory))
                                        :if-does-not-exist :ignore))))
