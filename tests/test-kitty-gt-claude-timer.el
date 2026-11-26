;;; test-kitty-gt-claude-timer.el --- Tests for the Claude sessions timer  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The auto-refresh timer of `kitty-gt-claude-sessions-mode' must not
;; outlive its buffer, nor signal "Selecting deleted buffer" when it
;; fires after the buffer was killed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'kitty-gt-test-helper)
(require 'kitty-gt-claude-sessions)

(defmacro kitty-gt-test-with-session-buffer (&rest body)
  "Run BODY in a fresh buffer, as `buf', cancelling its timers afterwards."
  (declare (indent 0))
  `(let ((buf (generate-new-buffer " *kitty-gt-test-sessions*"))
         (kitty-gt-claude-sessions-auto-refresh-interval 3600))
     (unwind-protect
         (with-current-buffer buf ,@body)
       (mapc #'cancel-timer (kitty-gt-claude-sessions--buffer-timers buf))
       (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest kitty-gt-test-claude-timer-tick-on-a-killed-buffer ()
  "A tick for a killed buffer cancels its timer without an error."
  (kitty-gt-test-with-session-buffer
    (kitty-gt-claude-sessions--start-timer)
    (should (= (length (kitty-gt-claude-sessions--buffer-timers buf)) 1))
    (kill-buffer buf)
    (kitty-gt-claude-sessions--timer-tick buf)
    (should-not (kitty-gt-claude-sessions--buffer-timers buf))))

(ert-deftest kitty-gt-test-claude-timer-no-orphan-on-reentry ()
  "Entering the mode again does not leave the earlier timer running."
  (kitty-gt-test-with-session-buffer
    (kitty-gt-claude-sessions--start-timer)
    ;; What `kill-all-local-variables' does when the mode is entered again
    (setq kitty-gt-claude-sessions--refresh-timer nil)
    (kitty-gt-claude-sessions--start-timer)
    (should (= (length (kitty-gt-claude-sessions--buffer-timers buf)) 1))))

(ert-deftest kitty-gt-test-claude-timer-start-is-idempotent ()
  "A second start while the timer runs is a no-op."
  (kitty-gt-test-with-session-buffer
    (kitty-gt-claude-sessions--start-timer)
    (let ((timer kitty-gt-claude-sessions--refresh-timer))
      (kitty-gt-claude-sessions--start-timer)
      (should (eq kitty-gt-claude-sessions--refresh-timer timer))
      (should (= (length (kitty-gt-claude-sessions--buffer-timers buf)) 1)))))

(ert-deftest kitty-gt-test-claude-timer-kill-cancels-every-timer ()
  "Killing the buffer cancels all its timers, also ones it lost track of."
  (kitty-gt-test-with-session-buffer
    (add-hook 'kill-buffer-hook #'kitty-gt-claude-sessions--stop-timer nil t)
    (kitty-gt-claude-sessions--start-timer)
    ;; A timer the buffer lost track of, as an earlier version left
    (run-with-timer 3600 3600 #'kitty-gt-claude-sessions--timer-tick buf)
    (should (= (length (kitty-gt-claude-sessions--buffer-timers buf)) 2))
    (kill-buffer buf)
    (should-not (kitty-gt-claude-sessions--buffer-timers buf))))

(provide 'test-kitty-gt-claude-timer)
;;; test-kitty-gt-claude-timer.el ends here
