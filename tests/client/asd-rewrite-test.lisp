(defpackage :cl-repository-client/tests/asd-rewrite-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture)
  (:import-from :cl-repository-test-support/fixtures #:scratch-directory)
  (:import-from :cl-repository-client/asd-rewrite #:cmd-add-overlay #:read-system-overlays))
(in-package :cl-repository-client/tests/asd-rewrite-test)

(defun read-forms (path)
  (with-open-file (in path)
    (let ((*read-eval* nil))
      (loop for form = (read in nil :eof) until (eq form :eof) collect form))))

(deftest add-overlay-edits-asd-and-replaces-same-key
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-asd-~a/" (get-universal-time))
                                (uiop:temporary-directory))))
         (asd (merge-pathnames "demo.asd" dir)))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (with-open-file (out asd :direction :output :if-exists :supersede)
             (write '(defsystem "demo"
                      :version "1.0.0"
                      :depends-on ("alexandria")
                      :components ((:file "demo")))
                    :stream out :case :downcase))
           (cmd-add-overlay dir :os "linux" :arch "amd64")
           (cmd-add-overlay dir :lisp "ecl")
           (cmd-add-overlay dir :os "linux" :arch "amd64")
           (let* ((form (first (read-forms asd)))
                  (overlays (read-system-overlays dir :system "demo")))
             (ok (equal (getf (cddr form) :depends-on) '("alexandria")))
             (ok (= (length overlays) 2))
             (let ((linux (find "linux-amd64" overlays :key (lambda (o) (getf o :name)) :test #'string=))
                   (ecl (find "ecl" overlays :key (lambda (o) (getf o :name)) :test #'string=)))
               (ok linux)
               (ok ecl)
               (ok (null (getf (getf ecl :platform) :os)))
               (ok (string= (getf (getf ecl :platform) :lisp) "ecl")))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest add-overlay-preserves-formatting
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-fmt-~a/" (random 100000000))
                                (uiop:temporary-directory))))
         (asd (merge-pathnames "demo.asd" dir))
         (original ";;;; demo.asd — comments and layout must survive
(defsystem \"demo\"
  :version \"1.0.0\"
  #+sbcl :depends-on #+sbcl (\"sb-posix\") ; reader conditional kept
  :components ((:file \"demo\")))

(defsystem \"demo/tests\"
  :depends-on (\"demo\")) ; never gets the overlay
"))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (with-open-file (out asd :direction :output :if-exists :supersede)
             (write-string original out))
           (cmd-add-overlay dir :os "linux" :arch "amd64")
           (let ((text (uiop:read-file-string asd)))
             (ok (search ";;;; demo.asd — comments and layout must survive" text))
             (ok (search "#+sbcl :depends-on #+sbcl (\"sb-posix\") ; reader conditional kept" text))
             (ok (search "(defsystem \"demo/tests\"
  :depends-on (\"demo\")) ; never gets the overlay" text)
                 "the test system is untouched")
             (ok (= 1 (length (read-system-overlays dir :system "demo")))))
           ;; second run edits the :overlays value in place
           (cmd-add-overlay dir :os "darwin" :arch "arm64")
           (let ((text (uiop:read-file-string asd)))
             (ok (= 1 (count-matches ":cl-repo" text)) "one :cl-repo, edited in place")
             (ok (= 2 (length (read-system-overlays dir :system "demo"))))
             (ok (null (read-system-overlays dir :system "demo/tests")))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun count-matches (needle text)
  (loop for start = 0 then (+ at (length needle))
        for at = (search needle text :start2 start)
        while at count t))

(deftest add-overlay-into-existing-cl-repo
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-fmt2-~a/" (random 100000000))
                                (uiop:temporary-directory))))
         (asd (merge-pathnames "demo.asd" dir)))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (with-open-file (out asd :direction :output :if-exists :supersede)
             (write-string "(defsystem \"demo\"
  :properties (:cl-repo (:provides (\"demo\")  ; keep
                         :cffi-libraries (\"libdemo\"))))
" out))
           (cmd-add-overlay dir :os "linux" :arch "amd64")
           (let ((text (uiop:read-file-string asd)))
             (ok (search ":provides (\"demo\")  ; keep" text) "sibling keys and comments kept")
             (ok (= 1 (length (read-system-overlays dir :system "demo"))))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest add-overlay-keeps-the-other-overlays-as-written
  ;; the whole :overlays value was printed again: comments gone, #. read as NIL
  (with-fixture (dir scratch-directory)
    (let ((asd (merge-pathnames "demo.asd" dir))
          (kept "(:name \"cuda\" ; by hand
                  :platform (:os \"linux\") :files #.(error \"ran\"))"))
      (flet ((put (text)
               (with-open-file (out asd :direction :output :if-exists :supersede)
                 (write-string text out))))
        (put (format nil "(defsystem \"demo\" :author #.(error \"ran\")
  :properties (:cl-repo (:overlays (~a))))
" kept))
        (cmd-add-overlay dir :os "linux" :arch "amd64")
        (cmd-add-overlay dir :os "linux" :arch "amd64")
        (ok (search kept (uiop:read-file-string asd)))
        (ok (equal '("cuda" "linux-amd64")
                   (mapcar (lambda (o) (getf o :name)) (read-system-overlays dir :system "demo"))))
        (dolist (properties '("#.(error \"ran\")" "((:cl-repo (:overlays ())))"
                              "(:cl-repo #.(error \"ran\"))" "(:cl-repo (#+(or) :overlays #+(or) ()))"
                              "(:cl-repo (:overlays ((:name #.(error \"ran\")))))"))
          (let ((text (format nil "(defsystem \"demo\" :properties ~a)" properties)))
            (put text)
            (ok (signals (cmd-add-overlay dir :os "linux" :arch "amd64")) properties)
            (ok (string= text (uiop:read-file-string asd)) "file untouched")))))))

(deftest asd-defsystem-depends-on-reads-without-loading
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-dsd-~a/" (random 1000000))
                                (uiop:temporary-directory))))
         (asd (merge-pathnames "demo.asd" dir))
         (evil (merge-pathnames "evil.asd" dir)))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (with-open-file (out asd :direction :output :if-exists :supersede)
             (format out "(defsystem \"demo\"~%  :defsystem-depends-on (\"asdf-native\" :cffi-grovel (:version \"foo-ext\" \"1.0\"))~%  :components ((:native-library \"demo\")))~%")
             (format out "(defsystem \"demo/tests\" :defsystem-depends-on (\"asdf-native\") :depends-on (\"demo\"))~%"))
           (with-open-file (out evil :direction :output :if-exists :supersede)
             (format out "(defsystem \"evil\" :defsystem-depends-on (#.(error \"evaluated\")))~%"))
           (ok (equal (cl-repository-client/asd-rewrite:asd-defsystem-depends-on asd)
                      '("asdf-native" "cffi-grovel" "foo-ext"))
               "strings, symbols and (:version …), deduplicated across defsystems")
           (ok (null (cl-repository-client/asd-rewrite:asd-defsystem-depends-on evil))
               "#. is not evaluated; the file is skipped"))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest asd-defsystem-depends-on-survives-read-eval-elsewhere
  ;; cl-stack-icu / event-backend-libuv pick a grovel layout with #. — the whole
  ;; file can't be read with *read-eval* nil, but its :defsystem-depends-on can.
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "cl-repo-dsd2-~a/" (random 1000000))
                                (uiop:temporary-directory))))
         (asd (merge-pathnames "demo.asd" dir)))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (with-open-file (out asd :direction :output :if-exists :supersede)
             (write-string "#.(progn (error \"must not be evaluated\") nil)
(defsystem \"demo\"
  :defsystem-depends-on (\"cffi-grovel\" (:version \"asdf-native\" \"0.3.0\"))
  :depends-on ((:version :cffi-grovel \"0.24.1\") (:version :other \"1.0\"))
  :components #.(if (probe-file \"grovel.cache\") '((:file \"cached\")) '((:file \"grovel\"))))
" out))
           (multiple-value-bind (names minimums)
               (cl-repository-client/asd-rewrite:asd-defsystem-depends-on asd)
             (ok (equal names '("cffi-grovel" "asdf-native")) "found despite #. elsewhere")
             (ok (equal minimums '(("asdf-native" . "0.3.0") ("cffi-grovel" . "0.24.1"))) "(:version …) minimum returned")))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))
