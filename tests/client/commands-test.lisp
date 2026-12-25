(defpackage :cl-repository-client/tests/commands-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:function-stubs)
  (:import-from :cl-repository-client/registry-entry
                #:*default-namespace* #:registry-url #:registry-namespace #:registry-type)
  (:import-from :cl-repository-client/quickload #:*registries* #:add-registry)
  (:import-from :cl-repository-client/commands #:cmd-search)
  (:import-from :cl-oci-client/conditions #:credentials-rejected #:not-found-error))

(in-package :cl-repository-client/tests/commands-test)

;;;; cl-repository#520: one registry entry shape and default namespace;
;;;; search and lock report registry failures.

(deftest an-entry-without-namespace-gets-the-default-everywhere
  (let ((entry '("https://registry.test")))
    (ok (equal "https://registry.test" (registry-url entry)))
    (ok (equal *default-namespace* (registry-namespace entry)))
    (ok (eq :cl-repo (registry-type entry)))
    (ok (equal (format nil "~a/foo" *default-namespace*)
               (cl-repository-client/constraint-builder::registry-repository entry "foo"))
        "resolution (constraint-builder)")
    (ok (equal (format nil "~a/foo" *default-namespace*)
               (cl-repository-client/sync-lock::package-repository entry "foo"))
        "lock and install (sync-lock)")
    (let ((*registries* '()))
      (add-registry "https://registry.test")
      (ok (equal *default-namespace* (registry-namespace (first *registries*)))
          "add-registry"))
    (ok (eq 'cl-repository-client/commands:*default-namespace* '*default-namespace*)
        "commands re-exports the one variable")))

(defun %signal (type)
  (lambda (&rest args)
    (declare (ignore args))
    (error type :status (if (eq type 'not-found-error) 404 401) :url "https://registry.test/v2/")))

(deftest search-reports-refused-credentials
  "A 401 with credentials is a failure, not \"No results\"."
  (with-fixture (stub function-stubs)
    (funcall stub 'cl-oci-client/registry:registry-request (%signal 'credentials-rejected))
    (let ((*registries* (list (list "https://registry.test"))))
      (ok (signals (cmd-search "foo") 'credentials-rejected)))))

(deftest search-of-an-absent-catalog-finds-nothing
  "404 everywhere: no results, no error."
  (with-fixture (stub function-stubs)
    (funcall stub 'cl-oci-client/registry:registry-request (%signal 'not-found-error))
    (funcall stub 'cl-oci-client/content-discovery:list-tags-paginated (%signal 'not-found-error))
    (let ((*registries* (list (list "https://registry.test")))
          (cl-oci/runtime:*quiet* nil))
      (ok (search "No results"
                  (with-output-to-string (*standard-output*)
                    (let ((*error-output* *standard-output*))
                      (cmd-search "foo"))))))))

(deftest lock-entry-reports-refused-credentials
  "cl-repo lock: refused credentials signal; an absent tag gives an entry
   without a digest, as before."
  (with-fixture (stub function-stubs)
    (let ((*registries* (list (list "https://registry.test"))))
      (funcall stub 'cl-oci-client/pull:pull-manifest-raw (%signal 'credentials-rejected))
      (ok (signals (cl-repository-client/commands::resolve-lockfile-entry "foo" "1.0")
              'credentials-rejected))
      (funcall stub 'cl-oci-client/pull:pull-manifest-raw (%signal 'not-found-error))
      (let ((entry (let ((cl-oci/runtime:*quiet* t))
                     (cl-repository-client/commands::resolve-lockfile-entry "foo" "1.0"))))
        (ok (equal "" (cl-repository-client/lockfile:lockfile-entry-index-digest entry)))))))
