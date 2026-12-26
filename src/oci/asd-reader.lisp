;;;; The one reader for .asd files (#616, #617): system names, versions,
;;;; dependencies, and where a value sits in the text so an edit can replace it
;;;; and keep every other byte.
;;;;
;;;; An .asd is third-party code. Nothing here evaluates it: a #. form reads as
;;;; NIL. The Lisp reader itself, with *READ-SUPPRESS*, finds where a form ends,
;;;; so all of its syntax counts (#.(...), #p"...", |a b|, nested #| |#), and
;;;; one option the image cannot read (an unknown package) does not hide the
;;;; others. #+ and #- mean here what they mean to the Lisp that runs this.
;;;;
;;;; Uses CL and UIOP only: .github/actions/ci/ci-lib.lisp loads this file on its
;;;; own, before any client. UIOP:DEFINE-PACKAGE and no DEFSTRUCT, because the
;;;; client may then load its own copy over it.

(uiop:define-package :cl-oci/asd-reader
  (:use :cl)
  (:export #:asd-read-error
           #:asd-read-error-file
           #:asd-read-error-line
           #:asd-read-error-detail
           ;; as data
           #:asd-defsystem-forms
           #:asd-defsystem-form
           #:defsystem-form-name
           #:directory-defsystem-forms
           ;; as text, for edits
           #:read-asd-source
           #:write-asd-source
           #:asd-source-file
           #:asd-source-text
           #:find-system-entry
           #:system-entry-element
           #:system-entry-name-end
           #:element-start
           #:element-end
           #:element-conditional-p
           #:element-text
           #:element-value
           #:list-elements
           #:plist-option))

(in-package :cl-oci/asd-reader)

(define-condition asd-read-error (error)
  ((file :initarg :file :reader asd-read-error-file)
   (line :initarg :line :initform nil :reader asd-read-error-line)
   (detail :initarg :detail :reader asd-read-error-detail))
  (:report (lambda (c s)
             (format s "cannot read ~A~@[, line ~D~]: ~A"
                     (uiop:native-namestring (asd-read-error-file c))
                     (asd-read-error-line c) (asd-read-error-detail c))))
  (:documentation "An .asd that is not readable Lisp, or whose system has no literal name."))

;;; Text

(defclass asd-source ()
  ((file :initarg :file :reader asd-source-file)
   (text :initarg :text :reader asd-source-text)
   (external-format :initarg :external-format :reader asd-source-external-format))
  (:documentation "The text of an .asd, with the encoding that writes it back unchanged."))

(defun read-asd-source (file)
  "The ASD-SOURCE of FILE. Text that is not UTF-8 (old author names) is taken as
Latin-1, which keeps every octet."
  (flet ((source (format)
           (make-instance 'asd-source
                          :file file :external-format format
                          :text (uiop:read-file-string file :external-format format))))
    (let ((source (handler-case (source :utf-8)
                    (file-error (e) (error e))
                    ;; SBCL signals; CCL and ABCL put in a replacement character
                    (error () nil))))
      (if (and source (not (find (code-char #xFFFD) (asd-source-text source))))
          source
          (source :iso-8859-1)))))

(defun write-asd-source (source start end replacement)
  "Write SOURCE's file with the text from START to END replaced. The rest of the
file is kept as it was, and REPLACEMENT takes its line endings."
  (let* ((text (asd-source-text source))
         (crlf (search (coerce '(#\Return #\Newline) 'string) text)))
    (with-open-file (out (asd-source-file source) :direction :output :if-exists :supersede
                                                  :external-format (asd-source-external-format source))
      (write-string text out :end start)
      (loop for c across replacement
            do (when (and crlf (char= c #\Newline)) (write-char #\Return out))
               (write-char c out))
      (write-string text out :start end))))

(defun problem (source index detail)
  (make-condition 'asd-read-error
                  :file (asd-source-file source)
                  :line (1+ (count #\Newline (asd-source-text source) :end index))
                  :detail detail))

;;; Syntax

(defvar *computed* nil "Set to T when a #. form is read.")

(defun skip-read-time-form (stream subchar arg)
  "#. in an .asd: read the next form with *READ-SUPPRESS* (no symbol is interned,
no package looked up) and return NIL."
  (declare (ignore subchar arg))
  (let ((*read-suppress* t))
    (read stream t nil t))
  (setf *computed* t)
  nil)

(defvar *asd-readtable*
  (let ((readtable (copy-readtable nil)))
    (set-dispatch-macro-character #\# #\. #'skip-read-time-form readtable)
    readtable)
  "The standard readtable, but #. reads as NIL.")

(defvar *scratch-package* nil "Where the symbols of an .asd are interned.")

(defun call-with-asd-syntax (thunk)
  (if *scratch-package*
      (funcall thunk)
      (let ((*scratch-package* (make-package (gensym "ASD-") :use '(:cl))))
        (unwind-protect
             (with-standard-io-syntax
               (let ((*read-eval* nil)
                     (*readtable* *asd-readtable*)
                     (*package* *scratch-package*))
                 (funcall thunk)))
          (delete-package *scratch-package*)))))

(defmacro with-asd-syntax (() &body body)
  `(call-with-asd-syntax (lambda () ,@body)))

(defun form-end (source start)
  "The index after the form at START."
  (handler-case
      (with-asd-syntax ()
        (let ((*read-suppress* t))
          (nth-value 1 (read-from-string (asd-source-text source) t nil
                                         :start start :preserve-whitespace t))))
    (end-of-file () (error (problem source start "the form that starts here has no end")))
    (error (e)
      (let ((report (princ-to-string e)))
        (error (problem source start (subseq report 0 (position #\Newline report))))))))

(defun looking-at-p (text index prefix)
  (let ((end (+ index (length prefix))))
    (and (<= end (length text)) (string= prefix text :start2 index :end2 end))))

(defun block-comment-end (source start)
  (let ((text (asd-source-text source)) (depth 0) (i start))
    (loop
      (cond ((>= i (length text)) (error (problem source start "unclosed #|")))
            ((looking-at-p text i "#|") (incf depth) (incf i 2))
            ((looking-at-p text i "|#")
             (decf depth) (incf i 2)
             (when (zerop depth) (return i)))
            (t (incf i))))))

(defun skip-blank (source i)
  "The index after the whitespace and comments at I."
  (let ((text (asd-source-text source)))
    (loop
      (cond ((>= i (length text)) (return i))
            ((member (char text i) '(#\Space #\Tab #\Newline #\Return #\Page)) (incf i))
            ((char= (char text i) #\;)
             (setf i (or (position #\Newline text :start i) (length text))))
            ((looking-at-p text i "#|") (setf i (block-comment-end source i)))
            (t (return i))))))

;;; Elements: the forms of a list, or of the file, as (start end conditional-p).

(defun element-start (element) (first element))
(defun element-end (element) (second element))
(defun element-conditional-p (element)
  "True when ELEMENT stands after a #+ or #-."
  (third element))

(defun element-text (source element)
  (subseq (asd-source-text source) (element-start element) (element-end element)))

(defun element-value (source element)
  "ELEMENT read as data. The second value is true when that is not all of it: a #.
form reads as NIL, and so does an element with a package this image lacks."
  (let ((*computed* nil))
    (handler-case
        (values (with-asd-syntax ()
                  (read-from-string (asd-source-text source) t nil
                                    :start (element-start element) :end (element-end element)))
                *computed*)
      (error () (values nil t)))))

(defun feature-holds-p (source element sign)
  (handler-case
      (let ((holds (uiop:featurep (with-asd-syntax ()
                                    (let ((*package* (find-package :keyword)))
                                      (read-from-string (element-text source element)))))))
        (if (char= sign #\+) holds (not holds)))
    (error () (error (problem source (element-start element) "bad #+ or #- feature expression")))))

(defun next-element (source i)
  "The next element from I, or NIL at a closing parenthesis or the end of the
text; the elements a false #+ or #- drops before it; the index after both."
  (let ((text (asd-source-text source)) (dropped '()))
    (loop
      (setf i (skip-blank source i))
      (cond ((or (>= i (length text)) (char= (char text i) #\)))
             (return (values nil dropped i)))
            ((or (looking-at-p text i "#+") (looking-at-p text i "#-"))
             (let* ((start (skip-blank source (+ i 2)))
                    (feature (list start (form-end source start)))
                    (holds (feature-holds-p source feature (char text (1+ i)))))
               (multiple-value-bind (element more) (next-element source (element-end feature))
                 (unless element (error (problem source i "nothing after #+ or #-")))
                 (setf element (list (element-start element) (element-end element) t)
                       dropped (append more dropped)
                       i (element-end element))
                 (when holds (return (values element dropped i)))
                 (push element dropped))))
            (t (let ((end (form-end source i)))
                 (return (values (list i end nil) dropped end))))))))

(defun elements-from (source i)
  "The elements from I on, the dropped ones, and the index where they stop."
  (let ((elements '()) (dropped '()))
    (loop
      (multiple-value-bind (element more next) (next-element source i)
        (setf dropped (append more dropped) i next)
        (if element
            (push element elements)
            (return (values (nreverse elements) dropped i)))))))

(defun list-elements (source element)
  "The elements of the list ELEMENT and, as second value, the ones a #+ or #-
drops here. NIL when ELEMENT is no list."
  (when (char= #\( (char (asd-source-text source) (element-start element)))
    (elements-from source (1+ (element-start element)))))

(defun plist-option (source element key &key (skip 0))
  "The value element of KEY (\":version\") in the property list ELEMENT, after SKIP
elements; NIL when absent. The second value says why an edit of it is not safe,
or is NIL: another Lisp may read another value, or KEY is there twice."
  (multiple-value-bind (elements dropped) (list-elements source element)
    (flet ((key-p (e) (string-equal key (element-text source e))))
      (let* ((hits (loop for (k v) on (nthcdr skip elements) by #'cddr
                         when (and v (key-p k)) collect (cons k v)))
             (k (car (first hits)))
             (v (cdr (first hits))))
        (values v
                (cond ((rest hits) "is there twice")
                      ((or (some #'key-p dropped)
                           (and k (or (element-conditional-p k) (element-conditional-p v)
                                      (some (lambda (d)
                                              (< (element-start k) (element-start d) (element-start v)))
                                            dropped))))
                       "depends on a #+ or #-")))))))

;;; Systems: (element name name-end), NAME as the defsystem form has it.

(defun system-entry-element (entry) (first entry))
(defun system-entry-name-end (entry) (third entry))

(defun literal-name-p (name)
  (or (stringp name) (and name (symbolp name))))

(defun system-entries (source)
  "An entry for every top-level defsystem form, under any package prefix."
  (multiple-value-bind (elements dropped end) (elements-from source 0)
    (declare (ignore dropped))
    (when (< end (length (asd-source-text source)))
      (error (problem source end "a ) too many")))
    (loop for element in elements
          for (head name) = (list-elements source element)
          when (and head (defsystem-token-p (element-text source head)))
            collect (list element (and name (element-value source name))
                          (element-end (or name head))))))

(defun defsystem-token-p (token)
  (string-equal "defsystem" token :start2 (1+ (or (position #\: token :from-end t) -1))))

(defun find-system-entry (source name)
  "The entry of the system NAME, or NIL."
  (find-if (lambda (entry)
             (and (literal-name-p (second entry)) (string-equal name (second entry))))
           (system-entries source)))

;;; Data

(defun entry-form (source entry)
  (let ((element (system-entry-element entry)))
    (list* 'defsystem (second entry)
           ;; In one go, for #1= labels shared by options. Option by option when
           ;; the image cannot read one of them.
           (or (cddr (element-value source element))
               (loop for (key value) on (cddr (list-elements source element)) by #'cddr
                     collect (values (element-value source key))
                     collect (and value (values (element-value source value))))))))

(defun defsystem-form-name (form)
  "The system name of a defsystem FORM as a string."
  (let ((name (second form)))
    (if (symbolp name) (string-downcase (symbol-name name)) name)))

(defun asd-defsystem-forms (file)
  "The defsystem forms of FILE as data, nothing evaluated: a #. form is NIL. A
defsystem with no literal name is left out; the second value has an
ASD-READ-ERROR for each. Signals ASD-READ-ERROR when FILE is not readable Lisp."
  (with-asd-syntax ()
    (let ((source (read-asd-source file)) (forms '()) (problems '()))
      (dolist (entry (system-entries source))
        (if (literal-name-p (second entry))
            (push (entry-form source entry) forms)
            (push (problem source (element-start (system-entry-element entry))
                           "the name of this defsystem is not a literal (a #. form is not evaluated)")
                  problems)))
      (values (nreverse forms) (nreverse problems)))))

(defun asd-defsystem-form (file name)
  "The defsystem form of the system NAME in FILE as ASD-DEFSYSTEM-FORMS has it,
or NIL when there is none or FILE cannot be read."
  (ignore-errors
   (with-asd-syntax ()
     (let* ((source (read-asd-source file))
            (entry (find-system-entry source (string name))))
       (and entry (entry-form source entry))))))

(defun directory-defsystem-forms (directory)
  "An alist of file and defsystem forms for the .asd files right in DIRECTORY. The
second value has an ASD-READ-ERROR for each file that cannot be read and each
defsystem with no literal name."
  (let ((files '()) (problems '()))
    (dolist (file (directory (merge-pathnames "*.asd" (uiop:ensure-directory-pathname directory))))
      (handler-case
          (multiple-value-bind (forms unnamed) (asd-defsystem-forms file)
            (push (cons file forms) files)
            (setf problems (append problems unnamed)))
        (asd-read-error (e) (setf problems (append problems (list e))))))
    (values (nreverse files) problems)))
