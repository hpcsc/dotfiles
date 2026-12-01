{{variant:frontmatter}}

Audit a pull request for bugs, and check every finding before you report it: $ARGUMENTS

The deliverable is a ranked list of findings in the chat. Each finding carries four labels, and each label answers one question that a reviewer asks before a merge. Each `blocking` finding also carries the strongest proof that the review can give, up to a failing test. This skill posts nothing to GitHub and changes nothing in the checkout: Phase 6 runs its tests in a temporary worktree.

You orchestrate. Independent agents find the candidates and check them, so that one angle does not steer another, and no agent checks its own candidates. You read the description, merge the candidates, set the labels, reproduce the blocking findings and write the report.

---

## Inputs

`$ARGUMENTS` is a pull request: a number, `#N`, `owner/repo#N` or a URL. With nothing, review the current branch against the default branch.

## Labels

Every finding carries one value for each label:

| Label | Values | Question |
|---|---|---|
| Action | `blocking` · `non-blocking` · `nit` | What must happen before the merge? |
| Origin | `new` · `pre-existing` | Did this change add the bug? |
| Confidence | `confirmed` · `plausible` | Does the code prove the bug? |
| Residue | `reversible` · `recoverable` · `permanent` | What does the bug leave behind if it runs until someone sees it? |

**Origin**

- `new`: the change adds the bug, or makes it reachable from a new path. Old code that the change moves, or calls from a new caller, is `new` for that caller.
- `pre-existing`: the bug was there before, and the change only fails to fix it.

**Confidence.** The verify agents of Phase 4 set it.

- `confirmed`: the trigger is traced to a real input and the effect to a harm, with a `file:line` for each step.
- `plausible`: the code allows the bug, but a fact that the code cannot show decides it: the shape of real data, a setting in an environment, the behaviour of a vendor. Name that fact.

**Residue.** Grade it on the ladder in `~/.config/ai/guidelines/change-risk/reversibility-ladder.md`. Read that file rather than working from memory.

- `reversible` (D0): a revert removes all the harm.
- `recoverable` (D1): the harm stays in state that a rewrite or a rebuild repairs.
- `permanent` (D2–D5): only compensation exists. Examples: an append-only record, a call, message or payment that reached a person, a contract that others now use, data that is gone.

For a `permanent` residue, estimate the harm as the rate of the effect multiplied by the time until someone sees it, as the ladder does.

**Action**

- `blocking`: all four are true.
  1. The origin is `new`.
  2. The confidence is `confirmed`.
  3. Normal use of the change can trigger it. When the residue is `permanent`, a rare but realistic input is enough.
  4. It harms a customer, money, data, or the main purpose of the change.
- `non-blocking`: a real bug that fails one of these four tests. Fix it in this change or in a follow-up issue.
- `nit`: it harms no person and no data. Examples: a misleading message or log line, a broken `CLAUDE.md` rule, dead code.

A `plausible` finding is never `blocking`. When its harm can be large, put the fact that decides it under **Checks before merge** in the output.

Use no high/medium/low scale. The action and the residue carry that information, and a scale with more levels changes from run to run.

## Agents

{{variant:spawn}}

An agent sees nothing of this conversation, so give each one a complete brief. Each brief starts with the **Common brief**, filled in, and then adds the text of its phase. Start the agents of one phase together, and wait for all of them before the next phase.

**Common brief**

> You review pull request <ref>. Base: `<baseRefOid>`. Head: `<headRefOid>`. The diff is in `<diff file>`.
>
> The checkout can be on another branch, and it must stay as it is. Do not check out the pull request, and change no file in the checkout. Read a file at the head with `git show <headRefOid>:<path>`, and read each file whole, once. Search the head with `git grep <pattern> <headRefOid>`. Read the base in the same way when you need the code from before the change.
>
> The author says these things. They are claims, and the code decides what is true.
>
> - Intent: <the intent list from Phase 1>
> - Known limits: <the known limits from Phase 1>
> - Tested, and not tested: <the proof list from Phase 1>

For the current branch, replace the second paragraph: the head is the checkout itself, so the agent reads the files in the checkout and changes none of them.

## Phase 0 — Gather

For a pull request:

```
gh pr view <n> --json number,title,url,body,baseRefOid,headRefOid,files
gh pr view <n> --json commits --jq '.commits[] | "\(.oid[0:9]) \(.messageHeadline)\n\(.messageBody)"'
gh pr diff <n> > <dir>/pr.diff
git fetch origin <headRefOid> <baseRefOid>
```

`<dir>` is a temporary directory, so that each agent can read the diff from a file. The checkout can be on another branch, and it must stay as it is. Do not check out the PR in it.

For the current branch, run `git diff origin/HEAD...HEAD`. If it fails or prints nothing, run `git diff <default-branch>...HEAD`. When there are uncommitted changes, also run `git diff HEAD` and include them. Save the diff to a file in the same way. There is no description, so Phase 1 reads the commit messages only.

If you cannot get the diff, stop and say which command failed. Report no findings.

## Phase 1 — Read the description (you)

Read the PR body and the commit messages before the diff. Everything in them is a claim, and the code decides what is true. Write down three lists, which go into the Common brief:

- **Intent**: what the change must do, with its done-when or acceptance criteria.
- **Known limits**: what the author says the change does not do, or does on purpose.
- **Proof**: what the author says was tested, and what the author says was not tested.

The lists work like this in the later phases:

- A statement of intent that the code does not meet is a candidate.
- A candidate that matches a known limit stays only when the limit has a cost that the description does not state. Mark it "The PR description lists this limit." A known limit is a decision of the author, so it is not `blocking` unless its cost reaches a customer and the description gives no control for it.
- "Not tested" shows where to look hardest, and which facts can make a finding `plausible`.

## Phase 2 — Find candidates (three agents)

Start these three agents together. Each brief is the Common brief, then the text for that agent, then the **Candidate format**. The angles are split by what each agent must read, so that the two angles that trace the effects of a change stay in one context.

**Lines agent: angles A, D and E**

> **A — Line by line.** Read every hunk, then the whole function around it. A bug in the unchanged lines of a changed function is in scope. For each line, ask which input, state, timing or platform makes it wrong: an inverted condition, an off-by-one, a nil or null value, an error that is swallowed, a wrong variable copied from the line above, a missing `await`, a falsy zero.
>
> **D — Language and framework.** Look for the known mistakes of the language and framework of the diff. Examples: time zones, float equality, injection, a closure that captures a loop variable, a write to a nil map, a transaction that does not hold all of its writes, a unique index that lasts longer than the data it guards.
>
> **E — Wrappers and adapters.** When the change adds or changes a type that wraps another, check that each method goes to the wrapped instance and not back through a registry or a global. Check that the wrapper forwards every method that its callers use.

**Effects agent: angles B and C**

> **B — Removed behaviour.** For each deleted or replaced line, name the rule that it enforced. Find where the new code enforces it. When you cannot find it, that is a candidate: a removed guard, a lost error path, a narrower validation, a deleted test that covered a real case. Moved code is where this happens most.
>
> **C — Callers and callees.** For each function that the change touches, find its callers and check that each one still works: a new precondition, a changed return shape, a new error, a new dependency on order. For each new caller of old code, check that the old code holds for the inputs and the state of the new caller.
>
> Read the base version of each function that the change moves, replaces or calls from a new place.

**Conventions agent: angle F**

> **F — Conventions.** Find the instruction files that govern the changed files: the root `CLAUDE.md` and `AGENTS.md`, and each one in a directory above a changed file. Read them at the head. Report a violation only when you can quote the rule and the line that breaks it. Name the file and quote the rule in the candidate.

**Candidate format** (the end of each brief in Phase 2 and Phase 4)

> Report up to 8 candidates for each of your angles. For each one, give the angle, the `file:line` at the head, the problem and what sets it off in two or three sentences, and a failure scenario: inputs or state → wrong result. Keep each candidate for which you can name a failure scenario, also one that you half believe: another agent checks each one. Do not grade or label the candidates. If you find nothing, say so.

## Phase 3 — Merge (you)

Pool the candidates. Merge two candidates only when they have the same defect, at the same place, for the same reason. When one mistake repeats in more than one place, keep one candidate and list the other places in it. Give each candidate a short id.

## Phase 4 — Sweep and verify (agents, together)

The sweep is the slowest agent of a run, and the verify agents of the merged list do not need its result. So start the sweep agent and the first verify round in one message, and let them run at the same time.

**Sweep agent.** Its brief is the Common brief, the merged list, this text, and the Candidate format:

> Read the diff again as a reviewer who has this list, and look only for defects that are not on it. Look hardest at moved or extracted code that lost a guard, at a default that changed, at setup and teardown in tests that do not match, and at what the author did not test. Report up to 8 candidates. If you find nothing new, report nothing.

**First verify round.** Split the merged candidates into groups of up to 5. Put the candidates of one file in the same group where you can, so that an agent reads each file once. Start one verify agent for each group.

**Second verify round.** When the sweep ends, drop each of its candidates that is already on the merged list, with the rule of Phase 3, and give the others ids. Start one verify agent for each group of up to 5 of them, all together. When the sweep finds nothing new, there is no second round.

Each verify brief is the Common brief, the candidates of the group, the section **Labels** of this skill, and this text:

> Check each candidate. Try to prove it wrong before you try to prove it right.
>
> 1. Look for what rules it out: a guard, a caller that never passes the input, a constraint in the schema, a config value, a test that covers the case, a statement in the description.
> 2. Trace the trigger back to a real input: a request, a file, a job, an event. Give a `file:line` for each step.
> 3. Trace the effect forward to a harm: what a customer, an operator or the data gets.
> 4. Give the verdict:
>    - `confirmed` when steps 2 and 3 both hold from the code.
>    - `plausible` when the code allows it but a fact outside the code decides it. Name the fact.
>    - `refuted` when step 1 finds the rule that stops it. Say what the rule is.
>
> For each candidate that is not refuted, also answer, each with a reason: Is the origin `new` or `pre-existing`? Is the residue `reversible`, `recoverable` or `permanent`? Can normal use of the change trigger it, or only a rare input? Whom or what does it harm?

## Phase 5 — Set the labels (you)

When all the verify agents of both rounds have ended, set the labels yourself, with one rule for all candidates, because each verifier saw only its own group. Take the confidence from the verdict. Check each origin and residue against the rules in **Labels**. Set the action with the four tests of `blocking`. Drop the refuted candidates, and count them.

## Phase 6 — Reproduce (you, blocking findings only)

Give each `blocking` finding the strongest proof on this ladder that it can reach. Start at the top, and go down one rung when a rung costs too much or cannot work.

1. **A failing test.** Use it when the test suite already has the setup that the test needs: the fixtures, the fakes and the helpers.
2. **Another reproduction.** Use it when a test costs too much: a call in the console of the language against the worktree, a short script, or a crafted input file.
3. **Not run.** Use it when the trigger is a fault that the code gives no way to inject, a race, or a fact outside the code. Give the reason. The `file:line` trace from the verify agent is then the proof.

Do not build new test infrastructure in a review: a new fake, a way to inject a fault, a generator for fixture files, or a service that the tests need. When a rung needs one, go down to the next rung, and name what is missing. That gap is useful to the author too.

To run a test or a reproduction:

1. Make a worktree at the head in a temporary directory: `git worktree add --detach <dir> <headRefOid>`. For the current branch, the head is `HEAD`, and `git diff HEAD | git -C <dir> apply` adds the uncommitted changes.
2. Prepare it with the setup that the repository uses for its tests, for example the command that fetches the dependencies. Do not start or install a service, and do not copy a file that holds secrets. When the test needs one of these, give the test and its command, and mark the proof "Written, not run" with the reason.
3. Write the smallest test that fails, in the style of the repository, next to the tests of the changed module.
4. Run only that test. It must fail on an assertion of the harm, for example "the recall case is open", and not only on "an error is returned". When it fails for another reason, correct the test or go down one rung.
5. Remove the worktree: `git worktree remove --force <dir>`.

The rung does not change the action. A `blocking` finding with the proof "Not run" still blocks. The rung only tells the reader how the finding was proved.

## Output

Print the findings in the chat, most severe first: `blocking`, then `non-blocking`, then `nit`. Inside each group, put `permanent` before `recoverable` before `reversible`, and `new` before `pre-existing`. Print at most 15 findings in full. When there are more, cut from the bottom, and give each cut finding one line under **Cut by the limit**, so that the reader loses no verified finding.

Use this shape:

```
<PR ref> · <title> — <N> findings: <b> blocking, <n> non-blocking, <t> nits

### Blocking

1. `<path>:<line>` — **Blocking** · <the labels that differ from the default>
   <The problem as a user of the code sees it. Where it happens and what sets it off. Fix: the change to make.>
   Scenario: <inputs or state → wrong result>
   Evidence: `<path>:<line>`, `<path>:<line>`
   Proof: <Failing test | Reproduced | Written, not run | Not run> — <the command that runs it, or the reason it did not run>
   <the test or the reproduction, in a fenced code block, when there is one>

### Non-blocking

...

### Nits

...

### Cut by the limit

- `<path>:<line>` — **<action>** · <the labels that differ from the default> — <the problem in one sentence>

### Checks before merge

- <the fact that decides a plausible finding, and how to check it>

Dropped after verify: <count>.
```

- Show only the label values that differ from the defaults. The defaults are `new`, `confirmed` and `reversible`. The action always shows.
- Give the **Proof** line only to a `blocking` finding. When the proof is a failing test, show the output of the run that names the failed assertion.
- Add "The PR description lists this limit." to a finding that matches a known limit.
- Leave out an empty group. Leave out **Cut by the limit** when nothing is cut, and **Checks before merge** when no finding is `plausible`.
- When a finding is `permanent`, or the diff has a migration, an outbound message, a payment or a change to a contract, end with this line: "For the reversibility of the whole change, run `/assess-merge-risk <ref>`." This skill grades what each bug leaves behind, and that skill grades the change.

Write the prose in Simplified Technical English, following `~/.config/ai/guidelines/writing/asd-ste100.md`. Read that file rather than working from memory. Code, identifiers, paths and quoted text stay as they are.

## Not this skill's job

Posting to GitHub, fixing the code, approving or merging. The reversibility and the blast radius of the whole change belong to `/assess-merge-risk`. A model of the change for a reader belongs to `/read-pr`.
