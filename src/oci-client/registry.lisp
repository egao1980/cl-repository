(defpackage :cl-oci-client/registry
  (:use :cl)
  (:import-from :cl-oci-client/env #:env-integer #:define-setting)
  (:import-from :cl-oci-client/conditions #:registry-error #:auth-error #:not-found-error
                #:credentials-rejected #:error-body-text)
  (:import-from :bordeaux-threads #:make-lock #:with-lock-held)
  (:import-from :cl-oci-client/auth
                #:auth-config #:auth-config-token #:make-auth-config
                #:auth-config-username #:auth-config-source #:credentials-p
                #:obtain-token #:make-auth-headers #:token-request #:parse-token-response
                #:parse-www-authenticate)
  (:import-from :cl-oci-client/http
                #:http-exchange #:response-header-value #:http-exchange-batch
                #:http-backend-kind #:batch-concurrency #:transport-failure-p
                #:ensure-http-backend)
  (:import-from :cl-oci-client/conditions #:registry-transport-error #:registry-unreachable
                #:registry-transient-error #:registry-transient-error-attempt
                #:registry-transient-error-retry-after)
  (:export #:registry
           #:signal-registry-error
           #:registry-url
           #:registry-auth
           #:registry-insecure-p
           #:make-registry
           #:ping
           #:registry-request
           #:retry
           #:transient-status-p
           #:registry-retries
           #:retry-transient-registry-error
           #:*registry-retries*
           #:*registry-retry-base-delay*
           #:*registry-retry-max-delay*
           #:*registry-retry-after-max*
           #:registry-request-batch
           #:parse-reference
           #:blob-timeout
           #:clear-token-cache
           #:*token-cache-enabled*))
(in-package :cl-oci-client/registry)

(defclass registry ()
  ((url :type string :initarg :url :accessor registry-url)
   (auth :type (or null auth-config) :initarg :auth :accessor registry-auth :initform nil)
   (insecure-p :type boolean :initarg :insecure-p :accessor registry-insecure-p :initform nil)
   ;; true once the registry answered with a Basic challenge: its requests
   ;; then carry the credentials themselves (registry:2 with htpasswd)
   (basic-auth-p :type boolean :accessor registry-basic-auth-p :initform nil)))

(defun make-registry (url &key auth insecure-p)
  (make-instance 'registry
                 :url (string-right-trim "/" url)
                 :auth auth
                 :insecure-p insecure-p))

(defun base-url (registry)
  (let ((url (registry-url registry)))
    (if (or (search "://" url) (registry-insecure-p registry))
        url
        (format nil "https://~a" url))))

(defun api-url (registry path)
  "Construct full API URL. If PATH is already absolute (contains ://), use as-is."
  (if (search "://" path)
      path
      (format nil "~a~a" (base-url registry) path)))

(defun %verify (registry)
  (not (registry-insecure-p registry)))

;;; Bearer tokens per repository, shared by every REGISTRY object in the
;;; image. The client makes a fresh REGISTRY per lookup, so without this each
;;; request was GET → 401 → token GET → GET again: three exchanges for one.

(defvar *token-cache* (make-hash-table :test 'equal)
  "(base-url repository username) → (token . expiry-universal-time).")

(defvar *token-cache-lock* (make-lock "cl-oci-client token cache"))

(defvar *token-realms* (make-hash-table :test 'equal)
  "base-url → (realm . service) of the registry's bearer challenges. A
   batch asks for the tokens of repositories on it before their requests,
   instead of learning each from a 401.")

(defparameter *default-token-lifetime* 240
  "Seconds a token without expires_in is reused. A token the registry no
   longer accepts costs one 401 and a fresh challenge, so this only bounds
   how long a stale one is tried first.")

(defun clear-token-cache ()
  "Forget every remembered token and token realm."
  (with-lock-held (*token-cache-lock*)
    (clrhash *token-cache*)
    (clrhash *token-realms*)))

(defun path-repository (path)
  "The repository of a /v2/<repository>/<endpoint>/... PATH, or NIL."
  (when (and (> (length path) 4) (string= "/v2/" path :end2 4))
    (let ((end nil))
      (dolist (endpoint '("/tags/" "/manifests/" "/blobs/" "/referrers/"))
        (let ((pos (search endpoint path :start2 4)))
          (when (and pos (> pos 4) (or (null end) (< pos end)))
            (setf end pos))))
      (and end (subseq path 4 end)))))

(defun %token-key (registry path)
  (let ((repo (path-repository path)))
    (when repo
      (list (base-url registry) repo
            (let ((auth (registry-auth registry)))
              (and auth (cl-oci-client/auth:auth-config-username auth)))))))

(define-setting token-cache-enabled-p "CL_REPO_TOKEN_CACHE"
  :variable *token-cache-enabled* :default t :type :flag
  :documentation "When true, REGISTRY-REQUEST reuses a bearer token obtained for the same
   registry and repository until it expires; CL_REPO_TOKEN_CACHE=0 turns it off.")

(defun %shared-token-key (registry)
  "Key of the token every repository of REGISTRY shares, or NIL when requests
   carry credentials. A registry's anonymous token is issued for one
   repository, but ghcr.io takes it for every public one: one token request
   then serves a run, not one per package (#638). The entry's token is a
   string; :REFUSED once the registry refused a shared token (they are asked
   for one by one again); :OPEN when it asks for none."
  (unless (credentials-p (registry-auth registry))
    (list (base-url registry) :any nil)))

(defun %shared-token-state (registry)
  "The token REGISTRY's repositories share, :REFUSED, :OPEN, or NIL when none is known."
  (let ((key (%shared-token-key registry)))
    (when key
      (with-lock-held (*token-cache-lock*)
        (let ((entry (gethash key *token-cache*)))
          (and entry (< (get-universal-time) (cdr entry)) (car entry)))))))

(defun %note-shared-token-state (registry state)
  "Keep STATE, :REFUSED or :OPEN, for an hour."
  (let ((key (%shared-token-key registry)))
    (when key
      (with-lock-held (*token-cache-lock*)
        (setf (gethash key *token-cache*) (cons state (+ (get-universal-time) 3600)))))))

(defun %own-token (key)
  "The live token remembered under KEY, or NIL."
  (with-lock-held (*token-cache-lock*)
    (let ((entry (gethash key *token-cache*)))
      (cond ((null entry) nil)
            ((< (get-universal-time) (cdr entry)) (and (stringp (car entry)) (car entry)))
            (t (remhash key *token-cache*) nil)))))

(defun %note-shared-token-refused (registry path)
  "REGISTRY challenged a request for PATH. When it carried the shared token,
   that token is not one for every repository."
  (let ((key (%token-key registry path)))
    (when (and key (null (%own-token key)) (stringp (%shared-token-state registry)))
      (%note-shared-token-state registry :refused))))

(defun cached-token (registry path)
  "A live bearer token remembered for PATH's repository, else the one REGISTRY's
   repositories share (%SHARED-TOKEN-KEY), else NIL."
  (when (token-cache-enabled-p)
    (let ((key (%token-key registry path)))
      (when key
        (or (%own-token key)
            (let ((shared (%shared-token-state registry)))
              (and (stringp shared) shared)))))))

(defun remember-token (registry path token expires-in)
  "Keep TOKEN for PATH's repository and, without credentials, for all of
   REGISTRY's until it refuses that."
  (let ((key (%token-key registry path)))
    (when (and key token (token-cache-enabled-p))
      ;; 90% of the lifetime: a token is not sent in its last seconds
      (let* ((ttl (floor (* 9 (or expires-in *default-token-lifetime*)) 10))
             (entry (cons token (+ (get-universal-time) (max 1 ttl))))
             (shared (and (not (eq :refused (%shared-token-state registry)))
                          (%shared-token-key registry))))
        (with-lock-held (*token-cache-lock*)
          (setf (gethash key *token-cache*) entry)
          (when shared
            (setf (gethash shared *token-cache*) entry)))))))

(defun bearer-auth-headers (registry path)
  "Bearer authorization for a request to PATH: the registry's own token, else
   a cached token for the repository, else NIL."
  (let ((auth (registry-auth registry)))
    (or (and auth (auth-config-token auth) (make-auth-headers auth))
        (let ((token (cached-token registry path)))
          (and token (list (cons "Authorization" (format nil "Bearer ~a" token))))))))

(defun request-auth-headers (registry path)
  "Authorization for a request to PATH: BEARER-AUTH-HEADERS, else the
   registry's credentials as Basic auth once it asked for them
   (REGISTRY-BASIC-AUTH-P), else none. Credentials are not sent before a
   challenge, as `docker` does: a token registry gets them only at its token
   endpoint (ghcr.io answers a request that carries them with a challenge
   for another repository)."
  (or (bearer-auth-headers registry path)
      (and (registry-basic-auth-p registry)
           (make-auth-headers (registry-auth registry)))))

(defun note-token-realm (registry www-authenticate)
  (let* ((params (ignore-errors (parse-www-authenticate www-authenticate)))
         (realm (and params (gethash "realm" params))))
    (when realm
      (with-lock-held (*token-cache-lock*)
        (setf (gethash (base-url registry) *token-realms*)
              (cons realm (gethash "service" params)))))))

(defun predicted-challenge (registry path)
  "The challenge a pull from PATH's repository would get, when the
   registry's realm is known and the registry has no token of its own.
   Its credentials, if any, go to the token request (%FETCH-TOKENS)."
  (let ((realm (with-lock-held (*token-cache-lock*)
                 (gethash (base-url registry) *token-realms*)))
        (repo (path-repository path))
        (auth (registry-auth registry)))
    (when (and realm repo (not (and auth (auth-config-token auth))))
      (format nil "Bearer realm=\"~a\",service=\"~a\",scope=\"repository:~a:pull\""
              (car realm) (or (cdr realm) "") repo))))

(defun bearer-challenge-p (www-authenticate)
  "True when the WWW-AUTHENTICATE header value is a Bearer challenge."
  (let ((s (string-left-trim '(#\Space #\Tab) www-authenticate)))
    (and (>= (length s) 6) (string-equal "Bearer" s :end2 6))))

(defun basic-credentials-rejected (registry path)
  "Signal CREDENTIALS-REJECTED: REGISTRY answered its Basic credentials for
   PATH with 401."
  (let ((auth (registry-auth registry)))
    (error 'credentials-rejected :status 401
                                 :url (api-url registry (or path "/v2/"))
                                 :source (auth-config-source auth)
                                 :username (auth-config-username auth))))

(defun handle-auth-challenge (registry headers &optional path)
  "Handle 401 by extracting WWW-Authenticate and obtaining a token.
   The token is remembered for PATH's repository (REMEMBER-TOKEN).
   A challenge that is not Bearer (Basic) has no token to give: with
   credentials, the next requests carry them (REGISTRY-BASIC-AUTH-P), and a
   request that already did had them refused (CREDENTIALS-REJECTED).
   Without credentials there is nothing to do: NIL."
  (let ((www-auth (response-header-value headers "www-authenticate"))
        (auth (registry-auth registry)))
    (cond
     ((null www-auth) nil)
     ((not (bearer-challenge-p www-auth))
      (cond ((not (credentials-p auth)) nil)
            ((registry-basic-auth-p registry) (basic-credentials-rejected registry path))
            (t (setf (registry-basic-auth-p registry) t))))
     (t
      (progn (note-token-realm registry www-auth)
        (when path (%note-shared-token-refused registry path)))
      (multiple-value-bind (token expires-in)
          (obtain-token www-auth :auth auth :insecure (registry-insecure-p registry))
        (when path (remember-token registry path token expires-in))
        (if auth
            (setf (auth-config-token auth) token)
            (setf (registry-auth registry) (make-auth-config :token token)))
        t)))))

(defun signal-registry-error (status url body)
  "Signal the REGISTRY-ERROR subtype for HTTP STATUS: AUTH-ERROR for 401/403,
   NOT-FOUND-ERROR for 404, REGISTRY-ERROR otherwise."
  (error (case status
           ((401 403) 'auth-error)
           (404 'not-found-error)
           (t 'registry-error))
         :status status :url url :body (error-body-text body)))

(defun ping (registry)
  "Check if the registry supports OCI Distribution Spec (GET /v2/)."
  (let ((url (api-url registry "/v2/")))
    (multiple-value-bind (body status headers)
        (http-exchange :get url
                       :headers (request-auth-headers registry "/v2/")
                       :force-binary nil
                       :verify (%verify registry))
      (declare (ignorable body))
      (cond
        ((<= 200 status 299) t)
        ((= status 401)
         (handle-auth-challenge registry headers))
        (t (signal-registry-error status url body))))))

(define-setting blob-timeout "CL_REPO_BLOB_TIMEOUT"
  :variable *blob-timeout* :default 3600 :min 1
  :documentation "Seconds a blob GET or PUT may take, body included. http-backend-async
   times the whole exchange, so its 30 s default fails a CUDA overlay layer
   (about 1 GB) even on a fast link.")

;;; Transient failures (cl-repository#246)
;;;
;;; A registry answers 408, 429 or a 5xx now and then (GHCR's 503 page); a
;;; PUT or POST that got no response was not retried by HTTP-EXCHANGE (only
;;; GET and HEAD are). Sending such a request again is safe: a blob goes to
;;; its digest, a manifest to its tag or digest. REGISTRY-REQUEST signals
;;; REGISTRY-TRANSIENT-ERROR with a RETRY restart around each send, and its
;;; default handler takes RETRY after a backoff while attempts remain.

(defparameter *registry-retry-base-delay* 1
  "Seconds before the first retry; each next one waits twice as long, up to
   *REGISTRY-RETRY-MAX-DELAY*, less up to half of it at random (jitter).")

(defparameter *registry-retry-max-delay* 30
  "Most seconds REGISTRY-REQUEST waits before a retry the registry gave no
   Retry-After for.")

(defparameter *registry-retry-after-max* 120
  "Most seconds of a registry's Retry-After that REGISTRY-REQUEST honours.")

(defparameter *transient-statuses* '(408 429 500 502 503 504)
  "HTTP statuses that mean the same request may succeed later.")

(defun transient-status-p (status)
  (and (member status *transient-statuses*) t))

(define-setting registry-retries "CL_REPO_REGISTRY_RETRIES"
  :variable *registry-retries* :default 4 :min 0
  :documentation "How many times REGISTRY-REQUEST sends a request again after a
   REGISTRY-TRANSIENT-ERROR; 0 leaves every transient error to the caller's
   handlers, with the RETRY restart.")

(defun retry-after-seconds (headers)
  "The delay-seconds of a Retry-After header in HEADERS, or NIL (absent, or
   an HTTP-date: the backoff applies then)."
  (let* ((v (response-header-value headers "retry-after"))
         (s (and (stringp v) (string-trim '(#\Space #\Tab) v)))
         (n (and s (plusp (length s)) (every #'digit-char-p s) (parse-integer s))))
    n))

(defun registry-retry-delay (condition)
  "Seconds to wait before sending again after CONDITION, a
   REGISTRY-TRANSIENT-ERROR: its Retry-After (at most
   *REGISTRY-RETRY-AFTER-MAX*), else exponential backoff with jitter."
  (let ((after (registry-transient-error-retry-after condition)))
    (if after
        (min after *registry-retry-after-max*)
        (let ((d (min *registry-retry-max-delay*
                      (* *registry-retry-base-delay*
                         (expt 2 (1- (registry-transient-error-attempt condition)))))))
          (if (plusp d)
              (+ (/ d 2) (random (/ d 2.0)))
              0)))))

(defun retry-transient-registry-error (condition)
  "REGISTRY-REQUEST's default policy for CONDITION, a
   REGISTRY-TRANSIENT-ERROR: wait REGISTRY-RETRY-DELAY and invoke RETRY while
   fewer than REGISTRY-RETRIES retries were made; else decline, so the error
   reaches the caller's handlers."
  (let ((restart (find-restart 'retry condition)))
    (when (and restart
               (<= (registry-transient-error-attempt condition) (registry-retries)))
      (sleep (registry-retry-delay condition))
      (invoke-restart restart))))

(defun registry-request (registry method path &key content content-type headers
                                                accept (handle-auth t) timeout want-stream)
  "Make an authenticated HTTP request to the registry.
   TIMEOUT overrides the HTTP client's default (see BLOB-TIMEOUT).
   Returns (values body status response-headers).
   WANT-STREAM true: a 2xx BODY is a binary input stream the caller reads
   and closes (#526); other answers are read whole as before.
   A transient failure (TRANSIENT-STATUS-P, or no response to a request
   other than GET or HEAD) signals REGISTRY-TRANSIENT-ERROR with a RETRY
   restart that sends the request again; by default it is taken
   REGISTRY-RETRIES times (RETRY-TRANSIENT-REGISTRY-ERROR)."
  (let ((url (api-url registry path))
        (attempt 0))
    (handler-bind ((registry-transient-error #'retry-transient-registry-error))
      (loop
        (incf attempt)
        (restart-case
            (return (%registry-request-once registry method path attempt
                                            :content content :content-type content-type
                                            :headers headers :accept accept
                                            :handle-auth handle-auth :timeout timeout
                                            :want-stream want-stream))
          (retry ()
            :report (lambda (s) (format s "Send ~a ~a again." method url))
            nil))))))

(defun %whole-body (body)
  "BODY as octets: a stream (a WANT-STREAM answer) is read to its end and
   closed. Error and challenge answers are small."
  (if (streamp body)
      (unwind-protect
           (let ((out (make-array 0 :element-type '(unsigned-byte 8)
                                    :adjustable t :fill-pointer 0))
                 (buffer (make-array 4096 :element-type '(unsigned-byte 8))))
             (loop for n = (read-sequence buffer body)
                   while (plusp n)
                   do (loop for i below n do (vector-push-extend (aref buffer i) out)))
             (coerce out '(simple-array (unsigned-byte 8) (*))))
        (close body))
      body))

(defun %registry-request-once (registry method path attempt
                               &key content content-type headers accept handle-auth timeout
                                 want-stream)
  "One send of REGISTRY-REQUEST (ATTEMPT counts them), and the send again
   after a 401 challenge."
  (let* ((url (api-url registry path))
         (auth-hdrs (request-auth-headers registry path))
         (all-headers (append auth-hdrs
                              (when content-type
                                (list (cons "Content-Type" content-type)))
                              (when accept
                                (list (cons "Accept" accept)))
                              headers)))
    (multiple-value-bind (body status resp-headers)
        ;; GET and HEAD got HTTP-EXCHANGE's transport retries already; an
        ;; unreachable registry is not retried (#179).
        (handler-bind ((registry-transport-error
                         (lambda (e)
                           (unless (or (typep e 'registry-unreachable)
                                       (member method '(:get :head)))
                             (error 'registry-transient-error
                                    :method method :url url :cause e :attempt attempt)))))
          (http-exchange method url
                         :headers all-headers
                         :content content
                         :force-binary t
                         :verify (%verify registry)
                         ;; Blobs/manifests are opaque octets — don't CE-decode.
                         :decompress nil
                         :timeout timeout
                         :want-stream want-stream))
      (unless (<= 200 status 299)
        (setf body (%whole-body body)))
      (cond
        ((<= 200 status 299)
         (values body status resp-headers))
        ((and handle-auth (= status 401))
         (handle-auth-challenge registry resp-headers path)
         (%registry-request-once registry method path attempt
                                 :content content :content-type content-type
                                 :headers headers :accept accept :handle-auth nil
                                 :timeout timeout :want-stream want-stream))
        ;; Basic credentials sent, and answered with 401 again
        ((and (= status 401) (registry-basic-auth-p registry)
              (credentials-p (registry-auth registry)))
         (basic-credentials-rejected registry path))
        ((transient-status-p status)
         (error 'registry-transient-error
                :method method :url url :status status :body (error-body-text body)
                :attempt attempt :retry-after (retry-after-seconds resp-headers)))
        (t (signal-registry-error status url body))))))

(defun parse-reference (reference)
  "Parse a reference like 'ghcr.io/namespace/name:tag' or 'registry/name@sha256:...'
   Returns (values registry-host repository tag-or-digest)."
  (let* ((at-pos (position #\@ reference))
         (colon-pos (and (not at-pos)
                         ;; a tag follows the last /: before it, a : is a port
                         (let ((colon (position #\: reference :from-end t))
                               (slash (position #\/ reference :from-end t)))
                           (and colon (or (null slash) (> colon slash)) colon)))))
    (multiple-value-bind (repo-part ref-part)
        (cond
          (at-pos (values (subseq reference 0 at-pos) (subseq reference (1+ at-pos))))
          (colon-pos (values (subseq reference 0 colon-pos) (subseq reference (1+ colon-pos))))
          (t (values reference "latest")))
      (let ((slash-pos (position #\/ repo-part)))
        (if (and slash-pos
                 (or (search "." (subseq repo-part 0 slash-pos))
                     (search ":" (subseq repo-part 0 slash-pos))
                     (string= "localhost" (subseq repo-part 0 slash-pos))))
            (values (subseq repo-part 0 slash-pos)
                    (subseq repo-part (1+ slash-pos))
                    ref-part)
            (values nil repo-part ref-part))))))

;;; Many requests at once

(defun %captured-request (registry method path &rest keys)
  "REGISTRY-REQUEST, its values as a list, or the error it signalled."
  (handler-case (multiple-value-list (apply #'registry-request registry method path keys))
    (error (e) e)))

(defun %http-request-plist (registry method path accept timeout)
  (list :method method
        :url (api-url registry path)
        :headers (append (request-auth-headers registry path)
                         (when accept (list (cons "Accept" accept))))
        :verify (%verify registry)
        :timeout timeout
        :force-binary t
        :decompress nil))

(defun %fetch-tokens (challenges)
  "CHALLENGES: ((registry path www-authenticate) ...). Requests one token per
   repository, in one batch, and remembers each. Returns a table token-key →
   token for the ones that came. A challenge that is not Bearer has no token:
   REGISTRY-REQUEST answers those requests."
  (let ((tokens (make-hash-table :test 'equal))
        (jobs nil))
    (loop for (registry path www-auth) in challenges
          do (let ((key (%token-key registry path)))
               (unless (or (null key)
                           (not (bearer-challenge-p www-auth))
                           (find key jobs :key #'first :test #'equal))
                 (note-token-realm registry www-auth)
                 (multiple-value-bind (url headers)
                     (ignore-errors (token-request www-auth :auth (registry-auth registry)))
                   (when url
                     (push (list key registry path url
                                 (list :method :get :url url :headers headers
                                       :verify (%verify registry) :force-binary nil))
                           jobs))))))
    (setf jobs (nreverse jobs))
    (loop for (key registry path url) in jobs
          for answer in (and jobs (http-exchange-batch (mapcar #'fifth jobs)))
          do (when (consp answer)
               (multiple-value-bind (token expires-in)
                   (ignore-errors (parse-token-response (first answer) (second answer) url))
                 (when token
                   (remember-token registry path token expires-in)
                   (setf (gethash key tokens) token)))))
    tokens))

(defun %use-token (registry path tokens)
  "Give REGISTRY the token TOKENS has for PATH's repository, as
   HANDLE-AUTH-CHALLENGE does. True when there was one."
  (let ((token (gethash (%token-key registry path) tokens)))
    (when token
      (if (registry-auth registry)
          (setf (auth-config-token (registry-auth registry)) token)
          (setf (registry-auth registry) (make-auth-config :token token)))
      t)))

(defun %send-batch (items indexes)
  (http-exchange-batch
   (mapcar (lambda (i)
             (destructuring-bind (registry method path &key accept timeout) (aref items i)
               (%http-request-plist registry method path accept timeout)))
           indexes)))

(defun %probe-first-p (items)
  "True when the first of ITEMS goes out alone: nothing is known of how its
   registry gives tokens, and others in ITEMS ask the same registry. Its
   answer brings the token the rest use; together, each would be refused
   first."
  (destructuring-bind (registry method path &rest keys) (aref items 0)
    (declare (ignore keys))
    (and (member method '(:get :head))
         (token-cache-enabled-p)
         (%shared-token-key registry)
         (null (%shared-token-state registry))
         (null (bearer-auth-headers registry path))
         (null (predicted-challenge registry path))
         (find-if (lambda (item)
                    (and (string= (base-url (first item)) (base-url registry))
                         (not (equal (path-repository (third item)) (path-repository path)))))
                  items :start 1))))

(defun %tokens-to-fetch (items indexes)
  "((registry path challenge) ...) for those of ITEMS at INDEXES that would be
   challenged. One for each registry whose repositories may share a token,
   else one for each repository."
  (let ((sharing '()))
    (loop for i in indexes
          for (registry method path) = (aref items i)
          for challenge = (and (member method '(:get :head))
                               (null (bearer-auth-headers registry path))
                               (predicted-challenge registry path))
          for shares = (and challenge (token-cache-enabled-p) (%shared-token-key registry)
                            (not (eq :refused (%shared-token-state registry))))
          when (and challenge
                    (or (not shares)
                        (not (member (base-url registry) sharing :test #'string=))))
            collect (list registry path challenge)
          when shares do (pushnew (base-url registry) sharing :test #'string=))))

(defun registry-request-batch (requests)
  "Send REQUESTS, each (registry method path &key accept timeout), several at
   a time (HTTP-EXCHANGE-BATCH). Returns a list in their order: per request
   the values REGISTRY-REQUEST returns, as a list, or the error it signals.
   Tokens: without credentials the first request to a registry goes alone,
   and the others share the token it got (%SHARED-TOKEN-KEY). Else, and when
   a registry refuses a shared token, one request per repository, batched
   too, made before the requests when the registry's token realm is known,
   else after their 401 challenges, which are then sent again. A request that
   got no response is sent again through REGISTRY-REQUEST, which retries it.
   So each result is what REGISTRY-REQUEST alone would have given."
  (ensure-http-backend)
  (if (or (not (eq (http-backend-kind) :async))
          (<= (batch-concurrency) 1)
          (null (cdr requests)))
      (mapcar (lambda (r) (apply #'%captured-request r)) requests)
      (let* ((items (coerce requests 'vector))
             (probe (and (%probe-first-p items)
                         (prog1 (apply #'%captured-request (aref items 0))
                           (unless (%shared-token-state (first (aref items 0)))
                             (%note-shared-token-state (first (aref items 0)) :open)))))
             (all (loop for i from (if probe 1 0) below (length items) collect i)))
        ;; Tokens first, for repositories on a registry whose realm is known.
        (let ((tokens (%fetch-tokens (%tokens-to-fetch items all))))
          (loop for i in all
                for (registry nil path) = (aref items i)
                do (%use-token registry path tokens)))
        (let* ((results (let ((results (make-array (length items) :initial-element probe)))
                          (loop for i in all
                                for answer in (%send-batch items all)
                                do (setf (aref results i) answer))
                          results))
               (challenged (loop for i in all
                                 for r = (aref results i)
                                 when (and (consp r) (eql 401 (second r))
                                           (response-header-value (third r) "www-authenticate"))
                                   collect i)))
          (when challenged
            (loop for i in challenged
                  for (registry nil path) = (aref items i)
                  do (%note-shared-token-refused registry path))
            (let* ((tokens (%fetch-tokens
                            (loop for i in challenged
                                  for (registry nil path) = (aref items i)
                                  collect (list registry path
                                                (response-header-value
                                                 (third (aref results i)) "www-authenticate")))))
                   (again (remove-if-not (lambda (i)
                                           (destructuring-bind (registry method path &rest keys)
                                               (aref items i)
                                             (declare (ignore method keys))
                                             (%use-token registry path tokens)))
                                         challenged)))
              (loop for i in again
                    for answer in (%send-batch items again)
                    do (setf (aref results i) answer))))
          (loop for r across results
                for item across items
                for i from 0
                collect (destructuring-bind (registry method path &key accept timeout) item
                          (cond
                            ;; REGISTRY-REQUEST's own answer already
                            ((and probe (zerop i)) r)
                            ;; no response: through REGISTRY-REQUEST, with its retries
                            ((and (typep r 'condition)
                                  (or (transport-failure-p r) (typep r 'registry-transport-error)))
                             (%captured-request registry method path :accept accept :timeout timeout))
                            ((typep r 'condition) r)
                            ((<= 200 (second r) 299) r)
                            ;; still challenged (no token came): the one-at-a-time path decides
                            ((eql 401 (second r))
                             (%captured-request registry method path :accept accept :timeout timeout))
                            ;; transient (503 ...): through REGISTRY-REQUEST, with its retries
                            ((transient-status-p (second r))
                             (%captured-request registry method path :accept accept :timeout timeout))
                            (t (handler-case
                                   (signal-registry-error (second r) (api-url registry path) (first r))
                                 (error (e) e))))))))))
