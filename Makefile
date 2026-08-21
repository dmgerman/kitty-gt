# Makefile for kitty-gt.
#
# Package-specific settings only; every rule lives in Makefile.common,
# which is an identical copy across the dmg packages.  Run `make help'
# for the target list, and see the header of Makefile.common for what
# each variable below controls.

PACKAGE = kitty-gt

# Foundational file first so follow-on files can (require 'kitty-gt)
# without erroring when compiled in isolation.
EL_FILES = kitty-gt.el \
           kitty-gt-tab-manager.el \
           kitty-gt-claude-sessions.el

# kitty-gt has no runtime dependencies beyond Emacs itself; `org-roam'
# and `hammerspoon-do' are soft optional dependencies handled via
# `declare-function' / `fboundp' gating, so they are deliberately absent
# from Package-Requires and from this list.  `package-lint' is the lint
# tool itself.
DEPS = package-lint

# No suite yet; `make test' reports the skip until tests/*.el appears.
TEST_DIR = tests

include Makefile.common
