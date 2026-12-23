;;;; Keep the running client's own systems where they were loaded from.
;;;;
;;;; cl-repo prepends the install tree (systems-root) to the ASDF registry once
;;;; it starts working on a project. A LOAD-SYSTEM inside the client after that
;;;; — http-protocol probing a Content-Encoding backend, the packager loading
;;;; for a publish — can resolve a system the client already runs (http-protocol
;;;; 0.3.9) to an older copy in the install tree (0.3.0) and recompile it over
;;;; the live code. WITH-LOADED-SYSTEMS-PINNED makes every loaded system resolve
;;;; to the .asd it was loaded from while BODY runs; systems not yet loaded
;;;; resolve as usual.
;;;;
;;;; When the registry offers a newer version of a pinned system (a project
;;;; locks http-protocol 0.3.11, the client runs 0.3.10) the loaded copy still
;;;; wins, and LOADED-SYSTEM-SHADOWS-NEWER is warned once per system so the
;;;; project's code does not silently run against the older one. A scope
;;;; that only prepares another image (the sync before `cl-repo test`, `run`
;;;; or `ros`, whose fresh image loads the newer copy) passes
;;;; :WARN-SHADOWING NIL (cl-repository#169).

(defpackage :cl-oci-client/pin
  (:use :cl)
  (:export #:with-loaded-systems-pinned
           #:loaded-system-files
           #:pinned-system-p
           #:unpin-system
           #:loaded-system-shadows-newer
           #:shadowed-system-name
           #:shadowed-loaded-version
           #:shadowed-newer-version
           #:shadowed-newer-file
           #:pinned-system-lacks-secondary
           #:install-search-after-pin
           #:asd-data-readtable
           #:asd-defsystem-form))
(in-package :cl-oci-client/pin)

(defvar *pinned* nil
  "While pinned: hash table of loaded system name → its .asd pathname.")

(defun under-any-p (file directories)
  (some (lambda (dir)
          (uiop:subpathp (or (probe-file file) file)
                         (uiop:ensure-directory-pathname (or (probe-file dir) dir))))
        directories))

(defun defined-system-names (directories)
  "Primary names of the .asd files under DIRECTORIES (a project checkout).
   Dot-directories (.git, .qlot, .cl-repository, ...) are not entered: their
   symlinks lead to other trees, and DIRECTORY returns truenames, so a path
   filter afterwards saw ~/.cache/qlot/... and took cl+ssl, usocket and the
   rest of a qlot tree for the checkout's own systems."
  (let ((names (make-hash-table :test #'equal)))
    (dolist (dir directories names)
      (ignore-errors
       (uiop:collect-sub*directories
        (uiop:ensure-directory-pathname dir)
        (constantly t)
        (lambda (sub)
          (let ((leaf (car (last (pathname-directory sub)))))
            (not (and (stringp leaf) (plusp (length leaf)) (char= (char leaf 0) #\.)))))
        (lambda (sub)
          (dolist (asd (uiop:directory-files sub "*.asd"))
            (setf (gethash (string-downcase (pathname-name asd)) names) t))))))))

(defun loaded-system-files (&key except keep)
  "Hash table of every loaded system's name → the .asd it was loaded from,
   leaving out systems whose .asd lies under one of the EXCEPT directories and
   systems those directories define unless listed in KEEP: testing a checkout of a system the client
   itself runs (http-backend-async) must load the checkout, not the client's copy."
  (let ((table (make-hash-table :test #'equal))
        (defined (defined-system-names except)))
    (dolist (name (asdf:already-loaded-systems) table)
      (let* ((sys (asdf:registered-system name))
             (file (and sys (asdf:system-source-file sys))))
        (when (and file
                   (not (under-any-p file except))
                   (or (member (asdf:primary-system-name name) keep :test #'string-equal)
                       (not (gethash (asdf:primary-system-name name) defined))))
          (setf (gethash name table) file))))))

(defvar *checked* nil
  "While pinned: names already compared against the rest of the registry.")

(defvar *warn-shadowing* t
  "While pinned: whether a pinned system the registry has newer warns
   LOADED-SYSTEM-SHADOWS-NEWER. NIL in a scope whose work runs in another
   image: a sync for the fresh image of `cl-repo test`, `run` or `ros`, which
   loads the newer copy (cl-repository#169).")

(define-condition loaded-system-shadows-newer (warning)
  ((name :initarg :name :reader shadowed-system-name)
   (loaded-version :initarg :loaded-version :reader shadowed-loaded-version)
   (loaded-file :initarg :loaded-file :reader shadowed-loaded-file)
   (newer-version :initarg :newer-version :reader shadowed-newer-version)
   (newer-file :initarg :newer-file :reader shadowed-newer-file))
  (:report (lambda (c s)
             (format s "cl-repo: ~A ~A stays loaded from ~A; the registry also has ~A at ~A, ~
                        which this image will not load. Code that needs ~A runs against the ~
                        older copy: upgrade the client or load the project in a fresh image."
                     (shadowed-system-name c) (shadowed-loaded-version c)
                     (shadowed-loaded-file c) (shadowed-newer-version c)
                     (shadowed-newer-file c) (shadowed-newer-version c)))))

(defun %skip-read-time-form (stream subchar arg)
  "#. reader macro of ASD-DATA-READTABLE: read the next form with
   *READ-SUPPRESS* (no symbol is interned, no package looked up) and return NIL."
  (declare (ignore subchar arg))
  (let ((*read-suppress* t))
    (read stream t nil t))
  nil)

(defun asd-data-readtable ()
  "A standard readtable in which #. reads as NIL. An .asd is read here as data
   (its :version, :depends-on, secondary systems), and *READ-EVAL* NIL alone
   stops at the first #.: event-backend-libuv 0.2.4 starts with one that makes
   a stub CFFI-GROVEL package and picks its :components with another, so no
   DEFSYSTEM form was found in it and the client's own pinned 0.2.3 decided a
   (:version \"event-backend-libuv\" \"0.2.4\") floor (cl-repository#220).
   Shared by the client (dep-satisfy) and LOADED-SYSTEM-SHADOWS-NEWER (#232)."
  (let ((readtable (copy-readtable nil)))
    (set-dispatch-macro-character #\# #\. #'%skip-read-time-form readtable)
    readtable))

(defun asd-defsystem-form (file name)
  "The DEFSYSTEM form for system NAME in FILE, read without evaluating
   anything (a scratch package, ASD-DATA-READTABLE: each #. form reads as NIL),
   or NIL when none can be read."
  (let ((*read-eval* nil)
        (*readtable* (asd-data-readtable))
        (*package* (make-package (gensym "DEFSYSTEM-ASD-") :use '(:cl))))
    (unwind-protect
        (ignore-errors
          (with-open-file (in file :external-format :utf-8)
            (loop for form = (read in nil in)
                  until (eq form in)
                  when (and (consp form) (symbolp (first form))
                            (string= "DEFSYSTEM" (symbol-name (first form)))
                            (or (stringp (second form)) (symbolp (second form)))
                            (string-equal name (string (second form))))
                    return form)))
      (delete-package *package*))))

(defun asd-literal-version (file name)
  "The literal :VERSION string of system NAME's DEFSYSTEM in FILE, read without
   evaluating anything (ASD-DEFSYSTEM-FORM: a #. form reads as NIL and the rest
   of the file is still read, cl-repository#232), or NIL (no such form, a
   computed version, or a read error)."
  (let ((version (getf (cddr (asd-defsystem-form file name)) :version)))
    (and (stringp version) version)))

(defun unpinned-system-file (name)
  "The .asd NAME would resolve to without the pin."
  (dolist (fn asdf:*system-definition-search-functions*)
    (unless (eq fn 'pinned-system-search)
      (let ((found (ignore-errors (funcall fn name))))
        (when (pathnamep found) (return found))))))

(defun check-shadowing (name loaded-file)
  "Warn once per pin scope when the registry has a newer NAME than the loaded one."
  (unless (gethash name *checked*)
    (setf (gethash name *checked*) t)
    (let* ((sys (asdf:registered-system name))
           (loaded (and sys (asdf:component-version sys)))
           (other (unpinned-system-file name))
           (newer (and loaded other
                       (not (uiop:pathname-equal (truename other) (truename loaded-file)))
                       (asd-literal-version other name))))
      (when (and newer
                 (uiop:parse-version loaded nil) (uiop:parse-version newer nil)
                 (uiop:version< loaded newer))
        (warn 'loaded-system-shadows-newer
              :name name :loaded-version loaded :loaded-file loaded-file
              :newer-version newer :newer-file other)))))

(defun pinned-system-search (name)
  "ASDF search function: the .asd a pinned NAME was loaded from."
  (when *pinned*
    (let ((file (gethash name *pinned*)))
      (when (and file *warn-shadowing*)
        (ignore-errors (check-shadowing name file)))
      file)))

(pushnew 'pinned-system-search asdf:*system-definition-search-functions*)

(defun install-search-after-pin (fn)
  "Put the search function FN first among ASDF's search functions, but after
   PINNED-SYSTEM-SEARCH when that is there: a pinned system resolves to the
   .asd it was loaded from before any other mapping is asked (#233). Before,
   REFRESH-OWN-COPIES put OWN-COPY-SEARCH in front of the pin, and a pinned
   primary that *OWN-COPIES* mapped elsewhere was reloaded from that file."
  (let* ((others (remove fn asdf:*system-definition-search-functions*))
         (pin (member 'pinned-system-search others)))
    (setf asdf:*system-definition-search-functions*
          (if pin
              (append (ldiff others (rest pin)) (list fn) (rest pin))
              (cons fn others)))))

(defun pinned-system-p (name)
  "True while NAME is pinned: loaded in this image and outside the checkout."
  (and *pinned* (nth-value 1 (gethash (string-downcase (string name)) *pinned*))))

;;; Secondary systems of a pinned system (cl-repository#208). ASDF finds
;;; "foo/bar" by searching for it, and a search function can only answer
;;; with a system, a pathname, or NIL to let the next one try. For a name the
;;; pin has no entry for (foo/bar is not loaded) the source registry then
;;; answered with an .asd for foo: a newer release, or the pinned file itself.
;;; FIND-SYSTEM loaded it, which registered foo anew: no longer
;;; COMPONENT-LOADED-P while its code runs, and a LOAD-SYSTEM after that
;;; loaded it a second time, which is what the pin is there to prevent. While
;;; pinned, the pinned copy answers for its secondary systems itself, before
;;; any search: one its .asd defines is the registered system, one a
;;; package-inferred primary infers comes from that primary's directory, and
;;; any other is not found.

(define-condition pinned-system-lacks-secondary (asdf:missing-component)
  ((file :initarg :file :initform nil :reader pinned-system-lacks-secondary-file))
  (:documentation "FIND-SYSTEM of a secondary system that the .asd of its
pinned primary system does not define. The image runs that primary and keeps
it loaded, so no other .asd for it is read here.")
  (:report (lambda (c s)
             (let* ((name (asdf/find-component:missing-requires c))
                    (primary (asdf:primary-system-name name)))
               (format s "cl-repo: ~a is not defined by ~a~@[ (~a)~], which this image runs and ~
                          keeps loaded; a release of ~a that defines it is not read here. ~
                          Load the project in a fresh image (cl-repo test, cl-repo run)."
                       name primary (pinned-system-lacks-secondary-file c) primary)))))

(defun pinned-secondary (name)
  "While pinned, the answer for NAME when it is a secondary system of a pinned
   primary: (values system T), SYSTEM NIL when there is none. The second value
   is NIL when the pin does not decide NAME."
  (when *pinned*
    (let ((primary (asdf:primary-system-name name)))
      (when (and (string/= primary name) (pinned-system-p primary))
        (let ((registered (asdf:registered-system name)))
          (cond (registered (values registered t))
                ((typep (asdf:registered-system primary) 'asdf:package-inferred-system)
                 (values (asdf/package-inferred-system:sysdef-package-inferred-system-search name)
                         t))
                (t (values nil t))))))))

(defmethod asdf:find-system :around ((name string) &optional (error-p t))
  (multiple-value-bind (system decided) (pinned-secondary name)
    (cond ((not decided) (call-next-method))
          (system system)
          (error-p
           (error 'pinned-system-lacks-secondary
                  :requires name
                  :file (gethash (asdf:primary-system-name name) *pinned*)))
          (t nil))))

(defun unpin-system (name)
  "Stop pinning NAME (and its secondary systems) for the rest of this pin
   scope, so a newer copy can be found and loaded over the running one."
  (when *pinned*
    (let ((primary (asdf:primary-system-name (string-downcase (string name)))))
      (loop for key in (loop for k being the hash-keys of *pinned* collect k)
            when (string= primary (asdf:primary-system-name key))
              do (remhash key *pinned*)))))

(defun call-with-loaded-systems-pinned (thunk &key except keep (warn-shadowing t))
  (if *pinned*
      (funcall thunk)
      (let ((*pinned* (loaded-system-files :except except :keep keep))
            (*checked* (make-hash-table :test #'equal))
            (*warn-shadowing* warn-shadowing))
        (funcall thunk))))

(defmacro with-loaded-systems-pinned ((&key except keep (warn-shadowing t)) &body body)
  "Run BODY with every loaded system resolving to the .asd it was loaded from.
   Systems under the EXCEPT directories (a project checkout) are not pinned.
   KEEP lists primary names whose external copies must stay loaded even
   when the checkout defines them, to preserve native state during sync.
   WARN-SHADOWING NIL: no LOADED-SYSTEM-SHADOWS-NEWER, for a scope that only
   prepares another image (*WARN-SHADOWING*). A nested scope is the outer
   one, with its setting."
  `(call-with-loaded-systems-pinned (lambda () ,@body) :except ,except :keep ,keep
                                                       :warn-shadowing ,warn-shadowing))
