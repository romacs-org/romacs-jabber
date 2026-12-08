;;; romacs-jabber-media.el --- Inline images, link previews & avatars  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Non-blocking inline image rendering (with +/-/0 zoom), automatic OpenGraph
;; link previews, and XEP-0084/0153 avatar caching and publishing.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)

(declare-function romacs-jabber--pick-account "romacs-jabber" (&optional account))

(defcustom romacs-jabber-chat-display-images nil
  "When non-nil, automatically fetch and render inline images for image URLs.
Defaults to nil so opening a transcript never makes automatic third-party
HTTP requests unless explicitly opted in."
  :type 'boolean
  :group 'romacs-jabber)

(defcustom romacs-jabber-chat-display-link-previews nil
  "When non-nil, automatically fetch quiet link previews for shared HTTP(S) URLs.
Defaults to nil so opening a transcript never makes automatic third-party
HTTP requests unless explicitly opted in."
  :type 'boolean
  :group 'romacs-jabber)

(defcustom romacs-jabber-image-max-width 480
  "Default maximum pixel width for inline chat images."
  :type 'natnum
  :group 'romacs-jabber)

(defcustom romacs-jabber-image-max-height 320
  "Default maximum pixel height for inline chat images."
  :type 'natnum
  :group 'romacs-jabber)

(defcustom romacs-jabber-image-max-bytes 5242880
  "Maximum image size in bytes fetched for inline display."
  :type 'natnum
  :group 'romacs-jabber)

(defvar romacs-jabber-media--avatars (make-hash-table :test #'equal)
  "Cache mapping (ACCOUNT . JID) to local avatar file path.")

(defvar-local romacs-jabber-media--previewed-urls nil
  "Hash table of URLs already fetched or rejected in this chat buffer.")

(defvar-local romacs-jabber-media--generation 0
  "Redraw generation counter invalidating in-flight media/preview callbacks.")

(defconst romacs-jabber-media--image-ext-re
  "\\.\\(?:png\\|jpe?g\\|gif\\|webp\\|svg\\)\\(?:[?#].*\\)?\\'"
  "Regexp matching URLs that likely point to images.")

(defconst romacs-jabber-media--url-re
  "https?://[^ \t\n<>\"'()]+"
  "Regexp matching HTTP(S) URLs in message text.")

;;; Pure URL extraction

(defun romacs-jabber-media-extract-urls (msg)
  "Return deduplicated list of HTTP(S) URLs found in MSG body and OOB."
  (let ((urls nil)
        (body (or (gethash "body" msg) "")))
    (dolist (item (gethash "oob" msg))
      (when-let* ((u (gethash "url" item)))
        (cl-pushnew u urls :test #'equal)))
    (let ((pos 0))
      (while (string-match romacs-jabber-media--url-re body pos)
        (let ((u (string-trim-right (match-string 0 body) "[.,;:!?]+")))
          (cl-pushnew u urls :test #'equal))
        (setq pos (match-end 0))))
    (nreverse urls)))

(defun romacs-jabber-media-image-url-p (url)
  "Return non-nil when URL looks like an inline image."
  (and (stringp url)
       (let ((case-fold-search t))
         (string-match-p romacs-jabber-media--image-ext-re url))))

;;; Inline attachment & preview overlays (never mutating underlying transcript logic)

(defun romacs-jabber-media--ensure-table ()
  "Ensure per-buffer preview URL tracking table exists."
  (unless (hash-table-p romacs-jabber-media--previewed-urls)
    (setq romacs-jabber-media--previewed-urls (make-hash-table :test #'equal)))
  romacs-jabber-media--previewed-urls)

(defun romacs-jabber-media--has-overlay-p (msg-id url)
  "Return non-nil if an inline media overlay already exists for MSG-ID and URL."
  (cl-some (lambda (ov)
             (and (overlay-get ov 'romacs-jabber-media)
                  (eql (overlay-get ov 'romacs-jabber-media-msg) msg-id)
                  (equal (overlay-get ov 'romacs-jabber-media-url) url)))
           (overlays-in (point-min) (point-max))))

(defun romacs-jabber-media--attach-overlay (buf msg-id url text &optional image-spec)
  "Attach an after-string overlay carrying TEXT (and optional IMAGE-SPEC) to MSG-ID in BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (unless (romacs-jabber-media--has-overlay-p msg-id url)
        (when-let* ((beg (text-property-any (point-min) (point-max) 'romacs-jabber-msg-span msg-id)))
          (let* ((end (or (next-single-property-change beg 'romacs-jabber-msg-span) (point-max)))
                 (ov (make-overlay (max beg (1- end)) end buf t nil)))
            (overlay-put ov 'romacs-jabber-media t)
            (overlay-put ov 'romacs-jabber-media-msg msg-id)
            (overlay-put ov 'romacs-jabber-media-url url)
            (when image-spec
              (overlay-put ov 'romacs-jabber-image-spec image-spec)
              (overlay-put ov 'romacs-jabber-image-scale 1.0))
            (overlay-put ov 'after-string text)))))))

(defun romacs-jabber-media-reconcile-message (buf msg)
  "Remove obsolete media overlays for MSG in BUF and hydrate newly added URLs."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((id (gethash "id" msg))
             (keep (if (eq (gethash "retracted" msg) t)
                       nil
                     (romacs-jabber-media-extract-urls msg)))
             (seen (romacs-jabber-media--ensure-table))
             (drop-keys nil))
        (dolist (ov (overlays-in (point-min) (point-max)))
          (when (and (overlay-get ov 'romacs-jabber-media)
                     (eql (overlay-get ov 'romacs-jabber-media-msg) id)
                     (not (member (overlay-get ov 'romacs-jabber-media-url) keep)))
            (delete-overlay ov)))
        (maphash (lambda (k _v)
                   (when (and (consp k) (eql (car k) id) (not (member (cdr k) keep)))
                     (push k drop-keys)))
                 seen)
        (dolist (k drop-keys) (remhash k seen))
        (when keep
          (romacs-jabber-media-hydrate-message buf msg))))))

(defun romacs-jabber-media-hydrate-message (buf msg)
  "Asynchronously fetch inline images and link previews for MSG in BUF."
  (when (and (buffer-live-p buf)
             (not noninteractive)
             (romacs-jabber-rpc-connected-p)
             (not (eq (gethash "retracted" msg) t)))
    (let ((id (gethash "id" msg))
          (seen (with-current-buffer buf (romacs-jabber-media--ensure-table))))
      (dolist (url (romacs-jabber-media-extract-urls msg))
        (let ((key (cons id url)))
          (unless (gethash key seen)
            (puthash key t seen)
            (cond
             ((and romacs-jabber-chat-display-images
                   (display-graphic-p)
                   (romacs-jabber-media-image-url-p url))
              (romacs-jabber-media--fetch-image buf id url))
             (romacs-jabber-chat-display-link-previews
              (romacs-jabber-media--fetch-preview buf id url)))))))))

(defun romacs-jabber-media--msg-still-has-url-p (buf msg-id url)
  "Return non-nil if MSG-ID in BUF is live, not retracted, and still contains URL."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when-let* ((idx (and (boundp 'romacs-jabber-chat--msg-index) romacs-jabber-chat--msg-index))
                  (msg (and (hash-table-p idx) (gethash msg-id idx))))
        (and (not (eq (gethash "retracted" msg) t))
             (member url (romacs-jabber-media-extract-urls msg)))))))

(defun romacs-jabber-media--fetch-image (buf msg-id url)
  "Download URL via daemon `media.fetch' and display inline on MSG-ID in BUF."
  (let ((gen (buffer-local-value 'romacs-jabber-media--generation buf)))
    (romacs-jabber-rpc-request
     "media.fetch"
     (romacs-jabber-rpc-object "url" url "max_bytes" romacs-jabber-image-max-bytes)
     (lambda (res _err)
       (when-let* ((path (and res (gethash "path" res)))
                   ((buffer-live-p buf))
                   ((= gen (buffer-local-value 'romacs-jabber-media--generation buf)))
                   ((file-exists-p path))
                   ((display-graphic-p))
                   ((romacs-jabber-media--msg-still-has-url-p buf msg-id url)))
         (let* ((img (create-image path nil nil
                                   :max-width romacs-jabber-image-max-width
                                   :max-height romacs-jabber-image-max-height))
                (str (concat (propertize " " 'display img) "\n")))
           (romacs-jabber-media--attach-overlay buf msg-id url str (list :path path))))))))

(defun romacs-jabber-media--fetch-preview (buf msg-id url)
  "Fetch OpenGraph preview via daemon `preview.fetch' and attach to MSG-ID in BUF."
  (let ((gen (buffer-local-value 'romacs-jabber-media--generation buf)))
    (romacs-jabber-rpc-request
     "preview.fetch" (romacs-jabber-rpc-object "url" url)
     (lambda (res _err)
       (when-let* ((res res)
                   ((buffer-live-p buf))
                   ((= gen (buffer-local-value 'romacs-jabber-media--generation buf)))
                   (title (gethash "title" res))
                   ((not (string-empty-p title)))
                   ((romacs-jabber-media--msg-still-has-url-p buf msg-id url)))
         (let* ((site (gethash "site_name" res))
                (desc (gethash "description" res))
                (head (if (and site (not (string-empty-p site)))
                          (format "▎ %s — %s" title site)
                        (format "▎ %s" title)))
                (sub (if (and desc (not (string-empty-p desc)))
                         (format "\n▎ %s" (truncate-string-to-width desc 92 nil nil "…"))
                       ""))
                (str (concat (propertize head 'face 'romacs-jabber-reply-quote)
                             (propertize sub 'face 'romacs-jabber-muted)
                             "\n")))
           (romacs-jabber-media--attach-overlay buf msg-id url str)))))))

;;; Image zoom commands

(defun romacs-jabber-media--image-overlay-near (pos)
  "Return the nearest inline image overlay around POS, or nil."
  (or (cl-find-if (lambda (ov) (overlay-get ov 'romacs-jabber-image-spec))
                  (overlays-in (max (point-min) (1- pos)) (min (point-max) (1+ pos))))
      (when-let* ((id (get-text-property pos 'romacs-jabber-msg-span)))
        (cl-find-if (lambda (ov)
                      (and (overlay-get ov 'romacs-jabber-image-spec)
                           (eql (overlay-get ov 'romacs-jabber-media-msg) id)))
                    (overlays-in (point-min) (point-max))))))

(defun romacs-jabber-media-scale-image (factor)
  "Scale the inline image at point by FACTOR (nil resets to 1.0)."
  (if-let* ((ov (romacs-jabber-media--image-overlay-near (point)))
            (spec (overlay-get ov 'romacs-jabber-image-spec))
            (path (plist-get spec :path)))
      (let* ((cur (or (overlay-get ov 'romacs-jabber-image-scale) 1.0))
             (next (if factor (max 0.25 (min 4.0 (* cur factor))) 1.0))
             (w (round (* romacs-jabber-image-max-width next)))
             (h (round (* romacs-jabber-image-max-height next)))
             (img (create-image path nil nil :max-width w :max-height h)))
        (overlay-put ov 'romacs-jabber-image-scale next)
        (overlay-put ov 'after-string (concat (propertize " " 'display img) "\n")))
    (user-error "No inline image at point")))

(defun romacs-jabber-chat-image-enlarge ()
  "Enlarge the inline chat image at point."
  (interactive)
  (romacs-jabber-media-scale-image 1.25))

(defun romacs-jabber-chat-image-shrink ()
  "Shrink the inline chat image at point."
  (interactive)
  (romacs-jabber-media-scale-image 0.8))

(defun romacs-jabber-chat-image-reset ()
  "Reset the inline chat image at point to default size."
  (interactive)
  (romacs-jabber-media-scale-image nil))

;;; Avatars (XEP-0084 / XEP-0153)

(defun romacs-jabber-media-handle-avatar-event (params)
  "Record updated avatar path from `avatar.updated' event PARAMS."
  (when-let* ((acc (gethash "account" params))
              (jid (gethash "jid" params))
              (path (gethash "path" params)))
    (puthash (cons acc jid) path romacs-jabber-media--avatars)))

(defun romacs-jabber-media-avatar-path (account jid)
  "Return cached local avatar file path for ACCOUNT and JID, or nil."
  (let ((path (gethash (cons account jid) romacs-jabber-media--avatars)))
    (when (and (stringp path) (file-exists-p path))
      path)))

;;;###autoload
(defun romacs-jabber-avatar-publish (file &optional account)
  "Publish FILE as your XEP-0084 PEP avatar on ACCOUNT."
  (interactive "fAvatar image file: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "avatar.publish" (romacs-jabber-rpc-object "account" acc "path" (expand-file-name file))
     (lambda (res err)
       (if err
           (message "Avatar publish failed: %s" (romacs-jabber-rpc-error-message err))
         (message "Published avatar (%s, %d bytes)"
                  (or (gethash "hash" res) "ok") (or (gethash "bytes" res) 0)))))))

;;;###autoload
(defun romacs-jabber-avatar-fetch (jid &optional account)
  "Explicitly fetch avatar for JID on ACCOUNT."
  (interactive "sFetch avatar for JID: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "avatar.fetch" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res err)
       (if err
           (message "Avatar fetch failed: %s" (romacs-jabber-rpc-error-message err))
         (if-let* ((av (gethash "avatar" res))
                   (path (gethash "path" av)))
             (progn
               (puthash (cons acc jid) path romacs-jabber-media--avatars)
               (message "Cached avatar for %s at %s" jid path))
           (message "No avatar set for %s" jid)))))))

(provide 'romacs-jabber-media)
;;; romacs-jabber-media.el ends here
