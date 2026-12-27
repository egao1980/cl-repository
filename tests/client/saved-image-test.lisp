(defpackage :cl-repository-client/tests/saved-image-test
  (:use :cl :rove))

(in-package :cl-repository-client/tests/saved-image-test)

;;;; cl-repository#535: roswell/cl-repo starts a saved image of the client.
;;;; Contract: saved-image-brief.md. The launcher cases run a copy of
;;;; roswell/cl-repo in a temporary client directory with a fake `ros` first
;;;; on PATH and a fake Roswell config (ROSWELL_HOME). The fake ros, given
;;;; CL_REPO_SAVE_IMAGE, writes a fake image there; the fake image logs its
;;;; arguments. Log lines: "ros|<CL_REPO_SAVE_IMAGE or ->|<args>" and
;;;; "image|<args>".

(defun %lines (&rest lines)
  (format nil "~{~a~%~}" lines))

(defun %write-executable (path text)
  (ensure-directories-exist path)
  (with-open-file (o path :direction :output :if-exists :supersede)
    (write-string text o))
  (uiop:run-program (list "chmod" "+x" (uiop:native-namestring path))))

(defun %fake-image-text (log broken)
  (%lines "#!/bin/sh"
          (format nil "printf 'image|%s\\n' \"$*\" >> '~a'" log)
          (format nil "if [ -f '~a' ]; then echo 'fake image: broken' >&2; exit 1; fi" broken)
          "case \"$*\" in *' test'*|*' test '*) case \"$FAKE_MODE\" in"
          "  done) printf started > \"$CL_REPO_TEST_MARKER\"; printf done > \"$CL_REPO_TEST_MARKER\" ;;"
          "  started) printf started > \"$CL_REPO_TEST_MARKER\" ;;"
          "  fail) exit 3 ;;"
          "esac ;; esac"
          "echo \"fake-image $*\""
          "exit 0"))

(defun %fake-ros-text (log broken image-text)
  (%lines "#!/bin/sh"
          (format nil "printf 'ros|%s|%s\\n' \"${CL_REPO_SAVE_IMAGE:--}\" \"$*\" >> '~a'" log)
          "echo 'BUILD NOISE on stdout'"
          "if [ -n \"${CL_REPO_SAVE_IMAGE:-}\" ]; then"
          "  [ \"$FAKE_BUILD\" = fail ] && { echo 'fake build failed' >&2; exit 2; }"
          "  cat > \"$CL_REPO_SAVE_IMAGE\" <<'IMAGE'"
          (string-right-trim '(#\Newline) image-text)
          "IMAGE"
          "  chmod +x \"$CL_REPO_SAVE_IMAGE\""
          (format nil "  rm -f '~a'" broken)
          "  exit 0"
          "fi"
          "case \"$FAKE_MODE\" in"
          "  done) printf started > \"$CL_REPO_TEST_MARKER\"; printf done > \"$CL_REPO_TEST_MARKER\" ;;"
          "  started) printf started > \"$CL_REPO_TEST_MARKER\" ;;"
          "  fail) exit 3 ;;"
          "esac"
          "exit 0"))

(defstruct (%env (:constructor %make-env))
  root client bin roswell images log broken)

(defun %physical (dir)
  "DIR's native namestring with symlinks resolved, no trailing slash."
  (string-right-trim "/" (uiop:native-namestring (truename dir))))

(defun %new-env (&key (lisp "sbcl-bin") (version "2.6.11"))
  (let* ((root (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "cl-repo-image-~D/" (random 1000000000 (make-random-state t)))
                                 (uiop:temporary-directory))))
         (env (%make-env :root root
                         :client (merge-pathnames "client/" root)
                         :bin (merge-pathnames "bin/" root)
                         :roswell (merge-pathnames "roswell-home/" root)
                         :images (merge-pathnames "images/" root)
                         :log (uiop:native-namestring (merge-pathnames "calls.log" root))
                         :broken (uiop:native-namestring (merge-pathnames "broken" root)))))
    (ensure-directories-exist (%env-images env))
    ;; The launcher under test, copied into a client directory of its own.
    (let ((launcher (merge-pathnames "roswell/cl-repo" (%env-client env))))
      (ensure-directories-exist launcher)
      (uiop:copy-file (asdf:system-relative-pathname "cl-repository-client" "roswell/cl-repo") launcher)
      (with-open-file (o (merge-pathnames "roswell/cl-repo.ros" (%env-client env))
                         :direction :output :if-exists :supersede)
        (write-line ";; not read by the fake ros" o)))
    (let ((config (merge-pathnames "config" (%env-roswell env))))
      (ensure-directories-exist config)
      (with-open-file (o config :direction :output :if-exists :supersede)
        (format o "default.lisp~c0~c~a~%~a.version~c0~c~a~%"
                #\Tab #\Tab lisp lisp #\Tab #\Tab version)))
    (with-open-file (o (%env-log env) :direction :output :if-exists :supersede))
    (%write-executable (merge-pathnames "ros" (%env-bin env))
                       (%fake-ros-text (%env-log env) (%env-broken env)
                                       (%fake-image-text (%env-log env) (%env-broken env))))
    env))

(defun %drop-env (env)
  (uiop:delete-directory-tree (%env-root env) :validate t :if-does-not-exist :ignore))

(defmacro %with-env ((var &rest args) &body body)
  `(let ((,var (%new-env ,@args)))
     (unwind-protect (progn ,@body) (%drop-env ,var))))

(defun %image-path (env &key (client (%env-client env)) (key "sbcl-bin-2.6.11"))
  "<images>/<client physical path without leading /> /<key>/cl-repo."
  (concatenate 'string (%physical (%env-images env)) "/"
               (string-left-trim "/" (%physical client)) "/" key "/cl-repo"))

(defun %calls (env)
  (uiop:read-file-lines (%env-log env)))

(defun %clear-calls (env)
  (with-open-file (o (%env-log env) :direction :output :if-exists :supersede)))

(defun %ros-calls (env &optional mode)
  "Log lines of fake ros runs. MODE :build: with CL_REPO_SAVE_IMAGE; :script: without."
  (remove-if-not (lambda (line)
                   (and (uiop:string-prefix-p "ros|" line)
                        (case mode
                          (:build (not (uiop:string-prefix-p "ros|-|" line)))
                          (:script (uiop:string-prefix-p "ros|-|" line))
                          (t t))))
                 (%calls env)))

(defun %image-calls (env)
  (mapcar (lambda (line) (subseq line (length "image|")))
          (remove-if-not (lambda (line) (uiop:string-prefix-p "image|" line)) (%calls env))))

(defun %run (env args &key extra-env)
  "Run the copied launcher with ARGS. Returns exit code, stdout, stderr."
  (multiple-value-bind (out err code)
      (uiop:run-program
       (append (list "env" "-u" "CL_REPO_TEST_MARKER" "-u" "CL_REPOSITORY_CLIENT_DIR"
                     "-u" "CL_REPO_IMAGE" "-u" "CL_REPO_DYNAMIC_SPACE_MB"
                     "-u" "CL_REPO_HOST_LISP" "-u" "CL_REPO_TEST_IN_PROCESS"
                     (format nil "XDG_CONFIG_HOME=~aconfig" (uiop:native-namestring (%env-root env)))
                     (format nil "PATH=~a:~a" (%physical (%env-bin env)) (uiop:getenv "PATH"))
                     (format nil "ROSWELL_HOME=~a" (%physical (%env-roswell env)))
                     (format nil "CL_REPO_IMAGE_DIR=~a" (%physical (%env-images env))))
               extra-env
               (list "sh" (uiop:native-namestring (merge-pathnames "roswell/cl-repo" (%env-client env))))
               args)
       :ignore-error-status t :input nil :output :string :error-output :string)
    (values code out err)))

(defmacro %posix-only (&body body)
  `(progn #-(or windows win32 mswindows) (progn ,@body)
          #+(or windows win32 mswindows) (skip "the launcher test needs /bin/sh")))

(deftest first-run-builds-the-image-then-runs-it
  "No image yet: one build through ros with CL_REPO_SAVE_IMAGE, the image at
   <images>/<client>/<lisp-key>/cl-repo, a stamp, then the command runs in
   the image with the heap and --end-runtime-options. Build output never
   reaches stdout."
  (%posix-only
    (%with-env (env)
      (multiple-value-bind (code out err) (%run env '("--version"))
        (let ((image (%image-path env)))
          (ok (eql code 0) err)
          (ok (= 1 (length (%ros-calls env :build))) "one build")
          (ok (null (%ros-calls env :script)) "no script run")
          (ok (search "cl-repo.ros" (first (%ros-calls env :build))) "the build runs cl-repo.ros")
          (ok (search (uiop:native-namestring (uiop:pathname-directory-pathname image))
                      (first (%ros-calls env :build)))
              "built into a temporary file beside the image")
          (ok (probe-file image) image)
          (ok (probe-file (concatenate 'string image ".stamp")) "stamp written")
          (ok (search "building the saved image" err) err)
          (ok (not (search "BUILD NOISE" out)) "build output is not on stdout")
          (ok (equal "--dynamic-space-size 4096 --end-runtime-options --version"
                     (car (last (%image-calls env))))
              (format nil "~s" (%image-calls env)))
          (ok (search "fake-image" out) out))))))

(deftest a-current-image-starts-without-ros
  "Image and stamp in place: ros never runs; the image runs once."
  (%posix-only
    (%with-env (env)
      (%run env '("--version"))
      (%clear-calls env)
      (multiple-value-bind (code out err) (%run env '("sync" "--locked"))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (null (%ros-calls env)) (format nil "~s" (%calls env)))
        (ok (equal '("--dynamic-space-size 4096 --end-runtime-options sync --locked")
                   (%image-calls env))
            (format nil "~s" (%image-calls env)))))))

(deftest the-heap-option-follows-cl-repo-dynamic-space-mb
  "CL_REPO_DYNAMIC_SPACE_MB: a size is passed; 0 or empty passes none."
  (%posix-only
    (%with-env (env)
      (%run env '("--version"))
      (%clear-calls env)
      (%run env '("list") :extra-env '("CL_REPO_DYNAMIC_SPACE_MB=2048"))
      (%run env '("list") :extra-env '("CL_REPO_DYNAMIC_SPACE_MB=0"))
      (%run env '("list") :extra-env '("CL_REPO_DYNAMIC_SPACE_MB="))
      (ok (equal '("--dynamic-space-size 2048 --end-runtime-options list"
                   "--end-runtime-options list"
                   "--end-runtime-options list")
                 (%image-calls env))
          (format nil "~s" (%image-calls env))))))

(deftest issue-566-heap-0-keeps-the-build-heap
  "CL_REPO_DYNAMIC_SPACE_MB=0 in image mode: the build gets no heap from
   the launcher, and the image runs without --dynamic-space-size, so it
   keeps the size it was built with (saved runtime options)."
  (%posix-only
    (%with-env (env)
      (multiple-value-bind (code out err)
          (%run env '("--version") :extra-env '("CL_REPO_DYNAMIC_SPACE_MB=0"))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (and (%ros-calls env :build)
                 (not (search "dynamic-space-size" (first (%ros-calls env :build)))))
            (format nil "the build has no heap option: ~s" (%ros-calls env :build)))
        (ok (equal "--end-runtime-options --version" (car (last (%image-calls env))))
            (format nil "~s" (%image-calls env)))))))

(deftest issue-566-a-runtime-option-before-any-double-dash-runs-the-script
  "SBCL's runtime takes --dynamic-space-size and its kind from anywhere in
   argv before a literal --, past --end-runtime-options: such a command line
   runs the script, so the option stays the command's."
  (%posix-only
    (%with-env (env)
      (%run env '("--version"))
      (dolist (word '("--dynamic-space-size" "--control-stack-size" "--tls-limit"
                      "--merge-core-pages" "--no-merge-core-pages"))
        (%clear-calls env)
        (multiple-value-bind (code out err) (%run env (list "sbcl" word "1"))
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (= 1 (length (%ros-calls env :script))) (format nil "~a: the script" word))
          (ok (null (%image-calls env)) (format nil "~a: not the image" word))))
      (%clear-calls env)
      (%run env '("run" "--" "--dynamic-space-size" "1"))
      (ok (null (%ros-calls env :script)) "after --: the image"))))

(deftest a-stale-stamp-probes-and-keeps-a-working-image
  "Stamp gone, image starts: probed with --version, not rebuilt, stamp back."
  (%posix-only
    (%with-env (env)
      (%run env '("--version"))
      (let ((stamp (concatenate 'string (%image-path env) ".stamp")))
        (delete-file stamp)
        (%clear-calls env)
        (multiple-value-bind (code out err) (%run env '("list"))
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (null (%ros-calls env)) "no rebuild")
          (ok (equal '("--end-runtime-options --version"
                       "--dynamic-space-size 4096 --end-runtime-options list")
                     (%image-calls env))
              (format nil "~s" (%image-calls env)))
          (ok (probe-file stamp) "stamp written again"))))))

(deftest an-image-that-does-not-start-is-rebuilt-once
  "Stamp gone and the probe fails: one rebuild, then the command runs."
  (%posix-only
    (%with-env (env)
      (%run env '("--version"))
      (delete-file (concatenate 'string (%image-path env) ".stamp"))
      (with-open-file (o (%env-broken env) :direction :output :if-exists :supersede))
      (%clear-calls env)
      (multiple-value-bind (code out err) (%run env '("list"))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (= 1 (length (%ros-calls env :build))) (format nil "~s" (%calls env)))
        (ok (null (%ros-calls env :script)))
        (ok (equal "--dynamic-space-size 4096 --end-runtime-options list"
                   (car (last (%image-calls env))))
            (format nil "~s" (%image-calls env)))))))

(deftest a-failed-build-falls-back-to-the-script
  "The build fails: a warning, this run loads the client as before, and a
   later run with the same key does not try to build again."
  (%posix-only
    (%with-env (env)
      (multiple-value-bind (code out err) (%run env '("--version") :extra-env '("FAKE_BUILD=fail"))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (search "the saved image could not be built" err) err)
        (ok (= 1 (length (%ros-calls env :build))))
        (ok (= 1 (length (%ros-calls env :script))))
        (ok (search "cl-repo.ros --version" (first (%ros-calls env :script)))
            (format nil "~s" (%ros-calls env :script)))
        (ok (probe-file (concatenate 'string (%image-path env) ".failed")) "failure recorded")
        (ok (null (%image-calls env))))
      (%clear-calls env)
      (multiple-value-bind (code out err) (%run env '("list") :extra-env '("FAKE_BUILD=fail"))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (null (%ros-calls env :build)) "no second attempt with the same key")
        (ok (= 1 (length (%ros-calls env :script))))))))

(deftest cl-repo-image-0-runs-the-script
  "CL_REPO_IMAGE=0: the script as before, no build, no image."
  (%posix-only
    (%with-env (env)
      (multiple-value-bind (code out err) (%run env '("--version") :extra-env '("CL_REPO_IMAGE=0"))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (null (%ros-calls env :build)))
        (ok (= 1 (length (%ros-calls env :script))))
        (ok (search "cl-repo.ros --version" (first (%ros-calls env :script))))
        (ok (not (probe-file (%image-path env))))))))

(deftest other-lisps-run-the-script
  "Roswell's default Lisp is not SBCL: the script, no build."
  (%posix-only
    (%with-env (env :lisp "ccl-bin" :version "1.14")
      (multiple-value-bind (code out err) (%run env '("--version"))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (null (%ros-calls env :build)) (format nil "~s" (%calls env)))
        (ok (= 1 (length (%ros-calls env :script))))
        (ok (null (%image-calls env)))))))

(deftest the-test-completion-marker-holds-in-image-mode
  "cl-repo test through the image keeps #280's marker: exit 0 with the
   marker left at started fails; a failing code passes through."
  (%posix-only
    (%with-env (env)
      (%run env '("--version"))
      (multiple-value-bind (code out err) (%run env '("test") :extra-env '("FAKE_MODE=done"))
        (declare (ignore out))
        (ok (eql code 0) err))
      (multiple-value-bind (code out err) (%run env '("test") :extra-env '("FAKE_MODE=started"))
        (declare (ignore out))
        (ok (eql code 1))
        (ok (search "the test image exited before the test-op finished" err) err))
      (ok (eql 3 (%run env '("test") :extra-env '("FAKE_MODE=fail"))))
      (ok (null (%ros-calls env :script)) "all three ran in the image"))))

(deftest the-client-directory-names-the-image
  "CL_REPOSITORY_CLIENT_DIR names the client: the image path follows it."
  (%posix-only
    (%with-env (env)
      (let ((other (merge-pathnames "other-client/" (%env-root env))))
        (ensure-directories-exist other)
        (multiple-value-bind (code out err)
            (%run env '("--version")
                  :extra-env (list (format nil "CL_REPOSITORY_CLIENT_DIR=~a/" (%physical other))))
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (probe-file (%image-path env :client other)) (%image-path env :client other))
          (ok (not (probe-file (%image-path env)))))))))

;;; Rebuild rules (cl-repository#567)

(defun %dest-env (dir)
  (list (format nil "CL_REPOSITORY_DEST=~a" (%physical dir))))

(defun %new-dest (env name)
  (let ((dir (merge-pathnames (format nil "~a/" name) (%env-root env))))
    (ensure-directories-exist dir)
    dir))

(defun %touch-source (env)
  "A client source edited after the image (or the failed build): a second
   later, so a whole-second file system still orders it."
  (sleep 1.1)
  (let ((file (merge-pathnames "src/edited.lisp" (%env-client env))))
    (ensure-directories-exist file)
    (with-open-file (o file :direction :output :if-exists :supersede :if-does-not-exist :create)
      (write-line "(in-package :cl-user)" o))))

(deftest issue-567-a-failed-build-is-retried-once-the-sources-change
  (%posix-only
    (%with-env (env)
      (%touch-source env)
      (let ((dest (%dest-env (%new-dest env "dest"))))
        (%run env '("--version") :extra-env (cons "FAKE_BUILD=fail" dest))
        (ok (probe-file (concatenate 'string (%image-path env) ".failed")) "failure recorded")
        (%touch-source env)
        (%clear-calls env)
        (multiple-value-bind (code out err) (%run env '("list") :extra-env dest)
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (= 1 (length (%ros-calls env :build))) (format nil "one new build: ~s" (%calls env)))
          (ok (null (%ros-calls env :script)) "the image runs")
          (ok (not (probe-file (concatenate 'string (%image-path env) ".failed")))
              "the failure record is gone"))))))

(deftest issue-567-a-failed-build-is-retried-after-an-hour
  (%posix-only
    (%with-env (env)
      (let ((dest (%dest-env (%new-dest env "dest")))
            (failed (concatenate 'string (%image-path env) ".failed")))
        (%run env '("--version") :extra-env (cons "FAKE_BUILD=fail" dest))
        (uiop:run-program (list "touch" "-t" "202001010000" failed))
        (%clear-calls env)
        (multiple-value-bind (code out err) (%run env '("list") :extra-env dest)
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (= 1 (length (%ros-calls env :build))) (format nil "one new build: ~s" (%calls env)))
          (ok (null (%ros-calls env :script)) "the image runs"))))))

(deftest issue-567-an-edited-client-source-rebuilds-the-image
  (%posix-only
    (%with-env (env)
      (let ((dest (%dest-env (%new-dest env "dest"))))
        (%run env '("--version") :extra-env dest)
        (%touch-source env)
        (%clear-calls env)
        (multiple-value-bind (code out err) (%run env '("list") :extra-env dest)
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (search "rebuilding the saved image" err) err)
          (ok (= 1 (length (%ros-calls env :build))) (format nil "one rebuild: ~s" (%calls env)))
          (ok (equal "--dynamic-space-size 4096 --end-runtime-options list"
                     (car (last (%image-calls env))))
              (format nil "~s" (%image-calls env))))
        (%clear-calls env)
        (%run env '("list") :extra-env dest)
        (ok (null (%ros-calls env)) (format nil "then no more builds: ~s" (%calls env)))))))

(deftest issue-567-another-client-tree-rebuilds-the-image
  "CL_REPOSITORY_DEST names another tree: the image loaded its dependencies
   from the old one, so it is built again."
  (%posix-only
    (%with-env (env)
      (%run env '("--version") :extra-env (%dest-env (%new-dest env "dest-a")))
      (%clear-calls env)
      (multiple-value-bind (code out err)
          (%run env '("list") :extra-env (%dest-env (%new-dest env "dest-b")))
        (declare (ignore out))
        (ok (eql code 0) err)
        (ok (= 1 (length (%ros-calls env :build))) (format nil "one rebuild: ~s" (%calls env)))
        (ok (null (%ros-calls env :script)) "the image runs")))))

(deftest issue-567-a-changed-client-tree-probes-the-image
  "A package directory removed from the client's tree (its native library
   with it) under a valid stamp: the image is probed, and one that no longer
   starts is rebuilt."
  (%posix-only
    (%with-env (env)
      (let* ((dir (%new-dest env "dest"))
             (dest (%dest-env dir))
             (package (merge-pathnames "native-lib-1.0/" dir)))
        (ensure-directories-exist package)
        (%run env '("--version") :extra-env dest)
        (uiop:delete-directory-tree package :validate t)
        (with-open-file (o (%env-broken env) :direction :output :if-exists :supersede))
        (%clear-calls env)
        (multiple-value-bind (code out err) (%run env '("list") :extra-env dest)
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (member "--end-runtime-options --version" (%image-calls env) :test #'equal)
              (format nil "probed: ~s" (%image-calls env)))
          (ok (= 1 (length (%ros-calls env :build))) (format nil "one rebuild: ~s" (%calls env)))
          (ok (equal "--dynamic-space-size 4096 --end-runtime-options list"
                     (car (last (%image-calls env))))
              (format nil "~s" (%image-calls env))))))))

;;; The host Lisp (cl-repository#630): a fake Miser that writes the fake image
;;; as the fake ros does. Log lines: "miser|<CL_REPO_SAVE_IMAGE or ->|<args>",
;;; and "project|<Lisp>|<its version>" from the image and from script runs.

(defun %lines-of (text)
  (with-input-from-string (in text) (uiop:slurp-stream-lines in)))

(defun %fake-miser (env &key (version "miser dev+abc1234"))
  "Write a fake Miser that says VERSION; its native path."
  (let ((path (merge-pathnames "miser/miser" (%env-root env)))
        (project (format nil "printf 'project|%s|%s\\n' \"$CL_REPO_PROJECT_LISP\" \"$CL_REPO_PROJECT_LISP_VERSION\" >> '~a'"
                         (%env-log env)))
        (image (%lines-of (%fake-image-text (%env-log env) (%env-broken env)))))
    (%write-executable
     path
     (apply #'%lines
            (append (list "#!/bin/sh"
                          (format nil "[ \"$1\" = --version ] && { echo '~a'; exit 0; }" version)
                          (format nil "printf 'miser|%s|%s\\n' \"${CL_REPO_SAVE_IMAGE:--}\" \"$*\" >> '~a'"
                                  (%env-log env))
                          "if [ -n \"${CL_REPO_SAVE_IMAGE:-}\" ]; then"
                          "  cat > \"$CL_REPO_SAVE_IMAGE\" <<'IMAGE'"
                          (first image) project)
                    (rest image)
                    (list "IMAGE"
                          "  chmod +x \"$CL_REPO_SAVE_IMAGE\""
                          "  exit 0"
                          "fi"
                          project))))
    (uiop:native-namestring path)))

(defun %miser-calls (env)
  (remove-if-not (lambda (line) (uiop:string-prefix-p "miser|" line)) (%calls env)))

(deftest issue-630-a-host-lisp-runs-the-client
  "CL_REPO_HOST_LISP: that Miser builds and is the image, under a key of its
   own; the client hears which Lisp the projects have; ros runs nothing."
  (%posix-only
    (%with-env (env)
      (let ((host (list (format nil "CL_REPO_HOST_LISP=~a" (%fake-miser env)))))
        (multiple-value-bind (code out err) (%run env '("info" "rove") :extra-env host)
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (null (%ros-calls env)) (format nil "~s" (%calls env)))
          (ok (= 1 (length (%miser-calls env))) "one build")
          (ok (search "miser-host.lisp" (first (%miser-calls env))) (first (%miser-calls env)))
          (ok (probe-file (%image-path env :key "miser-dev+abc1234")))
          (ok (equal "info rove" (car (last (%image-calls env)))) "plain arguments")
          (ok (member "project|sbcl-bin/2.6.11|2.6.11" (%calls env) :test #'equal)
              (format nil "~s" (%calls env))))
        (%clear-calls env)
        (%run env '("--dynamic-space-size" "1") :extra-env host)
        (ok (null (%miser-calls env)) "SBCL's runtime words mean nothing to it")
        (%clear-calls env)
        (%run env '("info") :extra-env (list* "CL_REPO_IMAGE=0" host))
        (ok (search "cl-repo.ros info" (first (%miser-calls env))) "no image: the script, on the host")
        (ok (null (%image-calls env)))))))

(deftest issue-630-the-host-lisp-file
  "<config>/cl-repository/host-lisp holds the setting; the environment wins."
  (%posix-only
    (%with-env (env)
      (let ((file (merge-pathnames "config/cl-repository/host-lisp" (%env-root env))))
        (ensure-directories-exist file)
        (with-open-file (o file :direction :output)
          (write-line (%fake-miser env) o)))
      (%run env '("list"))
      (ok (%miser-calls env) "the file's Miser")
      (ok (null (%ros-calls env)))
      (%clear-calls env)
      (%run env '("list") :extra-env '("CL_REPO_HOST_LISP=roswell"))
      (ok (%ros-calls env :build) "back on Roswell's Lisp")
      (ok (notany (lambda (line) (uiop:string-prefix-p "project|" line)) (%calls env))))))

(deftest issue-630-an-unusable-host-lisp-falls-back
  "No such file, a relative path or another program: Roswell's Lisp, a note."
  (%posix-only
    (%with-env (env)
      (dolist (host (list "/nonexistent/miser" "miser" (%fake-miser env :version "SBCL 2.6.11")))
        (%clear-calls env)
        (multiple-value-bind (code out err)
            (%run env '("list") :extra-env (list (format nil "CL_REPO_HOST_LISP=~a" host)))
          (declare (ignore out))
          (ok (eql code 0) err)
          (ok (search "using Roswell's Lisp" err) (format nil "~a: ~a" host err))
          (ok (null (%miser-calls env)) host)
          (ok (%image-calls env) "the SBCL image ran"))))))

(deftest issue-630-project-code-stays-on-roswells-lisp
  "Commands that run project code in the client's own process."
  (%posix-only
    (%with-env (env)
      (let ((host (list (format nil "CL_REPO_HOST_LISP=~a" (%fake-miser env)))))
        (dolist (args '(("load" "x") ("grovel" "x") ("bundle" "x")
                        ("test" "x" "--coverage") ("test" "x" "--coverage-min" "80")))
          (%clear-calls env)
          (%run env args :extra-env (cons "FAKE_MODE=done" host))
          (ok (null (%miser-calls env)) (format nil "~{~a~^ ~}" args))
          (ok (%image-calls env)))
        (%clear-calls env)
        (%run env '("test" "x") :extra-env (list* "CL_REPO_TEST_IN_PROCESS=1" "FAKE_MODE=done" host))
        (ok (null (%miser-calls env)) "test in process")
        (%run env '("test" "x") :extra-env (list* "FAKE_MODE=done" host))
        (ok (%miser-calls env) "test in an image of its own")))))

(defvar *elapsed* 0)

(defun %elapsed (thunk)
  (let ((start (get-internal-real-time)))
    (multiple-value-prog1 (funcall thunk)
      (setf *elapsed* (/ (- (get-internal-real-time) start) internal-time-units-per-second)))))

(defun %real (args &key image-dir directory extra-env)
  "The checkout's own roswell/cl-repo with the real ros. Exit code, stdout, stderr."
  (multiple-value-bind (out err code)
      (uiop:run-program
       (append (list "env" "-u" "CL_REPO_TEST_MARKER" "-u" "CL_REPOSITORY_CLIENT_DIR" "-u" "CL_REPO_IMAGE"
                     (format nil "CL_REPO_IMAGE_DIR=~a" image-dir))
               extra-env
               (list "sh" (uiop:native-namestring
                           (asdf:system-relative-pathname "cl-repository-client" "roswell/cl-repo")))
               args)
       :directory directory :ignore-error-status t :input nil :output :string :error-output :string)
    (values code out err)))

(deftest the-real-image-answers-as-the-script-does
  "Build the real image of this checkout's client over the running client's
   dest. Its --version and lint (which loads the packager into the image)
   print what the script prints, and a start takes well under 3 s."
  #+(and sbcl (not (or windows win32 mswindows)))
  (let ((dest (uiop:getenv "CL_REPOSITORY_DEST")))
    (if (not (and dest (plusp (length dest)) (uiop:directory-exists-p dest)))
        (skip "needs CL_REPOSITORY_DEST (the running client's dependencies)")
        (let* ((root (uiop:ensure-directory-pathname
                      (merge-pathnames (format nil "cl-repo-real-image-~D/" (random 1000000000 (make-random-state t)))
                                       (uiop:temporary-directory))))
               (images (merge-pathnames "images/" root))
               (project (merge-pathnames "project/" root))
               (image-dir (string-right-trim "/" (uiop:native-namestring images))))
          (ensure-directories-exist images)
          (ensure-directories-exist project)
          (unwind-protect
               (multiple-value-bind (code out err) (%real '("--version") :image-dir image-dir)
                 (ok (eql code 0) err)
                 (ok (directory (merge-pathnames "**/cl-repo" images)) "an image was saved")
                 (multiple-value-bind (code2 out2 err2)
                     (%elapsed (lambda () (%real '("--version") :image-dir image-dir)))
                   (ok (eql code2 0) err2)
                   (ok (equal out out2) (format nil "~s vs ~s" out out2))
                   (ok (< *elapsed* 3) (format nil "the image started in ~,2f s" *elapsed*)))
                 (multiple-value-bind (code3 out3 err3)
                     (%real '("--version") :image-dir image-dir :extra-env '("CL_REPO_IMAGE=0"))
                   (ok (eql code3 0) err3)
                   (ok (equal out out3) "the script prints the same version line"))
                 (loop for (args named) in '((("test" "--system" "x" "--lisp ccl-bin") "--lisp")
                                             (("sync" "--lockd") "--locked")
                                             (("lock" "extra") "extra"))
                                        do (multiple-value-bind (code out err) (%real args :image-dir image-dir
                                                                                           :directory project)
                                             (ok (eql code 2) (format nil "#618: ~s exits 2: ~a ~a" args code out))
                                             (ok (search named err) err)))
                 (multiple-value-bind (code4 out4 err4)
                     (%real '("lint") :image-dir image-dir :directory project)
                   (multiple-value-bind (code5 out5 err5)
                       (%real '("lint") :image-dir image-dir :directory project
                                        :extra-env '("CL_REPO_IMAGE=0"))
                     (ok (eql code4 code5) (format nil "image ~a: ~a / script ~a: ~a" code4 err4 code5 err5))
                     (ok (equal out4 out5) (format nil "~s vs ~s" out4 out5)))))
            (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore)))))
  #-(and sbcl (not (or windows win32 mswindows)))
  (skip "the saved image is SBCL only; the launcher needs /bin/sh"))
