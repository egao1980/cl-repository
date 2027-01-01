;;;; The Miser half of `cl-repo bundle --target` (#657): runs on the target's
;;;; VM, loads the system and saves the world. cl-repo defines the variables on
;;;; the command line: the VM under Node.js does not see the environment.

(in-package :cl-user)

(defvar *world-systems*)                ; the exported closure
(defvar *world-project*)                ; the copy of the project
(defvar *world-fasls*)                  ; where compiled files go
(defvar *world-system*)                 ; the system to load
(defvar *world-after-load*)             ; a file of the project to load then, or NIL
(defvar *world-file*)                   ; the world to save
(defvar *world-entry-point*)            ; "package:function", or NIL for none
(defvar *world-keep-functions*)         ; a list of such names
(defvar *world-level*)                  ; how much to strip
(defvar *bundle-directory*)             ; for the after-load file: what becomes the bundle

(asdf:initialize-source-registry
 (list :source-registry (list :tree *world-project*) (list :tree *world-systems*)
       :ignore-inherited-configuration))
(asdf:initialize-output-translations
 (list :output-translations (list t (list *world-fasls* :**/ :*.*.*))
       :ignore-inherited-configuration))
(asdf:load-system *world-system*)
(when *world-after-load*
  (load *world-after-load*))

(let ((entry-point (and *world-entry-point*
                        (uiop:ensure-function *world-entry-point* :package :cl-user)))
      (keep (mapcar (lambda (name)
                      (let ((symbol (read-from-string name)))
                        (unless (fboundp symbol)
                          (error "~a is not a function of this world" name))
                        symbol))
                    *world-keep-functions*)))
  (apply #'miser-exe:save-the-world *world-file*
         :keep-functions keep :level *world-level* :exit t
         (and entry-point (list :toplevel entry-point))))
