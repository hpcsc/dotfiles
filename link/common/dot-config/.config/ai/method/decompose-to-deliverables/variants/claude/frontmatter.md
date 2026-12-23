---
name: decompose-to-deliverables
description: "Cut a user story that is too large to review in one go into independently-reviewable deliverables with a dependency DAG, emitting a plan.yaml manifest plus one tasks.md per deliverable that /implement adopts. Planning only — it does not scaffold worktrees or launch runs. Triggers on: decompose into deliverables, split a story up, cut a story into deliverables, plan the deliverables, deliverable breakdown, decompose into PRs."
user-invocable: true
argument-hint: [TICKET-123] <user-story-file-or-description>
---