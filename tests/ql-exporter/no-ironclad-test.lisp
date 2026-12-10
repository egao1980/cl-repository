(defpackage :cl-repository-ql-exporter/tests/no-ironclad-test
  (:use :cl :rove))
(in-package :cl-repository-ql-exporter/tests/no-ironclad-test)

;;; #394: the exporter's archive MD5 is crypto-protocol's built-in one.
;;; The suite runs in a fresh image with the exporter loaded.

(deftest loading-the-exporter-loads-no-ironclad
  (ok (find-package :cl-repository-ql-exporter/exporter))
  (ng (find-package :ironclad))
  (ng (asdf:component-loaded-p "ironclad/core"))
  (ng (asdf:component-loaded-p "ironclad/digest/md5")))

(deftest archive-md5-is-rfc-1321
  (flet ((md5 (s) (cl-repository-ql-exporter/exporter::archive-md5-hex
                   (babel:string-to-octets s :encoding :latin-1))))
    (ok (string= "d41d8cd98f00b204e9800998ecf8427e" (md5 "")))
    (ok (string= "900150983cd24fb0d6963f7d28e17f72" (md5 "abc")))
    (ok (string= "5d41402abc4b2a76b9719d911017c592" (md5 "hello")))))
