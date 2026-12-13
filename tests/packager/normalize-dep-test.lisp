(defpackage :cl-repository-packager/tests/normalize-dep-test
  (:use :cl :rove)
  (:import-from :cl-repository-packager/asdf-plugin #:normalize-dep))
(in-package :cl-repository-packager/tests/normalize-dep-test)

(deftest test-normalize-string
  (ok (string= (normalize-dep "alexandria") "alexandria")))

(deftest test-normalize-string-uppercase
  (ok (string= (normalize-dep "ALEXANDRIA") "alexandria")))

(deftest test-normalize-symbol
  (ok (string= (normalize-dep :cffi) "cffi")))

(deftest test-normalize-versioned
  (let ((result (normalize-dep '(:version "babel" "0.5"))))
    (ok (consp result))
    (ok (string= (car result) "babel"))
    (ok (string= (cdr result) "0.5"))))

(deftest test-normalize-versioned-symbol
  (let ((result (normalize-dep '(:version :babel "0.5"))))
    (ok (consp result))
    (ok (string= (car result) "babel"))
    (ok (string= (cdr result) "0.5"))))

(deftest test-normalize-feature-simple
  "#406: the feature expression stays with the dependency."
  (ok (equal (normalize-dep '(:feature :win32 "WinHTTP")) '(:feature :win32 "winhttp"))))

(deftest test-normalize-feature-or-expression
  (ok (equal (normalize-dep '(:feature (:or :win32 :windows :mswindows) "winhttp"))
             '(:feature (:or :win32 :windows :mswindows) "winhttp"))))

(deftest test-normalize-feature-versioned
  (ok (equal (normalize-dep '(:feature (:not :sbcl) (:version "bordeaux-threads" "0.9")))
             '(:feature (:not :sbcl) ("bordeaux-threads" . "0.9")))))

(deftest test-normalize-feature-require-dropped
  (ok (null (normalize-dep '(:feature :sbcl (:require :sb-posix))))))

(deftest test-normalize-require-dropped
  (ok (null (normalize-dep '(:require :sb-posix)))))
