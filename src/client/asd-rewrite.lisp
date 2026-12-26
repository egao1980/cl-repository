(defpackage :cl-repository-client/asd-rewrite
  (:use :cl)
  (:import-from :cl-repository-client/platform-resolver
                #:detect-local-platform #:overlay-key)
  (:import-from :cl-oci/asd-reader
                #:asd-defsystem-forms #:defsystem-form-name
                #:read-asd-source #:write-asd-source #:asd-source-file #:asd-source-text
                #:find-system-entry #:system-entry-element
                #:plist-option #:list-elements #:element-text #:element-value
                #:element-start #:element-end #:element-conditional-p)
  (:export #:cmd-add-overlay
           #:asd-defsystem-depends-on
           #:read-system-overlays
           #:overlay-entry-key))
(in-package :cl-repository-client/asd-rewrite)

(defun %dep-name (dep)
  "Downcased system name of a :defsystem-depends-on entry, or NIL."
  (cond ((stringp dep) (string-downcase dep))
        ((and dep (symbolp dep)) (string-downcase (symbol-name dep)))
        ((and (consp dep) (member (first dep) '(:version :feature) :test #'string-equal))
         (%dep-name (if (string-equal (first dep) :feature) (third dep) (second dep))))
        (t nil)))

(defun %dep-minimum (dep)
  "Minimum version of a (:version name \"1.2\") entry, or NIL."
  (when (and (consp dep) (string-equal (first dep) :version) (stringp (third dep)))
    (third dep)))

(defun asd-defsystem-depends-on (path)
  "System names in every defsystem's :DEFSYSTEM-DEPENDS-ON in the .asd at PATH,
read without evaluating it (ASD-DEFSYSTEM-FORMS). Those systems must be present
before ASDF can load the file, so they can't come from walking a loaded
system. Second value: alist (name . minimum) for (:version name min) entries."
  (flet ((option (form key)
           (let ((value (getf (cddr form) key)))
             (if (listp value) value (list value)))))
    (let* ((forms (asd-defsystem-forms path))
           (deps (loop for form in forms append (option form :defsystem-depends-on)))
           (names (remove-duplicates (remove nil (mapcar #'%dep-name deps))
                                     :test #'string= :from-end t))
           ;; A runtime floor also constrains an extension loaded while
           ;; reading the project. Resolve it before the first LOAD (#400).
           (runtime (when names
                      (loop for form in forms append (option form :depends-on)))))
      (values names
              (loop for d in (append deps runtime)
                    for min = (and (consp d) (eq :version (first d)) (%dep-minimum d))
                    when (and min (member (%dep-name d) names :test #'string=))
                      collect (cons (%dep-name d) min))))))

(defun overlay-entry-key (entry)
  (let ((plat (getf entry :platform)))
    (overlay-key :os (getf plat :os) :arch (getf plat :arch) :lisp (getf plat :lisp))))

(defun resolve-overlay-parts (&key (os nil os-p) (arch nil arch-p) (lisp nil lisp-p))
  "Bare add-overlay is this machine's os and arch.
   Any supplied flag keeps only the supplied parts. NIL means this machine."
  (multiple-value-bind (local-os local-arch local-lisp) (detect-local-platform)
    (cond
      ((not (or os-p arch-p lisp-p))
       (values local-os local-arch nil))
      (t
       (values (cond ((not os-p) nil) ((null os) local-os) (t os))
               (cond ((not arch-p) nil) ((null arch) local-arch) (t arch))
               (cond ((not lisp-p) nil) ((null lisp) local-lisp) (t lisp)))))))

(defun overlay-entry (name os arch lisp)
  (let* ((key (overlay-key :os os :arch arch :lisp lisp))
         (entry-name (or name key))
         (lisp-only (and lisp (null os) (null arch)))
         (grovel (format nil "grovel/~a/" key))
         (lib (format nil "lib/~a/" key))
         (platform (append (when os (list :os os))
                           (when arch (list :arch arch))
                           (when lisp (list :lisp lisp)))))
    (append (list :name entry-name :platform platform)
            (if lisp-only
                (list :layers (list (list :role "cffi-grovel-output" :files (list grovel))))
                (list :native-paths (list lib)
                      :layers (list (list :role "cffi-grovel-output" :files (list grovel))))))))

;;; The .asd is edited as text: only one entry of :overlays changes (or the
;;; missing :properties / :cl-repo / :overlays is inserted), so comments,
;;; reader conditionals, #. forms and layout survive.

(defun print-value-at (value column)
  "VALUE printed readably for an .asd (lower case, ASDF-USER), continuation
lines indented to COLUMN so the result sits where the old value was."
  (let ((printed (let ((*package* (or (find-package :asdf-user) *package*))
                       (*print-case* :downcase)
                       (*print-pretty* t)
                       (*print-right-margin* (max 60 (- 100 column)))
                       (*print-readably* nil))
                   (prin1-to-string value)))
        (pad (make-string column :initial-element #\Space)))
    (with-output-to-string (out)
      (loop for c across printed
            do (write-char c out)
               (when (char= c #\Newline) (write-string pad out))))))

(defun %by-hand (source what why)
  (error "cl-repo: ~a: ~a ~a; edit it by hand" (namestring (asd-source-file source)) what why))

(defun %editable-option (source element key &key (skip 0))
  "The value element of KEY in the plist ELEMENT, or NIL when absent. An error
when the value is no literal list, or another Lisp may read another one."
  (multiple-value-bind (value unsafe) (plist-option source element key :skip skip)
    (when unsafe (%by-hand source key unsafe))
    (when (and value (char/= #\( (char (asd-source-text source) (element-start value))))
      (%by-hand source key (format nil "is ~a, not a list" (element-text source value))))
    value))

(defun %overlay-position (source entries entry)
  "The element of ENTRIES with ENTRY's name and platform, or NIL."
  (let ((found (remove-if-not
                (lambda (element)
                  (dolist (key '(":name" ":platform"))
                    (multiple-value-bind (value unsafe) (plist-option source element key)
                      (when (or unsafe (and value (nth-value 1 (element-value source value))))
                        (%by-hand source key "of an overlay is not literal"))))
                  (let ((existing (element-value source element)))
                    (and (equalp (getf existing :name) (getf entry :name))
                         (equalp (overlay-entry-key existing) (overlay-entry-key entry)))))
                entries)))
    (when (or (rest found) (and found (element-conditional-p (first found))))
      (%by-hand source (format nil "the overlay ~a" (getf entry :name))
                "is there twice or depends on a #+ or #-"))
    (first found)))

(defun write-overlay (source system entry)
  "Put the overlay ENTRY into SYSTEM's :properties :cl-repo :overlays in SOURCE's
file: in place of the overlay with its name and platform, else as the last one."
  (labels ((column (element)
             (let ((start (element-start element)))
               (- start (1+ (or (position #\Newline (asd-source-text source) :end start :from-end t) -1)))))
           (add (element column before value after)
             ;; before the closing paren; on its own line at COLUMN unless the
             ;; list is empty
             (let ((end (1- (element-end element))))
               (write-asd-source source end end
                                 (format nil "~@[~a~]~a~a~a"
                                         (when (list-elements source element)
                                           (format nil "~%~a" (make-string column :initial-element #\Space)))
                                         before
                                         (print-value-at value (+ column (length before)))
                                         after)))))
    (let* ((properties (%editable-option source system ":properties" :skip 2))
           (first-property (and properties (first (list-elements source properties)))))
      (when (and first-property
                 (char= #\( (char (asd-source-text source) (element-start first-property))))
        (%by-hand source ":properties" "is an alist"))
      (let* ((cl-repo (and properties (%editable-option source properties ":cl-repo")))
             (overlays (and cl-repo (%editable-option source cl-repo ":overlays"))))
        (cond (overlays
               (let* ((entries (list-elements source overlays))
                      (old (%overlay-position source entries entry)))
                 (if old
                     (write-asd-source source (element-start old) (element-end old)
                                       (print-value-at entry (column old)))
                     (add overlays (if entries (column (first entries)) (1+ (column overlays)))
                          "" entry ""))))
              (cl-repo (add cl-repo (1+ (column cl-repo)) ":overlays " (list entry) ""))
              (properties (add properties (1+ (column properties)) ":cl-repo (:overlays " (list entry) ")"))
              (t (add system (+ 2 (column system)) ":properties (:cl-repo (:overlays " (list entry) "))")))))))

(defun primary-asd (directory name)
  (let* ((dir (uiop:ensure-directory-pathname directory))
         (files (directory (merge-pathnames "*.asd" dir))))
    (cond
      ((and name (probe-file (merge-pathnames (format nil "~a.asd" name) dir)))
       (merge-pathnames (format nil "~a.asd" name) dir))
      ((= (length files) 1) (first files))
      (name (find name files :key #'pathname-name :test #'string-equal))
      (t (error "cl-repo: expected one .asd in ~a, found ~s" dir (mapcar #'pathname-name files))))))

(defun cmd-add-overlay (directory &key name (os nil os-p) (arch nil arch-p) (lisp nil lisp-p) system)
  "Edit the project .asd. Does not publish.
   Re-running with the same name and key replaces that overlay and leaves the rest.
   Only that overlay of SYSTEM (default: the system named after the .asd)
   changes; the rest of the file is kept as written."
  (multiple-value-bind (os arch lisp)
      (apply #'resolve-overlay-parts
             (append (when os-p (list :os os))
                     (when arch-p (list :arch arch))
                     (when lisp-p (list :lisp lisp))))
    (when (and (null os) (null arch) (null lisp))
      (error "cl-repo: add-overlay needs at least one of os, arch, lisp"))
    (let* ((path (primary-asd directory (or system name)))
           (system-name (string-downcase (or system (pathname-name path))))
           (source (read-asd-source path))
           (found (or (find-system-entry source system-name)
                      (error "cl-repo: no (defsystem ~s ...) in ~a" system-name path)))
           (entry (overlay-entry name os arch lisp)))
      (write-overlay source (system-entry-element found) entry)
      (values path (getf entry :name) (overlay-entry-key entry)))))

(defun read-system-overlays (directory &key system)
  (let* ((path (primary-asd directory system))
         (form (find (or system (pathname-name path)) (asd-defsystem-forms path)
                     :key #'defsystem-form-name :test #'string-equal)))
    (getf (getf (getf (cddr form) :properties) :cl-repo) :overlays)))
