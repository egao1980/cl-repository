(defpackage :cl-oci-client/conditions
  (:use :cl)
  (:import-from :babel #:octets-to-string)
  (:import-from :yason)
  (:export #:registry-error
           #:registry-error-status
           #:registry-error-body
           #:registry-error-url
           #:auth-error
           #:not-found-error
           #:upload-error
           #:error-body-text
           #:error-body-summary
           #:registry-transport-error
           #:registry-transport-error-method
           #:registry-transport-error-url
           #:registry-transport-error-cause
           #:registry-transport-error-attempts
           #:credentials-rejected
           #:credentials-rejected-source
           #:credentials-rejected-username
           #:registry-unreachable
           #:registry-unreachable-host
           #:registry-unreachable-sent-p
           #:registry-transient-error
           #:registry-transient-error-method
           #:registry-transient-error-attempt
           #:registry-transient-error-retry-after
           #:registry-transient-error-cause
           #:condition-named-p))
(in-package :cl-oci-client/conditions)

(defun condition-named-p (condition package-name symbol-name &key internal)
  "True when CONDITION is of the class PACKAGE-NAME:SYMBOL-NAME, looked up by
   name: the package need not be loaded. The symbol must be external in it
   (public interface only), unless INTERNAL (a Lisp implementation's own
   type). A symbol that names no class gives NIL, never an error: callers
   decide inside handlers (#544)."
  (let ((package (find-package package-name)))
    (when package
      (multiple-value-bind (symbol status) (find-symbol symbol-name package)
        (and status
             (or internal (eq status :external))
             (find-class symbol nil)
             (typep condition symbol)
             t)))))

(defun error-body-text (body)
  "BODY of a failed HTTP response as text. Registries answer errors with a
   JSON document; a request that forces binary hands back octets, which
   printed as a vector of hundreds of numbers (#131)."
  (if (typep body '(vector (unsigned-byte 8)))
      (octets-to-string body :encoding :utf-8 :errorp nil)
      body))

(defun %oci-error-entries (text)
  "The errors[] entries of an OCI distribution error document TEXT, or NIL
   when TEXT is not one."
  (let ((json (and (stringp text)
                   (let ((trimmed (string-left-trim '(#\Space #\Tab #\Newline #\Return) text)))
                     (and (plusp (length trimmed)) (char= #\{ (char trimmed 0))))
                   (ignore-errors (yason:parse text)))))
    (when (hash-table-p json)
      (let ((errors (gethash "errors" json)))
        (when (listp errors)
          (remove-if-not #'hash-table-p errors))))))

(defun error-body-summary (body)
  "Short text for an error BODY: the OCI errors[].code / message pairs when
   it is an OCI error document (\"DENIED: requested access to the resource is
   denied\"), else the body decoded as UTF-8. NIL for an empty body."
  (let* ((text (error-body-text body))
         (entries (%oci-error-entries text)))
    (cond
      (entries
       (format nil "~{~a~^; ~}"
               (mapcar (lambda (e)
                         (let ((code (gethash "code" e))
                               (message (gethash "message" e)))
                           (format nil "~@[~a~]~:[~;: ~]~@[~a~]"
                                   code (and code message) message)))
                       entries)))
      ((stringp text) (and (plusp (length text)) text))
      ((null text) nil)
      (t (princ-to-string text)))))

(define-condition registry-error (error)
  ((status :initarg :status :reader registry-error-status :initform nil)
   (body :initarg :body :reader registry-error-body :initform nil)
   (url :initarg :url :reader registry-error-url :initform nil))
  (:report (lambda (c s)
             (format s "Registry error~@[ (HTTP ~a)~]~@[ at ~a~]~@[: ~a~]"
                     (registry-error-status c)
                     (registry-error-url c)
                     (error-body-summary (registry-error-body c))))))

(define-condition auth-error (registry-error) ()
  (:report (lambda (c s)
             (format s "Authentication failed~@[ (HTTP ~a)~]~@[ at ~a~]~@[: ~a~]"
                     (registry-error-status c)
                     (registry-error-url c)
                     (error-body-summary (registry-error-body c))))))

(define-condition credentials-rejected (auth-error)
  ((source :initarg :source :reader credentials-rejected-source :initform nil)
   (username :initarg :username :reader credentials-rejected-username :initform nil))
  (:documentation
   "The registry refused the credentials themselves: its token endpoint gave
    no token for them even without a scope (as `docker login` asks), or a
    Basic-auth registry answered them with 401. SOURCE names where they came
    from (an environment variable, a credentials file), never their value.
    Not an absent package: no anonymous pull is tried in its place, as that
    would hide the misconfiguration.")
  (:report (lambda (c s)
             (let ((source (credentials-rejected-source c)))
               (format s "Registry credentials~@[ from ~a~]~@[ (user ~a)~] were rejected~
                          ~@[ (HTTP ~a)~]~@[ at ~a~]~@[: ~a~]."
                       source
                       (credentials-rejected-username c)
                       (registry-error-status c)
                       (registry-error-url c)
                       (error-body-summary (registry-error-body c)))
               (format s " ~:[Fix them~;Fix or unset ~:*~a~]: cl-repo does not fall back ~
                          to an anonymous pull."
                       source)))))

(define-condition not-found-error (registry-error) ()
  (:report (lambda (c s)
             (format s "Not found~@[ at ~a~]" (registry-error-url c)))))

(define-condition upload-error (registry-error) ()
  (:report (lambda (c s)
             (format s "Upload failed~@[ (HTTP ~a)~]~@[ at ~a~]"
                     (registry-error-status c)
                     (registry-error-url c)))))

(define-condition registry-transport-error (error)
  ((method :initarg :method :reader registry-transport-error-method :initform nil)
   (url :initarg :url :reader registry-transport-error-url :initform nil)
   (cause :initarg :cause :reader registry-transport-error-cause :initform nil)
   (attempts :initarg :attempts :reader registry-transport-error-attempts :initform 1))
  (:documentation
   "A request that got no complete HTTP response: connection, TLS, timeout or
    a truncated response, after the client's retries. Not a REGISTRY-ERROR: the
    registry gave no answer, so it says nothing about whether a package exists.")
  (:report (lambda (c s)
             (format s "Network failure: ~@[~a ~]~@[~a ~]failed~@[ after ~d attempts~]~@[: ~a~]"
                     (registry-transport-error-method c)
                     (registry-transport-error-url c)
                     (let ((n (registry-transport-error-attempts c)))
                       (and n (> n 1) n))
                     (registry-transport-error-cause c)))))

(define-condition registry-unreachable (registry-transport-error)
  ((host :initarg :host :reader registry-unreachable-host :initform nil)
   (sent :initarg :sent :reader registry-unreachable-sent-p :initform t))
  (:documentation
   "A request to a host that has not answered: it got no response, and the
    host had given none in this image (its first request, or the first since
    it stopped answering), so it was not retried; or it was not sent at all
    (SENT NIL), because such a failure came less than
    CL-OCI-CLIENT/HTTP:*UNREACHABLE-SECONDS* ago. CAUSE is that failure.
    Retries are for a registry that answers: an unreachable one costs one
    round trip, not retries for every package (cl-repository#179). A
    REGISTRY-TRANSPORT-ERROR: it says nothing about whether a package exists.")
  (:report (lambda (c s)
             (format s "Registry ~a is unreachable: ~@[~a ~]~a ~
                        ~:[was not sent, as an earlier request to it failed~;failed~]~@[: ~a~]"
                     (registry-unreachable-host c)
                     (registry-transport-error-method c)
                     (registry-transport-error-url c)
                     (registry-unreachable-sent-p c)
                     (registry-transport-error-cause c)))))

(define-condition registry-transient-error (registry-error)
  ((method :initarg :method :reader registry-transient-error-method :initform nil)
   (attempt :initarg :attempt :reader registry-transient-error-attempt :initform 1)
   (retry-after :initarg :retry-after :reader registry-transient-error-retry-after
                :initform nil)
   (cause :initarg :cause :reader registry-transient-error-cause :initform nil))
  (:documentation
   "A registry request that may succeed if sent again: the registry answered
    408, 429, 500, 502, 503 or 504 (STATUS), or a request that is not a GET or
    HEAD got no response (STATUS NIL, CAUSE the REGISTRY-TRANSPORT-ERROR).
    ATTEMPT counts the sends so far; RETRY-AFTER is the seconds the registry
    asked for (Retry-After), or NIL. REGISTRY-REQUEST signals it with a RETRY
    restart, and by default takes it *REGISTRY-RETRIES* times
    (CL_REPO_REGISTRY_RETRIES) after a backoff. Sending again is safe: blobs
    go to their digest and manifests to their tag or digest
    (cl-repository#246). A REGISTRY-ERROR: handlers of that see it once the
    retries are spent.")
  (:report (lambda (c s)
             (format s "Registry request ~@[~a ~]~a failed~@[ (HTTP ~a)~]~
                        ~[~;~:;~:* after ~d attempts~]~@[: ~a~]"
                     (registry-transient-error-method c)
                     (registry-error-url c)
                     (registry-error-status c)
                     (registry-transient-error-attempt c)
                     (or (registry-transient-error-cause c)
                         (error-body-summary (registry-error-body c)))))))
