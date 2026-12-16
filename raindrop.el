;;; raindrop.el --- Browse and manage Raindrop.io bookmarks -*- lexical-binding: t; -*-

;; Version: 1.1.0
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
;; Use / for a server search, c for a collection, and A for all bookmarks.
;; Press RET to visit, a to add, e to edit title and tags, M to move,
;; f to toggle favourite, d to trash, g to refresh, or q to quit.
;; M-x raindrop-add offers the URL at point in any buffer.  With a prefix
;; argument, choose a destination by name or numeric collection ID.
;;
;; M-x customize-group RET raindrop RET configures the default collection
;; (-1 for Unsorted), page size, and timeout for each network request.
;;
;; API reference: https://developer.raindrop.io/v1/raindrops

;;; Code:

(require 'auth-source)
(require 'browse-url)
(require 'crm)
(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'seq)
(require 'tabulated-list)
(require 'thingatpt)
(require 'url-parse)
(require 'url-util)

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

(defvar-local raindrop--collection 0 "Collection shown, or zero for all.")
(defvar-local raindrop--collection-name "All bookmarks" "Displayed collection label.")
(defvar-local raindrop--query "" "Search applied to the displayed rows.")
(defvar-local raindrop--changes nil "Confirmed writes during the current fetch.")
(defvar-local raindrop--stale nil "Non-nil if membership needs a server check.")
(defvar raindrop--writing nil "IDs with an outstanding write request.")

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
    (error "Connection failed (curl %d).  Refresh to check the remote state"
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
                 :command (list curl "--disable" "--silent" "--globoff" "--proto" "=https"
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
        (vector (if (eq t (alist-get 'important item)) "*" "")
                (raindrop--title item)
                (raindrop--text (string-join (alist-get 'tags item) ", "))
                (raindrop--text (alist-get 'link item)))))

(defun raindrop--status (&optional status)
  "Show the current scope, count and optional STATUS in the mode line."
  (let ((label (concat raindrop--collection-name
                       (unless (string-empty-p raindrop--query)
                         (concat " / " (raindrop--text raindrop--query))))))
    (setq mode-line-process
          (format " %s [%d]%s%s"
                  (replace-regexp-in-string "%" "%%" label)
                  (if raindrop--items (hash-table-count raindrop--items) 0)
                  (if raindrop--stale " (g to recheck)" "")
                  (or status (if raindrop--refresh-id " Loading" ""))))
    (force-mode-line-update)))

(defun raindrop--apply-change (id item)
  "Update ID from ITEM, or remove it for a confirmed deletion.
Only the server can decide whether a new item matches a search."
  (let* ((row (assq id tabulated-list-entries))
         (collection (alist-get '$id (alist-get 'collection item)))
         (searching (not (string-empty-p raindrop--query))))
    (when searching (setq raindrop--stale t))
    (cond
     ((or (null item) (equal collection -99)
          (and collection (/= raindrop--collection 0)
               (/= collection raindrop--collection)))
      (remhash id raindrop--items)
      (setq tabulated-list-entries (delq row tabulated-list-entries)))
     ((and (not collection) (/= raindrop--collection 0))
      (setq raindrop--stale t))
     ((or row (not searching))
      (let ((entry (raindrop--entry item)))
        (puthash id item raindrop--items)
        (if row (setcdr row (cdr entry))
          (push entry tabulated-list-entries)))))))

(defun raindrop--publish (collection name query items rows)
  "Display ITEMS and ROWS fetched for COLLECTION with NAME and QUERY."
  (setq raindrop--collection collection
        raindrop--collection-name name
        raindrop--query query
        raindrop--items items
        tabulated-list-entries rows
        raindrop--refresh-id nil
        raindrop--stale nil)
  ;; A page may have been read before a simultaneous edit completed.
  (dolist (change (nreverse raindrop--changes))
    (raindrop--apply-change (car change) (cdr change)))
  (setq raindrop--changes nil)
  (tabulated-list-print t)
  (raindrop--status))

(defun raindrop--fetch (collection name query)
  "Fetch all pages for COLLECTION with display NAME and search QUERY.
Keep the previous view usable until the new snapshot is complete."
  (unless (and (integerp raindrop-page-size) (<= 1 raindrop-page-size 50))
    (user-error "Set raindrop-page-size between 1 and 50"))
  (let ((target (current-buffer)) (ticket (gensym)) (size raindrop-page-size)
        (items (make-hash-table :test #'eql)) rows
        (params (concat (if (> collection 0) "&nested=false" "")
                        (unless (string-empty-p query)
                          (concat "&search=" (url-hexify-string query))))))
    (setq raindrop--refresh-id ticket raindrop--changes nil)
    (raindrop--status)
    (cl-labels
        ((current ()
           (and (buffer-live-p target)
                (eq ticket (buffer-local-value 'raindrop--refresh-id target))))
         (failed (reason)
           (when (current)
             (with-current-buffer target
               (setq raindrop--refresh-id nil raindrop--changes nil)
               (raindrop--status " Refresh failed"))
             (message "Raindrop refresh failed: %s" reason)))
         (receive (page reply)
           (let ((batch (alist-get 'items reply))
                 (count (alist-get 'count reply)))
             (unless (vectorp batch) (error "Missing bookmark array"))
             (seq-doseq (item batch)
               (let ((id (alist-get '_id item)))
                 (unless (and (integerp id) (> id 0))
                   (error "Missing bookmark ID"))
                 (unless (gethash id items)
                   (puthash id item items)
                   (push (raindrop--entry item) rows))))
             (if (and (= (length batch) size)
                      (not (and (natnump count)
                                (>= (* size (1+ page)) count))))
                 (fetch (1+ page))
               (with-current-buffer target
                 (raindrop--publish collection name query items (nreverse rows))))))
         (fetch (page)
           (condition-case err
               (raindrop--request
                "GET" (format "raindrops/%d?page=%d&perpage=%d%s"
                              collection page size params) nil
                (lambda (reply)
                  (when (current)
                    (condition-case err
                        (receive page reply)
                      (error (failed (error-message-string err))))))
                #'failed)
             (error (failed (error-message-string err))))))
      (fetch 0))))

(defun raindrop--refresh (&rest _ignored)
  "Refresh the displayed collection and search."
  (raindrop--fetch raindrop--collection raindrop--collection-name raindrop--query))

(defun raindrop--after-write (id item notice)
  "Apply a confirmed change to ID with ITEM and report NOTICE."
  (when-let* ((buffer (get-buffer raindrop--buffer)))
    (with-current-buffer buffer
      (when (derived-mode-p 'raindrop-mode)
        (when raindrop--refresh-id
          (push (cons id item) raindrop--changes))
        (when raindrop--items
          (raindrop--apply-change id item)
          (tabulated-list-print t t)
          (raindrop--status)))))
  (message "%s" notice))

(defun raindrop--write (method path body notice &optional original)
  "Send METHOD to PATH with BODY for ORIGINAL, then report NOTICE.
Reject overlapping writes to the same bookmark."
  (let ((id (alist-get '_id original)) submitted)
    (when (and id (memq id raindrop--writing))
      (user-error "This bookmark already has a pending change"))
    (when id (push id raindrop--writing))
    (unwind-protect
        (progn
          (raindrop--request
           method path body
           (lambda (reply)
             (setq raindrop--writing (delq id raindrop--writing))
             (let* ((item (alist-get 'item reply))
                    (returned (alist-get '_id item)))
               (cond
                ((equal method "DELETE")
                 (if (equal (alist-get 'modified reply) 0)
                     (message "Bookmark already moved or unavailable.  Refresh with g")
                   (raindrop--after-write id nil notice)))
                ((and (integerp returned) (> returned 0)
                      (or (null id) (= returned id)))
                 (raindrop--after-write returned item notice))
                (t (message "Raindrop returned no matching bookmark.  Refresh with g")))))
           (lambda (reason)
             (setq raindrop--writing (delq id raindrop--writing))
             (message "Raindrop: %s" reason)))
          (setq submitted t))
      (unless submitted (setq raindrop--writing (delq id raindrop--writing))))))

(defun raindrop--update (item fields notice)
  "Update FIELDS on ITEM and report NOTICE on success."
  (raindrop--write "PUT" (format "raindrop/%d" (alist-get '_id item))
                   fields notice item))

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

(defun raindrop--metadata (&rest paths)
  "Fetch completion candidates for PATHS, allowing the user to quit.
Start all requests before waiting.  Never open a minibuffer from a sentinel."
  (let ((waiting (length paths)) items problem)
    (message "Loading Raindrop choices…")
    (dolist (path paths)
      (raindrop--request
       "GET" path nil
       (lambda (reply)
         (let ((batch (alist-get 'items reply)))
           (if (vectorp batch)
               (setq items (append batch items))
             (setq problem "Missing choices in response")))
         (cl-decf waiting))
       (lambda (reason) (setq problem reason))))
    (while (and (> waiting 0) (not problem))
      (accept-process-output nil 0.05))
    (when problem (user-error "Raindrop: %s" problem))
    items))

(defun raindrop--collection-path (collection index)
  "Build a readable path for COLLECTION using its parents in INDEX."
  (let (parts visited)
    (while (and collection (not (memq (alist-get '_id collection) visited)))
      (push (alist-get '_id collection) visited)
      (push (raindrop--text (alist-get 'title collection)) parts)
      (setq collection (gethash (alist-get '$id (alist-get 'parent collection))
                                 index)))
    (string-join parts " / ")))

(defun raindrop--collection-choices (browse)
  "Return labelled collection IDs.  Include All bookmarks when BROWSE."
  (let ((index (make-hash-table :test #'eql)) choices)
    (dolist (entry (raindrop--metadata "collections" "collections/childrens"))
      (let ((id (alist-get '_id entry)))
        (when (and (integerp id) (> id 0))
          (puthash id entry index))))
    ;; The suffix disambiguates duplicate names, including sibling folders.
    (maphash (lambda (id entry)
               (push (cons (format "%s [%d]" (raindrop--collection-path entry index)
                                   id) id)
                     choices))
             index)
    (append (when browse '(("All bookmarks" . 0)))
            '(("Unsorted" . -1))
            (sort choices (lambda (a b) (string-lessp (car a) (car b)))))))

(defun raindrop--read-collection (prompt &optional browse)
  "Read a collection with PROMPT and return (LABEL . ID).
Allow All bookmarks only for BROWSE.  Accept a typed numeric ID too."
  (let* ((choices (condition-case err
                      (raindrop--collection-choices browse)
                    (error
                     (message "Collection names unavailable: %s" (error-message-string err))
                     nil)))
         (answer (if choices
                     (completing-read prompt choices nil nil)
                   (read-string "Collection ID (-1 for Unsorted): ")))
         (id (when (string-match-p "\\`\\(?:-1\\|[0-9]+\\)\\'" answer)
               (string-to-number answer))))
    (or (assoc answer choices)
        (when (and id (or browse (/= id 0)))
          (or (rassq id choices) (cons (format "Collection %d" id) id)))
        (user-error "Choose a collection name or enter its ID"))))

(defun raindrop--read-tags (initial)
  "Complete tags from the account, offering INITIAL as editable text."
  (let* ((crm-separator "[[:space:]]*,[[:space:]]*")
         (choices
          (condition-case err
              (delq nil (mapcar (lambda (tag) (alist-get '_id tag))
                                (raindrop--metadata "tags")))
            (error
             (message "Tag suggestions unavailable: %s" (error-message-string err))
             nil)))
         (input (completing-read-multiple "Tags (comma-separated): "
                                          choices nil nil initial)))
    (vconcat (delete-dups (delete "" (mapcar #'string-trim input))))))

;;;###autoload
(defun raindrop-add (url &optional title tags collection)
  "Save URL with optional TITLE and sequence of TAGS in COLLECTION.
Interactively, offer the URL at point and prompt for title and tags.
With a prefix argument, choose a destination collection by name or ID."
  (interactive
   (list (read-string "Bookmark URL: " (thing-at-point 'url t))
         (string-trim (read-string "Title (optional): "))
         (raindrop--read-tags nil)
         (when current-prefix-arg
           (cdr (raindrop--read-collection "Save in: ")))))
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
    (raindrop--update item `((title . ,title) (tags . ,tags)) "Bookmark updated")))

(defun raindrop-move ()
  "Move the bookmark at point to a collection chosen by name or ID."
  (interactive)
  (let* ((item (raindrop--at-point))
         (destination (raindrop--read-collection "Move to: "))
         (id (cdr destination)))
    (when (equal id (alist-get '$id (alist-get 'collection item)))
      (user-error "Bookmark is already in this collection"))
    (raindrop--update item `((collection . (($id . ,id))))
                      (format "Moved to %s" (car destination)))))

(defun raindrop-toggle-favourite ()
  "Toggle the favourite star of the bookmark at point."
  (interactive)
  (let* ((item (raindrop--at-point))
         (starred (eq (alist-get 'important item) t)))
    (raindrop--update item `((important . ,(if starred :false t)))
                      (if starred "Removed from favourites" "Added to favourites"))))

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
                       "Moved to Raindrop Trash" item))))

(defvar raindrop-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'raindrop-open)
    (define-key map (kbd "a") #'raindrop-add)
    (define-key map (kbd "e") #'raindrop-edit)
    (define-key map (kbd "/") #'raindrop-search)
    (define-key map (kbd "c") #'raindrop-collection)
    (define-key map (kbd "A") #'raindrop-list)
    (define-key map (kbd "M") #'raindrop-move)
    (define-key map (kbd "f") #'raindrop-toggle-favourite)
    (define-key map (kbd "d") #'raindrop-delete)
    map)
  "Keymap for `raindrop-mode'.")

(define-derived-mode raindrop-mode tabulated-list-mode "Raindrop"
  "Major mode for a table of personal Raindrop bookmarks.
\\{raindrop-mode-map}"
  (setq tabulated-list-format [("*" 1 t) ("Title" 42 t) ("Tags" 24 t) ("URL" 0 t)]
        tabulated-list-padding 1)
  (setq-local revert-buffer-function #'raindrop--refresh)
  (tabulated-list-init-header))

(defun raindrop--show (collection name query)
  "Open the list for COLLECTION with display NAME and QUERY."
  (pop-to-buffer (get-buffer-create raindrop--buffer))
  (unless (derived-mode-p 'raindrop-mode) (raindrop-mode))
  (raindrop--fetch collection name query))

;;;###autoload
(defun raindrop-list ()
  "Display all active bookmarks and clear collection and search filters."
  (interactive)
  (raindrop--show 0 "All bookmarks" ""))

;;;###autoload
(defun raindrop-collection ()
  "Browse a collection chosen by name or ID, clearing the current search."
  (interactive)
  (let ((choice (raindrop--read-collection "Browse: " t)))
    (raindrop--show (cdr choice) (car choice) "")))

;;;###autoload
(defun raindrop-search (query)
  "Search Raindrop for QUERY in the current collection or all bookmarks.
An empty query clears the search while keeping the current collection."
  (interactive (list (read-string "Search Raindrop: " raindrop--query)))
  (raindrop--show raindrop--collection raindrop--collection-name
                  (string-trim query)))

(provide 'raindrop)
;;; raindrop.el ends here
