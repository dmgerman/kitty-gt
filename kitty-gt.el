;;; kitty-gt.el --- Remote control for the Kitty terminal emulator  -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026  Daniel M. German <dmg@turingmachine.org>

;; Author: Daniel M. German <dmg@turingmachine.org>
;; Assisted-by: Claude:claude-opus-4-7
;; Maintainer: Daniel M. German <dmg@turingmachine.org>
;; Keywords: terminals, tools, convenience
;; URL: https://github.com/dmgerman/kitty-gt
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))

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

;; kitty-gt drives a running Kitty terminal via its remote-control
;; socket.  This file locates the socket, invokes `kitty @' commands,
;; parses the JSON structure returned by `kitty @ ls' into
;; OS-window / tab / window alists, and exposes primitives for
;; focusing tabs, sending text, executing commands, and inspecting
;; the foreground processes running inside a tab.
;;
;; Companion files (loaded on demand):
;;
;;   kitty-gt-tab-manager     `M-x kitty-gt-tab-manager' opens a
;;                            tabulated-list view of every open tab
;;                            across all OS windows; RET focuses,
;;                            d / D open Dired on the tab's cwd,
;;                            r renames, s cycles the sort key.
;;   kitty-gt-claude-sessions `M-x kitty-gt-claude-sessions' opens a
;;                            view of live Claude Code sessions
;;                            keyed to the Kitty tabs that host them.
;;
;; See <https://sw.kovidgoyal.net/kitty/remote-control/> for the
;; underlying protocol.
;;
;; This file targets macOS; the tab-focus flow calls
;; `hammerspoon-application-focus' to raise the Kitty application after switching.
;; The Hammerspoon dependency is optional and gated by `fboundp'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)

;; ============================================================================
;; SHARED UTILITIES
;; ============================================================================

(defun kitty-gt--id-numeric-sort (key)
  "Return a predicate to sort a tabulated-list entries by numeric plist KEY.
KEY is a keyword stored on the entry id plist (e.g. `:mtime',
`:started', `:pid').  Missing / non-numeric values sort as -infinity,
which under ascending order puts them first and under descending
order (the FLIP setting used for time and MRU columns) puts them last.

Shared by both `kitty-gt-tab-manager' and
`kitty-gt-claude-sessions-mode'; each caller decides which id plist
keys to expose."
  (lambda (a b)
    (let ((va (or (plist-get (car a) key) most-negative-fixnum))
          (vb (or (plist-get (car b) key) most-negative-fixnum)))
      (< va vb))))

;; ============================================================================
;; CORE: Socket & Connection Management
;; ============================================================================

(defun kitty-gt--find-socket ()
  "Find the Kitty control socket.
If $KITTY_LISTEN_ON is set and the socket exists, use it.
Otherwise, scan /tmp for socket files matching kitty-[0-9]*.
Signals an error if no valid socket found."
  (let ((env-socket (getenv "KITTY_LISTEN_ON")))
    (if (and env-socket
             (file-exists-p (if (string-prefix-p "unix:" env-socket)
                                (substring env-socket 5)
                              env-socket)))
        env-socket
      (let ((sockets (directory-files "/tmp" nil "^kitty-[0-9]")))
        (if sockets
            (format "unix:/tmp/%s" (car sockets))
          (error "No Kitty socket found in /tmp; is Kitty running?"))))))

(defun kitty-gt-running-p ()
  "Return non-nil if Kitty is running and reachable via its control socket.
Scans /tmp for the socket (detects PID-based socket names like kitty-2930=).
Uses $KITTY_LISTEN_ON if set."
  (condition-case nil
      (let* ((socket (kitty-gt--find-socket))
             (status (call-process "kitty" nil nil nil
                                   "@" "--to" socket "ls")))
        (eq status 0))
    (error nil)))

(defun kitty-gt-run (args)
  "Execute a Kitty remote control command using `kitty @'.
ARGS is a list of strings, e.g.
\\='(\"focus-window\" \"--match\" \"title:vim\").

Scans /tmp to find the socket (detects PID-based socket names like kitty-2930=).
Uses $KITTY_LISTEN_ON if set.
If Kitty is not running or the socket is unavailable, signals an error.
If the command execution fails, reports the error to the user."
  (let* ((kitty-bin "kitty")
         (socket (kitty-gt--find-socket))
         (base-args (list "@" "--to" socket))
         (check-status (apply #'call-process kitty-bin nil nil nil
                              (append base-args '("ls")))))
    (unless (eq check-status 0)
      (error "Kitty is not running or unreachable at %s" socket))
    (let* ((full-args (append base-args args))
           (output-buffer (generate-new-buffer " *kitty-output*"))
           (status (apply #'call-process kitty-bin nil output-buffer nil full-args))
           (output (with-current-buffer output-buffer (buffer-string))))
      (kill-buffer output-buffer)
      (unless (eq status 0)
        (message "Kitty command failed with status %d: %s" status (string-join args " ")))
      (string-trim output))))

(declare-function hammerspoon-application-focus "ext:hammerspoon" (bundle-id))

;;;###autoload
(defun kitty-gt-focus-app ()
  "Bring Kitty forward through Hammerspoon, finding it by bundle ID.
Do nothing when hammerspoon.el is not loaded."
  (interactive)
  (when (fboundp 'hammerspoon-application-focus)
    (hammerspoon-application-focus "net.kovidgoyal.kitty")))

;; ============================================================================
;; OS WINDOW DISPLAY & SELECTION: Interactive OS window operations
;; ============================================================================

(defun kitty-gt--format-oswindow-tab-display (oswin-id tab)
  "Format display string as `OS Window OSWIN-ID - TAB title'."
  (format "OS Window %d - %s" oswin-id (alist-get 'title tab)))

(defun kitty-gt--get-oswindow-current-active-tab (oswin)
  "Get the active tab JSON data structure from the given OSWIN object.
Returns the tab object if found, nil otherwise.
Note: JSON false values are parsed as :json-false symbol, so we check
explicitly for t."
  (let ((tabs (alist-get 'tabs oswin)))
    (seq-find (lambda (tab)
                (eq t (alist-get 'is_active tab)))
              tabs)))

(defun kitty-gt--fetch-data ()
  "Fetch and parse Kitty's OS window/tab data as JSON.
Returns the parsed data or nil if Kitty is unavailable."
  (let ((json-array-type 'list)
        (json-object-type 'alist))
    (condition-case nil
        (json-read-from-string (kitty-gt-run '("ls")))
      (error nil))))

(defun kitty-gt--oswindows-with-active-tabs ()
  "Return tuples for current OS windows with their active tabs.
Each entry is (DISPLAY-STRING OSWIN-IDX OSWIN-ID ACTIVE-TAB-TITLE).
OSWIN-IDX is the 1-based position in the list (for use with
nth_os_window action).  OSWIN-ID is the internal OS window ID.
DISPLAY-STRING is `OS Window ID - Tab Title' or `OS Window ID' if no
active tab."
  (let ((kitty-data (kitty-gt--fetch-data)))
    (cl-loop for oswin in kitty-data
             for oswin-idx from 1
             for oswin-id = (alist-get 'id oswin)
             for active-tab = (kitty-gt--get-oswindow-current-active-tab oswin)
             for display-name = (if active-tab
                                    (kitty-gt--format-oswindow-tab-display oswin-id active-tab)
                                  (format "OS Window %d" oswin-id))
             collect (list display-name oswin-idx oswin-id (and active-tab (alist-get 'title active-tab))))))

;; ============================================================================
;; TAB QUERIES & FOCUS: Tab detection and focusing
;; ============================================================================

(defun kitty-gt--all-tabs-with-oswinidx ()
  "Return tuples (DISPLAY-STRING OSWIN-IDX OSWIN-ID TAB-TITLE) for all tabs.
OSWIN-IDX is the 1-based position in the OS window list (for use with
nth_os_window action).  DISPLAY-STRING is formatted as
`OS Window ID - Tab Title'."
  (let ((kitty-data (kitty-gt--fetch-data)))
    (cl-loop for oswin in kitty-data
             for oswin-idx from 1
             for oswin-id = (alist-get 'id oswin)
             nconc (mapcar (lambda (tab)
                             (list (kitty-gt--format-oswindow-tab-display oswin-id tab)
                                   oswin-idx
                                   oswin-id
                                   (alist-get 'title tab)))
                           (alist-get 'tabs oswin)))))

(defun kitty-gt--find-tabs-by-title (tab-title &optional oswindowidx)
  "Find all tabs matching TAB-TITLE.
If OSWINDOWIDX is provided, only search in that OS window.
Returns a list of (DISPLAY-STRING OSWIN-IDX OSWIN-ID TAB-TITLE) tuples."
  (let ((all-tabs (kitty-gt--all-tabs-with-oswinidx)))
    (seq-filter (lambda (entry)
                  (and (string= (nth 3 entry) tab-title)
                       (or (not oswindowidx)
                           (= (nth 1 entry) oswindowidx))))
                all-tabs)))

(defun kitty-gt--create-tab-interactively (tab-title &optional oswindowidx)
  "Create a new tab with TAB-TITLE after user confirmation.
If OSWINDOWIDX is specified, creates in that OS window.
Otherwise prompts user to select an OS window (or uses default if only
one exists).  Returns the oswin-idx where the tab was created, or nil if
cancelled."
  (when (y-or-n-p (format "Tab `%s' does not exist.  Create it? " tab-title))
    (let ((target-oswin-idx
           (if oswindowidx
               (let* ((os-windows (kitty-gt--oswindows-with-active-tabs))
                      (target-window (seq-find (lambda (opt)
                                                 (= (nth 1 opt) oswindowidx))
                                               os-windows)))
                 (unless target-window
                   (error "OS window at index %d not found" oswindowidx))
                 oswindowidx)
             (let* ((os-windows (kitty-gt--oswindows-with-active-tabs))
                    (num-windows (length os-windows)))
               (if (= num-windows 1)
                   (nth 1 (car os-windows))
                 (let* ((oswin-choice (completing-read "Create tab in which OS window: "
                                                      (mapcar #'car os-windows) nil t))
                        (chosen-oswin (seq-find (lambda (opt)
                                                  (string= (car opt) oswin-choice))
                                                os-windows)))
                   (nth 1 chosen-oswin)))))))
      (let* ((os-windows (kitty-gt--oswindows-with-active-tabs))
             (target-window (seq-find (lambda (opt)
                                        (= (nth 1 opt) target-oswin-idx))
                                      os-windows))
             (oswin-id (nth 2 target-window)))
        (kitty-gt-create-tab-in-oswindow tab-title oswin-id)
        target-oswin-idx))))

(defun kitty-gt--title-to-tabid (title &optional kitty-data)
  "Find the tab ID matching TITLE in the Kitty data.
If KITTY-DATA is provided, use it instead of fetching fresh data.
Otherwise KITTY-DATA should be the result of parsing `kitty ls' JSON output.
Returns the tab ID if found, nil otherwise."
  (let* ((data (or kitty-data (kitty-gt--fetch-data)))
         (tab (seq-find (lambda (tab)
                          (string= (alist-get 'title tab) title))
                        (seq-mapcat (lambda (oswin)
                                      (alist-get 'tabs oswin))
                                    data))))
    (when tab
      (alist-get 'id tab))))

(defun kitty-gt--get-tab-by-id (tabid &optional kitty-data)
  "Find a tab by TABID in the Kitty data.
If KITTY-DATA is provided, use it instead of fetching fresh data.
Otherwise KITTY-DATA should be the result of parsing `kitty ls' JSON output.
Returns the tab object if found, nil otherwise."
  (let ((data (or kitty-data (kitty-gt--fetch-data))))
    (seq-find (lambda (tab)
                (= (alist-get 'id tab) tabid))
              (seq-mapcat (lambda (oswin)
                            (alist-get 'tabs oswin))
                          data))))

(defun kitty-gt-focus-tab-by-id (tabid)
  "Focus the Kitty tab identified by TABID and switch to the app.
Uses `--match id:N', which is the primitive both `focus-tab' and
`set-tab-title' rely on to avoid kitty's title matcher (see
`kitty-gt-focus-tab-by-title')."
  (kitty-gt-run (list "focus-tab" "--match" (format "id:%d" tabid)))
  (kitty-gt-focus-app))

(defun kitty-gt-focus-tab-by-title (tab-title)
  "Focus a Kitty tab by its TAB-TITLE and switch to the app.
Resolves the title to a tab id and delegates to
`kitty-gt-focus-tab-by-id'.  We match on id rather than title because
kitty's title matcher treats spaces as Boolean operators, breaking any
title with whitespace.
Signals a `user-error' if no tab with TAB-TITLE exists."
  (let ((tabid (kitty-gt--title-to-tabid tab-title)))
    (unless tabid
      (user-error "No Kitty tab titled %S" tab-title))
    (kitty-gt-focus-tab-by-id tabid)))

(defun kitty-gt-rename-tab-by-id (tabid new-title)
  "Rename the Kitty tab identified by TABID to NEW-TITLE.
Uses kitty's `set-tab-title' with `--match id:N', which sidesteps
kitty's title matcher (see `kitty-gt-focus-tab-by-title').

Once a tab is renamed via `set-tab-title', kitty treats its title as
user-set and stops honouring subsequent OSC title escape codes from the
running program (e.g. the animated spinner glyphs some CLIs emit).
This is by design."
  (kitty-gt-run (list "set-tab-title"
                      "--match" (format "id:%d" tabid)
                      new-title)))

(defun kitty-gt--mru-rank-map (kitty-data)
  "Return a hash-table mapping kitty tab-id to an integer MRU rank.
Higher rank = more recently active.  Ranks combine each OS window's
`active_tab_history' (later positions in the list are more recent,
because kitty appends a tab to the history when it loses focus) with
the currently-active tabs (`is_active' t) placed above the history
entries.

KITTY-DATA is the result of `kitty-gt--fetch-data'."
  (let ((ranks (make-hash-table :test 'eql))
        (counter 0))
    (dolist (oswin kitty-data)
      (dolist (tid (alist-get 'active_tab_history oswin))
        (puthash tid (cl-incf counter) ranks))
      (dolist (tab (alist-get 'tabs oswin))
        (when (eq (alist-get 'is_active tab) t)
          (puthash (alist-get 'id tab) (cl-incf counter) ranks))))
    ranks))

;; ============================================================================
;; OS WINDOW OPERATIONS: User-facing OS window commands
;; ============================================================================

;;;###autoload
(defun kitty-gt-switch-to-oswinidx (oswin-idx)
  "Switch to the Kitty OS window at 1-based OSWIN-IDX and focus the app.
Uses the Kitty command `nth_os_window' to focus the OS window by its
position in the list.  Signals an error if Kitty is not running."
  (interactive
   (list (read-number "OS Window index (1-based): ")))
  (kitty-gt-run (list "action" "nth_os_window" (format "%d" oswin-idx)))
  (sleep-for 0.1)
  (kitty-gt-focus-app)
  (message "Switched to Kitty OS window at index: %d" oswin-idx))

(defun kitty-gt--launch-tab (title &optional additional-args cwd)
  "Launch a new tab with the given TITLE.
If ADDITIONAL-ARGS is provided, append them to the launch command.
If CWD is a non-empty string, start the tab in that directory."
  (let ((args (append (list "launch" "--type=tab" "--tab-title" title)
                      (when (and cwd (stringp cwd) (not (string-empty-p cwd)))
                        (list "--cwd" (expand-file-name cwd)))
                      additional-args)))
    (kitty-gt-run args)))

(defun kitty-gt--find-window-by-id (window-id &optional kitty-data)
  "Find an OS window by WINDOW-ID in the Kitty data.
If KITTY-DATA is provided, use it instead of fetching fresh data.
Otherwise KITTY-DATA should be the result of parsing `kitty ls' JSON output.
Returns the OS window object if found, nil otherwise."
  (let ((data (or kitty-data (kitty-gt--fetch-data))))
    (seq-find (lambda (oswin)
                (= (alist-get 'id oswin) window-id))
              data)))

(defun kitty-gt--select-window-interactive (kitty-data)
  "Prompt user to select an OS window from KITTY-DATA.
Uses display format `OS Window ID - Active Tab Title'.
Returns the selected OS window object, or nil if cancelled/invalid."
  (let* ((os-window-options (kitty-gt--oswindows-with-active-tabs))
         (choice (completing-read "Create tab in which OS window: "
                                  (mapcar #'car os-window-options) nil t))
         (chosen-option (seq-find (lambda (opt)
                                    (string= (car opt) choice))
                                  os-window-options)))
    (and chosen-option
         (seq-find (lambda (oswin)
                     (= (alist-get 'id oswin) (nth 2 chosen-option)))
                   kitty-data))))

(defun kitty-gt--oswinid-to-oswinidx (oswin-id)
  "Convert an OS window ID (OSWIN-ID) to its 1-based position (oswin-idx).
Returns nil if not found."
  (let ((options (kitty-gt--oswindows-with-active-tabs)))
    (nth 1 (seq-find (lambda (opt)
                       (= (nth 2 opt) oswin-id))
                     options))))

(defun kitty-gt--select-oswindow (kitty-data &optional provided-os-window-id)
  "Select an OS window from KITTY-DATA.
If PROVIDED-OS-WINDOW-ID is given, verify it exists and use it.
If only one OS window exists, use it.
Otherwise, prompt the user to choose an OS window.
Signals user-error if selection fails."
  (cond
   ((not kitty-data)
    (error "No Kitty OS windows found"))
   (provided-os-window-id
    (let ((found (kitty-gt--find-window-by-id provided-os-window-id kitty-data)))
      (unless found
        (user-error "OS window with ID %d not found.  Available OS windows: %s"
                    provided-os-window-id
                    (string-join (mapcar (lambda (w)
                                           (format "%d" (alist-get 'id w)))
                                         kitty-data)
                                 ", ")))
      found))
   ((= 1 (length kitty-data))
    (car kitty-data))
   (t
    (let ((selected (kitty-gt--select-window-interactive kitty-data)))
      (unless selected
        (user-error "Invalid OS window selected"))
      selected))))

;; ============================================================================
;; TAB OPERATIONS: Creating and navigating tabs
;; ============================================================================

(defun kitty-gt-create-tab-in-oswindow (title &optional provided-os-window-id cwd)
  "Create a new Kitty tab with TITLE in the appropriate OS window.
Displays OS windows as `OS Window ID - Active Tab Title' for clarity.
If PROVIDED-OS-WINDOW-ID is given, verify it exists and use it.
If it doesn't exist, signal an error with available OS window IDs.
If only one OS window exists, use it.
Otherwise, prompt the user to choose an OS window.
If CWD is a non-empty string, start the tab in that directory.
Returns the OS window ID where the tab was created."
  (let* ((kitty-data (kitty-gt--fetch-data))
         (oswin (kitty-gt--select-oswindow kitty-data provided-os-window-id))
         (os-window-id (alist-get 'id oswin))
         (oswin-idx (kitty-gt--oswinid-to-oswinidx os-window-id)))
    (kitty-gt-switch-to-oswinidx oswin-idx)
    (kitty-gt--launch-tab title nil cwd)
    (kitty-gt-focus-app)
    (message "Created new Kitty tab `%s' in OS window %d" title os-window-id)
    os-window-id))

;;;###autoload
(defun kitty-gt-new-tab (title &optional cwd)
  "Create a new tab in Kitty with the given TITLE.
If CWD is a non-empty string, start the tab in that directory.
If multiple OS windows exist, prompt which one to create it in.
Interactively, prompt for both TITLE and CWD; CWD defaults to the
current buffer's `default-directory', or the user's home directory
if none is set."
  (interactive
   (let* ((buf-dir (or default-directory
                       (expand-file-name "~")))
          (title (read-string "Tab title: "))
          (dir (read-directory-name "Tab directory: " buf-dir buf-dir)))
     (list title dir)))
  (kitty-gt-create-tab-in-oswindow title nil cwd))

;;;###autoload
(defun kitty-gt-new-oswindow (&optional tab-title)
  "Create a new OS window in Kitty.
If TAB-TITLE is provided, the first tab will be created with that title."
  (interactive "sTab title (optional): ")
  (let ((args (append (list "launch" "--type=os-window")
                      (when (and tab-title (not (string-empty-p tab-title)))
                        (list "--tab-title" tab-title)))))
    (kitty-gt-run args))
  (kitty-gt-focus-app)
  (if (and tab-title (not (string-empty-p tab-title)))
      (message "Created new Kitty OS window with tab `%s'" tab-title)
    (message "Created new Kitty OS window")))

(defun kitty-gt-switch-to-tab (tab-title &optional oswindowidx)
  "Switch to a Kitty tab by TAB-TITLE.
If OSWINDOWIDX is provided, search only in that OS window (1-based
index).  Signals an error if:
- Multiple tabs with the same title exist
- Tab exists in a different OS window than specified

If the tab does not exist, asks for confirmation before creating it.
When creating: if OSWINDOWIDX specified, creates in that window;
otherwise prompts for OS window selection."
  (let* ((matching-tabs-in-scope (kitty-gt--find-tabs-by-title tab-title oswindowidx))
         (matching-tabs-globally (kitty-gt--find-tabs-by-title tab-title nil))
         (num-matches-in-scope (length matching-tabs-in-scope))
         (num-matches-global (length matching-tabs-globally)))
    (cond
     ((= num-matches-in-scope 1)
      (let* ((entry (car matching-tabs-in-scope))
             (oswin-idx (nth 1 entry)))
        (kitty-gt-switch-to-oswinidx oswin-idx)
        (kitty-gt-focus-tab-by-title tab-title)
        (message "Switched to tab: %s" tab-title)))

     ((> num-matches-in-scope 1)
      (error "Multiple tabs with title `%s' found" tab-title))

     (t
      (cond
       ((and oswindowidx (> num-matches-global 0))
        (let ((other-oswin-idx (nth 1 (car matching-tabs-globally))))
          (error "Tab `%s' exists in OS window %d, not in OS window %d"
                 tab-title other-oswin-idx oswindowidx)))

       ((> num-matches-global 1)
        (error "Multiple tabs with title `%s' found" tab-title))

       (t
        (let ((created-oswin-idx (kitty-gt--create-tab-interactively tab-title oswindowidx)))
          (when created-oswin-idx
            (kitty-gt-switch-to-oswinidx created-oswin-idx)
            (kitty-gt-focus-tab-by-title tab-title)
            (message "Created and switched to tab: %s" tab-title)))))))))

;;;###autoload
(defun kitty-gt-go (&optional tab-title)
  "Switch to a Kitty tab.
When TAB-TITLE is non-nil, switch to that tab directly and signal a
`user-error' if no such tab exists (the create-tab flow is suppressed
for programmatic callers).
Otherwise prompt interactively; tabs are displayed as
`OS Window ID - Tab Title'.  The user may select an existing tab or
type a new name; if the tab does not exist, offers to create it in a
selected OS window."
  (interactive)
  (if tab-title
      (progn
        (unless (kitty-gt--find-tabs-by-title tab-title)
          (user-error "No Kitty tab titled %S" tab-title))
        (kitty-gt-switch-to-tab tab-title))
    (let* ((tabs-with-os-windows (kitty-gt--all-tabs-with-oswinidx))
           (tab-strings (mapcar #'car tabs-with-os-windows))
           (selected (completing-read "Switch to Kitty tab: "
                                      tab-strings nil nil))
           (selected-entry (seq-find (lambda (entry)
                                       (string= (car entry) selected))
                                     tabs-with-os-windows)))
      (unless (and selected (not (string-empty-p selected)))
        (user-error "No tab selected"))
      (kitty-gt-switch-to-tab (if selected-entry
                                  (nth 3 selected-entry)
                                selected)))))

;;;###autoload
(defun kitty-gt-switch-to-oswindow (&optional os-window-id)
  "Interactively switch to a Kitty OS window.
If OS-WINDOW-ID is provided, switch directly to that OS window.
Displays the active tab name for each OS window (e.g., `OS Window 42
- forEmacs Tab').  Switches to the currently active tab in that OS
window."
  (interactive)
  (let* ((os-window-choices (kitty-gt--oswindows-with-active-tabs))
         (selected-choice (or os-window-id
                              (completing-read "Switch to Kitty OS window: "
                                               (mapcar #'car os-window-choices) nil t)))
         (target-tuple (if os-window-id
                           (seq-find (lambda (opt)
                                       (= (nth 2 opt) os-window-id))
                                     os-window-choices)
                         (seq-find (lambda (opt)
                                     (string= (car opt) selected-choice))
                                   os-window-choices)))
         (oswin-idx (and target-tuple (nth 1 target-tuple))))
    (unless oswin-idx
      (user-error "No OS window selected"))
    (kitty-gt-switch-to-oswinidx oswin-idx)
    (message "Switched to OS window at index: %d" oswin-idx)))

(defun kitty-gt--get-tab-first-window (kitty-data tab-title)
  "Get the first window object from a Kitty tab matching TAB-TITLE.
KITTY-DATA should be the result from `kitty-gt--fetch-data'.
Defaults to the tab titled \"forEmacs\".
Returns the window object if found, nil otherwise."
  (let ((target (or tab-title "forEmacs")))
    (let* ((tabid (kitty-gt--title-to-tabid target kitty-data))
           (tab (and tabid (kitty-gt--get-tab-by-id tabid kitty-data))))
      (and tab (seq-first (alist-get 'windows tab))))))

(defun kitty-gt-cmdline-in-tab (&optional tab-title)
  "Return the cmdline array running in the first window of a Kitty tab.
Looks up the tab whose title matches TAB-TITLE.
Defaults to the tab titled \"forEmacs\".
Returns nil if not found or if Kitty is not running."
  (let* ((kitty-data (kitty-gt--fetch-data))
         (window (and kitty-data (kitty-gt--get-tab-first-window kitty-data tab-title))))
    (and window (alist-get 'cmdline window))))

(defun kitty-gt-foreground-processes-in-tab (&optional tab-title)
  "Return foreground-process JSON for the first window of a Kitty tab.
Looks up the tab whose title matches TAB-TITLE.
Defaults to the tab titled \"forEmacs\".
The returned object contains a list of `cmdline', `cwd', and `pid' fields.
Returns nil if not found or if Kitty is not running."
  (let* ((kitty-data (kitty-gt--fetch-data))
         (window (and kitty-data (kitty-gt--get-tab-first-window kitty-data tab-title)))
         (foreground-processes (and window (alist-get 'foreground_processes window))))
    foreground-processes))

(defun kitty-gt-send-text-to-tabid (tabid text)
  "Send TEXT to the Kitty tab with the given TABID.
If TABID is nil, send to the currently focused tab.
Otherwise TABID should be a numeric tab ID.
TEXT is the string to send to the tab.
Uses Kitty's remote control interface:
`kitty @ send-text [--match-tab id:<tabid>] <text>'."
  (let ((args (append (list "send-text")
                      (when tabid (list "--match-tab" (format "id:%d" tabid)))
                      (list text))))
    (kitty-gt-run args)))

(defun kitty-gt-tab-is-active-p (tabid &optional kitty-data)
  "Check if the Kitty tab with the given TABID is active.
If KITTY-DATA is provided, use it instead of fetching fresh data.
Returns t if the tab is active, nil otherwise.
Note: JSON false values are parsed as :json-false symbol, so we check
explicitly for t."
  (let* ((data (or kitty-data (kitty-gt--fetch-data)))
         (tab (and data (kitty-gt--get-tab-by-id tabid data))))
    (and tab (eq t (alist-get 'is_active tab)))))

(defun kitty-gt-execute-in-tabid (tabid command-list &optional _kitty-data)
  "Execute a command in the Kitty tab with the given TABID.
COMMAND-LIST is a list of strings (command and its parameters)."
  (let ((command-text (concat (string-join command-list " ") "\n")))
    (kitty-gt-send-text-to-tabid tabid command-text)))

(defun kitty-gt-execute-in-tab (title command-list)
  "Execute a command in the Kitty tab with the given TITLE.
COMMAND-LIST is a list of strings (command and its parameters).
Finds the tab by title, executes the command, and focuses the app.
Signals an error if the tab title does not exist."
  (let* ((kitty-data (kitty-gt--fetch-data))
         (tabid (kitty-gt--title-to-tabid title kitty-data)))
    (unless tabid
      (error "Tab with title `%s' not found" title))
    (kitty-gt-execute-in-tabid tabid command-list kitty-data)
    (kitty-gt-focus-app)))

(defun kitty-gt-process-in-tabid-p (tabid process-name &optional kitty-data)
  "Check if PROCESS-NAME is running in the Kitty tab TABID.
PROCESS-NAME is the executable name to check for (e.g., \"autossh\").
If KITTY-DATA is provided, use it instead of fetching fresh data.
Returns t if the process is found, nil otherwise."
  (let* ((data (or kitty-data (kitty-gt--fetch-data)))
         (tab (and data (kitty-gt--get-tab-by-id tabid data)))
         (window (and tab (seq-first (alist-get 'windows tab))))
         (processes (and window (alist-get 'foreground_processes window))))
    (seq-some (lambda (proc)
                (string= (car (alist-get 'cmdline proc)) process-name))
              processes)))

;; ============================================================================
;; Text scaling of the list buffers
;; ============================================================================

;; `tabulated-list' lines its columns up with `(space :align-to N)'
;; display specs, in the header line and in every row.  N counts the
;; frame's canonical character width, which `text-scale-mode' does not
;; change: the text grows but the column stops stay where they were.
;; A cell that then runs past the next stop pushes the rest of its row
;; to the right, and since cells differ in length every row ends up
;; shifted by a different amount.  A face-relative unit such as
;; `(N . default)' does not help, as it is not measured in characters
;; of the scaled font.  So each stop is multiplied by the ratio of the
;; buffer's character width to the frame's, keeping the unscaled stop
;; in a text property of its own so that rescaling always starts from
;; the original.
;;
;; The code lives here so that both `kitty-gt-tab-manager-mode' and
;; `kitty-gt-claude-sessions-mode' can use it without either file
;; requiring the other; each mode calls
;; `kitty-gt--install-text-scaling' from its body.

(defconst kitty-gt--scaled-modes
  '(kitty-gt-tab-manager-mode kitty-gt-claude-sessions-mode)
  "Major modes whose column stops follow the text scale.")

(defun kitty-gt--scale-ratio ()
  "Return the current buffer's character width over the frame's."
  (/ (float (default-font-width)) (frame-char-width)))

(defun kitty-gt--align-stop (spec)
  "Return the unscaled column stop of the display SPEC, or nil.
Rows carry `(space :align-to N)'; the header line carries
`(space :align-to (+ OFFSET N))', OFFSET being the line-number
indent, which needs no scaling."
  (when (eq (car-safe spec) 'space)
    (let ((stop (plist-get (cdr spec) :align-to)))
      (cond ((numberp stop) stop)
            ((and (eq (car-safe stop) '+) (numberp (nth 2 stop)))
             (nth 2 stop))))))

(defun kitty-gt--scaled-spec (spec base ratio)
  "Return the display SPEC with its column stop set to BASE times RATIO."
  (let ((stop (plist-get (cdr spec) :align-to)))
    `(space :align-to ,(if (numberp stop)
                           (* base ratio)
                         `(+ ,(nth 1 stop) ,(* base ratio))))))

(defun kitty-gt--scale-stops (object ratio)
  "Scale every column stop in OBJECT by RATIO.
OBJECT is a string, or nil for the current buffer."
  (let ((end (if object (length object) (point-max))))
    (cl-loop
     for pos = (if object 0 (point-min))
     then (next-single-property-change pos 'display object end)
     while (< pos end)
     do (let* ((spec (get-text-property pos 'display object))
               (base (or (get-text-property pos 'kitty-gt-stop object)
                         (kitty-gt--align-stop spec))))
          (when (and base (kitty-gt--align-stop spec))
            (add-text-properties
             pos (next-single-property-change pos 'display object end)
             (list 'display (kitty-gt--scaled-spec spec base ratio)
                   'kitty-gt-stop base)
             object))))))

(defun kitty-gt--rescale (&rest _)
  "Scale the column stops of the rows and the header to the text scale.
Run from `text-scale-mode-hook', and after `tabulated-list-print'
and `tabulated-list-init-header', which lay the stops out afresh.
A no-op in buffers not derived from a mode in
`kitty-gt--scaled-modes'."
  (when (derived-mode-p kitty-gt--scaled-modes)
    (let ((ratio (kitty-gt--scale-ratio))
          (inhibit-read-only t))
      (with-silent-modifications
        (kitty-gt--scale-stops nil ratio))
      (when (consp header-line-format)
        (seq-each (lambda (part)
                    (when (stringp part)
                      (kitty-gt--scale-stops part ratio)))
                  header-line-format)
        (force-mode-line-update)))))

(defun kitty-gt--install-text-scaling ()
  "Keep the current list buffer's columns aligned under `text-scale-mode'.
Called from the body of each mode in `kitty-gt--scaled-modes'
rather than at load time, so that loading the package changes
nothing outside it.  Adding the same advice again is a no-op, and
`kitty-gt--rescale' acts only in buffers of those modes."
  (advice-add 'tabulated-list-print :after #'kitty-gt--rescale)
  (advice-add 'tabulated-list-init-header :after #'kitty-gt--rescale)
  (add-hook 'text-scale-mode-hook #'kitty-gt--rescale nil t))

(defun kitty-gt-unload-function ()
  "Remove the text-scaling advice, for `unload-feature'.
Return nil so the rest of the unloading proceeds as usual."
  (advice-remove 'tabulated-list-print #'kitty-gt--rescale)
  (advice-remove 'tabulated-list-init-header #'kitty-gt--rescale)
  nil)

(provide 'kitty-gt)

;;; kitty-gt.el ends here
