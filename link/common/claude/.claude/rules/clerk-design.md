---
paths:
  - "**/lib/clerk/**"
  - "**/bin/clerk"
  - "**/bin/clerk-*"
  - "**/scripts/*clerk*"
  - "**/tests/*clerk*"
---

# Changing clerk

clerk has a design in layers. Before a change, read `docs/clerk-structure.md` in the dotfiles repo. Its table *Where to start* names the file for each kind of change.

- Put each piece of work in its layer:
  - A command reads its arguments, calls one procedure, and prints the reply.
  - A procedure does the work of a command, and raises `ClerkError` or `Refusal`.
  - A rule over the records of a run belongs in the domain: `Run`, `Situation` and their parts.
  - An adapter wraps an outside tool, and reads no ledger.
  - Only `Repo` asks git for a fact of a checkout, such as the branch, the top level or a merge base. To ask git something new, add a member to `Repo`.
- When the file next to your change breaks one of these rules, do not copy it. Correct the old code in a commit of its own, or leave it.
- Make the change in a worktree. `~/.local/bin/clerk*` point into the working tree, so every session runs a saved edit at once.
- Before you commit, run `env -u CLAUDECODE tests/run-clerk-tests.sh`. It runs the suites, pyflakes, the layer lint and the check of the picture of the layers. After a change to a module, run `scripts/draw-clerk-layers.py`.
- The lint cannot check that a command calls one procedure. Check that yourself.
