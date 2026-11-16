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
