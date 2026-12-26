(defpackage :cl-oci/tests/asd-reader-test
  (:use :cl :rove)
  (:import-from :cl-oci/asd-reader
                #:asd-defsystem-forms #:asd-defsystem-form #:defsystem-form-name
                #:directory-defsystem-forms
                #:asd-read-error #:asd-read-error-file #:asd-read-error-line
                #:read-asd-source #:write-asd-source #:find-system-entry
                #:system-entry-element #:plist-option #:element-text
                #:element-start #:element-end))
(in-package :cl-oci/tests/asd-reader-test)

(defvar *evaluated* nil "Set when code in a test .asd runs.")

(defparameter *evil* "#.(setf cl-oci/tests/asd-reader-test::*evaluated* t)")

(defun call-with-asd (text function &optional (format :utf-8))
  "Call FUNCTION with a demo.asd that holds TEXT; fail when reading it ran code."
  (setf *evaluated* nil)
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-oci-asd-~36r/" (random (expt 36 10) (make-random-state t)))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (unwind-protect
         (let ((file (merge-pathnames "demo.asd" dir)))
           (with-open-file (out file :direction :output :external-format format)
             (write-string text out))
           (funcall function file))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)
      (ok (not *evaluated*) "nothing in the .asd ran"))))

(defmacro with-asd ((file text &rest options) &body body)
  `(call-with-asd ,text (lambda (,file) ,@body) ,@options))

(defun versions (file)
  (loop for form in (asd-defsystem-forms file)
        collect (list (defsystem-form-name form) (getf (cddr form) :version))))

(deftest read-time-forms-are-nil-and-hide-nothing
  (dolist (text (list (format nil "(defsystem \"demo\" :author ~a :version \"1.2\")" *evil*)
                      (format nil "(defsystem \"demo\" :version \"1.2\" :author ~a)" *evil*)
                      (format nil "~a (defsystem \"demo\" ~a nil :version \"1.2\")" *evil* *evil*)))
    (with-asd (file text)
      (ok (equal '(("demo" "1.2")) (versions file)) text)))
  (with-asd (file (format nil "(defsystem \"demo\" :version ~a :depends-on (\"a\" ~a))" *evil* *evil*))
    (ok (equal '(:version nil :depends-on ("a" nil)) (cddr (asd-defsystem-form file "demo"))))))

(deftest every-spelling-of-a-defsystem
  (with-asd (file "(in-package :asdf-user)
(asdf:defsystem demo :version \"1\")
(asdf/defsystem:defsystem :demo/a :version \"2\")
(asdf::DEFSYSTEM #:demo/b :version \"3\")
(no-such-package:thing 1)
#| #| nested |# (defsystem \"no\") |#
(defsystem \"demo/c\" :pathname #p\"src/\" :perform (test-op (o c) (no-such-package:run)) :version \"4\")")
    (ok (equal '(("demo" "1") ("demo/a" "2") ("demo/b" "3") ("demo/c" "4")) (versions file)))))

(deftest a-label-is-shared-by-options
  ;; dbi 0.11.1
  (with-asd (file "(defsystem \"demo\" :depends-on ((:feature #1=(:or :abcl) \"a\")) :if-feature #1#)")
    (ok (equal '(:depends-on ((:feature (:or :abcl) "a")) :if-feature (:or :abcl))
               (cddr (asd-defsystem-form file "demo"))))))

(deftest reader-conditionals-as-this-lisp-reads-them
  (with-asd (file "#+(and) (defsystem \"yes\" #-(and) :version #-(and) \"0\" #+(and) :version #+(and) \"1\")
#-(and) (defsystem \"no\" :version \"2\")
#+(or) #+(or) (defsystem \"no\") (defsystem \"no\")
(defsystem \"value\" :version #+(or) \"3\" #-(or) \"4\")")
    (ok (equal '(("yes" "1") ("value" "4")) (versions file)))))

(deftest unreadable-files-are-named
  (loop for (text line) in '(("(defsystem \"demo\"
  :version \"1\"" 1)
                             ("(defsystem \"demo\")
)" 2)
                             ("(defsystem \"demo\")

#| open" 3)
                             ("(defsystem \"demo\" :x #<junk>)" 1))
        do (with-asd (file text)
             (let ((e (handler-case (asd-defsystem-forms file) (asd-read-error (e) e))))
               (ok (typep e 'asd-read-error) text)
               (ok (eql line (asd-read-error-line e)))
               (ok (search "demo.asd" (princ-to-string e)) (princ-to-string e)))
             (ok (null (asd-defsystem-form file "demo")) "the lenient lookup gives NIL")
             (multiple-value-bind (files problems) (directory-defsystem-forms (uiop:pathname-directory-pathname file))
               (ok (null files))
               (ok (= 1 (length problems)))))))

(deftest a-computed-name-is-a-problem
  (with-asd (file (format nil "(defsystem \"demo\")~%(defsystem ~a :version \"1\")" *evil*))
    (multiple-value-bind (forms problems) (asd-defsystem-forms file)
      (ok (= 1 (length forms)))
      (ok (equal '(2) (mapcar #'asd-read-error-line problems)))
      (ok (search "demo.asd" (princ-to-string (first problems)))))))

(defun octets (file)
  (with-open-file (in file :element-type '(unsigned-byte 8))
    (let ((octets (make-array (file-length in) :element-type '(unsigned-byte 8))))
      (read-sequence octets in)
      octets)))

(deftest an-edit-keeps-every-other-octet
  (let ((author (format nil "Andr~a" (code-char 233)))
        (crlf (coerce '(#\Return #\Newline) 'string)))
    (dolist (format '(:utf-8 :iso-8859-1))
      (flet ((text (version)
               (format nil "; ~a~a(defsystem \"demo\" :author #.(f \"~a\")~a  :version \"~a\")   ~a"
                       author crlf author crlf version crlf)))
        (let ((expected (with-asd (file (text "2") format) (octets file))))
          (with-asd (file (text "1") format)
            (let* ((source (read-asd-source file))
                   (system (system-entry-element (find-system-entry source "demo")))
                   (value (plist-option source system ":version" :skip 2)))
              (ok (string= "\"1\"" (element-text source value)))
              (write-asd-source source (element-start value) (element-end value) "\"2\"")
              (ok (equalp expected (octets file)) (string format)))))))))
