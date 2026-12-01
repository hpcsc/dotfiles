---
name: audit-pr
argument-hint: a PR number, #N, owner/repo#N or a URL — or nothing for the current branch
description: Audit a pull request, or the current branch, for bugs, and check every finding against the code before it is reported. Reads the PR description first for the author's intent and known limits, scans the diff from six angles in three independent agents, verifies each candidate in an agent that did not find it, reproduces each blocking finding with a failing test where the test suite allows it, and labels each finding by action (blocking, non-blocking, nit), origin (new, pre-existing), confidence (confirmed, plausible) and residue (reversible, recoverable, permanent). Prints a ranked list and posts nothing. Use when asked to audit a PR, to find bugs in a PR, or to decide which findings block a merge.
---
