;;; romacs-jabber-xdata.el --- Text-first XEP-0004 Data Form editor  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Native text-first XEP-0004 Data Form editor shared by MUC room configuration,
;; XEP-0050 Ad-Hoc Commands, XEP-0077 In-Band Registration, and XEP-0055 Search.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)

(defvar-local romacs-jabber-xdata--form nil "Original parsed XEP-0004 form hash table.")
(defvar-local romacs-jabber-xdata--values nil "Hash table mapping field var to current list of value strings.")
(defvar-local romacs-jabber-xdata--initial nil "Hash table mapping field var to initial list of value strings.")
(defvar-local romacs-jabber-xdata--on-submit nil "Callback (FIELDS-VECTOR ACTION) invoked on submit.")
(defvar-local romacs-jabber-xdata--on-cancel nil "Optional 0-arg callback invoked on cancel.")
(defvar-local romacs-jabber-xdata--actions nil "Optional list of multi-stage actions (prev/next/complete).")
(defvar-local romacs-jabber-xdata--default-action "complete" "Default action used by C-c C-c.")
(defvar-local romacs-jabber-xdata--notes nil "Optional list of note hash tables shown above the form.")

(defvar-keymap romacs-jabber-xdata-form-mode-map
  :doc "Keymap for `romacs-jabber-xdata-form-mode'."
  :parent special-mode-map
  "n" #'romacs-jabber-xdata-next-field
  "p" #'romacs-jabber-xdata-prev-field
  "TAB" #'romacs-jabber-xdata-next-field
  "<backtab>" #'romacs-jabber-xdata-prev-field
  "RET" #'romacs-jabber-xdata-edit-field
  "e" #'romacs-jabber-xdata-edit-field
  "r" #'romacs-jabber-xdata-reset-field
  "R" #'romacs-jabber-xdata-reset-all
  "C-c C-c" #'romacs-jabber-xdata-submit
  "C-c C-n" #'romacs-jabber-xdata-next-stage
  "C-c C-p" #'romacs-jabber-xdata-prev-stage
  "C-c C-k" #'romacs-jabber-xdata-cancel
  "C-c C-o" #'romacs-jabber-xdata-menu
  "?" #'romacs-jabber-xdata-menu)

(keymap-popup-annotate romacs-jabber-xdata-form-mode-map
  romacs-jabber-xdata-edit-field "Edit field"
  romacs-jabber-xdata-reset-field "Reset field"
  romacs-jabber-xdata-reset-all "Reset all"
  romacs-jabber-xdata-submit "Submit form"
  romacs-jabber-xdata-next-stage "Next stage"
  romacs-jabber-xdata-prev-stage "Previous stage"
  romacs-jabber-xdata-cancel "Cancel")

(defun romacs-jabber-xdata-menu ()
  "Show data form actions popup."
  (interactive nil romacs-jabber-xdata-form-mode)
  (keymap-popup romacs-jabber-xdata-form-mode-map))

(define-derived-mode romacs-jabber-xdata-form-mode special-mode "Jabber-Form"
  "Text-first editor for XEP-0004 XMPP Data Forms."
  (setq-local truncate-lines nil
              word-wrap t
              header-line-format '(:eval (romacs-jabber-xdata--header-line))))

(defun romacs-jabber-xdata--header-line ()
  "Render calm form header with title and live submit/cancel hints."
  (let ((title (or (and (hash-table-p romacs-jabber-xdata--form)
                        (gethash "title" romacs-jabber-xdata--form))
                   "XMPP Form")))
    (concat "  "
            (propertize title 'face 'bold)
            (propertize "  ·  RET edit  C-c C-c submit  C-c C-k cancel" 'face 'romacs-jabber-muted))))

(defun romacs-jabber-xdata--editable-fields ()
  "Return visible editable fields from the current form."
  (cl-remove-if
   (lambda (f) (equal (gethash "type" f) "hidden"))
   (and (hash-table-p romacs-jabber-xdata--form)
        (gethash "fields" romacs-jabber-xdata--form))))

(defun romacs-jabber-xdata--format-value (field vals)
  "Format VALS for display according to FIELD's type."
  (let ((type (gethash "type" field))
        (opts (gethash "options" field)))
    (cond
     ((equal type "boolean")
      (if (member (car vals) '("1" "true"))
          (propertize "[x] yes" 'face 'romacs-jabber-presence-online)
        (propertize "[ ] no" 'face 'romacs-jabber-muted)))
     ((equal type "text-private")
      (if (and vals (not (string-empty-p (car vals))))
          (propertize (make-string (min (length (car vals)) 12) ?•) 'face 'romacs-jabber-muted)
        (propertize "(empty)" 'face 'romacs-jabber-muted)))
     ((member type '("list-single" "list-multi"))
      (if (null vals)
          (propertize "(none)" 'face 'romacs-jabber-muted)
        (mapconcat
         (lambda (v)
           (let ((opt (cl-find-if (lambda (o) (equal (gethash "value" o) v)) opts)))
             (or (and opt (gethash "label" opt)) v)))
         vals ", ")))
     ((null vals)
      (propertize "(empty)" 'face 'romacs-jabber-muted))
     (t (string-join vals "\n    ")))))

(defun romacs-jabber-xdata--redraw ()
  "Render the current form into the buffer preserving field selection."
  (let* ((cur-var (get-text-property (point) 'romacs-jabber-xdata-var))
         (inhibit-read-only t)
         (form romacs-jabber-xdata--form)
         (target-pos nil))
    (erase-buffer)
    (when romacs-jabber-xdata--notes
      (dolist (note romacs-jabber-xdata--notes)
        (let ((ntype (or (gethash "type" note) "info"))
              (ntext (or (gethash "text" note) "")))
          (insert (propertize (format "[%s] " ntype)
                              'face (if (equal ntype "error") 'error 'romacs-jabber-state))
                  ntext "\n")))
      (insert "\n"))
    (dolist (inst (and (hash-table-p form) (gethash "instructions" form)))
      (when (and (stringp inst) (not (string-empty-p inst)))
        (insert (propertize inst 'face 'romacs-jabber-muted) "\n\n")))
    (dolist (field (romacs-jabber-xdata--editable-fields))
      (let* ((var (gethash "var" field))
             (type (gethash "type" field))
             (label (or (gethash "label" field) var ""))
             (req (eq (gethash "required" field) t))
             (desc (gethash "description" field))
             (vals (gethash var romacs-jabber-xdata--values))
             (beg (point)))
        (when (and cur-var (equal var cur-var))
          (setq target-pos beg))
        (if (equal type "fixed")
            (insert (propertize (string-join (or vals (list label)) "\n") 'face 'romacs-jabber-section) "\n\n")
          (insert (propertize label 'face 'bold)
                  (if req (propertize " *" 'face 'error) "")
                  (propertize (format " (%s)" type) 'face 'romacs-jabber-muted)
                  "\n  "
                  (romacs-jabber-xdata--format-value field vals)
                  "\n")
          (when (and (stringp desc) (not (string-empty-p desc)))
            (insert "  " (propertize desc 'face 'romacs-jabber-muted) "\n"))
          (insert "\n")
          (put-text-property beg (point) 'romacs-jabber-xdata-var var)
          (put-text-property beg (point) 'romacs-jabber-xdata-field field))))
    (when romacs-jabber-xdata--actions
      (insert (propertize (format "Actions: %s\n" (string-join romacs-jabber-xdata--actions ", "))
                          'face 'romacs-jabber-muted)))
    (goto-char (or target-pos
                   (text-property-not-all (point-min) (point-max) 'romacs-jabber-xdata-var nil)
                   (point-min)))))

(defun romacs-jabber-xdata-open (buffer-name form on-submit &optional on-cancel actions notes default-action)
  "Open a native XEP-0004 form editor in BUFFER-NAME for FORM.
ON-SUBMIT is called with (FIELDS-VECTOR ACTION).  Optional ON-CANCEL, ACTIONS,
NOTES, and DEFAULT-ACTION support multi-stage Ad-Hoc Commands."
  (let ((buf (get-buffer-create buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-xdata-form-mode)
        (romacs-jabber-xdata-form-mode))
      (let ((vals (make-hash-table :test #'equal))
            (init (make-hash-table :test #'equal)))
        (dolist (f (and (hash-table-p form) (gethash "fields" form)))
          (let ((var (gethash "var" f))
                (v (copy-sequence (or (gethash "values" f) nil))))
            (when var
              (puthash var v vals)
              (puthash var (copy-sequence v) init))))
        (setq romacs-jabber-xdata--form form
              romacs-jabber-xdata--values vals
              romacs-jabber-xdata--initial init
              romacs-jabber-xdata--on-submit on-submit
              romacs-jabber-xdata--on-cancel on-cancel
              romacs-jabber-xdata--actions actions
              romacs-jabber-xdata--default-action (or default-action "complete")
              romacs-jabber-xdata--notes notes))
      (romacs-jabber-xdata--redraw))
    (pop-to-buffer buf)
    buf))

(defun romacs-jabber-xdata--field-at-point ()
  "Return the form field hash table at point, or signal a user error."
  (or (get-text-property (point) 'romacs-jabber-xdata-field)
      (user-error "No editable form field at point")))

(defun romacs-jabber-xdata-next-field ()
  "Move to the next editable form field."
  (interactive nil romacs-jabber-xdata-form-mode)
  (let* ((cur (get-text-property (point) 'romacs-jabber-xdata-var))
         (pos (point)))
    (when cur
      (setq pos (or (next-single-property-change pos 'romacs-jabber-xdata-var) (point-max))))
    (while (and (< pos (point-max)) (not (get-text-property pos 'romacs-jabber-xdata-var)))
      (setq pos (or (next-single-property-change pos 'romacs-jabber-xdata-var) (point-max))))
    (when (< pos (point-max)) (goto-char pos))))

(defun romacs-jabber-xdata-prev-field ()
  "Move to the previous editable form field."
  (interactive nil romacs-jabber-xdata-form-mode)
  (let ((pos (point)))
    (when (get-text-property pos 'romacs-jabber-xdata-var)
      (setq pos (or (previous-single-property-change pos 'romacs-jabber-xdata-var) (point-min))))
    (while (and (> pos (point-min)) (not (get-text-property (1- pos) 'romacs-jabber-xdata-var)))
      (setq pos (or (previous-single-property-change pos 'romacs-jabber-xdata-var) (point-min))))
    (when (> pos (point-min))
      (goto-char (or (previous-single-property-change pos 'romacs-jabber-xdata-var) (point-min))))))

(defun romacs-jabber-xdata-edit-field ()
  "Edit the form field at point."
  (interactive nil romacs-jabber-xdata-form-mode)
  (let* ((field (romacs-jabber-xdata--field-at-point))
         (var (gethash "var" field))
         (type (gethash "type" field))
         (label (or (gethash "label" field) var))
         (opts (gethash "options" field))
         (cur (gethash var romacs-jabber-xdata--values))
         (next
          (pcase type
            ("boolean"
             (list (if (member (car cur) '("1" "true")) "0" "1")))
            ("list-single"
             (let* ((choices (mapcar (lambda (o) (cons (or (gethash "label" o) (gethash "value" o))
                                                       (gethash "value" o)))
                                     opts))
                    (pick (completing-read (format "%s: " label) (mapcar #'car choices) nil t)))
               (list (or (cdr (assoc pick choices)) pick))))
            ("list-multi"
             (let* ((choices (mapcar (lambda (o) (cons (or (gethash "label" o) (gethash "value" o))
                                                       (gethash "value" o)))
                                     opts))
                    (picks (completing-read-multiple (format "%s (comma-separated): " label)
                                                     (mapcar #'car choices) nil t)))
               (mapcar (lambda (p) (or (cdr (assoc p choices)) p)) picks)))
            ("text-private"
             (list (read-passwd (format "%s: " label))))
            ((or "text-multi" "jid-multi")
             (let ((raw (read-string (format "%s (separate items with ; ): " label)
                                     (string-join (or cur nil) "; "))))
               (cl-remove-if #'string-empty-p
                             (mapcar #'string-trim (split-string raw ";")))))
            (_
             (let ((raw (read-string (format "%s: " label) (or (car cur) ""))))
               (if (string-empty-p raw) nil (list raw)))))))
    (puthash var next romacs-jabber-xdata--values)
    (romacs-jabber-xdata--redraw)))

(defun romacs-jabber-xdata-reset-field ()
  "Reset the field at point to its initial value."
  (interactive nil romacs-jabber-xdata-form-mode)
  (let* ((field (romacs-jabber-xdata--field-at-point))
         (var (gethash "var" field)))
    (puthash var (copy-sequence (gethash var romacs-jabber-xdata--initial))
             romacs-jabber-xdata--values)
    (romacs-jabber-xdata--redraw)))

(defun romacs-jabber-xdata-reset-all ()
  "Reset all form fields to their initial values."
  (interactive nil romacs-jabber-xdata-form-mode)
  (maphash (lambda (k v) (puthash k (copy-sequence v) romacs-jabber-xdata--values))
           romacs-jabber-xdata--initial)
  (romacs-jabber-xdata--redraw))

(defun romacs-jabber-xdata--collect-submit-fields ()
  "Build JSON vector of submit field objects from current form state."
  (let ((fields (and (hash-table-p romacs-jabber-xdata--form)
                     (gethash "fields" romacs-jabber-xdata--form))))
    (vconcat
     (cl-loop for f in fields
              for var = (gethash "var" f)
              for type = (gethash "type" f)
              unless (or (null var) (equal type "fixed"))
              collect (let ((vals (gethash var romacs-jabber-xdata--values)))
                        (when (and (eq (gethash "required" f) t) (null vals))
                          (user-error "Required field missing: %s" (or (gethash "label" f) var)))
                        (romacs-jabber-rpc-object
                         "var" var
                         "type" type
                         "values" (vconcat (or vals nil))))))))

(defun romacs-jabber-xdata--finish (action)
  "Invoke the form submit callback with ACTION (validating against offered actions)."
  (unless (functionp romacs-jabber-xdata--on-submit)
    (user-error "Form has no submit handler"))
  (when (and romacs-jabber-xdata--actions
             (not (member action romacs-jabber-xdata--actions)))
    (user-error "Action `%s' not offered by server (allowed: %s)"
                action (string-join romacs-jabber-xdata--actions ", ")))
  (let ((payload (romacs-jabber-xdata--collect-submit-fields))
        (cb romacs-jabber-xdata--on-submit))
    (funcall cb payload action)))

(defun romacs-jabber-xdata-submit ()
  "Submit the current XEP-0004 form using the server's default action."
  (interactive nil romacs-jabber-xdata-form-mode)
  (romacs-jabber-xdata--finish (or romacs-jabber-xdata--default-action "complete")))

(defun romacs-jabber-xdata-next-stage ()
  "Advance a multi-stage form to the next step."
  (interactive nil romacs-jabber-xdata-form-mode)
  (unless romacs-jabber-xdata--actions
    (user-error "This form does not support multi-stage navigation"))
  (romacs-jabber-xdata--finish "next"))

(defun romacs-jabber-xdata-prev-stage ()
  "Move a multi-stage form to the previous step."
  (interactive nil romacs-jabber-xdata-form-mode)
  (unless romacs-jabber-xdata--actions
    (user-error "This form does not support multi-stage navigation"))
  (romacs-jabber-xdata--finish "prev"))

(defun romacs-jabber-xdata-cancel ()
  "Cancel and close the current form."
  (interactive nil romacs-jabber-xdata-form-mode)
  (when (functionp romacs-jabber-xdata--on-cancel)
    (funcall romacs-jabber-xdata--on-cancel))
  (quit-window t))

(provide 'romacs-jabber-xdata)
;;; romacs-jabber-xdata.el ends here
