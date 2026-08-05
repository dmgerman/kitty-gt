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
;; process (matched by PID against `kitty-gt--fetch-data'), and a
;; toggleable last column: either the session's CWD, or the last user
;; prompt parsed from the JSONL transcript at
;; `~/.claude/projects/<enc-cwd>/<sessionId>.jsonl'.  RET switches the
;; focused kitty window to that tab via `kitty-gt-focus-tab-by-id';
;; t toggles CWD / Prompt; r renames the tab; w copies the session
;; UUID; g refreshes.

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

(defcustom kitty-gt-claude-sessions-projects-dir "~/.claude/projects"
  "Directory under which Claude Code stores per-project session transcripts.
Each subdirectory is a cwd with `/' and `.' replaced by `-';
each file is `<sessionId>.jsonl'."
  :type 'directory
  :group 'kitty-gt-claude-sessions)

(defcustom kitty-gt-claude-sessions-prompt-max-length 100
  "Maximum number of characters shown when the Prompt column is active.
Longer prompts are truncated with a trailing ellipsis."
  :type 'integer
  :group 'kitty-gt-claude-sessions)

(defvar-local kitty-gt-claude-sessions--display-column 'cwd
  "Which content the last column of `kitty-gt-claude-sessions-mode' shows.
Either `cwd' (the session's working directory) or `prompt' (the last
user prompt extracted from the session transcript).  Buffer-local so
each list buffer can toggle independently.")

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

(defun kitty-gt-claude-sessions--encode-cwd (cwd)
  "Encode CWD the way Claude Code names its per-project directory.
Both `/' and `.' become `-'.  A leading `/Users/dmg/.emacs.d' turns
into `-Users-dmg--emacs-d'."
  (replace-regexp-in-string "[./]" "-" cwd))

(defun kitty-gt-claude-sessions--session-log-file (cwd session-id)
  "Return the JSONL transcript file for SESSION-ID under CWD, or nil.
Returns nil if the file does not exist or is unreadable."
  (let* ((dir (expand-file-name
               (kitty-gt-claude-sessions--encode-cwd cwd)
               kitty-gt-claude-sessions-projects-dir))
         (file (expand-file-name (format "%s.jsonl" session-id) dir)))
    (and (file-readable-p file) file)))

(defun kitty-gt-claude-sessions--strip-injections (text)
  "Remove hook / reminder blocks from TEXT.
Strips `<system-reminder>...</system-reminder>' and
`<user-prompt-submit-hook>...</user-prompt-submit-hook>' spans."
  (replace-regexp-in-string
   "<\\(system-reminder\\|user-prompt-submit-hook\\|command-\\(?:name\\|message\\|args\\)\\)>\\(?:.\\|\n\\)*?</\\1>"
   "" text))

(defun kitty-gt-claude-sessions--content-text (content)
  "Extract user-typed plain text from CONTENT, a Claude message body.
CONTENT is either a string (early Claude Code format) or a list of
content blocks.  Returns the concatenated text of every `text' block;
ignores `tool_result', `tool_use', `image', and similar blocks.
Returns an empty string when no text is present."
  (cond
   ((stringp content) content)
   ((listp content)
    (mapconcat (lambda (block)
                 (if (and (listp block)
                          (equal (alist-get 'type block) "text"))
                     (or (alist-get 'text block) "")
                   ""))
               content
               ""))
   (t "")))

(defun kitty-gt-claude-sessions--parse-user-line (line)
  "Return the cleaned user text of JSONL LINE, or nil if not a user prompt.
Skips lines that are not JSON, not `type: \"user\"', or whose visible
text is empty after stripping tool_result blocks and hook / reminder
injections."
  (when (and (stringp line)
             (not (string-empty-p line))
             (eq (aref line 0) ?{))
    (condition-case nil
        (let* ((json-array-type 'list)
               (json-object-type 'alist)
               (obj (json-read-from-string line)))
          (when (equal (alist-get 'type obj) "user")
            (let* ((msg     (alist-get 'message obj))
                   (content (and msg (alist-get 'content msg)))
                   (text    (kitty-gt-claude-sessions--content-text content))
                   (clean   (string-trim
                             (kitty-gt-claude-sessions--strip-injections text))))
              (and (not (string-empty-p clean)) clean))))
      (error nil))))

(defun kitty-gt-claude-sessions--last-prompt (cwd session-id)
  "Return the last user prompt for SESSION-ID under CWD, or nil.
Walks the session's JSONL transcript backwards line-by-line and stops
at the first line that yields non-empty user-typed text (per
`kitty-gt-claude-sessions--parse-user-line').  Uses `insert-file-contents'
because Emacs handles this faster than shell-out for typical
transcripts."
  (when-let* ((file (kitty-gt-claude-sessions--session-log-file cwd session-id)))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-max))
      (let (result)
        (while (and (not result) (> (point) (point-min)))
          (forward-line -1)
          (let ((line (buffer-substring-no-properties
                       (point) (line-end-position))))
            (setq result (kitty-gt-claude-sessions--parse-user-line line))))
        result))))

(defun kitty-gt-claude-sessions--format-prompt (prompt)
  "Return PROMPT collapsed to one line and truncated to the configured length.
Whitespace and newlines collapse to single spaces; overflow past
`kitty-gt-claude-sessions-prompt-max-length' is replaced with a
trailing `...' (three characters, ASCII, so column width accounting
stays predictable)."
  (let* ((max kitty-gt-claude-sessions-prompt-max-length)
         (one-line (replace-regexp-in-string
                    "[[:space:]\n\r]+" " "
                    (string-trim prompt))))
    (if (> (length one-line) max)
        (concat (substring one-line 0 (max 0 (- max 3))) "...")
      one-line)))

(defun kitty-gt-claude-sessions--face-for-status (status)
  "Return the vanilla Emacs face that best conveys STATUS.
Uses built-in faces (`shadow', `warning', `error', `success',
`font-lock-comment-face') so the appearance follows whatever theme is
active without needing per-package colour customisation."
  (pcase status
    ("idle"      'shadow)
    ("busy"      'warning)
    ("waiting"   'error)
    ("completed" 'success)
    ("done"      'success)
    ("error"     'error)
    ("failed"    'error)
    ("queued"    'font-lock-comment-face)
    ("pending"   'font-lock-comment-face)
    (_           'default)))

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

(defun kitty-gt-claude-sessions--last-column-text (cwd sid)
  "Return the string shown in the toggleable last column for a session.
Selects between CWD and the last user prompt (extracted from the
transcript for SID under CWD) according to the buffer-local
`kitty-gt-claude-sessions--display-column'.  Returns \"\" if either
piece is unavailable."
  (pcase kitty-gt-claude-sessions--display-column
    ('prompt (or (and cwd sid
                      (let ((p (kitty-gt-claude-sessions--last-prompt cwd sid)))
                        (and p (kitty-gt-claude-sessions--format-prompt p))))
                 ""))
    (_       (or cwd ""))))

(defun kitty-gt-claude-sessions--format ()
  "Return the `tabulated-list-format' vector for the current display mode.
The last column's header text tracks
`kitty-gt-claude-sessions--display-column' (CWD or Prompt)."
  (vector '("Status"     8 t)
          '("Kind"      12 t)
          '("Started"   10 t)
          '("Kitty tab" 30 t)
          (list (if (eq kitty-gt-claude-sessions--display-column 'prompt)
                    "Prompt"
                  "CWD")
                0 t)))

(defun kitty-gt-claude-sessions--entries ()
  "Build tabulated-list entries for `kitty-gt-claude-sessions-mode'.
Row id is a plist (:sid SID :pid PID) so
`kitty-gt-claude-sessions-jump' can re-resolve the tab title at RET
time via the stable PID (kitty tab titles for active claude sessions
change every few seconds as the spinner glyph cycles).
Rows are ordered by kitty MRU: currently-active tab first, then by
`active_tab_history' (most recent first).  Sessions whose PID does not
match any kitty tab sink to the bottom.  The last column shows the
CWD or the last user prompt from the transcript, depending on the
buffer-local `kitty-gt-claude-sessions--display-column'."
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
                         (paint   (lambda (str) (propertize str 'face face)))
                         (last    (kitty-gt-claude-sessions--last-column-text cwd sid)))
                    (cons rank
                          (list (list :sid sid :pid pid)
                                (vector (kitty-gt-claude-sessions--format-status status)
                                        (funcall paint (or kind ""))
                                        (funcall paint (kitty-gt-claude-sessions--format-started-at started))
                                        (funcall paint title)
                                        (funcall paint last))))))
                sessions)))
    (mapcar #'cdr (sort rows (lambda (a b) (> (car a) (car b)))))))

(defvar kitty-gt-claude-sessions-mode-map (make-sparse-keymap)
  "Keymap for `kitty-gt-claude-sessions-mode'.
Bindings are (re)applied at load time by unconditional `define-key'
calls below the defvar, so re-evaluating this file replaces stale
bindings instead of leaving them in place.")

(set-keymap-parent kitty-gt-claude-sessions-mode-map tabulated-list-mode-map)
(define-key kitty-gt-claude-sessions-mode-map (kbd "RET") #'kitty-gt-claude-sessions-jump)
(define-key kitty-gt-claude-sessions-mode-map (kbd "d")   #'kitty-gt-claude-sessions-dired)
(define-key kitty-gt-claude-sessions-mode-map (kbd "D")   #'kitty-gt-claude-sessions-dired-other-window)
(define-key kitty-gt-claude-sessions-mode-map (kbd "r")   #'kitty-gt-claude-sessions-rename-tab)
(define-key kitty-gt-claude-sessions-mode-map (kbd "t")   #'kitty-gt-claude-sessions-toggle-column)
(define-key kitty-gt-claude-sessions-mode-map (kbd "w")   #'kitty-gt-claude-sessions-copy-id)
(define-key kitty-gt-claude-sessions-mode-map (kbd "q")   #'quit-window)

(define-derived-mode kitty-gt-claude-sessions-mode tabulated-list-mode
  "ClaudeSessions"
  "Major mode for listing live Claude Code sessions."
  (setq tabulated-list-format (kitty-gt-claude-sessions--format))
  (setq tabulated-list-padding 1)
  (setq tabulated-list-entries #'kitty-gt-claude-sessions--entries)
  (tabulated-list-init-header))

(defun kitty-gt-claude-sessions-toggle-column ()
  "Toggle the last column between CWD and the last user prompt.
Flips the buffer-local `kitty-gt-claude-sessions--display-column',
rebuilds the header, and reprints so per-session prompt text (parsed
from `~/.claude/projects/<enc-cwd>/<sessionId>.jsonl') appears in
place of the CWD.  Prompt lookup happens at print time so switching
back to CWD is free."
  (interactive)
  (setq kitty-gt-claude-sessions--display-column
        (if (eq kitty-gt-claude-sessions--display-column 'prompt) 'cwd 'prompt))
  (setq tabulated-list-format (kitty-gt-claude-sessions--format))
  (tabulated-list-init-header)
  (tabulated-list-print t)
  (message "kitty-gt-claude-sessions: showing %s"
           kitty-gt-claude-sessions--display-column))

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
