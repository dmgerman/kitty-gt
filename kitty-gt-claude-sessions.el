;;; kitty-gt-claude-sessions.el --- Buffer of live Claude Code sessions by Kitty tab  -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026  Daniel M German

;; Author: Daniel M German <dmg@turingmachine.org>
;; URL: https://github.com/dmgerman/kitty-gt
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (kitty-gt "0.1.0"))
;; Keywords: terminals, tools, convenience, processes

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Buffer listing live Claude Code sessions returned by
;; `<kitty-gt-claude-sessions-command> agents --json'.  Each row shows
;; the session status, when it started, the kitty tab that hosts its
;; process (matched by PID against `kitty-gt--fetch-data'), and its
;; working directory.  RET switches the focused kitty window to that
;; tab via `kitty-gt-focus-tab-by-id'; w copies the session UUID; g
;; refreshes.

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'dired)
(require 'kitty-gt-core)

(defgroup kitty-gt-claude-sessions nil
  "List of live Claude Code sessions and their Kitty tabs."
  :group 'kitty-gt)

(defcustom kitty-gt-claude-sessions-command "claude-sail.sh"
  "Executable used to invoke the Claude Code CLI.
Called with `agents --json' to enumerate live sessions."
  :type 'string
  :group 'kitty-gt-claude-sessions)

(defface kitty-gt-claude-sessions-status-idle
  '((t :inherit shadow))
  "Face for idle Claude sessions.
Defined in terms of `shadow' so the appearance follows the active theme."
  :group 'kitty-gt-claude-sessions)

(defface kitty-gt-claude-sessions-status-busy
  '((t :inherit (warning bold)))
  "Face for busy Claude sessions.
Composed from `warning' and `bold' so busy rows stand out a bit while
following the active theme's warning colour.  `warning' is listed first
so its foreground wins over any colour that a theme may have applied to
`bold'."
  :group 'kitty-gt-claude-sessions)

(defface kitty-gt-claude-sessions-status-waiting
  '((t :inherit (error bold)))
  "Face for Claude sessions waiting for user input.
Composed from `error' and `bold' so waiting rows stand out strongly
while following the active theme's error colour.  `error' is listed
first so its foreground wins over any colour that a theme may have
applied to `bold'."
  :group 'kitty-gt-claude-sessions)

(defun kitty-gt-claude-sessions--fetch ()
  "Return the list of live Claude sessions as parsed JSON alists.
Runs `<kitty-gt-claude-sessions-command> agents --json' and parses
stdout.  Signals an error on non-zero exit."
  (with-temp-buffer
    (let* ((json-array-type 'list)
           (json-object-type 'alist)
           (exit (call-process kitty-gt-claude-sessions-command nil t nil
                               "agents" "--json")))
      (unless (zerop exit)
        (error "%s agents --json exited %d: %s"
               kitty-gt-claude-sessions-command exit
               (buffer-substring-no-properties (point-min) (point-max))))
      (goto-char (point-min))
      (json-read))))

(defun kitty-gt-claude-sessions--pid-to-tab (pid kitty-data)
  "Return the kitty tab alist whose windows contain PID, or nil.
KITTY-DATA is the result of `kitty-gt--fetch-data'."
  (seq-some
   (lambda (oswin)
     (seq-some
      (lambda (tab)
        (and (seq-some
              (lambda (win)
                (seq-some
                 (lambda (proc)
                   (equal (alist-get 'pid proc) pid))
                 (alist-get 'foreground_processes win)))
              (alist-get 'windows tab))
             tab))
      (alist-get 'tabs oswin)))
   kitty-data))

(defun kitty-gt-claude-sessions--face-for-status (status)
  "Return the face symbol appropriate for STATUS."
  (pcase status
    ("idle"    'kitty-gt-claude-sessions-status-idle)
    ("busy"    'kitty-gt-claude-sessions-status-busy)
    ("waiting" 'kitty-gt-claude-sessions-status-waiting)
    (_         'default)))

(defun kitty-gt-claude-sessions--format-status (status)
  "Return STATUS string propertised with an appropriate face."
  (propertize (or status "?") 'face
              (kitty-gt-claude-sessions--face-for-status status)))

(defun kitty-gt-claude-sessions--format-started-at (ms)
  "Format epoch MS (milliseconds) as a relative time string."
  (if (not (numberp ms))
      "?"
    (let ((delta (- (float-time) (/ ms 1000.0))))
      (cond
       ((< delta 60)    (format "%ds ago" (round delta)))
       ((< delta 3600)  (format "%dm ago" (round (/ delta 60))))
       ((< delta 86400) (format "%dh ago" (round (/ delta 3600))))
       (t               (format "%dd ago" (round (/ delta 86400))))))))

(defun kitty-gt-claude-sessions--entries ()
  "Build tabulated-list entries for `kitty-gt-claude-sessions-mode'.
Row id is a plist (:sid SID :pid PID) so
`kitty-gt-claude-sessions-jump' can re-resolve the tab title at RET
time via the stable PID (kitty tab titles for active claude sessions
change every few seconds as the spinner glyph cycles).
Rows are ordered by kitty MRU: currently-active tab first, then by
`active_tab_history' (most recent first).  Sessions whose PID does not
match any kitty tab sink to the bottom."
  (let* ((sessions (kitty-gt-claude-sessions--fetch))
         (kitty-data (kitty-gt--fetch-data))
         (ranks (kitty-gt--mru-rank-map kitty-data))
         (rows (mapcar
                (lambda (s)
                  (let* ((sid     (alist-get 'sessionId s))
                         (pid     (alist-get 'pid s))
                         (status  (alist-get 'status s))
                         (kind    (alist-get 'kind s))
                         (started (alist-get 'startedAt s))
                         (cwd     (alist-get 'cwd s))
                         (tab     (kitty-gt-claude-sessions--pid-to-tab pid kitty-data))
                         (tab-id  (and tab (alist-get 'id tab)))
                         (title   (or (and tab (alist-get 'title tab)) "-"))
                         (rank    (or (and tab-id (gethash tab-id ranks)) -1))
                         (face    (kitty-gt-claude-sessions--face-for-status status))
                         (paint   (lambda (str) (propertize str 'face face))))
                    (cons rank
                          (list (list :sid sid :pid pid)
                                (vector (kitty-gt-claude-sessions--format-status status)
                                        (funcall paint (or kind ""))
                                        (funcall paint (kitty-gt-claude-sessions--format-started-at started))
                                        (funcall paint title)
                                        (funcall paint (or cwd "")))))))
                sessions)))
    (mapcar #'cdr (sort rows (lambda (a b) (> (car a) (car b)))))))

(defvar kitty-gt-claude-sessions-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "RET") #'kitty-gt-claude-sessions-jump)
    (define-key map (kbd "d")   #'kitty-gt-claude-sessions-dired)
    (define-key map (kbd "D")   #'kitty-gt-claude-sessions-dired-other-window)
    (define-key map (kbd "r")   #'kitty-gt-claude-sessions-rename-tab)
    (define-key map (kbd "w")   #'kitty-gt-claude-sessions-copy-id)
    (define-key map (kbd "q")   #'quit-window)
    map)
  "Keymap for `kitty-gt-claude-sessions-mode'.")

(define-derived-mode kitty-gt-claude-sessions-mode tabulated-list-mode
  "ClaudeSessions"
  "Major mode for listing live Claude Code sessions."
  (setq tabulated-list-format
        [("Status"     8 t)
         ("Kind"      12 t)
         ("Started"   10 t)
         ("Kitty tab" 30 t)
         ("CWD"        0 t)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-entries #'kitty-gt-claude-sessions--entries)
  (tabulated-list-init-header))

(defun kitty-gt-claude-sessions-jump ()
  "Switch focus to the kitty tab hosting the session at point.
Re-resolves the tab from the session PID against a fresh
`kitty-gt--fetch-data'; the tab title cached at render-time may be
stale because active claude sessions cycle their kitty tab title as
their spinner animates.
Signals a `user-error' when no kitty tab currently hosts the session's
PID."
  (interactive)
  (let* ((id  (tabulated-list-get-id))
         (sid (plist-get id :sid))
         (pid (plist-get id :pid)))
    (unless id
      (user-error "No session at point"))
    (let* ((tab    (kitty-gt-claude-sessions--pid-to-tab
                    pid (kitty-gt--fetch-data)))
           (tab-id (and tab (alist-get 'id tab))))
      (unless tab-id
        (user-error "No kitty tab hosts session %s (pid %s)" sid pid))
      (kitty-gt-focus-tab-by-id tab-id)
      (message "Switched to kitty tab %d (%s)" tab-id (alist-get 'title tab)))))

(defun kitty-gt-claude-sessions-rename-tab ()
  "Rename the kitty tab hosting the session at point.
Prompts for a new title, defaulting to the tab's current title.
Delegates to `kitty-gt-rename-tab-by-id'; note that once a tab has been
renamed this way, kitty stops honouring subsequent OSC title updates
from the claude process (spinner glyph freezes).
Signals a `user-error' when no kitty tab hosts the session's PID."
  (interactive)
  (let* ((id  (tabulated-list-get-id))
         (sid (plist-get id :sid))
         (pid (plist-get id :pid)))
    (unless id
      (user-error "No session at point"))
    (let* ((tab     (kitty-gt-claude-sessions--pid-to-tab
                     pid (kitty-gt--fetch-data)))
           (tab-id  (and tab (alist-get 'id tab)))
           (current (and tab (alist-get 'title tab))))
      (unless tab-id
        (user-error "No kitty tab hosts session %s (pid %s)" sid pid))
      (let ((new-title (read-string
                        (format "Rename kitty tab %d (currently %S) to: "
                                tab-id current)
                        current)))
        (when (string-empty-p new-title)
          (user-error "Empty title, aborting"))
        (kitty-gt-rename-tab-by-id tab-id new-title)
        (tabulated-list-print t)
        (message "Renamed kitty tab %d to %s" tab-id new-title)))))

(defun kitty-gt-claude-sessions--row-cwd ()
  "Return the CWD string for the row at point, or signal `user-error'."
  (let* ((entry (tabulated-list-get-entry))
         (cwd   (and entry (aref entry 4))))
    (unless (and cwd (not (string-empty-p cwd)))
      (user-error "No CWD for this session"))
    cwd))

(defun kitty-gt-claude-sessions-dired ()
  "Open dired on the CWD of the session at point (in the current window)."
  (interactive)
  (dired (kitty-gt-claude-sessions--row-cwd)))

(defun kitty-gt-claude-sessions-dired-other-window ()
  "Open dired on the CWD of the session at point in another window."
  (interactive)
  (dired-other-window (kitty-gt-claude-sessions--row-cwd)))

(defun kitty-gt-claude-sessions-copy-id ()
  "Copy the session ID at point to the kill ring."
  (interactive)
  (let ((sid (plist-get (tabulated-list-get-id) :sid)))
    (unless sid
      (user-error "No session at point"))
    (kill-new sid)
    (message "Copied %s" sid)))

;;;###autoload
(defun kitty-gt-claude-sessions ()
  "Display live Claude Code sessions in `*claude-sessions*'."
  (interactive)
  (let ((buf (get-buffer-create "*claude-sessions*")))
    (with-current-buffer buf
      (kitty-gt-claude-sessions-mode)
      (tabulated-list-print))
    (pop-to-buffer buf)))

(provide 'kitty-gt-claude-sessions)

;;; kitty-gt-claude-sessions.el ends here
