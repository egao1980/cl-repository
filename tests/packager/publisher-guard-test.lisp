(defpackage :cl-repository-packager/tests/publisher-guard-test
  (:use :cl :rove)
  (:import-from :cl-repository-packager/publisher
                #:publish-package #:alias-tag-decision #:spec-canonical-name
                #:spec-provides #:*force-aliases*)
  (:import-from :cl-repository-packager/build-matrix #:package-spec #:build-result))
(in-package :cl-repository-packager/tests/publisher-guard-test)

;;; cl-repository#287: PUBLISH-PACKAGE must not overwrite a provided name's
;;; tag that holds another package. A scripted registry (an http-protocol
;;; backend whose SEND answers from an in-memory store) records what each
;;; repository's tags hold.

(defclass scripted-backend (http-protocol:http-backend)
  ((manifests :initform (make-hash-table :test 'equal) :reader stored-manifests)
   (types :initform (make-hash-table :test 'equal) :reader stored-types)
   (requests :initform '() :accessor scripted-requests))
  (:default-initargs :name "scripted"))

(defun respond (status &key (body "") headers)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (name . value) in headers
          do (setf (gethash (string-downcase name) table) value))
    (make-instance 'http-protocol:http-response
                   :status status :headers table
                   :body (if (stringp body) (babel:string-to-octets body :encoding :utf-8) body))))

(defun fake-digest (octets)
  "The digest a registry answers with: the client checks it (#631)."
  (cl-oci/digest:format-digest (cl-oci/digest:compute-digest octets)))

(defun split-manifest-path (url)
  "(repo . reference) of a /v2/<repo>/manifests/<reference> URL, or NIL."
  (let ((v2 (search "/v2/" url))
        (m (search "/manifests/" url)))
    (when (and v2 m)
      (cons (subseq url (+ v2 4) m) (subseq url (+ m 11))))))

(defmethod http-protocol:send ((backend scripted-backend) client request &key)
  (declare (ignore client))
  (let* ((method (http-protocol:http-request-method request))
         (url (http-protocol:http-request-url request))
         (key (split-manifest-path url)))
    (push (list method url) (scripted-requests backend))
    (cond
      ((and key (eq method :put))
       (let ((content (http-protocol:http-request-content request))
             (type (cdr (assoc "content-type" (http-protocol:http-request-headers request)
                               :test #'string-equal))))
         (setf (gethash key (stored-manifests backend)) content
               (gethash key (stored-types backend)) type)
         (respond 201 :headers `(("docker-content-digest" . ,(fake-digest content))))))
      (key
       (let ((content (gethash key (stored-manifests backend))))
         (if content
             (respond 200 :body (if (eq method :head) "" content)
                          :headers `(("docker-content-digest" . ,(fake-digest content))
                                     ("content-type" . ,(gethash key (stored-types backend)))))
             (respond 404 :body "{\"errors\":[{\"code\":\"MANIFEST_UNKNOWN\"}]}"))))
      ;; Every blob exists; mounts succeed.
      ((search "/blobs/uploads/" url) (respond 201 :headers '(("location" . "/up"))))
      ((search "/blobs/" url) (respond 200))
      (t (respond 200 :body "{}")))))

(defun call-with-registry (fn)
  (let* ((backend (make-instance 'scripted-backend))
         (http-protocol:*http-backend* backend)
         (cl-oci-client/http::*http-clients* '())
         (cl-oci-client/http:*host-outcomes* (make-hash-table :test 'equal))
         (cl-oci-client/registry:*registry-retries* 0)
         (cl-oci-client/registry:*token-cache-enabled* nil)
         (cl-oci/runtime:*quiet* t))
    (funcall fn (cl-oci-client/registry:make-registry "https://r.test") backend)))

(defun stored-title (backend repo tag)
  "The title annotation REPO:TAG holds, or NIL."
  (let ((content (gethash (cons repo tag) (stored-manifests backend))))
    (when content
      (let ((ann (gethash "annotations"
                          (yason:parse (babel:octets-to-string content :encoding :utf-8)))))
        (and ann (gethash "org.opencontainers.image.title" ann))))))

(defun stored-alias (backend repo)
  "The alias-for annotation of REPO:latest, or NIL."
  (let ((content (gethash (cons repo "latest") (stored-manifests backend))))
    (when content
      (let ((ann (gethash "annotations"
                          (yason:parse (babel:octets-to-string content :encoding :utf-8)))))
        (and ann (gethash "dev.common-lisp.alias-for" ann))))))

(defun fake-build (name version)
  "A BUILD-RESULT whose index is titled NAME, with no blobs or manifests."
  (let ((json (format nil "{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[],\"annotations\":{\"org.opencontainers.image.title\":\"~a\",\"org.opencontainers.image.version\":\"~a\"}}"
                      name version)))
    (make-instance 'build-result
                   :index-json json
                   :index-digest (fake-digest (babel:string-to-octets json :encoding :utf-8))
                   :blobs '() :manifests '())))

(defun spec (name version &rest provides)
  (make-instance 'package-spec :name name :version version
                               :provides (or provides (list name))))

(defun publish (registry name version &rest provides)
  (publish-package registry "ns" version (fake-build name version)
                   (apply #'spec name version provides)
                   :skip-catalog t))

(deftest sibling-publishes-keep-each-others-release
  ;; The #287 repro: a provides b, b provides a, both at 1.0.0.
  (call-with-registry
   (lambda (reg backend)
     (publish reg "a" "1.0.0" "a" "b")
     (ok (equal "a" (stored-title backend "ns/a" "1.0.0")))
     (ok (equal "a" (stored-title backend "ns/b" "1.0.0")) "b:1.0.0 is still free: a mounts it")
     (publish reg "b" "1.0.0" "b" "a")
     (ok (equal "b" (stored-title backend "ns/b" "1.0.0")) "b's own publish takes its tag back")
     (ok (equal "a" (stored-title backend "ns/a" "1.0.0")) "a's own release is not overwritten")
     (publish reg "a" "1.0.0" "a" "b")
     (ok (equal "a" (stored-title backend "ns/a" "1.0.0")))
     (ok (equal "b" (stored-title backend "ns/b" "1.0.0")) "b's own release is not overwritten"))))

(deftest a-third-package-tag-is-skipped-unless-forced
  (call-with-registry
   (lambda (reg backend)
     (publish reg "c" "2.0.0" "c" "x")      ; x:2.0.0 holds c
     (publish reg "d" "2.0.0" "d" "x")
     (ok (equal "c" (stored-title backend "ns/x" "2.0.0")) "skipped without force")
     (let ((*force-aliases* t))
       (publish reg "d" "2.0.0" "d" "x"))
     (ok (equal "d" (stored-title backend "ns/x" "2.0.0")) "pushed with force"))))

(deftest force-never-overwrites-the-secondary-own-release
  (call-with-registry
   (lambda (reg backend)
     (publish reg "y" "1.0.0")
     (let ((*force-aliases* t))
       (publish reg "z" "1.0.0" "z" "y"))
     (ok (equal "y" (stored-title backend "ns/y" "1.0.0"))))))

(deftest a-skipped-secondary-keeps-its-latest-anchor
  (call-with-registry
   (lambda (reg backend)
     (publish reg "y" "1.0.0")
     (ok (equal "y" (stored-alias backend "ns/y")))
     (publish reg "z" "1.0.0" "z" "y")
     (ok (equal "y" (stored-alias backend "ns/y")) "skipped tag: anchor untouched")
     ;; A newer z whose y tag is free still mounts the tag, but y:latest,
     ;; which names y's own release, stays on y.
     (publish reg "z" "2.0.0" "z" "y")
     (ok (equal "z" (stored-title backend "ns/y" "2.0.0")))
     (ok (equal "y" (stored-alias backend "ns/y"))))))

(deftest the-primary-comes-from-the-spec-name
  (let ((s (spec "cffi-grovel" "0.24.1" "cffi-examples" "cffi-grovel" "cffi")))
    (ok (equal "cffi-grovel" (spec-canonical-name s)))
    (ok (equal '("cffi-grovel" "cffi-examples" "cffi") (spec-provides s))))
  (ok (equal "a" (spec-canonical-name (spec "a/sub" "1" "a" "a/sub"))))
  (ok (equal "only" (spec-canonical-name
                     (make-instance 'package-spec :name "only" :provides nil))))
  (call-with-registry
   (lambda (reg backend)
     (publish reg "cffi-grovel" "0.24.1" "cffi-examples" "cffi-grovel")
     (ok (equal "cffi-grovel" (stored-title backend "ns/cffi-grovel" "0.24.1"))))))

(deftest alias-tag-decision-table
  (ok (eq :push (alias-tag-decision :absent nil "a" "b")))
  (ok (eq :push (alias-tag-decision :present "a" "a" "b")) "our own earlier mount")
  (ok (eq :skip (alias-tag-decision :present "b" "a" "b")))
  (ok (eq :skip (alias-tag-decision :present "b" "a" "b" :force t)))
  (ok (eq :skip (alias-tag-decision :present "c" "a" "b")))
  (ok (eq :push (alias-tag-decision :present "c" "a" "b" :force t)))
  (ok (eq :skip (alias-tag-decision :present nil "a" "b")))
  (ok (eq :skip (alias-tag-decision :unknown nil "a" "b"))))

(defun stored-anchor-version (backend repo)
  "The version annotation of REPO:latest, or NIL."
  (let ((content (gethash (cons repo "latest") (stored-manifests backend))))
    (when content
      (let ((ann (gethash "annotations"
                          (yason:parse (babel:octets-to-string content :encoding :utf-8)))))
        (and ann (gethash "org.opencontainers.image.version" ann))))))

(deftest an-own-publish-repoints-an-anchor-at-another-package
  ;; #291: blackboard-protocol:latest named 0.3.0, capability-protocol's
  ;; alias mount; blackboard's own publishes of 0.2.x kept it.
  (call-with-registry
   (lambda (reg backend)
     (publish reg "cap" "0.3.0" "cap" "bb")
     (ok (equal "cap" (stored-title backend "ns/bb" "0.3.0")) "precondition: the alias mount")
     (ok (equal "cap" (stored-alias backend "ns/bb")) "precondition: bb:latest names cap")
     (publish reg "bb" "0.2.3" "bb")
     (ok (equal "bb" (stored-alias backend "ns/bb")) "bb's own publish takes its anchor")
     (ok (equal "0.2.3" (stored-anchor-version backend "ns/bb")))
     (publish reg "cap" "0.3.0" "cap" "bb")
     (ok (equal "bb" (stored-alias backend "ns/bb")) "a provider's publish leaves it on bb"))))

(deftest an-own-publish-keeps-a-newer-own-release
  (call-with-registry
   (lambda (reg backend)
     (publish reg "bb" "0.3.0" "bb")
     (publish reg "bb" "0.2.0" "bb")
     (ok (equal "0.3.0" (stored-anchor-version backend "ns/bb"))))))

(deftest the-anchor-names-a-repository
  ;; #291: alias-for is read as a repository name.
  (call-with-registry
   (lambda (reg backend)
     (publish reg "cl+ssl" "1.0.0" "cl+ssl")
     (ok (equal "cl-plus-ssl" (stored-alias backend "ns/cl-plus-ssl"))))))

(deftest issue-429-repeat-publish-preserves-existing-platforms
  (rove-fixtures:with-fixture (dir cl-repository-test-support/fixtures:scratch-directory)
    (let* ((file (merge-pathnames "native.bin" dir))
           (spec (spec "demo" "1.0")))
      (setf (cl-repository-packager/build-matrix:package-spec-source-dir spec) dir)
      (with-open-file (out file :direction :output)
        (write-line "original" out))
      (call-with-registry
       (lambda (reg backend)
         (labels ((overlay (arch &optional name lisp)
                    (make-instance 'cl-repository-packager/build-matrix:overlay-spec
                                   :os "linux" :arch arch :name name :lisp lisp
                                   :native-paths (list (namestring file))))
                  (send (overlays &optional force)
                    (setf (cl-repository-packager/build-matrix:package-spec-overlays spec) overlays
                          (scripted-requests backend) nil)
                    (publish-package reg "ns" "1.0" nil spec :skip-catalog t :skip-existing (not force)))
                  (writes ()
                    (count :put (scripted-requests backend) :key #'first))
                  (digests ()
                    (mapcar (lambda (d) (cl-oci/digest:format-digest (cl-oci/descriptor:descriptor-digest d)))
                            (cl-oci/image-index:image-index-manifests
                             (cl-oci-client/pull:pull-manifest reg "ns/demo" "1.0")))))
           (let* ((base (list (overlay "amd64")))
                  (all (append base (list (overlay "arm64") (overlay "amd64" "gpu")
                                          (overlay "amd64" nil "ecl"))))
                  (first (send base))
                  (old (digests)))
             (ok (= 2 (length old)))
             (with-open-file (out file :direction :output :if-exists :supersede)
               (write-line "rebuilt" out))
             (ok (equal first (send base)))
             (ok (zerop (writes)) "repeating a native publish does not PUT")
             (ok (equal first (send nil)))
             (ok (zerop (writes)) "source-only CLI publish keeps existing releases")
             (send all)
             (ok (= 5 (length (digests))))
             (ok (equal old (subseq (digests) 0 2)) "keep original source and platform")
             (send all)
             (ok (zerop (writes)))
             (let ((single (cl-repository-packager/build-matrix:build-overlay
                            "demo" (first base) :version "1.0")))
               (cl-repository-packager/publisher:publish-overlay
                reg "ns" "demo" "1.0" single :skip-existing t)
               (ok (zerop (writes)) "repeating --overlay skips the upload")
               (cl-repository-packager/publisher:publish-overlay reg "ns" "demo" "1.0" single)
               (ok (= 5 (length (digests))) "a forced overlay replaces its previous descriptor"))
             (let ((generic (cl-repository-packager/build-matrix:build-overlay
                             "demo" (make-instance 'cl-repository-packager/build-matrix:overlay-spec
                                                   :native-paths (list (namestring file)))
                             :version "1.0")))
               (cl-repository-packager/publisher:publish-overlay reg "ns" "demo" "1.0" generic)
               (ok (equal (first old) (first (digests))) "an unqualified overlay cannot replace the universal manifest"))
             (send all t)
             (ok (plusp (writes)) "force rebuilds the release"))))))))
