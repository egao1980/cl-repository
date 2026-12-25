(defpackage :cl-repository-client/tests/scaffold-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory)
  (:import-from :cl-repository-client/scaffold
                #:cmd-init #:scaffold-files #:init-error #:project-name-error
                #:project-file-exists #:project-file-exists-paths
                #:*templates*))
(in-package :cl-repository-client/tests/scaffold-test)

(defmacro with-temp-dir ((dir) &body body)
  `(with-fixture (,dir scratch-directory) ,@body))

(defun file-text (path)
  (uiop:read-file-string path))

(defun read-all-forms (path)
  "Every form in PATH, read with *READ-EVAL* off in a scratch package."
  (let ((*package* (make-package (format nil "SCAFFOLD-READ-~a" (random 100000000)) :use '(:cl)))
        (*read-eval* nil))
    (unwind-protect
         (with-open-file (s path)
           (loop with eof = (gensym)
                 for form = (read s nil eof)
                 until (eq form eof)
                 collect form))
      (delete-package *package*))))

(defun defsystem-names (asd)
  (loop for form in (read-all-forms asd)
        when (and (consp form) (string-equal (symbol-name (first form)) "DEFSYSTEM"))
          collect (second form)))

(defun defsystem-plist (asd name)
  (loop for form in (read-all-forms asd)
        when (and (consp form) (string-equal (symbol-name (first form)) "DEFSYSTEM")
                  (equal (second form) name))
          return (cddr form)))

(defun plist-get (plist key)
  (loop for (k v) on plist by #'cddr
        when (and (symbolp k) (string-equal (symbol-name k) (symbol-name key)))
          return v))

(deftest templates-listed
  (ok (equal '("library" "protocol" "app") (mapcar #'car *templates*))))

(deftest library-files
  (let ((paths (mapcar #'car (scaffold-files "demo-lib" :author "Ada" :year 2026))))
    (dolist (want '("demo-lib.asd" "src/package.lisp" "src/demo-lib.lisp"
                    "tests/package.lisp" "tests/main.lisp" "README.md" "LICENSE"
                    ".gitignore" ".gitattributes"
                    ".github/workflows/test.yml" ".github/workflows/publish-checkout.yml"))
      (ok (member want paths :test #'string=) want))))

(deftest placeholders-filled
  (dolist (template (mapcar #'car *templates*))
    (testing template
      (loop for (path . text) in (scaffold-files "demo" :template template
                                                        :author "Ada Lovelace" :year 2026)
            do (dolist (key '("name" "stem" "STEM" "description" "author" "license" "year"))
                 (ok (not (search (format nil "{{~a}}" key) text))
                     (format nil "~a: {{~a}} filled" path key)))
               (ok (not (search "__name__" path)) path)
               (ok (not (search ".tmpl" path)) path)))))

(deftest init-library-writes-project
  (with-temp-dir (dir)
    (let* ((target (merge-pathnames "demo-lib/" dir))
           (written (cmd-init "demo-lib" :directory target :author "Ada Lovelace"
                                         :year 2026 :stream (make-broadcast-stream))))
      (ok (= (length written) (length (scaffold-files "demo-lib" :author "x"))))
      (let ((asd (merge-pathnames "demo-lib.asd" target)))
        (ok (probe-file asd))
        (ok (equal '("demo-lib" "demo-lib/tests") (defsystem-names asd)))
        (let ((main (defsystem-plist asd "demo-lib"))
              (tests (defsystem-plist asd "demo-lib/tests")))
          (ok (equal "0.1.0" (plist-get main :version)))
          (ok (equal "Ada Lovelace" (plist-get main :author)))
          (ok (equal "MIT" (plist-get main :license)))
          (testing "source-only first-party shape: no :sources, no :properties"
            (ok (null (plist-get main :sources)))
            (ok (null (plist-get main :properties))))
          (ok (member "rove" (plist-get tests :depends-on) :test #'equal))
          (ok (plist-get main :in-order-to))))
      (testing "every .lisp file reads"
        (dolist (file (directory (merge-pathnames "**/*.lisp" target)))
          (ok (read-all-forms file) (namestring file))))
      (testing "canned workflows"
        (let ((test (file-text (merge-pathnames ".github/workflows/test.yml" target)))
              (publish (file-text (merge-pathnames ".github/workflows/publish-checkout.yml" target))))
          (ok (search "egao1980/cl-repository/.github/workflows/test-system.yml@main" test))
          (ok (search "egao1980/cl-repository/.github/workflows/publish-source.yml@main" publish))))
      (testing "local artifacts ignored, LF line endings"
        (let ((ignore (file-text (merge-pathnames ".gitignore" target))))
          (ok (search "cl-repo.lock" ignore))
          (ok (search ".cl-repository/" ignore))
          (ok (search ".cl-repo-own-overlay.sexp" ignore) "the own-overlay marker (#562)"))
        (ok (search "*.lisp text eol=lf" (file-text (merge-pathnames ".gitattributes" target)))))
      (ok (search "Ada Lovelace" (file-text (merge-pathnames "LICENSE" target)))))))

(deftest init-protocol-and-app
  (with-temp-dir (dir)
    (let ((target (merge-pathnames "kv-protocol/" dir)))
      (cmd-init "kv-protocol" :template "protocol" :directory target :author "Ada"
                              :stream (make-broadcast-stream))
      (let ((asd (merge-pathnames "kv-protocol.asd" target)))
        (ok (equal '("kv-protocol" "kv-protocol/tests") (defsystem-names asd))))
      (dolist (file '("src/package.lisp" "src/conditions.lisp" "src/protocol.lisp"
                      "src/memory.lisp" "tests/main.lisp"))
        (ok (probe-file (merge-pathnames file target)) file))
      (testing "the stem names the conditions"
        (ok (search "kv-error" (file-text (merge-pathnames "src/conditions.lisp" target))))))
    (let ((target (merge-pathnames "hello/" dir)))
      (cmd-init "hello" :template "app" :directory target :author "Ada"
                        :stream (make-broadcast-stream))
      (let* ((asd (merge-pathnames "hello.asd" target))
             (main (defsystem-plist asd "hello")))
        (ok (member "cli-protocol" (plist-get main :depends-on) :test #'equal))
        (ok (equal "hello:main" (plist-get main :entry-point)))
        (ok (equal "program-op" (plist-get main :build-operation))))
      (testing "the app's .lisp files read"
        (let ((dummy (unless (find-package "CLI-PROTOCOL")
                       (let ((p (make-package "CLI-PROTOCOL" :use nil)))
                         (export (intern "MAIN" p) p)
                         p))))
          (unwind-protect
               (dolist (file (directory (merge-pathnames "**/*.lisp" target)))
                 (ok (read-all-forms file) (namestring file)))
            (when dummy (delete-package dummy))))))))

(deftest init-in-place-keeps-existing-files
  (with-temp-dir (dir)
    (let ((target (merge-pathnames "fresh-clone/" dir)))
      (ensure-directories-exist target)
      (with-open-file (s (merge-pathnames "README.md" target) :direction :output)
        (write-string "# mine" s))
      (let ((written (cmd-init nil :directory target :author "Ada"
                                   :stream (make-broadcast-stream))))
        (testing "the name comes from the directory"
          (ok (probe-file (merge-pathnames "fresh-clone.asd" target))))
        (ok (not (member "README.md" written :test #'string=)))
        (ok (equal "# mine" (file-text (merge-pathnames "README.md" target))))))))

(deftest init-refuses-to-overwrite
  (with-temp-dir (dir)
    (let ((target (merge-pathnames "demo/" dir)))
      (cmd-init "demo" :directory target :author "Ada" :stream (make-broadcast-stream))
      (let ((before (file-text (merge-pathnames "src/demo.lisp" target))))
        (with-open-file (s (merge-pathnames "src/demo.lisp" target)
                           :direction :output :if-exists :supersede)
          (write-string ";; edited" s))
        (ok (signals (cmd-init "demo" :directory target :author "Ada"
                                      :stream (make-broadcast-stream))
                     'project-file-exists))
        (handler-case (cmd-init "demo" :directory target :stream (make-broadcast-stream))
          (project-file-exists (e)
            (ok (member "demo.asd" (project-file-exists-paths e) :test #'string=))))
        (ok (equal ";; edited" (file-text (merge-pathnames "src/demo.lisp" target))))
        (ok (stringp before))))))

(deftest init-bad-input
  (with-temp-dir (dir)
    (dolist (bad '("Demo" "has space" "a/b" "" "-lead" "../up"))
      (ok (signals (cmd-init bad :directory (merge-pathnames "x/" dir)
                                 :stream (make-broadcast-stream))
                   'project-name-error)
          bad))
    (ok (signals (cmd-init "demo" :template "nope" :directory (merge-pathnames "y/" dir)
                                  :stream (make-broadcast-stream))
                 'init-error))
    (ok (typep (make-condition 'project-name-error :name "X") 'init-error))))

(deftest completion-scripts-for-supported-shells
  (multiple-value-bind (emit status) (find-symbol "COMPLETION-SCRIPT" :cl-repo)
    (ok (and (eq status :external) (fboundp emit)) "public completion script generator")
    (when (and (eq status :external) (fboundp emit))
      (loop for (shell marker) in '((:bash "complete -F")
                                    (:zsh "#compdef cl-repo")
                                    (:fish "complete -c")
                                    (:powershell "Register-ArgumentCompleter"))
            for script = (funcall emit shell :systems '("fixture-widget" "fixture-clock"))
            do (ok (search marker script) (symbol-name shell))
               (ok (every (lambda (token) (search token script))
                          '("cl-repo" "cli-protocol" "install" "info" "load" "lint"
                            "publish" "completion" "version" "prune" "--bump"
                            "major" "minor" "patch" "revision" "--lock"
                            "fixture-widget" "fixture-clock"))
                   (symbol-name shell)))
      (ok (signals (funcall emit :unsupported :systems nil) 'error)))))
