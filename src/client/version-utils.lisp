(defpackage :cl-repository-client/version-utils
  (:use :cl)
  (:export #:version<
           #:select-preferred-version))
(in-package :cl-repository-client/version-utils)

(defun split-version-segments (value)
  "Split VALUE into alphanumeric segments."
  (let ((segments nil)
        (start nil))
    (labels ((emit (end)
               (when start
                 (push (subseq value start end) segments)
                 (setf start nil)))
             (alnum-p (ch)
               (or (alpha-char-p ch) (digit-char-p ch))))
      (loop for idx from 0 below (length value)
            for ch = (char value idx)
            do (if (alnum-p ch)
                   (unless start (setf start idx))
                   (emit idx)))
      (emit (length value)))
    (nreverse segments)))

(defun segment-key (segment)
  "Build sortable key for SEGMENT.
Numeric segments sort after alpha segments and by integer value."
  (if (every #'digit-char-p segment)
      (list 1 (parse-integer segment))
      (list 0 (string-downcase segment))))

(defun segment< (ka kb)
  "Whether segment key KA (SEGMENT-KEY) sorts before KB: by kind first,
   then numbers by value and words by STRING<."
  (if (/= (first ka) (first kb))
      (< (first ka) (first kb))
      (if (= (first ka) 1)
          (< (second ka) (second kb))
          (and (string< (second ka) (second kb)) t))))

(defun compare-segments (left right)
  "Return -1, 0, 1 for LEFT vs RIGHT segment list. All shared segments
   equal: the shorter version sorts first."
  (let* ((ka (mapcar #'segment-key left))
         (kb (mapcar #'segment-key right))
         (at (mismatch ka kb :test #'equal)))
    (cond ((null at) 0)
          ((>= at (length ka)) -1)
          ((>= at (length kb)) 1)
          ((segment< (nth at ka) (nth at kb)) -1)
          (t 1))))

(defun version< (left right)
  "Return T when LEFT should be ordered before RIGHT.
   latest, what a package whose .asd has no :version used to install as, is
   older than any version: next to cl+ssl/latest/ a cl+ssl/<commit>/ install
   is preferred, and the latest one is resolved again (#216). By segments it
   sorted after a commit starting with a lower letter (d7a92f9…)."
  (let ((left-latest (string-equal left "latest"))
        (right-latest (string-equal right "latest")))
    (cond ((or left-latest right-latest) (and left-latest (not right-latest)))
          (t (< (compare-segments (split-version-segments left)
                                  (split-version-segments right))
                0)))))

(defun select-preferred-version (versions)
  "Choose the best/latest version from VERSIONS."
  (when versions
    (car (last (sort (copy-list versions) #'version<)))))
