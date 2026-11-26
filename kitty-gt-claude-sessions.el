;;; kitty-gt-claude-sessions.el --- Buffer of live Claude Code sessions by Kitty tab  -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026  Daniel M. German <dmg@turingmachine.org>

;; Author: Daniel M. German <dmg@turingmachine.org>
;; Assisted-by: Claude:claude-opus-4-7
;; Maintainer: Daniel M. German <dmg@turingmachine.org>
;; Keywords: terminals, tools, convenience, processes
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

;; Buffer listing live Claude Code sessions returned by
;; `<kitty-gt-claude-sessions-command> agents --json'.  Each row shows
;; the session status, when it started, when it was last active (mtime
;; of the JSONL transcript), the kitty tab that hosts its process
;; (matched by PID against `kitty-gt--fetch-data'), and a toggleable
;; last column: either the session's CWD, or the last user prompt
;; parsed from the transcript at
;; `~/.claude/projects/<enc-cwd>/<sessionId>.jsonl'.  Default sort is
;; Last-active newest first.  Keys: RET focuses the kitty tab; o / O
;; visit the org-roam node whose id is `claude-<sessionId>' in this
;; window / another window; TAB shows it in another window but keeps
;; point in `*claude-sessions*'; s cycles the sort key through Last ->
;; Status -> Started -> Kitty tab -> (CWD|Prompt); t toggles CWD /
;; Prompt; r renames the tab; w copies the session UUID; g refreshes.

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'dired)
(require 'kitty-gt)

(declare-function org-roam-node-from-id "ext:org-roam-node" (id))
(declare-function org-roam-node-visit "ext:org-roam-node" (node &optional other-window force))
(declare-function magit-status "ext:magit-status" (&optional directory cache))

(defgroup kitty-gt-claude-sessions nil
  "List of live Claude Code sessions and their Kitty tabs."
  :group 'kitty-gt)

(defcustom kitty-gt-claude-sessions-command "claude"
  "Executable used to invoke the Claude Code CLI.
Called with `agents --json' to enumerate live sessions.  Override
this if you launch Claude through a wrapper script."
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

(defcustom kitty-gt-claude-sessions-auto-refresh-interval 60
  "Seconds between automatic refreshes of a `*claude-sessions*' buffer.
The refresh runs `<kitty-gt-claude-sessions-command> agents --json'
asynchronously (see `kitty-gt-claude-sessions--async-fetch') so
Emacs is not blocked while the CLI runs.  Set to nil to disable
the timer; the buffer can still be refreshed manually with `g'."
  :type '(choice (const :tag "Disabled" nil)
                 (integer :tag "Seconds"))
  :group 'kitty-gt-claude-sessions)

(defvar-local kitty-gt-claude-sessions--display-column 'cwd
  "Which content the last column of `kitty-gt-claude-sessions-mode' shows.
Either `cwd' (the session's working directory) or `prompt' (the last
user prompt extracted from the session transcript).  Buffer-local so
each list buffer can toggle independently.")

(defvar-local kitty-gt-claude-sessions--sort-cycle-idx 0
  "Buffer-local position within `kitty-gt-claude-sessions--sort-cycle'.
0 = Last (default), then Status, Started, Kitty tab, last column
\(CWD or Prompt\).  Incremented modulo 5 by
`kitty-gt-claude-sessions-sort-cycle'.")

(defvar-local kitty-gt-claude-sessions--refresh-timer nil
  "Buffer-local repeating timer that drives auto-refresh, or nil.")

(defvar-local kitty-gt-claude-sessions--async-process nil
  "Currently in-flight async fetch process for this buffer, or nil.
A non-nil value is used to drop overlapping refresh requests when the
CLI is slower than one refresh interval.")

(defvar-local kitty-gt-claude-sessions--async-cache nil
  "Single-shot cache of the last async fetch result for this buffer.
Populated by `kitty-gt-claude-sessions--async-sentinel' just before it
reprints the tabulated-list; consumed (and cleared) by
`kitty-gt-claude-sessions--entries' on the very next invocation.  When
nil, `--entries' falls back to a synchronous fetch, which is what the
manual `g' refresh path uses.")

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

(defun kitty-gt-claude-sessions--async-sentinel (proc target)
  "Sentinel for the async `agents --json' fetch.
When PROC exits successfully, parse its stdout as JSON, store it in
TARGET's buffer-local `kitty-gt-claude-sessions--async-cache', and
reprint the tabulated list so `kitty-gt-claude-sessions--entries'
picks the cached data up.  A non-zero exit or JSON parse failure is
logged to *Messages* without disturbing the current display."
  (unless (process-live-p proc)
    (let ((stdout (process-buffer proc))
          (exit   (process-exit-status proc)))
      (unwind-protect
          (when (buffer-live-p target)
            (with-current-buffer target
              (setq kitty-gt-claude-sessions--async-process nil))
            (cond
             ((not (eq exit 0))
              (message "kitty-gt-claude-sessions: %s agents --json exited %s"
                       kitty-gt-claude-sessions-command exit))
             (t
              (let* ((json-array-type 'list)
                     (json-object-type 'alist)
                     (data (condition-case err
                               (with-current-buffer stdout
                                 (goto-char (point-min))
                                 (json-read))
                             (error
                              (message "kitty-gt-claude-sessions: JSON parse failed: %s"
                                       (error-message-string err))
                              nil))))
                (when data
                  (with-current-buffer target
                    (setq kitty-gt-claude-sessions--async-cache data)
                    (let ((inhibit-read-only t))
                      (tabulated-list-print t))))))))
        (when (buffer-live-p stdout)
          (kill-buffer stdout))))))

(defun kitty-gt-claude-sessions--async-fetch (buf)
  "Launch an asynchronous `agents --json' fetch targeting BUF.
Does nothing if BUF already has a fetch in flight (overlap suppression
prevents a slow CLI from queueing behind itself)."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (unless (and kitty-gt-claude-sessions--async-process
                   (process-live-p kitty-gt-claude-sessions--async-process))
        (let* ((stdout (generate-new-buffer
                        " *kitty-gt-claude-sessions-async*"))
               (proc (condition-case err
                         (make-process
                          :name "kitty-gt-claude-sessions-fetch"
                          :buffer stdout
                          :command (list kitty-gt-claude-sessions-command
                                         "agents" "--json")
                          :noquery t
                          :connection-type 'pipe
                          :sentinel
                          (lambda (p _event)
                            (kitty-gt-claude-sessions--async-sentinel p buf)))
                       (error
                        (kill-buffer stdout)
                        (message "kitty-gt-claude-sessions: could not launch %s: %s"
                                 kitty-gt-claude-sessions-command
                                 (error-message-string err))
                        nil))))
          (setq kitty-gt-claude-sessions--async-process proc))))))

(defun kitty-gt-claude-sessions--buffer-timers (buf)
  "Return the running auto-refresh timers of BUF, from `timer-list'.
Found by their function and argument rather than the buffer-local
variable, which BUF no longer has once it is killed, and which loses
the timer when the mode is entered again in BUF."
  (seq-filter (lambda (timer)
                (and (eq (timer--function timer)
                         #'kitty-gt-claude-sessions--timer-tick)
                     (equal (timer--args timer) (list buf))))
              timer-list))

(defun kitty-gt-claude-sessions--timer-tick (buf)
  "Timer callback: kick off an async refresh for BUF if it is still live.
When BUF has been killed, cancel the timers that refresh it, this one
among them, so they do not linger."
  (if (buffer-live-p buf)
      (kitty-gt-claude-sessions--async-fetch buf)
    (mapc #'cancel-timer (kitty-gt-claude-sessions--buffer-timers buf))))

(defun kitty-gt-claude-sessions--start-timer ()
  "Arm the buffer-local auto-refresh timer, if enabled.
Reads `kitty-gt-claude-sessions-auto-refresh-interval'; a nil interval
disables the timer entirely.  Idempotent — a second call is a no-op if
a timer is already running.  A timer left running by an earlier entry
into the mode, which lost track of it, is cancelled first."
  (when (and kitty-gt-claude-sessions-auto-refresh-interval
             (null kitty-gt-claude-sessions--refresh-timer))
    (mapc #'cancel-timer
          (kitty-gt-claude-sessions--buffer-timers (current-buffer)))
    (setq kitty-gt-claude-sessions--refresh-timer
          (run-with-timer
           kitty-gt-claude-sessions-auto-refresh-interval
           kitty-gt-claude-sessions-auto-refresh-interval
           #'kitty-gt-claude-sessions--timer-tick
           (current-buffer)))))

(defun kitty-gt-claude-sessions--stop-timer ()
  "Cancel every auto-refresh timer of this buffer.
Attached to `kill-buffer-hook' locally by
`kitty-gt-claude-sessions-mode' so no timer outlives its buffer.
Every one, not only the buffer-local one: entering the mode again in
the buffer, as `kitty-gt-claude-sessions' does, forgets the timer it
had started."
  (mapc #'cancel-timer (kitty-gt-claude-sessions--buffer-timers (current-buffer)))
  (setq kitty-gt-claude-sessions--refresh-timer nil))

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
Both `/' and `.' become `-'.  For example, a leading `/some/dot.dir'
turns into `-some-dot-dir'."
  (replace-regexp-in-string "[./]" "-" cwd))

(defun kitty-gt-claude-sessions--session-log-file (cwd session-id)
  "Return the JSONL transcript file for SESSION-ID under CWD, or nil.
Returns nil if the file does not exist or is unreadable."
  (let* ((dir (expand-file-name
               (kitty-gt-claude-sessions--encode-cwd cwd)
               kitty-gt-claude-sessions-projects-dir))
         (file (expand-file-name (format "%s.jsonl" session-id) dir)))
    (and (file-readable-p file) file)))

(defun kitty-gt-claude-sessions--session-mtime (cwd session-id)
  "Return the transcript file mtime for SESSION-ID under CWD as a float, or nil.
Claude Code appends to the JSONL on every event, so file mtime is a
cheap proxy for the time of the last interaction (user prompt, model
turn, or tool call)."
  (when-let* ((file (kitty-gt-claude-sessions--session-log-file cwd session-id))
              (attrs (file-attributes file)))
    (float-time (file-attribute-modification-time attrs))))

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
        (while (and (not result) (not (bobp)))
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

(defun kitty-gt-claude-sessions--format-relative (secs)
  "Format epoch time SECS (seconds since 1970) as `NN{s,m,h,d} ago'.
Returns \"?\" when SECS is not a number."
  (if (not (numberp secs))
      "?"
    (let ((delta (- (float-time) secs)))
      (cond
       ((< delta 60)    (format "%ds ago" (round delta)))
       ((< delta 3600)  (format "%dm ago" (round (/ delta 60))))
       ((< delta 86400) (format "%dh ago" (round (/ delta 3600))))
       (t               (format "%dd ago" (round (/ delta 86400))))))))

(defun kitty-gt-claude-sessions--format-started-at (ms)
  "Format claude-sail's epoch MS (milliseconds) as a relative time string."
  (kitty-gt-claude-sessions--format-relative
   (and (numberp ms) (/ ms 1000.0))))

;; Numeric-sort helper now lives in `kitty-gt' as
;; `kitty-gt--id-numeric-sort'; see the sort keys on entry id plists.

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

(defun kitty-gt-claude-sessions--last-column-name ()
  "Return the header string for the toggleable last column."
  (if (eq kitty-gt-claude-sessions--display-column 'prompt) "Prompt" "CWD"))

(defun kitty-gt-claude-sessions--format ()
  "Return the `tabulated-list-format' vector for the current display mode.
The last column's header text tracks
`kitty-gt-claude-sessions--display-column' (CWD or Prompt).  The
Started and Last columns supply numeric sort predicates that read the
underlying epoch from each entry's id plist, so sorting does not use
the human-readable `NNm ago' strings."
  (vector '("Status"     8 t)
          '("Kind"      12 t)
          (list "Started" 10
                (kitty-gt--id-numeric-sort :started))
          (list "Last"    10
                (kitty-gt--id-numeric-sort :mtime))
          '("Kitty tab" 30 t)
          (list (kitty-gt-claude-sessions--last-column-name) 0 t)))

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
buffer-local `kitty-gt-claude-sessions--display-column'.

When the async timer has just landed a fresh result in
`kitty-gt-claude-sessions--async-cache', this function consumes and
clears that cache instead of shelling out synchronously.  When the
cache is empty (manual `g' refresh, first population), it falls back
to `kitty-gt-claude-sessions--fetch'."
  (let* ((sessions (or (prog1 kitty-gt-claude-sessions--async-cache
                         (setq kitty-gt-claude-sessions--async-cache nil))
                       (kitty-gt-claude-sessions--fetch)))
         (kitty-data (kitty-gt--fetch-data))
         (ranks (kitty-gt--mru-rank-map kitty-data))
         (rows (mapcar
                (lambda (s)
                  (let* ((sid     (alist-get 'sessionId s))
                         (pid     (alist-get 'pid s))
                         (status  (alist-get 'status s))
                         (kind    (alist-get 'kind s))
                         (started (alist-get 'startedAt s))
                         (started-secs (and (numberp started) (/ started 1000.0)))
                         (cwd     (alist-get 'cwd s))
                         (mtime   (kitty-gt-claude-sessions--session-mtime cwd sid))
                         (tab     (kitty-gt-claude-sessions--pid-to-tab pid kitty-data))
                         (tab-id  (and tab (alist-get 'id tab)))
                         (title   (or (and tab (alist-get 'title tab)) "-"))
                         (rank    (or (and tab-id (gethash tab-id ranks)) -1))
                         (face    (kitty-gt-claude-sessions--face-for-status status))
                         (paint   (lambda (str) (propertize str 'face face)))
                         (last-col (kitty-gt-claude-sessions--last-column-text cwd sid)))
                    (cons rank
                          (list (list :sid sid :pid pid
                                      :cwd cwd
                                      :started started-secs
                                      :mtime mtime)
                                (vector (kitty-gt-claude-sessions--format-status status)
                                        (funcall paint (or kind ""))
                                        (funcall paint (kitty-gt-claude-sessions--format-started-at started))
                                        (funcall paint (kitty-gt-claude-sessions--format-relative mtime))
                                        (funcall paint title)
                                        (funcall paint last-col))))))
                sessions)))
    (mapcar #'cdr (sort rows (lambda (a b) (> (car a) (car b)))))))

(defvar kitty-gt-claude-sessions-mode-map (make-sparse-keymap)
  "Keymap for `kitty-gt-claude-sessions-mode'.
Bindings are (re)applied at load time by the `let' below the defvar,
so re-evaluating this file replaces stale bindings instead of
leaving them in place.")

(let ((map kitty-gt-claude-sessions-mode-map))
  (set-keymap-parent map tabulated-list-mode-map)
  (define-key map (kbd "RET") #'kitty-gt-claude-sessions-jump)
  (define-key map (kbd "d")   #'kitty-gt-claude-sessions-dired)
  (define-key map (kbd "D")   #'kitty-gt-claude-sessions-dired-other-window)
  (define-key map (kbd "m")   #'kitty-gt-claude-sessions-magit)
  (define-key map (kbd "o")   #'kitty-gt-claude-sessions-visit-node)
  (define-key map (kbd "O")   #'kitty-gt-claude-sessions-visit-node-other-window)
  (define-key map (kbd "TAB") #'kitty-gt-claude-sessions-preview-node)
  (define-key map (kbd "r")   #'kitty-gt-claude-sessions-rename-tab)
  (define-key map (kbd "s")   #'kitty-gt-claude-sessions-sort-cycle)
  (define-key map (kbd "t")   #'kitty-gt-claude-sessions-toggle-column)
  (define-key map (kbd "w")   #'kitty-gt-claude-sessions-copy-id)
  (define-key map (kbd "q")   #'quit-window))

(define-derived-mode kitty-gt-claude-sessions-mode tabulated-list-mode
  "ClaudeSessions"
  "Major mode for listing live Claude Code sessions."
  (setq tabulated-list-format (kitty-gt-claude-sessions--format))
  (setq tabulated-list-padding 1)
  (setq tabulated-list-entries #'kitty-gt-claude-sessions--entries)
  (setq tabulated-list-sort-key (kitty-gt-claude-sessions--sort-key-for-idx 0))
  ;; Keep the columns aligned under `text-scale-mode'; see "Text
  ;; scaling of the list buffers" in kitty-gt.el.
  (kitty-gt--install-text-scaling)
  (tabulated-list-init-header)
  (add-hook 'kill-buffer-hook
            #'kitty-gt-claude-sessions--stop-timer nil t)
  (kitty-gt-claude-sessions--start-timer))

(defun kitty-gt-claude-sessions--cycle-column-names ()
  "Return the five column names participating in the sort cycle.
Order matches the rotation Last -> Status -> Started -> Kitty tab ->
<last column>.  The last entry tracks the current toggle state (CWD
or Prompt)."
  (list "Last" "Status" "Started" "Kitty tab"
        (kitty-gt-claude-sessions--last-column-name)))

(defun kitty-gt-claude-sessions--sort-key-for-idx (idx)
  "Return the `tabulated-list-sort-key' cell for cycle position IDX.
Time columns (Last, Started) flip to descending so newest activity
sits at the top; text columns sort ascending."
  (let ((name (nth idx (kitty-gt-claude-sessions--cycle-column-names))))
    (cons name (if (member name '("Last" "Started")) t nil))))

(defun kitty-gt-claude-sessions-sort-cycle ()
  "Rotate the sort key through Last -> Status -> Started -> Kitty tab -> last.
The rotation is buffer-local; the current position is remembered in
`kitty-gt-claude-sessions--sort-cycle-idx'.  `tabulated-list-init-header'
is called after switching the key so the arrow indicator moves to the
new column instead of staying on the previous one."
  (interactive)
  (setq kitty-gt-claude-sessions--sort-cycle-idx
        (mod (1+ kitty-gt-claude-sessions--sort-cycle-idx) 5))
  (let ((key (kitty-gt-claude-sessions--sort-key-for-idx
              kitty-gt-claude-sessions--sort-cycle-idx)))
    (setq tabulated-list-sort-key key)
    (tabulated-list-init-header)
    (tabulated-list-print t)
    (message "Sorting by %s%s" (car key) (if (cdr key) " (newest first)" ""))))

(defun kitty-gt-claude-sessions-toggle-column ()
  "Toggle the last column between CWD and the last user prompt.
Flips the buffer-local `kitty-gt-claude-sessions--display-column',
rebuilds the header, and reprints so per-session prompt text (parsed
from `~/.claude/projects/<enc-cwd>/<sessionId>.jsonl') appears in
place of the CWD.  Prompt lookup happens at print time so switching
back to CWD is free.  If the sort cycle is currently on the last
column, the sort key follows the rename so the arrow tracks the new
header text."
  (interactive)
  (setq kitty-gt-claude-sessions--display-column
        (if (eq kitty-gt-claude-sessions--display-column 'prompt) 'cwd 'prompt))
  (setq tabulated-list-format (kitty-gt-claude-sessions--format))
  (when (= kitty-gt-claude-sessions--sort-cycle-idx 4)
    (setq tabulated-list-sort-key
          (kitty-gt-claude-sessions--sort-key-for-idx 4)))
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
  "Return the CWD string for the row at point, or signal `user-error'.
Reads the cwd from the row id plist rather than from the displayed
vector: the last column is toggleable between CWD and Prompt, and the
Kitty-tab-title column is not the cwd, so column indexing is fragile."
  (let* ((id  (tabulated-list-get-id))
         (cwd (and id (plist-get id :cwd))))
    (unless (and cwd (not (string-empty-p cwd)))
      (user-error "No CWD for this session"))
    cwd))

(defun kitty-gt-claude-sessions-dired ()
  "Open Dired on the CWD of the session at point (in the current window)."
  (interactive)
  (dired (kitty-gt-claude-sessions--row-cwd)))

(defun kitty-gt-claude-sessions-dired-other-window ()
  "Open Dired on the CWD of the session at point in another window."
  (interactive)
  (dired-other-window (kitty-gt-claude-sessions--row-cwd)))

(defun kitty-gt-claude-sessions-magit ()
  "Open `magit-status' on the CWD of the session at point.
Magit is an optional runtime dependency: this command signals a
`user-error' when `magit-status' is not defined so the rest of the
buffer keeps working for users who do not have magit installed.
Magit itself decides how to display the status buffer (per
`magit-display-buffer-function') and whether to offer `git init'
when the CWD is not yet a git repository."
  (interactive)
  (unless (fboundp 'magit-status)
    (user-error "Magit is not loaded"))
  (magit-status (kitty-gt-claude-sessions--row-cwd)))

(defun kitty-gt-claude-sessions-copy-id ()
  "Copy the session ID at point to the kill ring."
  (interactive)
  (let ((sid (plist-get (tabulated-list-get-id) :sid)))
    (unless sid
      (user-error "No session at point"))
    (kill-new sid)
    (message "Copied %s" sid)))

(defun kitty-gt-claude-sessions--visit-org-roam-node (other-window)
  "Visit the org-roam node whose ID is `claude-<sessionId>' for the row at point.
When OTHER-WINDOW is non-nil, open in another window.
Signals a `user-error' when there is no row at point, no session id
on the row, or no org-roam node with the derived id."
  (let* ((id (tabulated-list-get-id))
         (sid (plist-get id :sid)))
    (unless sid
      (user-error "No session at point"))
    (let* ((node-id (concat "claude-" sid))
           (node (org-roam-node-from-id node-id)))
      (unless node
        (user-error "No org-roam node with id %s" node-id))
      (org-roam-node-visit node other-window))))

(defun kitty-gt-claude-sessions-visit-node ()
  "Visit the org-roam node linked to the session at point in this window.
The node id is `claude-<sessionId>'.  Signals a `user-error' when no
such node exists."
  (interactive)
  (kitty-gt-claude-sessions--visit-org-roam-node nil))

(defun kitty-gt-claude-sessions-visit-node-other-window ()
  "Visit the org-roam node linked to the session at point in another window.
See `kitty-gt-claude-sessions-visit-node' for the id lookup rule."
  (interactive)
  (kitty-gt-claude-sessions--visit-org-roam-node t))

(defun kitty-gt-claude-sessions-preview-node ()
  "Display the org-roam node for the session at point in another window.
Unlike `kitty-gt-claude-sessions-visit-node-other-window', selection
stays in `*claude-sessions*' so the next row can be previewed without
returning focus by hand.  If the node's buffer is already visible in
some window that window is reused; otherwise Emacs opens another
window per `display-buffer-alist'.  See
`kitty-gt-claude-sessions-visit-node' for the id lookup rule."
  (interactive)
  (save-selected-window
    (kitty-gt-claude-sessions--visit-org-roam-node t)))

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


;; Local Variables:
;; package-lint-main-file: "kitty-gt.el"
;; End:

;;; kitty-gt-claude-sessions.el ends here
