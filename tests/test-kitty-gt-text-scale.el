;;; test-kitty-gt-text-scale.el --- Tests for list text scaling  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The column stops of `kitty-gt-tab-manager-mode' and
;; `kitty-gt-claude-sessions-mode' follow `text-scale-mode'.  Batch
;; Emacs has no fonts to measure, so the ratio is 1 there; specs that
;; need another ratio stub `kitty-gt--scale-ratio'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'kitty-gt-test-helper)

(defconst kitty-gt-test-tab-entries
  (list (list '(:tid 1 :os-idx 1 :procs 1 :pid 100)
              ["*" "1" "editor" "emacs" "1" "100" "~/src/project"])
        (list '(:tid 2 :os-idx 2 :procs 3 :pid 2000)
              ["" "2" "a much longer tab title" "zsh" "3" "2000" "~"]))
  "Literal entries for a `kitty-gt-tab-manager-mode' buffer.
Six fixed columns and CWD, the layout without the Claude column.")

(defconst kitty-gt-test-session-entries
  (list (list '(:sid "a" :pid 100 :started 10 :mtime 20)
              ["busy" "claude" "1h ago" "2m ago" "editor" "~/src"])
        (list '(:sid "b" :pid 200 :started 30 :mtime 40)
              ["idle" "claude" "5m ago" "now" "shell" "~"]))
  "Literal entries for a `kitty-gt-claude-sessions-mode' buffer.")

;;; Scaling primitives

(ert-deftest kitty-gt-test-scale-row-stops ()
  "A row's column stops are multiplied by the ratio."
  (let ((s (kitty-gt-test-spaced 10 20)))
    (kitty-gt--scale-stops s 1.5)
    (should (equal (kitty-gt-test-stops s) '(15.0 30.0)))))

(ert-deftest kitty-gt-test-scale-header-stop ()
  "A header stop is scaled but its line-number offset is not."
  (let ((s (propertize " " 'display
                       '(space :align-to (+ header-line-indent-width 10)))))
    (kitty-gt--scale-stops s 2.0)
    (should (equal (kitty-gt-test-stops s)
                   '((+ header-line-indent-width 20.0))))))

(ert-deftest kitty-gt-test-scale-does-not-compound ()
  "Rescaling starts from the original stops."
  (let ((s (kitty-gt-test-spaced 10 20)))
    (kitty-gt--scale-stops s 2.0)
    (kitty-gt--scale-stops s 3.0)
    (should (equal (kitty-gt-test-stops s) '(30.0 60.0)))
    (kitty-gt--scale-stops s 1.0)
    (should (equal (kitty-gt-test-stops s) '(10.0 20.0)))))

(ert-deftest kitty-gt-test-scale-ignores-other-display ()
  "Display properties that are not column stops are left alone."
  (let ((s (concat (propertize "x" 'display "y")
                   (propertize " " 'display '(space :width 3)))))
    (kitty-gt--scale-stops s 2.0)
    (should (equal (get-text-property 0 'display s) "y"))
    (should (equal (get-text-property 1 'display s) '(space :width 3)))))

(ert-deftest kitty-gt-test-scale-buffer ()
  "With a nil object the current buffer's stops are scaled."
  (with-temp-buffer
    (insert (kitty-gt-test-spaced 4 8))
    (kitty-gt--scale-stops nil 2.0)
    (should (equal (kitty-gt-test-stops nil) '(8.0 16.0)))))

(ert-deftest kitty-gt-test-rescale-elsewhere-is-noop ()
  "`kitty-gt--rescale' changes nothing outside the list modes."
  (with-temp-buffer
    (insert (kitty-gt-test-spaced 4))
    (cl-letf (((symbol-function 'kitty-gt--scale-ratio) (lambda () 2.0)))
      (kitty-gt--rescale))
    (should (equal (kitty-gt-test-stops nil) '(4)))))

;;; The two list modes

(defun kitty-gt-test-check-rescale (mode entries)
  "Check that a MODE buffer showing ENTRIES rescales rows and header."
  (kitty-gt-test-with-list-buffer mode entries
    (let ((rows (kitty-gt-test-stops nil))
          (header (kitty-gt-test-header-stops)))
      (should rows)
      (should header)
      (cl-letf (((symbol-function 'kitty-gt--scale-ratio) (lambda () 2.0)))
        (kitty-gt--rescale))
      (should (equal (kitty-gt-test-stops nil)
                     (mapcar (lambda (n) (* n 2.0)) rows)))
      (should (equal (kitty-gt-test-header-stops)
                     (kitty-gt-test-scale header 2.0))))))

(defun kitty-gt-test-check-print-rescales (mode entries)
  "Check that printing and re-heading a MODE buffer apply the scale.
ENTRIES are the rows shown.  This goes through the advice the mode
installs rather than calling `kitty-gt--rescale' directly."
  (kitty-gt-test-with-list-buffer mode entries
    (let ((rows (kitty-gt-test-stops nil))
          (header (kitty-gt-test-header-stops)))
      (cl-letf (((symbol-function 'kitty-gt--scale-ratio) (lambda () 2.0)))
        (tabulated-list-init-header)
        (tabulated-list-print t))
      (should (equal (kitty-gt-test-stops nil)
                     (mapcar (lambda (n) (* n 2.0)) rows)))
      (should (equal (kitty-gt-test-header-stops)
                     (kitty-gt-test-scale header 2.0))))))

(defun kitty-gt-test-check-installed (mode)
  "Check that entering MODE installs the hook and both pieces of advice."
  (kitty-gt-test-with-list-buffer mode nil
    (should (memq #'kitty-gt--rescale text-scale-mode-hook))
    (should (advice-member-p #'kitty-gt--rescale 'tabulated-list-print))
    (should (advice-member-p #'kitty-gt--rescale
                             'tabulated-list-init-header))))

(ert-deftest kitty-gt-test-tab-manager-rescale ()
  "The tab manager's rows and header follow the text scale."
  (let ((kitty-gt-tab-manager-show-claude-column nil))
    (kitty-gt-test-check-rescale #'kitty-gt-tab-manager-mode
                                 kitty-gt-test-tab-entries)))

(ert-deftest kitty-gt-test-tab-manager-print-rescales ()
  "Printing the tab manager applies the text scale."
  (let ((kitty-gt-tab-manager-show-claude-column nil))
    (kitty-gt-test-check-print-rescales #'kitty-gt-tab-manager-mode
                                        kitty-gt-test-tab-entries)))

(ert-deftest kitty-gt-test-tab-manager-installs-scaling ()
  "`kitty-gt-tab-manager-mode' installs the text-scaling hook and advice."
  (let ((kitty-gt-tab-manager-show-claude-column nil))
    (kitty-gt-test-check-installed #'kitty-gt-tab-manager-mode)))

(ert-deftest kitty-gt-test-claude-sessions-rescale ()
  "The Claude-sessions rows and header follow the text scale."
  (kitty-gt-test-check-rescale #'kitty-gt-claude-sessions-mode
                               kitty-gt-test-session-entries))

(ert-deftest kitty-gt-test-claude-sessions-print-rescales ()
  "Printing the Claude-sessions buffer applies the text scale."
  (kitty-gt-test-check-print-rescales #'kitty-gt-claude-sessions-mode
                                      kitty-gt-test-session-entries))

(ert-deftest kitty-gt-test-claude-sessions-installs-scaling ()
  "`kitty-gt-claude-sessions-mode' installs the hook and advice."
  (kitty-gt-test-check-installed #'kitty-gt-claude-sessions-mode))

(ert-deftest kitty-gt-test-unload-removes-advice ()
  "`kitty-gt-unload-function' removes the advice and returns nil."
  (advice-add 'tabulated-list-print :after #'kitty-gt--rescale)
  (advice-add 'tabulated-list-init-header :after #'kitty-gt--rescale)
  (unwind-protect
      (progn
        (should-not (kitty-gt-unload-function))
        (should-not (advice-member-p #'kitty-gt--rescale
                                     'tabulated-list-print))
        (should-not (advice-member-p #'kitty-gt--rescale
                                     'tabulated-list-init-header)))
    (advice-add 'tabulated-list-print :after #'kitty-gt--rescale)
    (advice-add 'tabulated-list-init-header :after #'kitty-gt--rescale)))

(provide 'test-kitty-gt-text-scale)

;;; test-kitty-gt-text-scale.el ends here
