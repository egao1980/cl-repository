(defpackage :cl-repository-client/completion
  (:use :cl)
  (:import-from :cl-repository-client/constraint-builder #:scan-installed-systems)
  (:import-from :cl-repository-client/scaffold #:*templates*)
  (:import-from :cli-protocol #:cli-command #:cli-option #:completion-shells #:emit-completion)
  (:export #:completion-script))
(in-package :cl-repository-client/completion)

(defun system-word-p (name)
  ;; Bash compgen -W and fish complete -a expand their word lists again.
  ;; Keep only literal words, never interpolate an arbitrary directory name.
  (and (stringp name) (plusp (length name))
       (char/= #\- (char name 0))
       (every (lambda (c)
                (or (char<= #\a c #\z) (char<= #\A c #\Z)
                    (char<= #\0 c #\9) (find c "._+-/")))
              name)))

(defun option (name &rest hints)
  (apply #'make-instance 'cli-option :name name :long name hints))

(defun flag (name)
  (option name :kind :flag))

(defun completion-tree (systems)
  "Mirror the launcher's usage and dispatch. Each node needs its own options."
  (let* ((help (make-instance 'cli-option :name "help" :short #\h :kind :flag))
         (common (list help (flag "quiet") (flag "dry-run")
                       (option "config" :complete :file)))
         (registry (list (option "registry") (option "namespace")
                         (option "protect" :kind :list)))
         (system (option "system"))
         (overlay (option "overlay"))
         (run (list system overlay))
         (locking (list (flag "locked") (flag "no-lock")
                        (option "client-tree" :choices '("install" "accept" "error"))))
         (sync (append run (list (option "lisp") (flag "no-own-overlay")) locking registry))
         (lint (list (flag "strict") (flag "third-party")))
         (prune (list (flag "delete") (option "lock" :kind :list :complete :file))))
    (flet ((command (name &key options arguments subcommands (defaults common))
             (make-instance 'cli-command :name name :options (append options defaults)
                            :arguments arguments :subcommands subcommands)))
      (command
       "cl-repo" :defaults nil
       :options (list help (option "version" :kind :flag :short #\V))
       :subcommands
       (append
        (list
         (command "completion" :defaults (list help)
                  :arguments (mapcar #'string-downcase (completion-shells)))
         (command "init" :options (list (option "template" :choices (mapcar #'car *templates*))
                                        (option "dir" :complete :directory)
                                        (option "author") (option "description") (option "license")))
         (command "sync" :options sync)
         (command "test" :options (list* (flag "coverage") (option "coverage-min")
                                         (option "coverage-html" :complete :directory)
                                         (option "coverage-lcov" :complete :file) sync))
         (command "run" :options (append run (list (flag "no-own-overlay")) registry))
         (command "bundle" :options (append (list system (option "output" :complete :directory)
                                                  (flag "compression") (flag "no-own-overlay"))
                                            locking registry))
         (command "grovel" :options (append run registry))
         (command "lint" :options lint :defaults (list help))
         (command "publish" :options (append (list system overlay (option "version")
                                                   (option "tag") (flag "force"))
                                             lint registry))
         (command "add-overlay" :options (list system (option "os") (option "arch")
                                               (option "os-version") (option "lisp")
                                               (option "native-paths") (option "tag")))
         (command "version" :options (list system (option "bump" :choices
                                                         '("major" "minor" "patch" "revision"))))
         (command "install" :arguments systems
                  :options (list* (flag "no-deps") (option "lisp") registry))
         (command "load" :arguments systems
                  :options (append (list (flag "force")
                                         (option "default-source" :choices '("oci" "ql" "any")))
                                   (loop for name in '("with" "deny" "deny-from" "allow-from" "source")
                                         collect (option name :kind :list))
                                   registry))
         (command "update" :options registry)
         (command "list" :options (cons (flag "remote") registry))
         (command "search" :options registry)
         (command "info" :arguments systems :options registry)
         (command "lock" :options registry)
         (command "restore" :options registry)
         (command "verify")
         (command "prune" :options prune)
         (command "gc" :options prune)
         (command "config" :subcommands (list (command "init") (command "show"))))
        (loop for name in '("ros" "sbcl" "ccl" "ecl" "abcl")
              collect (command name :options run :defaults nil)))))))

(defun completion-script (shell &key (systems (mapcar #'car (scan-installed-systems))))
  "Return a cl-repo completion script for SHELL. SYSTEMS defaults to a local
snapshot. Pass NIL to omit names. Only literal shell words are included."
  (emit-completion (completion-tree (remove-if-not #'system-word-p systems)) shell))
