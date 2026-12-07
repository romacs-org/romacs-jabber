;;; romacs-jabber-tests.el --- ERT tests for romacs-jabber  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-jabber)

(ert-deftest romacs-jabber-xep0393-styling ()
  "XEP-0393 inline spans hide delimiters while styling inner text, quotes, and code blocks."
  (let ((styled (romacs-jabber-look-style-body
                 "Hello *bold* _italic_ ~strike~ `code`\n> quoted line\n```elisp\n(+ 1 2)\n```"
                 t)))
    (should (string-match-p "\\*bold\\*" styled))
    (let ((p-bold (string-match "\\*bold\\*" styled))
          (p-ital (string-match "_italic_" styled))
          (p-strk (string-match "~strike~" styled))
          (p-code (string-match "`code`" styled)))
      (should (equal (get-text-property p-bold 'display styled) ""))
      (should (eq (get-text-property (1+ p-bold) 'face styled) 'romacs-jabber-style-bold))
      (should (equal (get-text-property p-ital 'display styled) ""))
      (should (eq (get-text-property (1+ p-ital) 'face styled) 'romacs-jabber-style-italic))
      (should (equal (get-text-property p-strk 'display styled) ""))
      (should (eq (get-text-property (1+ p-strk) 'face styled) 'romacs-jabber-style-strike))
      (should (equal (get-text-property p-code 'display styled) ""))
      (should (eq (get-text-property (1+ p-code) 'face styled) 'romacs-jabber-style-code)))
    (should (eq (get-text-property (string-match "> quoted" styled) 'face styled)
                'romacs-jabber-style-quote)))
  ;; Nested quotes (>>, >>>, > >) use `romacs-jabber-style-quote-deep'; operators like `>= 5' are untouched.
  (let* ((quoted (romacs-jabber-look-style-body
                  ">> thanosapollo: Did you see that?\n> \n> And judging by the way it went\n>>> deepest\n> > spaced\n>= 5 is not a quote"
                  t))
         (p-d2 (string-match ">> thanosapollo" quoted))
         (p-d1-blank (string-match "^> $" quoted))
         (p-d1 (string-match "> And judging" quoted))
         (p-d3 (string-match ">>> deepest" quoted))
         (p-sp (string-match "> > spaced" quoted))
         (p-op (string-match ">= 5" quoted)))
    (should (eq (get-text-property p-d2 'face quoted) 'romacs-jabber-style-quote-deep))
    (should (eq (get-text-property p-d1-blank 'face quoted) 'romacs-jabber-style-quote))
    (should (eq (get-text-property p-d1 'face quoted) 'romacs-jabber-style-quote))
    (should (eq (get-text-property p-d3 'face quoted) 'romacs-jabber-style-quote-deep))
    (should (eq (get-text-property p-sp 'face quoted) 'romacs-jabber-style-quote-deep))
    (should-not (memq (get-text-property p-op 'face quoted)
                      '(romacs-jabber-style-quote romacs-jabber-style-quote-deep))))
  ;; Plain reply previews strip nested `>>' quote markers too.
  (should (equal (romacs-jabber-look-plain-preview ">> thanos: hi\n> reply") "thanos: hi reply"))
  ;; Elixir string interpolation must stay string-colored, not turn into a comment.
  (let* ((code (romacs-jabber-look--fontify-fallback "msg = \"hello #{name}\" # trailing"))
         (hash-in-str (string-match "#{name}" code))
         (real-comment (string-match "# trailing" code)))
    (should (memq 'romacs-jabber-code-string
                  (ensure-list (get-text-property hash-in-str 'face code))))
    (should (memq 'romacs-jabber-code-comment
                  (ensure-list (get-text-property real-comment 'face code)))))
  ;; Inline code protects inner markup per XEP-0393 (`a *b* c` must not bold or hide *).
  (let* ((inline (romacs-jabber-look-style-body "Check `a *b* c` and * not bold * now" t))
         (star-pos (string-match "\\*b\\*" inline))
         (space-star (string-match "\\* not bold \\*" inline)))
    (should-not (equal (get-text-property star-pos 'display inline) ""))
    (should-not (memq 'romacs-jabber-style-bold
                      (ensure-list (get-text-property (1+ star-pos) 'face inline))))
    (should-not (equal (get-text-property space-star 'display inline) ""))
    (should-not (memq 'romacs-jabber-style-bold
                      (ensure-list (get-text-property (+ 2 space-star) 'face inline)))))
  ;; Plain reply previews strip code fences and XEP-0393 delimiters.
  (should (equal (romacs-jabber-look-plain-preview "```elixir\ndef foo(x), do: *x*\n```")
                 "def foo(x), do: x"))
  ;; Untrusted fence languages must never invoke arbitrary *-mode functions.
  (let ((called nil))
    (cl-letf (((symbol-function 'server-mode) (lambda (&rest _) (setq called t))))
      (romacs-jabber-look-style-body "```server\nhello\n```" t)
      (should-not called))))

(ert-deftest romacs-jabber-account-config-expansion ()
  "Account entries expand cleanly from both plists, alists, and secret thunks."
  (let ((romacs-jabber-accounts
         '(("alice@example.org" :password (lambda () "s3cr3t") :resource "laptop")
           ("bob@example.org" (:password . "pw2") (:port . 5223) (:connection-type . direct_tls)))))
    (let* ((params (romacs-jabber-rpc-configure-params))
           (accs (gethash "accounts" params)))
      (should (= (length accs) 2))
      (should (equal (gethash "jid" (aref accs 0)) "alice@example.org"))
      (should (equal (gethash "password" (aref accs 0)) "s3cr3t"))
      (should (equal (gethash "resource" (aref accs 0)) "laptop"))
      (should (equal (gethash "password" (aref accs 1)) "pw2"))
      (should (equal (gethash "port" (aref accs 1)) 5223))
      (should (equal (gethash "connection_type" (aref accs 1)) "direct_tls")))))

(ert-deftest romacs-jabber-roster-grouping-and-filter ()
  "Roster rows group without duplicates into Unread, Rooms, Online, and Offline."
  (let* ((c1 (romacs-jabber-rpc-object
              "account" "me@ex" "jid" "alice@ex" "name" "Alice" "show" "online" "unread" 2 "mentions" 0))
         (c2 (romacs-jabber-rpc-object
              "account" "me@ex" "jid" "bob@ex" "name" "Bob" "show" "offline" "unread" 0 "mentions" 0))
         (c3 (romacs-jabber-rpc-object
              "account" "me@ex" "jid" "carol@ex" "name" "Carol" "show" "online" "unread" 0 "mentions" 0))
         (r1 (romacs-jabber-rpc-object
              "account" "me@ex" "jid" "dev@muc.ex" "name" "Dev" "joined" t "unread" 0 "mentions" 0 "participant_count" 5))
         (data (romacs-jabber-rpc-object
                "accounts" nil "contacts" (list c1 c2 c3) "rooms" (list r1) "pending_subscriptions" nil)))
    (with-temp-buffer
      (romacs-jabber-roster-mode)
      (let* ((rows (romacs-jabber-roster--build-rows data))
             (sections (mapcar (lambda (r) (plist-get r :id))
                               (cl-remove-if-not (lambda (r) (eq (plist-get r :kind) 'section)) rows)))
             (alice-count (cl-count-if (lambda (r) (equal (plist-get r :jid) "alice@ex")) rows)))
        (should (equal sections '(sec-unread sec-rooms sec-online sec-offline)))
        (should (= alice-count 1)))
      (setq romacs-jabber-roster--show-offline nil)
      (let* ((rows (romacs-jabber-roster--build-rows data))
             (sections (mapcar (lambda (r) (plist-get r :id))
                               (cl-remove-if-not (lambda (r) (eq (plist-get r :kind) 'section)) rows))))
        (should (equal sections '(sec-unread sec-rooms sec-online))))
      (setq romacs-jabber-roster--show-offline t
            romacs-jabber-roster--filter "bob")
      (let* ((rows (romacs-jabber-roster--build-rows data))
             (jids (delq nil (mapcar (lambda (r) (plist-get r :jid)) rows))))
        (should (equal jids '("bob@ex")))))))

(ert-deftest romacs-jabber-chat-formatting-and-readonly ()
  "Chat buffers stay pure read-only and render replies, edits, receipts, and reactions."
  (let* ((m1 (romacs-jabber-rpc-object
              "id" 1 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "out" "sender_nick" "me" "body" "Hello *there*"
              "timestamp" 1796625000 "edited" t "delivered_at" 1796625001
              "displayed_at" 1796625002
              "reactions" (list (romacs-jabber-rpc-object "emoji" "🔥" "count" 1 "senders" '("alice@ex")))))
         (m2 (romacs-jabber-rpc-object
              "id" 2 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "in" "sender_nick" "alice" "body" "gone"
              "timestamp" 1796625010 "retracted" t)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "alice@ex")
      (romacs-jabber-chat--set-messages (list m1 m2))
      (romacs-jabber-worker-style-batch
       (list m1 m2)
       (lambda (styled)
         (romacs-jabber-chat--render-all (current-buffer) styled t)))
      (should buffer-read-only)
      (should-not (buffer-modified-p))
      (should (eq major-mode 'romacs-jabber-chat-mode))
      (should-not (derived-mode-p 'special-mode))
      (should-not (eq cursor-type nil))
      (should-error (insert "illegal") :type 'buffer-read-only)
      ;; Flush-left layout: no 8-space gutter padding and no wrap-prefix.
      (should-not (string-match-p "^        " (buffer-string)))
      (should-not (text-property-not-all (point-min) (point-max) 'wrap-prefix nil))
      (let ((txt (buffer-string)))
        (should (string-match-p "✓✓" txt))
        (should (string-match-p "(edited)" txt))
        (should (string-match-p "🔥 1" txt))
        (should (string-match-p "message retracted" txt)))
      ;; Incremental append & in-place update without marking modified or adding blank lines.
      (let ((key (cons "me@ex" "alice@ex"))
            (m3 (romacs-jabber-rpc-object
                 "id" 3 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                 "direction" "in" "sender_nick" "alice" "body" "live appended"
                 "timestamp" 1796625020))
            (m2-new (romacs-jabber-rpc-object
                     "id" 2 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                     "direction" "in" "sender_nick" "alice" "body" "updated body"
                     "timestamp" 1796625010 "edited" t))
            (m3-new (romacs-jabber-rpc-object
                     "id" 3 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                     "direction" "in" "sender_nick" "alice" "body" "live updated"
                     "timestamp" 1796625020 "edited" t))
            (m4 (romacs-jabber-rpc-object
                 "id" 4 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                 "direction" "out" "sender_nick" "me" "body" "after last update"
                 "timestamp" 1796625030)))
        (puthash key (current-buffer) romacs-jabber-chat--buffers)
        (unwind-protect
            (progn
              (romacs-jabber-chat-handle-message m3)
              (should-not (buffer-modified-p))
              (should (string-match-p "live appended" (buffer-string)))
              ;; Case 2: update N (m2), then immediately update N+1 (m3) — next marker stays exact.
              (romacs-jabber-chat-handle-update m2-new)
              (should-not (buffer-modified-p))
              (should (string-match-p "updated body (edited)\nlive appended" (buffer-string)))
              (romacs-jabber-chat-handle-update m3-new)
              (should (string-match-p "updated body (edited)\nlive updated (edited)" (buffer-string)))
              ;; Case 1: update last message (m3), then append m4 — end-marker stays after m3.
              (romacs-jabber-chat-handle-message m4)
              (let ((buf-txt (buffer-string)))
                (should (< (string-match "live updated" buf-txt)
                           (string-match "after last update" buf-txt))))
              ;; MUC commands reject 1:1 chat buffers before prompting.
              (should-error (romacs-jabber-muc-kick) :type 'user-error))
          (remhash key romacs-jabber-chat--buffers))))))

(ert-deftest romacs-jabber-worker-style-one-bypasses-batch-threshold ()
  "Single code/long live messages dispatch directly to worker spawn, bypassing batch threshold."
  (let ((spawned nil)
        (msg (romacs-jabber-rpc-object "id" 99 "body" "```elixir\ndef ok, do: :ok\n```")))
    (cl-letf (((symbol-function 'romacs-jabber-worker--available-p) (lambda () t))
              ((symbol-function 'romacs-jabber-worker--spawn-pairs)
               (lambda (pairs cb)
                 (setq spawned pairs)
                 (let ((ht (make-hash-table :test #'eql)))
                   (puthash 99 "styled-in-worker" ht)
                   (funcall cb ht)))))
      (let ((got nil))
        (romacs-jabber-worker-style-one msg (lambda (s) (setq got s)))
        (should spawned)
        (should (equal got "styled-in-worker"))))))

(defun romacs-jabber-test--hue-dist (a b)
  "Shortest circular angular distance in degrees between hues A and B."
  (let ((d (mod (abs (- a b)) 360)))
    (min d (- 360 d))))

(ert-deftest romacs-jabber-author-palette-distinctness ()
  "Room speakers hash to distinct author faces and all hues respect separation floors."
  (let* ((names '("alice" "bob" "dave"))
         (faces (mapcar #'romacs-jabber-look-author-face names))
         (self-hue (alist-get 'self romacs-jabber-look--role-hues)))
    (should (= (length (cl-remove-duplicates faces)) (length names)))
    (should-not (memq 'romacs-jabber-self-author faces))
    (should (eq (romacs-jabber-look-author-face "me" t) 'romacs-jabber-self-author))
    ;; Every author hue stays >= 20° from every UI role and >= 25° from self.
    (dolist (ah romacs-jabber-look--author-hues)
      (should (>= (romacs-jabber-test--hue-dist ah self-hue) 25))
      (dolist (role romacs-jabber-look--role-hues)
        (should (>= (romacs-jabber-test--hue-dist ah (cdr role)) 20))))
    ;; Pairwise author hues stay >= 20° apart.
    (cl-loop for tail on romacs-jabber-look--author-hues
             for a = (car tail)
             do (dolist (b (cdr tail))
                  (should (>= (romacs-jabber-test--hue-dist a b) 20))))
    ;; Code syntax hues stay >= 50° from error red and distinct from exact role/author hues.
    (let ((err-hue (alist-get 'error romacs-jabber-look--role-hues))
          (taken (append romacs-jabber-look--author-hues
                         (mapcar #'cdr romacs-jabber-look--role-hues))))
      (dolist (ch romacs-jabber-look--code-hues)
        (should (>= (romacs-jabber-test--hue-dist (cdr ch) err-hue) 50))
        (should-not (memq (cdr ch) taken))))))

(ert-deftest romacs-jabber-rpc-error-message-handles-all-types ()
  "RPC error extraction handles hash tables, strings, and symbols without crashing."
  (should (equal (romacs-jabber-rpc-error-message (romacs-jabber-rpc-object "message" "boom")) "boom"))
  (should (equal (romacs-jabber-rpc-error-message "plain error") "plain error"))
  (should (equal (romacs-jabber-rpc-error-message 'timeout) "timeout")))

(ert-deftest romacs-jabber-composer-draft-preservation-and-recovery ()
  "Send drafts survive reply/edit round-trips, upload URL appends, and send failures."
  (with-temp-buffer
    (romacs-jabber-chat-mode)
    (let ((chat (current-buffer)))
      (with-temp-buffer
        (romacs-jabber-composer-mode)
        (setq-local romacs-jabber-composer--chat chat)
        (let ((comp (current-buffer)))
          ;; 1. Send -> reply stashes send draft AND clears reply buffer; returning restores stash.
          (romacs-jabber-composer--apply-open-state comp '(:mode send) "half typed send draft")
          (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "s1" :preview "hi"))
          (should (equal romacs-jabber-composer--stashed-draft "half typed send draft"))
          (should (equal (buffer-string) ""))
          (romacs-jabber-composer--apply-open-state comp '(:mode send))
          (should (equal (buffer-string) "half typed send draft"))
          (should-not romacs-jabber-composer--stashed-draft)
          ;; 1b. Non-empty unsent reply draft is preserved on plain send open (i/RET).
          (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "s2" :preview "hi") "unsent reply")
          (romacs-jabber-composer--apply-open-state comp '(:mode send))
          (should (equal (buffer-string) "unsent reply"))
          (should (eq (plist-get romacs-jabber-composer--context :mode) 'reply))
          ;; Clearing the reply text allows returning to send mode and restoring stash.
          (let ((inhibit-modification-hooks t)) (erase-buffer))
          (romacs-jabber-composer--apply-open-state comp '(:mode send))
          (should (equal (buffer-string) "half typed send draft"))
          (should-not romacs-jabber-composer--stashed-draft)
          ;; 2. Upload URL in send mode appends cleanly without wiping draft, and strips :append.
          (romacs-jabber-composer--apply-open-state
           comp (romacs-jabber-composer--with-oob-url romacs-jabber-composer--context "https://ex/a.png")
           "https://ex/a.png")
          (should (equal (buffer-string) "half typed send draft\nhttps://ex/a.png"))
          (should-not (plist-get romacs-jabber-composer--context :append))
          (should (equal (plist-get romacs-jabber-composer--context :oob-url) "https://ex/a.png"))
          ;; Deleting the URL from text drops :oob-url before sending.
          (should (equal (plist-get (romacs-jabber-composer--sanitize-submit-context
                                     romacs-jabber-composer--context "keep https://ex/a.png")
                                    :oob-url)
                         "https://ex/a.png"))
          (should-not (plist-get (romacs-jabber-composer--sanitize-submit-context
                                  romacs-jabber-composer--context "removed the link")
                                 :oob-url))
          ;; 3. Exact U1+U2 repro: send draft -> reply -> upload URL -> send fails.
          (romacs-jabber-composer--apply-open-state comp '(:mode send) "my send draft")
          (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "s5" :jid "bob@ex" :preview "bob: hi"))
          (should (equal (buffer-string) ""))
          (romacs-jabber-composer--apply-open-state
           comp (romacs-jabber-composer--with-oob-url romacs-jabber-composer--context "https://ex/u")
           "https://ex/u")
          (should (equal (buffer-string) "https://ex/u"))
          (should-not (plist-get romacs-jabber-composer--context :append))
          (let ((reply-ctx romacs-jabber-composer--context)
                (reply-text (buffer-string)))
            ;; Simulate submit clearing/restoring stash, then RPC error firing.
            (romacs-jabber-composer--restore-or-clear nil)
            (setq romacs-jabber-composer--context '(:mode send))
            (should (equal (buffer-string) "my send draft"))
            (romacs-jabber-composer--handle-send-error comp chat reply-ctx reply-text t 'offline)
            (should (equal (buffer-string) "https://ex/u"))
            (should (equal romacs-jabber-composer--stashed-draft "my send draft"))
            (should (eq (plist-get romacs-jabber-composer--context :mode) 'reply))
            (should (equal (plist-get romacs-jabber-composer--context :id) "s5")))
          ;; 4. Send failure with concurrent typing preserves BOTH messages in send mode.
          (setq romacs-jabber-composer--stashed-draft nil
                romacs-jabber-composer--context '(:mode send))
          (let ((inhibit-modification-hooks t))
            (erase-buffer)
            (insert "newer typing"))
          (romacs-jabber-composer--handle-send-error
           comp chat '(:mode send) "failed message" nil "network down")
          (should (string-match-p "failed message" (buffer-string)))
          (should (string-match-p "newer typing" (buffer-string)))
          ;; 5. Late plain-send failure while user is replying stashes failed send without hijacking reply.
          (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "r1" :preview "hi") "my active reply")
          (setq romacs-jabber-composer--stashed-draft nil)
          (romacs-jabber-composer--handle-send-error
           comp chat '(:mode send) "late failed send" nil "timeout")
          (should (equal (buffer-string) "my active reply"))
          (should (eq (plist-get romacs-jabber-composer--context :mode) 'reply))
          (should (equal romacs-jabber-composer--stashed-draft "late failed send"))
          ;; 6. Late failure of reply R1 while writing reply R2 preserves R2 AND stashed send draft A.
          (setq romacs-jabber-composer--stashed-draft "A")
          (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "r2" :preview "p2") "R2 text")
          (romacs-jabber-composer--handle-send-error
           comp chat '(:mode reply :id "r1" :preview "p1") "R1 text" t "boom")
          (should (equal (buffer-string) "R2 text"))
          (should (equal (plist-get romacs-jabber-composer--context :id) "r2"))
          (should (equal romacs-jabber-composer--stashed-draft "A"))
          ;; 7. Edit A -> Edit B copies modified A to kill-ring and switches cleanly to B.
          (let ((kill-ring nil))
            (romacs-jabber-composer--apply-open-state comp '(:mode edit :id "A") "modified edit A")
            (romacs-jabber-composer--apply-open-state comp '(:mode edit :id "B") "orig B")
            (should (equal (buffer-string) "orig B"))
            (should (equal (plist-get romacs-jabber-composer--context :id) "B"))
            (should (equal (car kill-ring) "modified edit A"))
            ;; 8. Reply R1 -> Reply R2 copies R1 draft to kill-ring and clears buffer for R2.
            (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "R1" :preview "p1") "draft for R1")
            (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "R2" :preview "p2"))
            (should (equal (buffer-string) ""))
            (should (equal (plist-get romacs-jabber-composer--context :id) "R2"))
            (should (equal (car kill-ring) "draft for R1"))
            ;; 9. Typing into an existing reply draft via (:restore t) appends inline without losing context.
            (romacs-jabber-composer--apply-open-state comp '(:restore t) "hel")
            (romacs-jabber-composer--apply-open-state comp '(:restore t) "lo")
            (should (equal (buffer-string) "hello"))
            (should (eq (plist-get romacs-jabber-composer--context :mode) 'reply))
            (should (equal (plist-get romacs-jabber-composer--context :id) "R2"))))))))

(ert-deftest romacs-jabber-oob-url-deduplication ()
  "OOB attachment URLs already embedded in message text are not rendered twice."
  (let* ((url1 "https://upload.example.org/file/shot.png")
         (url2 "https://upload.example.org/file/extra.pdf")
         (msg (romacs-jabber-rpc-object
               "body" (concat url1 " debacle I just found out about")
               "oob" (list (romacs-jabber-rpc-object "url" url1)
                           (romacs-jabber-rpc-object "url" url2 "desc" "Report")))))
    (let ((rendered (romacs-jabber-chat--format-oob msg)))
      (should-not (string-search url1 rendered))
      (should (string-search url2 rendered))
      (should (string-search "[Report]" rendered)))))

(ert-deftest romacs-jabber-roster-navigation-skips-sections ()
  "Roster `n'/`p' navigation skips section headings and lands only on selectable rows."
  (let* ((c1 (romacs-jabber-rpc-object
              "account" "me@ex" "jid" "alice@ex" "name" "Alice" "show" "online" "unread" 1 "mentions" 0))
         (r1 (romacs-jabber-rpc-object
              "account" "me@ex" "jid" "dev@muc.ex" "name" "Dev" "joined" t "unread" 0 "mentions" 0))
         (c2 (romacs-jabber-rpc-object
              "account" "me@ex" "jid" "bob@ex" "name" "Bob" "show" "online" "unread" 0 "mentions" 0))
         (data (romacs-jabber-rpc-object
                "accounts" nil "contacts" (list c1 c2) "rooms" (list r1) "pending_subscriptions" nil)))
    (with-temp-buffer
      (romacs-jabber-roster-mode)
      (setq romacs-jabber-roster--data data)
      (romacs-jabber-roster--redraw t)
      (should-not (buffer-modified-p))
      (should (equal (plist-get (romacs-list-row) :jid) "alice@ex"))
      (romacs-jabber-roster-next 1)
      (should (equal (plist-get (romacs-list-row) :jid) "dev@muc.ex"))
      (romacs-jabber-roster-next 1)
      (should (equal (plist-get (romacs-list-row) :jid) "bob@ex"))
      (romacs-jabber-roster-previous 1)
      (should (equal (plist-get (romacs-list-row) :jid) "dev@muc.ex")))))

(ert-deftest romacs-jabber-chat-navigation-ordering-and-unique-buffers ()
  "Chat M-n/M-p moves point between messages, async live code preserves order, and same-title rooms isolate."
  ;; 1. Unique buffers for same-titled rooms on different accounts/servers.
  (cl-letf (((symbol-function 'romacs-jabber-chat--load-initial) #'ignore)
            ((symbol-function 'romacs-jabber-chat--mark-read) #'ignore)
            ((symbol-function 'pop-to-buffer-same-window) #'identity))
    (let ((b1 (romacs-jabber-chat-open "me@one" "dev@muc.one" "groupchat" "Dev"))
          (b2 (romacs-jabber-chat-open "me@two" "dev@muc.two" "groupchat" "Dev")))
      (unwind-protect
          (progn
            (should-not (eq b1 b2))
            (should (equal (buffer-local-value 'romacs-jabber-chat--peer b1) "dev@muc.one"))
            (should (equal (buffer-local-value 'romacs-jabber-chat--peer b2) "dev@muc.two")))
        (when (buffer-live-p b1) (kill-buffer b1))
        (when (buffer-live-p b2) (kill-buffer b2)))))
  ;; 2. Reserve-on-arrival ordering + chat n/p focus rail + cached span id.
  (let ((pending-cb nil)
        (key (cons "me@ex" "room@muc.ex"))
        (m1 (romacs-jabber-rpc-object
             "id" 10 "account" "me@ex" "peer" "room@muc.ex" "type" "groupchat"
             "direction" "in" "sender_nick" "bob" "body" "```elixir\ndef ok, do: :ok\n```"
             "timestamp" 1796625100))
        (m2 (romacs-jabber-rpc-object
             "id" 11 "account" "me@ex" "peer" "room@muc.ex" "type" "groupchat"
             "direction" "in" "sender_nick" "alice" "body" "fast follow-up"
             "timestamp" 1796625110)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "room@muc.ex"
            romacs-jabber-chat--type "groupchat")
      (puthash key (current-buffer) romacs-jabber-chat--buffers)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-jabber-worker--available-p) (lambda () t))
                    ((symbol-function 'romacs-jabber-worker-style-one)
                     (lambda (_msg cb) (setq pending-cb cb)))
                    ((symbol-function 'romacs-jabber-chat--mark-read) #'ignore))
            ;; Heavy code message arrives first and reserves slot without caching raw placeholder.
            (romacs-jabber-chat-handle-message m1)
            (should pending-cb)
            (should-not (gethash 10 romacs-jabber-chat--styled-cache))
            (romacs-jabber-chat-handle-message m2)
            ;; Worker finishes late: styled code replaces m1 in place, order holds (m1 before m2).
            (funcall pending-cb (romacs-jabber-look-style-body (gethash "body" m1) t))
            (let ((txt (buffer-string)))
              (should (< (string-match "def ok" txt)
                         (string-match "fast follow-up" txt))))
            ;; Chat M-p/M-n navigation steps point cleanly across messages.
            (romacs-jabber-chat-prev-message)
            (should (eql (romacs-jabber-chat--msg-id-at-point) 10))
            (romacs-jabber-chat-next-message)
            (should (eql (romacs-jabber-chat--msg-id-at-point) 11)))
        (remhash key romacs-jabber-chat--buffers)))))

(ert-deftest romacs-jabber-edit-reply-strips-fallback-and-preserves-target ()
  "Editing a reply strips XEP-0461 `> ...' fallback lines and retains reply target IDs."
  (let* ((captured nil)
         (m1 (romacs-jabber-rpc-object
              "id" 20 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "out" "sender_nick" "me" "stanza_id" "orig-1"
              "reply_to_id" "target-99" "reply_to_jid" "alice@ex"
              "reply_preview" (romacs-jabber-rpc-object "sender_nick" "alice" "body" "hello")
              "body" ">> outer quote\n> hello\nMy actual reply"
              "timestamp" 1796625200)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "alice@ex")
      (romacs-jabber-chat--set-messages (list m1))
      (romacs-jabber-chat--render-all (current-buffer) (make-hash-table :test #'eql) t)
      (cl-letf (((symbol-function 'romacs-jabber-composer-open)
                 (lambda (_buf ctx initial &rest _) (setq captured (list ctx initial)))))
        (romacs-jabber-chat-edit)
        (should (equal (cadr captured) "My actual reply"))
        (should (equal (plist-get (car captured) :reply-to-id) "target-99"))
        (should (equal (plist-get (car captured) :reply-to-jid) "alice@ex"))))))

(ert-deftest romacs-jabber-stale-styled-cache-cannot-overwrite-live-edit ()
  "An older DB page returning after a live edit never overwrites the live styled body."
  (let* ((list-cb nil)
         (key (cons "me@ex" "alice@ex"))
         (old-m (romacs-jabber-rpc-object
                 "id" 50 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                 "direction" "in" "sender_nick" "alice" "body" "OLD BODY"
                 "timestamp" 1796625300))
         (live-m (romacs-jabber-rpc-object
                  "id" 50 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                  "direction" "in" "sender_nick" "alice" "body" "NEW EDITED BODY"
                  "timestamp" 1796625300 "edited" t)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "alice@ex")
      (puthash key (current-buffer) romacs-jabber-chat--buffers)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                     (lambda (method _params &optional cb)
                       (when (equal method "messages.list") (setq list-cb cb))))
                    ((symbol-function 'romacs-jabber-chat--mark-read) #'ignore))
            ;; Start async initial load; before it answers, live message + edit arrive.
            (romacs-jabber-chat--load-initial (current-buffer))
            (should list-cb)
            (romacs-jabber-chat-handle-message old-m)
            (romacs-jabber-chat-handle-update live-m)
            ;; Now the stale DB page returns with OLD BODY.
            (funcall list-cb
                     (romacs-jabber-rpc-object "messages" (list old-m) "has_more" nil)
                     nil)
            (let ((txt (buffer-string)))
              (should (string-match-p "NEW EDITED BODY (edited)" txt))
              (should-not (string-match-p "OLD BODY" txt))))
        (remhash key romacs-jabber-chat--buffers)))))

(ert-deftest romacs-jabber-paging-styles-only-older-page ()
  "Paging older history styles only the newly fetched older page, not already-loaded messages."
  (let* ((styled-ids nil)
         (m-old (romacs-jabber-rpc-object
                 "id" 1 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                 "direction" "in" "sender_nick" "alice" "body" "older"
                 "timestamp" 1796625000))
         (m-cur (romacs-jabber-rpc-object
                 "id" 2 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                 "direction" "in" "sender_nick" "alice" "body" "current"
                 "timestamp" 1796625100)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "alice@ex"
            romacs-jabber-chat--has-more t)
      (romacs-jabber-chat--set-messages (list m-cur))
      (romacs-jabber-chat--render-all (current-buffer) (make-hash-table :test #'eql) t)
      (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                 (lambda (_method _params &optional cb)
                   (funcall cb (romacs-jabber-rpc-object "messages" (list m-old) "has_more" nil) nil)))
                ((symbol-function 'romacs-jabber-worker-style-batch)
                 (lambda (msgs cb)
                   (setq styled-ids (mapcar (lambda (m) (gethash "id" m)) msgs))
                   (funcall cb (make-hash-table :test #'eql)))))
        (romacs-jabber-chat-load-older)
        (should (equal styled-ids '(1)))
        (should (string-match-p "older" (buffer-string)))
        (should (string-match-p "current" (buffer-string)))))))

(ert-deftest romacs-jabber-late-worker-after-reload-cannot-overwrite-newer-edit ()
  "Persistent per-id style generations reject late pre-reload worker callbacks."
  (let* ((stale-worker-cb nil)
         (key (cons "me@ex" "alice@ex"))
         (m-v1 (romacs-jabber-rpc-object
                "id" 77 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                "direction" "in" "sender_nick" "alice" "body" "```elixir\n:v1\n```"
                "timestamp" 1796625400))
         (m-v2 (romacs-jabber-rpc-object
                "id" 77 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                "direction" "in" "sender_nick" "alice" "body" "v2 final"
                "timestamp" 1796625400 "edited" t)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "alice@ex")
      (puthash key (current-buffer) romacs-jabber-chat--buffers)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-jabber-worker--available-p) (lambda () t))
                    ((symbol-function 'romacs-jabber-worker-style-one)
                     (lambda (_msg cb) (setq stale-worker-cb cb)))
                    ((symbol-function 'romacs-jabber-chat--mark-read) #'ignore))
            ;; 1. Heavy v1 arrives and spawns a slow worker job.
            (romacs-jabber-chat-handle-message m-v1)
            (should stale-worker-cb)
            ;; 2. Reload resets entry vectors via --set-messages, then v2 edit arrives.
            (romacs-jabber-chat--set-messages (list m-v1))
            (romacs-jabber-chat--render-all (current-buffer) (make-hash-table :test #'eql) t)
            (romacs-jabber-chat-handle-update m-v2)
            ;; 3. Pre-reload worker finishes late with v1 — must be rejected!
            (funcall stale-worker-cb "STALE V1 BODY")
            (let ((txt (buffer-string)))
              (should (string-match-p "v2 final (edited)" txt))
              (should-not (string-match-p "STALE V1 BODY" txt))))
        (remhash key romacs-jabber-chat--buffers)))))

(ert-deftest romacs-jabber-live-reaction-inserts-gap-before-grouped-followup ()
  "Adding a reaction to message N re-renders grouped message N+1 with a separating blank line."
  (let* ((key (cons "me@ex" "alice@ex"))
         (m1 (romacs-jabber-rpc-object
              "id" 81 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "in" "sender_nick" "alice" "body" "first line"
              "timestamp" 1796625500))
         (m2 (romacs-jabber-rpc-object
              "id" 82 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "in" "sender_nick" "alice" "body" "second grouped line"
              "timestamp" 1796625510))
         (m1-reacted (romacs-jabber-rpc-object
                      "id" 81 "account" "me@ex" "peer" "alice@ex" "type" "chat"
                      "direction" "in" "sender_nick" "alice" "body" "first line"
                      "timestamp" 1796625500
                      "reactions" (list (romacs-jabber-rpc-object "emoji" "🔥" "count" 1 "senders" '("me@ex"))))))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "alice@ex")
      (romacs-jabber-chat--set-messages (list m1 m2))
      (romacs-jabber-chat--render-all (current-buffer) (make-hash-table :test #'eql) t)
      (puthash key (current-buffer) romacs-jabber-chat--buffers)
      (unwind-protect
          (progn
            (should (string-match-p "first line\nsecond grouped line" (buffer-string)))
            (romacs-jabber-chat-handle-update m1-reacted)
            (should (string-match-p "🔥 1 \n\nsecond grouped line" (buffer-string))))
        (remhash key romacs-jabber-chat--buffers)))))

(ert-deftest romacs-jabber-prev-and-next-unread-step-relative-to-current ()
  "Unread navigation steps stably relative to current chat even after it is marked read."
  (let* ((opened nil)
         ;; Unread list has a@ex and dev@muc.ex; current chat c@ex was already marked read & removed!
         (romacs-jabber--unread-conversations
          (list (romacs-jabber-rpc-object "account" "me@ex" "peer" "dev@muc.ex" "type" "groupchat" "name" "Dev")
                (romacs-jabber-rpc-object "account" "me@ex" "peer" "a@ex" "type" "chat" "name" "Alice"))))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "c@ex")
      (cl-letf (((symbol-function 'romacs-jabber-chat-open)
                 (lambda (_acc peer type title) (push (list peer type title) opened))))
        (romacs-jabber-next-unread)
        (romacs-jabber-prev-unread)
        (should (equal (nreverse opened)
                       '(("dev@muc.ex" "groupchat" "Dev")
                         ("a@ex" "chat" "Alice"))))))
    ;; Case-insensitive and nil/empty normalized ordering.
    (should (romacs-jabber--conv-key-less-p nil "a@ex" "" "b@ex"))
    (should-not (romacs-jabber--conv-key-less-p "ME@EX" "b@ex" "me@ex" "a@ex"))))

(ert-deftest romacs-jabber-wire-id-respects-conversation-type ()
  "1:1 chats target `origin_id'/`stanza_id'; MUC rooms target `server_id' (including read markers)."
  (let ((dm (romacs-jabber-rpc-object "type" "chat" "server_id" "srv-1" "origin_id" "orig-1" "stanza_id" "st-1"))
        (muc (romacs-jabber-rpc-object "id" 1 "type" "groupchat" "direction" "in"
                                       "server_id" "srv-2" "origin_id" "orig-2" "stanza_id" "st-2")))
    (should (equal (romacs-jabber-chat--wire-id dm) "orig-1"))
    (should (equal (romacs-jabber-chat--wire-id muc) "srv-2"))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--type "groupchat")
      (romacs-jabber-chat--set-messages (list muc))
      (should (equal romacs-jabber-chat--last-in-id "srv-2")))))

(ert-deftest romacs-jabber-prev-message-grouped-and-no-point-steal ()
  "`p' steps through adjacent grouped messages 3 -> 2 -> 1 and incoming messages never steal point."
  (let* ((key (cons "me@ex" "room@muc.ex"))
         (m1 (romacs-jabber-rpc-object
              "id" 1 "account" "me@ex" "peer" "room@muc.ex" "type" "groupchat"
              "direction" "in" "sender_nick" "alice" "body" "one"
              "timestamp" 1796626000))
         (m2 (romacs-jabber-rpc-object
              "id" 2 "account" "me@ex" "peer" "room@muc.ex" "type" "groupchat"
              "direction" "in" "sender_nick" "bob" "body" "two"
              "timestamp" 1796626010))
         (m3 (romacs-jabber-rpc-object
              "id" 3 "account" "me@ex" "peer" "room@muc.ex" "type" "groupchat"
              "direction" "in" "sender_nick" "bob" "body" "three grouped"
              "timestamp" 1796626020))
         (m4 (romacs-jabber-rpc-object
              "id" 4 "account" "me@ex" "peer" "room@muc.ex" "type" "groupchat"
              "direction" "in" "sender_nick" "carol" "body" "four incoming"
              "timestamp" 1796626030)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "room@muc.ex"
            romacs-jabber-chat--type "groupchat")
      (romacs-jabber-chat--set-messages (list m1 m2 m3))
      (romacs-jabber-chat--render-all (current-buffer) (make-hash-table :test #'eql) t)
      (puthash key (current-buffer) romacs-jabber-chat--buffers)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-jabber-chat--mark-read) #'ignore))
            ;; Point starts on 3; prev-message lands on 2, then 1.
            (should (eql (romacs-jabber-chat--msg-id-at-point) 3))
            (romacs-jabber-chat-prev-message)
            (should (eql (romacs-jabber-chat--msg-id-at-point) 2))
            (romacs-jabber-chat-prev-message)
            (should (eql (romacs-jabber-chat--msg-id-at-point) 1))
            ;; Incoming m4 must NOT steal point away from message 1!
            (romacs-jabber-chat-handle-message m4)
            (should (eql (romacs-jabber-chat--msg-id-at-point) 1)))
        (remhash key romacs-jabber-chat--buffers))))
  ;; Retracted code message and inline triple-backticks must not count as a visual block.
  (let ((retracted-code (romacs-jabber-rpc-object "retracted" t "body" "```ex\n:a\n```"))
        (inline-ticks (romacs-jabber-rpc-object "body" "use ``` to fence code")))
    (should-not (romacs-jabber-chat--msg-has-block-p retracted-code))
    (should-not (romacs-jabber-chat--msg-has-block-p inline-ticks))))

(ert-deftest romacs-jabber-mam-reload-preserves-chronological-order-and-point ()
  "Reloading after MAM sync keeps older paged messages first and never steals point."
  (let* ((key (cons "me@ex" "alice@ex"))
         (m1 (romacs-jabber-rpc-object
              "id" 1 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "in" "sender_nick" "alice" "body" "oldest paged"
              "timestamp" 1796620000))
         (m2 (romacs-jabber-rpc-object
              "id" 2 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "in" "sender_nick" "alice" "body" "middle message"
              "timestamp" 1796621000))
         (m3 (romacs-jabber-rpc-object
              "id" 3 "account" "me@ex" "peer" "alice@ex" "type" "chat"
              "direction" "out" "sender_nick" "me" "body" "newest today"
              "timestamp" 1796622000)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "alice@ex")
      ;; User already paged older messages (m1, m2, m3) and moved point up to m1.
      (romacs-jabber-chat--set-messages (list m1 m2 m3))
      (romacs-jabber-chat--render-all (current-buffer) (make-hash-table :test #'eql) t)
      (romacs-jabber-chat-prev-message)
      (romacs-jabber-chat-prev-message)
      (should (eql (romacs-jabber-chat--msg-id-at-point) 1))
      (puthash key (current-buffer) romacs-jabber-chat--buffers)
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                     (lambda (method _params &optional cb)
                       ;; MAM reload returns only the latest page (m2, m3).
                       (when (equal method "messages.list")
                         (funcall cb (romacs-jabber-rpc-object "messages" (list m2 m3) "has_more" t) nil)))))
            (romacs-jabber-chat-handle-event
             "mam.progress"
             (romacs-jabber-rpc-object "account" "me@ex" "peer" "alice@ex" "done" t))
            (let ((txt (buffer-string)))
              (should (< (string-match "oldest paged" txt)
                         (string-match "middle message" txt)))
              (should (< (string-match "middle message" txt)
                         (string-match "newest today" txt))))
            ;; Point must stay anchored on m1, NOT jump to m3!
            (should (eql (romacs-jabber-chat--msg-id-at-point) 1)))
        (remhash key romacs-jabber-chat--buffers)))))

(ert-deftest romacs-jabber-keymaps-wired ()
  "Core keymaps expose native Emacs/Romacs bindings matching `romacs-agent-log-mode'."
  (should (eq (lookup-key romacs-jabber-chat-mode-map [remap self-insert-command]) #'romacs-jabber-chat-type))
  (should (eq (lookup-key romacs-jabber-chat-mode-map [remap yank]) #'romacs-jabber-chat-yank-to-composer))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "RET")) #'romacs-jabber-chat-ret))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "M-n")) #'romacs-jabber-chat-next-message))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "M-p")) #'romacs-jabber-chat-prev-message))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c C-j")) #'romacs-jabber-chat-compose))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c C-r")) #'romacs-jabber-chat-reply))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c C-e")) #'romacs-jabber-chat-edit))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c +")) #'romacs-jabber-chat-react))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c C-b")) #'romacs-jabber))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c {")) #'romacs-jabber-prev-unread))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c }")) #'romacs-jabber-next-unread))
  (should (eq (lookup-key romacs-jabber-chat-mode-map (kbd "C-c C-o")) #'romacs-jabber-chat-menu))
  (should (eq (lookup-key romacs-jabber-composer-mode-map [remap other-window]) #'romacs-jabber-composer-other-window))
  (should (eq (lookup-key romacs-jabber-roster-mode-map (kbd "RET")) #'romacs-jabber-roster-open))
  (should (eq (lookup-key romacs-jabber-roster-mode-map (kbd "n")) #'romacs-jabber-roster-next))
  (should (eq (lookup-key romacs-jabber-roster-mode-map (kbd "p")) #'romacs-jabber-roster-previous))
  (should (eq (lookup-key romacs-jabber-roster-mode-map [remap next-line]) #'romacs-jabber-roster-next))
  (should (eq (lookup-key romacs-jabber-roster-mode-map [remap previous-line]) #'romacs-jabber-roster-previous))
  (should (eq (lookup-key romacs-jabber-roster-mode-map (kbd "P")) #'romacs-jabber-set-presence))
  (should (eq (lookup-key romacs-jabber-roster-mode-map (kbd "/")) #'romacs-jabber-roster-filter))
  (should (eq (lookup-key romacs-jabber-roster-mode-map (kbd "C-c C-o")) #'romacs-jabber-roster-menu))
  (should (eq (lookup-key romacs-jabber-global-map (kbd "C-r")) #'romacs-jabber)))

(provide 'romacs-jabber-tests)
;;; romacs-jabber-tests.el ends here
