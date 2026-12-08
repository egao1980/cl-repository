(defpackage :cl-repository-client/tests/no-ironclad-test
  (:use :cl :rove))
(in-package :cl-repository-client/tests/no-ironclad-test)

;;; The client computes its digests with crypto-protocol's built-in SHA-256
;;; and SHA-512 and loads no ironclad: not itself, not through an HTTP
;;; backend. Only the QL exporter (MD5) depends on ironclad.

(defun %spec-name (spec)
  "The system name in dependency SPEC, or NIL for a (:feature ...) that is off
   here and for (:require ...)."
  (cond ((stringp spec) spec)
        ((symbolp spec) (string-downcase spec))
        ((eq (first spec) :version) (%spec-name (second spec)))
        ((eq (first spec) :feature)
         (and (uiop:featurep (second spec)) (%spec-name (third spec))))
        (t nil)))

(defun %closure (names)
  "Every system NAMES depend on, as found by ASDF here, names included."
  (let ((seen (make-hash-table :test 'equal)))
    (labels ((walk (name)
               (unless (gethash name seen)
                 (setf (gethash name seen) t)
                 (let ((system (asdf:find-system name nil)))
                   (when system
                     (dolist (spec (append (asdf:system-defsystem-depends-on system)
                                           (asdf:system-depends-on system)))
                       (let ((dep (%spec-name spec)))
                         (when dep (walk dep)))))))))
      (mapc #'walk names))
    (loop for k being the hash-keys of seen collect k)))

(defparameter +client-systems+
  '("cl-repository-client" "cl-oci" "cl-oci-client"
    ;; the HTTP backends ENSURE-HTTP-BACKEND may load
    "http-backend-dexador" "http-encoding-chipz" "http-backend-async"
    "event-backend-libuv" "cl-stack-ssl"))

(deftest client-closure-has-no-ironclad
  (let ((closure (%closure +client-systems+)))
    (ok (member "crypto-protocol" closure :test #'string=))
    (ok (member "dexador" closure :test #'string=) "dexador is in the closure")
    (ok (member "cl-cookie" closure :test #'string=) "cl-cookie is in the closure")
    (ok (notany (lambda (n) (or (string= n "ironclad") (uiop:string-prefix-p "ironclad/" n)))
                closure)
        (format nil "no ironclad among ~d systems" (length closure)))))

(deftest loading-the-client-loads-no-ironclad
  ;; the suite runs in a fresh image with the client loaded, and the
  ;; dexador backend (the test system depends on it: dexador, cl-cookie)
  (ok (find-package :dexador))
  (ok (find-package :cl-cookie))
  (ng (find-package :ironclad)))
