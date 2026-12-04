(defpackage :cl-oci-client/tests/pin-test
  (:use :cl :rove)
  (:import-from :cl-oci-client/pin #:with-loaded-systems-pinned
                #:loaded-system-shadows-newer #:shadowed-newer-version)
  (:import-from :cl-oci-client/registry #:signal-registry-error)
  (:import-from :cl-oci-client/conditions
                #:auth-error #:not-found-error #:registry-error #:registry-error-body))
(in-package :cl-oci-client/tests/pin-test)

(defmacro deftest-unpinned (name &body body)
  "DEFTEST whose BODY starts with no pin: cmd-test runs the suite inside its
   own WITH-LOADED-SYSTEMS-PINNED, which a nested one would reuse."
  (let ((doc (when (stringp (first body)) (list (pop body)))))
    `(deftest ,name ,@doc
       (let ((cl-oci-client/pin::*pinned* nil)
             (cl-oci-client/pin::*checked* nil))
         ,@body))))

;;; The suite runs inside test-op, whose ASDF session caches system lookups:
;;; each lookup gets a session of its own so registry changes show, as they do
;;; between two top-level cl-repo steps.
;;; WITH-ASDF-SESSION :OVERRIDE still saw the cached lookup (ASDF 3.3.1); unbind it.
(defun %find (name)
  (let ((asdf/session:*asdf-session* nil))
    (asdf:find-system name)))

(defun %load (name)
  (let ((asdf/session:*asdf-session* nil))
    (handler-bind ((warning #'muffle-warning)) (asdf:load-system name))))

(defun %tmp-tree (tag)
  (uiop:ensure-directory-pathname
   (merge-pathnames (format nil "cl-oci-pin-~a-~36r/" tag (random (expt 36 6)))
                    (uiop:temporary-directory))))

(defun %write-system (dir version)
  (ensure-directories-exist dir)
  (with-open-file (s (merge-pathnames "pin-demo.asd" dir) :direction :output :if-exists :supersede)
    (format s "(defsystem \"pin-demo\" :version ~s :components ((:file \"pin-demo\")))~%" version))
  (with-open-file (s (merge-pathnames "pin-demo.lisp" dir) :direction :output :if-exists :supersede)
    (format s "(defpackage :pin-demo (:use :cl)) (in-package :pin-demo) (defparameter *version* ~s)~%" version)))

(deftest-unpinned loaded-systems-stay-where-they-were-loaded-from
  "The client's http-protocol 0.3.9 was recompiled from an install tree's 0.3.0
   once that tree came first in the registry."
  (let ((live (%tmp-tree "live")) (stale (%tmp-tree "stale"))
        (saved asdf:*source-registry-parameter*))
    (%write-system live "2.0.0")
    (%write-system stale "1.0.0")
    (unwind-protect
         (progn
           (asdf:initialize-source-registry `(:source-registry (:directory ,live) :ignore-inherited-configuration))
           (%load "pin-demo")
           ;; The install tree now shadows the loaded copy.
           (asdf:initialize-source-registry
            `(:source-registry (:directory ,stale) (:directory ,live) :ignore-inherited-configuration))
           (with-loaded-systems-pinned ()
             (%load "pin-demo")
             (ok (equal "2.0.0" (asdf:component-version (%find "pin-demo"))))
             (ok (equal "2.0.0" (symbol-value (find-symbol "*VERSION*" "PIN-DEMO")))))
           (testing "unpinned, the registry order decides"
             (ok (equal "1.0.0" (asdf:component-version (%find "pin-demo"))))))
      (asdf:clear-system "pin-demo")
      (when (find-package "PIN-DEMO") (delete-package "PIN-DEMO"))
      (if saved (asdf:initialize-source-registry saved) (asdf:clear-source-registry))
      (uiop:delete-directory-tree live :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree stale :validate t :if-does-not-exist :ignore))))

(deftest registry-errors-are-typed-by-status
  (flet ((signalled (status)
           (handler-case (signal-registry-error status "https://r/v2/x" (babel:string-to-octets "{\"errors\":[]}"))
             (registry-error (e) e))))
    (ok (typep (signalled 401) 'auth-error))
    (ok (typep (signalled 403) 'auth-error))
    (ok (typep (signalled 404) 'not-found-error))
    (let ((e (signalled 503)))
      (ok (and (typep e 'registry-error) (not (typep e '(or auth-error not-found-error)))))
      (ok (equal "{\"errors\":[]}" (registry-error-body e))))))

(deftest-unpinned pinning-skips-the-checkout
  "cmd-test pins what the image already runs, except the project checkout:
   its systems must load from the checkout even when already loaded."
  (let ((live (%tmp-tree "co")) (other (%tmp-tree "co-other"))
        (saved asdf:*source-registry-parameter*))
    (%write-system live "2.0.0")
    (%write-system other "1.0.0")
    (unwind-protect
         (progn
           (asdf:initialize-source-registry `(:source-registry (:directory ,live) :ignore-inherited-configuration))
           (%load "pin-demo")
           (asdf:initialize-source-registry
            `(:source-registry (:directory ,other) :ignore-inherited-configuration))
           (with-loaded-systems-pinned ()
             (ok (equal "2.0.0" (asdf:component-version (%find "pin-demo")))))
           ;; The loaded copy lives in the excepted checkout: resolve normally.
           (with-loaded-systems-pinned (:except (list live))
             (ok (equal "1.0.0" (asdf:component-version (%find "pin-demo"))))))
      (asdf:clear-system "pin-demo")
      (when (find-package "PIN-DEMO") (delete-package "PIN-DEMO"))
      (if saved (asdf:initialize-source-registry saved) (asdf:clear-source-registry))
      (uiop:delete-directory-tree live :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree other :validate t :if-does-not-exist :ignore))))

(defun %shadow-warnings (loaded-version registry-version &key (warn-shadowing t) inner)
  "Load pin-demo LOADED-VERSION, put REGISTRY-VERSION first in the registry,
   resolve it twice under the pin: the warnings signalled and the version used.
   WARN-SHADOWING is the scope's; INNER resolves inside a nested scope that
   asks for the opposite."
  (let ((live (%tmp-tree "sh-live")) (other (%tmp-tree "sh-other"))
        (saved asdf:*source-registry-parameter*)
        (seen '()))
    (%write-system live loaded-version)
    (%write-system other registry-version)
    (unwind-protect
         (progn
           (asdf:initialize-source-registry `(:source-registry (:directory ,live) :ignore-inherited-configuration))
           (%load "pin-demo")
           (asdf:initialize-source-registry
            `(:source-registry (:directory ,other) (:directory ,live) :ignore-inherited-configuration))
           (handler-bind ((loaded-system-shadows-newer
                            (lambda (w) (push w seen) (muffle-warning w))))
             (with-loaded-systems-pinned (:warn-shadowing warn-shadowing)
               (flet ((resolve ()
                        (%find "pin-demo")
                        (values (reverse seen)
                                (asdf:component-version (%find "pin-demo")))))
                 (if inner
                     (with-loaded-systems-pinned (:warn-shadowing (not warn-shadowing))
                       (resolve))
                     (resolve))))))
      (asdf:clear-system "pin-demo")
      (when (find-package "PIN-DEMO") (delete-package "PIN-DEMO"))
      (if saved (asdf:initialize-source-registry saved) (asdf:clear-source-registry))
      (uiop:delete-directory-tree live :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree other :validate t :if-does-not-exist :ignore))))

(deftest-unpinned pinned-system-warns-when-the-registry-has-newer
  "A project that locks a newer version of a system the client runs gets told
   once that the image keeps the older copy."
  (multiple-value-bind (warnings used) (%shadow-warnings "1.0.0" "2.0.0")
    (ok (equal "1.0.0" used))
    (ok (= 1 (length warnings)))
    (ok (equal "2.0.0" (shadowed-newer-version (first warnings)))))
  (testing "same or older versions in the registry are quiet"
    (ok (null (%shadow-warnings "1.0.0" "1.0.0")))
    (ok (null (%shadow-warnings "2.0.0" "1.0.0")))))

(deftest-unpinned a-scope-that-prepares-another-image-does-not-warn
  "cl-repository#169: the sync before `cl-repo ros`, `run` or `test` pins the
   client's systems, but the project then runs in a fresh image that loads
   the newer copy. That scope keeps the loaded copy and says nothing; a nested
   scope is the outer one, whatever it asks."
  (multiple-value-bind (warnings used) (%shadow-warnings "1.0.0" "2.0.0" :warn-shadowing nil)
    (ok (equal "1.0.0" used) "still pinned")
    (ok (null warnings) "no warning"))
  (ok (null (%shadow-warnings "1.0.0" "2.0.0" :warn-shadowing nil :inner t))
      "a nested scope asking for warnings stays quiet")
  (ok (= 1 (length (%shadow-warnings "1.0.0" "2.0.0" :warn-shadowing t :inner t)))
      "a nested quiet scope inside a warning one warns"))

(deftest-unpinned pinning-skips-systems-the-checkout-defines
  "A checkout of a system the client runs (http-backend-async) is tested from
   the checkout: its systems are not pinned to the client's loaded copy."
  (let ((client (%tmp-tree "cl-copy")) (checkout (%tmp-tree "co-def"))
        (saved asdf:*source-registry-parameter*))
    (%write-system client "1.0.0")
    (%write-system checkout "2.0.0")
    (unwind-protect
         (progn
           (asdf:initialize-source-registry `(:source-registry (:directory ,client) :ignore-inherited-configuration))
           (%load "pin-demo")
           (asdf:initialize-source-registry
            `(:source-registry (:directory ,checkout) (:directory ,client) :ignore-inherited-configuration))
           (with-loaded-systems-pinned (:except (list checkout))
             (ok (equal "2.0.0" (asdf:component-version (%find "pin-demo"))))))
      (asdf:clear-system "pin-demo")
      (when (find-package "PIN-DEMO") (delete-package "PIN-DEMO"))
      (if saved (asdf:initialize-source-registry saved) (asdf:clear-source-registry))
      (uiop:delete-directory-tree client :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree checkout :validate t :if-does-not-exist :ignore))))

(defun %write-file (path text)
  (ensure-directories-exist path)
  (with-open-file (s path :direction :output :if-exists :supersede)
    (write-string text s)))

(deftest-unpinned issue-208-a-secondary-the-pinned-file-lacks-is-not-found-without-a-reread
  "cl-repository#208: FIND-SYSTEM of pin-demo/extra while the image runs
   pin-demo 1.0.0, pinned, whose .asd does not define it. The pin had no
   entry for the name, so ASDF loaded the .asd the registry gave for it:
   the 2.0.0 one (which redefines pin-demo) or the pinned file again. Either
   way pin-demo was registered anew and no longer COMPONENT-LOADED-P,
   although its 1.0.0 code still ran, and a LOAD-SYSTEM after that loaded it
   a second time. Now the pinned copy answers for its secondary systems:
   one it defines is returned as registered, one it does not define is not
   found, and no .asd is read."
  (let ((live (%tmp-tree "s-live")) (newer (%tmp-tree "s-newer"))
        (saved asdf:*source-registry-parameter*)
        (flag (intern "*PIN-DEMO-208-READ*" :cl-user)))
    (%write-system live "1.0.0")
    (with-open-file (s (merge-pathnames "pin-demo.asd" live) :direction :output
                                                             :if-exists :append)
      (format s "(defsystem \"pin-demo/tests\" :depends-on (\"pin-demo\"))~%"))
    (%write-file (merge-pathnames "pin-pi/pin-pi.asd" live)
                 "(defsystem \"pin-pi\" :class :package-inferred-system :version \"1.0.0\")")
    (%write-file (merge-pathnames "pin-pi/sub.lisp" live)
                 "(defpackage :pin-pi/sub (:use :cl)) (in-package :pin-pi/sub)")
    (%write-file (merge-pathnames "pin-demo.asd" newer)
                 "(defparameter cl-user::*pin-demo-208-read* t)
(defsystem \"pin-demo\" :version \"2.0.0\")
(defsystem \"pin-demo/extra\" :depends-on (\"pin-demo\"))")
    (%write-file (merge-pathnames "pin-pi.asd" newer)
                 "(defparameter cl-user::*pin-demo-208-read* t)
(defsystem \"pin-pi\" :class :package-inferred-system :version \"2.0.0\")")
    (makunbound flag)
    (unwind-protect
        (progn
          (asdf:initialize-source-registry
           `(:source-registry (:tree ,live) :ignore-inherited-configuration))
          (%load "pin-demo")
          (%load "pin-pi")
          (flet ((check (label)
                   (with-loaded-systems-pinned ()
                     (let ((asdf/session:*asdf-session* nil))
                       (ok (null (asdf:find-system "pin-demo/extra" nil))
                           (format nil "~a: a secondary the pinned file lacks is not found" label))
                       (ok (signals (asdf:find-system "pin-demo/extra") 'asdf:missing-component)
                           (format nil "~a: with ERROR-P, MISSING-COMPONENT" label)))
                     (ok (eq (asdf:registered-system "pin-demo/tests") (%find "pin-demo/tests"))
                         (format nil "~a: a secondary the pinned file defines is the registered one"
                                 label))
                     (ok (%find "pin-pi/sub")
                         (format nil "~a: a package-inferred secondary comes from the pinned primary"
                                 label))
                     (ok (asdf:component-loaded-p "pin-demo")
                         (format nil "~a: the running pin-demo is still loaded" label))
                     (ok (asdf:component-loaded-p "pin-pi")
                         (format nil "~a: the running pin-pi is still loaded" label))
                     (ok (equal "1.0.0" (asdf:component-version (asdf:registered-system "pin-demo")))
                         (format nil "~a: pin-demo 1.0.0 stays registered" label))
                     (ok (not (boundp flag))
                         (format nil "~a: no other .asd was read" label)))))
            ;; the registry gives the newer release first
            (asdf:initialize-source-registry
             `(:source-registry (:tree ,newer) (:tree ,live) :ignore-inherited-configuration))
            (check "newer first")
            ;; the registry gives the pinned files themselves
            (asdf:initialize-source-registry
             `(:source-registry (:tree ,live) :ignore-inherited-configuration))
            (check "pinned files"))
          (testing "unpinned, the registry decides again"
            (asdf:initialize-source-registry
             `(:source-registry (:tree ,newer) (:tree ,live) :ignore-inherited-configuration))
            (ok (%find "pin-demo/extra"))))
      (makunbound flag)
      (dolist (s '("pin-demo" "pin-demo/tests" "pin-demo/extra" "pin-pi" "pin-pi/sub"))
        (asdf:clear-system s))
      (dolist (p '("PIN-DEMO" "PIN-PI/SUB"))
        (when (find-package p) (delete-package p)))
      (if saved (asdf:initialize-source-registry saved) (asdf:clear-source-registry))
      (uiop:delete-directory-tree live :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree newer :validate t :if-does-not-exist :ignore))))

(deftest defined-system-names-skip-dot-directories
  "A checkout's .qlot/ links into ~/.cache/qlot; its systems are not the checkout's."
  (let* ((checkout (%tmp-tree "co-dot"))
         (elsewhere (%tmp-tree "qlot-cache")))
    (unwind-protect
         (progn
           (%write-system checkout "1.0.0")
           (ensure-directories-exist (merge-pathnames "sub/" checkout))
           (with-open-file (s (merge-pathnames "sub/pin-sub.asd" checkout) :direction :output)
             (write-string "(defsystem \"pin-sub\")" s))
           (ensure-directories-exist elsewhere)
           (with-open-file (s (merge-pathnames "foreign.asd" elsewhere) :direction :output)
             (write-string "(defsystem \"foreign\")" s))
           (ensure-directories-exist (merge-pathnames ".qlot/" checkout))
           (with-open-file (s (merge-pathnames ".qlot/hidden.asd" checkout) :direction :output)
             (write-string "(defsystem \"hidden\")" s))
           #+unix (uiop:run-program (list "ln" "-s" (namestring elsewhere)
                                          (namestring (merge-pathnames ".qlot/link" checkout))))
           (let ((names (cl-oci-client/pin::defined-system-names (list checkout))))
             (ok (gethash "pin-demo" names))
             (ok (gethash "pin-sub" names) "subdirectories count")
             (ng (gethash "hidden" names) "not inside a dot-directory")
             (ng (gethash "foreign" names) "not through a symlink in one")))
      (uiop:delete-directory-tree checkout :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree elsewhere :validate t :if-does-not-exist :ignore))))

(defun %write-read-time-asd (dir version)
  "pin-demo VERSION whose .asd has #. forms before the DEFSYSTEM and before and
   after its :VERSION, like event-backend-libuv 0.2.4. Each one, if it ran,
   would set CL-USER::*PIN-232-EVALUATED*."
  (ensure-directories-exist dir)
  (with-open-file (s (merge-pathnames "pin-demo.asd" dir) :direction :output :if-exists :supersede)
    (format s "#.(progn (setf (symbol-value (intern \"*PIN-232-EVALUATED*\" :cl-user)) t) nil)~%~
               (defsystem \"pin-demo\"~%  ~
                 :author #.(progn (setf (symbol-value (intern \"*PIN-232-EVALUATED*\" :cl-user)) t) \"x\")~%  ~
                 :version ~s~%  ~
                 :components #.(progn (setf (symbol-value (intern \"*PIN-232-EVALUATED*\" :cl-user)) t)~%                       ~
                                      '((:file \"pin-demo\"))))~%"
            version)))

(deftest issue-232-literal-version-reads-past-read-time-forms
  "cl-repository#232: a #. form in the .asd (before the DEFSYSTEM, or before
   or after :VERSION) reads as NIL; the reader goes on and finds :VERSION, and
   no #. form is evaluated."
  (let ((dir (%tmp-tree "rt-232"))
        (flag (find-symbol "*PIN-232-EVALUATED*" :cl-user)))
    (when flag (makunbound flag))
    (unwind-protect
         (progn
           (%write-read-time-asd dir "2.0.0")
           (ok (equal "2.0.0" (cl-oci-client/pin::asd-literal-version
                               (merge-pathnames "pin-demo.asd" dir) "pin-demo")))
           (let ((flag (find-symbol "*PIN-232-EVALUATED*" :cl-user)))
             (ng (and flag (boundp flag)) "no #. form ran")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest-unpinned issue-232-registry-copy-with-read-time-forms-still-warns
  "The shadowing warning is given when the registry's newer .asd has #. forms."
  (let ((live (%tmp-tree "rt-live")) (other (%tmp-tree "rt-other"))
        (saved asdf:*source-registry-parameter*)
        (seen '()))
    (%write-system live "1.0.0")
    (%write-read-time-asd other "2.0.0")
    (unwind-protect
         (progn
           (asdf:initialize-source-registry `(:source-registry (:directory ,live) :ignore-inherited-configuration))
           (%load "pin-demo")
           (asdf:initialize-source-registry
            `(:source-registry (:directory ,other) (:directory ,live) :ignore-inherited-configuration))
           (handler-bind ((loaded-system-shadows-newer
                            (lambda (w) (push w seen) (muffle-warning w))))
             (with-loaded-systems-pinned ()
               (ok (equal "1.0.0" (asdf:component-version (%find "pin-demo"))) "still pinned")))
           (ok (= 1 (length seen)))
           (ok (equal "2.0.0" (and seen (shadowed-newer-version (first seen))))))
      (asdf:clear-system "pin-demo")
      (when (find-package "PIN-DEMO") (delete-package "PIN-DEMO"))
      (if saved (asdf:initialize-source-registry saved) (asdf:clear-source-registry))
      (uiop:delete-directory-tree live :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree other :validate t :if-does-not-exist :ignore))))
