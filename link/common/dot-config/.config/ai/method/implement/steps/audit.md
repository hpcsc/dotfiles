## Hand the branch to `audit-implement`

This is where review happens.

{{include:shared/reading.md}}

**First, check the diff can be judged at all.** The audit's scoping pass classifies a change set as having no code when every changed file is documentation, configuration or build plumbing — `.md`/`.txt`, `.json`/`.yaml`/`.toml`/`.lock`, `Makefile`/`Taskfile`, images — and short-circuits the whole run. Apply that test yourself before you launch, because the short-circuit still costs a round trip and still comes back having reviewed nothing.

When the diff is that shape, do not launch. Check it by hand — that the change is uniform where it claims to be, that every file still parses, that the sets you meant to leave alone are absent from the diff — say in your summary what you checked, and record the decision with `clerk audit accept --early "<why>"`. A config change is not exempt from review; it is exempt from *this* review, and saying which is the difference between a gap closed and a gap ignored.

{{variant:audit}}

**Nothing else may touch this tree while the audit is in flight.** Its refuters prove claims by mutating the working tree — reverting a line to check a test still fails, writing a probe file, deleting it again. That is what makes the test-integrity lens worth having. It also means any command you run against the same tree concurrently is reading a tree mid-experiment: a suite that fails because a probe file vanished under it has told you nothing, and reporting that run either way would be false. Start the audit *after* the suite step has finished and its receipt is written, then wait.

When it returns, check `git status --porcelain` before running anything. A refuter that died mid-probe leaves files behind; restore the tree to the branch tip before you trust another run.

Before the first round, say how many you will run: pass `--rounds <n>` on the first `clerk audit run`, which records it. When a round returns and the tree is restored, record it: `clerk audit round --report <the findings JSON>` — the report itself, or the whole `clerk audit run` reply that carries it under `report`; a file with neither is refused. It also refuses while the suite is not green at this code tree or the tree is dirty, which is the order this step exists to keep. When the findings are fixed or the user has accepted them: `clerk audit accept`. `clerk land` reads that acceptance.

**Both replies carry a `summary`, and the reader gets it before you touch anything.** `clerk audit round` returns the round's — wall clock, cost, agents, incidents, and one line per finding with its severity, nature and file — and `clerk audit accept` returns the audit's. Paste each into your reply as a fenced block, verbatim, and under the round's say for every finding whether you will fix it or decline it, in a line each. Nothing else in a run tells the reader what the audit found or what it cost: the report goes into the ledger, and a reader watching the session otherwise sees only that rounds launched and fixes happened.

Pass it the base ref the work started from as `--base`, a one-or-two-sentence `--brief` on what the feature was meant to do, and `--request` — the request, **verbatim and unsummarized**. Do the last one even though you also wrote the brief: the brief is your paraphrase, and if you misread the request the brief encodes the misreading and every lens inherits it. The request is the only thing the audit sees that did not come from you.

**When the request names a breakdown, that is not the story.** A run given `tasks/<story>.md` is being handed a breakdown, and a breakdown came from you — pass the user story it was written from instead, and the breakdown only as well. Handing over the breakdown alone defeats the whole point of the field: a breakdown that quietly narrowed a criterion is checked against itself, and every lens agrees it is covered.

**The audit gives the lenses the precedents that the breakdown names.** Each task in the task record names the existing code that it follows, under `patterns_to_follow`. A lens reads the diff, so without them no lens sees that code. `clerk audit run` reads them from the bound breakdown at the start of each round, so you pass nothing, and a re-audit keeps them. The semantic, tests, concurrency and performance lenses get each file with its lines and its tasks. Where the changed code follows a precedent, a lens compares what the two do, and raises a difference only when the request, the brief and the breakdown do not explain it. A precedent is not a specification, so when a task differs from its precedent on purpose, say why in the breakdown or in the brief. The round names in `held_back` each precedent that it did not give: a file that is not at the base, or a file past the limit of 2000 lines for all precedents.

It fans the applicable lenses over the diff in parallel, reproduces every runtime claim before it counts, and returns ranked findings plus `coverage_gaps`. It prints each phase and each agent's verdict as they land, so a round is watchable rather than a wait.

**Read `coverage_gaps` and `lenses_not_run` first** — what the audit could not judge is more actionable than what it could. Then work the findings; each carries evidence you can re-run. Skim the refuted list: a wrongly-refuted finding is this shape's failure mode, and the refuter is instructed to refute when uncertain.

**Nothing reported as a gap has been checked.** A finding is reproduced before it counts. `coverage_gaps`, `lenses_not_run` and `lens_notes` are the opposite channel — what a lens noticed in passing and was not authorised to judge — and nothing in the audit checked any of it. Treat every claim there as a hypothesis: reproduce it yourself before you act on it, before you put it in your summary, and before you write it into the learnings.

**A gap that survives a round is yours to close, and `clerk audit round` tells you which.** It keeps each round's gap texts and reports the ones an earlier round already named under `gaps_repeated` — matched on content words, so the same gap retold in different words still counts. Each lens owns the changed files of a language that it knows. The semantic lens of the first language also checks each criterion of the breakdown, and owns the changed files that no language owns — documentation, CI configuration, fixtures — where it judges only whether a criterion that lands there is guarded. So a gap about what those files document, or about a step that they describe, can come back however many rounds you run. The second time you read the same gap, the audit is telling you it will never cover it: open those files yourself and run whatever they document, or say in your summary that they went unreviewed.

Fix findings **directly**. Do not delegate them — you have the context and they are usually small.

**Where you disagree with one, say which and why.** The audit refutes when uncertain, so a survivor is usually real — but you have context the lenses do not. The reason must be about the code: what it does, or what the finding misread.

**The plan is not a reason to decline.** The breakdown and its planned design are the first design, made before any code existed. A finding that conflicts with them — a field the plan added, a name it chose, a rule it set, a choice the plan gate approved — is newer evidence, so the finding wins. Fix the code as the finding says, and record the decision:

```
clerk audit decide --finding <id> --plan "<what the plan chose>" --chosen "<what the code does now>"
```

Do not stop to ask. The person reviews the decisions after the run: `clerk audit accept` lists each one in its summary, which you paste into your reply, and `clerk audit status` keeps them.

**Fold each fix into the commit that introduced the defect.** A finding is almost always a defect in one task's work, and the honest place for the correction is that task's commit. Collecting every fix into one trailing "address audit findings" commit leaves the branch reading as though each task was right when it landed and something unnamed happened afterwards, which is the opposite of what occurred.

Mark each fix for the commit it corrects:

```
clerk fixup mark -- <only the files this fix touched>
```

It finds the commits in `<base>..HEAD` that touch those files, stages them and commits the `fixup!`. Where a file has one commit in range there is nothing to weigh and it just does it.

**A repo whose commit-msg hook rejects `fixup!` subjects still gets the fold.** The marker goes in over a commit the hook accepted — the target's own message — and only the amend that installs it skips the check, so a pre-commit hook still runs over the content and a real objection to the fix still stops everything. The reply says `commit_msg_hook_bypassed` when that happened, which is worth reading: until the replay, the branch carries a subject this repo refuses, so do not push one that has not folded.

**Where there is something to weigh, it refuses and hands you the list.** A file touched by several tasks — a catalog, a shared type, a snapshot — names the last task that edited it, which is not necessarily the one that introduced what the audit found. Read the finding's evidence, then name the commit yourself with `--onto <sha>`. It also refuses, separately, when your files' targets are unambiguous but *different*: run it once per group so each correction lands where it belongs.

When every fix is marked, replay once:

```
clerk fixup replay
```

This is also what keeps `clerk verify` meaningful rather than noisy. Its scattered-task check counts how many commits in the branch touch each task's recorded files and warns when the answer is more than one — so a trailing commit that fixes something in task 3's file trips that check by construction, and you would be reading a warning you caused on purpose. Folded, each task's commit stays the whole of that task.

**Fold only what folds cleanly, and it stops rather than forcing it.** A conflicted replay is aborted and the branch left exactly as it was — keep the fix as its own commit there, saying why in the message, because untangling a conflicted replay of your own branch costs more than the tidier history is worth. A range with commits already pushed is refused for the same reason: rewriting it would rewrite history someone else may have, and `--force` is you asserting the branch is yours alone. And a file no commit in range touches is reported as new work rather than a correction, which also wants its own commit.

**A fold does not invalidate the receipt.** The replay rewrites every SHA from the target commit onward, but a receipt is bound to the code tree it describes rather than to a SHA, and an autosquash rewrites history without changing content — so a green taken before the fold still stands after it. What sends the run back to the suite is the fixes themselves.

**Then re-run the suite and record a new receipt.** The suite step's receipt describes a tree that no longer exists. Capture the output and its `clerk_exit=` again — `clerk receipt` refuses without them. This is the one place in the skill where code changes land after the last green, which is exactly the unproven-suite shape the audit itself hunts for. If you changed nothing, say so and keep the existing receipt.

**Then re-audit, and always pass `recheck`.** Every finding carries the `lens` that raised it. Run another round with `--recheck` set to **every finding of the last round**, fixed or declined, plus the same `--brief` and `--request`. `--recheck` takes the findings themselves — `[{"id": …, "claim": …, "decision": "fixed" | "declined", "note": "the fix you are reporting, or why you declined"}]` — because the lens re-checks the tree against the claim, and a bare id gives it nothing to check. A declined finding is shown to the lenses as settled, with your note; a lens that raises it again, under that id or reworded, is dropped before refutation and counted in the round's summary, so a decision you made once is not paid for again in every round after it. Narrow with `--lens` to the raising keys only when every fix was a quality fix — a comment removed, a redundant test folded, a name changed — since those cannot break what another lens owns. That costs the scope pass and those lenses, and skips Verify and Report altogether when nothing is raised.

**clerk works out what your fixes changed.** A round after another reads the diff from the commit of the last round to `HEAD`. The panel keeps the lenses that own a file in that diff and reports the rest under `lenses_not_run`, and each lens reviews only the lines that the fixes changed and the code that they break. Over 113 measured runs, 51 of 443 later-round findings were in a file that no fix had touched, and 6 of those were medium, so the rest of the change set is context, not remit. `--fixed-file <path>` adds a path to that list.

**So plan one round, and earn every further one.** Nothing in a round's output tells you whether another would find more, and the rounds do not converge on their own — which cuts both ways, and the count is the largest lever you have over what a run costs.

So: `clerk audit run --rounds 1`. A further round is earned only when the last one upheld a finding that is **`high` severity, or `medium` and `runtime` in nature** — a defect something executes, not a convention or a test-shape finding — **and you did not decline it**. `clerk audit run` applies that rule itself: it reads the last round's findings and your `--recheck` decisions and refuses to begin a round nothing earned. Its reply, and the round's `summary`, say what would earn one.

Two failures sit either side of that rule, and neither is defensible: stopping because the last round felt quiet, and continuing because the budget allowed it. Name the last round as the last one and say what decided it — the severity rule, or a judgment you are making against it — so the user is reading a decision rather than a coincidence, and say what the next round would most likely have looked at.

When the last round earned no further round, its fixes need no re-audit: after the post-fix receipt and the final pass, a plain `clerk audit accept` ends the step. When it earned one and the fixes were trivial and confined — a typo, a single call site — you can still skip the re-audit; the post-fix receipt is the evidence that matters, and `clerk audit accept --early "<why>"` records that decision.

**After the last round, run the final pass.** The guidelines and design lenses are not in a round, because their findings are names and structure, and a rename touches many lines that the next round would review again. They read the branch once, when the rounds are over: `clerk audit run --final`, with the same `--brief` and `--request`. Record it with `clerk audit round --report <its report>`; it is kept apart from the rounds, and none of its findings earns a round. Paste its `summary`, say for each finding whether you fix it or decline it, and fold each fix as above. Then run the suite, record a receipt, and run `clerk mutants` as the next paragraph says. `clerk audit accept` refuses while no final pass follows the last round, when the change has a language with a guidelines lens; a round after the final pass needs a new one. `--early "<why>"` records a decision to skip it.

**No round reads a fix made after the last one, so `clerk mutants` must.** `clerk audit accept` refuses while a Go, Python or Elixir file that changed after the last round has an open row of `clerk mutants`, or no run read the file since. Run `clerk mutants --base <the base of the run> --since-last-run` after the last fix: in each file that changed after the last `clerk mutants`, it makes mutants only in the lines that changed after that run and in the lines of its open rows, and it keeps the rows of the other files. A round after round 1 does the same against the round before. An edit above a row can move the row and change its id. An earlier accept still closes the row while the text of its line and the change stay the same, and `clerk mutants` names that accept: do not accept the row again. For each other row, use the id of the new run. Close each row as the build step says. Against `HEAD`, a fix that is already folded is no change, and `clerk mutants` exits 3.

