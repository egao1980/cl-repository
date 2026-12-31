(defpackage :cl-repository-client/tests/system-proxy-test
  (:use :cl :rove)
  (:import-from :cl-repository-test-support #:call-with-asdf-state))

(in-package :cl-repository-client/tests/system-proxy-test)

;;; http-protocol reads the proxy of the Windows settings through whatever
;;; process backend is loaded, and names none itself since 0.17.0. cl-repo is
;;; the application, so its own systems must bring one (#652).

(deftest issue-652-the-client-brings-a-process-backend
  (let ((names (call-with-asdf-state
                (lambda ()
                  ;; what roswell/cl-repo.ros loads
                  (mapcar #'asdf:component-name
                          (asdf:required-components (asdf:find-system "cl-repository-client")
                                                    :other-systems t
                                                    :keep-component 'asdf:system))))))
    (ok (member "http-protocol" names :test #'string=))
    (ok (member "process-backend-uiop" names :test #'string=))))

(deftest issue-652-the-windows-proxy-settings-are-read
  ;; Off Windows the lookup reads no registry and never warns.
  (let ((warnings 0))
    (handler-bind ((http-protocol:system-proxy-unavailable
                     (lambda (condition)
                       (incf warnings)
                       (muffle-warning condition))))
      (http-protocol:make-http-proxy-config))
    (ok (= 0 warnings))))
