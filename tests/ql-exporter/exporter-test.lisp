(defpackage :cl-repository-ql-exporter/tests/exporter-test
  (:use :cl :rove)
  (:import-from :cl-repository-ql-exporter/exporter #:export-summary))
(in-package :cl-repository-ql-exporter/tests/exporter-test)

(deftest export-summary-counts-local-installs-apart
  "cl-repository#108: a local-only install was reported as pushed."
  (ok (string= (export-summary 0 1 2381 0 2382)
               "Export complete: 0 pushed, 1 installed locally (unpublished), 2381 skipped, 0 failed (of 2382 total)"))
  (ok (string= (export-summary 3 0 1 1 5)
               "Export complete: 3 pushed, 1 skipped, 1 failed (of 5 total)")))

(defun call-with-archive-server (body fn)
  "Call FN with HTTP-EXCHANGE answering every GET with BODY (a string, as
   octets), as the Quicklisp archive server would."
  (let ((old (fdefinition 'cl-oci-client/http:http-exchange)))
    (unwind-protect
         (progn
           (setf (fdefinition 'cl-oci-client/http:http-exchange)
                 (lambda (method url &rest keys)
                   (declare (ignore method url keys))
                   (values (babel:string-to-octets body :encoding :utf-8) 200
                           (make-hash-table :test 'equal))))
           (funcall fn))
      (setf (fdefinition 'cl-oci-client/http:http-exchange) old))))

(deftest download-archive-checks-the-md5
  "#258: the archive's MD5 from releases.txt is checked. MD5 is the
   exporter's own dependency (ironclad/digest/md5); cl-oci and the client
   load no ironclad."
  (let ((data nil) (bad nil))
    ;; outside OK: Rove handler-cases the form it checks
    (call-with-archive-server
     "hello"
     (lambda ()
       (setf data (handler-case
                      (cl-repository-ql-exporter/exporter::download-archive
                       "https://beta.quicklisp.org/archive/x/x.tgz"
                       :expected-md5 "5d41402abc4b2a76b9719d911017c592")
                    (error (e) (princ-to-string e))))
       (setf bad (handler-case
                     (progn (cl-repository-ql-exporter/exporter::download-archive
                             "https://beta.quicklisp.org/archive/x/x.tgz"
                             :expected-md5 "00000000000000000000000000000000")
                            nil)
                   (error (e) (princ-to-string e))))))
    (ok (typep data '(vector (unsigned-byte 8))) (princ-to-string data))
    (ok (and (stringp bad) (search "MD5 mismatch" bad)) bad)))

(deftest archive-md5-hex
  (ok (string= "5d41402abc4b2a76b9719d911017c592"
               (cl-repository-ql-exporter/exporter::archive-md5-hex
                (babel:string-to-octets "hello" :encoding :utf-8))))
  (ok (string= "d41d8cd98f00b204e9800998ecf8427e"
               (cl-repository-ql-exporter/exporter::archive-md5-hex
                (make-array 0 :element-type '(unsigned-byte 8))))))
