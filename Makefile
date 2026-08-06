# Top-level Makefile for kitty-gt.
#
# Targets:
#   make                — compile (default)
#   make lint           — package-lint every kitty-gt*.el file
#   make checkdoc       — checkdoc every kitty-gt*.el file (errors on any warning)
#   make check-declare  — verify declare-function file arguments (errors on any mismatch)
#   make compile        — byte-compile every kitty-gt*.el file (errors on warning)
#   make test           — run ERT tests (no-op until a tests/ directory exists)
#   make clean          — remove every *.elc file
#   make check          — compile + lint + checkdoc + check-declare
#   make check-ci       — same as `make check' but under $(CI_EMACS)
#                         (defaults to emacs-plus@30, matching the
#                         GitHub Actions matrix; run before pushing)
#
# Override the Emacs binary by passing EMACS=path/to/emacs.

EMACS ?= emacs

# Foundational file first so follow-on files can (require 'kitty-gt)
# without erroring when compiled in isolation.
EL_FILES = kitty-gt.el \
           kitty-gt-tab-manager.el \
           kitty-gt-claude-sessions.el

# Project-local ELPA so the user's personal package directory is not touched
# and CI starts from a clean slate every run.
ELPA_DIR = .elpa

# Dependencies installed into the project-local ELPA before lint/compile.
# `package-lint' is the lint tool itself.  kitty-gt has no runtime deps
# beyond Emacs itself; `org-roam' and `hammerspoon-do' are soft optional
# dependencies handled via `declare-function' / `fboundp' gating, so they
# are deliberately absent from Package-Requires and from this list.
DEPS = package-lint

# Common Emacs invocation header: project-local package-user-dir, MELPA in
# package-archives, package-initialize so installed packages are on load-path.
EMACS_BATCH = $(EMACS) -Q --batch \
  --eval "(setq package-user-dir (expand-file-name \"$(ELPA_DIR)\"))" \
  --eval "(require 'package)" \
  --eval "(add-to-list 'package-archives '(\"melpa\" . \"https://melpa.org/packages/\"))" \
  --eval "(package-initialize)"

.PHONY: default lint checkdoc check-declare compile test clean check check-ci help

# Default target: byte-compile the elisp.  Lint is not included here so
# the common edit-then-`make' loop stays fast; run `make check' before
# committing.
default: compile

$(ELPA_DIR):
	@mkdir -p $@

$(ELPA_DIR)/.installed: | $(ELPA_DIR)
	$(EMACS_BATCH) \
	  --eval "(unless package-archive-contents (package-refresh-contents))" \
	  $(foreach pkg,$(DEPS),--eval "(unless (package-installed-p '$(pkg)) (package-install '$(pkg)))")
	@touch $@

lint: $(ELPA_DIR)/.installed
	$(EMACS_BATCH) \
	  --eval "(require 'package-lint)" \
	  -f package-lint-batch-and-exit $(EL_FILES)

# checkdoc runs in batch via `checkdoc-file', which writes warnings to
# stderr (via `display-warning') but never exits non-zero on its own.
# After each file, peek at the `*Warnings*' buffer to detect whether any
# warning was emitted and exit 1 on the first one so CI fails on
# regressions.  Stderr already carries the human-readable diagnostic;
# no need to re-print it.  `-L .' lets each file `require' its siblings
# during checkdoc's own load.
checkdoc:
	@$(EMACS_BATCH) \
	  -L . \
	  --eval "(require 'checkdoc)" \
	  --eval "(let ((had-issue nil)) \
	            (dolist (f command-line-args-left) \
	              (with-current-buffer (get-buffer-create \"*Warnings*\") (erase-buffer)) \
	              (checkdoc-file f) \
	              (when (> (buffer-size (get-buffer-create \"*Warnings*\")) 0) \
	                (setq had-issue t))) \
	            (when had-issue (kill-emacs 1)))" \
	  $(EL_FILES)

# check-declare verifies the file argument of every `declare-function' form
# by loading the named file and checking that the function is defined there.
# `check-declare-file' returns a list of errors (or nil on success) and
# writes a human-readable report to the `*Check Declarations Warnings*'
# buffer.  We aggregate over all files and exit 1 on any finding so CI
# fails on regressions.  `-L .' lets each file `require' its siblings.
check-declare:
	@$(EMACS_BATCH) \
	  -L . \
	  --eval "(require 'check-declare)" \
	  --eval "(let ((had-issue nil)) \
	            (dolist (f command-line-args-left) \
	              (when (check-declare-file f) \
	                (setq had-issue t))) \
	            (when had-issue \
	              (with-current-buffer (get-buffer-create check-declare-warning-buffer) \
	                (princ (buffer-string))) \
	              (kill-emacs 1)))" \
	  $(EL_FILES)

# Compile each file in a fresh subprocess so a definition leaked by one file
# cannot mask a missing `require' in another.  Treats every byte-compile
# warning as a hard error so CI catches them before commit.  `-L .' puts the
# source tree on the load-path so files compile in order even though they
# (require 'kitty-gt) before kitty-gt.elc exists.
compile: $(ELPA_DIR)/.installed
	@set -e; \
	for f in $(EL_FILES); do \
	  echo "==> compiling $$f"; \
	  $(EMACS_BATCH) \
	    --eval "(setq byte-compile-error-on-warn t)" \
	    -L . \
	    -f batch-byte-compile $$f; \
	done

# ERT runner.  No-op until tests are added under tests/.  When
# tests/*-test.el exists, this discovers every file, loads it, and runs
# `ert-run-tests-batch-and-exit' which returns non-zero on failure.
test:
	@if ls tests/*-test.el >/dev/null 2>&1; then \
	  $(EMACS_BATCH) \
	    -L . \
	    -L tests \
	    $(foreach f,$(wildcard tests/*-test.el),-l $(f)) \
	    -f ert-run-tests-batch-and-exit; \
	else \
	  echo "no tests/*-test.el files; skipping"; \
	fi

clean:
	rm -f *.elc

check: compile lint checkdoc check-declare

# CI-mirror check: force the same Emacs version the GitHub Actions
# matrix pins.  The default `make check' runs under whatever `emacs'
# resolves to on the developer's PATH, which is typically the
# latest release and has looser checkdoc / package-lint rules than
# the version CI uses; that lets docstring drift slip through to a
# CI failure.  Set CI_EMACS below to the absolute path of the
# CI-matching binary and use `make check-ci' before pushing.
CI_EMACS ?= /opt/homebrew/opt/emacs-plus@30/bin/emacs

check-ci:
	@if [ ! -x "$(CI_EMACS)" ]; then \
	  echo "CI_EMACS not executable: $(CI_EMACS)"; \
	  echo "Install with: brew install emacs-plus@30"; \
	  echo "Or override: make check-ci CI_EMACS=/path/to/emacs"; \
	  exit 1; \
	fi
	$(MAKE) EMACS=$(CI_EMACS) check

help:
	@echo "Targets:"
	@echo "  make                — compile (default)"
	@echo "  make lint           — package-lint every kitty-gt*.el file"
	@echo "  make checkdoc       — checkdoc every kitty-gt*.el file"
	@echo "  make check-declare  — verify declare-function file arguments"
	@echo "  make compile        — byte-compile every kitty-gt*.el file"
	@echo "  make test           — run ERT tests (no-op until tests/ exists)"
	@echo "  make clean          — remove every *.elc file"
	@echo "  make check          — compile + lint + checkdoc + check-declare"
	@echo "  make check-ci       — run check under \$$(CI_EMACS)"
