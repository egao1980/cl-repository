(defpackage :cl-repository-client/tests/command-line-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/completion #:check-command-line)
  (:import-from :cli-protocol #:cli-parse-error #:cli-error-message))

(in-package :cl-repository-client/tests/command-line-test)

;;;; cl-repository#618: `cl-repo test --system x "--lisp ccl-bin"` ran the
;;;; suite on SBCL and exited 0. OPTIONS as the launcher parses them: the
;;;; newest first.

(defun %refused (command words options)
  "The message CHECK-COMMAND-LINE refuses with, or NIL."
  (handler-case (progn (check-command-line command words options) nil)
    (cli-parse-error (e) (cli-error-message e))))

(deftest issue-645-client-deps-takes-a-directory-and-names
  (flet ((passes-p (&rest words)
           (handler-case (progn (check-command-line "client-deps" words '(:registry "https://ghcr.io" :namespace "x/y"))
                           t)
             (error () nil))))
    (ok (passes-p "/tree" "yason" "dexador" "cl+ssl"))))

(defun %says-p (message &rest parts)
  (and message (every (lambda (part) (search part message)) parts)))

(deftest an-unknown-option-is-refused-with-the-nearest
  (ok (%says-p (%refused "test" '() (list (intern "LISP CCL-BIN" :keyword) nil :system "x"))
               "cl-repo test" "\"--lisp ccl-bin\"" "--lisp and its value, as two arguments")
      "one shell word")
  (ok (%says-p (%refused "test" '() (list (intern "SYSTEM=X" :keyword) nil))
               "\"--system=x\"" "--system and its value"))
  (ok (%says-p (%refused "test" '() '(:lips "ccl-bin")) "\"--lips\"" "--lisp?") "a typo")
  (ok (%says-p (%refused "sync" '() '(:zzzzzz "x")) "\"--zzzzzz\"" "It takes" "--locked")
      "nothing near: what the command takes")
  (ok (%says-p (%refused "test" '("-q") '()) "\"-q\"")))

(deftest an-option-of-another-command-is-refused
  (loop for (command . options) in '(("sync" :coverage t) ("run" :locked t) ("load" :lisp "ccl-bin")
                                     ("verify" :registry "r") ("install" :overlay "cuda")
                                     ("add-overlay" :native-paths "lib") ("add-overlay" :tag "1")
                                     ("lint" :system "x") ("info" :lisp "ccl-bin"))
        do (ok (%says-p (%refused command '() options)
                        (format nil "--~(~a~)" (first options)))
               command)))

(deftest the-first-unknown-option-is-named
  (ok (%says-p (%refused "test" '() '(:second "2" :firstt "1")) "--firstt")))

(deftest an-option-without-its-value-is-refused
  (ok (%says-p (%refused "test" '() '(:system nil)) "--system needs a value"))
  (ok (%says-p (%refused "bundle" '() '(:log-file nil)) "--log-file needs a value"))
  (ok (%says-p (%refused "load" '("x") '(:with (nil))) "--with needs a value"))
  (ok (%says-p (%refused "test" '() '(:lisp :local)) "--lisp needs a value"))
  (ok (null (%refused "add-overlay" '() '(:lisp :local :os :local))) "bare: this machine")
  (ok (null (%refused "publish" '() '(:overlay :local))) "bare: the overlay that matches"))

(deftest a-surplus-argument-is-refused
  (loop for (command . words) in '(("test" "a" "b") ("sync" "a" "b") ("version" "1.0" "b")
                                   ("search" "a" "b") ("config" "show" "b") ("init" "a" "b")
                                   ("lock" "b") ("restore" "b") ("prune" "b") ("gc" "b")
                                   ("list" "b") ("update" "b") ("lint" "b"))
        do (ok (%says-p (%refused command words '()) (format nil "cl-repo ~a" command) "\"b\"")
               command))
  (ok (%says-p (%refused "test" '("a" "coverage") '()) "--coverage?") "forgotten dashes"))

(deftest what-the-commands-take-passes
  (loop for (command words . options)
          in '(("test" ("a") :coverage t :coverage-min "80" :coverage-html "d" :coverage-lcov "f"
                :lisp "ecl/26.5.5" :client-tree "accept" :no-lock t :no-own-overlay t :quiet t)
               ("sync" () :locked t :overlay "cuda" :registry "r" :namespace "n" :protect ("p"))
               ("run" ("ros" "-l" "x" "-q") :system "s" :overlay "o" :client-tree "accept")
               ("bundle" ("a") :output "d" :compression t :gui t :log-file "a.log" :no-own-overlay t)
               ("grovel" ("a") :overlay "o")
               ("publish" ("a") :version "1" :tag "1" :force t :strict t :third-party t :dry-run t)
               ("add-overlay" ("cuda") :os "linux" :arch "amd64" :lisp "ecl" :system "s")
               ("version" () :bump "minor" :system "s")
               ("init" ("a") :template "app" :dir "d" :author "a" :description "d" :license "MIT")
               ("install" ("a" "b" "c") :no-deps t :lisp "ccl-bin")
               ("load" ("a" "b") :force t :with ("w") :deny ("d") :deny-from ("a:r")
                :allow-from ("a:r") :source ("a=oci") :default-source "oci" :config "c")
               ("info" ("a" "b")) ("update" () :protect ("a" "b")) ("list" () :remote t)
               ("search" ("a")) ("lock" ()) ("restore" () :registry "r" :namespace "n")
               ("verify" ("a")) ("prune" () :delete t :lock ("a" "b")) ("gc" () :delete t)
               ("lint" () :strict t :third-party t) ("completion" ("bash"))
               ("config" ("show") :config "c") ("TEST" ("a")) ("no-such-command" ("a" "b") :x 1))
        ;; newest first, as the launcher
        for parsed = (loop for (key value) on options by #'cddr append (list key value))
        do (ok (null (%refused command words parsed)) command)))
