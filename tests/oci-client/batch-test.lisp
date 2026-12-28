(defpackage :cl-oci-client/tests/batch-test
  (:use :cl :rove)
  (:import-from :rove-fixtures #:with-fixture #:deffixture #:yield)
  (:import-from :cl-repository-test-support/fixtures #:environment #:function-stubs)
  (:import-from :cl-oci-client/http #:http-exchange #:http-exchange-batch
                #:with-batch-connections)
  (:import-from :cl-oci-client/registry
                #:make-registry #:registry-request #:registry-request-batch #:clear-token-cache)
  (:import-from :cl-oci-client/conditions #:not-found-error #:registry-transport-error))
(in-package :cl-oci-client/tests/batch-test)

;;; REGISTRY-REQUEST-BATCH over a scripted registry. The batch transport is
;;; replaced by one that sends the requests one by one, without retries, as
;;; the event-loop batch does; the logic under test is what the registry
;;; layer makes of the answers.

(defclass scripted-backend (http-protocol:http-backend)
  ((handler :initarg :handler :reader scripted-handler)
   (requests :initform '() :accessor scripted-requests))
  (:default-initargs :name "scripted"))

(defmethod http-protocol:send ((backend scripted-backend) client request &key)
  (declare (ignore client))
  (push (list (http-protocol:http-request-method request)
              (http-protocol:http-request-url request)
              (cdr (assoc "Authorization" (http-protocol:http-request-headers request)
                          :test #'string-equal)))
        (scripted-requests backend))
  (funcall (scripted-handler backend) request))

(defun respond (status body &optional headers)
  (let ((table (make-hash-table :test #'equal)))
    (setf (gethash "content-type" table) "application/json")
    (loop for (k . v) in headers do (setf (gethash k table) v))
    (make-instance 'http-protocol:http-response
                   :status status :headers table
                   :body (babel:string-to-octets body :encoding :utf-8))))

(defun one-shot-batch (requests &key concurrency)
  (declare (ignore concurrency))
  (mapcar (lambda (r)
            (handler-case
                (multiple-value-list
                 (http-exchange (getf r :method) (getf r :url)
                                :headers (getf r :headers)
                                :force-binary (getf r :force-binary t)
                                :decompress (getf r :decompress t)
                                :retry nil))
              (error (e) e)))
          requests))

(deffixture empty-token-cache ()
  (clear-token-cache)
  (yield)
  (clear-token-cache))

(defun call-with-batch-registry (handler fn)
  (with-fixture (put environment)
    (with-fixture (stub function-stubs)
      (with-fixture (cache empty-token-cache)
        (declare (ignore cache))
        (let* ((backend (make-instance 'scripted-backend :handler handler))
               (http-protocol:*http-backend* backend)
               (cl-oci-client/http::*http-backend-kind* :async)
               (cl-oci-client/http::*http-clients* '())
               (cl-oci-client/http:*host-outcomes* (make-hash-table :test 'equal))
               (cl-oci-client/http:*transport-retry*
                 (make-instance 'cl-oci-client/http::transport-retry
                                :total 2 :backoff-factor 0 :status nil
                                :allowed-methods '(:get :head))))
          (funcall put "CL_REPO_FETCH_JOBS" "8")
          (funcall stub 'cl-oci-client/http:http-exchange-batch #'one-shot-batch)
          (funcall fn backend))))))

(defun ghcr-like (request)
  "401 without a bearer token, a token per scope, 404 for repo missing,
   200 otherwise."
  (let ((url (http-protocol:http-request-url request))
        (auth (cdr (assoc "Authorization" (http-protocol:http-request-headers request)
                          :test #'string-equal))))
    (cond
      ((search "/token" url)
       (respond 200 (format nil "{\"token\": \"t-~a\"}"
                            (subseq url (1+ (position #\= url :from-end t))))))
      ((null auth)
       (let ((repo (subseq url (+ 4 (search "/v2/" url)) (search "/tags/" url))))
         (respond 401 "{}" `(("www-authenticate"
                              . ,(format nil "Bearer realm=\"https://r.test/token\",service=\"r.test\",scope=\"repository:~a:pull\""
                                         repo))))))
      ((search "/missing/" url) (respond 404 "{\"errors\": []}"))
      (t (respond 200 "{\"tags\": [\"1.0\"]}")))))

(deftest issue-638-the-repositories-of-a-registry-share-an-anonymous-token
  "The first request goes alone and brings the token; the others carry it."
  (call-with-batch-registry
   #'ghcr-like
   (lambda (backend)
     (let* ((reg (make-registry "https://r.test"))
            (results (registry-request-batch
                      (list (list reg :get "/v2/ns/a/tags/list")
                            (list (make-registry "https://r.test") :get "/v2/ns/b/tags/list")
                            (list (make-registry "https://r.test") :get "/v2/ns/a/tags/list")
                            (list (make-registry "https://r.test") :get "/v2/ns/missing/tags/list")))))
       (ok (= 200 (second (first results))))
       (ok (= 200 (second (second results))))
       (ok (= 200 (second (third results))))
       (ok (typep (fourth results) 'not-found-error) "a 404 is the error REGISTRY-REQUEST signals")
       (ok (= 1 (count-if (lambda (r) (search "/token" (second r))) (scripted-requests backend)))
           "one token for the registry")
       (ok (= 6 (length (scripted-requests backend))) "one refused request, one token, four answers")
       ;; the token is kept: a later request, to another repository too, sends it at once
       (setf (scripted-requests backend) nil)
       (registry-request (make-registry "https://r.test") :get "/v2/ns/other/tags/list")
       (ok (= 1 (length (scripted-requests backend))) "no challenge, no token request")
       (ok (search "t-" (third (first (scripted-requests backend)))))))))

(defun scoped (request)
  "GHCR-LIKE, but a token is good for its own repository only."
  (let* ((url (http-protocol:http-request-url request))
         (auth (cdr (assoc "Authorization" (http-protocol:http-request-headers request)
                           :test #'string-equal)))
         (repo (and (search "/v2/" url)
                    (subseq url (+ 4 (search "/v2/" url)) (search "/tags/" url)))))
    (if (and auth repo
             (not (search (cl-ppcre:regex-replace-all "/" repo "%2F") auth)))
        (respond 401 "{}" `(("www-authenticate"
                             . ,(format nil "Bearer realm=\"https://r.test/token\",service=\"r.test\",scope=\"repository:~a:pull\""
                                        repo))))
        (ghcr-like request))))

(deftest issue-638-a-registry-that-refuses-a-shared-token-gets-one-per-repository
  (call-with-batch-registry
   #'scoped
   (lambda (backend)
     (flet ((tags (&rest names)
              (mapcar (lambda (r) (and (consp r) (second r)))
                      (registry-request-batch
                       (loop for name in names
                             collect (list (make-registry "https://r.test") :get
                                           (format nil "/v2/ns/~a/tags/list" name))))))
            (tokens () (count-if (lambda (r) (search "/token" (second r))) (scripted-requests backend))))
       (ok (equal '(200 200 200) (tags "a" "b" "c")) "all are answered")
       (ok (= 3 (tokens)) "one token per repository")
       ;; learned: the next batch asks for its tokens first
       (setf (scripted-requests backend) nil)
       (ok (equal '(200 200) (tags "d" "e")))
       (ok (= 4 (length (scripted-requests backend))) "two tokens, two requests, nothing refused")
       ;; one at a time too
       (setf (scripted-requests backend) nil)
       (registry-request (make-registry "https://r.test") :get "/v2/ns/f/tags/list")
       (ok (<= (length (scripted-requests backend)) 3))))))

(deftest issue-638-a-registry-without-tokens-is-asked-once-how-it-is
  (call-with-batch-registry
   (lambda (request) (declare (ignore request)) (respond 200 "{\"tags\": []}"))
   (lambda (backend)
     (dotimes (i 2)
       (setf (scripted-requests backend) nil)
       (registry-request-batch (list (list (make-registry "https://open.test") :get "/v2/ns/a/tags/list")
                                     (list (make-registry "https://open.test") :get "/v2/ns/b/tags/list")))
       (ok (= 2 (length (scripted-requests backend)))))
     (ok (eq :open (cl-oci-client/registry::%shared-token-state (make-registry "https://open.test")))))))

(deftest a-batch-request-without-an-answer-is-sent-again-with-retries
  "A registry that has answered: a batch request that gets no response is
   sent again through REGISTRY-REQUEST, with its retries."
  (let ((failed nil))
    (call-with-batch-registry
     (lambda (request)
       (if (and (search "/ns/flaky/" (http-protocol:http-request-url request)) (not failed))
           (progn (setf failed t)
             (error 'http-protocol:http-incomplete-response))
           (ghcr-like request)))
     (lambda (backend)
       (declare (ignore backend))
       (registry-request (make-registry "https://r.test") :get "/v2/ns/ok/tags/list")
       (let ((results (registry-request-batch
                       (list (list (make-registry "https://r.test") :get "/v2/ns/flaky/tags/list")
                             (list (make-registry "https://r.test") :get "/v2/ns/ok/tags/list")))))
         (ok failed "the flaky request failed once")
         (ok (every (lambda (r) (and (consp r) (= 200 (second r)))) results)))))))

(deftest a-persistent-transport-failure-in-a-batch-is-a-transport-error
  "A registry that has answered: a batch request that keeps failing is a
   transport error, and the others keep their answers."
  (call-with-batch-registry
   (lambda (request)
     (if (search "/ns/down/" (http-protocol:http-request-url request))
         (error 'http-protocol:http-timeout-error :message "timed out")
         (ghcr-like request)))
   (lambda (backend)
     (declare (ignore backend))
     (registry-request (make-registry "https://r.test") :get "/v2/ns/ok/tags/list")
     (let ((results (registry-request-batch
                     (list (list (make-registry "https://r.test") :get "/v2/ns/down/tags/list")
                           (list (make-registry "https://r.test") :get "/v2/ns/ok/tags/list")))))
       (ok (typep (first results) 'registry-transport-error))
       (ok (= 200 (second (second results))))))))

(deftest a-batch-to-an-unreachable-registry-sends-one-request
  "#179: a batch of tag listings to a registry that refuses connections and
   has never answered. The first request fails, the others are not sent, and
   none is sent again with retries: every result is REGISTRY-UNREACHABLE."
  (call-with-batch-registry
   (lambda (request)
     (declare (ignore request))
     (error 'http-protocol:http-connection-error :message "connection refused"))
   (lambda (backend)
     (let ((results (registry-request-batch
                     (loop for name in '("a" "b" "c" "d" "e")
                           collect (list (make-registry "https://down.test") :get
                                         (format nil "/v2/ns/~a/tags/list" name))))))
       (ok (= 5 (length results)))
       (ok (every (lambda (r) (typep r 'cl-oci-client/conditions:registry-unreachable)) results)
           (format nil "~s" results))
       (ok (= 1 (length (scripted-requests backend)))
           (format nil "one request: ~s" (scripted-requests backend)))))))

(deftest path-repository-names-the-repository
  (ok (equal "ns/a" (cl-oci-client/registry::path-repository "/v2/ns/a/tags/list")))
  (ok (equal "egao1980/cl-systems/x"
             (cl-oci-client/registry::path-repository "/v2/egao1980/cl-systems/x/manifests/1.0")))
  (ok (equal "ns/a" (cl-oci-client/registry::path-repository "/v2/ns/a/blobs/sha256:00")))
  (ok (null (cl-oci-client/registry::path-repository "/v2/"))))

(deftest a-known-token-realm-saves-the-challenges
  "Once a registry's token is known, a batch about new repositories sends it:
   no 401 round trip and no token request each."
  (call-with-batch-registry
   #'ghcr-like
   (lambda (backend)
     (registry-request-batch (list (list (make-registry "https://r.test") :get "/v2/ns/a/tags/list")
                                   (list (make-registry "https://r.test") :get "/v2/ns/b/tags/list")))
     (setf (scripted-requests backend) nil)
     (let ((results (registry-request-batch
                     (list (list (make-registry "https://r.test") :get "/v2/ns/c/tags/list")
                           (list (make-registry "https://r.test") :get "/v2/ns/d/tags/list")))))
       (ok (every (lambda (r) (and (consp r) (= 200 (second r)))) results))
       (ok (= 2 (length (scripted-requests backend))) "two requests")
       (ok (every #'third (scripted-requests backend)) "every request carried the token")))))

(deftest a-known-token-realm-saves-the-challenges-with-credentials-too
  "A registry with credentials (#186) asks the known realm for its tokens
   first, sending the credentials there, instead of sending them to the
   registry and taking a 401 for each repository."
  (call-with-batch-registry
   #'ghcr-like
   (lambda (backend)
     (registry-request-batch (list (list (make-registry "https://r.test") :get "/v2/ns/a/tags/list")
                                   (list (make-registry "https://r.test") :get "/v2/ns/b/tags/list")))
     (setf (scripted-requests backend) nil)
     (flet ((credentialed ()
              (make-registry "https://r.test"
                             :auth (cl-oci-client/auth:make-auth-config
                                    :username "u" :password "pw" :source "TEST"))))
       (let ((results (registry-request-batch
                       (list (list (credentialed) :get "/v2/ns/c/tags/list")
                             (list (credentialed) :get "/v2/ns/d/tags/list"))))
             (tokens (remove-if-not (lambda (r) (search "/token" (second r)))
                                    (scripted-requests backend)))
             (others (remove-if (lambda (r) (search "/token" (second r)))
                                (scripted-requests backend))))
         (ok (every (lambda (r) (and (consp r) (= 200 (second r)))) results))
         (ok (= 2 (length tokens)) "one token per repository")
         (ok (every (lambda (r) (eql 0 (search "Basic " (third r)))) tokens)
             "the token requests carried the credentials")
         (ok (every (lambda (r) (eql 0 (search "Bearer t-" (third r)))) others)
             "the registry got bearer tokens, not the credentials"))))))

;;; #582: the event loop batches run on. A connection belongs to the loop
;;; that opened it, so the batches of one operation keep their connections
;;; only when they run on one loop. A fake loop stands in for
;;; event-protocol's, which is loaded with the async backend only:
;;; SEND-ASYNC queues the answer, RUN delivers what is queued until STOP.

(defstruct fake-loop (queue '()) (stopped nil) (runs 0) (closed 0))

(defvar *fake-event-backend* nil)

(defvar *fake-loop* nil
  "The loop a batch runs on, bound by it as event-protocol's *EVENT-LOOP* is.")

(defvar *break-next-run* nil
  "True: the next RUN of a fake loop signals LEFT-MID-RUN and clears this.")

(define-condition left-mid-run (error) ())

(defclass queued-backend (scripted-backend) ())

(defmethod http-protocol:send-async ((backend queued-backend) client request
                                     &key callback error-callback)
  (declare (ignore client error-callback))
  ;; a request for the repository "leave" leaves the batch: a non-local
  ;; exit that is no error, as an interrupt is
  (when (search "/v2/leave/" (http-protocol:http-request-url request))
    (throw 'leave :left))
  (let ((el *fake-loop*))
    (setf (fake-loop-queue el)
          (append (fake-loop-queue el)
                  (list (lambda ()
                          (funcall callback
                                   (funcall (scripted-handler backend) request))))))))

(defun fake-event (name note-loop)
  "What %EVENT answers for NAME, on fake loops. NOTE-LOOP gets each new loop."
  (cond
    ((string= name "MAKE-EVENT-LOOP")
     (lambda (eb)
       (declare (ignore eb))
       (let ((el (make-fake-loop)))
         (funcall note-loop el)
         el)))
    ((string= name "RUN")
     (lambda (eb el &key stop-when-idle)
       (declare (ignore eb stop-when-idle))
       (incf (fake-loop-runs el))
       (setf (fake-loop-stopped el) nil)
       (when (shiftf *break-next-run* nil)
         (error 'left-mid-run))
       (loop until (fake-loop-stopped el)
             do (funcall (or (pop (fake-loop-queue el))
                             (error "the fake loop ~a is idle and not stopped" el))))))
    ((string= name "STOP")
     (lambda (eb el)
       (declare (ignore eb))
       (setf (fake-loop-stopped el) t)))
    ((string= name "CLOSE-EVENT-LOOP")
     (lambda (eb el)
       (declare (ignore eb))
       (incf (fake-loop-closed el))))
    ((string= name "SLEEP*")
     (lambda (eb el seconds &key callback)
       (declare (ignore eb el seconds callback))
       :timer))
    ((string= name "CANCEL")
     (lambda (eb timer)
       (declare (ignore eb timer))
       nil))
    (t (error "no fake for event-protocol's ~a" name))))

(defun call-with-fake-loops (fn)
  "Call FN with HTTP-EXCHANGE-BATCH running on fake loops, every request
   answered 200. FN gets a function of no arguments: (runs closes) of each
   loop made so far, oldest first."
  (with-fixture (stub function-stubs)
    (let* ((loops '())
           (backend (make-instance 'queued-backend
                                   :handler (lambda (request)
                                              (declare (ignore request))
                                              (respond 200 "{}"))))
           (http-protocol:*http-backend* backend)
           (cl-oci-client/http::*http-backend-kind* :async)
           (cl-oci-client/http::*http-clients* '())
           (cl-oci-client/http:*host-outcomes* (make-hash-table :test 'equal))
           (*break-next-run* nil))
      (funcall stub 'cl-oci-client/http::%make-event-backend (lambda () :fake-event-backend))
      (funcall stub 'cl-oci-client/http::%loop-variables
               (lambda () '(*fake-event-backend* *fake-loop*)))
      (funcall stub 'cl-oci-client/http::%event
               (lambda (name)
                 (fake-event name (lambda (el) (setf loops (append loops (list el)))))))
      (funcall fn (lambda ()
                    (loop for el in loops
                          collect (list (fake-loop-runs el) (fake-loop-closed el))))))))

(defun fake-batch (&rest names)
  "The statuses of one batch: a tag list request per name."
  (mapcar #'second
          (http-exchange-batch
           (loop for name in names
                 collect (list :method :get
                               :url (format nil "https://registry.test/v2/~a/tags/list" name)))
           :concurrency 4)))

(deftest issue-582-a-batch-alone-makes-a-loop-and-closes-it
  (call-with-fake-loops
   (lambda (loops)
     (ok (equal '(200 200 200) (fake-batch "a" "b" "c")))
     (ok (equal '(200 200) (fake-batch "d" "e")))
     (ok (equal '((1 1) (1 1)) (funcall loops))
         "a loop per batch, each run once and closed"))))

(deftest issue-582-the-batches-of-one-operation-run-on-one-loop
  (call-with-fake-loops
   (lambda (loops)
     (with-batch-connections ()
       (ok (equal '(200 200 200) (fake-batch "a" "b" "c")))
       (ok (equal '(200 200) (fake-batch "d" "e")))
       ;; an operation inside another shares its loop and leaves it open
       (with-batch-connections ()
         (ok (equal '(200 200) (fake-batch "f" "g"))))
       (ok (equal '((3 0)) (funcall loops))
           "one loop for three batches, open while the operation runs"))
     (ok (equal '((3 1)) (funcall loops))
         "closed once, when the outer operation ends"))))

(deftest issue-582-an-operation-returns-what-its-body-returns
  (call-with-fake-loops
   (lambda (loops)
     (ok (equal '(1 2) (multiple-value-list (with-batch-connections () (values 1 2)))))
     (ok (null (funcall loops)) "no batch, no loop"))))

(deftest issue-582-an-operation-that-unwinds-closes-its-loop
  (call-with-fake-loops
   (lambda (loops)
     (ok (signals (with-batch-connections ()
                    (fake-batch "a" "b")
                    (error 'left-mid-run))
                  'left-mid-run))
     (ok (equal '((1 1)) (funcall loops))))))

(deftest issue-582-a-loop-left-mid-run-is-not-used-again
  (call-with-fake-loops
   (lambda (loops)
     (with-batch-connections ()
       (setf *break-next-run* t)
       (ok (signals (fake-batch "a" "b") 'left-mid-run))
       (ok (equal '(200 200) (fake-batch "c" "d")))
       (ok (equal '((1 0) (1 0)) (funcall loops))
           "the next batch runs on a new loop"))
     (ok (equal '((1 0) (1 1)) (funcall loops))
         "the loop left mid-run is never closed, the one after it is"))))

(deftest issue-582-a-batch-left-before-its-end-does-not-keep-its-loop
  (call-with-fake-loops
   (lambda (loops)
     (with-batch-connections ()
       ;; "a" is in flight when the batch is left: on a kept loop its answer
       ;; would arrive in the next batch's run
       (ok (eq :left (catch 'leave (fake-batch "a" "leave"))))
       (ok (equal '((0 1)) (funcall loops))
           "the loop is closed at once")
       (ok (equal '(200 200) (fake-batch "c" "d")))
       (ok (equal '((0 1) (1 0)) (funcall loops))
           "the next batch runs on a new loop"))
     (ok (equal '((0 1) (1 1)) (funcall loops))))))
