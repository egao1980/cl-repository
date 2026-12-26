;;;; cl-repository#581: the packager's REMOVE-SOURCE-ROOT deletes a git clone,
;;;; whose objects are read-only files Windows does not delete as they are.
;;;; The function needs UIOP alone, so this reads it out of the source and
;;;; runs without the packager's dependencies: ros -l FILE -q, in the checkout.

(let ((form (with-open-file (in "src/packager/source-adapter.lisp")
              (loop for form = (read in)
                    when (and (consp form) (eq (first form) 'defun)
                              (string-equal (second form) "REMOVE-SOURCE-ROOT"))
                      return form)))
      (root (merge-pathnames (format nil "cl-repo-581-~36r/" (random (expt 36 8) (make-random-state t)))
                             (uiop:temporary-directory)))
      (repo (uiop:native-namestring (uiop:getcwd))))
  (eval form)
  (ensure-directories-exist root)
  (uiop:run-program (list "git" "clone" "--quiet" "--depth" "1" "--no-local" repo
                          (uiop:native-namestring (merge-pathnames "source/" root)))
                    :error-output t)
  (assert (directory (merge-pathnames "source/.git/objects/**/*.*" root)) () "no git objects in the clone")
  (funcall (second form) root)
  (assert (not (uiop:directory-exists-p root)) () "~a is still there" root)
  (format t "~&the clone in ~a is gone~%" root)
  (uiop:quit 0))
