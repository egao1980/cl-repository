(defpackage :cl-repository-packager/tests/layer-builder-test
  (:use :cl :rove)
  (:import-from :cl-repository-packager/layer-builder
                #:build-layer-from-directory #:layer-result
                #:layer-result-data #:layer-result-digest #:layer-result-size
                #:layer-result-role #:layer-result-title #:make-tar-gzip-from-files)
  (:import-from :chipz)
  (:import-from :flexi-streams)
  (:import-from :babel #:string-to-octets #:octets-to-string))
(in-package :cl-repository-packager/tests/layer-builder-test)

(defun tar-entry-names (tar-gz-data)
  "Extract file names from a tar.gz archive."
  (let ((input (flexi-streams:make-in-memory-input-stream tar-gz-data))
        (names nil))
    (let ((decomp (chipz:make-decompressing-stream 'chipz:gzip input)))
      (loop
        (let ((header (make-array 512 :element-type '(unsigned-byte 8))))
          (let ((n (read-sequence header decomp)))
            (when (or (< n 512) (every #'zerop header))
              (return)))
          (let* ((end (or (position 0 header :end 100) 100))
                 (name (babel:octets-to-string (subseq header 0 end) :encoding :utf-8))
                 (prefix-end (or (position 0 header :start 345 :end 500) 500))
                 (prefix (babel:octets-to-string (subseq header 345 prefix-end) :encoding :utf-8))
                 (full-name (if (plusp (length prefix))
                                (concatenate 'string prefix "/" name)
                                name))
                 (size-str (babel:octets-to-string (subseq header 124 136) :encoding :ascii))
                 (trimmed (string-trim '(#\Space #\Null) size-str))
                 (size (if (zerop (length trimmed)) 0 (parse-integer trimmed :radix 8)))
                 (blocks (ceiling size 512)))
            (push full-name names)
            (dotimes (i blocks)
              (let ((buf (make-array 512 :element-type '(unsigned-byte 8))))
                (read-sequence buf decomp))))))
      (close decomp))
    (nreverse names)))

(deftest tar-prefix-prepended
  (testing "make-tar-gzip-from-files with :tar-prefix prepends to entry names"
    (let* ((tmpdir (uiop:ensure-directory-pathname
                    (format nil "/tmp/cl-repo-lb-test-~a/" (get-universal-time))))
           (file1 (merge-pathnames "hello.lisp" tmpdir)))
      (unwind-protect
           (progn
             (ensure-directories-exist file1)
             (with-open-file (s file1 :direction :output :if-exists :supersede)
               (write-string "(defun hello () t)" s))
             (let* ((pairs (list (cons "hello.lisp" file1)))
                    (data (make-tar-gzip-from-files pairs :tar-prefix "mylib-1.0/"))
                    (names (tar-entry-names data)))
               (ok (member "mylib-1.0/hello.lisp" names :test #'string=)
                   "entry should have tar-prefix prepended")))
        (when (probe-file file1) (delete-file file1))
        (uiop:delete-directory-tree tmpdir :validate t :if-does-not-exist :ignore)))))

(deftest tar-no-prefix-default
  (testing "make-tar-gzip-from-files without :tar-prefix uses bare names"
    (let* ((tmpdir (uiop:ensure-directory-pathname
                    (format nil "/tmp/cl-repo-lb-test2-~a/" (get-universal-time))))
           (file1 (merge-pathnames "foo.lisp" tmpdir)))
      (unwind-protect
           (progn
             (ensure-directories-exist file1)
             (with-open-file (s file1 :direction :output :if-exists :supersede)
               (write-string "(defun foo () nil)" s))
             (let* ((pairs (list (cons "foo.lisp" file1)))
                    (data (make-tar-gzip-from-files pairs))
                    (names (tar-entry-names data)))
               (ok (member "foo.lisp" names :test #'string=)
                   "entry should have bare name")))
        (when (probe-file file1) (delete-file file1))
        (uiop:delete-directory-tree tmpdir :validate t :if-does-not-exist :ignore)))))

(defun tar-entry-modes (tar-gz-data)
  "Alist (name . mode) of the entries of a tar.gz archive (no prefix field)."
  (let ((decomp (chipz:make-decompressing-stream
                 'chipz:gzip (flexi-streams:make-in-memory-input-stream tar-gz-data)))
        (modes nil))
    (loop
      (let ((header (make-array 512 :element-type '(unsigned-byte 8))))
        (when (or (< (read-sequence header decomp) 512) (every #'zerop header))
          (return))
        (flet ((field (start end)
                 (string-trim '(#\Space #\Null)
                              (babel:octets-to-string (subseq header start end) :encoding :ascii))))
          (let ((size (parse-integer (field 124 136) :radix 8)))
            (push (cons (field 0 100) (parse-integer (field 100 108) :radix 8)) modes)
            (dotimes (i (ceiling size 512))
              (read-sequence (make-array 512 :element-type '(unsigned-byte 8)) decomp))))))
    (nreverse modes)))

(deftest executable-files-keep-their-bit
  "cl-repository#388: every entry was written 0644, so the cl-protobufs
   native overlay shipped protoc without its execute bit."
  #+windows (skip "no POSIX modes on Windows")
  #-windows
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-lb-mode-~a/" (random 100000000))
                                (uiop:temporary-directory))))
         (bin (merge-pathnames "protoc" dir))
         (lib (merge-pathnames "libx.dylib" dir)))
    (unwind-protect
         (progn
           (ensure-directories-exist bin)
           (dolist (f (list bin lib))
             (with-open-file (s f :direction :output :if-exists :supersede)
               (write-string "x" s)))
           (uiop:run-program (list "chmod" "755" (uiop:native-namestring bin)))
           (uiop:run-program (list "chmod" "644" (uiop:native-namestring lib)))
           (let ((modes (tar-entry-modes
                         (layer-result-data
                          (build-layer-from-directory dir "native-library" :tar-prefix "p-1.0/native/")))))
             (ok (eql #o755 (cdr (assoc "p-1.0/native/protoc" modes :test #'string=))) "executable: 0755")
             (ok (eql #o644 (cdr (assoc "p-1.0/native/libx.dylib" modes :test #'string=))) "other: 0644")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest source-launchers-need-windows-twins
  #+windows (skip "no POSIX modes on Windows")
  #-windows
  (let* ((root (merge-pathnames (format nil "cl-repo-launchers-~d/" (random 1000000000))
                                (uiop:temporary-directory)))
         (files '("bin/tool" "bin/a" "bin/a.cmd" "bin/b" "bin/b.BAT"
                  "bin/c" "bin/c.ps1" "bin/d" "bin/d.exe" "bin/e" "bin/e.ros"
                  "bin/script.sh" "bin/readme" "tool.cmd" ".git/hooks/commit"
                  "imports/foo/configure" "bin/zulu"))
         (expected '("bin/tool" "bin/zulu")))
    (unwind-protect
         (progn
           (dolist (rel files)
             (let ((file (merge-pathnames rel root)))
               (ensure-directories-exist file)
               (with-open-file (s file :direction :output :if-exists :error)
                 (write-line "echo test" s))
               (uiop:run-program (list "chmod" (if (equal rel "bin/readme") "644" "755")
                                       (uiop:native-namestring file)))))
           (multiple-value-bind (check status)
               (find-symbol "CHECK-SOURCE-LAUNCHERS" :cl-repository-packager/layer-builder)
             (ok (and (eq :external status) (fboundp check)) "public launcher check")
             (when (and (eq :external status) (fboundp check))
               (let ((warnings nil))
                 (handler-bind ((warning (lambda (w)
                                           (push (princ-to-string w) warnings)
                                           (muffle-warning w))))
                   (ok (equal expected (funcall check root)))
                   (ok (every (lambda (rel) (some (lambda (w) (search rel w)) warnings))
                              expected))
                   (setf warnings nil)
                   (ok (null (funcall check root :third-party t :strict t)))
                   (ok (null warnings))
                   (ok (signals (funcall check root :strict t) 'error))
                   (dolist (rel expected)
                     (with-open-file (s (merge-pathnames (concatenate 'string rel ".cmd") root)
                                        :direction :output :if-exists :error)
                       (write-line "@echo test" s)))
                   (setf warnings nil)
                   (ok (null (funcall check root :strict t)))
                   (ok (null warnings)))))))
      (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))

(deftest split-tar-name-long-entries
  ;; #519: the ustar writer is compression-protocol's; the names still split
  ;; into prefix + name, and an unsplittable one is refused.
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-split-~a/" (random 100000000))
                                (uiop:temporary-directory))))
         (file (merge-pathnames "f.lisp" dir)))
    (ensure-directories-exist file)
    (with-open-file (s file :direction :output :if-exists :supersede)
      (write-string "(x)" s))
    (unwind-protect
         (flet ((names-of (rel) (tar-entry-names (make-tar-gzip-from-files (list (cons rel file))))))
           (testing "names <= 100 chars stay in the name field"
             (ok (equal '("short/name.lisp") (names-of "short/name.lisp"))))
           (testing "names of 101-155 chars split"
             (let ((name (format nil "cl-protobufs-2.0-rc1/~a.dylib" (make-string 79 :initial-element #\x))))
               (ok (equal (list name) (names-of name)))))
           (testing "deep paths split at a slash that fits both fields"
             (let ((name (format nil "~a/~a/~a"
                                 (make-string 60 :initial-element #\a)
                                 (make-string 60 :initial-element #\b)
                                 (make-string 60 :initial-element #\c))))
               (ok (equal (list name) (names-of name)))))
           (testing "unsplittable names signal instead of silently truncating"
             (let ((long (make-string 180 :initial-element #\z)))
               (ok (signals (names-of long)
                            'cl-repository-packager/layer-builder:tar-entry-name-too-long))
               (ok (search long (handler-case (progn (names-of long) "")
                                  (cl-repository-packager/layer-builder:tar-entry-name-too-long (c)
                                    (princ-to-string c))))
                   "the error names the path"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest long-entry-name-round-trip
  ;; cl-repository#392: a name split into the ustar prefix field extracts at
  ;; its full path through the client.
  (let* ((base (merge-pathnames (format nil "cl-repo-rt-~a-~a/" (get-universal-time) (random 1000000))
                                (uiop:temporary-directory)))
         (src (merge-pathnames "src/" base))
         (out (merge-pathnames "out/" base))
         (rel (format nil "~a/~a/file.lisp"
                      (make-string 60 :initial-element #\a)
                      (make-string 60 :initial-element #\b)))
         (file (merge-pathnames "f.lisp" src)))
    (unwind-protect
         (progn
           (ensure-directories-exist file)
           (ensure-directories-exist out)
           (with-open-file (s file :direction :output :if-exists :supersede)
             (write-string "(x)" s))
           (cl-repository-client/installer:extract-layer-stripping-prefix
            (make-tar-gzip-from-files (list (cons rel file)) :tar-prefix "p-1.0/")
            out "p-1.0/")
           (ok (uiop:file-exists-p (merge-pathnames rel out)) "full path")
           (ok (null (uiop:directory-files out)) "nothing at the top"))
      (uiop:delete-directory-tree base :validate t :if-does-not-exist :ignore))))

;;; cl-repository#133: trivial-glob ships test-fixtures/circular-link, a
;;; symlink to its own directory. The walker followed it until the entry name
;;; overflowed ustar. The links are made here, not committed (Windows checkouts).
(defun make-dir-symlink (link target)
  "Make LINK a symlink to TARGET; NIL when the platform cannot (never on
   Windows: MSYS ln -s copies instead)."
  #+windows (declare (ignore link target))
  #+windows nil
  #-windows
  (ignore-errors
   (uiop:run-program (list "ln" "-s" target (string-right-trim "/" (uiop:native-namestring link))))
   t))

(deftest directory-symlinks-not-followed
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-lb-symlink-~a/" (random 100000000))
                                (uiop:temporary-directory))))
         (outside (uiop:ensure-directory-pathname
                   (merge-pathnames (format nil "cl-repo-lb-outside-~a/" (random 100000000))
                                    (uiop:temporary-directory))))
         (kept (merge-pathnames "fixtures/circular/real.txt" dir))
         (foreign (merge-pathnames "foreign.txt" outside)))
    (unwind-protect
         (progn
           (ensure-directories-exist kept)
           (ensure-directories-exist foreign)
           (with-open-file (s kept :direction :output :if-exists :supersede)
             (write-string "kept" s))
           (with-open-file (s foreign :direction :output :if-exists :supersede)
             (write-string "foreign" s))
           (if (not (and (make-dir-symlink (merge-pathnames "fixtures/circular/circular-link" dir) ".")
                         (make-dir-symlink (merge-pathnames "fixtures/outside-link" dir)
                                           (uiop:native-namestring outside))))
               (skip "cannot create symlinks on this platform")
               (let* ((layer (build-layer-from-directory dir "source" :tar-prefix "lib-1.0/"))
                      (names (tar-entry-names (layer-result-data layer))))
                 (ok (equal names '("lib-1.0/fixtures/circular/real.txt"))
                     "only the real file is packed: no circular recursion, no foreign files"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree outside :validate t :if-does-not-exist :ignore))))

(deftest exclude-cl-repository-dir
  (testing "build-layer-from-directory omits .cl-repository"
    (let* ((tmpdir (uiop:ensure-directory-pathname
                    (format nil "/tmp/cl-repo-lb-excl-~a/" (get-universal-time))))
           (kept (merge-pathnames "kept.lisp" tmpdir))
           (junk-dir (merge-pathnames ".cl-repository/stolen/" tmpdir))
           (junk (merge-pathnames "stolen.lisp" junk-dir)))
      (unwind-protect
           (progn
             (ensure-directories-exist kept)
             (ensure-directories-exist junk)
             (with-open-file (s kept :direction :output :if-exists :supersede)
               (write-string "(defpackage :kept)" s))
             (with-open-file (s junk :direction :output :if-exists :supersede)
               (write-string "(defpackage :stolen)" s))
             (let* ((layer (build-layer-from-directory tmpdir "source"))
                    (names (tar-entry-names (layer-result-data layer))))
               (ok (find "kept.lisp" names :test #'string=)
                   "project file is packed")
               (ok (not (find-if (lambda (n) (search ".cl-repository" n)) names))
                   "bootstrap tree is not packed")))
        (uiop:delete-directory-tree tmpdir :validate t :if-does-not-exist :ignore)))))

(deftest layer-result-title-slot
  (testing "layer-result has an optional title slot"
    (let ((lr (make-instance 'layer-result
                             :data (make-array 0 :element-type '(unsigned-byte 8))
                             :digest "sha256:abc"
                             :size 0
                             :role "source")))
      (ok (null (layer-result-title lr)) "title defaults to nil")
      (setf (layer-result-title lr) "mylib-1.0.tar.gz")
      (ok (string= (layer-result-title lr) "mylib-1.0.tar.gz")))))

;;; salza2's MERGE-INPUT recompresses the previous 32 KiB block when it gets
;;; zero octets on a 32 KiB boundary. The 0.25.0 client layer had an empty
;;; .gitkeep whose header ended at 327680 (10 x 32 KiB); the next header was
;;; replaced by a stale copy of earlier data.
(defun boundary-files (dir blocks)
  "Files so that an empty file's header ends exactly at BLOCKS x 32 KiB."
  (let* ((filler-size (- (* blocks 32768) 1024))   ; filler header + data + empty header
         (filler (merge-pathnames "filler.bin" dir))
         (empty (merge-pathnames "empty/.gitkeep" dir))
         (after (merge-pathnames "after.txt" dir)))
    (ensure-directories-exist empty)
    (with-open-file (s filler :direction :output :element-type '(unsigned-byte 8) :if-exists :supersede)
      (let ((buf (make-array filler-size :element-type '(unsigned-byte 8))))
        (dotimes (i filler-size) (setf (aref buf i) (mod (* i 7) 251)))
        (write-sequence buf s)))
    (with-open-file (s empty :direction :output :if-exists :supersede))
    (with-open-file (s after :direction :output :if-exists :supersede)
      (write-string "the header after the empty file" s))
    (list (cons "filler.bin" filler) (cons "empty/.gitkeep" empty) (cons "after.txt" after))))

(deftest empty-file-on-a-32k-boundary
  (dolist (blocks '(1 10))
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-tar-~a/" (random 100000000))
                               (uiop:temporary-directory)))))
    (unwind-protect
         (let* ((pairs (boundary-files dir blocks))
                (data (make-tar-gzip-from-files pairs)))
           (ok (equal (tar-entry-names data) '("filler.bin" "empty/.gitkeep" "after.txt"))
               "every header present, in order")
           (ok (cl-repository-packager/layer-builder::verify-tar-gzip
                data '("filler.bin" "empty/.gitkeep" "after.txt"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest verify-rejects-a-damaged-layer
  (let* ((good (salza2:compress-data
                (let ((tar (make-array 2048 :element-type '(unsigned-byte 8) :initial-element 0)))
                  (replace tar (babel:string-to-octets "not a tar header" :encoding :ascii))
                  tar)
                'salza2:gzip-compressor)))
    (ok (signals (cl-repository-packager/layer-builder::verify-tar-gzip good '("x")) 'error)
        "a block that isn't a header is caught before publishing")))

(deftest issue-519-the-same-files-give-the-same-layer
  "compression-protocol writes fixed dates: two builds a second apart are the
   same bytes, so the same layer digest."
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-same-~a/" (random 100000000))
                                (uiop:temporary-directory))))
         (file (merge-pathnames "a.lisp" dir)))
    (ensure-directories-exist file)
    (with-open-file (s file :direction :output :if-exists :supersede)
      (write-string "(a)" s))
    (unwind-protect
         (let ((one (make-tar-gzip-from-files (list (cons "a.lisp" file)) :tar-prefix "p-1/")))
           (sleep 1.1)
           (ok (equalp one (make-tar-gzip-from-files (list (cons "a.lisp" file)) :tar-prefix "p-1/"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))
