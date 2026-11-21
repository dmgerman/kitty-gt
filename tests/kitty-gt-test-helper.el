;;; kitty-gt-test-helper.el --- Scaffolding for the kitty-gt suite  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared helpers for the ERT suite.  No test talks to a running Kitty
;; or runs the `claude' CLI: list buffers are put in their mode and
;; given literal entries, so `kitty-gt-tab-manager--entries' and
;; `kitty-gt-claude-sessions--entries' are never called.

;;; Code:

;; Prefer .el over .elc when the source is newer.  Without this a stale
;; .elc left by an earlier `make compile' shadows the current source.
(setq load-prefer-newer t)

(require 'ert)
(require 'cl-lib)
(require 'kitty-gt)
(require 'kitty-gt-tab-manager)
(require 'kitty-gt-claude-sessions)

;; Print the Emacs the run uses, so environment drift is visible in
;; local and CI logs alike.
(message "test-env: emacs %s" emacs-version)

(defmacro kitty-gt-test-with-list-buffer (mode entries &rest body)
  "Run BODY in a temporary buffer in MODE showing ENTRIES.
ENTRIES is a literal `tabulated-list-entries' list; it replaces the
mode's entries function so nothing is fetched from Kitty.  The
Claude-sessions auto-refresh timer is disabled for the duration."
  (declare (indent 2) (debug t))
  `(with-temp-buffer
     (let ((kitty-gt-claude-sessions-auto-refresh-interval nil))
       (funcall ,mode)
       (setq tabulated-list-entries ,entries)
       (tabulated-list-print t)
       ,@body)))

(defun kitty-gt-test-stops (object)
  "Return the :align-to values of the display specs in OBJECT, in order.
OBJECT is a string, or nil for the current buffer."
  (let ((end (if object (length object) (point-max))))
    (cl-loop for pos = (if object 0 (point-min))
             then (next-single-property-change pos 'display object end)
             while (< pos end)
             for spec = (get-text-property pos 'display object)
             when (eq (car-safe spec) 'space)
             collect (plist-get (cdr spec) :align-to))))

(defun kitty-gt-test-header-stops ()
  "Return the column stops of the current buffer's header line."
  (kitty-gt-test-stops (seq-find #'stringp (cdr header-line-format))))

(defun kitty-gt-test-spaced (&rest stops)
  "Return a string of cells separated by spaces aligned to STOPS."
  (mapconcat (lambda (stop)
               (concat "cell"
                       (propertize " " 'display `(space :align-to ,stop))))
             stops ""))

(defun kitty-gt-test-scale (stops ratio)
  "Return the column STOPS, as read from a header, scaled by RATIO."
  (mapcar (lambda (stop)
            (if (numberp stop)
                (* stop ratio)
              `(+ ,(nth 1 stop) ,(* (nth 2 stop) ratio))))
          stops))

(provide 'kitty-gt-test-helper)

;;; kitty-gt-test-helper.el ends here
