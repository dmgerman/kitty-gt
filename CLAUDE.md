# CLAUDE.md — kitty-gt

Notes for agents editing this module. User-facing behaviour lives in
[readme.org](readme.org); keep it in sync when you change interactive
commands, keys, columns, or `defcustom` variables.

## Invariants

- **Prefix.** Every public identifier uses the `kitty-gt-` prefix,
  including the claude-sessions submodule (`kitty-gt-claude-sessions-*`).
- **`tabulated-list-format` labels must be ≥ 3 characters.** Emacs'
  `tabulated-list-init-header` suppresses the sort arrow on shorter
  labels (`tabulated-list.el` around line 328). If you shorten a
  label below 3 chars, the column becomes silently unsortable in the
  UI. That is why the OS-window index column is labelled `OSW`.
- **Numeric sort goes through the row-id plist, never through the
  displayed strings.** The displayed cells for time columns are
  values like `"27m ago"` that do not string-sort correctly. Store
  the epoch (or integer) on the plist and pass it to
  `kitty-gt--id-numeric-sort` in the column spec.
- **Mode keymaps: bare `defvar` + a top-level `let` that binds.** Do
  not wrap bindings inside the `defvar` init form; `defvar`
  short-circuits on reload and the new bindings would not take effect.
  Put them in `(let ((map the-mode-map)) (define-key map ...) ...)`
  after the defvar: it re-runs on every load, and melpazoid does not
  flag it the way it flags `define-key` at the start of a line. See the
  keymap defvars in `kitty-gt-tab-manager.el` and
  `kitty-gt-claude-sessions.el` for the pattern.

## File layout

- `kitty-gt.el` — primary file, the remote-control primitives;
  `provide 'kitty-gt`, `require`'d by the two siblings.
- `kitty-gt-tab-manager.el` — the tabulated-list buffer;
  `provide 'kitty-gt-tab-manager`.
- `kitty-gt-claude-sessions.el` — the Claude-sessions companion;
  `provide 'kitty-gt-claude-sessions`.
- `tests/` — ERT suite, run by `make test`;
  `kitty-gt-test-helper.el` holds the shared scaffolding.

Package-lint requires each file's public symbols to be prefixed
with the file's basename (`kitty-gt-*`, `kitty-gt-tab-manager-*`,
`kitty-gt-claude-sessions-*`). Do not add `kitty-gt-*` symbols to
the sibling files, and do not add `kitty-gt-tab-manager-*` symbols
to the primary.

## Soft dependencies

- `kitty-gt-tab-manager.el` must not `require`
  `kitty-gt-claude-sessions`. The Claude column in the tab manager
  is gated on `kitty-gt-tab-manager-show-claude-column` **and** on
  `(fboundp 'kitty-gt-claude-sessions--fetch)`. Wrap the shell-out
  in `condition-case` so a missing or broken `claude` CLI does not
  break the tab-manager buffer.

## Advice and text scaling

- **`text-scale-mode` misaligns `tabulated-list` columns.** Rows and
  the header line align with `(space :align-to N)`, N in the frame's
  canonical character width, which a text scale does not change: the
  text grows, the stops do not, and every row shifts by a different
  amount. `(N . default)` is not a fix (it is not characters of the
  scaled font).
- The fix lives once, in `kitty-gt.el` (section "Text scaling of the
  list buffers"), so both list files can use it without requiring each
  other. `kitty-gt--rescale` multiplies each stop by
  `kitty-gt--scale-ratio`, keeping the unscaled stop in the
  `kitty-gt-stop` text property so rescaling never compounds.
- It is the only advice the package installs: `:after` on
  `tabulated-list-print` and `tabulated-list-init-header`, plus a
  buffer-local `text-scale-mode-hook`. Both mode bodies call
  `kitty-gt--install-text-scaling`; nothing is installed at load time
  (melpazoid flags that). `kitty-gt--rescale` is a no-op outside the
  modes in `kitty-gt--scaled-modes`; add a new list mode there.
  `kitty-gt-unload-function` removes the advice for `unload-feature`.
- The code is a deliberate per-package copy of `org-roam-gt-list`'s;
  do not make one depend on the other.

## Session transcript encoding

- Claude Code stores session JSONL under
  `~/.claude/projects/<enc-cwd>/<sessionId>.jsonl`, where `<enc-cwd>`
  replaces **both** `/` and `.` with `-`. Example:
  `/Users/dmg/.emacs.d` → `-Users-dmg--emacs-d`. See
  `kitty-gt-claude-sessions--encode-cwd`.

## Personal vs module defaults

- `kitty-gt-claude-sessions-command` defaults to `"claude"`.
  Personal overrides (such as the local wrapper `claude-sail.sh`)
  belong in the user's config (e.g. `dmg-terminal.org`'s use-package
  `:config` block), not in this module.

## Testing loop

- `make test` runs the ERT suite in `tests/` (CI runs it too).
  Tests never talk to Kitty or the `claude` CLI: they enter a list
  mode in a temp buffer and give it literal entries
  (`kitty-gt-test-with-list-buffer`). Batch Emacs has no pixels, so
  the text-scale ratio is 1 there; tests stub `kitty-gt--scale-ratio`.
- `make check` (compile, package-lint, checkdoc, check-declare, test)
  under both Emacs 30 and 31 before pushing: `make check-ci`.
- Byte-compile with
  `emacs -Q --batch -L modules/kitty-gt -f batch-byte-compile <files>`.
  Delete the resulting `*.elc` afterwards — the module directory's
  `.elc` files are not gitignored at the top level.
- Reload into the running Emacs with
  `emacsclient -e '(load "/absolute/path/file.el")'`.
- Live probes: `emacsclient -e '(with-current-buffer "*claude-sessions*" ...)'`
  or `"*kitty-tab-manager*"`.

## Style

- No emojis anywhere (source, docstrings, org files, commit messages).
- Documentation uses plain literal technical language — no metaphors,
  no colloquialisms, no anthropomorphisms.
