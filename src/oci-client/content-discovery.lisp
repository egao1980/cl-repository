(defpackage :cl-oci-client/content-discovery
  (:use :cl)
  (:import-from :babel #:octets-to-string)
  (:import-from :cl-oci-client/registry #:registry #:registry-request)
  (:import-from :cl-oci-client/http #:response-header-value)
  (:import-from :cl-oci/image-index #:image-index #:image-index-manifests)
  (:import-from :uiop)
  (:import-from :cl-oci-client/conditions #:registry-error)
  (:import-from :cl-oci/media-types #:+oci-image-index-v1+)
  (:import-from :cl-oci/serialization #:from-json)
  (:import-from :yason)
  (:export #:list-tags
           #:list-tags-paginated
           #:parse-tag-list
           #:next-link-path
           #:list-referrers))
(in-package :cl-oci-client/content-discovery)

(defun list-tags (registry repository &key (n nil) (last nil) (page nil))
  "List tags for a repository. Returns (values tag-list name link-header).
   PAGE is a path from an earlier answer's Link header (NEXT-LINK-PATH); it
   replaces N and LAST."
  (let ((path (or page
                  (let ((query (format nil "~@[&n=~a~]~@[&last=~a~]" n last)))
                    (format nil "/v2/~a/tags/list~@[?~a~]"
                            repository (and (plusp (length query)) (subseq query 1)))))))
    (multiple-value-bind (body status headers)
        (registry-request registry :get path)
      (declare (ignore status))
      (let ((json (tag-list-json body)))
        (values (coerce (gethash "tags" json) 'list)
                (gethash "name" json)
                (response-header-value headers "link"))))))

(defun tag-list-json (body)
  (yason:parse (etypecase body
                 (string body)
                 ((vector (unsigned-byte 8))
                  (babel:octets-to-string body :encoding :utf-8)))))

(defun parse-tag-list (body)
  "The tags of a tags/list response BODY, as LIST-TAGS returns them."
  (coerce (gethash "tags" (tag-list-json body)) 'list))

(defun next-rel-p (params)
  "True when the Link entry PARAMS (\"; rel=\\\"next\\\"\") name rel next."
  (dolist (param (uiop:split-string params :separator ";"))
    (let* ((param (string-trim " " param))
           (sep (position #\= param)))
      (when (and sep (string-equal "rel" (string-trim " " (subseq param 0 sep))))
        (return (member "next"
                        (uiop:split-string (string-trim " \"" (subseq param (1+ sep))))
                        :test #'string-equal))))))

(defun next-link-path (link)
  "The request path of the rel=\"next\" entry of a Link header value
   (RFC 8288), or NIL. An absolute URL gives its path and query: requests
   stay on the registry they were sent to."
  (when (and link (plusp (length link)))
    (dolist (entry (uiop:split-string link :separator ","))
      (let* ((open (position #\< entry))
             (close (and open (position #\> entry :start open))))
        (when (and close (next-rel-p (subseq entry (1+ close))))
          (let* ((target (subseq entry (1+ open) close))
                 (scheme (search "://" target)))
            (return
              (if scheme
                  (let ((slash (position #\/ target :start (+ scheme 3))))
                    (if slash (subseq target slash) "/"))
                  target))))))))

(defun call-with-pages (fetch)
  "Call FETCH with NIL (the first page), then with each next page's path
   until an answer has no next link. FETCH returns (values items link).
   Stops when a link repeats one already followed or a page is empty. Returns
   the items of all pages in order."
  (let ((pages '())
        (seen '())
        (page nil))
    (loop
      (multiple-value-bind (items link) (funcall fetch page)
        (push items pages)
        (let ((next (next-link-path link)))
          (when (or (null next) (null items) (member next seen :test #'string=))
            (return (loop for p in (nreverse pages) append p)))
          (push next seen)
          (setf page next))))))

(defun list-tags-paginated (registry repository &key (page-size nil))
  "All tags of REPOSITORY: follows the Link: <...>; rel=\"next\" header of
   each answer (OCI distribution spec; GHCR sends 100 tags a page). PAGE-SIZE
   asks for that many tags a page (n=); NIL leaves it to the registry."
  (call-with-pages
   (lambda (page)
     (multiple-value-bind (tags name link)
         (if page
             (list-tags registry repository :page page)
             (list-tags registry repository :n page-size))
       (declare (ignore name))
       (values tags link)))))

(defun list-referrers (registry repository digest &key artifact-type)
  "List referrers for a manifest digest. Returns an image-index object, or
   NIL when the registry has none. Follows the Link header across pages: the
   index holds the manifests of every page."
  (let ((first-index nil))
    (handler-case
        (let ((manifests
                (call-with-pages
                 (lambda (page)
                   (multiple-value-bind (body status headers)
                       (registry-request registry :get
                                         (or page
                                             (format nil "/v2/~a/referrers/~a~@[?artifactType=~a~]"
                                                     repository digest artifact-type))
                                         :accept +oci-image-index-v1+)
                     (declare (ignore status))
                     (let ((index (from-json 'image-index
                                             (etypecase body
                                               (string body)
                                               ((vector (unsigned-byte 8))
                                                (babel:octets-to-string body :encoding :utf-8))))))
                       (unless first-index (setf first-index index))
                       (values (image-index-manifests index)
                               (response-header-value headers "link"))))))))
          (setf (image-index-manifests first-index) manifests)
          first-index)
      (cl-oci-client/conditions:not-found-error () nil))))
