(defpackage :cl-oci-client/tests/pagination-test
  (:use :cl :rove)
  (:import-from :cl-oci-client/registry #:make-registry)
  (:import-from :cl-oci-client/content-discovery
                #:list-tags-paginated #:list-referrers #:next-link-path)
  (:import-from :cl-oci/image-index #:image-index-manifests)
  (:import-from :cl-oci/descriptor #:descriptor-digest))
(in-package :cl-oci-client/tests/pagination-test)

;;; A registry that answers in pages, as GHCR does past 100 tags: each page
;;; but the last carries a Link: <...>; rel="next" header.

(defun headers (&rest pairs)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (k v) on pairs by #'cddr do (setf (gethash k table) v))
    table))

(defun call-with-pages (pages thunk)
  "PAGES: (path body link) lists. REGISTRY-REQUEST answers PATH with BODY and
   a link header LINK (none when NIL). THUNK gets the list of paths asked."
  (let* ((sym 'cl-oci-client/registry:registry-request)
         (orig (fdefinition sym))
         (asked '()))
    (unwind-protect
         (progn
           (setf (fdefinition sym)
                 (lambda (registry method path &rest keys)
                   (declare (ignore registry method keys))
                   (push path asked)
                   (let ((page (assoc path pages :test #'string=)))
                     (unless page (error "unexpected request ~a" path))
                     (values (babel:string-to-octets (second page) :encoding :utf-8)
                             200
                             (if (third page) (headers "link" (third page)) (headers))))))
           (funcall thunk (lambda () (reverse asked))))
      (setf (fdefinition sym) orig))))

(defmacro with-pages ((asked) pages &body body)
  `(call-with-pages ,pages (lambda (,asked) (declare (ignorable ,asked)) ,@body)))

(defun tags-json (&rest tags)
  (format nil "{\"name\":\"ns/x\",\"tags\":[~{\"~a\"~^,~}]}" tags))

(deftest next-link-path-parses-the-header
  (ok (equal "/v2/ns/x/tags/list?last=0.27.75&n=0"
             (next-link-path "</v2/ns/x/tags/list?last=0.27.75&n=0>; rel=\"next\"")))
  (ok (equal "/v2/ns/x/tags/list?n=2&last=b"
             (next-link-path "<https://ghcr.io/v2/ns/x/tags/list?n=2&last=b>; rel=next"))
      "an absolute URL becomes its path")
  (ok (equal "/v2/n?last=c"
             (next-link-path "</v2/p>; rel=\"prev\", </v2/n?last=c>; rel=\"next\""))
      "the next link among several")
  (ok (null (next-link-path nil)))
  (ok (null (next-link-path "</v2/p>; rel=\"prev\""))))

(deftest tag-listing-follows-the-next-link
  (with-pages (asked)
      `(("/v2/ns/x/tags/list" ,(tags-json "0.1.0" "0.27.75")
         "</v2/ns/x/tags/list?last=0.27.75&n=0>; rel=\"next\"")
        ("/v2/ns/x/tags/list?last=0.27.75&n=0" ,(tags-json "0.30.2") nil))
    (ok (equal '("0.1.0" "0.27.75" "0.30.2")
               (list-tags-paginated (make-registry "https://fake.test") "ns/x")))
    (ok (equal '("/v2/ns/x/tags/list" "/v2/ns/x/tags/list?last=0.27.75&n=0")
               (funcall asked)))))

(deftest tag-listing-stops-on-a-repeated-link
  (with-pages (asked)
      `(("/v2/ns/x/tags/list" ,(tags-json "a")
         "</v2/ns/x/tags/list?last=a>; rel=\"next\"")
        ("/v2/ns/x/tags/list?last=a" ,(tags-json "b")
         "</v2/ns/x/tags/list?last=a>; rel=\"next\""))
    (ok (equal '("a" "b")
               (list-tags-paginated (make-registry "https://fake.test") "ns/x")))
    (ok (= 2 (length (funcall asked))))))

(defun referrers-json (&rest digests)
  (format nil "{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",~
               \"manifests\":[~{{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",~
               \"digest\":\"~a\",\"size\":1}~^,~}]}"
          digests))

(deftest referrers-follow-the-next-link
  (with-pages (asked)
      `(("/v2/ns/x/referrers/sha256:root" ,(referrers-json "sha256:a")
         "</v2/ns/x/referrers/sha256:root?last=a>; rel=\"next\"")
        ("/v2/ns/x/referrers/sha256:root?last=a" ,(referrers-json "sha256:b") nil))
    (let ((idx (list-referrers (make-registry "https://fake.test") "ns/x" "sha256:root")))
      (ok (equal '("a" "b")
                 (mapcar (lambda (d) (cl-oci/digest:digest-hex (descriptor-digest d)))
                         (image-index-manifests idx)))))))
