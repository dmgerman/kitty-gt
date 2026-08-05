;;; kitty-gt.el --- Drive a running Kitty terminal from Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026  Daniel M German

;; Author: Daniel M German <dmg@turingmachine.org>
;; Maintainer: Daniel M German <dmg@turingmachine.org>
;; URL: https://github.com/dmgerman/kitty-gt
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: terminals, tools, convenience

;; This file is not part of GNU Emacs.

;;; Commentary:

;; kitty-gt is a small toolkit for driving a running Kitty terminal
;; from inside Emacs.  It talks to Kitty over its remote-control
;; socket (see <https://sw.kovidgoyal.net/kitty/remote-control/>).
;;
;; This file loads the primitives from `kitty-gt-core' and defines
;; `kitty-gt-tabs', a tabulated-list buffer showing every open Kitty
;; tab across all OS windows, ordered by Kitty's MRU history.  RET
;; focuses a tab, r renames it, d / D open dired on its cwd, g
;; refreshes.
;;
;; For the Claude Code sessions companion, load `kitty-gt-claude-sessions'
;; separately.
;;
;; This library targets macOS and expects the `kitty' executable on
;; PATH.  `kitty-gt-focus-app' additionally depends on Hammerspoon
;; being configured with a `dmgAppMgr' helper.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'dired)
(require 'kitty-gt-core)

(defun kitty-gt-tabs--flat-tabs (kitty-data)
  "Flatten KITTY-DATA into a single list of tab alists across all OS windows.
KITTY-DATA is the result of `kitty-gt--fetch-data'."
  (seq-mapcat (lambda (oswin) (alist-get 'tabs oswin))
              kitty-data))

(defun kitty-gt-tabs--active-window (tab)
  "Return the active window alist for TAB, falling back to the first."
  (let ((windows (alist-get 'windows tab)))
    (or (seq-find (lambda (w) (eq (alist-get 'is_active w) t)) windows)
        (car windows))))

(defun kitty-gt-tabs--primary-cwd (window)
  "Return the most useful cwd string for WINDOW.
Walks `foreground_processes' for the first non-nil cwd (the shell or
its child, which tracks where the user is actually working) and falls
back to the window's own cwd.  Kitty's window-level cwd is usually the
shell's initial launch directory (e.g. HOME), which is rarely what the
user wants to see."
  (or (seq-some (lambda (p) (alist-get 'cwd p))
                (alist-get 'foreground_processes window))
      (alist-get 'cwd window)
      ""))

(defun kitty-gt-tabs--primary-cmdline (window)
  "Return the primary foreground-process cmdline string for WINDOW.
Prefers kitty's own `last_reported_cmdline' field, which tracks the
interactive program the user is looking at (e.g. `claude', `vim').
Falls back to the first `foreground_processes' entry."
  (or (let ((s (alist-get 'last_reported_cmdline window)))
        (and (stringp s) (not (string-empty-p s)) s))
      (car (alist-get 'cmdline
                      (car (alist-get 'foreground_processes window))))
      ""))

(defun kitty-gt-tabs--entries ()
  "Build tabulated-list entries for `kitty-gt-tabs-mode'.
Row id is the kitty tab id (integer).  Rows are sorted by
`kitty-gt--mru-rank-map': currently-active tab first, then by
`active_tab_history' most-recent-first."
  (let* ((kitty-data (kitty-gt--fetch-data))
         (ranks (kitty-gt--mru-rank-map kitty-data))
         (last-focused-active-tabs
          (seq-mapcat
           (lambda (oswin)
             (when (eq (alist-get 'last_focused oswin) t)
               (mapcar (lambda (tab) (alist-get 'id tab))
                       (seq-filter (lambda (tab)
                                     (eq (alist-get 'is_active tab) t))
                                   (alist-get 'tabs oswin)))))
           kitty-data))
         (rows
          (mapcar
           (lambda (tab)
             (let* ((tid    (alist-get 'id tab))
                    (title  (or (alist-get 'title tab) ""))
                    (win    (kitty-gt-tabs--active-window tab))
                    (cwd    (or (and win (kitty-gt-tabs--primary-cwd win)) ""))
                    (cmd    (or (and win (kitty-gt-tabs--primary-cmdline win)) ""))
                    (active (eq (alist-get 'is_active tab) t))
                    (cur    (if active "*" ""))
                    (rank   (or (gethash tid ranks) -1))
                    (face   (cond
                             ((memq tid last-focused-active-tabs) 'tab-bar-tab)
                             (active 'tab-bar-tab-inactive)))
                    (paint  (if face
                                (lambda (s) (propertize s 'face face))
                              #'identity)))
               (cons rank
                     (list tid (vector (funcall paint cur)
                                       (funcall paint title)
                                       (funcall paint cmd)
                                       (funcall paint cwd))))))
           (kitty-gt-tabs--flat-tabs kitty-data))))
    (mapcar #'cdr (sort rows (lambda (a b) (> (car a) (car b)))))))

(defvar kitty-gt-tabs-mode-map (make-sparse-keymap)
  "Keymap for `kitty-gt-tabs-mode'.
Bindings are (re)applied at load time by unconditional `define-key'
calls below the defvar, so re-evaluating this file replaces stale
bindings instead of leaving them in place.")

(set-keymap-parent kitty-gt-tabs-mode-map tabulated-list-mode-map)
(define-key kitty-gt-tabs-mode-map (kbd "RET") #'kitty-gt-tabs-focus)
(define-key kitty-gt-tabs-mode-map (kbd "d")   #'kitty-gt-tabs-dired)
(define-key kitty-gt-tabs-mode-map (kbd "D")   #'kitty-gt-tabs-dired-other-window)
(define-key kitty-gt-tabs-mode-map (kbd "r")   #'kitty-gt-tabs-rename)
(define-key kitty-gt-tabs-mode-map (kbd "q")   #'quit-window)

(define-derived-mode kitty-gt-tabs-mode tabulated-list-mode
  "KittyTabs"
  "Major mode for listing kitty tabs across all OS windows."
  (setq tabulated-list-format
        [("Cur"    3 t)
         ("Title" 30 t)
         ("Cmd"   20 t)
         ("CWD"    0 t)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-entries #'kitty-gt-tabs--entries)
  (tabulated-list-init-header))

(defun kitty-gt-tabs-focus ()
  "Focus the kitty tab at point."
  (interactive)
  (let ((tabid (tabulated-list-get-id)))
    (unless tabid
      (user-error "No tab at point"))
    (kitty-gt-focus-tab-by-id tabid)))

(defun kitty-gt-tabs--row-cwd ()
  "Return the CWD string for the row at point, or signal `user-error'."
  (let* ((entry (tabulated-list-get-entry))
         (cwd   (and entry (aref entry 3))))
    (unless (and cwd (not (string-empty-p cwd)))
      (user-error "No CWD for this tab"))
    cwd))

(defun kitty-gt-tabs-dired ()
  "Open dired on the CWD of the kitty tab at point (in the current window)."
  (interactive)
  (dired (kitty-gt-tabs--row-cwd)))

(defun kitty-gt-tabs-dired-other-window ()
  "Open dired on the CWD of the kitty tab at point in another window."
  (interactive)
  (dired-other-window (kitty-gt-tabs--row-cwd)))

(defun kitty-gt-tabs-rename ()
  "Rename the kitty tab at point.
Prompts for a new title, defaulting to the current one.  See
`kitty-gt-rename-tab-by-id' for the caveat about kitty freezing
subsequent OSC title updates once a tab has been renamed."
  (interactive)
  (let* ((tabid (tabulated-list-get-id))
         (entry (tabulated-list-get-entry))
         (current (and entry (aref entry 1))))
    (unless tabid
      (user-error "No tab at point"))
    (let ((new-title (read-string
                      (format "Rename kitty tab %d (currently %S) to: "
                              tabid current)
                      current)))
      (when (string-empty-p new-title)
        (user-error "Empty title, aborting"))
      (kitty-gt-rename-tab-by-id tabid new-title)
      (tabulated-list-print t)
      (message "Renamed kitty tab %d to %s" tabid new-title))))

;;;###autoload
(defun kitty-gt-tabs ()
  "Display all kitty tabs in `*kitty-tabs*'."
  (interactive)
  (let ((buf (get-buffer-create "*kitty-tabs*")))
    (with-current-buffer buf
      (kitty-gt-tabs-mode)
      (tabulated-list-print))
    (pop-to-buffer buf)))

(provide 'kitty-gt)

;;; kitty-gt.el ends here
