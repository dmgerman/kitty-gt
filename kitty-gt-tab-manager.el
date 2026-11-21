;;; kitty-gt-tab-manager.el --- Tabulated-list view of Kitty tabs  -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026  Daniel M. German <dmg@turingmachine.org>

;; Author: Daniel M. German <dmg@turingmachine.org>
;; Assisted-by: Claude:claude-opus-4-7
;; Maintainer: Daniel M. German <dmg@turingmachine.org>
;; Keywords: terminals, tools, convenience
;; URL: https://github.com/dmgerman/kitty-gt

;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Defines `kitty-gt-tab-manager', a tabulated-list buffer showing
;; every open Kitty tab across all OS windows with per-tab metadata
;; (OS window index, active foreground PID, foreground-process count,
;; live Claude session status if any, cwd and last cmdline).  Default
;; order is Kitty's MRU history (currently-active tab first).  RET
;; focuses a tab; d / D open Dired on its cwd; r renames it; s cycles
;; the sort key through Title -> Cmd -> CWD -> PID -> OSW -> (MRU);
;; g refreshes.  The OSW column shows the 1-based OS Window index the
;; tab lives in.
;;
;; The Claude column is populated only when `kitty-gt-claude-sessions'
;; is also loaded.  Otherwise it stays blank and no shell-out is
;; issued.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'dired)
(require 'kitty-gt)

(declare-function kitty-gt-claude-sessions--fetch "kitty-gt-claude-sessions" ())
(declare-function kitty-gt-claude-sessions--face-for-status "kitty-gt-claude-sessions" (status))

(defgroup kitty-gt-tab-manager nil
  "Tabulated list of Kitty tabs with per-tab metadata."
  :group 'kitty-gt)

(defcustom kitty-gt-tab-manager-show-claude-column nil
  "When non-nil, show a Claude column in `kitty-gt-tab-manager'.
The column reports the live claude-sail agent status
\(idle / busy / waiting\) for the tab, matched by foreground PID.
Populating it requires `kitty-gt-claude-sessions' to be loadable and
issues one `claude-sail.sh agents --json' shell-out per refresh.  Off
by default so the tab manager stays self-contained; users who want
the cross-link set this to t (typically inside a `use-package
:config' block)."
  :type 'boolean
  :group 'kitty-gt-tab-manager)

;; ============================================================================
;; Per-tab data extraction
;; ============================================================================

(defun kitty-gt-tab-manager--flat-tabs (kitty-data)
  "Return a list of (OS-IDX . TAB) pairs across all OS windows in KITTY-DATA.
OS-IDX is the 1-based position of the enclosing OS window."
  (let (out (idx 0))
    (dolist (oswin kitty-data)
      (setq idx (1+ idx))
      (dolist (tab (alist-get 'tabs oswin))
        (push (cons idx tab) out)))
    (nreverse out)))

(defun kitty-gt-tab-manager--active-window (tab)
  "Return the active window alist for TAB, falling back to the first."
  (let ((windows (alist-get 'windows tab)))
    (or (seq-find (lambda (w) (eq (alist-get 'is_active w) t)) windows)
        (car windows))))

(defun kitty-gt-tab-manager--primary-cwd (window)
  "Return the most useful cwd string for WINDOW.
Walks `foreground_processes' for the first non-nil cwd (the shell or
its child, which tracks where the user is actually working) and falls
back to the window's own cwd.  Kitty's window-level cwd is usually the
shell's initial launch directory (e.g. HOME), which is rarely what
the user wants to see."
  (or (seq-some (lambda (p) (alist-get 'cwd p))
                (alist-get 'foreground_processes window))
      (alist-get 'cwd window)
      ""))

(defun kitty-gt-tab-manager--primary-cmdline (window)
  "Return the primary foreground-process cmdline string for WINDOW.
Prefers kitty's own `last_reported_cmdline' field, which tracks the
interactive program the user is looking at (e.g. `claude', `vim').
Falls back to the first `foreground_processes' entry."
  (or (let ((s (alist-get 'last_reported_cmdline window)))
        (and (stringp s) (not (string-empty-p s)) s))
      (car (alist-get 'cmdline
                      (car (alist-get 'foreground_processes window))))
      ""))

(defun kitty-gt-tab-manager--tab-pids (tab)
  "Return the list of foreground-process PIDs across every window in TAB."
  (seq-mapcat
   (lambda (win)
     (mapcar (lambda (proc) (alist-get 'pid proc))
             (alist-get 'foreground_processes win)))
   (alist-get 'windows tab)))

(defun kitty-gt-tab-manager--active-pid (win)
  "Return the first foreground-process PID of WIN, or nil."
  (alist-get 'pid (car (alist-get 'foreground_processes win))))

(defun kitty-gt-tab-manager--proc-count (tab)
  "Return the total number of foreground processes across every window in TAB."
  (apply #'+ (mapcar (lambda (win)
                       (length (alist-get 'foreground_processes win)))
                     (alist-get 'windows tab))))

;; ============================================================================
;; Soft Claude sessions cross-link
;; ============================================================================

(defun kitty-gt-tab-manager--claude-pid-map ()
  "Return a hash-table mapping PID -> (SID . STATUS) for live Claude sessions.
Returns an empty table when `kitty-gt-claude-sessions' is not loaded
or the fetch fails (so a missing or broken `claude-sail.sh' cannot
wedge the tab manager)."
  (let ((tbl (make-hash-table :test 'eql)))
    (when (fboundp 'kitty-gt-claude-sessions--fetch)
      (let ((sessions (condition-case nil
                          (kitty-gt-claude-sessions--fetch)
                        (error nil))))
        (dolist (s sessions)
          (let ((pid (alist-get 'pid s))
                (sid (alist-get 'sessionId s))
                (status (alist-get 'status s)))
            (when (numberp pid)
              (puthash pid (cons sid status) tbl))))))
    tbl))

(defun kitty-gt-tab-manager--tab-claude (tab pid-map)
  "Return (SID . STATUS) if any PID in TAB matches PID-MAP, else nil."
  (seq-some (lambda (pid) (gethash pid pid-map))
            (kitty-gt-tab-manager--tab-pids tab)))

(defun kitty-gt-tab-manager--paint-claude (status)
  "Return STATUS propertised with the claude-sessions face when available.
When `kitty-gt-claude-sessions' is not loaded, falls back to `default'."
  (if (and status (fboundp 'kitty-gt-claude-sessions--face-for-status))
      (propertize status 'face (kitty-gt-claude-sessions--face-for-status status))
    (or status "")))

;; ============================================================================
;; Entries + tabulated-list format
;; ============================================================================

(defun kitty-gt-tab-manager--format ()
  "Return the `tabulated-list-format' vector for `kitty-gt-tab-manager-mode'.
Numeric columns (OSW, Procs, PID) sort via id-plist keys through
`kitty-gt--id-numeric-sort'; text columns sort by string.  The Claude
column is inserted only when `kitty-gt-tab-manager-show-claude-column'
is non-nil."
  (vconcat
   (list '("Cur"   3 t)
         (list "OSW"    5 (kitty-gt--id-numeric-sort :os-idx))
         '("Title" 25 t)
         '("Cmd"   36 t)
         (list "Procs"  6 (kitty-gt--id-numeric-sort :procs))
         (list "PID"    7 (kitty-gt--id-numeric-sort :pid)))
   (when kitty-gt-tab-manager-show-claude-column
     (list '("Claude" 9 t)))
   (list '("CWD"    0 t))))

(defun kitty-gt-tab-manager--entries ()
  "Build tabulated-list entries for `kitty-gt-tab-manager-mode'.
Row id is a plist keyed by `:tid' (kitty tab id, used by RET focus and
by `set-tab-title'), `:pid', `:cwd', `:os-idx' (numeric sort),
`:procs' (numeric sort) and, when present, `:claude-sid' plus
`:claude-status'.  Rows are emitted in `kitty-gt--mru-rank-map' order
so that with `tabulated-list-sort-key' nil the buffer shows the
currently-active tab first, then previously-active tabs, most-recent
first."
  (let* ((kitty-data (kitty-gt--fetch-data))
         (ranks (kitty-gt--mru-rank-map kitty-data))
         (pid-map (and kitty-gt-tab-manager-show-claude-column
                       (kitty-gt-tab-manager--claude-pid-map)))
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
           (lambda (pair)
             (let* ((os-idx  (car pair))
                    (tab     (cdr pair))
                    (tid     (alist-get 'id tab))
                    (title   (or (alist-get 'title tab) ""))
                    (win     (kitty-gt-tab-manager--active-window tab))
                    (cwd     (or (and win (kitty-gt-tab-manager--primary-cwd win)) ""))
                    (cmd     (or (and win (kitty-gt-tab-manager--primary-cmdline win)) ""))
                    (pid     (and win (kitty-gt-tab-manager--active-pid win)))
                    (procs   (kitty-gt-tab-manager--proc-count tab))
                    (claude  (and pid-map
                                  (kitty-gt-tab-manager--tab-claude tab pid-map)))
                    (sid     (car-safe claude))
                    (status  (cdr-safe claude))
                    (active  (eq (alist-get 'is_active tab) t))
                    (cur     (if active "*" ""))
                    (rank    (or (gethash tid ranks) -1))
                    (face    (cond
                              ((memq tid last-focused-active-tabs) 'tab-bar-tab)
                              (active 'tab-bar-tab-inactive)))
                    (paint   (if face
                                 (lambda (s) (propertize s 'face face))
                               #'identity)))
               (cons rank
                     (list (list :tid tid
                                 :pid pid
                                 :cwd cwd
                                 :os-idx os-idx
                                 :procs procs
                                 :claude-sid sid
                                 :claude-status status)
                           (vconcat
                            (list (funcall paint cur)
                                  (funcall paint (number-to-string os-idx))
                                  (funcall paint title)
                                  (funcall paint cmd)
                                  (funcall paint (number-to-string procs))
                                  (funcall paint (if pid (number-to-string pid) "")))
                            (when kitty-gt-tab-manager-show-claude-column
                              (list (kitty-gt-tab-manager--paint-claude status)))
                            (list (funcall paint cwd)))))))
           (kitty-gt-tab-manager--flat-tabs kitty-data))))
    (mapcar #'cdr (sort rows (lambda (a b) (> (car a) (car b)))))))

;; ============================================================================
;; Keymap
;; ============================================================================

(defvar kitty-gt-tab-manager-mode-map (make-sparse-keymap)
  "Keymap for `kitty-gt-tab-manager-mode'.
Bindings are (re)applied at load time by the `let' below the defvar,
so re-evaluating this file replaces stale bindings instead of
leaving them in place.")

(let ((map kitty-gt-tab-manager-mode-map))
  (set-keymap-parent map tabulated-list-mode-map)
  (define-key map (kbd "RET") #'kitty-gt-tab-manager-focus)
  (define-key map (kbd "d")   #'kitty-gt-tab-manager-dired)
  (define-key map (kbd "D")   #'kitty-gt-tab-manager-dired-other-window)
  (define-key map (kbd "r")   #'kitty-gt-tab-manager-rename)
  (define-key map (kbd "s")   #'kitty-gt-tab-manager-sort-cycle)
  (define-key map (kbd "q")   #'quit-window))

;; ============================================================================
;; Sort cycle
;; ============================================================================

(defvar-local kitty-gt-tab-manager--sort-cycle-idx 0
  "Buffer-local position within `kitty-gt-tab-manager--cycle-column-names'.
Position 0 = MRU (no sort key, header shows no arrow); subsequent
positions activate a real column sort.")

(defun kitty-gt-tab-manager--cycle-column-names ()
  "Return the ordered list of sort-cycle labels.
Position 0 is nil (MRU); the rest are column names in the order the
user asked for."
  (list nil "Title" "Cmd" "CWD" "PID" "OSW"))

(defun kitty-gt-tab-manager--sort-key-for-idx (idx)
  "Return the `tabulated-list-sort-key' value for cycle position IDX.
Position 0 yields nil (MRU order, no arrow); numeric columns flip to
descending so larger PIDs / OS-indices sort last-first is intuitive;
text columns sort ascending."
  (let ((name (nth idx (kitty-gt-tab-manager--cycle-column-names))))
    (cond
     ((null name) nil)
     ((member name '("PID" "OSW")) (cons name t))
     (t (cons name nil)))))

(defun kitty-gt-tab-manager-sort-cycle ()
  "Rotate the sort key through MRU -> Title -> Cmd -> CWD -> PID -> OSW.
The rotation is buffer-local; the current position is remembered in
`kitty-gt-tab-manager--sort-cycle-idx'.  `tabulated-list-init-header'
is called after switching the key so the arrow indicator moves to the
new column (or disappears in the MRU state)."
  (interactive)
  (setq kitty-gt-tab-manager--sort-cycle-idx
        (mod (1+ kitty-gt-tab-manager--sort-cycle-idx) 6))
  (let ((key (kitty-gt-tab-manager--sort-key-for-idx
              kitty-gt-tab-manager--sort-cycle-idx)))
    (setq tabulated-list-sort-key key)
    (tabulated-list-init-header)
    (tabulated-list-print t)
    (message "Sorting by %s%s"
             (or (car key) "MRU")
             (if (cdr key) " (largest first)" ""))))

;; ============================================================================
;; Mode + commands
;; ============================================================================

(define-derived-mode kitty-gt-tab-manager-mode tabulated-list-mode
  "KittyTabs"
  "Major mode for listing kitty tabs across all OS windows."
  (setq tabulated-list-format (kitty-gt-tab-manager--format))
  (setq tabulated-list-padding 1)
  (setq tabulated-list-entries #'kitty-gt-tab-manager--entries)
  (setq tabulated-list-sort-key nil)
  ;; Keep the columns aligned under `text-scale-mode'; see "Text
  ;; scaling of the list buffers" in kitty-gt.el.
  (kitty-gt--install-text-scaling)
  (tabulated-list-init-header))

(defun kitty-gt-tab-manager--row-id ()
  "Return the row id plist at point, signalling `user-error' if absent."
  (or (tabulated-list-get-id)
      (user-error "No tab at point")))

(defun kitty-gt-tab-manager-focus ()
  "Focus the kitty tab at point."
  (interactive)
  (kitty-gt-focus-tab-by-id (plist-get (kitty-gt-tab-manager--row-id) :tid)))

(defun kitty-gt-tab-manager--row-cwd ()
  "Return the CWD string for the row at point, or signal `user-error'."
  (let ((cwd (plist-get (kitty-gt-tab-manager--row-id) :cwd)))
    (unless (and cwd (not (string-empty-p cwd)))
      (user-error "No CWD for this tab"))
    cwd))

(defun kitty-gt-tab-manager-dired ()
  "Open Dired on the CWD of the kitty tab at point (in the current window)."
  (interactive)
  (dired (kitty-gt-tab-manager--row-cwd)))

(defun kitty-gt-tab-manager-dired-other-window ()
  "Open Dired on the CWD of the kitty tab at point in another window."
  (interactive)
  (dired-other-window (kitty-gt-tab-manager--row-cwd)))

(defun kitty-gt-tab-manager-rename ()
  "Rename the kitty tab at point.
Prompts for a new title, defaulting to the current one.  See
`kitty-gt-rename-tab-by-id' for the caveat about kitty freezing
subsequent OSC title updates once a tab has been renamed."
  (interactive)
  (let* ((tid   (plist-get (kitty-gt-tab-manager--row-id) :tid))
         (entry (tabulated-list-get-entry))
         (current (and entry (aref entry 2))))
    (let ((new-title (read-string
                      (format "Rename kitty tab %d (currently %S) to: "
                              tid current)
                      current)))
      (when (string-empty-p new-title)
        (user-error "Empty title, aborting"))
      (kitty-gt-rename-tab-by-id tid new-title)
      (tabulated-list-print t)
      (message "Renamed kitty tab %d to %s" tid new-title))))

;;;###autoload
(defun kitty-gt-tab-manager ()
  "Display all kitty tabs in `*kitty-tab-manager*'."
  (interactive)
  (let ((buf (get-buffer-create "*kitty-tab-manager*")))
    (with-current-buffer buf
      (kitty-gt-tab-manager-mode)
      (tabulated-list-print))
    (pop-to-buffer buf)))

(provide 'kitty-gt-tab-manager)


;; Local Variables:
;; package-lint-main-file: "kitty-gt.el"
;; End:

;;; kitty-gt-tab-manager.el ends here
