# MELPA submission

This directory holds the recipe that should be added to the
[melpa/melpa](https://github.com/melpa/melpa) repository, in its
`recipes/` directory, when submitting this package to MELPA.

To submit:

1. Fork `melpa/melpa`.
2. Copy the file `kitty-gt` from this directory into the fork's
   `recipes/` directory.
3. Run `make recipes/kitty-gt` in the MELPA fork to verify the
   recipe builds.
4. Open a pull request against `melpa/melpa`.

## Files that ship

The recipe's `:files` entry restricts the installed package to the
three source files:

- `kitty-gt.el` — remote-control primitives, must load first.
- `kitty-gt-tab-manager.el` — the `kitty-gt-tab-manager' tabulated-list
  buffer.
- `kitty-gt-claude-sessions.el` — companion buffer for live Claude
  Code sessions.

The `readme.org`, `LICENSE`, `Makefile`, `.github/`, and this
`melpa/` directory are deliberately excluded.

## Deliberate omissions from `Package-Requires`

Three runtime dependencies are handled as *optional* and do not appear
in any file's `Package-Requires` header:

- **`org-roam`** — `kitty-gt-claude-sessions.el` binds `o` / `O` to
  visit an org-roam node whose id is `claude-<sessionId>`. The
  functions are `declare-function`'d and reached only when the user
  presses those keys. Users who do not use org-roam get the rest of
  the buffer's functionality (RET focus, s sort, t toggle, r rename,
  w copy uuid, g refresh) with no dependency pulled in.

- **`magit`** — `kitty-gt-claude-sessions.el` binds `m` to
  `magit-status` on the session's cwd. `magit-status` is
  `declare-function`'d and the command guards on `fboundp`, raising
  a `user-error` when magit is not loaded. Users without magit keep
  every other key.

- **`hammerspoon-do`** — `kitty-gt-focus-app' calls
  [hammerspoon-do](https://github.com/dmgerman/hammerspoon.el) to raise
  the Kitty application after a tab switch on macOS. The function is
  `declare-function`'d and the call is gated by `fboundp`. Users on
  Linux / users without Hammerspoon get every other feature; only the
  auto-raise on tab switch is skipped.

Making any of these a hard dependency would exclude the users
they don't apply to. All three are documented in the module's
`Commentary:` block and in the top-level `readme.org`.
