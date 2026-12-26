(defpackage :cl-repository-client/tests/stream-extract-test
  (:use :cl :rove)
  (:import-from :cl-repository-client/installer
                #:extract-layer))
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
    (progn
      (setf (aref header 156) (char-code #\0))
      (fill header (char-code #\Space) :start 148 :end 156)
      (replace header (ascii-octets (format nil "~6,'0o" (reduce #'+ header))) :start1 148)
      (setf (aref header 154) 0))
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
  (if (uiop:os-windows-p) (skip "an open stream holds the file against any rename there; a loaded DLL is tested below")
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
          (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

#+(and sbcl windows)
(deftest issue-528-re-extract-replaces-a-loaded-library
  "cl-repository#528: this image has the DLL loaded; Windows refuses the rename
   over it."
  (let* ((dir (%scratch-dir "loaded"))
         (path (merge-pathnames "lib.dll" dir))
         (new (ascii-octets "new library bytes!"))
         (loaded nil))
    (unwind-protect
         (progn
           (extract-layer (gzip-stored
                           (make-tar-bytes "lib.dll" (%file-octets #p"C:/Windows/System32/version.dll")))
                          dir)
           (setf loaded (sb-alien:load-shared-object path))
           (extract-layer (gzip-stored (make-tar-bytes "lib.dll" new)) dir)
           (ok (equalp (%file-octets path) new)))
      (when loaded (sb-alien:unload-shared-object path))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-528-a-refused-overwrite-moves-the-old-file-aside
  "cl-repository#528: Windows does not rename over an open file, but lets it be
   renamed."
  (let ((dir (%scratch-dir "aside")))
    (unwind-protect
         (let ((path (merge-pathnames "lib.so" dir))
               (temp (merge-pathnames "new.so" dir)))
           (flet ((put (file text)
                    (with-open-file (s file :direction :output :if-exists :supersede)
                      (write-string text s)))
                  (windows (from to)
                    (when (probe-file to) (error "Access is denied."))
                    (rename-file from to)))
             (put path "old")
             (put temp "new")
             (cl-repository-client/atomic-file::replace-file temp path :rename #'windows)
             (ok (string= "new" (uiop:read-file-string path)))
             (ok (= 1 (length (uiop:directory-files dir))) "the old file is gone")
             (testing "nothing is lost when the file cannot be moved either"
               (put temp "newer")
               (ok (signals (cl-repository-client/atomic-file::replace-file
                             temp path
                             :rename (lambda (from to)
                                       (declare (ignore from to))
                                       (error "Access is denied.")))))
               (ok (string= "new" (uiop:read-file-string path))))))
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

;;; cl-repository#579: the layers a run of installs pulls come several at a
;;; time, and the digests of the files written are kept for the manifest.

(defun call-with-queued-layers (layers fn &key (serve #'identity))
  "Call FN with (jobs batches singles) in a scratch store with a pull cache.
   JOBS: ((registry repository descriptor) ...) for LAYERS, octet vectors,
   in order. A batched blob GET answers (SERVE layer), a condition as a
   failed request, and adds the batch's paths to (car BATCHES); a single GET
   answers the layer and adds its path to (car SINGLES)."
  (let* ((store (%scratch-dir "queue-store"))
         (registry (cl-oci-client/registry:make-registry "https://r.test"))
         (jobs (loop for layer in layers
                     collect (list registry "ns/pkg"
                                   (cl-oci/descriptor:make-descriptor
                                    :media-type "application/vnd.oci.image.layer.v1.tar+gzip"
                                    :digest (cl-oci/digest:compute-digest layer)
                                    :size (length layer)))))
         (batches (list nil))
         (singles (list nil))
         (batch-name 'cl-oci-client/registry:registry-request-batch)
         (single-name 'cl-oci-client/registry:registry-request)
         (real-batch (fdefinition batch-name))
         (real-single (fdefinition single-name)))
    (flet ((layer-at (path)
             (loop for layer in layers
                   for job in jobs
                   when (search (cl-oci/digest:format-digest
                                 (cl-oci/descriptor:descriptor-digest (third job)))
                                path)
                     return layer)))
      (unwind-protect
           (progn
             (setf (fdefinition batch-name)
                   (lambda (requests &rest keys)
                     (declare (ignore keys))
                     (push (mapcar #'third requests) (car batches))
                     (loop for request in requests
                           collect (let ((served (funcall serve (layer-at (third request)))))
                                     (if (typep served 'condition)
                                         served
                                         (list served 200 (make-hash-table :test 'equal))))))
                   (fdefinition single-name)
                   (lambda (registry method path &rest keys)
                     (declare (ignore registry method keys))
                     (push path (car singles))
                     (values (layer-at path) 200 (make-hash-table :test 'equal))))
             (let ((cl-repository-client/installer::*systems-root*
                     (merge-pathnames "systems/" store))
                   (cl-oci-client/pull:*pull-cache* (make-hash-table :test 'equal)))
               (funcall fn jobs batches singles)))
        (setf (fdefinition batch-name) real-batch
              (fdefinition single-name) real-single)
        (uiop:delete-directory-tree store :validate t :if-does-not-exist :ignore)))))

(defun %text-layer (name text)
  (gzip-stored (make-tar-bytes name (ascii-octets text))))

(defun %numbered-layers (count)
  (loop for i below count
        collect (%text-layer (format nil "f~d.txt" i) (format nil "content ~d" i))))

(defun %take-layers (jobs dir)
  "Extract the layers of JOBS into DIR as an install does. Returns what each
   was handed over as: :octets or :file."
  (loop for (registry repository descriptor) in jobs
        collect (cl-repository-client/installer::call-with-verified-layer
                 registry repository descriptor
                 (lambda (data)
                   (cl-repository-client/installer:extract-layer-stripping-prefix data dir "")
                   (if (pathnamep data) :file :octets)))))

(deftest issue-579-queued-layers-come-in-one-batch
  "cl-repository#579: 70 layers pulled one after another, a registry round
   trip each, took 25 s of a 121 s install. The layers a run of installs
   will pull are queued; the first one asked for brings the next with it."
  (let ((dir (%scratch-dir "queue-target")))
    (unwind-protect
         (call-with-queued-layers
          (%numbered-layers 3)
          (lambda (jobs batches singles)
            (let ((asked 0))
              (cl-repository-client/installer:call-with-layer-queue
               (lambda () (incf asked) jobs)
               (lambda ()
                 (ok (zerop asked) "the jobs are not asked for before a layer is")
                 (ok (equal '(:octets :octets :octets) (%take-layers jobs dir)))))
              (ok (= 1 asked) "the jobs are asked for once")
              (ok (equal '(3) (mapcar #'length (car batches))) "one batch of three")
              (ok (null (car singles)) "no layer on its own")
              (ok (equalp (ascii-octets "content 2")
                          (%file-octets (merge-pathnames "f2.txt" dir)))
                  "the content")
              (ok (zerop (hash-table-count cl-oci-client/pull:*pull-cache*))
                  "no layer is kept"))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-579-a-window-bounds-the-layers-pulled-ahead
  (let ((dir (%scratch-dir "queue-target"))
        (layers (%numbered-layers 5)))
    (unwind-protect
         (call-with-queued-layers
          layers
          (lambda (jobs batches singles)
            (let ((cl-repository-client/installer::*layer-window* 2))
              (cl-repository-client/installer:call-with-layer-queue
               (lambda () jobs) (lambda () (%take-layers jobs dir))))
            (ok (equal '(2 2 1) (reverse (mapcar #'length (car batches))))
                "two layers a window")
            (setf (car batches) nil)
            (let ((cl-repository-client/installer::*layer-window-octets*
                    (1+ (length (first layers)))))
              (cl-repository-client/installer:call-with-layer-queue
               (lambda () jobs) (lambda () (%take-layers jobs dir))))
            (ok (equal '(1 1 1 1 1) (mapcar #'length (car batches)))
                "a window holds the octets allowed, one layer at least")
            (ok (null (car singles)))
            (setf (car batches) nil)
            (cl-repository-client/installer:call-with-layer-queue
             (lambda () jobs)
             (lambda ()
               (%take-layers (list (first jobs)) dir)))
            (ok (equal '(5) (mapcar #'length (car batches))))
            (ok (zerop (hash-table-count cl-oci-client/pull:*pull-cache*))
                "layers pulled and not taken are dropped")
            (setf (car batches) nil)
            (cl-repository-client/installer:call-with-layer-queue
             (lambda () (list (first jobs)))
             (lambda ()
               (ok (equal '(:file) (%take-layers (list (first jobs)) dir)))))
            (ok (null (car batches)) "one layer is no queue")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-579-a-large-layer-is-not-queued
  "A queued layer is held in the heap. One over *QUEUED-LAYER-MAX* goes to a
   file when its install asks for it, as before (#526)."
  (let* ((dir (%scratch-dir "queue-target"))
         (big (%text-layer "big.txt" (make-string 600 :initial-element #\b)))
         (layers (list (%text-layer "a.txt" "a") big (%text-layer "c.txt" "c"))))
    (unwind-protect
         (call-with-queued-layers
          layers
          (lambda (jobs batches singles)
            (let ((cl-repository-client/installer::*queued-layer-max* (1- (length big))))
              (ok (< (length (first layers)) (length big)))
              (cl-repository-client/installer:call-with-layer-queue
               (lambda () jobs)
               (lambda ()
                 (ok (equal '(:octets :file :octets) (%take-layers jobs dir))))))
            (ok (equal '(2) (mapcar #'length (car batches))) "the two small ones together")
            (ok (= 1 (length (car singles))) "the large one on its own")
            (ok (= 600 (length (%file-octets (merge-pathnames "big.txt" dir)))))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-579-a-queued-layer-that-does-not-match-is-not-extracted
  (call-with-queued-layers
   (%numbered-layers 2)
   (lambda (jobs batches singles)
     (declare (ignore batches singles))
     (let ((called nil))
       (cl-repository-client/installer:call-with-layer-queue
        (lambda () jobs)
        (lambda ()
          (destructuring-bind (registry repository descriptor) (first jobs)
            (ok (signals (cl-repository-client/installer::call-with-verified-layer
                          registry repository descriptor
                          (lambda (data) (declare (ignore data)) (setf called t)))
                         'cl-oci/conditions:oci-digest-mismatch)))))
       (ng called "nothing extracted")))
   :serve #'reverse))

(deftest issue-579-a-queued-layer-whose-request-failed-is-pulled-on-its-own
  (let* ((dir (%scratch-dir "queue-target"))
         (layers (%numbered-layers 2)))
    (unwind-protect
         (call-with-queued-layers
          layers
          (lambda (jobs batches singles)
            (cl-repository-client/installer:call-with-layer-queue
             (lambda () jobs)
             (lambda ()
               (ok (equal '(:octets :file) (%take-layers jobs dir)))))
            (ok (equal '(2) (mapcar #'length (car batches))))
            (ok (= 1 (length (car singles))) "asked again, with the retries of a single pull")
            (ok (equalp (ascii-octets "content 1")
                        (%file-octets (merge-pathnames "f1.txt" dir)))))
          :serve (lambda (layer)
                   (if (eq layer (second layers))
                       (make-condition 'simple-error :format-control "no answer")
                       layer)))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-579-a-batch-that-fails-leaves-each-layer-to-its-own-pull
  (let* ((dir (%scratch-dir "queue-target"))
         (layers (%numbered-layers 3)))
    (unwind-protect
         (call-with-queued-layers
          layers
          (lambda (jobs batches singles)
            (cl-repository-client/installer:call-with-layer-queue
             (lambda () jobs)
             (lambda ()
               (ok (equal '(:file :file :file) (%take-layers jobs dir)))))
            (ok (= 1 (length (car batches))) "no second batch after the failed one")
            (ok (= 3 (length (car singles))))
            (ok (equalp (ascii-octets "content 2")
                        (%file-octets (merge-pathnames "f2.txt" dir)))))
          :serve (lambda (layer)
                   (declare (ignore layer))
                   (error "the batch failed")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest issue-579-digests-are-noted-as-files-are-written
  "cl-repository#579: the file manifest read back each of the 2638 files an
   install had just written, 6 s. The digest is computed as a file is
   written and the manifest takes it from there."
  (let* ((dir (%scratch-dir "digest-target"))
         (path (merge-pathnames "sub/a.txt" dir)))
    (flet ((written (path) (cl-repository-client/installer::written-digest path))
           (digest-of (text)
             (cl-oci/digest:format-digest (cl-oci/digest:compute-digest (ascii-octets text)))))
      (unwind-protect
           (progn
             (let ((cl-repository-client/installer::*written-digests*
                     (make-hash-table :test 'equalp)))
               (cl-repository-client/installer:extract-layer-stripping-prefix
                (%text-layer "sub/a.txt" "alpha") dir "")
               (ok (equal (digest-of "alpha") (written path)) "noted")
               (ok (equal (written path)
                          (cl-oci/digest:format-digest (cl-oci/digest:compute-file-digest path)))
                   "and it is the file's")
               (ok (null (written (merge-pathnames "sub/b.txt" dir))) "nothing for another file")
               (cl-repository-client/installer:extract-layer-stripping-prefix
                (%text-layer "sub/a.txt" "beta") dir "")
               (ok (equal (digest-of "beta") (written path)) "written again: the later digest")
               (with-open-file (out (merge-pathnames "c.txt" dir) :direction :output)
                 (write-string "gamma" out))
               (let ((entries (cl-repository-client/integrity:record-file-manifest
                               dir :known-digest #'written)))
                 (ok (equal (digest-of "beta") (cdr (assoc "sub/a.txt" entries :test #'string=))))
                 (ok (equal (digest-of "gamma") (cdr (assoc "c.txt" entries :test #'string=)))
                     "a file not written by the extraction is read")
                 (ok (equal entries (cl-repository-client/integrity:record-file-manifest dir))
                     "the manifest is the one reading every file gives"))
               ;; two names that differ in case only are one file where the
               ;; file system ignores case: neither digest is used
               (cl-repository-client/installer::note-written-digest
                (merge-pathnames "X.TXT" dir) "sha256:1")
               (cl-repository-client/installer::note-written-digest
                (merge-pathnames "x.txt" dir) "sha256:2")
               (ok (null (written (merge-pathnames "X.TXT" dir))))
               (ok (null (written (merge-pathnames "x.txt" dir)))))
             (ok (null (written path)) "nothing is noted outside an install"))
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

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
