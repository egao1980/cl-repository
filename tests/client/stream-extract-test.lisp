(defpackage :cl-repository-client/tests/stream-extract-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/installer
                #:call-with-gunzip-stream
                #:extract-layer
                #:stream-gunzip-p))
(in-package :cl-repository-client/tests/stream-extract-test)

(defun read-all-octets (stream)
  (let ((chunks '())
        (total 0)
        (buf (make-array 64 :element-type '(unsigned-byte 8))))
    (loop for n = (read-sequence buf stream)
          until (zerop n)
          do (incf total n)
             (push (subseq buf 0 n) chunks))
    (let ((out (make-array total :element-type '(unsigned-byte 8)))
          (pos 0))
      (dolist (chunk (nreverse chunks) out)
        (replace out chunk :start1 pos)
        (incf pos (length chunk))))))

(defparameter *hello-gzip*
  #(31 139 8 0 79 54 222 106 2 255
    203 72 205 201 201 7 0
    134 166 16 54 5 0 0 0)
  "gzip member for the octets of \"hello\".")

(deftest stream-gunzip-p-off-abcl
  #-abcl (ok (stream-gunzip-p))
  #+abcl (ok (null (stream-gunzip-p))))

(deftest call-with-gunzip-stream-round-trips-hello
  (call-with-gunzip-stream
   *hello-gzip*
   (lambda (stream)
     (ok (equalp (read-all-octets stream) #(104 101 108 108 111))))))

(defun crc32 (octets)
  (let ((crc #xffffffff))
    (dotimes (i (length octets))
      (setf crc (logxor crc (aref octets i)))
      (dotimes (bit 8)
        (setf crc (logand #xffffffff
                          (if (logbitp 0 crc)
                              (logxor #xedb88320 (ash crc -1))
                              (ash crc -1))))))
    (logxor crc #xffffffff)))

(defun le-bytes (value width)
  (let ((out (make-array width :element-type '(unsigned-byte 8))))
    (dotimes (i width out)
      (setf (aref out i) (logand #xff (ash value (* -8 i)))))))

(defun gzip-stored (payload)
  "Gzip PAYLOAD as a single stored deflate block (no Huffman tables)."
  (let ((n (length payload)))
    (concatenate '(simple-array (unsigned-byte 8) (*))
                 #(31 139 8 0 0 0 0 0 0 255)
                 (le-bytes 1 1)
                 (le-bytes n 2)
                 (le-bytes (logxor #xffff (logand n #xffff)) 2)
                 payload
                 (le-bytes (crc32 payload) 4)
                 (le-bytes n 4))))

(defun gzip-stored-blocks (payload)
  "Gzip PAYLOAD as stored deflate blocks of at most 65535 octets: any size."
  (let* ((n (length payload))
         (blocks (loop for start from 0 below (max n 1) by 65535
                       for end = (min n (+ start 65535))
                       collect (concatenate '(simple-array (unsigned-byte 8) (*))
                                            (le-bytes (if (= end n) 1 0) 1)
                                            (le-bytes (- end start) 2)
                                            (le-bytes (logxor #xffff (- end start)) 2)
                                            (subseq payload start end)))))
    (apply #'concatenate '(simple-array (unsigned-byte 8) (*))
           #(31 139 8 0 0 0 0 0 0 255)
           (append blocks
                   (list (le-bytes (crc32 payload) 4)
                         (le-bytes (logand n #xffffffff) 4))))))

(defun ascii-octets (string)
  (map '(simple-array (unsigned-byte 8) (*)) #'char-code string))

(defun make-tar-bytes (name content &key mode)
  (let* ((header (make-array 512 :element-type '(unsigned-byte 8) :initial-element 0))
         (pad (mod (- 512 (mod (length content) 512)) 512)))
    (replace header (ascii-octets name))
    (when mode
      (replace header (ascii-octets (format nil "~7,'0o" mode)) :start1 100))
    (replace header (ascii-octets (format nil "~11,'0o " (length content))) :start1 124)
    (setf (aref header 156) (char-code #\0))
    (concatenate '(simple-array (unsigned-byte 8) (*))
                 header
                 content
                 (make-array pad :element-type '(unsigned-byte 8) :initial-element 0)
                 (make-array 1024 :element-type '(unsigned-byte 8) :initial-element 0))))

(deftest extract-layer-from-stored-gzip
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-stream-extract-~a-~a/"
                                       (get-universal-time) (random 1000000))
                               (uiop:temporary-directory))))
        (payload (ascii-octets "hi\n")))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (extract-layer (gzip-stored (make-tar-bytes "hello.txt" payload)) dir)
           (let ((path (merge-pathnames "hello.txt" dir)))
             (ok (uiop:file-exists-p path))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (let ((buf (make-array (length payload) :element-type '(unsigned-byte 8))))
                 (ok (= (length payload) (read-sequence buf in)))
                 (ok (equalp buf payload))))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun %scratch-dir (tag)
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "cl-repo-~a-~a-~a/" tag (get-universal-time) (random 1000000))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    dir))

(defun %file-octets (path)
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (read-all-octets in)))

(deftest re-extract-leaves-an-open-file-intact
  "A sync re-extracted cl-stack-brotli while this image had libbrotli mapped.
   Writing in place (same inode) rewrote the live code pages and corrupted the
   process. A replaced file must get a new inode; whoever holds the old one
   keeps reading the old bytes."
  (let* ((dir (%scratch-dir "reextract"))
         (old (ascii-octets "old library bytes"))
         (new (ascii-octets "new library bytes!")))
    (unwind-protect
         (progn
           (extract-layer (gzip-stored (make-tar-bytes "lib.so" old)) dir)
           (with-open-file (held (merge-pathnames "lib.so" dir) :element-type '(unsigned-byte 8))
             (extract-layer (gzip-stored (make-tar-bytes "lib.so" new)) dir)
             (ok (equalp (read-all-octets held) old))
             (ok (equalp (%file-octets (merge-pathnames "lib.so" dir)) new))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest re-extract-of-identical-content-keeps-the-file
  "A forced reinstall of the same version must not touch unchanged files:
   no remapping, and no new mtimes that make ASDF recompile everything."
  (let* ((dir (%scratch-dir "identical"))
         (bytes (ascii-octets "unchanged"))
         (path (merge-pathnames "same.so" dir)))
    (unwind-protect
         (progn
           (extract-layer (gzip-stored (make-tar-bytes "same.so" bytes)) dir)
           (let ((id (cl-stack-pathlib:file-identity path)))
             (extract-layer (gzip-stored (make-tar-bytes "same.so" bytes)) dir)
             (ok (equal id (cl-stack-pathlib:file-identity path)) "the same file, not a new one")
             (ok (equalp (%file-octets path) bytes))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest large-entry-is-copied-in-chunks
  "cl-repository#507: llama-cpp's windows-amd64 layer is 989 MB compressed;
   each entry went into one array, and a second one to compare it with the
   file on disk: the 4 GB client ran out of heap. An entry is copied in
   chunks; identical content still leaves the file alone."
  (let* ((dir (%scratch-dir "large"))
         (size (* 4 1024 1024))
         (payload (let ((v (make-array size :element-type '(unsigned-byte 8))))
                    (dotimes (i size v) (setf (aref v i) (mod (* i 7) 251)))))
         (layer (gzip-stored-blocks (make-tar-bytes "native/big.dll" payload)))
         (path (merge-pathnames "native/big.dll" dir)))
    (unwind-protect
         (progn
           (extract-layer layer dir)
           (ok (equalp (%file-octets path) payload) "the content")
           (let ((id (cl-stack-pathlib:file-identity path)))
             #+sbcl
             (let ((before (sb-ext:get-bytes-consed)))
               (extract-layer layer dir)
               (ok (< (- (sb-ext:get-bytes-consed) before) size)
                   "re-extract conses less than the entry's size"))
             #-sbcl (extract-layer layer dir)
             (ok (equal id (cl-stack-pathlib:file-identity path)) "identical: the same file")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest truncated-layer-signals-and-leaves-no-file
  "cl-repository#507: an entry cut short by the end of the layer is an
   error; no file and no temp is left."
  (let* ((dir (%scratch-dir "truncated"))
         (whole (make-tar-bytes "cut.bin" (make-array 3000 :element-type '(unsigned-byte 8)
                                                           :initial-element 1)))
         (layer (gzip-stored (subseq whole 0 (+ 512 1000)))))
    (unwind-protect
         (progn
           (ok (signals (extract-layer layer dir) 'error))
           (ok (null (uiop:directory-files dir)) "no file, no temp"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun call-with-streamed-layer (layer fn)
  "Call FN with a registry whose blob GET answers a stream over the file
   holding LAYER (as http-protocol's :want-stream does) and a scratch store.
   FN gets (descriptor streams store), STREAMS a list of the streams handed
   out, in a cons."
  (let* ((store (%scratch-dir "blob-store"))
         (source (merge-pathnames "layer.tar.gz" (%scratch-dir "blob-source")))
         (streams (list nil))
         (descriptor (cl-oci/descriptor:make-descriptor
                      :media-type "application/vnd.oci.image.layer.v1.tar+gzip"
                      :digest (cl-oci/digest:compute-digest layer)
                      :size (length layer)))
         (real (fdefinition 'cl-oci-client/registry:registry-request)))
    (with-open-file (o source :direction :output :element-type '(unsigned-byte 8))
      (write-sequence layer o))
    (unwind-protect
         (progn
           (setf (fdefinition 'cl-oci-client/registry:registry-request)
                 (lambda (registry method path &key want-stream &allow-other-keys)
                   (declare (ignore registry))
                   (assert (and (eq method :get) (search "/blobs/" path) want-stream))
                   (let ((in (open source :element-type '(unsigned-byte 8))))
                     (push in (car streams))
                     (values in 200 (make-hash-table :test 'equal)))))
           (let ((cl-repository-client/installer::*systems-root*
                   (merge-pathnames "systems/" store)))
             (funcall fn descriptor streams store)))
      (setf (fdefinition 'cl-oci-client/registry:registry-request) real)
      (dolist (s (car streams)) (close s))
      (uiop:delete-directory-tree store :validate t :if-does-not-exist :ignore)
      (uiop:delete-directory-tree (uiop:pathname-directory-pathname source)
                                  :validate t :if-does-not-exist :ignore))))

(defun %blob-files (store)
  (remove-if-not (lambda (p) (equal "blob" (pathname-type p)))
                 (directory (merge-pathnames "**/*.*" store))))

(deftest issue-526-a-layer-is-pulled-to-a-file
  "cl-repository#526: PULL-VERIFIED-BLOB held each layer whole, 989 MB for
   llama-cpp's windows-amd64 one, more while the HTTP backend built it. A
   layer is copied from the response stream to a file in the store, checked
   there, and extracted from it; the file goes afterwards."
  (let* ((dir (%scratch-dir "blob-target"))
         (size (* 16 1024 1024))
         (payload (let ((v (make-array size :element-type '(unsigned-byte 8))))
                    (dotimes (i size v) (setf (aref v i) (mod (* i 13) 251)))))
         (layer (gzip-stored-blocks (make-tar-bytes "native/big.dll" payload))))
    (unwind-protect
         (call-with-streamed-layer
          layer
          (lambda (descriptor streams store)
            (let ((consed 0))
              (flet ((install ()
                       (cl-repository-client/installer::call-with-verified-layer
                        nil "ns/big" descriptor
                        (lambda (file)
                          (ok (probe-file file) "extracted from a file")
                          (cl-repository-client/installer:extract-layer-stripping-prefix
                           file dir "")))))
                #+sbcl (let ((before (sb-ext:get-bytes-consed)))
                         (install)
                         (setf consed (- (sb-ext:get-bytes-consed) before)))
                #-sbcl (install))
              (ok (equalp (%file-octets (merge-pathnames "native/big.dll" dir)) payload)
                  "the content")
              (ok (= 1 (length (car streams))) "one GET")
              (ok (notany #'open-stream-p (car streams)) "its stream closed")
              (ok (and (null (%blob-files store))
                       (null (uiop:subdirectories (merge-pathnames "staging/" store))))
                  "no blob file or directory left")
              #+sbcl (ok (< consed (floor size 2))
                         ;; a cold image conses some MB on the first call (dispatch caches)
                         (format nil "conses well under the layer: ~:d < ~:d" consed (floor size 2))))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-526-a-layer-that-does-not-match-is-not-extracted
  (let ((layer (gzip-stored (make-tar-bytes "x.txt" (ascii-octets "x")))))
    (call-with-streamed-layer
     layer
     (lambda (descriptor streams store)
       (declare (ignore streams))
       (let ((called nil)
             (wrong (cl-oci/descriptor:make-descriptor
                     :media-type (cl-oci/descriptor:descriptor-media-type descriptor)
                     :digest (cl-oci/digest:compute-digest (ascii-octets "other"))
                     :size (length layer))))
         (ok (signals (cl-repository-client/installer::call-with-verified-layer
                       nil "ns/x" wrong (lambda (file) (declare (ignore file)) (setf called t)))
                      'cl-oci/conditions:oci-digest-mismatch))
         (ng called "nothing extracted")
         (ok (null (%blob-files store)) "no blob file left"))))))

(defun %owner-executable-p (path)
  (logtest #o100 (cl-stack-pathlib:file-stat-mode (cl-stack-pathlib:stat path))))

(deftest executable-entries-stay-executable
  "cl-repository#388: cl-protobufs' native/protoc came out 0644. An entry
   whose tar mode has an execute bit is executable after extract, also when
   an earlier install left the same bytes without the bit."
  #+windows (skip "no POSIX modes on Windows")
  #-windows
  (let ((dir (%scratch-dir "exec-bit"))
        (bin (ascii-octets "#!/bin/sh
echo ok
"))
        (lib (ascii-octets "not a program")))
    (unwind-protect
         (progn
           (extract-layer (gzip-stored (make-tar-bytes "native/protoc" bin :mode #o755)) dir)
           (extract-layer (gzip-stored (make-tar-bytes "native/libx.dylib" lib :mode #o644)) dir)
           (ok (%owner-executable-p (merge-pathnames "native/protoc" dir)) "0755 entry: executable")
           (ng (%owner-executable-p (merge-pathnames "native/libx.dylib" dir)) "0644 entry: not executable")
           (testing "same bytes already on disk without the bit"
             (let ((stale (merge-pathnames "native/protoc-gen-cl-pb" dir)))
               (extract-layer (gzip-stored (make-tar-bytes "native/protoc-gen-cl-pb" bin)) dir)
               (ng (%owner-executable-p stale) "the old install: 0644")
               (extract-layer (gzip-stored (make-tar-bytes "native/protoc-gen-cl-pb" bin :mode #o755)) dir)
               (ok (%owner-executable-p stale) "reinstall puts the bit back"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest atomic-write-of-a-file-without-a-type
  "LICENSE / VERSION have no pathname type: the temp's type leaked into the
   rename target, so 0.27.4 never wrote them and left LICENSE.tmp-N behind."
  (let ((dir (uiop:ensure-directory-pathname
              (format nil "~a/cl-repo-atomic-~36r/" (uiop:temporary-directory) (random (expt 36 6))))))
    (ensure-directories-exist dir)
    (unwind-protect
         (dolist (name '("LICENSE" "VERSION" "foo.lisp" "a.b.c"))
           (let ((path (merge-pathnames name dir)))
             (dolist (text '("one" "two"))
               (cl-repository-client/atomic-file:with-atomic-output-file (s path)
                 (write-string text s)))
             (ok (equal "two" (uiop:read-file-string path)) name)))
      (ok (equal '("LICENSE" "VERSION" "a.b.c" "foo.lisp")
                 (sort (mapcar #'file-namestring (uiop:directory-files dir)) #'string<))
          "no temp files left")
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun %file-names (dir)
  (sort (mapcar #'file-namestring (uiop:directory-files dir)) #'string<))

(deftest atomic-write-lands-on-the-target-name
  "cl-repository#477: ABCL reparses the temp .rove.tmp-T-N as name .rove,
   type tmp-T-N, and the rename merged that type into a type-less target:
   bin/rove landed on bin/rove.tmp-T-N. A file with no type, a dot-file and a
   file with a type all land on their own name, with no temp left."
  (let ((dir (%scratch-dir "atomic-target")))
    (unwind-protect
         (progn
           (ensure-directories-exist (merge-pathnames "bin/" dir))
           (dolist (name '("bin/rove" "LICENSE" ".gitignore" "foo.lisp"))
             (let ((path (merge-pathnames name dir)))
               (dolist (text '("one" "two"))
                 (cl-repository-client/atomic-file:with-atomic-output-file (s path)
                   (write-string text s)))
               (ok (probe-file path) name)
               (ok (equal "two" (ignore-errors (uiop:read-file-string path))) name)))
           (ok (equal '(".gitignore" "LICENSE" "foo.lisp") (%file-names dir))
               "top level: no temp files left")
           (ok (equal '("rove") (%file-names (merge-pathnames "bin/" dir)))
               "bin/: no temp files left"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest atomic-write-that-fails-leaves-no-temp
  "cl-repository#102: a write that does not complete must delete its temp and
   leave the target as it was."
  (let ((dir (%scratch-dir "atomic-fail")))
    (unwind-protect
         (dolist (name '("LICENSE" "foo.lisp"))
           (let ((path (merge-pathnames name dir)))
             (cl-repository-client/atomic-file:with-atomic-output-file (s path)
               (write-string "old" s))
             (ok (signals (cl-repository-client/atomic-file:with-atomic-output-file (s path)
                            (write-string "partial" s)
                            (error "disk full")))
                 name)
             (ok (equal "old" (uiop:read-file-string path)) name)))
      (ok (equal '("LICENSE" "foo.lisp") (%file-names dir)) "no temp files left")
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest temp-file-names-left-by-a-writer
  (let ((now 4003170000))
    (flet ((stale-p (name)
             (cl-repository-client/atomic-file:temp-file-name-p name :now now)))
      ;; 0.27.4-0.27.5: <file>.tmp-<time>-<n>
      (ok (stale-p "LICENSE.tmp-4003163167-377900"))
      (ok (stale-p ".gitignore.tmp-4003165824-328016"))
      (ok (stale-p "README.md.tmp-4003163167-1"))
      ;; current: .<name>.tmp-<time>-<n>[.<type>]
      (ok (stale-p ".LICENSE.tmp-4003163167-2"))
      (ok (stale-p ".foo.tmp-4003163167-2.lisp"))
      ;; a concurrent writer's temp is young: kept
      (ng (stale-p (format nil ".LICENSE.tmp-~d-3" now)))
      (ng (stale-p (format nil ".foo.tmp-~d-3.lisp" (- now 10))))
      ;; ordinary files
      (dolist (name '("LICENSE" "foo.lisp" ".gitignore" "a.tmp" "x.tmp-1" "x.tmp-a-1"
                      "tmp-4003163167-1" "notes.tmp-4003163167-1x"))
        (ng (stale-p name) name)))))

(deftest install-manifest-removes-stale-temps
  "cl-repository#102: 17 LICENSE.tmp-* sat in rove/0.10.3, and the file
   manifest recorded them as part of the system. Re-installing removes them."
  (let* ((dir (%scratch-dir "stale-temp"))
         (young (format nil ".LICENSE.tmp-~d-7" (get-universal-time))))
    (unwind-protect
         (progn
           (ensure-directories-exist (merge-pathnames "src/" dir))
           (dolist (name (list "LICENSE" "LICENSE.tmp-4003163167-377900"
                               ".gitignore.tmp-4003165824-328016" "src/main.lisp"
                               "src/.main.tmp-4003163167-9.lisp" young))
             (with-open-file (out (merge-pathnames name dir) :direction :output
                                                             :if-exists :supersede)
               (write-string "x" out)))
           (let* ((*standard-output* (make-broadcast-stream))
                  (entries (cl-repository-client/integrity:record-file-manifest dir)))
             (ok (equal (list young "LICENSE")
                        (remove ".cl-repo-manifest.sexp" (%file-names dir) :test #'string=))
                 "old temps deleted, a concurrent writer's young one kept")
             (ok (equal '("main.lisp") (%file-names (merge-pathnames "src/" dir))))
             (ng (find "LICENSE.tmp-4003163167-377900" entries :key #'car :test #'string=))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))
