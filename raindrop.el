;;; raindrop.el --- Browse and manage Raindrop.io bookmarks -*- lexical-binding: t; -*-

;; Version: 1.0.0
;; Package-Requires: ((emacs "28.1"))
;; Keywords: hypermedia, convenience
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Install with M-x package-install-file.  Requires curl 7.43 or newer
;; on the local exec-path and an Emacs build with native JSON support.
;;
;; For personal use, create an app at https://app.raindrop.io/settings/integrations
;; and copy its Test token.  With an OpenPGP key configured in Emacs,
;; visit ~/.authinfo.gpg and add this line, substituting your token:
;;
;;   machine api.raindrop.io login raindrop password YOUR_TOKEN
;;
;; Save the encrypted file.  Other auth-source backends work too.
;; After rotating a cached token, run M-x auth-source-forget-all-cached.
;;
;; M-x raindrop-list lists all active bookmarks, newest first.
;; Press RET to visit, a to add, e to edit title and tags, d to trash,
;; g to refresh, or q to quit.  Use M-x isearch-forward to find text
;; and click a column heading to sort.  M-x raindrop-add also works
;; outside the list and offers the URL at point as its default.
;;
;; M-x customize-group RET raindrop RET configures the destination
;; collection, page size, and network timeout.  New bookmarks go to
;; Unsorted by default.  C-u M-x raindrop-add prompts for a different
;; collection ID (the number in the collection's Raindrop web URL).
;;
;; API reference: https://developer.raindrop.io/v1/raindrops

;;; Code:

(require 'auth-source)
(require 'browse-url)
(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'seq)
(require 'tabulated-list)
(require 'thingatpt)
(require 'url-parse)

(defgroup raindrop nil
  "Manage personal Raindrop.io bookmarks."
  :group 'hypermedia
  :prefix "raindrop-")

(defcustom raindrop-default-collection -1
  "Collection ID for new bookmarks.  Use -1 for Unsorted."
  :type 'integer)

(defcustom raindrop-page-size 50
  "Number of bookmarks requested per API call, from 1 through 50."
  :type 'integer)

(defcustom raindrop-request-timeout 30
  "Maximum seconds allowed for each individual API request."
  :type 'natnum)

(defconst raindrop--buffer "*Raindrop*")
(defconst raindrop--api "https://api.raindrop.io/rest/v1/")
(defvar-local raindrop--items nil "Displayed bookmarks keyed by integer ID.")
(defvar-local raindrop--refresh-id nil "Identity of the latest list request.")

(defun raindrop--token ()
  "Get the personal bearer token from `auth-source'."
  (let* ((entry (car (auth-source-search :host "api.raindrop.io"
                                         :user "raindrop" :require '(:secret)
                                         :max 1)))
         (secret (plist-get entry :secret))
         (token (if (functionp secret) (funcall secret) secret)))
    (unless (and (stringp token)
                 (string-match-p "\\`[A-Za-z0-9._~+/-]+=*\\'" token))
      (user-error "Set the auth-source password for raindrop at api.raindrop.io"))
    token))

(defun raindrop--response (proc)
  "Read the JSON reply and trailing curl HTTP status from PROC's buffer."
  (unless (and (eq (process-status proc) 'exit)
               (zerop (process-exit-status proc)))
    (error "Connection failed (curl %d). Refresh to check the remote state"
           (process-exit-status proc)))
  (goto-char (point-max))
  (beginning-of-line)
  (unless (looking-at "[0-9]\\{3\\}\\'")
    (error "Missing HTTP status"))
  (let ((status (string-to-number (match-string 0))))
    (unless (<= 200 status 299)
      (error "HTTP %d%s" status
             (pcase status
               (401 " — check your Raindrop token")
               (403 " — access denied")
               (429 " — rate limit reached, try again later")
               (_ ""))))
    (delete-region (point) (point-max))
    (goto-char (point-min))
    (let ((reply (json-parse-buffer :object-type 'alist :null-object nil)))
      (unless (eq (alist-get 'result reply) t)
        (error "Raindrop declined the request"))
      reply)))

(defun raindrop--request (method path body success failure)
  "Send METHOD to API PATH with optional JSON BODY asynchronously.
Call SUCCESS with the parsed reply or FAILURE with a diagnostic string.
Synchronous setup errors are signalled directly to the caller."
  (unless (and (integerp raindrop-request-timeout) (> raindrop-request-timeout 0))
    (user-error "Set raindrop-request-timeout to a positive integer"))
  (let* ((default-directory temporary-file-directory)
         (curl (or (executable-find "curl") (user-error "Install curl first")))
         ;; Backslash and double quote are curl's quoted-config metacharacters.
         ;; JSON serialization already escapes control characters inside fields.
         (config (concat "header = \"Authorization: Bearer " (raindrop--token) "\"\n"
                         (when body
                           (concat "data-raw = \""
                                   (replace-regexp-in-string
                                    "[\\\\\"]" (lambda (s) (concat "\\" s))
                                    (json-serialize body) t t)
                                   "\"\n"))))
         (buffer (generate-new-buffer " *raindrop-http*"))
         proc handed-off)
    ;; Send credentials via stdin.  No shell, curlrc, redirects, or
    ;; automatic write retries.  Always run locally, even from TRAMP.
    (unwind-protect
        (progn
          (setq proc
                (make-process
                 :name "raindrop-http" :buffer buffer :connection-type 'pipe
                 :coding 'utf-8-unix :noquery t
                 :command (list curl "--disable" "--silent" "--proto" "=https"
                                "--max-time" (number-to-string raindrop-request-timeout)
                                "--request" method "--header" "Accept: application/json"
                                "--header" "Content-Type: application/json"
                                "--write-out" "\n%{http_code}" "--config" "-"
                                "--url" (concat raindrop--api path))
                 :sentinel
                 (lambda (process _event)
                   (when (memq (process-status process) '(exit signal))
                     (let (reply problem)
                       (unwind-protect
                           (condition-case err
                               (with-current-buffer buffer
                                 (setq reply (raindrop--response process)))
                             (json-parse-error (setq problem "Invalid JSON response"))
                             (error (setq problem (error-message-string err))))
                         (when (buffer-live-p buffer) (kill-buffer buffer)))
                       (if problem (funcall failure problem)
                         (funcall success reply)))))))
          (process-send-string proc config)
          (process-send-eof proc)
          ;; The sentinel now owns the response buffer.
          (setq handed-off t))
      (unless handed-off
        (when (and proc (process-live-p proc))
          (set-process-sentinel proc #'ignore)
          (delete-process proc))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(defun raindrop--text (s)
  "Format S as a single table cell or minibuffer label."
  (replace-regexp-in-string "[[:cntrl:]]+" " " (or s "")))

(defun raindrop--title (item)
  "Return ITEM's title, falling back to its link."
  (let ((title (alist-get 'title item)))
    (raindrop--text (if (string-empty-p (or title "")) (alist-get 'link item) title))))

(defun raindrop--entry (item)
  "Make a tabulated list row for ITEM."
  (list (alist-get '_id item)
        (vector (raindrop--title item)
                (raindrop--text (string-join (alist-get 'tags item) ", "))
                (raindrop--text (alist-get 'link item)))))

(defun raindrop--refresh (&rest _ignored)
  "Fetch all pages and replace the displayed snapshot when complete."
  (unless (and (integerp raindrop-page-size) (<= 1 raindrop-page-size 50))
    (user-error "Set raindrop-page-size between 1 and 50"))
  (let ((target (current-buffer)) (ticket (gensym)) (size raindrop-page-size)
        (items (make-hash-table :test #'eql)) rows)
    (setq raindrop--refresh-id ticket mode-line-process " Loading")
    (force-mode-line-update)
    (cl-labels
        ((current ()
           (and (buffer-live-p target)
                (eq ticket (buffer-local-value 'raindrop--refresh-id target))))
         (failed (reason)
           (when (current)
             (with-current-buffer target
               (setq mode-line-process " Refresh failed")
               (force-mode-line-update))
             (message "Raindrop refresh failed: %s" reason)))
         (fetch (page)
           (condition-case err
               (raindrop--request
                "GET" (format "raindrops/0?page=%d&perpage=%d" page size) nil
                (lambda (reply)
                  (when (current)
                    (condition-case err
                        (let ((batch (alist-get 'items reply)))
                          (unless (vectorp batch) (error "Missing bookmark array"))
                          (seq-doseq (item batch)
                            (let ((id (alist-get '_id item)))
                              (unless (and (integerp id) (> id 0))
                                (error "Missing bookmark ID"))
                              (unless (gethash id items)
                                (puthash id item items)
                                (push (raindrop--entry item) rows))))
                          (if (= (length batch) size)
                              (fetch (1+ page))
                            (with-current-buffer target
                              (setq raindrop--items items
                                    tabulated-list-entries (nreverse rows)
                                    mode-line-process (format " [%d]" (hash-table-count items)))
                              (tabulated-list-print t)
                              (force-mode-line-update))))
                      (error (failed (error-message-string err))))))
                #'failed)
             (error (failed (error-message-string err))))))
      (fetch 0))))

(defun raindrop--after-change (notice)
  "Report NOTICE and refresh an existing bookmark list."
  (message "%s" notice)
  (when-let* ((buffer (get-buffer raindrop--buffer)))
    (with-current-buffer buffer
      (when (derived-mode-p 'raindrop-mode) (raindrop--refresh)))))

(defun raindrop--write (method path body notice)
  "Send a mutation to PATH with METHOD and BODY, then report NOTICE."
  (raindrop--request method path body
                     (lambda (_) (raindrop--after-change notice))
                     (lambda (reason) (message "Raindrop: %s" reason))))

(defun raindrop--at-point ()
  "Return the displayed bookmark at point."
  (or (and raindrop--items (gethash (tabulated-list-get-id) raindrop--items))
      (user-error "Place point on a Raindrop bookmark")))

(defun raindrop--web-url (url)
  "Return URL if it is an absolute HTTP or HTTPS bookmark link."
  (let ((parsed (url-generic-parse-url url)))
    (unless (and (member (url-type parsed) '("http" "https"))
                 (not (string-empty-p (or (url-host parsed) "")))
                 (not (string-match-p "[[:space:][:cntrl:]]" url)))
      (user-error "Enter an absolute HTTP or HTTPS URL"))
    url))

(defun raindrop--read-tags (initial)
  "Read comma-separated tags, offering INITIAL as editable text."
  (vconcat (delete-dups
            (split-string (read-string "Tags (comma-separated): " initial)
                          "," t "[[:space:]]+"))))

;;;###autoload
(defun raindrop-add (url &optional title tags collection)
  "Save URL with optional TITLE and sequence of TAGS in COLLECTION.
Interactively, offer the URL at point and prompt for title and tags.
With a prefix argument, also ask for a destination collection ID."
  (interactive
   (list (read-string "Bookmark URL: " (thing-at-point 'url t))
         (string-trim (read-string "Title (optional): "))
         (raindrop--read-tags nil)
         (when current-prefix-arg
           (read-number "Collection ID (-1 for Unsorted): " raindrop-default-collection))))
  (let ((dest (or collection raindrop-default-collection)))
    (unless (and (integerp dest) (or (= dest -1) (> dest 0)))
      (user-error "Choose a positive collection ID or -1 for Unsorted"))
    (raindrop--write
     "POST" "raindrop"
     `((link . ,(raindrop--web-url url)) (collection . (($id . ,dest)))
       (tags . ,(vconcat tags))
       ,@(if (string-empty-p (or title ""))
             `((pleaseParse . ,(make-hash-table)))
           `((title . ,title))))
     "Bookmark saved to Raindrop")))

(defun raindrop-open ()
  "Open the bookmark at point with `browse-url'."
  (interactive)
  (browse-url (raindrop--web-url (alist-get 'link (raindrop--at-point)))))

(defun raindrop-edit ()
  "Edit the title and tags of the bookmark at point."
  (interactive)
  (let* ((item (raindrop--at-point))
         (title (read-string "Title: " (alist-get 'title item)))
         (tags (raindrop--read-tags (string-join (alist-get 'tags item) ", "))))
    (raindrop--write "PUT" (format "raindrop/%d" (alist-get '_id item))
                     `((title . ,title) (tags . ,tags)) "Bookmark updated")))

(defun raindrop-delete ()
  "Ask for confirmation and move the bookmark at point to Trash."
  (interactive)
  (let* ((item (raindrop--at-point))
         (collection (alist-get '$id (alist-get 'collection item))))
    (unless (and (integerp collection) (or (> collection 0) (= collection -1)))
      (user-error "Bookmark has no active collection.  Refresh the list"))
    (when (yes-or-no-p (format "Move “%s” to Raindrop Trash? " (raindrop--title item)))
      ;; Scope deletion to the original collection and a single ID.  A
      ;; stale row cannot delete a bookmark that has already reached Trash.
      (raindrop--write "DELETE" (format "raindrops/%d" collection)
                       `((ids . ,(vector (alist-get '_id item))))
                       "Trash request completed"))))

(defvar raindrop-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'raindrop-open)
    (define-key map (kbd "a") #'raindrop-add)
    (define-key map (kbd "e") #'raindrop-edit)
    (define-key map (kbd "d") #'raindrop-delete)
    map)
  "Keymap for `raindrop-mode'.")

(define-derived-mode raindrop-mode tabulated-list-mode "Raindrop"
  "Major mode for a table of personal Raindrop bookmarks.
\\{raindrop-mode-map}"
  (setq tabulated-list-format [("Title" 42 t) ("Tags" 24 t) ("URL" 0 t)]
        tabulated-list-padding 1)
  (setq-local revert-buffer-function #'raindrop--refresh)
  (tabulated-list-init-header))

;;;###autoload
(defun raindrop-list ()
  "Display and refresh all bookmarks outside Trash."
  (interactive)
  (pop-to-buffer (get-buffer-create raindrop--buffer))
  (unless (derived-mode-p 'raindrop-mode) (raindrop-mode))
  (raindrop--refresh))

(provide 'raindrop)
;;; raindrop.el ends here
