;;; romacs-jabber-look.el --- Faces, presence glyphs, and XEP-0393 styling  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Theme-derived Oklch semantic faces (zero raw hex, collision-safe across dark,
;; light, low-contrast, and matte-black themes), strict single-cell presence
;; glyphs, deterministic sender palette, compact timestamps, and pure XEP-0393
;; message styling with hidden delimiters and syntax-highlighted code slabs.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-faces nil t)
(require 'romacs-icons nil t)
(require 'romacs-layer nil t)
(require 'romacs-theme nil t)

(declare-function romacs-color-hex "romacs-theme" (color))
(declare-function romacs-color-mix "romacs-theme" (c1 c2 alpha))
(declare-function romacs-color-contrast "romacs-theme" (c1 c2))
(declare-function romacs-color-oklab "crates/romacs-vm/src/prims/colour.rs" (color))
(declare-function romacs-color-from-oklab "crates/romacs-vm/src/prims/colour.rs" (lab))
(declare-function romacs-color--oklch "crates/romacs-vm/src/prims/colour.rs" (l chroma hue))

(defgroup romacs-jabber-faces nil
  "Semantic faces for `romacs-jabber'."
  :group 'romacs-jabber)

;;; Shared neutral & pill faces

(defface romacs-jabber-muted '((t :inherit shadow))
  "Quiet secondary metadata in Jabber views."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-timestamp '((t :inherit shadow))
  "Compact message timestamps."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-date-sep '((t :inherit (shadow bold)))
  "Date separator headings between days in chat transcripts."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-date-rule '((t :inherit romacs-list-rule))
  "Subtle horizontal rule beside day separators."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-pill
  '((t :inherit romacs-layer-glass :box (:line-width (-1 . -1) :style flat-button)))
  "Base pill surface distinct from `hl-line' on every theme."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-state '((t :inherit (bold romacs-icons-blue)))
  "UI state indicator (editing mode, active roster filter)."
  :group 'romacs-jabber-faces)

;;; Presence faces

(defface romacs-jabber-presence-online '((t :inherit (romacs-icons-green success)))
  "Indicator for online / chatty contacts."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-presence-away '((t :inherit font-lock-constant-face))
  "Indicator for away / extended away contacts (amber, never error red)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-presence-dnd '((t :inherit error))
  "Indicator for busy / do-not-disturb contacts."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-presence-offline '((t :inherit shadow))
  "Indicator for offline contacts."
  :group 'romacs-jabber-faces)

;;; Badges & headers

(defface romacs-jabber-unread-badge
  '((t :inherit romacs-icons-blue :weight bold))
  "Clean bold tabular unread count badge on roster rows."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-mention-badge
  '((t :inherit font-lock-keyword-face :weight bold))
  "Clean bold magenta mention count badge on MUC rows."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-header-title '((t :inherit bold))
  "Primary room or peer title in chat header lines (immune to inactive-header double dimming)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-header-unread
  '((t :inherit romacs-icons-blue :weight bold))
  "Bold unread counter in the roster header and status bar."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-section '((t :inherit bold))
  "Section heading label in the roster dashboard."
  :group 'romacs-jabber-faces)

;;; Author palette (self cyan-teal kept well apart from other speakers & red)

(defface romacs-jabber-self-author '((t :inherit (bold romacs-icons-cyan)))
  "Face for the user's own sender label in chat transcripts."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-0 '((t :inherit (bold romacs-icons-blue)))
  "Sender palette face 0."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-1 '((t :inherit (bold romacs-icons-green)))
  "Sender palette face 1."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-2 '((t :inherit (bold font-lock-type-face)))
  "Sender palette face 2."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-3 '((t :inherit (bold font-lock-constant-face)))
  "Sender palette face 3."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-4 '((t :inherit (bold font-lock-string-face)))
  "Sender palette face 4."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-5 '((t :inherit (bold font-lock-builtin-face)))
  "Sender palette face 5."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-6 '((t :inherit (bold font-lock-keyword-face)))
  "Sender palette face 6."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-author-7 '((t :inherit (bold font-lock-function-name-face)))
  "Sender palette face 7."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-composer-header '((t :inherit (shadow italic) :weight normal))
  "Reply preview text inside the lifted floating composer surface."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-composer-header-hint '((t :inherit shadow :weight normal :slant normal))
  "Right-aligned key hints inside the floating composer header."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-composer-header-reply '((t :inherit (bold romacs-icons-blue)))
  "Reply-mode label inside the lifted floating composer surface."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-composer-header-edit '((t :inherit (bold font-lock-constant-face)))
  "Edit-mode banner inside the lifted floating composer surface."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-thread-tag '((t :inherit (shadow romacs-jabber-pill)))
  "Quiet pill badge for XEP-0201 thread metadata tags."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-target-highlight '((t :inherit highlight :extend t))
  "Subtle cool highlight on the transcript message targeted by reply."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-target-highlight-edit '((t :inherit highlight :extend t))
  "Subtle warm highlight on the transcript message targeted by edit."
  :group 'romacs-jabber-faces)

;;; Message metadata faces

(defface romacs-jabber-reply-quote '((t :inherit (shadow italic)))
  "Quoted reply preview line above a replying message."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-reaction
  '((t :inherit (shadow romacs-jabber-pill)))
  "Quiet glass reaction chip attached to a message."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-receipt-delivered '((t :inherit shadow))
  "Single checkmark for delivered messages (XEP-0184)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-receipt-read '((t :inherit (romacs-icons-green success)))
  "Double checkmark for displayed/read messages (XEP-0333)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-retracted '((t :inherit (shadow italic)))
  "Placeholder face for retracted or moderated messages."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-attachment '((t :inherit romacs-icons-cyan :underline t))
  "Clickable URL / OOB attachment face."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-typing '((t :inherit (italic romacs-jabber-state)))
  "Composing / typing indicator in chat header lines."
  :group 'romacs-jabber-faces)

;;; XEP-0393 styling & collision-free code slab faces

(defface romacs-jabber-style-bold '((t :inherit bold))
  "XEP-0393 *bold* span."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-style-italic '((t :inherit italic))
  "XEP-0393 _italic_ span."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-style-strike '((t :strike-through t))
  "XEP-0393 ~strikethrough~ span."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-style-code '((t :inherit (default romacs-jabber-pill)))
  "XEP-0393 inline `preformatted` span."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-style-quote '((t :inherit shadow))
  "XEP-0393 > block quote line (depth 1)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-style-quote-deep '((t :inherit (shadow italic)))
  "Nested XEP-0393 >> / >>> block quote line (depth 2+)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-style-block '((t :inherit (org-block romacs-layer-glass)))
  "Neutral slab surface for XEP-0393 ```code blocks```."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-style-code-lang '((t :inherit (shadow italic romacs-jabber-style-block)))
  "Subtle language header strip atop a fenced code slab."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-code-keyword '((t :inherit (bold romacs-jabber-author-2)))
  "Error-red-free keyword face for code slabs (muted Oklch chroma)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-code-fn '((t :inherit romacs-jabber-author-0))
  "Error-red-free function-name face for code slabs (muted Oklch chroma)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-code-string '((t :inherit romacs-jabber-author-1))
  "Error-red-free string face for code slabs (muted Oklch chroma)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-code-const '((t :inherit romacs-jabber-author-3))
  "Error-red-free constant/atom face for code slabs (muted Oklch chroma)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-code-type '((t :inherit romacs-jabber-self-author))
  "Error-red-free type/module face for code slabs (muted Oklch chroma)."
  :group 'romacs-jabber-faces)

(defface romacs-jabber-code-comment '((t :inherit shadow))
  "Comment face for fallback code highlighting."
  :group 'romacs-jabber-faces)

(defconst romacs-jabber-look--author-palette
  [romacs-jabber-author-0 romacs-jabber-author-1 romacs-jabber-author-2
   romacs-jabber-author-3 romacs-jabber-author-4 romacs-jabber-author-5]
  "Theme-derived 6-slot sender colour faces.")

(defconst romacs-jabber-look--role-hues
  '((error . 25) (away . 68) (online . 145) (self . 190)
    (focus . 215) (link . 235) (unread . 258) (mention . 338))
  "Canonical Oklch hues in degrees for every semantic UI role.")

;; 6 hues around the Oklch wheel, each >= 21° from every UI role and >= 68° from self (190°).
(defconst romacs-jabber-look--author-hues '(47 94 122 282 314 2)
  "Oklch hues in degrees for 6 sender faces, cleanly separated from all UI roles.")

;; Syntax faces live at muted chroma (0.105) and distinct hues >= 55° from error red (25°)
;; and >= 30° from self (190°).
(defconst romacs-jabber-look--code-hues
  '((keyword . 288) (fn . 248) (string . 133) (const . 80) (type . 160))
  "Oklch hues in degrees for code slab syntax roles, kept clear of error red and exact UI/author hues.")

(defconst romacs-jabber-look--lang-modes
  '(("elisp" . emacs-lisp-mode) ("el" . emacs-lisp-mode) ("emacs-lisp" . emacs-lisp-mode)
    ("elixir" . elixir-ts-mode) ("ex" . elixir-ts-mode)
    ("rust" . rust-ts-mode) ("rs" . rust-ts-mode)
    ("python" . python-mode) ("py" . python-mode)
    ("sh" . sh-mode) ("bash" . sh-mode) ("shell" . sh-mode)
    ("c" . c-mode) ("cpp" . c++-mode) ("c++" . c++-mode)
    ("js" . js-mode) ("javascript" . js-mode) ("json" . js-json-mode)
    ("css" . css-mode) ("sql" . sql-mode) ("ruby" . ruby-mode) ("rb" . ruby-mode)
    ("go" . go-ts-mode) ("java" . java-mode) ("makefile" . makefile-mode))
  "Curated allowlist mapping code-fence language tokens to safe programming major modes.")

;;; Theme-adaptive Oklch face derivation (zero raw hex)

(defun romacs-jabber-look--face-bg-hex (face fallback)
  "Return resolved hex background of FACE, or FALLBACK when unspecified."
  (let ((raw (and (facep face) (face-background face nil t))))
    (or (and raw (not (eq raw 'unspecified)) (fboundp 'romacs-color-hex)
             (romacs-color-hex raw))
        fallback)))

(defun romacs-jabber-look--hue-color (degrees &optional min-contrast chroma bg-hex)
  "Derive a theme-adaptive Oklch colour at DEGREES readable on BG-HEX (or `default')."
  (when (and (fboundp 'romacs-color-hex)
             (fboundp 'romacs-color-oklab)
             (fboundp 'romacs-color-from-oklab)
             (fboundp 'romacs-color--oklch)
             (fboundp 'romacs-color-contrast))
    (let ((fg (romacs-color-hex (face-foreground 'default nil t)))
          (bg (or bg-hex (romacs-color-hex (face-background 'default nil t))))
          (target (or min-contrast 5.2))
          (c (or chroma 0.13)))
      (when (and fg bg)
        (let* ((fl (car (romacs-color-oklab fg)))
               (bl (car (romacs-color-oklab bg)))
               (step (if (> fl bl) 0.01 -0.01))
               (hue (* degrees (/ float-pi 180.0)))
               (lightness (+ bl (* 0.35 (- fl bl))))
               (colour nil))
          (while (progn
                   (setq colour (romacs-color-from-oklab (romacs-color--oklch lightness c hue)))
                   (and (< (romacs-color-contrast colour bg) target) (< 0.02 lightness 0.98)))
            (setq lightness (+ lightness step)))
          colour)))))

(defun romacs-jabber-look--hue-on-surfaces (degrees target chroma surfaces)
  "Derive Oklch colour at DEGREES meeting TARGET contrast against every bg in SURFACES."
  (when (and (fboundp 'romacs-color-hex)
             (fboundp 'romacs-color-oklab)
             (fboundp 'romacs-color-from-oklab)
             (fboundp 'romacs-color--oklch)
             (fboundp 'romacs-color-contrast))
    (let* ((fg (romacs-color-hex (face-foreground 'default nil t)))
           (bgs (delq nil surfaces))
           (base (car bgs)))
      (when (and fg base)
        (let* ((fl (car (romacs-color-oklab fg)))
               (bl (car (romacs-color-oklab base)))
               (step (if (> fl bl) 0.01 -0.01))
               (hue (* degrees (/ float-pi 180.0)))
               (lightness (+ bl (* 0.35 (- fl bl))))
               (colour nil))
          (while (progn
                   (setq colour (romacs-color-from-oklab (romacs-color--oklch lightness chroma hue)))
                   (and (cl-some (lambda (b) (< (romacs-color-contrast colour b) target)) bgs)
                        (< 0.02 lightness 0.98)))
            (setq lightness (+ lightness step)))
          colour)))))

(defun romacs-jabber-look--slab-bg (fg bg)
  "Derive a visible lifted code slab background on dark themes and tinted on light."
  (when (and fg bg (fboundp 'romacs-color-oklab) (fboundp 'romacs-color-from-oklab))
    (let* ((fl (car (romacs-color-oklab fg)))
           (blab (romacs-color-oklab bg))
           (bl (car blab))
           (dark-p (> fl bl))
           (next-l (if dark-p
                       (min 0.48 (max 0.22 (+ bl 0.055)))
                     (max 0.85 (- bl 0.038)))))
      (romacs-color-from-oklab (list next-l (cadr blab) (caddr blab))))))

(defun romacs-jabber-look--target-bg (fg bg tint-hex degrees)
  "Derive a subtle target highlight tinted by TINT-HEX (dark) or DEGREES (light)."
  (when (and fg bg tint-hex (fboundp 'romacs-color-oklab) (fboundp 'romacs-color-mix))
    (let* ((bl (car (romacs-color-oklab bg)))
           (dark-p (> (car (romacs-color-oklab fg)) bl)))
      (if dark-p
          (romacs-color-mix bg tint-hex 0.16)
        (romacs-color-from-oklab
         (romacs-color--oklch (max 0.89 (- bl 0.04)) 0.03 (* degrees (/ float-pi 180.0))))))))

(defun romacs-jabber-look--tint-bg (fg-hex alpha)
  "Blend FG-HEX into `default' background by ALPHA for distinct pill surfaces."
  (when (and fg-hex (fboundp 'romacs-color-hex) (fboundp 'romacs-color-mix))
    (when-let* ((bg (romacs-color-hex (face-background 'default nil t))))
      (romacs-color-mix bg fg-hex alpha))))

(defun romacs-jabber-look--compute-palette (fg bg)
  "Compute theme-derived Oklch hex palette plist from FG and BG."
  (let* ((dark-p (> (car (romacs-color-oklab fg)) (car (romacs-color-oklab bg))))
         (sel-bg (romacs-jabber-look--face-bg-hex 'romacs-list-selected
                                                  (romacs-jabber-look--face-bg-hex 'hl-line bg)))
         (hdr-bg (romacs-jabber-look--face-bg-hex 'header-line bg))
         (ml-bg (romacs-jabber-look--face-bg-hex 'mode-line bg))
         (input-bg (romacs-jabber-look--face-bg-hex 'romacs-input-surface
                                                    (romacs-jabber-look--face-bg-hex 'romacs-layer-glass bg)))
         (slab-bg (or (romacs-jabber-look--slab-bg fg bg) bg))
         (focus (romacs-jabber-look--hue-color (alist-get 'focus romacs-jabber-look--role-hues) (if dark-p 5.4 8.5)))
         (amber (romacs-jabber-look--hue-color (alist-get 'away romacs-jabber-look--role-hues) (if dark-p 5.4 8.5)))
         (target-bg (or (romacs-jabber-look--target-bg fg bg focus 215) bg))
         (target-edit-bg (or (romacs-jabber-look--target-bg fg bg amber 68) bg))
         (pill-bg (or (romacs-jabber-look--tint-bg fg (if dark-p 0.22 0.10)) bg))
         (reaction-bg (or (romacs-jabber-look--tint-bg fg (if dark-p 0.25 0.10)) bg))
         (chip-border (romacs-jabber-look--hue-on-surfaces 230 2.3 0.02 (list bg target-bg target-edit-bg pill-bg)))
         (code-target (if dark-p 5.8 11.4))
         (role (lambda (k) (alist-get k romacs-jabber-look--role-hues)))
         (code (lambda (k) (romacs-jabber-look--hue-color (alist-get k romacs-jabber-look--code-hues) code-target 0.105 slab-bg))))
    (list :dark-p dark-p :fg fg :bg bg :slab-bg slab-bg :target-bg target-bg :target-edit-bg target-edit-bg
          :pill-bg pill-bg :reaction-bg reaction-bg :chip-border chip-border :focus focus :amber amber
          :green (romacs-jabber-look--hue-on-surfaces (funcall role 'online) (if dark-p 6.0 11.4) 0.135 (list bg hdr-bg target-bg target-edit-bg))
          :link (romacs-jabber-look--hue-on-surfaces (funcall role 'link) (if dark-p 5.6 9.5) 0.13 (list bg target-bg target-edit-bg))
          :blue (romacs-jabber-look--hue-on-surfaces (funcall role 'unread) (if dark-p 5.6 8.5) 0.135 (list bg sel-bg))
          :blue-bar (romacs-jabber-look--hue-on-surfaces (funcall role 'unread) (if dark-p 5.6 7.5) 0.135 (list hdr-bg ml-bg))
          :teal (romacs-jabber-look--hue-on-surfaces (funcall role 'self) (if dark-p 6.4 11.4) 0.13 (list bg target-bg target-edit-bg))
          :magenta (romacs-jabber-look--hue-on-surfaces (funcall role 'mention) (if dark-p 5.6 8.5) 0.135 (list bg sel-bg))
          :muted (romacs-jabber-look--hue-on-surfaces 230 (if dark-p 5.6 11.0) 0.012 (list bg sel-bg hdr-bg slab-bg target-bg target-edit-bg))
          :thread-fg (romacs-jabber-look--hue-on-surfaces 230 (if dark-p 6.4 13.0) 0.015 (list pill-bg target-bg target-edit-bg))
          :code-lang-fg (romacs-jabber-look--hue-color 230 (if dark-p 5.5 10.2) 0.014 slab-bg)
          :comp-hdr (romacs-jabber-look--hue-on-surfaces 230 6.5 0.015 (list input-bg bg))
          :comp-reply (romacs-jabber-look--hue-color (funcall role 'focus) 5.6 0.13 input-bg)
          :comp-edit (romacs-jabber-look--hue-color (funcall role 'away) 5.6 0.13 input-bg)
          :code-kw (funcall code 'keyword) :code-fn (funcall code 'fn) :code-str (funcall code 'string)
          :code-const (funcall code 'const) :code-type (funcall code 'type)
          :quote-fg (romacs-jabber-look--hue-on-surfaces 145 (if dark-p 6.0 11.4) 0.08 (list bg target-bg target-edit-bg))
          :quote-deep-fg (romacs-jabber-look--hue-on-surfaces 215 (if dark-p 5.6 11.0) 0.05 (list bg target-bg target-edit-bg)))))

(defun romacs-jabber-look--face-specs (p)
  "Build face spec alist from computed Oklch palette P."
  (pcase-let (((map :fg :slab-bg :target-bg :target-edit-bg :pill-bg :reaction-bg :chip-border :focus
                    :green :amber :link :blue :blue-bar :teal :magenta :muted :thread-fg :code-lang-fg
                    :comp-hdr :comp-reply :comp-edit :code-kw :code-fn :code-str :code-const :code-type
                    :quote-fg :quote-deep-fg)
               p))
    `((romacs-jabber-header-title :foreground ,fg :weight bold)
      (romacs-jabber-muted :foreground ,muted)
      (romacs-jabber-timestamp :foreground ,muted)
      (romacs-jabber-date-sep :foreground ,muted :weight bold)
      (romacs-jabber-reply-quote :foreground ,muted :slant italic)
      (romacs-jabber-retracted :foreground ,muted :slant italic)
      (romacs-jabber-presence-offline :foreground ,muted)
      (romacs-jabber-receipt-delivered :foreground ,muted)
      (romacs-jabber-composer-header :foreground ,comp-hdr :weight normal :slant italic)
      (romacs-jabber-composer-header-hint :foreground ,comp-hdr :weight normal :slant normal)
      (romacs-jabber-composer-header-reply :foreground ,comp-reply :weight bold)
      (romacs-jabber-composer-header-edit :foreground ,comp-edit :weight bold)
      (romacs-jabber-thread-tag :foreground ,thread-fg :background ,pill-bg :box (:line-width (-1 . -1) :color ,chip-border))
      (romacs-jabber-target-highlight :background ,target-bg :extend t)
      (romacs-jabber-target-highlight-edit :background ,target-edit-bg :extend t)
      (romacs-jabber-style-block :background ,slab-bg :extend t)
      (romacs-jabber-style-code-lang :foreground ,code-lang-fg :background ,slab-bg :slant italic :extend t)
      (romacs-jabber-style-quote :foreground ,quote-fg)
      (romacs-jabber-style-quote-deep :foreground ,quote-deep-fg :slant italic)
      (romacs-jabber-presence-online :foreground ,green)
      (romacs-jabber-receipt-read :foreground ,green)
      (romacs-jabber-presence-away :foreground ,amber)
      (romacs-jabber-state :foreground ,focus :weight bold)
      (romacs-jabber-typing :foreground ,focus :slant italic)
      (romacs-jabber-mention-badge :foreground ,magenta :weight bold)
      (romacs-jabber-unread-badge :foreground ,blue :weight bold)
      (romacs-jabber-reaction :foreground ,fg :background ,reaction-bg)
      (romacs-jabber-header-unread :foreground ,blue-bar :weight bold)
      (romacs-jabber-self-author :foreground ,teal :weight bold)
      (romacs-jabber-attachment :foreground ,link :underline t)
      (romacs-jabber-style-code :foreground ,fg :background ,pill-bg :box (:line-width (-1 . -1) :color ,chip-border))
      (romacs-jabber-code-keyword :foreground ,code-kw :weight bold)
      (romacs-jabber-code-fn :foreground ,code-fn)
      (romacs-jabber-code-string :foreground ,code-str)
      (romacs-jabber-code-const :foreground ,code-const)
      (romacs-jabber-code-type :foreground ,code-type))))

(defun romacs-jabber-look-derive-faces (&rest _args)
  "Derive contrast-floored, collision-free Jabber faces from the active theme."
  (when-let* ((fg (and (fboundp 'romacs-color-hex) (romacs-color-hex (face-foreground 'default nil t))))
              (bg (and (fboundp 'romacs-color-hex) (romacs-color-hex (face-background 'default nil t))))
              (p (romacs-jabber-look--compute-palette fg bg)))
    (dolist (spec (romacs-jabber-look--face-specs p))
      (face-spec-set (car spec) `((t ,@(cdr spec))) 'face-defface-spec))
    (let ((bgs (list bg (plist-get p :target-bg) (plist-get p :target-edit-bg)))
          (target (if (plist-get p :dark-p) 6.4 11.4)))
      (cl-loop for face across romacs-jabber-look--author-palette
               for deg in romacs-jabber-look--author-hues
               do (when-let* ((col (romacs-jabber-look--hue-on-surfaces deg target 0.13 bgs)))
                    (face-spec-set face `((t :foreground ,col :weight bold)) 'face-defface-spec))))))

;;; Pure formatting helpers (strict 1-column glyphs for pixel-exact alignment)

(defun romacs-jabber-look--djb2 (str)
  "Deterministic 30-bit FNV-1a + avalanche hash for STR with clean palette spread."
  (let ((h 216613626))
    (dotimes (i (length str))
      (setq h (logand (* (logxor h (aref str i)) 16777619) #x3fffffff)))
    (setq h (logxor h (ash h -13)))
    (logand (* h 2654435761) #x3fffffff)))

(defun romacs-jabber-look-author-face (name &optional self-p)
  "Return a deterministic semantic face for sender NAME (or self when SELF-P)."
  (if self-p
      'romacs-jabber-self-author
    (let ((hash (romacs-jabber-look--djb2 (downcase (or name "")))))
      (aref romacs-jabber-look--author-palette
            (mod hash (length romacs-jabber-look--author-palette))))))

(defun romacs-jabber-look-presence-dot (show)
  "Return a strict 1-cell propertized presence glyph for SHOW."
  (pcase show
    ((or "online" "chat") (propertize "•" 'face 'romacs-jabber-presence-online))
    ((or "away" "xa") (propertize "•" 'face 'romacs-jabber-presence-away))
    ("dnd" (propertize "×" 'face 'romacs-jabber-presence-dnd))
    (_ (propertize "·" 'face 'romacs-jabber-presence-offline))))

(defun romacs-jabber-look-room-glyph (joined-p)
  "Return a propertized MUC room glyph for JOINED-P."
  (propertize "#" 'face (if joined-p 'romacs-jabber-presence-online 'romacs-jabber-muted)))

(defun romacs-jabber-look-time (unix-seconds)
  "Format UNIX-SECONDS as HH:MM."
  (if (numberp unix-seconds)
      (format-time-string "%H:%M" (seconds-to-time unix-seconds))
    ""))

(defun romacs-jabber-look-date-day (unix-seconds)
  "Format UNIX-SECONDS as a day heading string."
  (if (numberp unix-seconds)
      (let* ((now (current-time))
             (today (format-time-string "%Y-%m-%d" now))
             (yday (format-time-string "%Y-%m-%d" (time-subtract now (seconds-to-time 86400))))
             (day (format-time-string "%Y-%m-%d" (seconds-to-time unix-seconds))))
        (cond
         ((equal day today) "Today")
         ((equal day yday) "Yesterday")
         (t (format-time-string "%a, %b %d, %Y" (seconds-to-time unix-seconds)))))
    ""))

(defun romacs-jabber-look-compact-date (unix-seconds)
  "Format UNIX-SECONDS compactly for search rows."
  (if (not (numberp unix-seconds))
      ""
    (let* ((now-s (float-time))
           (age (- now-s unix-seconds)))
      (cond
       ((< age 86400) (format-time-string "%H:%M" (seconds-to-time unix-seconds)))
       ((< age (* 7 86400)) (format-time-string "%a" (seconds-to-time unix-seconds)))
       (t (format-time-string "%b %d" (seconds-to-time unix-seconds)))))))

(defun romacs-jabber-look-receipt (msg)
  "Return a propertized delivery/read indicator string for outgoing MSG, or \"\"."
  (if (not (equal (gethash "direction" msg) "out"))
      ""
    (cond
     ((gethash "displayed_at" msg)
      (propertize " ✓✓" 'face 'romacs-jabber-receipt-read 'help-echo "Read"))
     ((gethash "delivered_at" msg)
      (propertize " ✓" 'face 'romacs-jabber-receipt-delivered 'help-echo "Delivered"))
     (t ""))))

;;; Pure XEP-0393 Message Styling (hidden delimiters + collision-free code slabs)

(defconst romacs-jabber-look--span-specs
  '(("\\(^\\|[[:space:](\\[{]\\)\\(`[^`\n]+`\\)\\($\\|[].,!?;:)}[:space:]]\\)" . romacs-jabber-style-code)
    ("\\(^\\|[[:space:](\\[{]\\)\\(\\*[^*[:space:]\n]\\(?:[^*\n]*[^*[:space:]\n]\\)?\\*\\)\\($\\|[].,!?;:)}[:space:]]\\)" . romacs-jabber-style-bold)
    ("\\(^\\|[[:space:](\\[{]\\)\\(_[^_[:space:]\n]\\(?:[^_\n]*[^_[:space:]\n]\\)?_\\)\\($\\|[].,!?;:)}[:space:]]\\)" . romacs-jabber-style-italic)
    ("\\(^\\|[[:space:](\\[{]\\)\\(~[^~[:space:]\n]\\(?:[^~\n]*[^~[:space:]\n]\\)?~\\)\\($\\|[].,!?;:)}[:space:]]\\)" . romacs-jabber-style-strike))
  "Inline XEP-0393 span regexps; preformatted code runs first and emphasis forbids edge whitespace.")

(defconst romacs-jabber-look--fallback-rules
  '(("\"\\(?:\\\\.\\|[^\"\\\n]\\)*\"" . romacs-jabber-code-string)
    ("\\(#[^\n]*\\|//[^\n]*\\)" . romacs-jabber-code-comment)
    ("\\_<\\(?:def\\|defp\\|defmodule\\|defstruct\\|fn\\|do\\|end\\|if\\|else\\|case\\|cond\\|with\\|let\\|defun\\|let\\*\\|pub\\|async\\|await\\|return\\|match\\|struct\\|enum\\|impl\\|import\\|alias\\|use\\)\\_>" . romacs-jabber-code-keyword)
    ("\\_<\\([a-z_][a-zA-Z0-9_?!]*\\)[[:space:]]*(" 1 romacs-jabber-code-fn)
    ("\\_<:[a-zA-Z0-9_?!]+\\_>" . romacs-jabber-code-const)
    ("\\_<[A-Z][a-zA-Z0-9_]*\\_>" . romacs-jabber-code-type)
    ("\\_<[0-9]+\\(?:\\.[0-9]+\\)?\\_>" . romacs-jabber-code-const))
  "Collision-free syntax rules used when a language grammar is absent.")

(defconst romacs-jabber-look--font-lock-map
  '((font-lock-keyword-face . romacs-jabber-code-keyword)
    (font-lock-preprocessor-face . romacs-jabber-code-keyword)
    (font-lock-function-name-face . romacs-jabber-code-fn)
    (font-lock-function-call-face . romacs-jabber-code-fn)
    (font-lock-builtin-face . romacs-jabber-code-fn)
    (font-lock-string-face . romacs-jabber-code-string)
    (font-lock-doc-face . romacs-jabber-code-string)
    (font-lock-constant-face . romacs-jabber-code-const)
    (font-lock-number-face . romacs-jabber-code-const)
    (font-lock-warning-face . romacs-jabber-code-const)
    (font-lock-type-face . romacs-jabber-code-type)
    (font-lock-variable-name-face . romacs-jabber-code-type)
    (font-lock-property-name-face . romacs-jabber-code-type)
    (font-lock-comment-face . romacs-jabber-code-comment)
    (font-lock-comment-delimiter-face . romacs-jabber-code-comment))
  "Map standard `font-lock-*' faces onto collision-free `romacs-jabber-code-*' faces.")

(defun romacs-jabber-look--remap-face-spec (face)
  "Remap any `font-lock-*' face symbols in FACE to collision-free code faces."
  (cond
   ((symbolp face) (or (cdr (assq face romacs-jabber-look--font-lock-map)) face))
   ((listp face) (mapcar #'romacs-jabber-look--remap-face-spec face))
   (t face)))

(defun romacs-jabber-look--normalize-font-lock ()
  "Rewrite font-lock faces in the current buffer onto collision-free code faces."
  (let ((pos (point-min))
        (end (point-max)))
    (while (< pos end)
      (let* ((next (next-single-property-change pos 'face nil end))
             (face (get-text-property pos 'face)))
        (when face
          (put-text-property pos next 'face (romacs-jabber-look--remap-face-spec face)))
        (setq pos next)))))

(defun romacs-jabber-look--ts-mode-ready-p (mode)
  "Return non-nil if MODE is non-treesit or its treesit grammar is installed."
  (let ((name (symbol-name mode)))
    (if (not (string-suffix-p "-ts-mode" name))
        t
      (let ((lang (intern (string-remove-suffix "-ts-mode" name))))
        (and (fboundp 'treesit-language-available-p)
             (treesit-language-available-p lang))))))

(defun romacs-jabber-look--fontify-fallback (code)
  "Apply collision-free syntax faces to CODE."
  (let ((out (copy-sequence code)))
    (dolist (rule romacs-jabber-look--fallback-rules)
      (let* ((rx (car rule))
             (sub (if (consp (cdr rule)) (cadr rule) 0))
             (face (if (consp (cdr rule)) (cddr rule) (cdr rule)))
             (pos 0))
        (while (string-match rx out pos)
          (let ((beg (match-beginning sub))
                (end (match-end sub)))
            (if (and beg end (not (get-text-property beg 'face out)))
                (progn
                  (put-text-property beg end 'face face out)
                  (setq pos (max (1+ pos) (match-end 0))))
              (setq pos (or (and beg (next-single-property-change beg 'face out))
                            (1+ pos))))))))
    (add-face-text-property 0 (length out) 'romacs-jabber-style-block t out)
    out))

(defun romacs-jabber-look--fontify-code (code lang)
  "Return CODE fontified with an allowlisted LANG mode, or collision-free fallback.
Never interns untrusted language strings as function names."
  (let ((mode (and (stringp lang) (not (string-empty-p lang))
                   (cdr (assoc (downcase lang) romacs-jabber-look--lang-modes)))))
    (if (and mode (fboundp mode)
             (provided-mode-derived-p mode 'prog-mode)
             (romacs-jabber-look--ts-mode-ready-p mode)
             (<= (length code) 8000))
        (condition-case nil
            (let ((non-essential t) (inhibit-message t))
              (with-temp-buffer
                (insert code)
                (delay-mode-hooks (funcall mode))
                (font-lock-ensure)
                (romacs-jabber-look--normalize-font-lock)
                (add-face-text-property (point-min) (point-max) 'romacs-jabber-style-block t)
                (buffer-string)))
          (error (romacs-jabber-look--fontify-fallback code)))
      (romacs-jabber-look--fontify-fallback code))))

(defun romacs-jabber-look--emit-code-slab (code-lines code-lang fontify-code)
  "Format CODE-LINES into a clean code slab tagged with `romacs-jabber-code-line'."
  (let* ((block (mapconcat #'identity (nreverse code-lines) "\n"))
         (body (if (string-empty-p block)
                   ""
                 (if fontify-code
                     (romacs-jabber-look--fontify-code block code-lang)
                   (propertize block 'face 'romacs-jabber-style-block))))
         (header (when (and (stringp code-lang) (not (string-empty-p code-lang)))
                   (propertize code-lang
                               'face 'romacs-jabber-style-code-lang
                               'romacs-jabber-code-line t
                               'romacs-jabber-code-lang t)))
         (styled-lines
          (mapcar (lambda (ln)
                    (propertize ln 'romacs-jabber-code-line t))
                  (split-string body "\n"))))
    (delq nil (cons header styled-lines))))

(defun romacs-jabber-look--in-code-span-p (str beg end)
  "Non-nil if any character in STR between BEG and END is inside an inline code span."
  (let ((i beg) (found nil))
    (while (and (< i end) (not found))
      (when (get-text-property i 'romacs-jabber-code-span str)
        (setq found t))
      (setq i (1+ i)))
    found))

(defun romacs-jabber-look--quote-depth (line)
  "Return the nesting depth of leading `>' quote markers in LINE, or 0."
  (if (string-match "^\\([ \t]*>\\(?:[ \t]*>\\)*\\)\\(?:$\\|[ \t]\\)" line)
      (cl-count ?> (match-string 1 line))
    0))

(defun romacs-jabber-look--style-inline (line)
  "Apply XEP-0393 inline spans with hidden delimiters and nested block-quote faces."
  (let ((out (copy-sequence line))
        (qdepth (romacs-jabber-look--quote-depth line)))
    (dolist (spec romacs-jabber-look--span-specs)
      (let ((rx (car spec))
            (face (cdr spec))
            (is-code (eq (cdr spec) 'romacs-jabber-style-code))
            (pos 0))
        (while (string-match rx out pos)
          (let ((beg (match-beginning 2))
                (end (match-end 2)))
            (if (and (not is-code) (romacs-jabber-look--in-code-span-p out beg end))
                (setq pos (1+ beg))
              (if is-code
                  (progn
                    (add-face-text-property beg end face nil out)
                    (put-text-property beg end 'romacs-jabber-code-span t out)
                    (put-text-property beg (1+ beg) 'display '(space :width 0.45) out)
                    (put-text-property (1- end) end 'display '(space :width 0.45) out))
                (add-face-text-property (1+ beg) (1- end) face nil out)
                (put-text-property beg (1+ beg) 'display "" out)
                (put-text-property (1- end) end 'display "" out))
              (setq pos end))))))
    (when (> qdepth 0)
      (add-face-text-property 0 (length out)
                              (if (>= qdepth 2) 'romacs-jabber-style-quote-deep 'romacs-jabber-style-quote)
                              t out))
    out))

(defun romacs-jabber-look-plain-preview (body &optional max-width)
  "Return a single-line plain preview of BODY with XEP-0393 fences/delimiters stripped."
  (let* ((s (or body ""))
         (s (replace-regexp-in-string "^```[^\n]*\n?" "" s))
         (s (replace-regexp-in-string "\n?```[[:space:]]*$" "" s))
         (s (replace-regexp-in-string "^[ \t]*>\\(?:[ \t]*>\\)*[ \t]*" "" s))
         (s (replace-regexp-in-string "[\r\n\t]+" " " s))
         (s (replace-regexp-in-string "\\(^\\|[[:space:](\\[{]\\)[*_~`]\\([^[:space:]\n][^*\n_~`]*\\)[*_~`]\\($\\|[].,!?;:)}[:space:]]\\)" "\\1\\2\\3" s))
         (s (string-trim (replace-regexp-in-string "[[:space:]]+" " " s))))
    (if max-width
        (truncate-string-to-width s max-width nil nil "…")
      s)))

(defun romacs-jabber-look-style-body (body &optional fontify-code)
  "Return BODY propertized with XEP-0393 styling and clean fenced code slabs."
  (let ((lines (split-string (or body "") "\n"))
        (in-code nil)
        (code-lang nil)
        (code-lines nil)
        (result nil))
    (dolist (line lines)
      (cond
       ((and (not in-code) (string-match "^```\\([[:alnum:]_+-]*\\)[[:space:]]*$" line))
        (setq in-code t
              code-lang (match-string 1 line)
              code-lines nil))
       ((and in-code (string-match-p "^```[[:space:]]*$" line))
        (dolist (slab-line (romacs-jabber-look--emit-code-slab code-lines code-lang fontify-code))
          (push slab-line result))
        (setq in-code nil code-lang nil code-lines nil))
       (in-code
        (push line code-lines))
       (t
        (push (romacs-jabber-look--style-inline line) result))))
    (when in-code
      (dolist (slab-line (romacs-jabber-look--emit-code-slab code-lines code-lang fontify-code))
        (push slab-line result)))
    (mapconcat #'identity (nreverse result) "\n")))

(when (boundp 'romacs-chrome-faces-functions)
  (add-hook 'romacs-chrome-faces-functions #'romacs-jabber-look-derive-faces))
(when (boundp 'enable-theme-functions)
  (add-hook 'enable-theme-functions #'romacs-jabber-look-derive-faces))
(romacs-jabber-look-derive-faces)

(provide 'romacs-jabber-look)
;;; romacs-jabber-look.el ends here
