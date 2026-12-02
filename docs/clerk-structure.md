# Inside clerk

clerk is the program that runs the implement skill one step at a time. This page is for a person who is about to change clerk. It says what clerk does, how its files are layered, and where to start for a change. The full reference of each step is in [method/clerk-step.md](../link/common/dot-config/.config/ai/method/clerk-step.md).

## The idea

A model skips steps of a long procedure, and nothing notices. So clerk keeps no checklist. On every turn, the model asks `clerk step`, and clerk works out the next step again from the repository and from its own records.

```mermaid
flowchart LR
  M["the model"]:::you -->|"clerk step"| S["clerk step<br/>reads the repository<br/>and the run's records"]:::clerk
  S -->|"the next step, its text,<br/>and the command that closes it"| M
  M -->|"does that one step"| C["clerk finish · receipt · land …"]:::clerk
  C -->|"records the evidence"| S
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  classDef you fill:#F2DFD3,stroke:#A8501E,stroke-width:1.5px,color:#3A1A08
```

The split is the rule for every change: clerk decides what a program can check, and the model writes and judges the code. In the diagrams, green marks what clerk decides, and terracotta marks what the model judges.

| Word | Meaning |
| --- | --- |
| run | One pass over one request, from `clerk step start` to `finished` |
| step, row | One stage of a run. Its row is the code that says whether it is done |
| ledger | The records of one run, under `<git-common-dir>/clerk/runs/<slug>/` |
| breakdown, task record | The tasks of a story: `tasks/<story>.md`, written by a person, and `tasks/<story>.json`, kept by clerk |
| receipt | The record that the suite passed, at one code tree |
| claim | A statement of the model, kept with the code tree it is about. A change to the code ends it |

## The layers

Every file is in one layer. A file imports only from its own layer and from the layers below it.

```mermaid
flowchart TB
  subgraph E["Entry · bin/clerk"]
    clerk["clerk<br/>finds and runs clerk-&lt;name&gt;, logs the evidence"]
  end
  subgraph C["Commands · bin/clerk-&lt;name&gt;"]
    cmds["step · audit · finish · receipt · land · isolate · verify · prepare · status<br/>guidelines · lint · learn · fixup · design · mutants · story · feature · stats · watch"]
  end
  subgraph P["Procedures · lib/clerk/procedures/"]
    p1["steps · run · tasks · land · verify · lint · learn · fixup · guidelines"]
    p2["audit_round · audit_runner · audit_panel · mutation · design_changes"]
    p3["story · stack · feature · stats · progress · method · render · durations"]
  end
  subgraph D["Domain · lib/clerk/domain/"]
    d["situation: Situation · ledger: Run · breakdown: Breakdown, Task<br/>audit: Audit, Round, Finding · panel: Panel · receipt: Receipt<br/>evidence: EvidenceLog · survivors · planned_design · delivery: Feature, Deliverable"]
  end
  subgraph A["Adapters · lib/clerk/adapters/"]
    a["design_reader · mutants · harness"]
  end
  subgraph B["Base · lib/clerk/base/"]
    b["lib: git, Parser, ClerkError · repo: Repo · claim: Claim · settings"]
  end
  E --> C --> P --> D --> A --> B
  classDef clerk fill:#D8E6E0,stroke:#2F5D50,stroke-width:1.5px,color:#132520
  class clerk,cmds,p1,p2,p3,d,a,b clerk
```

| Layer | Holds | Rule |
| --- | --- | --- |
| Entry | The dispatcher | Runs `clerk-<name>`, writes `events.jsonl` for the commands in `LOGGED`, and adds the next step to four replies |
| Commands | One file for each command | Reads its arguments and prints its reply. Each verb calls one procedure function. It imports only `Situation` from the domain, and writes no ledger |
| Procedures | The work of each command, and the step table | Raises `ClerkError` or `Refusal`, and never ends the process |
| Domain | A record, and the rules over it | `Run`, `Audit`, `Survivors`, `PlannedDesign`, and the readers of the event log |
| Adapters | Outside tools | The design reader, the mutants tool, and the harness that starts an agent |
| Base | What every layer uses | Git, arguments, replies, settings, and `Claim` |

`scripts/lint-clerk-layers.py` checks these rules in CI. It reads the layer of a module from its folder.

## The steps of a run

`clerk step` checks the rows from the top, and returns the first one that is not done.

| Step | Done when | Closed by |
| --- | --- | --- |
| ground | A guidelines run named a caller pattern | `clerk guidelines --caller <pattern>` |
| isolate | The run has its own branch | `clerk isolate <slug>` |
| decompose | The breakdown is bound, and its task record is lint clean | `clerk step done decompose --tasks-file <md>` |
| build | Each task is done and committed. With gears on, a hard task pauses after its tests | `clerk finish <n> -- <files>`, then a commit |
| suite | A passing receipt at this code tree | `clerk receipt --command <cmd> --passed --output-file <f>` |
| audit | An acceptance at this code tree | `clerk audit run`, then `clerk audit round` and `clerk audit accept` |
| match-request | The request was re-read against the branch | `clerk step done match-request` |
| verify-run | `clerk verify` is clean, and its open items were read | `clerk step done verify-run` |
| land | The breakdown is archived, and integrated when asked | `clerk land` |
| learn | A learning is written, or there is none | `clerk learn add`, or `clerk step done learn --none` |

When the branch merges outside clerk before the land step, the run stays at land. A person closes it with `clerk step done land --merged-outside "<reason>"`.

## Where state lives

| Place | Holds | Written by |
| --- | --- | --- |
| `tasks/` (tracked) | The breakdown, the task record, `clerk.json`, `learnings.md` | A person, `clerk finish`, `clerk learn` |
| `tasks/.environment` (ignored) | The settings of this machine | A person |
| `<git-dir>/clerk/` | The receipt, the archive record, the files each task staged | `clerk receipt`, `clerk land`, `clerk finish` |
| `<git-common-dir>/clerk/runs/<slug>/` | `run.json`, `events.jsonl`, `audit.json`, `design.json`, the mutants records | The procedures, through `Run` and the domain types |

The ledger is under `.git`, so that a write never makes the tree dirty, and a reviewer never sees session records.

## Where to start

| To | Change | Test in |
| --- | --- | --- |
| Add a command | A new `bin/clerk-<name>`, with the first docstring line `clerk <name> — …`, and its work in a module of `lib/clerk/procedures/` | `tests/clerk-test.sh` |
| Change when a step is done | Its `row_<name>` in `lib/clerk/procedures/steps.py` | `tests/clerk-step-test.sh` |
| Change when a task is ready, done or paused | `Breakdown`, `Task` and `Assessment` in `lib/clerk/domain/breakdown.py` | `tests/clerk-step-test.sh` |
| Add a step | A `row_<name>`, a place in `ROWS`, and a file in `method/implement/steps/` | `tests/clerk-step-test.sh` |
| Change the text of a step | `method/implement/steps/<step>.md`. It needs no generator | `tests/clerk-step-test.sh` |
| Change the skill text | `method/implement/body.md` or a variant, then `task common:gen` | `task common:gen:skills:check` |
| Record a new fact of a run | A procedure calls `Run.put`, `Run.mark` or `Run.record_claim`, or a method of a part of the run: `run.audit`, `run.breakdown`, `run.planned_design`, `run.survivors` | the suite of that command |
| Read a fact from the commands that ran | A method of `EvidenceLog` in `lib/clerk/domain/evidence.py`, and the command in `LOGGED` | `tests/clerk-step-test.sh` |
| Change an audit rule | `Audit`, `Round` and `Finding` in `lib/clerk/domain/audit.py`, and the prompts in `method/audit-implement/prompts/` | `tests/clerk-step-test.sh` |
| Change the state of a story, a goal or a deliverable | `Feature`, `Deliverable` and `settle` in `lib/clerk/domain/delivery.py` | `tests/clerk-feature-test.sh` |
| Change which lenses or refuters a round gets | `Panel` in `lib/clerk/domain/panel.py`, and their prompts in `lib/clerk/procedures/audit_panel.py` | `tests/clerk-design-test.sh` |
| Change how an agent starts | `_argv` and `_envelope` in `lib/clerk/adapters/harness.py` | `tests/clerk-test.sh` |
| Ask git something new | A member of `Repo` in `lib/clerk/base/repo.py`. Every git call goes through `git`, `gitout` or `git_ok` in `lib/clerk/base/lib.py` | the suite of the caller |

The paths are under `link/common/dot-local/` for `bin/` and `lib/`, and under `link/common/dot-config/.config/ai/` for `method/`.

## Before you push

1. Run the suites: `env -u CLAUDECODE tests/run-clerk-tests.sh`. Inside a Claude Code session, the variable must be unset, or the worktree cases fail.
2. Run the lints: `task common:test:python`. It runs pyflakes and the layer lint.
3. After a change under `method/`, run `task common:gen`.
4. Mind the links: `~/.local/bin/clerk*` point into this working tree, so every session on the machine runs your saved edit at once. Make each change in a worktree.
