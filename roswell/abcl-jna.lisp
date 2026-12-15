;;;; JNA for CFFI on ABCL (cl-repository#403).
;;;;
;;;; cffi-abcl needs com.sun.jna.* on ABCL's class path. Roswell starts ABCL
;;;; as `java -jar abcl.jar`, which ignores CLASSPATH, and abcl-contrib's own
;;;; JNA fallback is broken: abcl-asdf fails on Maven 3.10
;;;; (NoSuchMethodException WagonTransporterFactory) and jna.asd's
;;;; :alternate-uri names a 5.13.0 directory with a 5.14.0 jar (404). So a
;;;; launcher image died loading the client: Class not found:
;;;; com.sun.jna.Pointer.
;;;;
;;;; ENSURE-JNA, in this order:
;;;; - require abcl-contrib and JSS first: JSS fills its class table from
;;;;   ADD-TO-CLASSPATH only once loaded (#122);
;;;; - add CLASSPATH's jars and directories to ABCL's class loader;
;;;; - no com.sun.jna.Native yet: add jna-<version>.jar from cl-repo's cache
;;;;   or ~/.m2, else fetch it from Maven Central into the cache, checked
;;;;   against a pinned SHA-256;
;;;; - require abcl-contrib's JNA module, so cffi-abcl's own (require :jna)
;;;;   is a no-op and never goes to Maven.
;;;;
;;;; Plain CL, loaded as source once ASDF is: by cl-repo.ros before the
;;;; client, and into the ABCL images cl-repo starts
;;;; (asdf-integration:abcl-jna-form). Other Lisps read it and do nothing.

(defpackage :cl-repo-abcl-jna
  (:use :cl)
  (:export #:jna-unavailable #:jna-unavailable-reason
           #:*jna-version* #:*jna-sha256*
           #:classpath-entries #:jna-jar-name #:jna-cache-jar #:jna-jar-candidates
           #:jna-url #:ensure-jna))

(in-package :cl-repo-abcl-jna)

(defparameter *jna-version* "5.14.0"
  "The JNA release fetched when none is on the class path: abcl-contrib's.")

(defparameter *jna-sha256*
  "34ed1e1f27fa896bca50dbc4e99cf3732967cec387a7a0d5e3486c09673fe8c6"
  "SHA-256 of jna-5.14.0.jar on Maven Central (its .sha1 agrees).")

(define-condition jna-unavailable (error)
  ((reason :initarg :reason :reader jna-unavailable-reason))
  (:report (lambda (c stream)
             (format stream "cl-repo: no JNA for CFFI on ABCL (~a). Put jna-~a.jar on CLASSPATH or in ~a."
                     (jna-unavailable-reason c) *jna-version*
                     (namestring (jna-cache-jar))))))

(defun getenv (name)
  (let ((value (funcall (find-symbol "GETENV" "UIOP") name)))
    (and value (plusp (length value)) value)))

(defun classpath-entries (&optional (classpath (getenv "CLASSPATH"))
                                    (windows (funcall (find-symbol "OS-WINDOWS-P" "UIOP"))))
  "Existing entries of CLASSPATH (colon-, on Windows semicolon-separated), in
   order, as native namestrings."
  (when classpath
    (loop for entry in (funcall (find-symbol "SPLIT-STRING" "UIOP") classpath
                                :separator (list (if windows #\; #\:)))
          for found = (and (plusp (length entry)) (probe-file entry))
          when found
            collect (namestring found))))

(defun jna-jar-name (&optional (version *jna-version*))
  (format nil "jna-~a.jar" version))

(defun jna-cache-jar (&optional (version *jna-version*))
  "<XDG_CACHE_HOME>/common-lisp/cl-repo/jna/jna-<version>.jar."
  (funcall (find-symbol "XDG-CACHE-HOME" "UIOP")
           "common-lisp" "cl-repo" "jna" (jna-jar-name version)))

(defun jna-jar-candidates (&optional (version *jna-version*))
  "Where a JNA jar may already be: cl-repo's cache, then Maven's local
   repository."
  (list (jna-cache-jar version)
        (merge-pathnames (format nil ".m2/repository/net/java/dev/jna/jna/~a/~a"
                                 version (jna-jar-name version))
                         (user-homedir-pathname))))

(defun jna-url (&optional (version *jna-version*))
  (format nil "https://repo1.maven.org/maven2/net/java/dev/jna/jna/~a/~a"
          version (jna-jar-name version)))

#+abcl
(progn
  (defun jna-class-p ()
    "True when ABCL's class loader finds com.sun.jna.Native."
    (and (ignore-errors (java:jclass "com.sun.jna.Native")) t))

  (defun sha256-hex (bytes)
    "Lowercase hex SHA-256 of the Java byte[] BYTES."
    (let* ((md (java:jstatic "getInstance" "java.security.MessageDigest" "SHA-256"))
           (digest (java:jcall "digest" md bytes)))
      (with-output-to-string (s)
        (dotimes (i (java:jarray-length digest))
          (format s "~(~2,'0x~)" (ldb (byte 8 0) (java:jarray-ref digest i)))))))

  (defun download-bytes (url)
    "The body of URL as a Java byte[]."
    (let ((connection (java:jcall "openConnection" (java:jnew "java.net.URL" url))))
      (java:jcall "setConnectTimeout" connection 30000)
      (java:jcall "setReadTimeout" connection 120000)
      (let ((in (java:jcall "getInputStream" connection)))
        (unwind-protect (java:jcall "readAllBytes" in)
          (java:jcall "close" in)))))

  (defun fetch-jna (&optional (version *jna-version*))
    "Fetch jna-VERSION.jar into JNA-CACHE-JAR, checked against *JNA-SHA256*,
     and return its path. Retries: Maven Central rate-limits CI (#303)."
    (let ((target (jna-cache-jar version))
          (url (jna-url version))
          (last-error nil))
      (ensure-directories-exist target)
      (dolist (pause '(0 5 15 30) (error 'jna-unavailable
                                         :reason (format nil "fetching ~a failed: ~a" url last-error)))
        (sleep pause)
        (handler-case
            (let* ((bytes (download-bytes url))
                   (sum (sha256-hex bytes)))
              (unless (string= sum *jna-sha256*)
                (error 'jna-unavailable
                       :reason (format nil "~a has SHA-256 ~a, expected ~a" url sum *jna-sha256*)))
              (let ((temp (format nil "~a.~36r.tmp" (namestring target)
                                  (random (expt 36 8) (make-random-state t)))))
                (let ((out (java:jnew "java.io.FileOutputStream" temp)))
                  (unwind-protect (java:jcall "write" out bytes)
                    (java:jcall "close" out)))
                (rename-file temp target))
              (return target))
          (jna-unavailable (e) (error e))
          (error (e) (setf last-error e))))))

  (defun add-jar (path)
    (java:add-to-classpath (namestring path)))

  (defun ensure-jna ()
    "Make com.sun.jna.* visible to ABCL and load abcl-contrib's JNA module.
     Signals JNA-UNAVAILABLE, with a CONTINUE restart that goes on without."
    (require :abcl-contrib)
    (require :jss)
    (dolist (entry (classpath-entries))
      (add-jar entry))
    (unless (jna-class-p)
      (with-simple-restart (continue "Go on without JNA: CFFI will not load.")
        (add-jar (or (find-if #'probe-file (jna-jar-candidates))
                     (fetch-jna)))
        (unless (jna-class-p)
          (error 'jna-unavailable :reason "com.sun.jna.Native not found in the jar"))))
    (when (jna-class-p)
      ;; abcl-asdf warns that it does not fetch what is already there.
      (handler-bind ((warning (lambda (w)
                                (when (search "is present in classpath" (princ-to-string w))
                                  (muffle-warning w)))))
        (require :jna)))
    (jna-class-p)))

#-abcl
(defun ensure-jna ()
  "Nothing to do off ABCL."
  nil)
