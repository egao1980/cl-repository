(defpackage :cl-repository-client/completion
  (:use :cl)
  (:import-from :cl-repository-client/constraint-builder #:scan-installed-systems)
  (:import-from :cl-repository-client/scaffold #:*templates*)
  (:import-from :cl-repository-client/target-lisps #:target-platforms)
  (:import-from :cli-protocol #:cli-command #:cli-option #:completion-shells #:emit-completion
                #:cli-command-name #:cli-command-options #:cli-command-subcommands
                #:cli-option-name #:option-takes-value-p #:cli-parse-error #:closest-name)
  (:export #:completion-script #:check-command-line))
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
         (client-tree (option "client-tree" :choices '("install" "accept" "error")))
         (locking (list (flag "locked") (flag "no-lock") client-tree))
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
         (command "sync" :options (list* (option "target" :choices (target-platforms))
                                         (option "export" :complete :directory) sync))
         (command "test" :options (list* (flag "coverage") (option "coverage-min")
                                         (option "coverage-html" :complete :directory)
                                         (option "coverage-lcov" :complete :file) sync))
         (command "run" :options (append run (list (flag "no-own-overlay") client-tree) registry))
         (command "bundle" :options (append (list system (option "output" :complete :directory)
                                                  (flag "compression") (flag "gui")
                                                  (option "log-file" :complete :file) (flag "no-own-overlay")
                                                  (option "target" :choices '("emscripten/wasm32"))
                                                  (option "miser" :complete :directory)
                                                  (option "strip-level" :choices '("0" "1" "2" "3" "4"))
                                                  (option "asdf" :complete :file)
                                                  (option "work" :complete :directory))
                                            locking registry))
         (command "grovel" :options (append run (list client-tree) registry))
         (command "lint" :options lint :defaults (list help (flag "quiet")))
         (command "publish" :options (append (list system overlay (option "version")
                                                   (option "tag") (flag "force"))
                                             lint registry))
         (command "add-overlay" :options (list system (option "os") (option "arch") (option "lisp")))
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
         (command "lock" :options (cons client-tree registry))
         (command "restore" :options (cons client-tree registry))
         (command "verify")
         (command "prune" :options prune)
         (command "gc" :options prune)
         (command "client-deps" :options registry)
         (command "config" :subcommands (list (command "init") (command "show"))))
        (loop for name in '("ros" "sbcl" "ccl" "ecl" "abcl")
              collect (command name :options run :defaults nil)))))))

(defun completion-script (shell &key (systems (mapcar #'car (scan-installed-systems))))
  "Return a cl-repo completion script for SHELL. SYSTEMS defaults to a local
snapshot. Pass NIL to omit names. Only literal shell words are included."
  (emit-completion (completion-tree (remove-if-not #'system-word-p systems)) shell))

(defun word-limit (command)
  "How many words that are not options COMMAND takes, NIL for any number."
  (flet ((one-of (&rest names) (member command names :test #'string-equal)))
    (cond ((one-of "run" "install" "load" "info" "client-deps") nil)
          ((one-of "update" "list" "lock" "restore" "lint" "prune" "gc") 0)
          (t 1))))

(defun usage-error (control &rest args)
  (error 'cli-parse-error :message (apply #'format nil control args)))

(defun unknown-option (command name options)
  "Signal that COMMAND takes no option NAME (no dashes), with the nearest of
OPTIONS. \"lisp ccl-bin\" and \"lisp=ccl-bin\" are one argument each: the option
and its value go in two."
  (let* ((names (mapcar #'cli-option-name options))
         (end (position-if (lambda (c) (find c " =")) name))
         (nearest (closest-name (subseq name 0 end) names)))
    (usage-error "cl-repo ~a: unknown option ~s. ~a" command (format nil "--~a" name)
                 (cond ((and end nearest
                             (option-takes-value-p
                              (find nearest options :key #'cli-option-name :test #'string=)))
                        (format nil "Did you mean --~a and its value, as two arguments?" nearest))
                       (nearest (format nil "Did you mean --~a?" nearest))
                       (t (format nil "It takes~{ --~a~}" (sort names #'string<)))))))

(defun check-command-line (command words options)
  "Signal CLI-PARSE-ERROR when COMMAND would ignore a part of its command line
(#618): an option it does not take, an option without its value, a word too
many. WORDS and OPTIONS are what the launcher parsed: the words that are not
options, and a plist with the newest option first; the value :LOCAL stands for
a bare --os, --arch, --lisp or --overlay. An unknown COMMAND is the launcher's to
report."
  (let ((node (find command (cli-command-subcommands (completion-tree nil))
                    :key #'cli-command-name :test #'string-equal))
        (limit (word-limit command)))
    (when node
      (let ((known (cli-command-options node)))
        (loop for (value key) on (reverse options) by #'cddr
              for name = (string-downcase key)
              do (unless (find name known :key #'cli-option-name :test #'string=)
                   (unknown-option command name known))
                 (when (or (null value)
                           (equal value '(nil))
                           (and (eq value :local)
                                (string/= name "overlay")
                                (string-not-equal command "add-overlay")))
                   (usage-error "cl-repo ~a: --~a needs a value" command name)))
        ;; the words of `run` are another program's
        (unless (string-equal command "run")
          (let ((dashed (find-if (lambda (word) (and (plusp (length word))
                                                     (char= #\- (char word 0))))
                                 words)))
            (when dashed
              (usage-error "cl-repo ~a: unknown option ~s" command dashed))))
        (when (and limit (> (length words) limit))
          (let* ((extra (nth limit words))
                 (nearest (closest-name extra (mapcar #'cli-option-name known))))
            (usage-error "cl-repo ~a: unexpected argument ~s, it takes ~:[no name~;one~]~@[. Did you mean --~a?~]"
                         command extra (plusp limit) nearest)))))
    (values)))
