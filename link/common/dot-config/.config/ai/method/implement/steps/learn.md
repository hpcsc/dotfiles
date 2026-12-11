## Reflect and persist learnings

Distil what generalises: a codebase convention, a recurring finding, a constraint, a reusable pattern. **Falsifiable filter** — keep a candidate only if you can name in one sentence the specific future mistake it prevents. Otherwise it is noise.

**Include what `match-request` turned up.** Audit findings and diffs only ever teach implementation conventions. A story mismatch — a criterion that measured a proxy, a task boundary drawn in the wrong place, an assumption the story made that the codebase contradicts — teaches how a story in this repo gets *decomposed* wrong, and the next run reads this file while planning, before any code exists. That is the more valuable class; write it so a planner can act on it. It is exempt from wanting two observations, not from the falsifiable filter.

**And include where the breakdown mis-read the work.** Three observations from this run say the breakdown, not the code, was wrong, and all three are only visible from here:

- **A task the breakdown called high certainty that took several attempts to get right**, or arrived with a lint finding. Whatever the breakdown thought made it routine, does not.
- **A task the breakdown called low certainty that was boring.** This one is worth as much and gets recorded far less, because nothing went wrong to prompt it. Left unwritten, the next story over the same ground pauses on it again for nothing, and the pause keeps costing until someone notices.
- **A `clerk fixup mark` that came back `ambiguous`** at the audit step. Several commits in range touched one file, which is a task boundary drawn across something the codebase treats as one thing.

Each is a fact about *this repo's* work rather than about this story, which is what makes it worth a durable line. Write it so the next breakdown can act on it: name the kind of task, not the task.

Dedup against the learnings file on substance, not wording — `clerk learn index` is the cheap read for that, and `--show` opens the one you suspect. And if this run proved an existing entry wrong, retire it with `clerk learn drop "<title>"`: nothing else ever will, and every later run in the repo reads it as true.

**Write what survives the filter, then show what you appended.** Nothing here waits on approval — the filter is the quality bar, and a learning that turns out to be wrong is cheaper to delete later than one that was never recorded.

**Write them all in one call.** Collect every learning that survives into one JSON file, then add them together. A run that landed on the default branch gets one commit for each call, so a call for each learning gives the default branch a commit for each learning.

```
clerk learn index         # every entry's title, type and apply-when, to dedup against
clerk learn add --entries <file.json> --feature "<feature name>" --run <slug>
```

The file is a list with one object for each learning:

```json
[
  {"type": "convention", "title": "<short title>",
   "learning": "<the durable fact, 1–2 sentences>",
   "apply_when": "<the future situation where this is relevant>", "task": 3},
  {"type": "pattern", "title": "<the title of an entry to rewrite>",
   "learning": "<the new wording>", "apply_when": "<…>", "replace": true}
]
```

`type` is one of `convention`, `recurring-finding`, `constraint`, `pattern`. `task` and `replace` are there only when they apply. Every entry is checked before the first one is written, so a refusal leaves the file as it was. For one learning, the flags still work: `--type`, `--title`, `--learning`, `--apply-when`, `--task` and `--replace`. Pass `--path` when this run was given its own learnings file; otherwise it writes to the one `facts.learnings_path` names — `tasks/learnings.md`, **which hangs off the repo root and not the worktree you are standing in**; hand-resolving it from here writes a file the next run will never read.

`--run` names the run that the learning comes from, as the step's `done_by` gives it. A run that landed stands on the default branch, and the default branch names a run only while one run is open. With another run open, a learning with no `--run` belongs to no run: the step does not count it, and a landed run's learning stays uncommitted.

**Dedup is still yours.** It refuses an exact title collision, and that is the whole of what a script can settle; matching on substance is judgment, which is what `--list` is for. `replace` folds new wording into an entry that already exists.

A clean run produces no learnings, and that is fine — say so rather than manufacturing one to fill the section, and record it with `clerk step done learn --none`; a `clerk learn` that wrote an entry is the evidence otherwise. The step's `breakdown_signals` lists the three observations above as the run recorded them: the tasks called `high` that were retried or refused by the lint, the `low` ones that were neither, the `fixup` calls that came back ambiguous.

**Committing is a decision; writing is not.** A run that landed on the default branch is the exception: `clerk learn add` commits what the call wrote there itself, as one commit of that one file, and gives the commit in `committed`, because nobody reviews a branch for that run and the next land needs a clean checkout. Otherwise `in_tree` in the output says which regime you are in. When it is true the file is part of the repo's history: offer to commit so teammates inherit it — writing changes what your next run reads, committing changes what everyone's does — and when you leave it uncommitted, say so, because the next run in this repo finds the tree dirty and stops to ask about a file this one left there.

Reflect comes **last** because it leaves that file modified and uncommitted by design, and a dirty tracked file blocks a rebase.

**Name the design changes first.** Before the statistics, list the run's design changes with their reasons, and give the path of the design view you wrote at the match-request step. A reader reads the view first and the diff second.

**The `finished` reply carries `stats`** — the run's time and token table, per step, task and audit round, from `clerk stats`. Paste it into your closing message as a fenced block, verbatim. It is the reader's only view of what the run cost, and it is computed, so it needs no summarising.

