(defpackage :cl-repository-ql-exporter/exporter
  (:use :cl)
  (:import-from :cl-oci-client/http #:http-exchange)
  (:import-from :babel #:string-to-octets)
  (:import-from :cl-oci/runtime #:*quiet* #:*dry-run* #:msg)
  (:import-from :crypto-protocol)
  (:import-from :encoding-protocol)
  (:import-from :cl-oci-client/registry #:registry #:make-registry)
  (:import-from :cl-oci-client/push #:push-blob-check-and-push #:push-manifest)
  (:import-from :cl-oci/media-types #:+oci-image-manifest-v1+ #:+oci-image-index-v1+)
  (:import-from :cl-repository-ql-exporter/dist-parser
                #:ql-dist #:ql-dist-archive-base-url
                #:ql-release #:ql-release-project #:ql-release-url #:ql-release-prefix
                #:ql-release-file-md5
                #:ql-system #:ql-system-project
                #:fetch-and-parse-dist)
  (:import-from :cl-repository-ql-exporter/repackager
                #:repackage-project #:repackage-result
                #:repackage-result-index-json #:repackage-result-index-digest
                #:repackage-result-manifest-json #:repackage-result-manifest-digest
                #:repackage-result-blobs)
  (:import-from :cl-repository-ql-exporter/incremental #:manifest-exists-in-registry-p)
  (:export #:export-dist
           #:export-project-to-registry
           #:version-from-prefix
           #:install-locally
           #:export-summary))
(in-package :cl-repository-ql-exporter/exporter)

(defun archive-md5-hex (octets)
  "Lower-case hex MD5 of OCTETS, as releases.txt gives it (#258). MD5 comes
   from crypto-protocol's built-in code (no backend needed, no ironclad)."
  (string-downcase
   (encoding-protocol:encode (crypto-protocol:digest octets :algorithm :md5 :backend nil)
                             :encoding :base16)))

(defun download-archive (url &key expected-md5)
  "Download a .tgz archive, return as octet vector.
   When EXPECTED-MD5 is given (from releases.txt), verify it and signal
   an error on mismatch so corrupted/tampered archives are never repackaged."
  (let* ((body (multiple-value-bind (resp status)
                   (http-exchange :get url :force-binary t :verify t :decompress nil)
                 (unless (<= 200 status 299)
                   (error "Failed to download ~a (HTTP ~a)" url status))
                 resp))
         (data (etypecase body
                 ((vector (unsigned-byte 8)) body)
                 (string (string-to-octets body :encoding :latin-1)))))
    (when (and expected-md5 (plusp (length expected-md5)))
      (let ((actual (archive-md5-hex data)))
        (unless (string-equal actual expected-md5)
          (error "MD5 mismatch for ~a: expected ~a, got ~a" url expected-md5 actual))))
    data))

(defun version-from-prefix (prefix &optional project)
  "Version tag of a QL release PREFIX such as 'alexandria-20260101-git'.
   PROJECT, when given, is stripped as a whole: 'cl-who-20260101-git' →
   '20260101-git' (splitting at the first hyphen gave 'who-20260101-git').
   Without it the version starts at the first hyphen followed by a digit."
  (let ((head (and project (format nil "~a-" project))))
    (cond ((and head (> (length prefix) (length head))
                (string= head prefix :end2 (length head)))
           (subseq prefix (length head)))
          (t
           (let ((pos (loop for i from 0 below (1- (length prefix))
                            when (and (char= (char prefix i) #\-)
                                      (digit-char-p (char prefix (1+ i))))
                              return i)))
             (if pos (subseq prefix (1+ pos)) prefix))))))

(defun systems-for-project (all-systems project-name)
  "Filter systems list for a specific project."
  (remove-if-not (lambda (s) (string= (ql-system-project s) project-name)) all-systems))

(defun export-project-to-registry (registry repository release systems &key version)
  "Export a single project to the registry. Returns :PUSHED when published,
   :INSTALLED when the INSTALL-LOCALLY restart installed it unpublished, NIL
   on failure."
  (let* ((project-name (ql-release-project release))
         (archive-url (ql-release-url release))
         (ver (or version (version-from-prefix (ql-release-prefix release) project-name))))
    (msg "~&  Downloading ~a..." project-name)
    (force-output)
    (let ((archive-data (handler-case
                            (download-archive archive-url
                                              :expected-md5 (ql-release-file-md5 release))
                          (error (e)
                            (msg " FAILED: ~a~%" e)
                            (return-from export-project-to-registry nil)))))
      (msg " ~d bytes~%" (length archive-data))
      (restart-case
          (let ((result (repackage-project archive-data release systems :version ver)))
            (dolist (blob-pair (repackage-result-blobs result))
              (push-blob-check-and-push registry repository
                                        (cdr blob-pair) (car blob-pair)))
            (push-manifest registry repository
                           (repackage-result-manifest-digest result)
                           (repackage-result-manifest-json result)
                           :content-type +oci-image-manifest-v1+)
            (push-manifest registry repository ver
                           (repackage-result-index-json result)
                           :content-type +oci-image-index-v1+)
            (msg "~&  Pushed ~a:~a~%" repository ver)
            :pushed)
        (install-locally (installer)
          :report (lambda (s) (format s "Install ~a ~a locally instead of publishing it"
                                      project-name ver))
          ;; INSTALLER: (project version tar-gz-octets) → unpacks the release.
          (funcall installer project-name ver archive-data)
          :installed)))))

(defun export-dist (dist-url target-registry-url
                    &key (namespace "cl-systems")
                         filter
                         incremental
                         dry-run)
  "Export a Quicklisp dist to an OCI registry.
   DIST-URL is the URL to distinfo.txt.
   TARGET-REGISTRY-URL is the registry URL (e.g. 'http://localhost:5050').
   NAMESPACE is the repository namespace prefix.
   FILTER is a predicate (lambda (project-name) -> boolean), or a comma-separated string.
   INCREMENTAL if true, skip already-pushed projects.
   DRY-RUN if true, print what would be pushed without pushing.
   Also respects *dry-run* and *quiet*."
  (let ((*dry-run* (or *dry-run* dry-run)))
    (msg "~&Fetching dist metadata from ~a...~%" dist-url)
    (multiple-value-bind (dist releases systems) (fetch-and-parse-dist dist-url)
      (declare (ignore dist))
      (let* ((registry (make-registry target-registry-url))
             (filter-fn (make-filter-fn filter))
             (total (length releases))
             (processed 0)
             (installed 0)
             (skipped 0)
             (failed 0))
        (msg "~&Found ~d projects, ~d systems~%" total (length systems))
        (dolist (release releases)
          (let* ((project-name (ql-release-project release))
                 (repository (format nil "~a/~a" namespace project-name))
                 (ver (version-from-prefix (ql-release-prefix release) project-name)))
            (cond
              ((and filter-fn (not (funcall filter-fn project-name)))
               (incf skipped))
              (*dry-run*
               (msg "~&  [dry-run] Would push ~a:~a~%" repository ver)
               (incf processed))
              ((and incremental (manifest-exists-in-registry-p registry repository ver))
               (msg "~&  [skip] ~a:~a already exists~%" repository ver)
               (incf skipped))
              (t
               (let ((proj-systems (systems-for-project systems project-name)))
                 (case (export-project-to-registry registry repository release proj-systems
                                                   :version ver)
                   (:installed (incf installed))
                   ((nil) (incf failed))
                   (t (incf processed))))))))
        (msg "~&~a~%" (export-summary processed installed skipped failed total))
        (values processed installed skipped failed)))))

(defun export-summary (pushed installed skipped failed total)
  "One-line export summary. A local-only install is not a push."
  (format nil "Export complete: ~d pushed, ~@[~d installed locally (unpublished), ~]~d skipped, ~d failed (of ~d total)"
          pushed (and (plusp installed) installed) skipped failed total))

(defun make-filter-fn (filter)
  "Make a filter predicate. FILTER can be NIL, a function, or a comma-separated string."
  (etypecase filter
    (null nil)
    (function filter)
    (string (let ((names (mapcar (lambda (s) (string-trim " " s))
                                 (uiop:split-string filter :separator ","))))
              (lambda (name) (member name names :test #'string-equal))))))
