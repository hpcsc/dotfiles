## Build, task by task

**You write the code for every task.** Review happens once, over the finished branch, at the audit step — so nothing here waits on a reviewer.

{{include:shared/reading.md}}

### The loop

`clerk step` returns the task: the first whose `depends_on` are all done, with how many remain and how many are blocked, and — with `gears` on — whether it pauses after its tests. One task in flight at a time is what keeps a run resumable; a task is done when `clerk finish` marked it and its commit left the tree clean. `clerk finish` hands you the step that follows that commit as `after_commit` — the next task, or the suite — so you act on it once the commit is in; `clerk step` returns the task again until then, and `clerk finish` refuses the next task while this one's files sit uncommitted in the index.

Announce which task you are starting, **with its `certainty` and `blast_radius`** — both come back on the task object — so the queue's progress is visible in the transcript rather than only in the file, and so a reader can tell a task built fast because it was routine from one built fast because nobody looked.

If a task turns out to be wrong once you are in the code, what you do depends on what is wrong:

- **The design is wrong:** a type, a field, a method or a name that the planned design or the task implies does not fit the code. Decide, record the reason, and continue. *When the code leaves the planned design* below says how. The design check judges your decision before the next task builds on it, so a run that nobody watches does not stop here.
- **The scope is wrong:** the task asks for behaviour the request does not need, or the request needs behaviour that no task delivers. **Stop and say so.** The breakdown is the shared contract for what to build, and scope is the user's decision.

If its *assessment* is obviously wrong once you are in the code, drive on what you found rather than on what the breakdown said — a `high` that is plainly `low` is a reason to slow down even with `gears` off. Record it at the learn step; it is a fact about how this repo gets planned wrong.

### 1. Tests first, where they apply

Derive scenarios from the acceptance criteria and the caller pattern you loaded. Write the tests, watch them fail for the reason they name, then implement until they pass.

For a task whose evidence is "the existing suite still passes unchanged" — a pure move or rename — **do not add tests**. A new test there asserts behaviour the suite already covers.

**With `gears` on, a hard task stops here** — tests written, run red, nothing implemented. A task qualifies when its `certainty` is `low`, when its `blast_radius` is `high`, or when the run has downshifted (*Report and continue* below).

Here, and not at the commit, because the tests are where the theory lives. Everything the task believes about the behaviour is in them before a line of implementation exists, so this is the last moment at which being wrong costs only the tests — and the first at which it is legible, since a red test states an expectation in one line where a diff makes a reader infer it. Show what each test asserts, one line each, not the file: someone checking whether you understood the requirement should not have to read scaffolding to find out.

Name which of the two stopped you, because they ask for different reads. Low certainty asks *is this the right behaviour*. High blast radius asks *is this enough of it* — the tests may be right about everything they cover and the gap be what costs.

Then follow the stopping convention in *Report and continue* below: state what you would do next and stop, rather than asking and waiting. Someone watching answers and you carry on; nobody watching gets a window that ends on the question instead of a pane parked on it.

### 2. Implement

Follow the guidelines you loaded, and the surrounding code where the guidelines are silent. Keep the change to what the task asked for: structure work that reaches beyond the task's own diff belongs to a deliberate pass, not smuggled in here.

### When the code leaves the planned design

The planned design is a first guess, made before any code existed. Leaving it is expected. What must not happen is a departure that nobody can see: a type that the plan did not name, appearing in the diff with no reason beside it.

These are design changes:

- a type that you add, remove, merge or split
- a responsibility or a business rule that you move to another type
- a name that the planned design lists and that you change
- a new dependency between packages

A local name, a private helper, or a field inside one type is your decision, and needs no record.

For each design change, record why before `clerk finish`:

```
clerk design note <name> "<reason>" [--affects <task numbers>]
```

The reason says what the code showed that the plan could not know. `--affects` names the open tasks whose text you rewrite for the change. Rewrite only the text that names the old design: never a task's behaviour, its acceptance criteria or its dependencies.

`clerk finish` refuses a design change that has no reason, the way it refuses a lint finding:

- a new type that the planned design does not name
- at the last task, a planned new type that the code does not declare
- at the last task, a new exported name that nothing outside its package uses, unless a struct tag or an interface accounts for it

Answer each with a change to the code, or with a note. An export that nothing uses is usually the first: make it unexported. A planned design of `design: none` refuses every new type, so a story that turns out to need one records why.

After the commit, `clerk step` returns a design-check step for each design change that the task recorded. It is not a pause: it reads the change before the next task builds on it.

### 3. Prove it, don't narrate it

Run the task's test command and **read the output**. Having written the code is not evidence that it works, and "tests pass" asserted without a run is the claim that costs most when it turns out to be false.

Six checks, each for a defect that a passing suite does not catch:

- **A new guard must be shown to fail.** For Go, Python and Elixir, run `clerk mutants` when the task's tests pass and before `clerk finish`. It changes each line the task changed, one change at a time, in a copy, and lists each change that no test caught. Read the whole output: do not cut it with `| tail`, or use `--json`. When the tests of a changed file need variables, such as `GOFLAGS=-tags=integration`, put them under `mutants_env` in `tasks/clerk.json`, or in `tasks/.environment` for a value that is different on each machine. `clerk mutants` and the audit both run `mutants` with them. A variable on the command line reaches only that one run, and the audit then reports each line of those tests as NOT COVERED. For each row, first name what a caller sees differently with the mutant. Then close the row in one of three ways:
  - When a caller sees a difference, add or change a test that calls the code through its public API, then run `clerk mutants --id <id>` until it exits 0. Run the one mutant, not the whole set again. When the fix also changes the code, run `clerk mutants --since-last-run`: it makes mutants only in the lines that changed after the last run, and in the lines of its open rows. Do not kill the row with a test that reads private state, a symbol exported only for the test, the order or the count of calls to a fake, the text of a log line, or the text of an error that the caller also gets with the mutant: such a test fails when the code changes in a correct way, and the audit raises it as a `coupled-test` finding.
  - When no caller sees a difference and no caller needs the code, remove the code and run the tests. A row that no test through the public API can kill often shows dead code, or a check that no input gets to.
  - Or record why no test is worth it: `clerk mutants accept <key> "<reason>"`. The key is the id in `[ ]`, `<file>:<function>` for a caller gap, the text of a group that no test runs, or the bug of a rejected proposal. The accept also closes the row in a later run while the file, the function, the operator, the text of the line and the change stay the same. `clerk mutants` then names the earlier accept, so do not accept the row again. The reason must be one a reader can check: a log line, an error text, a value that no caller reads. "Unreachable" is a claim, not a reason: say what stops the call failing, and write the test with a fake that fails when one exists. The test asserts what the caller gets: an error where it got none, a record that is not saved, an event that is not sent. Two kinds of row change nothing that a caller gets. When the caller gets an error with the mutant too, because a later step fails on the same input, accept the row and name that step. When the mutant only adds a call to a dependency and the result stays the same, accept the row and name the call.

  **A row of a guard needs a test that kills it, not an accept.** A guard is a lock or other mutual exclusion, or an auth or sign-in check. A check of a token, a permission or an address that guards access is also a guard. "Only a race shows it" is not a reason to accept such a row.

  In Go, `testing/synctest` shows a lock that lets two holders in, with no real race (the rule `no-real-clock` in `go/testing-patterns.md`). The first call holds the lock and waits in a fake on a channel of the test. The test starts the second call, calls `synctest.Wait`, and checks that the fake got one call. A mutant that gives the lock a capacity of 2 lets the second call in, so the test fails. This works for a lock that waits on a channel, such as a `chan struct{}` of capacity 1. It does not work for a `sync.Mutex`, because a goroutine that waits on a mutex is not durably blocked.

  A CALLER GAPS row is code that the task wires in and that no test of the caller runs: add a test in the caller's package. `clerk finish` refuses the task while a row in its files is neither killed nor accepted, and while a Go, Python or Elixir file of the task changed after the last `clerk mutants`. A row with no verdict (TIMED OUT, INFRA ERROR or UNSTABLE) and the INCOMPLETE row of a run that stopped at its time limit also refuse the task: run the mutant again with `--id`, or `clerk mutants` again for INCOMPLETE. When the machine is too busy to give a verdict, accept the key and name the load in the reason. When `clerk mutants` exits 1, the tests fail with the real code, so no mutant got a verdict: make them pass and run it again. `clerk finish` refuses the task until then. When it exits 3, no source file changes against its base: work that is already in a commit needs `--base <the commit before it>`. When it exits 2, it says why; `clerk finish` then lets the task through, and the rule for other languages below applies.

  **Each gate condition the task adds gets a mutant that a test kills.** A check that stops or allows something must fail a test when its condition is removed or inverted. Under KILLED, `clerk mutants` lists each changed line where a test caught a change, with the operators of those changes. When the line of the gate shows an operator that negates or removes its condition, such as `CONDITIONALS_NEGATION`, `REMOVE_LOGICAL_NOT` or `EXPRESSION_REMOVE`, a test already fails on the gate. Otherwise write one proposed mutant that removes or inverts the condition. The operators do not reach every gate. A shape that no operator makes goes in a proposals file, one JSON object for each line, with `file`, `old`, `new`, `bug` and an optional `ref`, and runs with `clerk mutants --proposals <file> --operators none`. A proposal must touch a line that the task changed. When the bug needs a line that the task did not change, for example a new check that moves above an old one, add `--proposals-anywhere`. It edits a copy, never the tree. A proposed mutant that lives refuses `clerk finish` like any other row, and so does a proposal that `clerk mutants` rejects, until a later run accepts it. A run without the proposals keeps both rows.

  For other languages, inject the violation by hand, watch it fail, and revert the injection. A test that cannot fail is worse than no test, because it reads as coverage. **Revert from a copy, never with `git checkout`** — before the task is committed, HEAD is the tree *without* this feature, so restoring a tracked file to it erases the work rather than the injection. Copy the file to the scratchpad first and put it back with `/bin/cp -f`, or commit before mutating.
- **Two values of one type must differ in a fixture.** When a test checks output that shows two values of the same type, give each one a different value. Equal values hide a swap.
- **A loop over a list needs a test with two or more items**, and the test checks each item. One item hides a loop that keeps only the first.
- **An absence assertion needs a positive partner.** `expect(x).toBeNull()` on an attribute nothing sets passes when the whole feature is deleted.
- **Moving code can silently invert a source-scanning test.** A test that locates code with `readFileSync` plus `indexOf`/`substring` bounds starts scanning nothing when the bounds cross, and passes forever.
- **Look at UI in a browser.** CSS and layout defects are invisible to a green suite. Run the app, open the page, look at it.

**An artefact you look at costs the rest of the run.** A screenshot, a rendered page or a binary read whole stays in context for every turn after it, and the audit pays for it on all of them. So look once, then make the comparison mechanical: have the probe assert the image against a reference and report a verdict, and keep only what you are still reasoning about.

**If the tests will not go green, report the real failure output.** Do not weaken the test to pass, and do not commit red.

### 4. Commit the task

```
clerk finish <n> [--retried] -- <every file this task changed>
```

It stages exactly those paths, lints the staged set, and only then sets `done: true` on the task in the task record and stages it alongside, so the progress record and the change it stands for land in one commit. **A lint finding refuses the whole step** — exit 1, the findings in the reply, the paths still staged. Each is a rule from the guidelines you already read: a comment that names code by its position in the breakdown or cites a ticket, sibling tests that belong under one umbrella, a method living apart from the file declaring its type. Each is settled by looking rather than weighing, so a finding is a defect, not an opinion to argue with: fix it and run the same `clerk finish` again. If a finding is genuinely wrong, that is a bug in the rule — say so, and fix the rule rather than working around it.

After the lint, `clerk finish` judges the design against the planned design, as *When the code leaves the planned design* says. A design refusal exits 1 like a lint finding, and keeps the paths staged the same way.

Pass `--retried` when the implementation needed more than one attempt to go green for a reason other than a typo or a missing import — not the count itself, the fact that the first shape you reached for was the wrong one. It is recorded, and with `gears` on it is one of the two signals that downshift the run.

The task record is the only place completion is recorded; the breakdown is prose, and is not rewritten. `clerk status` prints progress when you want to read it. A task record committed without its code makes a later run skip work it never did; code committed without the task record makes it redo work. `clerk finish` refuses a path that does not exist and refuses a task already done, and it never runs `git add -A` — an unrelated file left loose in the tree would otherwise be swept into your commit, and untangling that later means rewriting history.

Then write the message, which is judgment rather than mechanics:

{{variant:commit}}

The message follows section 5 of `~/.config/ai/guidelines/git/commits.md`. When the repo has its own commit rules in its instructions file, section 6 of that guideline says which rule wins, from `git config --get ai.commitRules`. Reuse a cached trailer (e.g. a Linear initiative trailer) if the repo uses one.

Two rules `clerk` cannot enforce for you:

- **One commit per task**, preserving granularity.
- **One concern per commit.** If a task produced both a behaviour-preserving restructure and a feature, land the restructure first as its own commit, then the feature on top. That ordering also lets you prove the restructure by running the *pre-existing* tests against it alone.

### 5. Report and continue

Tick the acceptance criteria you actually walked in this task's section of the breakdown — that is the only per-criterion evidence a reviewer of the finished branch gets, and `clerk finish` stages the file for you once you have edited it. `clerk status` counts them and flags any task marked done that still carries an unwalked criterion; it never refuses on that, because whether a criterion is genuinely met is your judgment rather than a box count.

Say what landed in one or two lines and act on finish's `after_commit`. **Write those lines for someone reading the whole window afterwards rather than watching it arrive** — this run may be one of a wave firing in parallel, and the only reader may be someone scrolling back hours later.

**Then read the task back for the two signals that the breakdown was wrong about it.** Both are things you have just observed, and both mean the same thing — the theory is not landing where the breakdown said it would:

- **The implementation needed more than one attempt to go green**, for a reason other than a typo or a missing import. Not the count itself: the fact that the first shape you reached for was the wrong one.
- **`clerk finish` refused the task on a lint finding.** The guidelines were loaded and still not followed, which is them not landing rather than a rule being obscure. A design refusal counts here as well: the plan did not foresee what the code needed.

**Report either in the task's line whatever `gears` says.** It is a fact about the run, and it is exactly what someone deciding whether to trust the branch wants and cannot recover from the diff. Say the first with `--retried` on `clerk finish` as well; the second was clerk's refusal and is already on the record.

**With `gears` on, either one downshifts the run**: every task from here pauses after its tests, the way a low-certainty task does, regardless of what the breakdown assessed it as. It upshifts again after two consecutive tasks go green first try with a clean lint — say so when it does. `clerk step` computes the gear from the record and reports it as `gear`; announcing it is yours.

The upshift is not a courtesy. A run that only ever slows down finishes every story at its slowest, and a pause that arrives on every task carries no information — which is how a pause becomes a keystroke someone acknowledges without reading, and how the flag stops buying anything at all.

**When `gears` is on and nobody answers a pause, the run stops there**, which is what the flag was turned on for. Leave the branch as it is; do not turn `gears` off mid-run to get past your own pause.

Stop and ask only when something genuinely needs a decision, and when you do, **state the decision and stop** rather than asking and waiting. Leave the branch where it is and say what you would need to continue. Either way, do not guess your way past a decision to keep the run moving.

### When the run is one deliverable of a story

A breakdown at `tasks/<story>/<deliverable>/tasks.md` is one deliverable of a larger story. Other runs build the other deliverables of the story, and the deliverables of other stories, at the same time as this run or after it. One orchestrator session coordinates all of them. Send the orchestrator a message in the cases below. After a tell, continue. After an ask, end your turn: the answer arrives as your next prompt.

{{variant:message}}

A change affects another deliverable when the `tasks.md` or the `design.yaml` of another deliverable names the thing that changed. Before you decide, search for the name in each plan folder under `tasks/`: the other folders of `tasks/<story>/`, and the folders of the other stories. Leave out `tasks/completed/`, because its stories are done.

Send a tell, then continue, when you:

- change a name, a type, a function signature, a schema, a route, an event or a config key that another deliverable names
- build work that the plan gives to another deliverable
- leave out work that another deliverable expects from this one
- change a file that the tasks of another deliverable also change
- rewrite the history of the branch, with `clerk fixup` or a rebase, after another deliverable started on it. `tasks/<story>/plan.yaml` gives that deliverable this one as its `base`.
- finish the run. The orchestrator checks the task record and the commits itself, so this message only tells it to look.

Send an ask, then end your turn, when:

- the scope is wrong, as the start of this step describes
- you must change code that another deliverable owns
- the next step cannot be undone: a change to rows that already exist, an external send, a change to permissions, or a change to a public contract
- you need something from another deliverable that is not built yet
- you cannot continue: `clerk step` returns `blocked: true`, or the tests stay red after more than one real attempt

Give each message one subject. Start it with the deliverable and the kind, for example `check-a-code: tell`. Then say what changed or what you ask, why, and which deliverables it affects. Name a deliverable of another story by its folder, for example `tasks/<other-story>/<deliverable>`. An ask also gives the options and your recommendation.

Do not send a message for:

- a design change that no other deliverable names. `clerk design note` records it.
- progress. The task record shows it.
- a question that the code, the guidelines, the plan or `tasks/<story>/decisions.md` answers. The orchestrator records its decisions in that file.

A message from the orchestrator can arrive while you work: an answer, a change from another deliverable, or a change to your plan. Act on it before your next task, not in the middle of the current one. A message that tells you to hold stops the run at once.

