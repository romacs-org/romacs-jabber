;;; romacs-jabber-worker.el --- Worker-VM batch formatting for romacs-jabber  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Offloads batch XEP-0393 transcript styling and code-block parsing to a
;; Romacs worker VM (`isolate-spawn', lisp/vm/isolate.el) when loading large
;; chat histories so the main VM never pauses.  Falls back cleanly on small
;; batches or in `--batch' runs where worker isolates are unavailable.

;;; Code:

(require 'cl-lib)
(require 'romacs-jabber-look)

(declare-function isolate-spawn "isolate" (function &rest args))
(declare-function isolate-on-done "isolate" (future callback))
(declare-function isolate-await "isolate" (future &optional timeout))
(declare-function isolate-main-p "isolate" ())
(declare-function thaw "crates/romacs-vm/src/prims/frozen.rs" (object))

(defcustom romacs-jabber-worker-enable t
  "When non-nil, offload large transcript batch styling to a Romacs worker VM."
  :type 'boolean
  :group 'romacs-jabber)

(defcustom romacs-jabber-worker-threshold 24
  "Minimum message count before dispatching batch styling to a worker VM."
  :type 'natnum
  :group 'romacs-jabber)

(defun romacs-jabber-worker--available-p ()
  "Return non-nil when Romacs worker VMs (`isolate-spawn') can run jobs."
  (and romacs-jabber-worker-enable
       (not noninteractive)
       (fboundp 'isolate-spawn)
       (fboundp 'isolate-on-done)
       (or (not (fboundp 'isolate-main-p)) (isolate-main-p))
       (bound-and-true-p isolate-world)))

(defun romacs-jabber-worker--style-pairs (pairs)
  "Pure worker entry point: style each (ID . BODY) pair with XEP-0393."
  (mapcar (lambda (pair)
            (cons (car pair)
                  (romacs-jabber-look-style-body (cdr pair) t)))
          pairs))

(defun romacs-jabber-worker--spawn-pairs (pairs callback)
  "Offload PAIRS styling directly to a Romacs worker VM, calling CALLBACK with a map."
  (condition-case nil
      (let ((fut (isolate-spawn #'romacs-jabber-worker--style-pairs pairs
                                :require '(romacs-jabber-worker))))
        (isolate-on-done
         fut
         (lambda (done-fut)
           (let ((styled
                  (condition-case nil
                      (let ((val (isolate-await done-fut 0)))
                        (if (fboundp 'thaw) (thaw val) val))
                    (error (romacs-jabber-worker--style-pairs pairs)))))
             (funcall callback (romacs-jabber-worker--alist-to-table styled))))))
    (error
     (funcall callback
              (romacs-jabber-worker--alist-to-table
               (romacs-jabber-worker--style-pairs pairs))))))

(defun romacs-jabber-worker-style-batch (messages callback)
  "Style MESSAGES (list of message hash tables) and call CALLBACK with a map.
The map is a hash table from message `id' to propertized body string.
Large batches run in a Romacs worker VM when available so the main VM stays
responsive."
  (let ((pairs (mapcar (lambda (m)
                         (cons (gethash "id" m) (or (gethash "body" m) "")))
                       messages)))
    (if (and (romacs-jabber-worker--available-p)
             (>= (length pairs) romacs-jabber-worker-threshold))
        (romacs-jabber-worker--spawn-pairs pairs callback)
      (funcall callback
               (romacs-jabber-worker--alist-to-table
                (romacs-jabber-worker--style-pairs pairs))))))

(defun romacs-jabber-worker-heavy-p (msg)
  "Non-nil when MSG warrants asynchronous worker-VM styling."
  (let ((body (or (gethash "body" msg) "")))
    (and (romacs-jabber-worker--available-p)
         (or (> (length body) 200) (string-match-p "^```" body)))))

(defun romacs-jabber-worker-style-one (msg callback)
  "Style single message MSG and invoke CALLBACK with the styled body string.
Always offloads messages matching `romacs-jabber-worker-heavy-p' directly to a
worker VM so large live pastes never stall the main editor thread."
  (let ((id (gethash "id" msg))
        (body (or (gethash "body" msg) "")))
    (if (romacs-jabber-worker-heavy-p msg)
        (romacs-jabber-worker--spawn-pairs
         (list (cons id body))
         (lambda (styled-map)
           (funcall callback (or (gethash id styled-map) body))))
      (funcall callback (romacs-jabber-look-style-body body t)))))

(defun romacs-jabber-worker--alist-to-table (alist)
  "Convert (ID . STYLED-BODY) ALIST into an `eql' hash table."
  (let ((ht (make-hash-table :test #'eql :size (max 8 (length alist)))))
    (dolist (pair alist)
      (puthash (car pair) (cdr pair) ht))
    ht))

(provide 'romacs-jabber-worker)
;;; romacs-jabber-worker.el ends here
