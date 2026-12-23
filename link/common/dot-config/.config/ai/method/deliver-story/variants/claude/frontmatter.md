---
name: deliver-story
argument-hint: "[TICKET-123] <plan.yaml, tasks/<slug>/ or story> [--delivery team|trunk] [--wave-size <n>] [--gears] [--unattended]"
description: Deliver a large user story as several independently-reviewable deliverables, in parallel. On first run it decomposes the story into review-sized deliverables with a dependency DAG (decompose-to-deliverables) and, after you review the plan, scaffolds a git worktree per deliverable and launches implement in each via workmux. Re-run it to deliver later waves — it adopts the existing plan instead of re-planning. With --unattended it delivers every wave after the gate with nobody watching. It starts each dependent when its prerequisite finishes, answers the asks of the deliverables, and records each decision for review. With --delivery trunk, each run lands on the local default branch when it ends, with no pull request. Use when a story is too big to review in one go.
user-invocable: true
---