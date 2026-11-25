# implement — commit

Commit the changes produced by the task that was just approved. The subject context
arrives under `=== RUNTIME INPUT ===` as `SUBJECT_CONTEXT`.

- Stage and commit the working-tree changes for this task only.
- Write the message by section 5 of `~/.config/ai/guidelines/git/commits.md`. When the
  repository has its own commit rules, section 6 of that guideline says which rule wins.
- Use `SUBJECT_CONTEXT` as the basis for the message.
- If a Linear initiative or ticket trailer applies to this branch, include it.

Print the resulting commit hash and subject as your final output. Do nothing else —
no pushing, no PR.
