(defpackage :cl-repository-client/registry-entry
  (:use :cl)
  (:export #:*default-namespace*
           #:make-registry-entry
           #:registry-url
           #:registry-namespace
           #:registry-type))

(in-package :cl-repository-client/registry-entry)

;;; One shape and one default for an entry of *REGISTRIES* (#520):
;;; (URL &key namespace type), as cl-repo.conf's :registries writes it.

(defvar *default-namespace* "egao1980/cl-systems"
  "Default repository namespace: an entry without :namespace has this one.")

(defun make-registry-entry (url &key namespace (type :cl-repo))
  "A *REGISTRIES* entry: (URL :namespace NAMESPACE :type TYPE). NAMESPACE
   NIL means *DEFAULT-NAMESPACE*."
  (check-type url string)
  (list url :namespace (or namespace *default-namespace*) :type type))

(defun registry-url (entry)
  "The registry URL of ENTRY."
  (first entry))

(defun registry-namespace (entry)
  "ENTRY's :namespace, else *DEFAULT-NAMESPACE*."
  (or (getf (rest entry) :namespace) *default-namespace*))

(defun registry-type (entry)
  "ENTRY's :type: :CL-REPO (default) or :OCICL."
  (getf (rest entry) :type :cl-repo))
