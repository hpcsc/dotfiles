# Inside clerk

This page shows how the implement skill and clerk fit together. It is for someone who is about to change them. Green marks what clerk decides from evidence. Terracotta marks what the model judges. The method README uses the same two fills.

The whole design is one split. A clerk command does anything a program does more reliably than a prompt. That covers which test command wins and which task is next. It also covers whether a green receipt describes the tree that is about to land, and what step comes next. The model still writes the code, reviews it, and decides that a fix is right.

## The problem, and the one idea

The obvious way to make a model follow a procedure is to write the procedure down and give it to the model. This half works. A model follows only part of a long list, and a skipped step is silent. Nothing later in the run knows that step 4 never happened. The run continues, and the gap appears at review or after it.

clerk stores the position nowhere. There is no counter and no checklist. Every turn asks the same question. clerk works the answer out again from the repository each time:

```mermaid
flowchart LR
  P["the procedure, in a file<br/>read once at the start"]:::plain --> M["the model"]:::you
  M --> X["step 4 skipped:<br/>nothing notices"]:::plain
  C["clerk step<br/>asked again every turn"]:::clerk --> M2["the model"]:::you
  M2 -->|"do that one thing, then ask again"| C
  C --> Y["step 4 skipped:<br/>the answer is step 4"]:::clerk
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
```

Everything else on this page follows from that. There are eleven steps in a fixed order. The code that answers "is this step done?" is that step's **row**. The whole pass over one request is a **run**. The records clerk keeps for a run are its **ledger**.

## Two ways a step can be finished

clerk checks a step against the repository whenever it can. Some steps are not visible there. Nothing in git shows that someone read the guidelines and thought about them. Nothing in git shows that someone re-read the request against the branch and found a match.

For those steps there are two options: trust the model in silence, or ask the model to state the claim. clerk asks for the claim and records it. When the claim is about the code, clerk records it *against* that code. A change to the code then withdraws the claim.

```mermaid
flowchart TD
  Q{"can the repository<br/>show this step was done?"}:::plain
  Q -->|yes| D["derived — clerk looks:<br/>git, a file, or the log<br/>of commands that have run"]:::clerk
  Q -->|no| A["asserted — the model states it:<br/>clerk step done verify-run"]:::you
  D --> DR["finished, and worked out<br/>again on every call"]:::plain
  A --> W["written down, with the code<br/>it was said about"]:::plain
  W --> T{"is the claim<br/>about the code?"}:::plain
  T -->|"the audit · the request re-read · verify"| E["the code changes,<br/>the claim expires,<br/>the step comes back"]:::clerk
  T -->|"a pause shown · nothing to learn"| K["it stays finished"]:::plain
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
```

The two fills mark this split on every diagram below. Green is where clerk decides. Terracotta is where the model decides. This is also why an assertion is never a bare flag: nothing can withdraw a claim that carries no code.

The same rule shapes the rest. `clerk finish` asks which files a task owns and does not read `git status`. Git does not show what someone meant to change.

The plan lives in two files. A person writes the **breakdown**, `tasks/<story>.md`. clerk keeps the per-task state in the **task record**, `tasks/<story>.json`. clerk therefore never edits prose it did not write. A **receipt** records that the suite passed and what it passed against. Without that second part, "the tests pass" describes a moment and not the branch.

## One call, repeated

Here is that loop in full, with the parts that are not obvious. `clerk step` gathers the repository's facts inside its own process. It does not run other commands to get them. The model's next move is a different command, the one the reply names in `done_by`. Four of those commands return the step that follows, so one call both closes a step and asks for the next.

A stopped run needs nothing to start it again. The next call is the call the run makes anyway.

```mermaid
sequenceDiagram
  autonumber
  participant M as model, running the skill
  participant S as clerk step
  participant C as clerk, the dispatcher
  participant L as ledger and git
  M->>S: clerk step start slug --request "…"
  S->>L: write runs/slug/run.json
  loop until step is finished
    S->>L: prepare, in-process: run.json, tasks/, the receipt, git
    L-->>S: facts: flags, code tree, receipt, run
    S->>S: evaluate the row table top-down
    S-->>M: step, instructions, done_by, stop, blocked
    M->>M: do that one step, nothing after it
    M->>C: the command done_by names (finish, receipt, land …)
    C->>L: run it, append events.jsonl, write what it records
    C->>S: finish, isolate, land, learn: next_step, in-process
    C-->>M: reply, with next or after_commit
  end
```

**Where it lives:** link/common/dot-local/bin/clerk-step (main) · lib/clerk/domain/ledger.py (build_ctx) · lib/clerk/procedures/steps.py (current_step, evaluate, present) · method/implement/body.md, section "The loop"

**When to change it:** To add a field to every reply, change `present` in lib/clerk/procedures/steps.py. To change what a fresh call resolves first, change `build_ctx`.

## The step table and what closes each row

The eleven steps, in order. `clerk step` reads them from the top and returns the first step that is not done.

Some claims carry the *code tree* they describe. The code tree is the file listing at HEAD, minus the breakdown files under `tasks/`, hashed. clerk compares by the code tree and not by the commit. A run can therefore commit its own breakdown, such as the archive or the write-up, and keep a green suite. Any change to the code still makes that suite stale.

```mermaid
flowchart TD
  start["start<br/>run.json exists"] -->|"clerk step start"| ground
  ground["ground<br/>a guidelines --caller run is in the event log<br/>tree clean, else blocked"] -->|"clerk guidelines --caller"| isolate
  isolate["isolate<br/>the current branch is the slug"] -->|"clerk isolate"| decompose
  decompose["decompose<br/>breakdown bound, task record lint clean"] -->|"clerk step done decompose --tasks-file"| build
  build["build N, once per task<br/>done in the task record and the tree clean"] -->|"clerk finish N -- files, then the commit"| build
  build -. "gears on and the task is hard:<br/>pause N until --done pause N" .-> build
  build -->|"no task left open"| suite
  suite["suite<br/>a passing receipt at this code tree"] -->|"clerk receipt --passed"| audit
  audit["audit<br/>accepted at this code tree"] -->|"clerk audit round … accept"| match
  match["match-request<br/>the request re-read against the branch"] -->|"clerk step done match-request"| verify
  verify["verify-run<br/>clerk verify clean, not_checked reviewed"] -->|"step runs verify itself<br/>--done verify-run"| land
  land["land<br/>archived; integrated when asked"] -->|"clerk land"| learn
  learn["learn<br/>an entry written, or --done learn --none"] -->|"clerk learn"| fin["finished<br/>run.json: finished true"]
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
  classDef file fill:#FFFFFF,stroke:#9AA39D,stroke-width:1px,color:#1B1F1D
  class start,ground,isolate,build,suite,audit,verify,land,fin clerk
  class decompose,match,learn you
```

Two labels on the diagram need more detail. *Gears* is an optional flag. With gears on, a task that the breakdown marks as low certainty or high blast radius stops once its tests are red. A person then sees those tests before anyone writes code. *`not_checked`* holds what `clerk verify` ran but cannot judge. Two examples are a symbol that only prose mentions, and a task that owns no file of its own. clerk leaves those for a person and does not count them as clean.

**Where it lives:** lib/clerk/procedures/steps.py: ROWS and the row_* functions · clerk-step: the DONE handlers · method/clerk-step.md, section "The step table"

**When to change it:** A new row needs four things:

- a `row_<name>` function that returns `row(id, done, …)`
- a place in ROWS
- a step file under method/implement/steps/
- a section in tests/clerk-step-test.sh

## Four places state lives, and who writes each

There are four places and not one, because each has a different owner and a different lifetime. The team's decisions need review, so git tracks them and they go into the commits. One machine's preferences concern nobody else, so they sit in a gitignored file.

What clerk records is neither of those. A tracked ledger dirties the tree on every write, and the step table reads a clean tree as its signal that a task is committed. A tracked ledger also puts session records in front of reviewers, where the model can edit them.

So the ledger lives under `.git`. What one checkout knows sits in that checkout's git dir. What the run knows sits in the common git dir, because a run's last steps happen in the main checkout after the worktree is gone.

```mermaid
flowchart LR
  subgraph T["tasks/ — tracked, team decisions"]
    bd["story.md<br/>the breakdown"]
    sc["story.json<br/>task record: depends_on, done"]
    cj["clerk.json<br/>flag defaults"]
    tc["test-commands.json"]
    lp["learnings.md"]
  end
  subgraph E["tasks/.environment — gitignored, this machine"]
    env["test_command, go_tool_prefix,<br/>flag overrides, worktree_dir"]
  end
  subgraph G["&lt;git-dir&gt;/clerk/ — this checkout"]
    rc["receipt.json"]
    ar["archived.json"]
    tr["tasks/story/N.json<br/>files each task staged"]
  end
  subgraph R["&lt;git-common-dir&gt;/clerk/runs/slug/ — this run"]
    rj["run.json<br/>request, harness, finished<br/>done · breakdown · match_request · land"]
    ev["events.jsonl<br/>every logged command"]
    vl["verify-log.jsonl<br/>which check fired, each time"]
    aj["audit.json<br/>rounds, live round, acceptance"]
    sh["shown.json<br/>which step text this session saw"]
    pl["progress.log · progress.jsonl<br/>runner.json"]
  end
  finish["clerk finish"]:::clerk -->|marks done, stages| sc
  finish -->|records| tr
  receipt["clerk receipt"]:::clerk --> rc
  land["clerk land"]:::clerk -->|archive record| ar
  land -->|land| rj
  logged["every logged command"]:::clerk -->|appends| ev
  step["clerk step start · --done"]:::clerk -->|done · breakdown · match_request| rj
  step -->|the step text it printed| sh
  step -->|appends, at the verify-run row| vl
  audit["clerk audit"]:::clerk --> aj
  run["clerk audit run"]:::clerk --> pl
  model["the model"]:::you -->|ticks criteria| bd
  model -->|clerk learn| lp
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
  classDef file fill:#FFFFFF,stroke:#9AA39D,stroke-width:1px,color:#1B1F1D
```

**Where it lives:** lib/clerk/base/repo.py: Repo.state_dir, Repo.ledger_dir, run_records_dir, ledger_log · lib/clerk/domain/ledger.py: Run · method/clerk-step.md, section "Ledger"

**When to change it:** Put a new per-run fact in the ledger through `Run.put` or `Run.mark`, from a procedure module and not from a command. Never put it in tasks/. A tracked ledger dirties the tree on every write and puts session evidence into pull requests.

## The log, and the record

A derived step must answer a question like this one: has `clerk guidelines` run for this run, and did it name a caller pattern? Git holds no answer. The cheapest answer is to write one line each time one of clerk's own commands ends. Every question of that kind then becomes a search of that list.

The dispatcher appends one line for each of the nine commands that change something. The line holds the command, its arguments, its exit code, the time, and HEAD. clerk does not log reads. `clerk step` alone runs several times for each step, and its lines hide everything else.

```mermaid
flowchart LR
  G["clerk guidelines --caller"]:::clerk --> ev
  F["clerk finish N"]:::clerk --> ev
  X["clerk fixup"]:::clerk --> ev
  L["clerk learn --title"]:::clerk --> ev
  O["isolate · receipt<br/>verify · land · lint"]:::clerk --> ev
  ev["events.jsonl<br/>one line per command"]:::file
  ev -->|"did guidelines run, and<br/>name a caller pattern?"| rg["the ground step<br/>is finished"]:::plain
  ev -->|"was a task retried, or<br/>refused by the lint?"| rp["slow down — pause<br/>on the hard tasks"]:::plain
  ev -->|"was a learning written?"| rl["the learn step<br/>is finished"]:::plain
  ev -->|"which fixups found a<br/>task boundary drawn wrong?"| rb["what this run tells<br/>the next plan"]:::plain
  ev -->|"when did each<br/>command run?"| rs["how long each<br/>step took"]:::plain
  D["clerk step done &lt;id&gt;"]:::you --> rj
  LD["clerk land"]:::clerk --> rj
  rj["run.json — what the model claimed,<br/>each with the code it claimed it about"]:::file
  rj -->|"read straight back,<br/>nothing to replay"| ra["decompose · match-request<br/>land · the cached verify pass"]:::plain
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
  classDef file fill:#FFFFFF,stroke:#9AA39D,stroke-width:1px,color:#1B1F1D
```

clerk keeps a log, and not one flag for each question, because new questions arrive later. Nobody planned for the question "how many fixups found a task boundary drawn across one file?". The lines were already there, and the answer came from a new read of the same file. The right side of the diagram can therefore grow while the left side stays the same.

A log is slow to read at a glance. The question "where is this run?" needs one look, not a replay. So clerk writes what the model claims into `run.json`. It reads that record straight back. Each side pays for the other. The log answers questions nobody asked yet. The record answers the question asked now.

The ground step finishes when a `clerk guidelines --caller` run appears in the log. The learn step at the end accepts either source: a `clerk learn add` in the log, or the model's word that the run has nothing to learn. The reply names the source, so nobody must guess whether clerk saw the evidence or was told.

`verify-log.jsonl` is a second log. It answers a question the first log cannot. The event log records that `clerk verify` ran and its exit code, but not which checks reported a problem. The question "is this step worth what it blocks?" needs those checks. Nothing in clerk reads this log. It is there for a person who compares many runs.

The audit keeps its own file because it needs both halves at once. Its list of finished rounds only grows. clerk rewrites a round still in progress each time a review agent returns. Several threads do this at the same time. If each of those writes also rewrote the run's identity, two threads can lose one another's updates.

**Where it lives:** clerk: LOGGED · lib/clerk/base/repo.py: ledger_log · lib/clerk/domain/evidence.py: events, guidelines_read, task_signals, gear, learn_written, fixup_ambiguities · method/clerk-step.md, section "The event log"

**When to change it:** Derive a fact that a clerk command already produces. Do not assert it. Add a reader beside `guidelines_read` instead of a `step done` handler. Assert only what no command can see. A new command in `LOGGED` costs one set entry. Removal of a command from `LOGGED` silently breaks every reader that folds it.

## Files, and which imports which

There is one dispatcher and one executable for each command in `bin/`, and one package of modules, `lib/clerk/`, with a folder for each layer: `procedures`, `domain`, `adapters` and `base`. Each command holds only its arguments and its replies. It reads its arguments with the `Parser` of clerk.base.lib, calls a module, and prints what the module gives back. The work is in the modules. Each verb of a command calls one function of a procedure module. A verb that closes a step also calls `next_step`, to add the next step to its reply. A command imports only `build_ctx` and `CALLERS` from the domain, and it writes no ledger itself. So a command that needs what another one knows imports the module and does not run the command. Each import goes by path, so it works whether the tree is stowed or not.

A module never ends the process. When the work cannot go on, the module raises `ClerkError`. When the work refuses, the module raises `Refusal` with its reply. Each command file ends in `call_main(main)`, which prints the two in the same form for every command: the message of a `ClerkError` on stderr, and the reply of a `Refusal` as JSON, each with its exit code. Every git call goes through `git` in clerk.base.lib.

Two places still run a program on purpose. The dispatcher runs the executables, and the step table runs `clerk <command> --help` to quote the usage of each command that a step names. Nothing calls back up the stack. A failure is therefore one stack trace, and not a reply parsed out of another command's stdout.

```mermaid
flowchart LR
  subgraph D["dispatcher"]
    core["clerk<br/>runs clerk-&lt;name&gt;, logs the ones that are evidence,<br/>embeds the next step in four replies"]
  end
  subgraph P["commands: clerk-&lt;name&gt;, arguments and replies"]
    step["clerk-step"]
    audit["clerk-audit"]
    mech["prepare · status · finish · receipt<br/>isolate · verify · land"]
    others["stats · lint · guidelines · learn · fixup<br/>story · feature · watch · design · mutants"]
  end
  subgraph S["modules: lib/clerk/, the work"]
    lib["clerk.base.lib<br/>call_main, ClerkError, Refusal, Parser, git"]
    repo["clerk.base.repo<br/>Repo, the facts prepare assembles, the event log"]
    settings["clerk.base.settings<br/>languages, test commands, run flags"]
    tasks["clerk.procedures.tasks<br/>the task record: status, next task, finish, receipt"]
    verify["clerk.procedures.verify<br/>the mechanical checks"]
    landm["clerk.procedures.land<br/>isolate, the land checks, landing"]
    ledger["clerk.domain.ledger<br/>Run, Ctx, build_ctx, event readers"]
    claim["clerk.base.claim<br/>Claim: a statement that holds at one code tree"]
    auditm["clerk.domain.audit<br/>Audit: rounds, decisions, acceptance; the refute rule"]
    roundm["clerk.procedures.audit_round<br/>the phases of one round, its summaries"]
    runnerm["clerk.procedures.audit_runner<br/>Runner: the process that drives a round"]
    surv["clerk.domain.survivors<br/>Survivors: the mutants that no test kills, and the accepts"]
    mutation["clerk.procedures.mutation<br/>a run of the mutants tool, kept for the run"]
    mutm["clerk.adapters.mutants<br/>runs the mutants tool, and reads the changed lines"]
    lintm["clerk.procedures.lint<br/>the convention rules over the changed lines"]
    storym["clerk.procedures.story<br/>the state of each deliverable and story"]
    stackm["clerk.procedures.stack<br/>the stack of a story, and its PRs"]
    featm["clerk.procedures.feature<br/>a feature: its goals and stories"]
    others_m["clerk.procedures.learn · clerk.procedures.fixup · clerk.procedures.guidelines<br/>clerk.procedures.progress"]
    planm["clerk.domain.planned_design<br/>PlannedDesign: the design a run binds, its notes; the design rules"]
    dchm["clerk.procedures.design_changes<br/>the built design against the planned one,<br/>the notes of a run"]
    designm["clerk.adapters.design_reader<br/>reads the built design, compares, draws"]
    steps["clerk.procedures.steps<br/>the row table, instructions, the status of a run"]
    runm["clerk.procedures.run<br/>start a run, bind its breakdown,<br/>record the judged steps, remove it"]
    evid["clerk.domain.evidence<br/>the readers of the evidence log"]
    method["clerk.procedures.method<br/>variant and include renderer"]
    panel["clerk.procedures.audit_panel<br/>lenses, remits, refuters"]
    harness["clerk.adapters.harness<br/>spawn claude -p or opencode"]
    render["clerk.procedures.render<br/>Out and Progress, beat file"]
    st["clerk.procedures.stats<br/>time and tokens"]
  end
  core -->|"runs, as a process"| P
  core -.->|"next step, in-process"| steps
  step --> steps --> ledger --> repo --> lib
  step --> runm --> steps
  steps --> evid --> ledger
  repo --> settings
  ledger --> claim
  repo --> claim
  steps --> auditm --> claim
  tasks --> surv --> mutm
  tasks --> planm --> designm
  tasks --> lintm
  steps --> planm
  steps --> method
  steps --> tasks
  steps --> verify
  mech --> repo
  mech --> tasks
  mech --> verify
  mech --> landm --> repo
  audit --> roundm
  audit --> runnerm --> roundm
  roundm --> auditm
  roundm --> panel
  roundm --> st
  roundm --> steps
  runnerm --> render
  runnerm -.-> harness
  others --> lintm
  others --> storym
  others --> stackm --> storym
  others --> featm --> storym
  others --> others_m
  others --> mutation --> surv
  others --> dchm --> planm
  dchm --> tasks
  others --> lib
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
  classDef file fill:#FFFFFF,stroke:#9AA39D,stroke-width:1px,color:#1B1F1D
  class core,step,audit,mech,others clerk
```

**Where it lives:** link/common/dot-local/bin/ for the dispatcher and the commands · link/common/dot-local/lib/clerk/ for the modules · lib/clerk/base/lib.py for what every command does the same way

**When to change it:** A new command is a new clerk-<name> executable. Its first docstring line must read `clerk <name> — …`, and the dispatcher then lists it with no other change. The executable puts `lib/` on `sys.path`, reads its arguments with `Parser`, calls a module of `lib/clerk/procedures/`, prints the reply, and ends in `call_main(main)`. Put the work in the module, and raise `ClerkError` or `Refusal` there, never `die` or `emit`, so that another command can call the module and go on. A new module goes in the folder of its layer, and `scripts/lint-clerk-layers.py` reads the layer from that folder. The script fails when a module is in no layer folder, when an import points up a layer, when a module ends the process, runs git itself or starts a command, and when a command does not end in `call_main(main)`. It also fails when a command imports from the domain or the adapters, or writes a ledger itself. `task common:test` runs it, and so does CI.

## The types, and what each one owns

A rule that holds no state is a function. A concept that has a record, and rules over that record, is a type, and the type holds those rules. A reader then finds each rule beside the data that it decides on. A type also earns its place where something must be kept between calls: the answers of one checkout, or a walk in progress. Ten types carry a run between commands, and each owns one thing. The rest are local to one file: a markup renderer, the audit's prompt builder, and an argument parser.

```mermaid
classDiagram
    class Repo {
        one checkout, as it stands now
        +work_tree
        +head_sha
        +ledger_dir
        +code_tree(rev)
        +receipt_state(state, head)
    }
    class Run {
        one run's records on disk
        +read()
        +write()
        +put()
        +mark()
        +claim(step)
        +record_claim(step, code_tree)
    }
    class Claim {
        a statement that holds at one code tree
        +code_tree
        +holds_at(code_tree)
    }
    class Audit {
        the review of one run
        +rounds
        +live
        +acceptance
        +begin()
        +close_round()
        +accept()
        +decide()
    }
    class Survivors {
        the mutants of a run that no test kills
        +save(result)
        +accept(key, reason)
        +accepted(rows)
        +open_in(root, sources)
    }
    class PlannedDesign {
        the design a run binds, and its notes
        +bind(planned)
        +note(name, reason)
        +confirm(note_id)
        +record_words(table)
        +findings(design, last)
    }
    class Ctx {
        what one call resolved
    }
    class Runner {
        the process driving a round
        +phase_started(phase)
        +agent_landed(job, reply)
        +incident(kind)
    }
    class Out {
        what a watcher sees
        +step()
        +result()
        +event()
    }
    class Progress {
        one thing that happened
        +kind
        +cost_usd
        +seconds
    }
    class facts["prepare() — every fact, as one object"]
    facts ..> Repo : holds one for the assembly
    Ctx *-- Run : contains
    Run ..> Claim : records and reads
    Repo ..> Claim : judges the receipt as one
    Audit ..> Run : reads and writes audit.json of
    Audit ..> Claim : records its acceptance as one
    Runner ..> Audit : records each reply in
    Audit ..> Survivors : refuses an acceptance over open ones
    PlannedDesign ..> Run : keeps design.json in the folder of
    Ctx ..> facts : resolved by
    Runner *-- Out : contains
    Runner ..> Run : records its round
    Out ..> Progress : draws it, and records it
```

**`Repo`** (clerk.base.repo) is one checkout and the git facts about it. It asks git each question at most once. To ask once, something must keep the answer, and a plain function over a cwd has nowhere to keep it. The facts also share their git questions. The common dir sits behind the repo root, the runs directory, and the ledger alike. Separate functions therefore ask git the same thing several times in one call. The plain functions stay as the interface, and each one holds a `Repo` for the length of its own work.

**`Run`** (clerk.domain.ledger) is the directory under `<git-common-dir>/clerk/runs/<slug>/` and the reads and writes over it. Every per-run fact goes in through `put` or `mark`, and every claim goes in through `record_claim`.

**`Claim`** (clerk.base.claim) is what the model states about a step, with the code tree that the statement holds at. `holds_at` is the one place that compares a claim with the code tree of HEAD. The request match, the review of verify, a clean verify, the audit acceptance and the receipt are claims. A commit that changes the code tree makes each of them stale in the same way.

**`Audit`** (clerk.domain.audit) is the review of one run: its rounds, the live round, the decisions of a person, and the acceptance. It holds the rules of the review. A round begins only when no round is live, unless `--restart` starts it over, and only when the last round earned another, unless `--another` gives a reason. A round closes only on a green suite and a clean tree, within the planned number of rounds. An acceptance needs the planned number of rounds, a round at this code tree when the last round earned another, and no open survivor in the files that changed after the last round. `--early` with a reason skips the first two. A method that refuses raises `Refusal` with the reply, and `clerk audit` turns it into exit 3. The refute rule is the function `tally`, because it holds no state. `save` locks the file, and it keeps each key that another process changed and this one did not. A decision that a person records while a runner drives a round therefore stays. Write audit.json only through `Audit.save`.

**`Survivors`** (clerk.domain.survivors) is the record of the mutants of one run that no test kills: mutants.json, the accepts in mutants-accepted.jsonl, and how each row closed in mutants-closures.jsonl. It merges each run of the mutants tool into the record, and it answers which rows stay open in a set of files. `clerk finish` asks it with `check_finish`, and the audit acceptance asks it with `open_in`. clerk.adapters.mutants only runs the tool and reads the changed lines, and it does not know the record.

**`PlannedDesign`** (clerk.domain.planned_design) is the design that a run binds before the build, and the notes that change it: design.json. A note gets a reason when the run records it, and a confirmation when a design check judges it. The design rules are functions beside it, because they hold no state: a type that the plan does not name, a planned type that no task built, and an export that nothing uses. The design check at `clerk finish` lives beside it, and it asks clerk.adapters.design_reader for the built design. clerk.adapters.design_reader reads the built design from the code, compares two built designs, and draws them. It does not know the record.

**`Ctx`** (clerk.domain.ledger) is what one call resolved: the facts from `prepare`, and the run this tree belongs to. `clerk step` passes it to the rows, so each row gets its answers and does not fetch them.

**`Runner`** (clerk.procedures.audit_runner) is the process that walks the phases of one audit round. It writes its own record as it goes, so a round that starts again knows what finished before.

**`Out`** and **`Progress`** (clerk.procedures.render) are the two halves of how clerk shows a run. `Progress` is one thing that happened, and it holds its numbers as numbers. `Out` draws the line and writes the record. Three readers need this: the person who watches, the status line, and `clerk watch`. Only the first needs the line.

**Two rules a change here has to keep:**

**A `Repo` answers for the checkout as it stood when someone made it.** Hold one across a stretch of code that only reads. Take a new one after anything that moves a ref: a commit, a switch, or a rebase.

`clerk.procedures.land` is the worked example. `land_checks` holds one, because it reads and writes nothing. `land` takes one for each phase, and a fresh one on each side of its rebase. That check exists only to see whether HEAD differs across the rebase. One instance answers the second read from the first, and the check then always passes. The other option is a `Repo.moved()` call after each change. That puts the rule back in the caller's memory, where a missed call is silent.

**Progress travels as a record and not as a line.** A later reader needs a cost, a duration, and the name of the agent. Each of those is a field on `Progress`. Never match one back out of the drawn text. clerk rounds that text to the cent, so a turn that costs less than one cent adds nothing to the total. An error message that holds a `$` also reads as a cost.

**Where it lives:** lib/clerk/base/repo.py: Repo · lib/clerk/domain/ledger.py: Run, Ctx · lib/clerk/base/claim.py: Claim · lib/clerk/domain/audit.py: Audit · lib/clerk/domain/survivors.py: Survivors · lib/clerk/domain/planned_design.py: PlannedDesign · lib/clerk/procedures/audit_runner.py: Runner · lib/clerk/procedures/render.py: Out, Progress

**When to change it:** Record a new claim with `Run.record_claim`, and judge it with `Claim.holds_at`. Do not compare a code tree by hand. Add a new fact about the checkout as a `Repo` member. Do not add a plain function that runs git, because `Repo` must be the only thing here that asks git about the repository. Add a new `Progress` kind for anything a walk must report. `clerk watch` then reads it and needs no new prefix.

## A command's round trip through the dispatcher

`clerk` itself does almost nothing. It finds `clerk-<name>` and hands control to it, the way git finds `git-<name>`. A new command is therefore a new executable, and nothing needs to be told that it exists.

Two things make the dispatcher more than a lookup. A command that counts as evidence must leave a trace. For those, the dispatcher runs the command as a child and writes the log line after the command ends. Four commands close a step. For those, the dispatcher works out the next step in its own process and adds it to the reply. For every other command the dispatcher replaces itself with the command, which costs nothing.

The dispatcher resolves the ledger before the command runs, not after. `land --integrate` ends on a branch that no longer names the run. The dispatcher never logs a usage error, which is exit 2 in every command, because a mistyped call is not evidence of anything.

```mermaid
flowchart TD
  cmd["clerk &lt;name&gt; args"]:::plain --> found{"clerk-&lt;name&gt; on PATH,<br/>or beside clerk?"}
  found -->|"no"| unknown["unknown command, exit 2"]:::plain
  found -->|"yes"| lg{"in LOGGED?<br/>isolate finish receipt verify land<br/>guidelines lint fixup learn"}
  lg -->|"no"| exec["exec it: its stdio and exit are clerk's"]:::clerk
  lg -->|"yes"| runit["resolve ledger_dir first,<br/>then run it, capturing the reply"]:::clerk
  runit --> log["ledger_log: cmd, argv, exit, at, head<br/>to events.jsonl — never for exit 2"]:::clerk
  log --> nxt{"in INLINE_NEXT, exit 0?<br/>finish isolate land learn"}
  nxt -->|"yes"| embed["next_step(build_ctx()) in this process,<br/>added as next, or after_commit for finish"]:::clerk
  nxt -->|"no"| out["print the reply, exit with the command's code"]:::clerk
  embed --> out
  reads["prepare, status, step, audit …<br/>are reads: never logged"]:::plain
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
  classDef file fill:#FFFFFF,stroke:#9AA39D,stroke-width:1px,color:#1B1F1D
```

**Where it lives:** link/common/dot-local/bin/clerk: LOGGED, INLINE_NEXT, run_logged

**When to change it:** Put a command into LOGGED when its run must count as evidence for a row. The row then reads it through an event reader in lib/clerk/domain/ledger.py, such as `guidelines_read`.

## The audit is a second machine of the same shape

The audit reviews the finished branch with agents and not with rules. A *lens* is one agent. It covers one angle over one language, and the angles are semantic, guidelines, concurrency, performance, and tests. A *refuter* gets a single finding and must disprove it. Only a finding that survives that argument reaches the report.

`clerk audit next` hands out one phase's jobs with every prompt resolved. `clerk audit record` takes the replies and advances the phase. `clerk audit run` walks that loop and starts a headless harness only where it needs a judgment. It writes each reply to the live round as the reply arrives. A round that someone killed then starts again with only the jobs that remain.

The walk runs in a process that no command owns. `clerk audit run` forks it twice, so its parent is init, and then only copies what it prints. A guard that stops the command therefore stops the wait and not the round. Claude Code's low-memory guard is one such guard. `clerk audit wait` waits for the round again and ends on its summary. `clerk audit stop` ends the round.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> scope
  scope --> review: one agent lists files and languages
  review --> dedupe: lenses per language and remit, concurrent
  review --> refute: one candidate, nothing to group
  review --> report: no candidate
  dedupe --> refute: one agent groups same-defect findings
  refute --> report: refuters, concurrent, a worktree each for runtime claims, one reader for quality claims
  report --> done: one agent ranks what survived
  done --> [*]: clerk audit round --report, then accept
  note right of refute
    a refuter that could not run has refuted nothing
    majority of usable verdicts decides
  end note
  note right of done
    another round is earned only by a surviving
    high, or medium runtime, finding not declined
  end note
```

**Where it lives:** lib/clerk/domain/audit.py: Audit, tally, earns_another · lib/clerk/procedures/audit_round.py: open_audit, begin_round, next_phase, record_phase, close_round · lib/clerk/procedures/audit_runner.py: Runner, drive, launch, relay, wait, stop, status · lib/clerk/procedures/audit_panel.py: LANG, remit_for, build_panel, refute_jobs · lib/clerk/adapters/harness.py: run_job, run_batch · method/audit-implement/prompts/ and schemas.json

**When to change it:** Change a rule of the rounds, the decisions or the acceptance in `Audit`, and the refute rule in `tally`. Change what a lens gets, or how many refuters a claim gets, in lib/clerk/procedures/audit_panel.py. That change reaches both harnesses at once. Change how clerk starts an agent in `_argv` and `_envelope` in lib/clerk/adapters/harness.py, and nowhere else.

## Where the words the model reads come from

clerk generates everything the model reads from sources under `method/`. The *harness* is the tool that runs the model, either Claude Code or opencode. The harness loads a skill file at the start, and that file holds only what is true before any step runs. Each step's method is its own file, and clerk renders it when the run reaches that step.

Both paths use one resolver. A *variant* is a piece of prose that differs by harness. clerk keeps a variant apart so the shared text stays one copy. One resolver means a variant renders the same way in the skill and in the reply.

```mermaid
flowchart LR
  body["method/implement/body.md<br/>the shape, the loop, the flags"]:::file
  variants["method/implement/variants/&lt;harness&gt;/*.md<br/>what differs per harness"]:::file
  shared["method/shared/*.md<br/>prepare, injection defence"]:::file
  stepsf["method/implement/steps/&lt;step&gt;.md<br/>one file per row"]:::file
  gen["scripts/gen-skills.sh<br/>strict: an unresolved marker fails"]:::clerk
  cs["clerk step<br/>lenient: a missing fragment is named in place"]:::clerk
  method["lib/clerk/procedures/method.py<br/>variant · include · quote · var"]:::clerk
  skillc[".claude/skills/implement/SKILL.md<br/>generated, do not edit"]:::file
  skillo[".config/opencode/skills/implement/SKILL.md<br/>generated, do not edit"]:::file
  reply["instructions in the step reply<br/>full text once per session, then a pointer"]:::you
  body --> gen
  variants --> gen
  shared --> gen
  gen --> method
  gen --> skillc
  gen --> skillo
  stepsf --> cs
  variants --> cs
  shared --> cs
  cs --> method
  cs --> reply
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
  classDef plain fill:#EEF0EC,stroke:#5C645F,stroke-width:1px,color:#1B1F1D
  classDef file fill:#FFFFFF,stroke:#9AA39D,stroke-width:1px,color:#1B1F1D
```

**Where it lives:** scripts/gen-skills.sh · lib/clerk/procedures/method.py · lib/clerk/procedures/steps.py: instructions_for, instructions_text · Taskfile: `task common:gen` and `gen:skills:check`

**When to change it:** Edit the source under method/. Never edit a SKILL.md. Then run `task common:gen`. A step's text changes with no generator run. A change to body.md or to a variant needs the generator, and `--check` fails the build until the generator runs.

## Contributing a change

- **Run the suites.** `env -u CLAUDECODE tests/clerk-test.sh`, and `tests/clerk-step-test.sh`. They build throwaway repositories and assert on JSON. The step suite takes a few minutes. Inside a Claude Code session you must unset the variable, or six worktree cases fail for a reason that is not yours.
- **Regenerate the prose.** Run `task common:gen` after you change anything under method/ that a SKILL.md is built from. `task common:gen:skills:check` tells you whether you need to.
- **Mind the links.** ~/.local/bin/clerk-* are stow symlinks into this working tree. Every other session on the machine runs your saved edit next, so keep each edit and test cycle short.
- **Keep the split.** A change that makes the model remember an order, or derive a fact again, belongs in a command or a row. A change that asks a program to judge whether code is right belongs with the model.
