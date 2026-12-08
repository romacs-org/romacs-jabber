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
      (should (equal (get-text-property p-code 'display styled) '(space :width 0.45)))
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
              "account" "me@ex" "jid" "dev@conference.example.org" "name" "Dev" "joined" t "unread" 0 "mentions" 0 "participant_count" 5))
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
  "RPC error extraction handles hash tables, plists, strings, and symbols without crashing."
  (should (equal (romacs-jabber-rpc-error-message (romacs-jabber-rpc-object "message" "boom")) "boom"))
  (should (equal (romacs-jabber-rpc-error-message '(:kind queue-full :message "full")) "full"))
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
              "account" "me@ex" "jid" "dev@conference.example.org" "name" "Dev" "joined" t "unread" 0 "mentions" 0))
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
      (should (equal (plist-get (romacs-list-row) :jid) "dev@conference.example.org"))
      (romacs-jabber-roster-next 1)
      (should (equal (plist-get (romacs-list-row) :jid) "bob@ex"))
      (romacs-jabber-roster-previous 1)
      (should (equal (plist-get (romacs-list-row) :jid) "dev@conference.example.org")))))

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
        (key (cons "me@ex" "room@conference.example.org"))
        (m1 (romacs-jabber-rpc-object
             "id" 10 "account" "me@ex" "peer" "room@conference.example.org" "type" "groupchat"
             "direction" "in" "sender_nick" "bob" "body" "```elixir\ndef ok, do: :ok\n```"
             "timestamp" 1796625100))
        (m2 (romacs-jabber-rpc-object
             "id" 11 "account" "me@ex" "peer" "room@conference.example.org" "type" "groupchat"
             "direction" "in" "sender_nick" "alice" "body" "fast follow-up"
             "timestamp" 1796625110)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "room@conference.example.org"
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
         ;; Unread list has a@ex and dev@conference.example.org; current chat c@ex was already marked read & removed!
         (romacs-jabber--unread-conversations
          (list (romacs-jabber-rpc-object "account" "me@ex" "peer" "dev@conference.example.org" "type" "groupchat" "name" "Dev")
                (romacs-jabber-rpc-object "account" "me@ex" "peer" "a@ex" "type" "chat" "name" "Alice"))))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "c@ex")
      (cl-letf (((symbol-function 'romacs-jabber-chat-open)
                 (lambda (_acc peer type title &rest _more) (push (list peer type title) opened))))
        (romacs-jabber-next-unread)
        (romacs-jabber-prev-unread)
        (should (equal (nreverse opened)
                       '(("dev@conference.example.org" "groupchat" "Dev")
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
  (let* ((key (cons "me@ex" "room@conference.example.org"))
         (m1 (romacs-jabber-rpc-object
              "id" 1 "account" "me@ex" "peer" "room@conference.example.org" "type" "groupchat"
              "direction" "in" "sender_nick" "alice" "body" "one"
              "timestamp" 1796626000))
         (m2 (romacs-jabber-rpc-object
              "id" 2 "account" "me@ex" "peer" "room@conference.example.org" "type" "groupchat"
              "direction" "in" "sender_nick" "bob" "body" "two"
              "timestamp" 1796626010))
         (m3 (romacs-jabber-rpc-object
              "id" 3 "account" "me@ex" "peer" "room@conference.example.org" "type" "groupchat"
              "direction" "in" "sender_nick" "bob" "body" "three grouped"
              "timestamp" 1796626020))
         (m4 (romacs-jabber-rpc-object
              "id" 4 "account" "me@ex" "peer" "room@conference.example.org" "type" "groupchat"
              "direction" "in" "sender_nick" "carol" "body" "four incoming"
              "timestamp" 1796626030)))
    (with-temp-buffer
      (romacs-jabber-chat-mode)
      (setq romacs-jabber-chat--account "me@ex"
            romacs-jabber-chat--peer "room@conference.example.org"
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

(ert-deftest romacs-jabber-account-proxy-and-tls-wire ()
  "Account expansion preserves SOCKS5 `:proxy' and `:verify-tls' options."
  (let* ((romacs-jabber-accounts
          '(("alice@example.org"
             :password "pw"
             :proxy (:type socks5 :host "127.0.0.1" :port 9050)
             :verify-tls nil)))
         (params (romacs-jabber-rpc-configure-params))
         (acc (aref (gethash "accounts" params) 0))
         (proxy (gethash "proxy" acc)))
    (should (hash-table-p proxy))
    (should (equal (gethash "type" proxy) "socks5"))
    (should (equal (gethash "host" proxy) "127.0.0.1"))
    (should (eql (gethash "port" proxy) 9050))
    (should (eq (gethash "verify_tls" acc) :false))))

(ert-deftest romacs-jabber-xdata-form-roundtrip ()
  "XEP-0004 form editor renders fields, toggles boolean, and collects submit payload."
  (let* ((f1 (romacs-jabber-rpc-object
              "var" "FORM_TYPE" "type" "hidden" "values" '("http://jabber.org/protocol/muc#roomconfig")))
         (f2 (romacs-jabber-rpc-object
              "var" "public" "type" "boolean" "label" "Public room" "values" '("0") "required" :false))
         (f3 (romacs-jabber-rpc-object
              "var" "title" "type" "text-single" "label" "Title" "values" '("Dev") "required" t))
         (form (romacs-jabber-rpc-object "title" "Config" "instructions" '("Edit") "fields" (list f1 f2 f3)))
         (captured nil)
         (buf (save-window-excursion
                (romacs-jabber-xdata-open "*test-xdata*" form
                                          (lambda (fields action) (setq captured (list fields action)))))))
    (unwind-protect
        (with-current-buffer buf
          (should (derived-mode-p 'romacs-jabber-xdata-form-mode))
          (should (string-match-p "Public room" (buffer-string)))
          (romacs-jabber-xdata-edit-field)
          (romacs-jabber-xdata-submit)
          (should (equal (cadr captured) "complete"))
          (let* ((vec (car captured))
                 (pub (cl-find-if (lambda (f) (equal (gethash "var" f) "public")) (append vec nil))))
            (should (equal (aref (gethash "values" pub) 0) "1"))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest romacs-jabber-uri-parsing ()
  "RFC 5122 `xmpp:' URI parser handles join, command, message, and bare chat."
  (let ((join (romacs-jabber-uri-parse "xmpp:dev@conference.example.org?join"))
        (cmd (romacs-jabber-uri-parse "xmpp:example.org?command;node=ping%20me"))
        (bare (romacs-jabber-uri-parse "xmpp:alice@example.org")))
    (should (equal (plist-get join :jid) "dev@conference.example.org"))
    (should (equal (plist-get join :method) "join"))
    (should (equal (plist-get cmd :method) "command"))
    (should (equal (cdr (assoc "node" (plist-get cmd :args))) "ping me"))
    (should (equal (plist-get bare :jid) "alice@example.org"))
    (should (null (plist-get bare :method)))
    (should-error (romacs-jabber-uri-parse "xmpp://auth@example.org/alice"))))

(ert-deftest romacs-jabber-chat-me-action-encryption-and-reply-jump ()
  "Chat formatting renders XEP-0245 /me, XEP-0380 encryption badge, thread tag, and reply jump."
  (with-temp-buffer
    (romacs-jabber-chat-mode)
    (let* ((m1 (romacs-jabber-rpc-object
                "id" 10 "account" "me@example.org" "peer" "alice@example.org"
                "type" "chat" "direction" "in" "sender_nick" "alice"
                "stanza_id" "orig-10" "body" "/me waves hello"
                "timestamp" 1700000100))
           (m2 (romacs-jabber-rpc-object
                "id" 11 "account" "me@example.org" "peer" "alice@example.org"
                "type" "chat" "direction" "in" "sender_nick" "alice"
                "stanza_id" "orig-11" "body" "encrypted fallback"
                "encryption" "OMEMO" "thread_id" "thr-42"
                "reply_to_id" "orig-10"
                "reply_preview" (romacs-jabber-rpc-object "id" 10 "sender_nick" "alice" "body" "/me waves hello")
                "timestamp" 1700000120)))
      (romacs-jabber-chat--set-messages (list m1 m2))
      (romacs-jabber-chat--render-all (current-buffer) nil t)
      (let ((txt (buffer-string)))
        (should (string-match-p "\\* alice waves hello" txt))
        (should (string-match-p "\\[OMEMO\\]" txt))
        (should (string-match-p "thr-42" txt)))
      (should (eql (romacs-jabber-chat--msg-id-at-point) 11))
      (romacs-jabber-chat-goto-reply-target)
      (should (eql (romacs-jabber-chat--msg-id-at-point) 10)))))

(ert-deftest romacs-jabber-composer-sent-history-and-autoaway-pure ()
  "Composer recalls sent history with M-p/M-n preserving unsent draft, and autoaway transitions cleanly."
  (with-temp-buffer
    (romacs-jabber-composer-mode)
    (setq romacs-jabber-composer--history '("second" "first"))
    (insert "draft in progress")
    (romacs-jabber-composer-history-prev)
    (should (equal (buffer-string) "second"))
    (romacs-jabber-composer-history-prev)
    (should (equal (buffer-string) "first"))
    (romacs-jabber-composer-history-next)
    (should (equal (buffer-string) "second"))
    (romacs-jabber-composer-history-next)
    (should (equal (buffer-string) "draft in progress")))
  (let ((romacs-jabber-autoaway-timeout 5)
        (romacs-jabber-autoaway-xa-timeout 15))
    (should (null (romacs-jabber-presence--desired-state 60)))
    (should (eq (romacs-jabber-presence--desired-state 360) 'away))
    (should (eq (romacs-jabber-presence--desired-state 1000) 'xa))))

(ert-deftest romacs-jabber-alerts-mode-line-and-media-urls ()
  "Mode-line supports compact and detailed activity formats; media URL extractor deduplicates."
  (let* ((conv (romacs-jabber-rpc-object "peer" "dev@conference.example.org" "type" "groupchat" "count" 2))
         (romacs-jabber-mode-line-compact t))
    (should (string-match-p "XMPP:2" (romacs-jabber-alerts-format-mode-line 2 (list conv) nil)))
    (setq romacs-jabber-mode-line-compact nil)
    (should (string-match-p "#dev(2)" (romacs-jabber-alerts-format-mode-line 2 (list conv) nil))))
  (let* ((msg (romacs-jabber-rpc-object
               "body" "Look https://example.org/pic.png and https://example.org/doc."
               "oob" (list (romacs-jabber-rpc-object "url" "https://example.org/pic.png"))))
         (urls (romacs-jabber-media-extract-urls msg)))
    (should (equal urls '("https://example.org/pic.png" "https://example.org/doc")))
    (should (romacs-jabber-media-image-url-p "https://example.org/pic.png"))
    (should-not (romacs-jabber-media-image-url-p "https://example.org/doc"))
    (should-not romacs-jabber-chat-display-images)
    (should-not romacs-jabber-chat-display-link-previews)))

(ert-deftest romacs-jabber-out-of-order-live-insert-and-edit-point-retention ()
  "Out-of-order live arrivals sort chronologically and in-place edits preserve point."
  (let* ((buf (generate-new-buffer " *rj-order-test*"))
         (m-new (romacs-jabber-rpc-object
                 "id" 20 "account" "me@example.org" "peer" "bob@example.org"
                 "type" "chat" "direction" "in" "sender_nick" "bob"
                 "body" "newer message" "timestamp" 1700001000))
         (m-old (romacs-jabber-rpc-object
                 "id" 21 "account" "me@example.org" "peer" "bob@example.org"
                 "type" "chat" "direction" "in" "sender_nick" "bob"
                 "body" "older arrival" "timestamp" 1700000500)))
    (unwind-protect
        (with-current-buffer buf
          (romacs-jabber-chat-mode)
          (setq romacs-jabber-chat--account "me@example.org"
                romacs-jabber-chat--peer "bob@example.org")
          (romacs-jabber-chat--insert-live-message buf m-new "newer message" t)
          (romacs-jabber-chat--insert-live-message buf m-old "older arrival" t)
          (should (equal (mapcar (lambda (m) (gethash "id" m)) romacs-jabber-chat--messages)
                         '(21 20)))
          (let ((pos (text-property-any (point-min) (point-max) 'romacs-jabber-msg-id 20)))
            (goto-char (+ pos 5))
            (let ((edited (copy-hash-table m-new)))
              (puthash "body" "newer message edited" edited)
              (puthash "edited" t edited)
              (romacs-jabber-chat--apply-live-update buf edited "newer message edited" nil t)
              (should (eql (get-text-property (point) 'romacs-jabber-msg-id) 20)))))
      (kill-buffer buf))))

(ert-deftest romacs-jabber-standalone-compose-preserves-failed-recipients ()
  "Standalone compose keeps draft and failed recipients when any RPC fails."
  (let* ((buf (generate-new-buffer " *rj-compose-fail*")))
    (unwind-protect
        (with-current-buffer buf
          (romacs-jabber-compose-mode)
          (setq romacs-jabber-compose--account "me@example.org"
                romacs-jabber-compose--recipients '("ok@example.org" "fail@example.org"))
          (insert "Important announcement")
          (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                     (lambda (_m params cb)
                       (if (equal (gethash "peer" params) "fail@example.org")
                           (funcall cb nil "not_connected")
                         (funcall cb (romacs-jabber-rpc-object "ok" t) nil)))))
            (romacs-jabber-compose-send))
          (should (buffer-live-p buf))
          (should (equal romacs-jabber-compose--recipients '("fail@example.org")))
          (should (string-match-p "Important announcement" (buffer-string))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest romacs-jabber-xdata-action-enforcement ()
  "XEP-0004 form editor uses server default-action and rejects unoffered actions."
  (let* ((submitted nil)
         (form (romacs-jabber-rpc-object "title" "Step 1" "fields" nil))
         (buf (romacs-jabber-xdata-open
               " *rj-xdata-act*" form
               (lambda (_fields action) (setq submitted action))
               nil '("next") nil "next")))
    (unwind-protect
        (with-current-buffer buf
          (should-error (romacs-jabber-xdata-prev-stage) :type 'user-error)
          (romacs-jabber-xdata-submit)
          (should (equal submitted "next")))
      (kill-buffer buf)))
  ;; Single-stage form (actions nil) rejects next/prev navigation.
  (let* ((form (romacs-jabber-rpc-object "title" "Single" "fields" nil))
         (buf (romacs-jabber-xdata-open " *rj-xdata-single*" form (lambda (_f _a) nil))))
    (unwind-protect
        (with-current-buffer buf
          (should-error (romacs-jabber-xdata-next-stage) :type 'user-error)
          (should-error (romacs-jabber-xdata-prev-stage) :type 'user-error))
      (kill-buffer buf))))

(ert-deftest romacs-jabber-standalone-compose-preserves-concurrent-edits ()
  "Standalone compose keeps the buffer alive if user edited text while send was in flight."
  (let* ((buf (generate-new-buffer " *rj-compose-edit*"))
         (cb nil))
    (unwind-protect
        (with-current-buffer buf
          (romacs-jabber-compose-mode)
          (setq romacs-jabber-compose--account "me@example.org"
                romacs-jabber-compose--recipients '("alice@example.org"))
          (insert "First draft")
          (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                     (lambda (_m _p fn) (setq cb fn))))
            (romacs-jabber-compose-send))
          (insert "\nSecond thought")
          (funcall cb (romacs-jabber-rpc-object "ok" t) nil)
          (should (buffer-live-p buf))
          (should (string-match-p "Second thought" (buffer-string))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest romacs-jabber-media-generation-and-dedup ()
  "Media overlay attachment deduplicates by (msg-id, url) and reconciles on edit."
  (let ((buf (generate-new-buffer " *rj-media-gen*")))
    (unwind-protect
        (with-current-buffer buf
          (romacs-jabber-chat-mode)
          (let ((inhibit-read-only t))
            (insert (propertize "msg body\n" 'romacs-jabber-msg-span 7 'romacs-jabber-msg-id 7)))
          (romacs-jabber-media--attach-overlay buf 7 "https://example.org/a" "preview\n")
          (romacs-jabber-media--attach-overlay buf 7 "https://example.org/a" "preview\n")
          (should (= (length (cl-remove-if-not (lambda (ov) (overlay-get ov 'romacs-jabber-media))
                                               (overlays-in (point-min) (point-max))))
                     1))
          ;; Editing out the URL removes its obsolete overlay
          (romacs-jabber-media-reconcile-message
           buf (romacs-jabber-rpc-object "id" 7 "body" "no links now"))
          (should (= (length (cl-remove-if-not (lambda (ov) (overlay-get ov 'romacs-jabber-media))
                                               (overlays-in (point-min) (point-max))))
                     0)))
      (kill-buffer buf))))

(ert-deftest romacs-jabber-composer-history-does-not-leak-across-modes ()
  "Switching from send to reply after M-p resolves send history without leaking draft into reply."
  (let ((comp (generate-new-buffer " *rj-hist-leak*")))
    (unwind-protect
        (with-current-buffer comp
          (romacs-jabber-composer-mode)
          (setq romacs-jabber-composer--context '(:mode send)
                romacs-jabber-composer--history '("old sent"))
          (insert "my send draft")
          (romacs-jabber-composer-history-prev)
          (should (equal (buffer-string) "old sent"))
          (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "m1" :preview "bob: hi"))
          (should (equal romacs-jabber-composer--stashed-draft "my send draft"))
          (should (null romacs-jabber-composer--history-index))
          (should (null romacs-jabber-composer--history-draft))
          (romacs-jabber-composer-history-next)
          (should (equal (buffer-string) ""))
          ;; Editing recalled text before switching preserves BOTH edited text (stash) AND original draft (kill-ring)
          (setq romacs-jabber-composer--context '(:mode send)
                romacs-jabber-composer--stashed-draft nil
                kill-ring nil)
          (let ((inhibit-modification-hooks t)) (erase-buffer) (insert "orig send draft"))
          (romacs-jabber-composer-history-prev)
          (insert " + edited")
          (romacs-jabber-composer--apply-open-state comp '(:mode reply :id "m2" :preview "bob: yo"))
          (should (equal romacs-jabber-composer--stashed-draft "old sent + edited"))
          (should (equal (car kill-ring) "orig send draft")))
      (kill-buffer comp))))

(ert-deftest romacs-jabber-full-jid-dm-routes-bare-events-and-keeps-wire-target ()
  "Opening a normal 1:1 full JID registers under bare peer for live events while sending to wire JID."
  (let ((sent-peer nil)
        (buf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                   (lambda (method params &optional cb)
                     (pcase method
                       ("messages.list"
                        (when cb
                          (funcall cb (romacs-jabber-rpc-object
                                       "messages" nil "has_more" :false
                                       "peer" "alice@example.org" "is_muc_pm" :false)
                                   nil)))
                       ("messages.send"
                        (setq sent-peer (gethash "peer" params))))))
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          (setq buf (romacs-jabber-chat-open "me@example.org" "alice@example.org/phone" "chat"))
          (should (eq (romacs-jabber-chat-find-buffer "me@example.org" "alice@example.org") buf))
          (romacs-jabber-chat-send buf "ping" '(:mode send))
          (should (equal sent-peer "alice@example.org/phone"))
          (romacs-jabber-chat-handle-message
           (romacs-jabber-rpc-object
            "id" 99 "account" "me@example.org" "peer" "alice@example.org"
            "type" "chat" "direction" "in" "sender_nick" "alice"
            "body" "bare event arrives" "timestamp" 1700009000))
          (with-current-buffer buf
            (should (string-match-p "bare event arrives" (buffer-string)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;; RPC client on `romacs-service'

(ert-deftest romacs-jabber-rpc-wire-null-mapping ()
  "Outbound nil becomes JSON null without mutating params; inbound null becomes nil."
  (let* ((inner (romacs-jabber-rpc-object "b" nil))
         (params (romacs-jabber-rpc-object "a" nil "v" (vector inner) "f" :false "n" 1))
         (wire (romacs-jabber-rpc--wire-params params)))
    (should (eq (gethash "a" wire) :null))
    (should (eq (gethash "b" (aref (gethash "v" wire) 0)) :null))
    (should (eq (gethash "f" wire) :false))
    (should (null (gethash "a" params :missing)))
    (should (null (gethash "b" inner :missing)))
    (should (null (romacs-jabber-rpc--wire-params nil)))
    (should (equal (cdr (romacs-service-core-encode-request
                         1 "messages.react"
                         (romacs-jabber-rpc--wire-params
                          (romacs-jabber-rpc-object
                           "account" "me@example.org" "thread_id" nil "moderate" :false
                           "reason" :omit "emojis" [] "items" (vector (romacs-jabber-rpc-object "b" nil))))
                         (* 1024 1024)))
                   (concat "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"messages.react\","
                           "\"params\":{\"account\":\"me@example.org\",\"thread_id\":null,"
                           "\"moderate\":false,\"emojis\":[],\"items\":[{\"b\":null}]}}\n"))))
  (let ((decoded (romacs-service-core-parse-line
                  "{\"a\":null,\"l\":[null,{\"c\":null,\"d\":2}],\"f\":false}")))
    (romacs-jabber-rpc--from-wire decoded)
    (should (null (gethash "a" decoded :missing)))
    (should (null (car (gethash "l" decoded))))
    (should (null (gethash "c" (cadr (gethash "l" decoded)) :missing)))
    (should (equal (gethash "d" (cadr (gethash "l" decoded))) 2))
    (should (eq (gethash "f" decoded) :false))))

(ert-deftest romacs-jabber-rpc-error-helpers-handle-hash-tables-and-plists ()
  "Error helpers read daemon JSON-RPC errors and `romacs-service' error plists."
  (let ((daemon (romacs-jabber-rpc--error "sent_persist_failed" "persist failed"))
        (service (list :kind 'timeout :message "Service request 3 timed out")))
    (should (equal (romacs-jabber-rpc-error-message daemon) "persist failed"))
    (should (equal (romacs-jabber-rpc-error-kind daemon) "sent_persist_failed"))
    (should (equal (romacs-jabber-rpc-error-message service) "Service request 3 timed out"))
    (should (equal (romacs-jabber-rpc-error-kind service) "timeout"))
    (should (equal (romacs-jabber-rpc-error-message '(:kind closed)) "closed"))
    (should-not (romacs-jabber-rpc-error-kind "plain"))
    (should-not (romacs-jabber-rpc-error-kind (romacs-jabber-rpc-object "message" "x")))))

(ert-deftest romacs-jabber-rpc-lifecycle-hook-table ()
  "Disconnect fires only when leaving `ready' unexpectedly; reconnect only after a prior ready."
  (should (eq (romacs-jabber-rpc--lifecycle-hook 'ready 'reconnecting t)
              'romacs-jabber-disconnect-functions))
  (should (eq (romacs-jabber-rpc--lifecycle-hook 'ready 'failed t)
              'romacs-jabber-disconnect-functions))
  (should-not (romacs-jabber-rpc--lifecycle-hook 'ready 'stopped t))
  (should-not (romacs-jabber-rpc--lifecycle-hook 'connecting 'reconnecting nil))
  (should-not (romacs-jabber-rpc--lifecycle-hook 'configuring 'ready nil))
  (should (eq (romacs-jabber-rpc--lifecycle-hook 'configuring 'ready t)
              'romacs-jabber-reconnect-functions)))

(defvar romacs-jabber-test--servers nil
  "Fake daemon server processes started by the current test.")

(defmacro romacs-jabber-test--with-socket (sock &rest body)
  "Run BODY with SOCK bound to a private temp daemon socket path.
The `jabber' service is registered fresh, user-managed, and removed after."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "rj-svc-" t))
          (,sock (expand-file-name "jabber.sock" dir))
          (process-environment (cons (concat "ROMACS_JABBER_SOCKET=" ,sock)
                                     process-environment))
          (romacs-jabber-service-supervise 'external)
          (romacs-jabber-rpc--was-connected nil)
          (romacs-jabber-test--servers nil))
     (romacs-service-unregister 'jabber)
     (unwind-protect
         (progn ,@body)
       (when (romacs-service-get 'jabber)
         (romacs-service-close 'jabber t))
       (romacs-service-unregister 'jabber)
       (dolist (server romacs-jabber-test--servers)
         (romacs-jabber-test--stop-daemon server))
       (ignore-errors (delete-directory dir t)))))

(defun romacs-jabber-test--wait (pred &optional timeout)
  "Pump process I/O and timers until PRED is non-nil or TIMEOUT seconds pass."
  (let ((deadline (+ (float-time) (or timeout 3.0))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall pred)))

(defun romacs-jabber-test--send (client &rest pairs)
  "Send a JSON-RPC 2.0 object built from PAIRS to fake daemon CLIENT."
  (process-send-string
   client
   (concat (json-serialize (apply #'romacs-jabber-rpc-object "jsonrpc" "2.0" pairs)) "\n")))

(defun romacs-jabber-test--start-daemon (sock epoch handler)
  "Start a fake romacs-jabber daemon on SOCK greeting with EPOCH.
HANDLER is called with (CLIENT MSG) for each parsed request."
  (let ((server
         (make-network-process
          :name (format "rj-fake-daemon-%s" epoch)
          :server t :family 'local :service sock :coding 'binary :noquery t
          :log (lambda (server client _msg)
                 (process-put server 'client client)
                 (set-process-framing client 'lines (* 1024 1024))
                 (process-send-string
                  client
                  (concat (json-serialize
                           (romacs-jabber-rpc-object
                            "hello" "romacs-jabber" "version" [1 0] "capabilities" []
                            "max_line" 1048576 "db" "example.db" "epoch" epoch))
                          "\n")))
          :filter (lambda (client frames)
                    (dolist (line frames)
                      (when-let* ((msg (romacs-service-core-parse-line line)))
                        (funcall handler client msg)))))))
    (push server romacs-jabber-test--servers)
    server))

(defun romacs-jabber-test--stop-daemon (server)
  "Stop fake daemon SERVER and its accepted client."
  (when-let* ((client (process-get server 'client)))
    (when (process-live-p client) (delete-process client)))
  (when (process-live-p server) (delete-process server)))

(ert-deftest romacs-jabber-rpc-cold-start-configures-before-queued-requests ()
  "Queued requests wait for `accounts.configure'; results, errors, nulls and events adapt."
  (romacs-jabber-test--with-socket sock
    (let* ((romacs-jabber-accounts '(("me@example.org" :password "pw")))
           (seen nil) (ok nil) (failed nil) (events nil)
           (romacs-jabber-event-functions
            (list (lambda (method params)
                    (push (list method (gethash "n" params) (gethash "x" params :missing)) events))))
           (client nil))
      (romacs-jabber-test--start-daemon
       sock "ep-1"
       (lambda (c msg)
         (let ((id (gethash "id" msg)) (method (gethash "method" msg)))
           (setq client c)
           (push (cons method (gethash "params" msg)) seen)
           (pcase method
             ("accounts.configure"
              (romacs-jabber-test--send c "id" id "result" (romacs-jabber-rpc-object "accounts" [])))
             ("roster.list"
              (romacs-jabber-test--send c "id" id "result"
                                        (romacs-jabber-rpc-object "contacts" [] "subject" :null)))
             ("messages.send"
              (romacs-jabber-test--send c "id" id "error"
                                        (romacs-jabber-rpc--error "sent_persist_failed" "persist")))))))
      (romacs-jabber-rpc-request "roster.list" (romacs-jabber-rpc-object "account" nil)
                                 (lambda (r e) (setq ok (list r e))))
      (should (romacs-jabber-test--wait (lambda () ok)))
      (should (romacs-jabber-rpc-connected-p))
      (should (equal (romacs-service-epoch 'jabber) "ep-1"))
      (should (equal (mapcar #'car (reverse seen)) '("accounts.configure" "roster.list")))
      (let ((configure (cdr (car (last seen)))))
        (should (equal (gethash "jid" (car (gethash "accounts" configure))) "me@example.org")))
      (should (eq (gethash "account" (cdr (car seen)) :missing) :null))
      (should (null (nth 1 ok)))
      (should (null (gethash "subject" (nth 0 ok) :missing)))
      (romacs-jabber-rpc-request "messages.send" nil (lambda (r e) (setq failed (list r e))))
      (should (romacs-jabber-test--wait (lambda () failed)))
      (should (null (nth 0 failed)))
      (should (equal (romacs-jabber-rpc-error-kind (nth 1 failed)) "sent_persist_failed"))
      (should (equal (romacs-jabber-rpc-error-message (nth 1 failed)) "persist"))
      (romacs-jabber-test--send client "method" "presence.changed"
                                "params" (romacs-jabber-rpc-object "n" 7 "x" :null))
      (should (romacs-jabber-test--wait (lambda () events)))
      (should (equal events '(("presence.changed" 7 nil)))))))

(ert-deftest romacs-jabber-rpc-failed-configure-fails-queued-requests ()
  "A failed `accounts.configure' fails queued requests with its message and never sends them."
  (romacs-jabber-test--with-socket sock
    (let ((romacs-jabber-accounts '(("me@example.org" :password "pw")))
          (inhibit-message t)
          (seen nil) (queued-err nil))
      (romacs-jabber-test--start-daemon
       sock "ep-1"
       (lambda (c msg)
         (push (gethash "method" msg) seen)
         (romacs-jabber-test--send c "id" (gethash "id" msg) "error"
                                   (romacs-jabber-rpc--error "invalid_proxy" "bad proxy"))))
      (romacs-jabber-rpc-request "roster.list" nil (lambda (_r e) (setq queued-err e)))
      (should (romacs-jabber-test--wait (lambda () queued-err)))
      (should (equal (romacs-jabber-rpc-error-kind queued-err) "configure-failed"))
      (should (equal (romacs-jabber-rpc-error-message queued-err) "bad proxy"))
      (should (equal seen '("accounts.configure")))
      (should-not (romacs-jabber-rpc-connected-p)))))

(ert-deftest romacs-jabber-rpc-without-accounts-skips-configure ()
  "With no accounts configured the service is ready at hello and requests go straight out."
  (romacs-jabber-test--with-socket sock
    (let ((romacs-jabber-accounts nil) (seen nil) (ok nil))
      (romacs-jabber-test--start-daemon
       sock "ep-1"
       (lambda (c msg)
         (push (gethash "method" msg) seen)
         (romacs-jabber-test--send c "id" (gethash "id" msg) "result" t)))
      (romacs-jabber-rpc-request "accounts.status" nil (lambda (r _e) (setq ok r)))
      (should (romacs-jabber-test--wait (lambda () ok)))
      (should (equal seen '("accounts.status"))))))

(ert-deftest romacs-jabber-rpc-drop-reconnect-and-explicit-close-hooks ()
  "Drops from ready run disconnect hooks, reconnects run reconnect hooks, close runs neither."
  (romacs-jabber-test--with-socket sock
    (let* ((drops 0) (reconnects 0) (inflight nil) (closed nil)
           (romacs-jabber-accounts nil)
           (romacs-jabber-disconnect-functions (list (lambda () (cl-incf drops))))
           (romacs-jabber-reconnect-functions (list (lambda () (cl-incf reconnects))))
           (server1 (romacs-jabber-test--start-daemon sock "ep-1" #'ignore)))
      (romacs-jabber-rpc-connect)
      (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
      (should (= reconnects 0))
      (romacs-jabber-rpc-request "slow" nil (lambda (_r e) (setq inflight e)))
      (romacs-jabber-test--stop-daemon server1)
      (delete-file sock)
      (should (romacs-jabber-test--wait (lambda () inflight)))
      (should (equal (romacs-jabber-rpc-error-kind inflight) "disconnected"))
      (should (= drops 1))
      (romacs-jabber-test--start-daemon sock "ep-2" #'ignore)
      (should (romacs-jabber-test--wait
               (lambda () (and (romacs-jabber-rpc-connected-p) (= reconnects 1)))))
      (should (equal (romacs-service-epoch 'jabber) "ep-2"))
      (romacs-jabber-rpc-request "slow" nil (lambda (_r e) (setq closed e)))
      (romacs-jabber-rpc-close)
      (should (equal (romacs-jabber-rpc-error-kind closed) "closed"))
      (should-not (romacs-jabber-rpc-connected-p))
      (should (= drops 1))
      (should-not romacs-jabber-rpc--was-connected))))

(ert-deftest romacs-jabber-rpc-immediate-failure-keeps-composer-draft ()
  "A request that fails inside `romacs-jabber-rpc-request' still reaches its
callback only afterwards, so the composer restores the reply draft it cleared."
  (romacs-jabber-test--with-socket _sock
    (let ((inhibit-message t)
          (chat (generate-new-buffer " *rj-sync-chat*"))
          (comp (generate-new-buffer " *rj-sync-comp*"))
          (called nil) (returned nil))
      (unwind-protect
          (progn
            (romacs-jabber-rpc-request "roster.list" nil
                                       (lambda (_r e) (setq called (list returned e))))
            (setq returned t)
            (should-not called)
            (should (romacs-jabber-test--wait (lambda () called)))
            (should (equal (car called) t))
            (should (equal (romacs-jabber-rpc-error-kind (cadr called)) "not-running"))
            (with-current-buffer chat
              (romacs-jabber-chat-mode)
              (setq-local romacs-jabber-chat--account "me@example.org"
                          romacs-jabber-chat--peer "bob@example.org"
                          romacs-jabber-chat--type "chat"))
            (with-current-buffer comp
              (romacs-jabber-composer-mode)
              (setq-local romacs-jabber-composer--chat chat)
              (romacs-jabber-composer--apply-open-state
               comp '(:mode reply :id "r1" :jid "bob@example.org" :preview "bob: hi") "my reply")
              (romacs-jabber-composer-submit)
              (should (romacs-jabber-test--wait (lambda () (equal (buffer-string) "my reply"))))
              (should (eq (plist-get romacs-jabber-composer--context :mode) 'reply))
              (should (equal (plist-get romacs-jabber-composer--context :id) "r1"))))
        (kill-buffer chat)
        (kill-buffer comp)))))

(ert-deftest romacs-jabber-rpc-failing-launcher-settles-queued-requests ()
  "A daemon launcher that exits at once stops retrying after the cold-start cap
and fails queued requests with an actionable error."
  (romacs-jabber-test--with-socket sock
    (let* ((launcher (expand-file-name "romacs-jabber-daemon" (file-name-directory sock)))
           (romacs-jabber-program launcher)
           (romacs-jabber-service-supervise 'child)
           (romacs-jabber-rpc--cold-start-attempts 2)
           (inhibit-message t)
           (err nil))
      (with-temp-file launcher
        (insert "#!/bin/sh\necho 'release not built; run make build' >&2\nexit 1\n"))
      (set-file-modes launcher #o755)
      (romacs-jabber-rpc-request "roster.list" nil (lambda (_r e) (setq err e)))
      (should (romacs-jabber-test--wait (lambda () err) 5.0))
      (should (equal (romacs-jabber-rpc-error-kind err) "unavailable"))
      (should (string-match-p "make build" (romacs-jabber-rpc-error-message err)))
      (should (eq (plist-get (romacs-service-status 'jabber) :phase) 'stopped))
      (should-not (romacs-jabber-rpc-connected-p)))))

(ert-deftest romacs-jabber-rpc-option-changes-keep-live-connection ()
  "Changing the timeout or supervise mode never closes a live connection;
the timeout applies to later requests and supervise after a close."
  (romacs-jabber-test--with-socket sock
    (let ((romacs-jabber-accounts nil) (romacs-jabber-request-timeout nil)
          (held nil) (held-result nil) (timed-out nil))
      (romacs-jabber-test--start-daemon
       sock "ep-1"
       (lambda (c msg)
         (when (equal (gethash "method" msg) "held")
           (setq held (cons c (gethash "id" msg))))))
      (romacs-jabber-rpc-connect)
      (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
      (let ((svc (romacs-service-get 'jabber)))
        (romacs-jabber-rpc-request "held" nil (lambda (r _e) (setq held-result r)))
        (should (romacs-jabber-test--wait (lambda () held)))
        (customize-set-variable 'romacs-jabber-request-timeout 0.2)
        (customize-set-variable 'romacs-jabber-service-supervise 'child)
        (should (eq (romacs-jabber-rpc--service) svc))
        (should (romacs-jabber-rpc-connected-p))
        (romacs-jabber-rpc-request "silent" nil (lambda (_r e) (setq timed-out e)))
        (should (romacs-jabber-test--wait (lambda () timed-out)))
        (should (equal (romacs-jabber-rpc-error-kind timed-out) "timeout"))
        (romacs-jabber-test--send (car held) "id" (cdr held) "result" "late")
        (should (romacs-jabber-test--wait (lambda () held-result)))
        (should (equal held-result "late"))
        (should (eq (plist-get (romacs-service-status 'jabber) :supervise) 'external))
        (romacs-jabber-rpc-close)
        (should (eq (romacs-jabber-rpc--service) svc))
        (should (eq (plist-get (romacs-service-status 'jabber) :supervise) 'child))))))

(ert-deftest romacs-jabber-rpc-supervise-change-reaches-dashboard-connect-and-restart ()
  "`romacs-service-restart' and `romacs-service-connect', as `M-x romacs-services'
calls them, use a supervise mode changed while the connection was live."
  (romacs-jabber-test--with-socket sock
    (let* ((dir (file-name-directory sock))
           (marker (expand-file-name "spawned" dir))
           (launcher (expand-file-name "romacs-jabber-daemon" dir))
           (romacs-jabber-program launcher)
           (romacs-jabber-rpc--cold-start-attempts 1)
           (romacs-jabber-accounts nil)
           (inhibit-message t)
           (server (romacs-jabber-test--start-daemon sock "ep-1" #'ignore))
           (supervise (lambda () (plist-get (romacs-service-status 'jabber) :supervise))))
      (with-temp-file launcher
        (insert (format "#!/bin/sh\ntouch '%s'\nexit 1\n" marker)))
      (set-file-modes launcher #o755)
      (romacs-jabber-rpc-connect)
      (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
      (customize-set-variable 'romacs-jabber-service-supervise 'child)
      (should (eq (funcall supervise) 'external))
      (should (romacs-jabber-rpc-connected-p))
      (romacs-service-restart 'jabber)
      (should (eq (funcall supervise) 'child))
      (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
      (should-not (file-exists-p marker))
      (customize-set-variable 'romacs-jabber-service-supervise 'external)
      (romacs-service-close 'jabber)
      (should (eq (funcall supervise) 'external))
      (romacs-jabber-test--stop-daemon server)
      (delete-file sock)
      (customize-set-variable 'romacs-jabber-service-supervise 'child)
      (should (eq (funcall supervise) 'child))
      (romacs-service-connect 'jabber)
      (should (romacs-jabber-test--wait (lambda () (file-exists-p marker)))))))

(ert-deftest romacs-jabber-rpc-leaving-child-retires-the-owned-daemon ()
  "Switching a live `child' service to `external' and closing it from
`M-x romacs-services' stops the daemon it started; the next connect does
not reach that daemon or start another."
  (romacs-jabber-test--with-socket sock
    (let* ((launcher (expand-file-name "romacs-jabber-daemon" (file-name-directory sock)))
           (romacs-jabber-program launcher)
           (romacs-jabber-service-supervise 'child)
           (romacs-jabber-accounts nil)
           (inhibit-message t)
           (server nil) (child nil))
      (with-temp-file launcher (insert "#!/bin/sh\nexec sleep 30\n"))
      (set-file-modes launcher #o755)
      (romacs-service-connect (romacs-jabber-rpc--service))
      (setq child (romacs-service-child-process (romacs-service-get 'jabber)))
      (should (process-live-p child))
      (setq server (romacs-jabber-test--start-daemon sock "ep-child" #'ignore))
      (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
      (customize-set-variable 'romacs-jabber-service-supervise 'external)
      (should (process-live-p child))
      (romacs-service-close 'jabber)
      (should (romacs-jabber-test--wait (lambda () (not (process-live-p child)))))
      (should-not (romacs-service-child-process (romacs-service-get 'jabber)))
      (should (eq (plist-get (romacs-service-status 'jabber) :supervise) 'external))
      (romacs-jabber-test--stop-daemon server)
      (delete-file sock)
      (romacs-service-connect 'jabber)
      (should (eq (plist-get (romacs-service-status 'jabber) :phase) 'failed))
      (should-not (romacs-service-child-process (romacs-service-get 'jabber))))))

(ert-deftest romacs-jabber-rpc-leaving-child-on-configure-failure-keeps-failed ()
  "Switching `child' to `external' while configuring retires the child on
configure failure without overwriting the `failed' phase with `stopped'."
  (romacs-jabber-test--with-socket sock
    (let* ((launcher (expand-file-name "romacs-jabber-daemon" (file-name-directory sock)))
           (romacs-jabber-program launcher)
           (romacs-jabber-service-supervise 'child)
           (romacs-jabber-accounts '(("me@example.org" :password "pw")))
           (inhibit-message t)
           (server nil) (child nil) (seen-phases nil))
      (with-temp-file launcher (insert "#!/bin/sh\nexec sleep 30\n"))
      (set-file-modes launcher #o755)
      (setq server
            (romacs-jabber-test--start-daemon
             sock "ep-fail"
             (lambda (client msg)
               (when (equal (gethash "method" msg) "accounts.configure")
                 (customize-set-variable 'romacs-jabber-service-supervise 'external)
                 (process-send-string
                  client
                  (concat (json-serialize
                           (romacs-jabber-rpc-object
                            "jsonrpc" "2.0" "id" (gethash "id" msg)
                            "error" (romacs-jabber-rpc--error "bad_config" "rejected")))
                          "\n"))))))
      (let ((romacs-service-change-hook
             (list (lambda (svc _old new)
                     (when (eq svc (romacs-service-get 'jabber))
                       (push new seen-phases))))))
        (let ((svc (romacs-jabber-rpc--service)))
          (setf (romacs-service-child-process svc)
                (make-process :name "fake-jabber-child" :command (list launcher) :noquery t))
          (setq child (romacs-service-child-process svc))
          (romacs-service-connect svc)
          (should (romacs-jabber-test--wait
                   (lambda () (eq (plist-get (romacs-service-status svc) :phase) 'failed))))
          (should (romacs-jabber-test--wait (lambda () (not (process-live-p child)))))
          (should-not (romacs-service-child-process svc))
          (should (eq (plist-get (romacs-service-status svc) :phase) 'failed))
          (should-not (memq 'stopped seen-phases))
          (should (eq (plist-get (romacs-service-status svc) :supervise) 'external)))))))

(ert-deftest romacs-jabber-rpc-invalid-supervise-is-rejected ()
  "Customize rejects a supervise mode `romacs-service' does not accept and
keeps the previous value."
  (romacs-jabber-test--with-socket _sock
    (let ((svc (romacs-jabber-rpc--service)))
      (should-error (customize-set-variable 'romacs-jabber-service-supervise 'no-such-mode))
      (should (eq romacs-jabber-service-supervise 'external))
      (should (eq (romacs-service-spec-supervise (romacs-service-spec svc)) 'external)))))

(ert-deftest romacs-jabber-rpc-supervise-goes-through-romacs-service ()
  "A supervise change reaches the service only through
`romacs-service-set-supervise': refused while live, applied on close."
  (skip-unless (fboundp 'romacs-service-set-supervise))
  (romacs-jabber-test--with-socket sock
    (let* ((romacs-jabber-accounts nil) (calls nil)
           (set-supervise (symbol-function 'romacs-service-set-supervise)))
      (cl-letf (((symbol-function 'romacs-service-set-supervise)
                 (lambda (svc mode)
                   (let ((applied (funcall set-supervise svc mode)))
                     (push (list mode (and applied t)) calls)
                     applied))))
        (romacs-jabber-test--start-daemon sock "ep-1" #'ignore)
        (let ((svc (romacs-jabber-rpc-connect)))
          (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
          (setq calls nil)
          (customize-set-variable 'romacs-jabber-service-supervise 'child)
          (should (equal calls '((child nil))))
          (should (eq (plist-get (romacs-service-status svc) :supervise) 'external))
          (romacs-service-close svc)
          (should (equal (car calls) '(child t)))
          (should (eq (plist-get (romacs-service-status svc) :supervise) 'child)))))))

(ert-deftest romacs-jabber-rpc-default-supervise-follows-the-keeper ()
  "The default is `keeper' when the session may run a keeper and `child'
otherwise; a value set before the option loads is kept."
  (should (featurep 'romacs-service-keeper))
  (let ((keeper (make-temp-file "rj-keeper-" nil nil "#!/bin/sh\n")))
    (set-file-modes keeper #o755)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-keeper-program) (lambda () keeper)))
          (let ((romacs-keeper-enabled t))
            (should (eq (romacs-jabber-rpc--default-supervise) 'keeper))
            (should (eq (eval (car (get 'romacs-jabber-service-supervise 'standard-value)) t) 'keeper))
            (cl-letf (((symbol-function 'romacs-keeper-program) (lambda () "/nonexistent/romacs-keeper")))
              (should (eq (romacs-jabber-rpc--default-supervise) 'child))))
          (let ((romacs-keeper-enabled nil))
            (should (eq (romacs-jabber-rpc--default-supervise) 'child))
            (should (eq (eval (car (get 'romacs-jabber-service-supervise 'standard-value)) t) 'child)))
          (let ((romacs-jabber-service-supervise 'external))
            (custom-initialize-default 'romacs-jabber-service-supervise
                                       (car (get 'romacs-jabber-service-supervise 'standard-value)))
            (should (eq romacs-jabber-service-supervise 'external))))
      (delete-file keeper))))

(defconst romacs-jabber-test--keeper-daemon
  "#!/usr/bin/env python3
import json, os, signal, socket, sys
path = os.environ['ROMACS_JABBER_SOCKET']
def leave(*_):
    if os.path.exists(path): os.unlink(path)
    sys.exit(0)
signal.signal(signal.SIGTERM, leave)
if os.path.exists(path): os.unlink(path)
server = socket.socket(socket.AF_UNIX)
server.bind(path)
server.listen(4)
hello = {'hello': 'romacs-jabber', 'version': [1, 0], 'capabilities': [],
         'max_line': 1048576, 'epoch': str(os.getpid())}
while True:
    client, _ = server.accept()
    client.sendall((json.dumps(hello) + '\\n').encode())
    for line in client.makefile('r'):
        message = json.loads(line)
        if 'id' in message:
            reply = {'jsonrpc': '2.0', 'id': message['id'], 'result': {}}
            client.sendall((json.dumps(reply) + '\\n').encode())
    client.close()
"
  "A daemon for the keeper test: greets with its pid as epoch, answers {}.")

(defun romacs-jabber-test--kept-daemons ()
  "The running `service' handles of the attached keeper."
  (cl-remove-if-not (lambda (row) (and (equal (plist-get row :kind) "service")
                                       (eq (car-safe (plist-get row :status)) 'running)))
                    (romacs-keeper-handles)))

(ert-deftest romacs-jabber-rpc-keeper-daemon-outlives-close-and-restarts ()
  "Under `keeper' a real keeper of the test's own starts the daemon: a
fresh service (a restarted editor) reaches the one a closed connection
left, a restart replaces it, and leaving `keeper' on close stops it."
  (skip-unless (and (fboundp 'romacs-service-set-supervise) (featurep 'romacs-service-keeper)
                    (file-executable-p (romacs-keeper-program)) (executable-find "python3")))
  (should-not (romacs-keeper-attached-p))
  (romacs-jabber-test--with-socket sock
    (let* ((romacs-jabber-program (expand-file-name "romacs-jabber-daemon" (file-name-directory sock)))
           (romacs-jabber-accounts nil) (inhibit-message t)
           (romacs-keeper-enabled t) (romacs-keeper-use-systemd nil) (romacs-keeper-attachment nil)
           (epoch (lambda () (romacs-service-epoch 'jabber)))
           (first nil))
      (with-temp-file romacs-jabber-program (insert romacs-jabber-test--keeper-daemon))
      (set-file-modes romacs-jabber-program #o755)
      (romacs-keeper-attach (format "rj-test-%d" (emacs-pid)))
      (unwind-protect
          (progn
            (customize-set-variable 'romacs-jabber-service-supervise 'keeper)
            (romacs-jabber-rpc-connect)
            (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p 10))
            (setq first (funcall epoch))
            (should (= (length (romacs-jabber-test--kept-daemons)) 1))
            (romacs-service-unregister 'jabber)
            (romacs-jabber-rpc-connect)
            (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p 10))
            (should (equal (funcall epoch) first))
            (romacs-service-restart 'jabber)
            (should (romacs-jabber-test--wait
                     (lambda () (and (romacs-jabber-rpc-connected-p) (not (equal (funcall epoch) first))))
                     10))
            (should (= (length (romacs-jabber-test--kept-daemons)) 1))
            (customize-set-variable 'romacs-jabber-service-supervise 'child)
            (should (eq (plist-get (romacs-service-status 'jabber) :supervise) 'keeper))
            (romacs-service-close 'jabber)
            (should (eq (plist-get (romacs-service-status 'jabber) :supervise) 'child))
            (should (romacs-jabber-test--wait (lambda () (null (romacs-jabber-test--kept-daemons))) 10)))
        (ignore-errors (romacs-service-close 'jabber t))
        (ignore-errors (romacs-keeper-shutdown))
        (ignore-errors (romacs-keeper-detach))))))

(ert-deftest romacs-jabber-rpc-configure-respects-request-timeout ()
  "An unanswered `accounts.configure' fails the gate after `romacs-jabber-request-timeout'."
  (romacs-jabber-test--with-socket sock
    (let ((romacs-jabber-accounts '(("me@example.org" :password "pw")))
          (romacs-jabber-request-timeout 0.05)
          (inhibit-message t)
          (status (lambda () (romacs-service-status 'jabber))))
      (romacs-jabber-test--start-daemon sock "ep-1" #'ignore)
      (romacs-jabber-rpc-connect)
      (should (romacs-jabber-test--wait
               (lambda () (eq (plist-get (funcall status) :phase) 'failed))
               1.0))
      (let ((err (plist-get (funcall status) :last-error)))
        (should (equal (romacs-jabber-rpc-error-kind err) "configure-failed"))
        (should (string-match-p "timed out" (romacs-jabber-rpc-error-message err)))))))

(ert-deftest romacs-jabber-rpc-direct-service-close-resets-reconnect-state ()
  "Closing through `romacs-service-close' (as `M-x romacs-services' does) is a
deliberate close: the next connect is fresh and runs no reconnect hooks."
  (romacs-jabber-test--with-socket sock
    (let* ((reconnects 0) (romacs-jabber-accounts nil)
           (romacs-jabber-reconnect-functions (list (lambda () (cl-incf reconnects)))))
      (romacs-jabber-test--start-daemon sock "ep-1" #'ignore)
      (romacs-jabber-rpc-connect)
      (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
      (should romacs-jabber-rpc--was-connected)
      (romacs-service-close 'jabber)
      (should-not romacs-jabber-rpc--was-connected)
      (romacs-jabber-rpc-connect)
      (should (romacs-jabber-test--wait #'romacs-jabber-rpc-connected-p))
      (should (= reconnects 0)))))

(ert-deftest romacs-jabber-rpc-service-spec-and-missing-daemon ()
  "The spec uses the jabber socket, no daemon flags and the supervise option;
a daemon that cannot be found or reached is a `user-error' naming the fix."
  (romacs-jabber-test--with-socket sock
    (should-not (romacs-jabber-rpc-connected-p))
    (should-not (romacs-service-get 'jabber))
    (let* ((romacs-jabber-service-supervise 'child)
           (svc (romacs-jabber-rpc--service))
           (spec (romacs-service-spec svc)))
      (should (eq (romacs-service-spec-supervise spec) 'child))
      (should (equal (romacs-service-socket-path svc) sock))
      (should (null (romacs-service-core-argv spec sock)))
      (customize-set-variable 'romacs-jabber-service-supervise 'external)
      (should (eq (romacs-jabber-rpc--service) svc))
      (should (eq (romacs-service-spec-supervise (romacs-service-spec (romacs-service-get 'jabber)))
                  'external)))
    (let ((err (should-error (romacs-jabber-rpc-connect) :type 'user-error)))
      (should (string-match-p "not running" (cadr err))))
    (let* ((empty (make-temp-file "rj-empty-" t))
           (process-environment (append (list (concat "XDG_DATA_HOME=" empty)
                                              (concat "XDG_DATA_DIRS=" empty))
                                        process-environment))
           (exec-path nil)
           (romacs-jabber-program nil)
           (romacs-jabber-rpc--lib-dir nil))
      (unwind-protect
          (progn
            (customize-set-variable 'romacs-jabber-service-supervise 'child)
            (let ((err (should-error (romacs-jabber-rpc-connect) :type 'user-error)))
              (should (string-match-p "make build" (cadr err)))))
        (delete-directory empty t)))))

(ert-deftest romacs-jabber-sent-persist-failed-never-restores-or-retries ()
  "A `sent_persist_failed' RPC error must not restore composer text or leave recipient on retry list."
  (let ((chat (generate-new-buffer " *rj-persist-chat*"))
        (comp (generate-new-buffer " *rj-persist-comp*"))
        (compose (generate-new-buffer " *rj-persist-compose*"))
        (persist-err (romacs-jabber-rpc--error "sent_persist_failed" "Stanza sent on wire but local persistence failed"))
        (net-err (romacs-jabber-rpc--error "not_connected" "Account is not connected")))
    (unwind-protect
        (progn
          (with-current-buffer chat (romacs-jabber-chat-mode))
          (with-current-buffer comp
            (romacs-jabber-composer-mode)
            (setq romacs-jabber-composer--chat chat
                  romacs-jabber-composer--context '(:mode send))
            (romacs-jabber-composer--handle-send-error comp chat '(:mode send) "already sent" nil persist-err)
            (should (equal (buffer-string) ""))
            (should (null romacs-jabber-composer--stashed-draft)))
          ;; Standalone compose: bob got sent_persist_failed, carol got not_connected -> only carol remains
          (with-current-buffer compose
            (romacs-jabber-compose-mode)
            (setq romacs-jabber-compose--account "me@example.org"
                  romacs-jabber-compose--recipients '("bob@example.org" "carol@example.org"))
            (insert "broadcast body")
            (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                       (lambda (_method params &optional cb)
                         (let ((peer (gethash "peer" params)))
                           (funcall cb nil (if (equal peer "bob@example.org") persist-err net-err))))))
              (romacs-jabber-compose-send))
            (should (equal romacs-jabber-compose--recipients '("carol@example.org")))))
      (when (buffer-live-p chat) (kill-buffer chat))
      (when (buffer-live-p comp) (kill-buffer comp))
      (when (buffer-live-p compose) (kill-buffer compose)))))

(ert-deftest romacs-jabber-search-and-threads-preserve-muc-pm-identity ()
  "Opening a persisted MUC PM hit from search or threads never selects the room groupchat buffer."
  (let ((room-buf nil)
        (pm-buf nil)
        (search-buf (generate-new-buffer " *rj-search-pm*")))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request) #'ignore)
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          (setq room-buf (romacs-jabber-chat-open "me@example.org" "room@conf.example.org" "groupchat"))
          (with-current-buffer search-buf
            (romacs-jabber-search-mode)
            (setq romacs-jabber-search--hits
                  (list (romacs-jabber-rpc-object
                         "id" 50 "account" "me@example.org"
                         "peer" "room@conf.example.org/alice" "type" "chat"
                         "timestamp" 1700001000 "snippet" "secret pm" "body" "secret pm")))
            (romacs-jabber-search--redraw)
            (goto-char (point-min))
            (setq pm-buf (romacs-jabber-search-open)))
          (should-not (eq pm-buf room-buf))
          (should (equal (buffer-local-value 'romacs-jabber-chat--peer pm-buf) "room@conf.example.org/alice"))
          (should (eq (buffer-local-value 'romacs-jabber-chat--is-muc-pm pm-buf) t)))
      (when (buffer-live-p room-buf) (kill-buffer room-buf))
      (when (buffer-live-p pm-buf) (kill-buffer pm-buf))
      (when (buffer-live-p search-buf) (kill-buffer search-buf)))))

(ert-deftest romacs-jabber-occupant-then-room-open-never-reuses-private-target ()
  "Opening occupant full JID via `chat' then opening room via `groupchat' uses distinct buffers and targets."
  (let ((dm-buf nil)
        (room-buf nil)
        (sent-peer nil)
        (sent-type nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                   (lambda (method params &optional _cb)
                     (when (equal method "messages.send")
                       (setq sent-peer (gethash "peer" params)
                             sent-type (gethash "type" params)))))
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          (setq dm-buf (romacs-jabber-chat-open "me@example.org" "room@conf.example.org/alice" "chat"))
          (setq room-buf (romacs-jabber-chat-open "me@example.org" "room@conf.example.org" "groupchat"))
          (should-not (eq dm-buf room-buf))
          (romacs-jabber-chat-send room-buf "hello room" '(:mode send))
          (should (equal sent-peer "room@conf.example.org"))
          (should (equal sent-type "groupchat")))
      (when (buffer-live-p dm-buf) (kill-buffer dm-buf))
      (when (buffer-live-p room-buf) (kill-buffer room-buf)))))

(ert-deftest romacs-jabber-normal-send-and-unopened-room-pm-live-routing ()
  "Standalone `normal' messages route to open `chat' buffers, and unopened-room PMs rekey cleanly."
  (let ((dm-buf nil)
        (pm-buf nil)
        (list-peers nil)
        (mark-peers nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                   (lambda (method params &optional cb)
                     (pcase method
                       ("messages.list"
                        (push (gethash "peer" params) list-peers)
                        (when (and cb (equal (gethash "peer" params) "auto@conf.example.org/nick"))
                          (funcall cb (romacs-jabber-rpc-object
                                       "messages" nil "has_more" :false
                                       "peer" "auto@conf.example.org/nick" "is_muc_pm" t)
                                   nil)))
                       ("messages.mark_read"
                        (push (gethash "peer" params) mark-peers)))))
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          ;; Standalone `normal' message lands live in open `chat' buffer
          (setq dm-buf (romacs-jabber-chat-open "me@example.org" "alice@example.org" "chat"))
          (romacs-jabber-chat-handle-message
           (romacs-jabber-rpc-object
            "id" 501 "account" "me@example.org" "peer" "alice@example.org"
            "type" "normal" "direction" "out" "sender_nick" "me"
            "body" "standalone notice" "timestamp" 1700010000))
          (with-current-buffer dm-buf
            (should (string-match-p "standalone notice" (buffer-string))))
          ;; Opening room/nick with unopened room sends full JID to daemon and rekeys to MUC PM
          (setq pm-buf (romacs-jabber-chat-open "me@example.org" "auto@conf.example.org/nick" "chat"))
          (should (member "auto@conf.example.org/nick" list-peers))
          (should (member "auto@conf.example.org/nick" mark-peers))
          (should (equal (buffer-local-value 'romacs-jabber-chat--peer pm-buf) "auto@conf.example.org/nick"))
          (should (eq (buffer-local-value 'romacs-jabber-chat--is-muc-pm pm-buf) t))
          (romacs-jabber-chat-handle-message
           (romacs-jabber-rpc-object
            "id" 502 "account" "me@example.org" "peer" "auto@conf.example.org/nick"
            "type" "chat" "is_muc_pm" t "direction" "out" "sender_nick" "me"
            "body" "private echo" "timestamp" 1700010005))
          (with-current-buffer pm-buf
            (should (string-match-p "private echo" (buffer-string)))))
      (when (buffer-live-p dm-buf) (kill-buffer dm-buf))
      (when (buffer-live-p pm-buf) (kill-buffer pm-buf)))))

(ert-deftest romacs-jabber-concurrent-unresolved-occupants-never-cross-redirect ()
  "Opening room/alice then room/bob before Alice's history arrives keeps separate buffers and targets."
  (let ((alice-cb nil)
        (alice-buf nil)
        (bob-buf nil)
        (sent-peer nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                   (lambda (method params &optional cb)
                     (pcase method
                       ("messages.list"
                        (when (equal (gethash "peer" params) "room@conf.example.org/alice")
                          (setq alice-cb cb)))
                       ("messages.send"
                        (setq sent-peer (gethash "peer" params))))))
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          (setq alice-buf (romacs-jabber-chat-open "me@example.org" "room@conf.example.org/alice" "chat"))
          (setq bob-buf (romacs-jabber-chat-open "me@example.org" "room@conf.example.org/bob" "chat"))
          (should-not (eq alice-buf bob-buf))
          ;; Delayed Alice history response resolves Alice ONLY, never hijacking Bob
          (should alice-cb)
          (funcall alice-cb
                   (romacs-jabber-rpc-object
                    "messages" nil "has_more" :false
                    "peer" "room@conf.example.org/alice" "is_muc_pm" t)
                   nil)
          (romacs-jabber-chat-send bob-buf "hi bob" '(:mode send))
          (should (equal sent-peer "room@conf.example.org/bob"))
          (romacs-jabber-chat-send alice-buf "hi alice" '(:mode send))
          (should (equal sent-peer "room@conf.example.org/alice")))
      (when (buffer-live-p alice-buf) (kill-buffer alice-buf))
      (when (buffer-live-p bob-buf) (kill-buffer bob-buf)))))

(ert-deftest romacs-jabber-bare-chat-does-not-hijack-full-jids-and-both-dm-resources-get-live ()
  "Existing bare chat never hijacks full JIDs; two resolved DM resource buffers both receive live events."
  (let ((bare-room nil) (pm-a nil) (pm-b nil) (dm-1 nil) (dm-2 nil)
        (cbs (make-hash-table :test #'equal))
        (sent-peer nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                   (lambda (method params &optional cb)
                     (pcase method
                       ("messages.list" (when cb (puthash (gethash "peer" params) cb cbs)))
                       ("messages.send" (setq sent-peer (gethash "peer" params))))))
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          ;; R9-01: bare chat for room exists -> room/alice and room/bob still get distinct buffers & targets
          (setq bare-room (romacs-jabber-chat-open "me@example.org" "room@conf.example.org" "chat"))
          (setq pm-a (romacs-jabber-chat-open "me@example.org" "room@conf.example.org/alice" "chat"))
          (setq pm-b (romacs-jabber-chat-open "me@example.org" "room@conf.example.org/bob" "chat"))
          (should-not (eq pm-a bare-room))
          (should-not (eq pm-b bare-room))
          (should-not (eq pm-a pm-b))
          (romacs-jabber-chat-send pm-a "to alice" '(:mode send))
          (should (equal sent-peer "room@conf.example.org/alice"))
          ;; R9-02: two DM resources both resolve to bare alice@example.org -> BOTH receive live events
          (setq dm-1 (romacs-jabber-chat-open "me@example.org" "alice@example.org/desktop" "chat"))
          (setq dm-2 (romacs-jabber-chat-open "me@example.org" "alice@example.org/phone" "chat"))
          (funcall (gethash "alice@example.org/desktop" cbs)
                   (romacs-jabber-rpc-object "messages" nil "has_more" :false "peer" "alice@example.org" "is_muc_pm" :false) nil)
          (funcall (gethash "alice@example.org/phone" cbs)
                   (romacs-jabber-rpc-object "messages" nil "has_more" :false "peer" "alice@example.org" "is_muc_pm" :false) nil)
          (romacs-jabber-chat-handle-message
           (romacs-jabber-rpc-object "id" 601 "account" "me@example.org" "peer" "alice@example.org"
                                     "type" "chat" "direction" "in" "sender_nick" "alice"
                                     "body" "reaches both" "timestamp" 1700020000))
          (with-current-buffer dm-1 (should (string-match-p "reaches both" (buffer-string))))
          (with-current-buffer dm-2 (should (string-match-p "reaches both" (buffer-string)))))
      (dolist (b (list bare-room pm-a pm-b dm-1 dm-2))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest romacs-jabber-multi-resource-dm-mam-reopen-and-pending-live-reconciliation ()
  "Pending live messages reconcile on resolution, reopen keeps buffer, and MAM reloads all open resources."
  (let ((dm-1 nil) (dm-2 nil)
        (cbs (make-hash-table :test #'equal))
        (reloads nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                   (lambda (method params &optional cb)
                     (when (equal method "messages.list")
                       (push (gethash "peer" params) reloads)
                       (when cb (puthash (gethash "peer" params) cb cbs)))))
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          (setq dm-1 (romacs-jabber-chat-open "me@example.org" "bob@example.org/desktop" "chat"))
          (setq dm-2 (romacs-jabber-chat-open "me@example.org" "bob@example.org/phone" "chat"))
          ;; R10-02: live bare message arrives while BOTH resources are still pending resolution
          (romacs-jabber-chat-handle-message
           (romacs-jabber-rpc-object "id" 701 "account" "me@example.org" "peer" "bob@example.org"
                                     "type" "chat" "direction" "in" "sender_nick" "bob"
                                     "body" "arrived during pending" "timestamp" 1700030000))
          (funcall (gethash "bob@example.org/desktop" cbs)
                   (romacs-jabber-rpc-object "messages" nil "has_more" :false "peer" "bob@example.org" "is_muc_pm" :false) nil)
          (funcall (gethash "bob@example.org/phone" cbs)
                   (romacs-jabber-rpc-object "messages" nil "has_more" :false "peer" "bob@example.org" "is_muc_pm" :false) nil)
          (with-current-buffer dm-1 (should (string-match-p "arrived during pending" (buffer-string))))
          (with-current-buffer dm-2 (should (string-match-p "arrived during pending" (buffer-string))))
          ;; R10-03: reopening bob/desktop reuses the exact same buffer
          (should (eq (romacs-jabber-chat-open "me@example.org" "bob@example.org/desktop" "chat") dm-1))
          ;; R10-01: mam.progress reloads BOTH resources, and reloads phone even after desktop closes
          (setq reloads nil)
          (romacs-jabber-chat-handle-event
           "mam.progress" (romacs-jabber-rpc-object "account" "me@example.org" "peer" "bob@example.org" "done" t))
          (should (member "bob@example.org/desktop" reloads))
          (should (member "bob@example.org/phone" reloads))
          (kill-buffer dm-1)
          (setq dm-1 nil reloads nil)
          (romacs-jabber-chat-handle-event
           "mam.progress" (romacs-jabber-rpc-object "account" "me@example.org" "peer" "bob@example.org" "done" t))
          (should (member "bob@example.org/phone" reloads)))
      (dolist (b (list dm-1 dm-2))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest romacs-jabber-pending-pm-discards-bare-msg-and-worker-queues-second-edit ()
  "Single pending PM discards bare room messages; second edit during worker styling is preserved."
  (let ((pm-buf nil) (dm-buf nil) (pm-cb nil) (dm-cb nil) (worker-cb nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                   (lambda (method params &optional cb)
                     (when (equal method "messages.list")
                       (pcase (gethash "peer" params)
                         ("room@conf.example.org/alice" (setq pm-cb cb))
                         ("carol@example.org/phone" (setq dm-cb cb))))))
                  ((symbol-function 'pop-to-buffer-same-window) #'ignore))
          ;; R11-02: single unresolved room/alice queues bare message and discards on PM resolution
          (setq pm-buf (romacs-jabber-chat-open "me@example.org" "room@conf.example.org/alice" "chat"))
          (romacs-jabber-chat-handle-message
           (romacs-jabber-rpc-object "id" 801 "account" "me@example.org" "peer" "room@conf.example.org"
                                     "type" "chat" "direction" "in" "sender_nick" "stranger"
                                     "body" "bare stray msg" "timestamp" 1700040000))
          (funcall pm-cb (romacs-jabber-rpc-object
                          "messages" nil "has_more" :false
                          "peer" "room@conf.example.org/alice" "is_muc_pm" t) nil)
          (with-current-buffer pm-buf
            (should-not (string-match-p "bare stray msg" (buffer-string))))
          ;; R11-01: first edit before resolution + second edit during worker styling -> final text is edit #2
          (setq dm-buf (romacs-jabber-chat-open "me@example.org" "carol@example.org/phone" "chat"))
          (let ((orig (romacs-jabber-rpc-object "id" 802 "account" "me@example.org" "peer" "carol@example.org"
                                                "type" "chat" "direction" "in" "sender_nick" "carol"
                                                "body" "v0" "timestamp" 1700040010))
                (edit1 (romacs-jabber-rpc-object "id" 802 "account" "me@example.org" "peer" "carol@example.org"
                                                 "type" "chat" "direction" "in" "sender_nick" "carol"
                                                 "body" "v1" "edited" t "timestamp" 1700040010))
                (edit2 (romacs-jabber-rpc-object "id" 802 "account" "me@example.org" "peer" "carol@example.org"
                                                 "type" "chat" "direction" "in" "sender_nick" "carol"
                                                 "body" "v2-final" "edited" t "timestamp" 1700040010)))
            (romacs-jabber-chat-handle-update edit1)
            (cl-letf (((symbol-function 'romacs-jabber-worker-style-batch)
                       (lambda (_msgs cb) (setq worker-cb cb))))
              (funcall dm-cb (romacs-jabber-rpc-object
                              "messages" (list orig) "has_more" :false
                              "peer" "carol@example.org" "is_muc_pm" :false) nil))
            ;; R12-01: unrelated live message arrives during worker styling before edit2
            (romacs-jabber-chat-handle-message
             (romacs-jabber-rpc-object "id" 803 "account" "me@example.org" "peer" "carol@example.org"
                                       "type" "chat" "direction" "in" "sender_nick" "carol"
                                       "body" "unrelated live" "timestamp" 1700040020))
            (romacs-jabber-chat-handle-update edit2)
            (funcall worker-cb (make-hash-table :test #'eql))
            (with-current-buffer dm-buf
              (should (string-match-p "v2-final" (buffer-string)))
              (should (string-match-p "unrelated live" (buffer-string)))
              (should-not (string-match-p "v1" (buffer-string))))))
          ;; R12-02 + R13-01 + R13-02: PM confirmation keeps matching PM edits, drops bare-room events,
          ;; and rejects stale bare-peer history snapshots by reloading with is_muc_pm
          (let ((pm2 nil) (room2 nil) (pm2-cbs nil) (pm2-reqs nil))
            (unwind-protect
                (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                           (lambda (method params &optional cb)
                             (when (and (equal method "messages.list")
                                        (equal (gethash "peer" params) "room2@conf.example.org/alice"))
                               (push (gethash "is_muc_pm" params) pm2-reqs)
                               (when cb (push cb pm2-cbs)))))
                          ((symbol-function 'pop-to-buffer-same-window) #'ignore))
                  (setq pm2 (romacs-jabber-chat-open "me@example.org" "room2@conf.example.org/alice" "chat"))
                  (let ((first-cb (car pm2-cbs))
                        (pm-orig (romacs-jabber-rpc-object "id" 805 "account" "me@example.org"
                                                           "peer" "room2@conf.example.org/alice"
                                                           "type" "chat" "direction" "in" "sender_nick" "alice"
                                                           "body" "pm-v0" "timestamp" 1700040031))
                        (pm-edit (romacs-jabber-rpc-object "id" 805 "account" "me@example.org"
                                                           "peer" "room2@conf.example.org/alice"
                                                           "type" "chat" "direction" "in" "sender_nick" "alice"
                                                           "body" "pm-v1-edited" "edited" t "timestamp" 1700040031))
                        (bare-row (romacs-jabber-rpc-object "id" 806 "account" "me@example.org"
                                                            "peer" "room2@conf.example.org"
                                                            "type" "chat" "direction" "in" "sender_nick" "stranger"
                                                            "body" "stale bare history" "timestamp" 1700040025)))
                    (romacs-jabber-chat-handle-message
                     (romacs-jabber-rpc-object "id" 804 "account" "me@example.org" "peer" "room2@conf.example.org"
                                               "type" "chat" "direction" "in" "sender_nick" "x"
                                               "body" "must not leak to pm2" "timestamp" 1700040030))
                    (romacs-jabber-chat-handle-update pm-edit)
                    (setq room2 (romacs-jabber-chat-open "me@example.org" "room2@conf.example.org" "groupchat"))
                    (romacs-jabber-chat-open "me@example.org" "room2@conf.example.org/alice" "chat")
                    ;; Stale bare snapshot from pre-promotion request is ignored
                    (funcall first-cb (romacs-jabber-rpc-object "messages" (list bare-row) "has_more" :false
                                                                "peer" "room2@conf.example.org" "is_muc_pm" :false) nil)
                    (with-current-buffer pm2
                      (should-not (string-match-p "stale bare history" (buffer-string))))
                    ;; Reloaded request passes is_muc_pm=t and applies the surviving PM edit
                    (should (eq (car pm2-reqs) t))
                    (funcall (car pm2-cbs) (romacs-jabber-rpc-object "messages" (list pm-orig) "has_more" :false
                                                                     "peer" "room2@conf.example.org/alice" "is_muc_pm" t) nil)
                    (with-current-buffer pm2
                      (should (string-match-p "pm-v1-edited" (buffer-string)))
                      (should-not (string-match-p "must not leak to pm2" (buffer-string))))))
              (when (buffer-live-p pm2) (kill-buffer pm2))
              (when (buffer-live-p room2) (kill-buffer room2))))
          ;; R14-01 + R15-01: pre-join room/alice already resolved to bare JID; after room opens,
          ;; reopening promotes peer to room/alice, clears rendered bare text immediately even if
          ;; PM history times out, and retries history load on next reopen
          (let ((pm3 nil) (room3 nil) (sent-peer nil) (sent-pm nil) (pm3-reloads 0) (fail-once t))
            (unwind-protect
                (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                           (lambda (method params &optional cb)
                             (pcase method
                               ("messages.list"
                                (when (equal (gethash "peer" params) "room3@conf.example.org/alice")
                                  (cl-incf pm3-reloads)
                                  (when cb
                                    (if (eq (gethash "is_muc_pm" params) t)
                                        (if fail-once
                                            (progn
                                              (setq fail-once nil)
                                              (funcall cb nil (romacs-jabber-rpc--error "timeout" "timed out")))
                                          (funcall cb (romacs-jabber-rpc-object
                                                       "messages" nil "has_more" :false
                                                       "peer" "room3@conf.example.org/alice" "is_muc_pm" t) nil))
                                      (funcall cb (romacs-jabber-rpc-object
                                                   "messages" (list (romacs-jabber-rpc-object
                                                                     "id" 810 "account" "me@example.org"
                                                                     "peer" "room3@conf.example.org"
                                                                     "type" "chat" "direction" "in"
                                                                     "sender_nick" "x" "body" "old bare row"
                                                                     "timestamp" 1700040040))
                                                   "has_more" :false
                                                   "peer" "room3@conf.example.org" "is_muc_pm" :false) nil)))))
                               ("messages.send"
                                (setq sent-peer (gethash "peer" params)
                                      sent-pm (gethash "is_muc_pm" params))))))
                          ((symbol-function 'pop-to-buffer-same-window) #'ignore))
                  (setq pm3 (romacs-jabber-chat-open "me@example.org" "room3@conf.example.org/alice" "chat"))
                  (should (equal (buffer-local-value 'romacs-jabber-chat--peer pm3) "room3@conf.example.org"))
                  (setq room3 (romacs-jabber-chat-open "me@example.org" "room3@conf.example.org" "groupchat"))
                  ;; First PM reopen times out: stale bare text is STILL cleared immediately
                  (romacs-jabber-chat-open "me@example.org" "room3@conf.example.org/alice" "chat")
                  (should (= pm3-reloads 2))
                  (with-current-buffer pm3
                    (should-not (string-match-p "old bare row" (buffer-string))))
                  ;; Second PM reopen retries the failed load
                  (romacs-jabber-chat-open "me@example.org" "room3@conf.example.org/alice" "chat")
                  (should (= pm3-reloads 3))
                  (should (equal (buffer-local-value 'romacs-jabber-chat--peer pm3) "room3@conf.example.org/alice"))
                  (romacs-jabber-chat-send pm3 "private hi" '(:mode send))
                  (should (equal sent-peer "room3@conf.example.org/alice"))
                  (should (eq sent-pm t)))
              (when (buffer-live-p pm3) (kill-buffer pm3))
              (when (buffer-live-p room3) (kill-buffer room3))))
          ;; R16-01 + R16-02: failed history load clears stale queued edits so retry snapshot wins,
          ;; and reopening a groupchat retries a failed initial history load
          (let ((gc nil) (gc-cb nil) (gc-reqs 0) (dm4 nil) (dm4-cb nil) (dm4-reqs 0))
            (unwind-protect
                (cl-letf (((symbol-function 'romacs-jabber-rpc-request)
                           (lambda (method params &optional cb)
                             (when (equal method "messages.list")
                               (pcase (gethash "peer" params)
                                 ("retry-room@conf.example.org"
                                  (cl-incf gc-reqs) (setq gc-cb cb))
                                 ("dave@example.org"
                                  (cl-incf dm4-reqs) (setq dm4-cb cb))))))
                          ((symbol-function 'pop-to-buffer-same-window) #'ignore))
                  (setq gc (romacs-jabber-chat-open "me@example.org" "retry-room@conf.example.org" "groupchat"))
                  (funcall gc-cb nil (romacs-jabber-rpc--error "timeout" "timed out"))
                  (romacs-jabber-chat-open "me@example.org" "retry-room@conf.example.org" "groupchat")
                  (should (= gc-reqs 2))
                  (setq dm4 (romacs-jabber-chat-open "me@example.org" "dave@example.org" "chat"))
                  ;; First edit queued during attempt #1, then attempt #1 times out
                  (romacs-jabber-chat-handle-update
                   (romacs-jabber-rpc-object "id" 820 "account" "me@example.org" "peer" "dave@example.org"
                                             "type" "chat" "direction" "in" "sender_nick" "dave"
                                             "body" "stale-edit-1" "edited" t "timestamp" 1700040050))
                  (funcall dm4-cb nil (romacs-jabber-rpc--error "timeout" "timed out"))
                  ;; Reopen retries and returns fresh snapshot with edit-2; stale edit-1 must not overwrite it
                  (romacs-jabber-chat-open "me@example.org" "dave@example.org" "chat")
                  (should (= dm4-reqs 2))
                  (funcall dm4-cb (romacs-jabber-rpc-object
                                   "messages" (list (romacs-jabber-rpc-object
                                                     "id" 820 "account" "me@example.org" "peer" "dave@example.org"
                                                     "type" "chat" "direction" "in" "sender_nick" "dave"
                                                     "body" "fresh-edit-2" "edited" t "timestamp" 1700040050))
                                   "has_more" :false "peer" "dave@example.org" "is_muc_pm" :false) nil)
                  (with-current-buffer dm4
                    (should (string-match-p "fresh-edit-2" (buffer-string)))
                    (should-not (string-match-p "stale-edit-1" (buffer-string)))))
              (when (buffer-live-p gc) (kill-buffer gc))
              (when (buffer-live-p dm4) (kill-buffer dm4))))
      (dolist (b (list pm-buf dm-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

(provide 'romacs-jabber-tests)
;;; romacs-jabber-tests.el ends here
