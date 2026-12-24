(defpackage :cl-oci/tests/serialization-test
  (:use :cl :rove)
  (:import-from :cl-oci/serialization #:to-json-string #:from-json-string #:from-json)
  (:import-from :cl-oci/conditions #:oci-parse-error)
  (:import-from :cl-oci/manifest #:manifest #:make-manifest #:manifest-schema-version
                #:manifest-layers)
  (:import-from :cl-oci/image-index #:image-index #:make-image-index #:image-index-manifests)
  (:import-from :cl-oci/descriptor #:make-descriptor #:descriptor-media-type #:descriptor-size)
  (:import-from :cl-oci/digest #:parse-digest #:format-digest #:digest-algorithm)
  (:import-from :cl-oci/platform #:make-platform #:platform-os)
  (:import-from :cl-oci/config #:cl-system-config #:make-cl-system-config #:config-system-name
                #:config-depends-on #:config-cffi-libraries
                #:active-dependencies #:dependency-name #:dependency-version #:dependency-feature)
  (:import-from :cl-oci/media-types #:+oci-image-manifest-v1+ #:+oci-image-config-v1+
                #:+oci-image-layer-tar-gzip+ #:+oci-image-index-v1+))
(in-package :cl-oci/tests/serialization-test)

(defun make-test-manifest ()
  (let ((config (make-descriptor :media-type +oci-image-config-v1+
                                 :digest (parse-digest "sha256:aaa111")
                                 :size 128))
        (layer (make-descriptor :media-type +oci-image-layer-tar-gzip+
                                :digest (parse-digest "sha256:bbb222")
                                :size 2048)))
    (make-manifest :config config :layers (list layer))))

(deftest manifest-round-trip
  (let* ((m (make-test-manifest))
         (json (to-json-string m))
         (m2 (from-json 'manifest json)))
    (ok (= (manifest-schema-version m2) 2))
    (ok (= (length (manifest-layers m2)) 1))
    (ok (= (descriptor-size (first (manifest-layers m2))) 2048))))

(deftest image-index-round-trip
  (let* ((desc (make-descriptor :media-type +oci-image-manifest-v1+
                                :digest (parse-digest "sha256:ccc333")
                                :size 512
                                :platform (make-platform :os "linux" :architecture "amd64")))
         (idx (make-image-index :manifests (list desc)))
         (json (to-json-string idx))
         (idx2 (from-json 'image-index json)))
    (ok (= (length (image-index-manifests idx2)) 1))
    (let ((d (first (image-index-manifests idx2))))
      (ok (string= (platform-os (cl-oci/descriptor:descriptor-platform d)) "linux")))))

(deftest cl-system-config-round-trip
  (let* ((cfg (make-cl-system-config :system-name "test-system"
                                     :version "1.0.0"
                                     :depends-on '("alexandria" "cffi")
                                     :provides '("test-system" "test-system/utils")))
         (json (to-json-string cfg))
         (cfg2 (from-json 'cl-system-config json)))
    (ok (string= (config-system-name cfg2) "test-system"))
    (ok (= (length (config-depends-on cfg2)) 2))))

(deftest versioned-deps-round-trip
  (let* ((cfg (make-cl-system-config :system-name "my-app"
                                     :version "2.0.0"
                                     :depends-on '("alexandria" ("babel" . "0.5") "cffi")))
         (json (to-json-string cfg))
         (cfg2 (from-json 'cl-system-config json))
         (deps (config-depends-on cfg2)))
    (ok (= (length deps) 3))
    (ok (stringp (first deps)))
    (ok (string= (first deps) "alexandria"))
    ;; Second dep should be a cons with version
    (ok (consp (second deps)))
    (ok (string= (car (second deps)) "babel"))
    (ok (string= (cdr (second deps)) "0.5"))
    (ok (stringp (third deps)))
    (ok (string= (third deps) "cffi"))))

(deftest feature-gated-deps-round-trip
  "#406: a (:feature EXPR DEP) dependency keeps its feature expression in the config."
  (let* ((deps '("alexandria"
                 (:feature :atomic-protocol-locks "bordeaux-threads")
                 (:feature (:or :win32 (:and :darwin (:not :x86-64))) ("cffi" . "0.24"))))
         (cfg (make-cl-system-config :system-name "fg" :version "0.1.0" :depends-on deps))
         (json (to-json-string cfg))
         (cfg2 (from-json 'cl-system-config json)))
    (ok (search "\"feature\":\":atomic-protocol-locks\"" json) "the gate is in the JSON")
    (ok (search "\"feature\":\"(:or :win32 (:and :darwin (:not :x86-64)))\"" json))
    (ok (equal deps (config-depends-on cfg2)))))

(deftest unreadable-feature-keeps-the-dependency
  "A feature string that is no feature expression: the dependency stays, ungated."
  (dolist (feature '("#.(error \"boom\")" "(:or :a" "(:xor :a :b)" "\"str\"" "42" "(:or . :a)"))
    (let ((cfg (from-json 'cl-system-config
                          (format nil "{\"system-name\":\"fg\",\"depends-on\":[{\"name\":\"b\",\"feature\":~s}]}"
                                  feature))))
      (ok (equal '("b") (config-depends-on cfg)) feature))))

(deftest active-dependencies-follow-the-features
  "#406: the installing Lisp keeps the gated dependencies whose feature holds."
  (let ((deps '("a" (:feature :fg-locks ("b" . "0.9")) (:feature (:not :fg-locks) "c")
                (:feature (:or :win32 :fg-win) "d"))))
    (ok (equal '("a" "c") (active-dependencies deps '())))
    (ok (equal '("a" ("b" . "0.9")) (active-dependencies deps '(:fg-locks))))
    (ok (equal '("a" "c" "d") (active-dependencies deps '(:fg-win))))
    (ok (equal '("a" "b" "c" "d")
               (mapcar #'dependency-name deps)))
    (ok (equal '(nil "0.9" nil nil) (mapcar #'dependency-version deps)))
    (ok (equal '(nil :fg-locks (:not :fg-locks) (:or :win32 :fg-win))
               (mapcar #'dependency-feature deps)))))

(deftest cffi-libraries-round-trip
  (testing "structured cffi-libraries (name -> define-foreign-library/canary/search-path) survive round-trip"
    (let* ((cfg (make-cl-system-config
                 :system-name "cffi-user"
                 :cffi-libraries '(("libffi" :define-foreign-library "cffi::libffi"
                                    :canary "ffi_call" :search-path "native/")
                                   "libplain")))
           (cfg2 (from-json 'cl-system-config (to-json-string cfg)))
           (libs (config-cffi-libraries cfg2))
           (libffi (assoc "libffi" libs :test #'string=))
           (plain (assoc "libplain" libs :test #'string=)))
      (ok (= (length libs) 2))
      (ok (string= (getf (cdr libffi) :define-foreign-library) "cffi::libffi"))
      (ok (string= (getf (cdr libffi) :canary) "ffi_call"))
      (ok (string= (getf (cdr libffi) :search-path) "native/"))
      ;; bare name normalizes to (NAME) with an empty plist
      (ok (and plain (null (cdr plain)))))))

(deftest from-json-of-an-unknown-class-signals
  "cl-repository#523: FROM-JSON dispatches on cl-oci's class symbols. A
   symbol that only shares a name (or an unknown one) is an OCI-PARSE-ERROR,
   not a manifest."
  (let ((json (to-json-string (make-test-manifest))))
    (ok (typep (from-json 'manifest json) 'manifest))
    (ok (signals (from-json :manifest json) 'oci-parse-error) "a keyword of the same name")
    (ok (signals (from-json 'no-such-oci-class json) 'oci-parse-error) "an unknown class")))
