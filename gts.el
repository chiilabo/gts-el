;;; gts.el --- Manage Google Tasks from Emacs -*- lexical-binding: t; -*-

;; Author: chiilabo <info@chiilabo.com>
;; URL: https://chiilabo.jp/
;; Version: 0.1.2
;; Package-Requires: ((emacs "31.1"))
;; Keywords: convenience
;; Copyright (c) 2026 chiilabo
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Use M-x gts-authorize to connect a Google account and M-x gts to
;; open a task list.  See README.md for the auth-source setup.
;;
;; Acknowledgments
;;
;; Thanks to the authors and contributors of both projects for helping
;; shape the design of this package.
;;
;; - gtasks (Go command-line client) <https://github.com/BRO3886/gtasks>
;; - gtasks.el (Emacs package) <https://github.com/thndrbrrr/gtasks>

;;; Code:

(require 'auth-source)
(require 'browse-url)
(require 'cl-lib)
(require 'gnutls)
(require 'json)
(require 'seq)
(require 'sqlite)
(require 'subr-x)
(require 'tabulated-list)
(require 'url)
(require 'url-http)
(require 'url-util)

(defgroup gts nil
  "Manage Google Tasks."
  :group 'applications)

(defcustom gts-client-id nil
  "Desktop OAuth client ID from Google Cloud.
When nil, use the login of the first matching gts-client entry in auth-source."
  :type '(choice (const nil) string))

(defvar url-http-end-of-headers)
(defvar url-http-response-status)
(defvar url-http-no-retry)

(defconst gts--oauth-host "oauth2.googleapis.com")
(defconst gts--token-url "https://oauth2.googleapis.com/token")
(defconst gts--auth-url "https://accounts.google.com/o/oauth2/v2/auth")
(defconst gts--tasks-url "https://tasks.googleapis.com/tasks/v1")
(defconst gts--scope "https://www.googleapis.com/auth/tasks")

(defvar gts--access nil "Cached access token as (CLIENT-ID TOKEN . EXPIRY).")
(defvar gts--pending-refresh nil "Unsaved refresh token as (CLIENT-ID . TOKEN).")
(defvar gts--refresh-waiters nil "Callbacks waiting for a token refresh.")
(defvar gts--authorization nil "Current browser authorization session.")

(cl-defstruct gts--session state verifier redirect server timer connections on-success)

(defun gts--problem-message (problem)
  (if (eq problem 'authorization-required)
      "Run M-x gts-authorize to authorize Google Tasks"
    problem))

(defun gts--auth-entry (client port &optional secret)
  (let ((auth-source-debug nil)
        (auth-source-do-cache nil))
    (car (apply #'auth-source-search
                :host gts--oauth-host :user client :port port
                :type 'netrc :require '(:host :user :port :secret)
                (when secret (list :create t :secret secret))))))

(defun gts--configured-client ()
  (or (gts--nonempty gts-client-id)
      (let ((entry (gts--auth-entry t "gts-client")))
        (when (and (equal (plist-get entry :host) gts--oauth-host)
                   (equal (plist-get entry :port) "gts-client"))
          (gts--nonempty (plist-get entry :user))))
      (user-error "Add a gts-client entry to your authinfo file")))

(defun gts--auth-secret (client port)
  (let* ((entry (gts--auth-entry client port))
         (secret (plist-get entry :secret)))
    (when (and (equal (plist-get entry :host) gts--oauth-host)
               (equal (plist-get entry :user) client)
               (equal (plist-get entry :port) port))
      (if (functionp secret) (funcall secret) secret))))

(defun gts--client-secret (client)
  (or (gts--auth-secret client "gts-client")
      (user-error "Add the gts-client entry to your authinfo file")))

;;;###autoload
(defun gts-save-authorization ()
  "Save the newly granted refresh token through auth-source.
If replacing an existing entry, remove that entry from authinfo first."
  (interactive)
  (pcase gts--pending-refresh
    (`(,client . ,token)
     (unless (equal (gts--auth-secret client "gts-refresh") token)
       (let ((save (plist-get (gts--auth-entry client "gts-refresh" token)
                              :save-function)))
         (unless save
           (if (gts--auth-secret client "gts-refresh")
               (user-error "Remove the existing gts-refresh entry and retry saving")
             (user-error "Configure a writable authinfo source and retry saving")))
         (let ((auth-source-debug nil)
               (message-log-max nil))
           (condition-case nil
               (funcall save)
             (error (user-error "Could not save Google Tasks authorization through auth-source"))))))
     (if (equal (gts--auth-secret client "gts-refresh") token)
         (progn
           (setq gts--pending-refresh nil)
           (message "Google Tasks authorization saved"))
       (message "Google Tasks authorization is available for this session")))
    (_ (user-error "There is no new Google Tasks authorization to save"))))

(defun gts--query (parameters)
  (mapconcat (pcase-lambda (`(,key ,value))
               (concat (url-hexify-string key) "=" (url-hexify-string value)))
             parameters "&"))

(defun gts--json-request (data)
  ;; url-http can combine multibyte headers with the body before checking
  ;; the request byte count.  Keep the JSON ASCII even for Unicode titles.
  (replace-regexp-in-string
   "[^[:ascii:]]"
   (lambda (text)
     (let ((code (aref text 0)))
       (if (< code #x10000)
           (format "\\u%04x" code)
         (let ((offset (- code #x10000)))
           (format "\\u%04x\\u%04x" (+ #xd800 (ash offset -10))
                   (+ #xdc00 (logand offset #x3ff)))))))
   (decode-coding-string (json-serialize data) 'utf-8) t t))

(defun gts--json-response ()
  (save-excursion
    (goto-char url-http-end-of-headers)
    (skip-chars-forward "\r\n")
    (let* ((body (decode-coding-region (point) (point-max) 'utf-8 t))
           (value (json-parse-string body :object-type 'hash-table)))
      (unless (hash-table-p value)
        (error "Expected a JSON object"))
      value)))

(defun gts--http (method url headers data callback)
  "Request URL asynchronously.  Call CALLBACK with JSON, error and HTTP status."
  ;; Use a single completion path so that a response and a timeout cannot
  ;; invoke the caller's callback twice.
  (let ((url-request-method method)
        (url-request-extra-headers headers)
        (url-request-data data)
        (url-automatic-caching nil)
        (url-max-redirections 0)
        (network-security-level 'high)
        (gnutls-verify-error t)
        retrieval timer done)
    (cl-labels
        ((finish (result problem status)
           (unless done
             (setq done t)
             (when timer (cancel-timer timer))
             (funcall callback result problem status)))
         (receive (status)
           (let ((buffer (current-buffer))
                 (http-status url-http-response-status)
                 result problem)
             (unwind-protect
                 (cond
                  ((and (integerp http-status) (<= 200 http-status 299)
                        (not (plist-get status :error)))
                   (condition-case nil
                       (setq result (gts--json-response))
                     (error (setq problem "Invalid Google response"))))
                  ((integerp http-status)
                   (setq problem (format "Google returned HTTP %d" http-status))
                   (when (and (equal url gts--token-url) (= http-status 400)
                              (equal (ignore-errors
                                       (gethash "error" (gts--json-response)))
                                     "invalid_grant"))
                     (setq problem 'authorization-required)))
                  (t (setq problem "Could not connect to Google")))
               (kill-buffer buffer))
             (finish result problem http-status))))
      (condition-case nil
          (setq retrieval (url-retrieve url #'receive nil t t))
        (error (finish nil "Could not connect to Google" nil)))
      (when (and (buffer-live-p retrieval) (not done))
        (with-current-buffer retrieval
          (setq-local url-max-redirections 0)
          ;; A lost response does not mean a write failed on the server.
          (setq-local url-http-no-retry t))
        (setq timer
              (run-at-time
               30 nil
               (lambda ()
                 (unless done
                   (unwind-protect
                       (finish nil "Google request timed out" nil)
                     (when (buffer-live-p retrieval)
                       (let ((process (get-buffer-process retrieval)))
                         (when (and process (process-live-p process))
                           (delete-process process)))
                       (when (buffer-live-p retrieval)
                         (kill-buffer retrieval))))))))))))

(defun gts--token-request (client secret parameters callback)
  (gts--http "POST" gts--token-url
             '(("Content-Type" . "application/x-www-form-urlencoded"))
             (gts--query (append `(("client_id" ,client)
                                    ("client_secret" ,secret))
                                  parameters))
             (lambda (result problem _status)
               (funcall callback result problem))))

(defun gts--nonempty (value)
  (and (stringp value) (not (string-empty-p value)) value))

(defun gts--cache-access (client result)
  (let ((token (gts--nonempty (gethash "access_token" result)))
        (lifetime (gethash "expires_in" result)))
    (when (and token (numberp lifetime) (> lifetime 0)
               (not (string-match-p "[\r\n]" token)))
      (setq gts--access (cons client (cons token (+ (float-time) lifetime))))
      token)))

(defun gts--refresh-access (client callback)
  (let (refresh secret problem)
    (condition-case err
        (setq refresh (or (and (equal (car gts--pending-refresh) client)
                               (cdr gts--pending-refresh))
                          (gts--auth-secret client "gts-refresh"))
              secret (and refresh (gts--client-secret client)))
      (user-error (setq problem (cadr err)))
      (error (setq problem "Could not read Google Tasks credentials")))
    (cond
     (problem (funcall callback nil problem))
     ((not refresh) (funcall callback nil 'authorization-required))
     (t
      (setq gts--refresh-waiters (list (cons client callback)))
      (gts--token-request
       client secret
       `(("grant_type" "refresh_token") ("refresh_token" ,refresh))
       (lambda (result error-message)
         (let* ((waiters (nreverse gts--refresh-waiters))
                (token (and result (gts--cache-access client result)))
                (replacement (and token (gts--nonempty (gethash "refresh_token" result)))))
           (setq gts--refresh-waiters nil)
           (when (and replacement (not (equal replacement refresh)))
             (setq gts--pending-refresh (cons client replacement))
             (message "Google supplied a new refresh token. Run M-x gts-save-authorization"))
           (dolist (waiter waiters)
             (funcall (cdr waiter) token
                      (unless token
                        (or error-message "Invalid Google token response")))))))))))

(defun gts--get-access (callback)
  "Call CALLBACK with an access token or a problem."
  (let ((client (condition-case err (gts--configured-client)
                  (user-error (funcall callback nil (cadr err)) nil)
                  (error (funcall callback nil "Could not read Google Tasks credentials") nil))))
    (when client
      (cond
       ((and (equal (car gts--access) client)
             (> (cddr gts--access) (+ (float-time) 30)))
        (funcall callback (cadr gts--access) nil))
       (gts--authorization
        (funcall callback nil "Google Tasks authorization is in progress"))
       (gts--refresh-waiters
        (if (equal (caar gts--refresh-waiters) client)
            (push (cons client callback) gts--refresh-waiters)
          (funcall callback nil "A Google Tasks token refresh is in progress")))
       (t (gts--refresh-access client callback))))))

(defun gts--oauth-random ()
  ;; On macOS SQLite 3.40+ uses ChaCha20 seeded from /dev/urandom.
  (unless (and (eq system-type 'darwin) (sqlite-available-p)
               (file-readable-p "/dev/urandom"))
    (user-error "Google Tasks authorization requires SQLite on macOS"))
  (let ((db (sqlite-open)))
    (unwind-protect
        (let ((version (caar (sqlite-select db "SELECT sqlite_version()"))))
          (when (version< version "3.40.0")
            (user-error "Google Tasks authorization requires SQLite 3.40 or later"))
          (base64url-encode-string
           (caar (sqlite-select db "SELECT randomblob(32)")) t))
      (sqlite-close db))))

(defun gts--stop-listener (session)
  (when-let* ((timer (gts--session-timer session)))
    (cancel-timer timer)
    (setf (gts--session-timer session) nil))
  (dolist (process (cons (gts--session-server session)
                         (gts--session-connections session)))
    (when (and process (process-live-p process))
      (delete-process process)))
  (setf (gts--session-connections session) nil))

;;;###autoload
(defun gts-cancel-authorization ()
  "Cancel Google Tasks authorization while waiting for the browser."
  (interactive)
  (let ((session gts--authorization))
    (unless (and session (gts--session-timer session))
      (user-error "Google Tasks is not waiting for the browser"))
    (setq gts--authorization nil)
    (gts--stop-listener session)
    (message "Google Tasks authorization canceled")))

(defun gts--browser-response (process status body)
  (unwind-protect
      (ignore-errors
        (process-send-string
         process
         (format (concat "HTTP/1.1 %s\r\nContent-Type: text/plain; charset=utf-8\r\n"
                         "Cache-Control: no-store\r\nConnection: close\r\n"
                         "Content-Length: %d\r\n\r\n%s")
                 status (string-bytes body) body)))
    (delete-process process)))

(defun gts--reply-and-stop (session process body)
  (setf (gts--session-connections session)
        (delq process (gts--session-connections session)))
  (gts--stop-listener session)
  (gts--browser-response process "200 OK" body))

(defun gts--callback (session client secret process chunk)
  (let ((request (concat (process-get process 'gts-request) chunk)))
    (cond
     ((> (string-bytes request) 16384)
      (gts--browser-response process "400 Bad Request" "Request too large."))
     ((not (string-match-p "\r\n\r\n" request))
      (process-put process 'gts-request request))
     (t
      (process-put process 'gts-request nil)
      (let* ((query (when (string-match "\\`GET /\\?\\([^ \r\n]+\\) HTTP/1\\.[01]\r\n" request)
                      (url-parse-query-string (match-string 1 request))))
             (state (cadr (assoc "state" query)))
             (code (gts--nonempty (cadr (assoc "code" query))))
             (denied (assoc "error" query)))
        (cond
         ((not (and (eq session gts--authorization)
                    (gts--session-timer session)
                    (equal state (gts--session-state session))
                    (or code denied)))
          (gts--browser-response process "400 Bad Request" "Invalid authorization response."))
         (denied
          (setq gts--authorization nil)
          (gts--reply-and-stop session process "Authorization declined. Return to Emacs.")
          (message "Google Tasks authorization declined"))
         (t
          (gts--reply-and-stop session process "Response received. Return to Emacs.")
          (gts--token-request
           client secret
           `(("grant_type" "authorization_code") ("code" ,code)
             ("redirect_uri" ,(gts--session-redirect session))
             ("code_verifier" ,(gts--session-verifier session)))
           (lambda (result problem)
             (setq gts--authorization nil)
             (let ((refresh (and result (gts--nonempty (gethash "refresh_token" result)))))
               (if (and refresh (gts--cache-access client result))
                   (progn
                     (setq gts--pending-refresh (cons client refresh))
                     (message "Google Tasks authorized. Run M-x gts-save-authorization to save")
                     (when-let* ((on-success (gts--session-on-success session)))
                       (funcall on-success)))
                 (message "gts: %s" (or (gts--problem-message problem)
                                        "Google did not return usable OAuth tokens")))))))))))))

;;;###autoload
(defun gts-authorize (&optional on-success)
  "Open Google's authorization page and wait for a loopback response.
Call ON-SUCCESS after receiving usable tokens, if provided."
  (interactive)
  ;; The desktop OAuth flow uses a temporary loopback listener and PKCE.
  ;; Keep the state and verifier in the session until Google responds.
  (when (or gts--authorization gts--refresh-waiters)
    (user-error "A Google Tasks authorization or token refresh is in progress"))
  (let* ((client (gts--configured-client))
         (secret (gts--client-secret client))
         (session (make-gts--session :state (gts--oauth-random)
                                     :on-success on-success
                                     :verifier (gts--oauth-random)))
         started)
    (unwind-protect
        (let* ((server
                (make-network-process
                 :name "gts-oauth" :host "127.0.0.1" :family 'ipv4
                 :service t :server t :noquery t :coding 'binary
                 :filter (lambda (process chunk)
                           (gts--callback session client secret process chunk))
                 :log (lambda (_server process _message)
                        (push process (gts--session-connections session)))
                 :sentinel (lambda (process _event)
                             (unless (process-live-p process)
                               (setf (gts--session-connections session)
                                     (delq process (gts--session-connections session)))))))
               (redirect (format "http://127.0.0.1:%s" (process-contact server :service)))
               (challenge (base64url-encode-string
                           (secure-hash 'sha256 (gts--session-verifier session) nil nil t) t)))
          (setf (gts--session-server session) server
                (gts--session-redirect session) redirect
                (gts--session-timer session)
                (run-at-time 180 nil
                             (lambda ()
                               (setq gts--authorization nil)
                               (gts--stop-listener session)
                               (message "Google Tasks authorization timed out"))))
          (setq gts--authorization session)
          (browse-url
           (concat gts--auth-url "?"
                   (gts--query
                    `(("client_id" ,client) ("redirect_uri" ,redirect)
                      ("response_type" "code") ("scope" ,gts--scope)
                      ("state" ,(gts--session-state session))
                      ("code_challenge" ,challenge) ("code_challenge_method" "S256")
                      ("access_type" "offline") ("prompt" "consent")))))
          (setq started t)
          (message "Waiting for Google authorization. Cancel with M-x gts-cancel-authorization"))
      (unless started
        (setq gts--authorization nil)
        (gts--stop-listener session)))))

(defun gts--api (method path parameters data callback)
  ;; Share token acquisition and JSON encoding across Tasks API requests.
  ;; Invalidate a rejected cached token so the next request can refresh it.
  (gts--get-access
   (lambda (token problem)
     (if problem
         (funcall callback nil problem)
       (gts--http
        method (concat gts--tasks-url path
                       (when parameters (concat "?" (gts--query parameters))))
        (cons (cons "Authorization" (concat "Bearer " token))
              (when data '(("Content-Type" . "application/json; charset=utf-8"))))
        (when data (gts--json-request data))
        (lambda (result error-message status)
          (when (and (eq status 401) (equal token (cadr gts--access)))
            (setq gts--access nil)
            (setq error-message "Google rejected access. Refresh or run M-x gts-authorize"))
          (funcall callback result error-message)))))))

(defun gts--resource-p (item)
  (and (hash-table-p item) (gts--nonempty (gethash "id" item))
       (stringp (gethash "title" item))))

(defun gts--pages (path parameters callback)
  (let (pages seen)
    (cl-labels
        ((fetch (token)
           (gts--api
            "GET" path (if token (cons (list "pageToken" token) parameters) parameters)
            nil
            (lambda (result problem)
              (if problem
                  (funcall callback nil problem)
                (let ((items (gethash "items" result []))
                      (next (gethash "nextPageToken" result)))
                  (cond
                   ((or (not (and (vectorp items) (cl-every #'gts--resource-p items)))
                        (and next (or (not (gts--nonempty next)) (member next seen))))
                    (funcall callback nil "Invalid Google Tasks list response"))
                   (t
                    (push (append items nil) pages)
                    (if next
                        (progn (push next seen) (fetch next))
                      (funcall callback (apply #'append (nreverse pages)) nil))))))))))
      (fetch nil))))

(defvar-local gts--list-id nil)
(defvar-local gts--busy nil)
(defvar-local gts--completion-marks nil)

(defun gts--read-last-list ()
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents (locate-user-emacs-file "gts-last-list.json"))
        (gts--nonempty (json-parse-string (buffer-string))))
    ((file-error json-error) nil)))

(defun gts--save-last-list (id)
  (let* ((file (locate-user-emacs-file "gts-last-list.json"))
         (directory (file-name-directory file))
         temporary)
    (condition-case nil
        (unwind-protect
            (progn
              (make-directory directory t)
              (setq temporary (make-temp-file (expand-file-name ".gts-last-list-" directory)))
              (let ((coding-system-for-write 'utf-8-unix))
                (write-region (json-serialize id) nil temporary nil 'silent))
              (rename-file temporary file t)
              (setq temporary nil))
          (when temporary (delete-file temporary)))
      (file-error (message "gts: Could not remember the selected task list")))))

(defun gts--task-path (&optional list-id)
  (format "/lists/%s/tasks" (url-hexify-string (or list-id gts--list-id))))

(defun gts--list-buffer (id)
  (cl-find id (buffer-list) :test #'equal
           :key (lambda (buffer)
                  (buffer-local-value 'gts--list-id buffer))))

(defun gts--one-line (title)
  (replace-regexp-in-string "[[:cntrl:]]" " " title))

(defun gts--row (task)
  (let ((due (gethash "due" task))
        (title (gethash "title" task)))
    (list (gethash "id" task)
          (vector (if (and (stringp due) (>= (length due) 10))
                      (substring due 0 10)
                    "")
                  (propertize (gts--one-line title) 'gts-task-title title)))))

(defun gts--print-entry (id columns)
  (let ((start (point)))
    (tabulated-list-print-entry id columns)
    (when (member id gts--completion-marks)
      (save-excursion
        (goto-char start)
        (tabulated-list-put-tag "D")))))

(defvar-keymap gts-mode-map
  :doc "Keymap for a Google Tasks list."
  "g" #'gts-refresh
  "l" #'gts-select-list
  "a" #'gts-add
  "e" #'gts-edit
  "d" #'gts-mark-for-completion
  "u" #'gts-unmark
  "x" #'gts-complete)

(define-derived-mode gts-mode tabulated-list-mode "Google Tasks"
  "Major mode for a Google Tasks list."
  ;; Reserve space for completion marks and restore them whenever
  ;; tabulated-list redraws a row.
  (setq tabulated-list-format [("Due" 10 t) ("Task" 40 t)]
        tabulated-list-padding 2
        tabulated-list-printer #'gts--print-entry)
  (tabulated-list-init-header))

(defun gts--require-ready ()
  (unless (and (derived-mode-p 'gts-mode) gts--list-id)
    (user-error "Open a Google Tasks list with M-x gts"))
  (when gts--busy
    (user-error "A request for this task list is in progress")))

(defun gts--start-request (start)
  (let ((buffer (current-buffer)) started)
    (setq gts--busy t)
    (unwind-protect
        (progn (funcall start) (setq started t))
      (when (and (not started) (buffer-live-p buffer))
        (with-current-buffer buffer (setq gts--busy nil))))))

(defun gts--refresh (callback)
  (gts--require-ready)
  (let ((buffer (current-buffer)))
    (gts--start-request
     (lambda ()
       (gts--pages
        (gts--task-path)
        '(("showCompleted" "false") ("showHidden" "false") ("showDeleted" "false")
          ("maxResults" "100"))
        (lambda (tasks problem)
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (setq gts--busy nil)
              (unless problem
                (setq tabulated-list-entries (mapcar #'gts--row tasks)
                      gts--completion-marks
                      (seq-filter (lambda (id) (assoc id tabulated-list-entries))
                                  gts--completion-marks))
                (tabulated-list-print t)
                (unless tasks (message "No unfinished tasks")))
              (funcall callback problem)))))))))

(defun gts-refresh ()
  "Fetch all unfinished tasks for the current list."
  (interactive)
  (gts--refresh (lambda (problem)
                  (when problem (message "gts: %s" (gts--problem-message problem))))))

(defun gts--checked-title (title)
  (let ((text (string-trim title)))
    (when (string-empty-p text) (user-error "Enter a task title"))
    text))

(defun gts--write-title (list-id title callback &optional task-id)
  "Insert TITLE or update TASK-ID in LIST-ID, then call CALLBACK with a problem."
  (let* ((buffer (gts--list-buffer list-id))
         (path (gts--task-path list-id))
         (method (if task-id "PATCH" "POST")))
    (when task-id
      (setq path (concat path "/" (url-hexify-string task-id))))
    (cl-labels
        ((start ()
           (gts--api
            method path nil `((title . ,title))
            (lambda (_result problem)
              (when (buffer-live-p buffer)
                (with-current-buffer buffer (setq gts--busy nil)))
              (funcall callback problem)
              (unless problem
                (when-let* ((list-buffer (gts--list-buffer list-id)))
                  (with-current-buffer list-buffer
                    (unless gts--busy (gts-refresh)))))))))
      (if (buffer-live-p buffer)
          (with-current-buffer buffer
            (if gts--busy
                (funcall callback "A request for this task list is in progress")
              (gts--start-request #'start)))
        (start)))))

(defun gts-add (title)
  "Create a task with TITLE in the displayed list."
  (interactive (progn (gts--require-ready) (list (read-string "New task: "))))
  (gts--require-ready)
  (gts--write-title
   gts--list-id (gts--checked-title title)
   (lambda (problem)
     (when problem
       (message "gts: %s. Press g to check the list before retrying"
                (gts--problem-message problem))))))

(defun gts--task-at-point ()
  (or (tabulated-list-get-id) (user-error "Move point to a task row")))

(defvar-local gts--edit-list-id nil)
(defvar-local gts--edit-task-id nil)

(defvar-keymap gts-edit-mode-map
  :doc "Keymap for editing a Google Tasks title."
  "C-x C-s" #'gts-edit-save
  "C-x C-k" #'gts-edit-cancel)

(define-derived-mode gts-edit-mode text-mode "GTS Edit"
  "Major mode for editing a Google Tasks title."
  (setq-local header-line-format "C-x C-s Save title    C-x C-k Cancel"))

(defun gts-edit ()
  "Edit the current task's title in a separate buffer."
  (interactive)
  (gts--require-ready)
  (let* ((list-id gts--list-id)
         (task-id (gts--task-at-point))
         (display-title (aref (tabulated-list-get-entry) 1))
         (title (or (get-text-property 0 'gts-task-title display-title)
                    display-title))
         (existing
          (cl-find-if (lambda (buffer)
                        (and (equal list-id (buffer-local-value 'gts--edit-list-id buffer))
                             (equal task-id (buffer-local-value 'gts--edit-task-id buffer))))
                      (buffer-list)))
         (buffer (or existing (generate-new-buffer "*Google Task: Edit*"))))
    (unless existing
      (with-current-buffer buffer
        (gts-edit-mode)
        (setq gts--edit-list-id list-id
              gts--edit-task-id task-id)
        (insert title)
        (goto-char (point-min))
        (set-buffer-modified-p nil)))
    (pop-to-buffer buffer)))

(defun gts--close-editor (buffer)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (set-buffer-modified-p nil)
      (if (eq (window-buffer (selected-window)) buffer)
          (quit-window t)
        (kill-buffer buffer)))))

(defun gts-edit-save ()
  "Save the edited task title and close the editor on success."
  (interactive)
  (unless (derived-mode-p 'gts-edit-mode)
    (user-error "Open a task editor with gts-edit"))
  (when gts--busy (user-error "Task title is being saved"))
  (let ((buffer (current-buffer))
        (list-id gts--edit-list-id)
        (task-id gts--edit-task-id)
        (title (gts--checked-title (buffer-substring-no-properties (point-min) (point-max)))))
    (gts--start-request
     (lambda ()
       (gts--write-title
        list-id title
        (lambda (problem)
          (if problem
              (progn
                (when (buffer-live-p buffer)
                  (with-current-buffer buffer
                    (setq gts--busy nil buffer-read-only nil)))
                (message "gts: %s. The edited title has been kept"
                         (gts--problem-message problem)))
            (gts--close-editor buffer)
            (message "Google Tasks title updated")))
        task-id)))
    ;; Prevent further changes to the submitted title while saving.
    (when (and (buffer-live-p buffer) (buffer-local-value 'gts--busy buffer))
      (with-current-buffer buffer (setq buffer-read-only t)))))

(defun gts-edit-cancel ()
  "Discard the edited title and close the editor."
  (interactive)
  (unless (derived-mode-p 'gts-edit-mode)
    (user-error "Open a task editor with gts-edit"))
  (when gts--busy (user-error "Task title is being saved"))
  (gts--close-editor (current-buffer)))

(defun gts-mark-for-completion ()
  "Mark the current task for completion and move to the next row."
  (interactive)
  (gts--require-ready)
  (cl-pushnew (gts--task-at-point) gts--completion-marks :test #'equal)
  (tabulated-list-put-tag "D" t))

(defun gts-unmark ()
  "Clear the completion mark and move to the next row."
  (interactive)
  (gts--require-ready)
  (setq gts--completion-marks (delete (gts--task-at-point) gts--completion-marks))
  (tabulated-list-put-tag "" t))

(defun gts--complete-next (path ids)
  (if (null ids)
      (gts-refresh)
    (let ((buffer (current-buffer))
          (id (car ids)))
      (gts--start-request
       (lambda ()
         (gts--api
          "PATCH" (concat path "/" (url-hexify-string id)) nil '((status . "completed"))
          (lambda (_result problem)
            (when (buffer-live-p buffer)
              (with-current-buffer buffer
                (setq gts--busy nil)
                (if problem
                    (message "gts: %s. Remaining tasks are still marked. Press g before retrying"
                             (gts--problem-message problem))
                  (setq gts--completion-marks (delete id gts--completion-marks)
                        tabulated-list-entries (assoc-delete-all id tabulated-list-entries))
                  (tabulated-list-print t)
                  (gts--complete-next path (cdr ids))))))))))))

(defun gts-complete ()
  "Complete the tasks marked with `gts-mark-for-completion'."
  (interactive)
  (gts--require-ready)
  (unless gts--completion-marks (user-error "No tasks are marked for completion"))
  (when (y-or-n-p (format "Complete %d marked task(s)? " (length gts--completion-marks)))
    (gts--complete-next (gts--task-path) (reverse gts--completion-marks))))

(defun gts--open-list (item &optional on-error)
  (let* ((id (gethash "id" item))
         (title (gts--one-line (gethash "title" item)))
         (existing (gts--list-buffer id))
         (buffer (or existing (generate-new-buffer (format "*Google Tasks: %s*" title)))))
    (with-current-buffer buffer
      (unless existing
        (gts-mode)
        (setq gts--list-id id))
      (if gts--busy
          (message "A request for this task list is in progress")
        (gts--refresh
         (lambda (problem)
           (cond
            (problem
             (unless existing (kill-buffer buffer))
             (if on-error (funcall on-error problem)
               (message "gts: %s" (gts--problem-message problem))))
            (t
             (pop-to-buffer buffer)
             (unless on-error (gts--save-last-list id))))))))))

(defun gts--choose-list (items problem &optional on-choice)
  (cond
   (problem (message "gts: %s" (gts--problem-message problem)))
   ((null items) (message "No Google Tasks lists"))
   ((active-minibuffer-window) (message "Close the minibuffer and retry the Google Tasks command"))
   (t
    (let ((seen (make-hash-table :test #'equal))
          choices)
      (dolist (item items)
        (let* ((title (gts--one-line (gethash "title" item)))
               (label title)
               (index 1))
          (while (gethash label seen)
            (setq label (format "%s (%d)" title (cl-incf index))))
          (puthash label t seen)
          (push (cons label item) choices)))
      (setq choices (nreverse choices))
      (condition-case nil
          (let ((choice (completing-read "Google Tasks list: " choices nil t)))
            (when-let* ((item (cdr (assoc choice choices))))
              (funcall (or on-choice #'gts--open-list) item)))
        (quit nil))))))

(defun gts--load-lists (callback &optional after-authorization)
  (gts--pages
   "/users/@me/lists" nil
   (lambda (items problem)
     (run-at-time
      0 nil
      (lambda ()
        (if (and (eq problem 'authorization-required) (not after-authorization))
            (condition-case err
                (gts-authorize (lambda () (gts--load-lists callback t)))
              (user-error (message "gts: %s" (cadr err)))
              (error (message "gts: Could not start Google Tasks authorization")))
          (funcall callback items problem)))))))

;;;###autoload
(defun gts-select-list ()
  "Choose a Google Tasks list and open its unfinished tasks."
  (interactive)
  (gts--load-lists #'gts--choose-list))

(defun gts--send-task-to-list (item title &optional remember)
  (let ((id (gethash "id" item)))
    (gts--write-title
     id title
     (lambda (problem)
       (if problem
           (message "gts: %s. Check the task list before retrying"
                    (gts--problem-message problem))
         (when remember (gts--save-last-list id))
         (message "Task added to Google Tasks"))))))

;;;###autoload
(defun gts-send-task (title)
  "Add the selected text as TITLE to the last selected Google Tasks list.
If there is no available remembered list, choose one and remember it."
  (interactive
   (progn
     (unless (use-region-p) (user-error "Select a task title first"))
     (list (buffer-substring-no-properties (region-beginning) (region-end)))))
  (let ((text (gts--checked-title title))
        (id (gts--read-last-list)))
    (gts--load-lists
     (lambda (items problem)
       (let ((item (and (not problem) id
                        (cl-find id items :test #'equal
                                 :key (lambda (entry) (gethash "id" entry))))))
         (if item
             (gts--send-task-to-list item text)
           (gts--choose-list items problem
                             (lambda (choice)
                               (gts--send-task-to-list choice text t)))))))))

(defun gts--resume-list (items problem)
  (let* ((id (and (not problem) (gts--read-last-list)))
         (item (and id (cl-find id items :test #'equal
                               :key (lambda (entry) (gethash "id" entry))))))
    (if item
        (gts--open-list item
                        (lambda (failure)
                          (message "gts: Could not open the last list. %s"
                                   (gts--problem-message failure))
                          (run-at-time 0 nil #'gts--choose-list items nil)))
      (gts--choose-list items problem))))

;;;###autoload
(defun gts ()
  "Open the last Google Tasks list, or ask which list to open.
Start browser authorization when Google Tasks requires it."
  (interactive)
  ;; Fetch the available lists before resolving the remembered list ID.
  ;; gts--load-lists also handles authorization and resumes the operation.
  (gts--load-lists #'gts--resume-list))

(provide 'gts)
;;; gts.el ends here
