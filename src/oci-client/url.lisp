(defpackage :cl-oci-client/url
  (:use :cl)
  (:import-from :quri)
  (:export #:url-authority
           #:url-origin
           #:repository-namespace
           #:repository-leaf))
(in-package :cl-oci-client/url)

;;; One definition of "the host of a registry URL" and of splitting a
;;; repository path (cl-repository#545). URLs go through quri, which the
;;; client already loads; a registry given without a scheme ("ghcr.io",
;;; "localhost:5050/v2") is read as https.

(defun %uri (url)
  (quri:uri (if (search "://" url) url (concatenate 'string "https://" url))))

(defun url-authority (url)
  "host[:port] of URL, a registry URL or bare host, lowercased. No userinfo;
   a port that is the scheme's default is dropped (quri). \"https://GHCR.io/v2\",
   \"ghcr.io\" and \"ghcr.io:443\" are all \"ghcr.io\"; an IPv6 literal keeps
   its brackets."
  (let* ((authority (or (quri:uri-authority (%uri url)) ""))
         (at (position #\@ authority :from-end t)))
    (string-downcase (if at (subseq authority (1+ at)) authority))))

(defun url-origin (url)
  "scheme://authority of URL, lowercased (URL-AUTHORITY after the scheme):
   the requests of one registry share their host's state. A URL without a
   scheme gives its authority alone."
  (if (search "://" url)
      (format nil "~(~a~)://~a" (quri:uri-scheme (%uri url)) (url-authority url))
      (url-authority url)))

(defun repository-namespace (repository)
  "All of REPOSITORY before its last /: \"egao1980/cl-systems/alexandria\" →
   \"egao1980/cl-systems\". \"\" for a repository with no /."
  (subseq repository 0 (or (position #\/ repository :from-end t) 0)))

(defun repository-leaf (repository)
  "The last segment of REPOSITORY: \"egao1980/cl-systems/alexandria\" →
   \"alexandria\"."
  (subseq repository (1+ (or (position #\/ repository :from-end t) -1))))
