# Functional Design Heuristics

This catalogue grades a design that keeps data and functions apart on purpose: plain data, rules as pure functions, and the I/O at the start and at the end of each workflow. For each heuristic it gives what starts a look, how to check it, the fix, and when it is **not** a finding.

Use it to grade where the decisions of a program sit: which functions are pure, where the I/O happens, which shapes the data allows, how a function reports a failure, and which module owns each rule.

**Companion documents**

- `fp-heuristics-by-language.md`: what each heuristic means in each language, the scans that build the measurements, and which heuristics do not apply. Read it first.
- `oo-design-heuristics.md`: the catalogue for a design that puts the rules on the type of the data. The two catalogues grade opposite stances. Use one of them for a target, not both.
- `domain-modeling.md`: aggregates and bounded contexts. It decides which contexts exist. This catalogue grades the functions and the data inside them.
- `~/.config/ai/guidelines/elixir/architecture-principles.md` and `elixir/project-structure.md`: the Elixir rules that this catalogue cites.

The `review-fp-design` skill runs this catalogue as a review.

## Core Principle

**A heuristic is a prompt to read the code, not a rule.** The finding is the cost that you find when you read it.

No single book lists the heuristics of functional design as Riel lists those of object-oriented design. Each heuristic here is a rule in our own words, and it names the sources that argue for it. The catalogue quotes no source.

## The terms

| Term | Meaning |
|---|---|
| Data | A value: a struct, a map, a list, an atom, a tuple. It does nothing. |
| Calculation | A function whose result depends only on its arguments. It reads no clock, no database, no process, no file and no global state. It changes nothing outside its return value. Two calls with the same arguments give the same result. |
| Action | A function whose result or effect depends on when it runs, or on how many times it runs. It reads or changes state outside its arguments. |
| Hidden input | A value that a function reads and that is not an argument: the clock, a random number, config read at run time, a database row, the state of a process, ETS, the process dictionary |
| Hidden output | An effect that is not the return value: a write, a message, a broadcast, an enqueued job, a log line |
| Core | The calculations that decide |
| Shell | The actions that load the facts, call the core, and write the result |
| Workflow | One use case from its input to its effects, such as "borrow a copy" |

**An action spreads.** A function that calls an action is an action, however small the call. So the classification goes from the leaves up the call graph. One `DateTime.utc_now/0` deep in a helper makes every caller of that helper an action.

**Purity belongs to a function, not to a module.** One module can hold calculations and actions. A calculation that calls a calculation in a module that also has actions stays a calculation.

**A function can describe an effect as data and not run it.** A function that adds a step to an `Ecto.Multi`, or that returns a job struct, is a calculation. The effect happens later, when the shell runs it. See B3.

**A log line does not change behaviour.** Record a log line or a telemetry event in the "hidden out" column, but do not let it make a calculation into an action.

## How to use this

1. Read `fp-heuristics-by-language.md` first. A heuristic that does not apply to the language is never a finding.
2. Build the measurements before you judge. "The action map" and "The cohesion matrix" below are the base for the others.
3. Let the measurements choose the heuristics. Do not walk the whole catalogue over every module.
4. Work the **Not a finding when** line before you write anything down. Most candidates stop there.
5. A heuristic with no cost is not a finding, however clear the violation.
6. When two heuristics point opposite ways, see "Conflicts and their resolution" at the end. Never quote one side of a known conflict as settled.
7. Say which of the two failure modes in "The balance check" each finding claims.

---

## The action map

The base measurement of this catalogue. It does for A1, A2, A3, B1 and G4 what the cohesion matrix does for the OO catalogue: it changes "the logic is mixed with the I/O" into evidence.

Build it for each module in the target:

1. List the public functions, and the private functions that they call.
2. Mark each call to a leaf action. The language map gives the scan for each language.
3. Mark each function that calls a marked function. Do this again until nothing changes.
4. For each action, list its hidden inputs and its hidden outputs.
5. For each action, mark each branch that decides on domain data: a `case`, a `cond`, an `if`, a guard or a function clause that chooses on a field of a domain record.

```
Holds                  kind         hidden in                 hidden out      decides on data
place/3                action       —                         insert hold     ·
active_for/2           action       holds table               —               ·
ready_until/1          calculation  —                         —               ·
mark_ready/3           calculation  —                         — (Multi step)  ·
send_ready_notice/2    action       holds, members, books     the notice      ● status == :ready
```

Read it for four things:

- **An action that decides.** A ● in the last column of an action row. A calculation sits inside an action (A1).
- **A calculation with a hidden input.** A row that looks pure but reads the clock, or config at run time. It is an action, and its tests show it (A2, A4).
- **A long chain of actions.** An action that calls an action that calls an action. Each level is a place where I/O can happen, so a reader cannot see where it does (A3).
- **Where each kind sits.** The count of calculations against the count of actions, and the module of each. A target with no calculations has no core. A workflow whose calculations are in its LiveView has its core in the wrong layer.

Two limits. The map sees only the calls in the code, so a function value that a caller passes in can hide an action: read each call of a function argument. And the map says nothing useful about a module whose job is I/O, such as an adapter or a context function that only reads a table. Those are actions by design.

The map is evidence, not a working note. Put it in the review.

---

## The cohesion matrix

Cohesion is older than objects. Stevens, Myers and Constantine defined it in 1974 for modules of procedures: how strongly the parts of one module belong together. Object-oriented design later measured it with a matrix of methods × fields. In a functional design the module is the unit, and the data that its functions decide on takes the place of the fields. This matrix measures E1 and E7, and it answers two questions: does each module hold one subject, and is each function in the module that owns its data?

Build it for each module in the target. The rows are the public functions. The columns are the structs, schemas and tables that the functions take, match, read, write or return. Above each column, write the module that owns that data. Mark each cell:

- **●** the function decides on the data: it branches on its fields, computes from them, or builds a changeset for them
- **○** the function only carries the data: it passes it on, returns it, or puts it in a message

```
                             Hold     Member    Book      Loan
owner                        Holds    Members   Catalog   Loans
place/3                       ●         ·         ·         ·
ready_for_other_member?/2     ●         ·         ·         ·
mark_ready/3                  ●         ·         ·         ·
send_ready_notice/2           ●         ○         ○         ·
```

Read it for four things:

- **Disjoint blocks.** Two groups of functions over two sets of data are two subjects in one module (E1).
- **A row whose ● marks are all in columns of another owner.** The function decides on data that another module owns. It belongs in that module (E7).
- **A row with no ●.** The function decides on nothing. It is an adapter, a part of the shell, or a level that only forwards (see "The balance check").
- **A column that only one function in a module uses, when another module owns it.** The function and the data both point away from this module.

Then give each module its level of cohesion. The levels go from the weakest to the strongest:

| Level | The parts belong together because | In a functional design |
|---|---|---|
| Coincidental | no reason | `Utils`, `Helpers`, `Common` |
| Logical | they are the same kind of code | `Validators`, `Queries`, `Formatters`: the finding of E1 |
| Temporal | they run at the same time | a module of setup steps |
| Procedural | they run in a fixed order, on different data | a script of steps that share no data |
| Communicational | they work on the same data | a context: its functions take its schemas. The target for a subject. |
| Sequential | the output of one part is the input of the next | a use case: request, facts, decision, plan. The target for a workflow. |
| Functional | every part serves one task | a rule with its constants, such as `Fines.late_fee/2`; a value module, such as `Money` |

A context is communicational or better. A use case is sequential or better. A coincidental or logical module is a finding (E1). A temporal or procedural module sends you to read it.

Two limits. The matrix measures the use of data, not the reasons to change. Before you split a module along its blocks, confirm the split with the change drivers: who or what makes each block change. And the matrix says nothing useful about an adapter or a base module such as `Repo`, whose job is to carry data.

The matrix is evidence, not a working note. Put it in the review.

---

## Chapter A — Actions, calculations and data

### A1 — Take the calculation out of the action

A rule over domain data is a calculation. When it sits inside an action, its tests need the I/O, and a second caller cannot use it.

- **Smell**: an action that branches on a field of a domain record; a rule whose tests need the database sandbox, a mock or a fake; the same check in two actions.
- **Check**: the action map. Mark each branch inside an action that decides on domain data. Then read the tests of that rule. A test that needs the database or a mock for a rule with no I/O is the cost.
- **Fix**: move the decision into a function of the facts, and let the action call it with the loaded values. The function returns a value that the action acts on: a plan, a reason or an atom.
- **Not a finding when**: the branch is a guard at the edge with one clause and no domain rule, such as "the row is not there". Or the branch decides on the result of the I/O itself, such as a retry after a timeout. Or the calculation is one line that only one caller needs, and its tests through the action are cheap.

Sources: Normand, *Grokking Simplicity* (actions, calculations and data); Bernhardt, "Functional Core, Imperative Shell".

### A2 — Make hidden inputs and outputs explicit

A hidden input makes a result depend on a value that the caller cannot see or choose. A hidden output makes a call change something that the caller did not ask for.

- **Smell**: a function with no I/O in its name that reads config at run time, the clock, ETS, a process or the process dictionary; a function that writes, broadcasts or enqueues, and also returns the value that its caller wanted.
- **Check**: the "hidden in" and "hidden out" columns of the action map. For each entry, ask whether a caller can choose that value or see that effect.
- **Fix**: a hidden input becomes an argument. A hidden output becomes a return value that the caller acts on, or an effect that the function describes as data (B3).
- **Not a finding when**: the input is config that the compiler reads, which is a constant. Or the output is a log line or a telemetry event. Or the function is in the shell, and its name says what it reads or writes.

Source: Normand, *Grokking Simplicity* (implicit inputs and outputs).

### A3 — Keep the shell thin

The shell loads, calls the core, writes and publishes. Each extra level of actions is one more place where I/O can happen.

- **Smell**: an action that calls an action that calls an action; a workflow where the reader must open five modules to find all its I/O; a function that reads, then calls a function that reads again and writes.
- **Check**: the depth of the chains of actions in the action map. Count the modules that a reader must open to list the I/O of one workflow.
- **Fix**: lift the I/O to the top of the workflow, so that one function holds the order of all of it. The lower functions take values, and return values or effects as data.
- **Not a finding when**: each level owns a different resource, such as a context that owns its tables, and the levels follow the layer list of the project. A use case that calls three contexts is the target shape, not a violation.

Sources: Normand, *Grokking Simplicity* (actions spread); Seemann, "Impureim sandwich".

### A4 — The clock and randomness are arguments

The time is a fact like any other. A rule that reads the clock itself cannot run at a time that the test chooses.

- **Smell**: a call to the clock or to a random function inside a rule; a test that sets dates relative to today; a test that fails near midnight or at the end of a month.
- **Check**: the scan for calls to the clock and to random functions. For each hit, find the nearest function that a caller can call with a chosen value.
- **Fix**: read the clock once, at the edge of the workflow, and pass the value in. A `now:` option lets a test choose it.
- **Not a finding when**: the reader of the clock is a process that acts on time by itself, such as a timer or a scheduler. That process is the edge.

Sources: `elixir/architecture-principles.md` §3; Seemann, "Dependency rejection".

---

## Chapter B — The shape of a workflow

### B1 — I/O at the start and at the end

The target shape of a workflow is: check the input, load the facts, decide, write, publish. No I/O happens between the first decision and the last decision.

- **Smell**: load, decide, load again, decide again, write; a query inside a loop over the result of a decision; a write in the middle, then a read that depends on it.
- **Check**: the shape of the workflow (measurement 2.2 of the skill). Count the I/O steps between the first decision and the last decision. The target is zero.
- **Fix**: load all the facts that the decision needs before it runs. When the decision chooses what to load next, split the decision in two with one load between, and say why the second load cannot come first.
- **Not a finding when**: the second load depends on the result of the first decision, and the data is too large to load in advance. Then the shape is load, decide, load, decide, and the report says why. Or the workflow is a write to one context with no rule over facts from many places (see "The balance check").

Sources: Bernhardt, "Functional Core, Imperative Shell"; Seemann, "Impureim sandwich"; `elixir/project-structure.md` (Use Cases).

### B2 — The decision returns a plan

The core returns what to do, as data. The shell does it. Then a test can assert on the plan with no I/O.

- **Smell**: a decision function that returns `:ok` after it did the work; a decision function that takes a repository or an adapter; a plan that the shell must compute again in part before it can act.
- **Check**: read the return value of each decision. Is it data that says what to do: a struct, a list of effects, an atom, an error reason?
- **Fix**: the decision returns a plan struct, or `{:error, reason}`. The shell matches on the plan and runs it.
- **Not a finding when**: the plan holds exactly the input. A decision with one outcome needs no plan. It returns `:ok` or the reason.

Sources: Wlaschin, *Domain Modeling Made Functional* (workflows as pipelines, events as the output of a workflow); `elixir/project-structure.md` (the `Facts` and `Plan` structs).

### B3 — An effect is data that a lower module runs

A function can describe an effect, and a lower module runs it later. The description is a calculation. A test can assert on it, and the shell decides when it happens.

- **Smell**: a context function that calls `Repo.insert/1` or `Oban.insert/1` itself, when a use case needs it in one transaction with other writes; a module that names an adapter or a worker above it in the layer list to cause an effect.
- **Check**: for each effect, find the module that decides that it happens and the module that runs it. When one module does both, ask whether a caller needs to put the effect in a larger unit, such as one transaction.
- **Fix**: return the effect as data: a step for an `Ecto.Multi`, a job struct, an event, a message struct. A lower module, such as `Repo` or `Jobs`, turns it into I/O.
- **Not a finding when**: the effect never joins a larger unit, and no caller needs to assert on it. Then a direct call is simpler.

Sources: lending-library, `Holds.mark_ready/3` with `Jobs.enqueue/4`; Wlaschin, *Domain Modeling Made Functional*.

### B4 — Give the core values, not services

The core needs the facts, not the means to get them. Pass the loaded values in. Do not pass a function, a module or a behaviour that the core calls to load them.

- **Smell**: a decision that takes a module or a function as an argument and calls it to fetch data; a rule that a test checks with a mock that returns the facts; a behaviour whose only purpose is to let a rule load data in a test.
- **Check**: for each function argument or module argument of a calculation, does the function call it to get data? Then the function is an action with an injected dependency.
- **Fix**: load the data in the shell, and pass the values. Delete the behaviour when the test is the reason for its only second implementation.
- **Not a finding when**: the argument is itself a calculation that the caller chooses, such as a sort order or a pricing rule. That is a higher-order function, not a service.

Sources: Seemann, "Dependency rejection"; `elixir/architecture-principles.md` §3.

### B5 — The decider, for event-sourced code

In event-sourced code, an aggregate is two calculations. `decide(command, state)` returns the events or a reason. `evolve(state, event)` returns the next state. The shell loads the events, folds them with `evolve`, calls `decide`, and appends the result.

- **Smell**: a command handler that loads, checks and appends in one function; an `evolve` that refuses an event or reads the clock; a `decide` that changes state; a state that holds fields that no `decide` reads.
- **Check**: find the two functions. `evolve` must accept every event that `decide` can return, and it must not fail. `decide` takes only the command and the state, and the time is in the command.
- **Fix**: split the handler into `decide` and `evolve`, and move the I/O to the shell.
- **Not a finding when**: the code is not event-sourced. C7 keeps facts and decisions apart in code that is not event-sourced. For the shape of the commands and events, see `domain-modeling.md` ("An Aggregate Takes Commands, Not Questions").

Sources: Chassaing, "Functional Event Sourcing Decider"; `domain-modeling.md`.

---

## Chapter C — Data

### C1 — No public function builds an illegal state

A state that the domain forbids must not be possible to build through the public functions. Then no other function needs to check for it.

- **Smell**: a status field, and fields that have a meaning only in some statuses; two booleans that the domain never sets to `true` together; an optional field that is "always set when X"; a check for a combination that "cannot happen".
- **Check**: the state matrix (measurement 2.3 of the skill). The rows are the values of the status or the tag. The columns are the fields. Mark each field that has a meaning in that state. Then list the functions that build or change the struct, and the combinations that each one allows.
- **Fix**, from the cheapest: (1) one constructor or changeset for each state, so that each one sets only the fields of its state; (2) a separate struct for each state, or a tagged tuple, such as `{:ready, until}` in place of `status: :ready, ready_until: until`; (3) a sum type, where the language has one.
- **Not a finding when**: all the functions that build the struct are in one module, and each one passes a legal combination. The invariant has one owner, so the cost is low. Or the struct is a database row, and a struct for each state needs a second model (see "Conflicts and their resolution").

Sources: `elixir/architecture-principles.md` §11; Minsky, "Effective ML" (make illegal states unrepresentable); Wlaschin, *Domain Modeling Made Functional* (choice types); Hickey, "Maybe Not".

### C2 — Check outside data once, at the boundary

Outside data enters as a map with string keys. Cast it once, at the boundary, into a struct that says what is known. After the boundary, no function checks it again.

- **Smell**: a map with string keys that travels past the inbound adapter; `params["x"]` in a context; the same check of the same raw value in two places; a function that returns `true` or `false` for a check, and a caller that then uses the raw value.
- **Check**: the boundary map (measurement 2.4 of the skill). For each entry point, find where the input becomes a struct. Count the functions that read the raw input after that point.
- **Fix**: a cast at the boundary that returns `{:ok, struct}` or `{:error, reason}`, such as an embedded schema with `apply_action/2` or a `from_params/1` constructor. The rest of the code takes the struct.
- **Not a finding when**: the function is the boundary: an adapter that decodes its input and calls one function. Or the value means nothing to the code, and it goes to another boundary unchanged.

Sources: King, "Parse, don't validate"; `elixir/ecto-oban-patterns.md` ("Data From Outside"); `elixir/naming-patterns.md` §4.

### C3 — A value with a rule gets its own type

A value with rules of its own, such as an amount with a currency, an email address or a range of dates, needs one module that owns those rules. A bare integer or string carries no rules, so each caller adds its own.

- **Smell**: the same arithmetic or format rule on a primitive value in two modules; three integer arguments that a caller can swap by mistake; a unit in a field name, such as `amount_minor_units`, that many modules read.
- **Check**: list the primitive values that cross more than one module. For each, find the rules that callers apply to it. Two copies of one rule are the cost.
- **Fix**: a struct and a module for the value, with a constructor that refuses an illegal value.
- **Not a finding when**: the value has no rule beyond its type, such as an id. In a language with no static types, a wrapper for an id adds a constructor and a field access at each call, and it buys nothing.

Sources: Wlaschin, *Domain Modeling Made Functional* (constrained simple types); Elixir design anti-pattern "Primitive obsession".

### C4 — A record that many modules decide on is a struct

A map that several modules read with the same keys is a record with no name. Each reader can expect different keys, and no module owns the shape.

- **Smell**: `m[:key]`, `Map.get(m, :key)` or `%{key: v} = m` on the same keys in three or more modules.
- **Check**: the scan for records as maps in `oo-heuristics-by-language.md` ("Records as maps"). Group the readers by the set of keys, not by the name of the parameter.
- **Fix**: a struct module for the record, with `@enforce_keys` for the keys that must be there.
- **Not a finding when**: the map is at the boundary and goes into a cast (C2). Or the map is a set of options with defaults that one module reads.

Sources: `elixir/architecture-principles.md` §11; `oo-heuristics-by-language.md`; Elixir code anti-pattern "Non-assertive map access".

### C5 — Facts and plans have all their keys

A struct that carries the input or the output of a decision must have every key. A missing key becomes `nil`, and the `nil` travels until it fails in a place with no relation to the cause.

- **Smell**: a facts struct or a plan struct with no `@enforce_keys`; a `nil` default in such a struct; `Map.get(facts, :x, default)` in a decision.
- **Check**: read the struct definitions that each decision takes and returns.
- **Fix**: `@enforce_keys` for every key. A value for "nothing" is set on purpose: `nil`, `:none` or an empty list.
- **Not a finding when**: the struct holds config or options, where a default is part of the contract.

Source: `elixir/project-structure.md` ("Facts and plans are structs with `@enforce_keys`").

### C6 — One atom in place of a set of booleans

Two or more booleans that together say one thing are one state, with many illegal combinations.

- **Smell**: `active?`, `suspended?` and `closed?` on one record; a function that takes two booleans; a `cond` that tests booleans in a fixed order to find the real state.
- **Check**: count the combinations that the domain allows. When the count is less than 2 to the power of the number of booleans, the booleans encode one state.
- **Fix**: one field with an atom for each legal state. Then apply C1 to the fields that depend on the state.
- **Not a finding when**: the booleans are independent. Each combination is legal and means something.

Sources: `elixir/architecture-principles.md` §11; Elixir design anti-pattern "Boolean obsession"; Minsky, "Effective ML".

### C7 — Keep facts and decisions apart

A fact records what happened: an event, a reading, the answer of another system, the input of a user. A decision is what a rule concludes from facts, often from the facts of many records and from the time. Keep the two in different fields. When a decision goes into the field of a fact, a reader cannot tell what happened from what the code concluded. A rule that reads that field then reads its own earlier decisions as facts.

- **Smell**: a field that holds both kinds of value, some that an observation sets and some that a rule sets; a value of a field that no observation can produce; a rule that reads its own earlier output as input, and must count it or it turns itself off; a function that changes the result of a calculation before it stores it; a value that every reader of a field must learn, although one rule makes it.
- **Check**: for each value that a function writes into a field, ask two questions. Is the value something that happened, or a conclusion about it? With the same observed inputs, is the value the same at any time, whatever the other records hold? A conclusion, or a value that changes with time or with other records, is a decision. Then find the function that writes it, and list the inputs that it reads.
- **Fix**: keep the field for the facts. Compute the conclusion in a calculation that takes the facts as arguments (A1), and put it where the code keeps its conclusions about the record, such as an outcome, the status of a workflow or the plan of a use case. Load the facts that the calculation needs before it runs (B1). A rule that reads only facts cannot read its own output.
- **Not a finding when**: the field holds a decision by design, and its name says so. Or the value is a copy of a decision, in a field of its own, that no rule reads back as a fact.

Example: the desk scans of a copy set the status of its loan: `:on_loan` or `:returned`. A rule reads "most loans of one branch went overdue on the same day" as a broken scanner, and writes `:scanner_fault` into that status. The rule must then count `:scanner_fault` as overdue, or it turns itself off during the fault, and every reader of the status must learn the value. The conclusion belongs in the fine decision: "waive, because the scanner failed", from facts that include the other loans of the branch.

Sources: Normand, *Grokking Simplicity* (data as facts about events); Hickey, "The Value of Values"; Chassaing, "Functional Event Sourcing Decider" (`evolve` folds, `decide` concludes).

---

## Chapter D — Errors

### D1 — An expected failure is a value with a domain reason

A failure that the caller can cause or handle is a return value, and its reason is a word of the domain. An unexpected failure raises.

- **Smell**: `{:error, :failed}`, `{:error, :invalid}` or a string as the reason; a raise for input that a caller can send; a `rescue` around code that has no expected failure.
- **Check**: the inventory of return shapes (measurement 2.6 of the skill). List the reasons that each public function returns, and check each one against the domain vocabulary.
- **Fix**: one reason for each case that the caller treats differently, named in the words of the domain, such as `:copy_on_loan`. A bug or a broken invariant raises.
- **Not a finding when**: the reason comes from a library, and the caller only logs it. Or the failure has one case, and no caller branches on it.

Sources: Wlaschin, *Domain Modeling Made Functional* (railway-oriented programming) and "Against Railway-Oriented Programming"; `elixir/architecture-principles.md` §8.

### D2 — One return shape for each function

A caller matches on the result. A function with more than one shape for one outcome, or with a shape that an option changes, makes each caller guess.

- **Smell**: a function that returns a value, `nil` or `{:error, _}` from different paths; an option that changes the return type; `:error` and `{:error, reason}` from the same function.
- **Check**: the inventory of return shapes.
- **Fix**: one shape, such as `{:ok, value} | {:error, reason}`. A second shape gets a second function, such as `fetch/1` and `fetch!/1`.
- **Not a finding when**: the shapes follow the naming rule of the language, such as a `get` that returns a value or a default.

Sources: Elixir design anti-pattern "Alternative return types"; `elixir/naming-patterns.md` §3.

### D3 — No exceptions for control flow

An exception that the caller catches to choose a path is a return value in another form.

- **Smell**: a `rescue` that turns a specific exception into a normal branch; `throw` and `catch` to leave a loop; a raise in a function that every caller wraps.
- **Check**: the scan for `rescue`, `catch` and `throw`. For each hit, ask whether the error is expected.
- **Fix**: return a tagged tuple, and match on it.
- **Not a finding when**: the exception comes from a library that has no function that returns a tuple, and the `rescue` is at the boundary with that library.

Source: Elixir design anti-pattern "Exceptions for control-flow".

### D4 — The error keeps its reason

A pipeline of steps passes each error to the caller unchanged. A catch-all that turns every error into one value removes the reason.

- **Smell**: `with ... else _ -> {:error, :failed}`; an `else` with a clause for each step that guesses which step failed; `{:error, _} -> :error`.
- **Check**: read each `with` that has an `else`, and each `case` that matches `{:error, _}`.
- **Fix**: `with` with no `else`, when each step returns its own reason. An `else` only to change a value into the terms of the caller, with one clause for each shape.
- **Not a finding when**: the function is at a boundary that must hide the reason, such as an HTTP response, and it logs the reason first (`elixir/architecture-principles.md` §10).

Sources: `elixir/architecture-principles.md` §9; Elixir code anti-pattern "Complex else clauses in with".

---

## Chapter E — Functions and modules

### E1 — Group functions by subject

A module holds the functions about one subject: the data that they decide on. A module for one kind of code, such as all the queries or all the checks, splits each subject across many modules.

- **Smell**: modules named for a kind of code, such as `Helpers`, `Utils`, `Validators`, `Queries` or `Services`; a change to one rule that touches three modules of different kinds.
- **Check**: the cohesion matrix. A module at the logical or coincidental level groups by kind of code. Disjoint blocks in a module are two subjects. Then, for one recent change to a rule, count the modules that it touched.
- **Fix**: move each function to the module of the subject that owns its data (E7). Split a module with two blocks into one module for each subject.
- **Not a finding when**: the module is a base module with no domain rule, such as `Money` or `Repo`. Or the modules are the internals of one subject, in the folder of that subject. Or the module is large but communicational: many functions over one subject are one module, not two.

Sources: Stevens, Myers and Constantine, "Structured Design" (levels of cohesion); Parnas, "On the Criteria To Be Used in Decomposing Systems into Modules"; `elixir/project-structure.md` (Folders); `elixir/naming-patterns.md` §1; Normand, *Grokking Simplicity* (stratified design).

### E2 — Each rule has one owner

A rule lives in one function, in one module. Every caller uses that function, so two callers cannot disagree.

- **Smell**: the same constant or formula in two modules; a rule in a LiveView, a controller or a worker; a page that shows a value that the write computes again in another way.
- **Check**: the table of rule owners (measurement 2.7 of the skill). For each rule: its owner, its users, and each copy.
- **Fix**: a rule that more than one workflow uses lives in the context that owns its data, as a calculation. A rule that combines facts from many contexts, and that only one workflow uses, lives in the decision of that workflow. An inbound adapter holds no rule.
- **Not a finding when**: the two copies are about different concepts that have the same value today, and each can change for its own reason.

Sources: lending-library README ("Each rule has one owner"); `elixir/architecture-principles.md` §4 ("Where new code goes"); `elixir/project-structure.md` (Use Cases).

### E3 — A function works at one level

A function calls functions one level below it. A function that mixes a domain step with list operations and string formats is hard to read, and nothing else can use its parts.

- **Smell**: a body that calls a domain function, then does an `Enum.reduce` over raw maps, then builds a string; a long pipeline where some steps are domain steps and some are library calls.
- **Check**: sort the calls in each long function into three groups: domain functions, functions of the same module, and functions of the language or of a library. Three groups in one body is the smell.
- **Fix**: move the lower steps into functions with names, so that the body reads at one level.
- **Not a finding when**: the function is short, and the reader sees all of it at once.

Source: Normand, *Grokking Simplicity* (stratified design, "straightforward implementation").

### E4 — The clauses of one function do one thing

The clauses of a function with many clauses are cases of one operation. Clauses that do different things share a name and nothing else.

- **Smell**: a function whose clauses match different structs and do work with no relation; a doc that needs one paragraph for each clause.
- **Check**: write one sentence that covers all the clauses. If it needs "or", the function is two functions.
- **Fix**: one function for each operation, named for what it does. When each case is a type, see F2.
- **Not a finding when**: the clauses are the cases of one operation over the variants of one type.

Source: Elixir design anti-pattern "Unrelated multi-clause function".

### E5 — No flag arguments

An argument whose only job is to choose the branch that runs hides the behaviour from the call site.

- **Smell**: a boolean or atom argument that the function only branches on.
- **Check**: read the callee. Does it store the value or pass it on, or does it choose a branch with it?
- **Fix**: one function for each behaviour, named for what it does.
- **Not a finding when**: the value is data: the function stores it, passes it on, or reads it as config.

Source: `naming.md` §6.

### E6 — Parameters that travel together are a struct

Three or more parameters that go together through many functions are one record with no name. Each call site builds it again.

- **Smell**: the same parameters, in the same order, in several signatures; a long parameter list.
- **Check**: the function × parameter matrix (measurement 2.5 of the skill).
- **Fix**: a struct for the group, with the name that the domain uses. In this stance the struct carries data only. The functions over it stay in the module of the subject.
- **Not a finding when**: the parameters are independent inputs that come together in one or two functions only.

Sources: `elixir/architecture-principles.md` §11; Elixir code anti-pattern "Long parameter list"; `review-oo-design`, measurement 2.2.

### E7 — A function lives with the data that it decides on

A function belongs in the module that owns the data that it decides on. In another module, a reader looks for it beside its data and does not find it, and a change to the data does not show the function that depends on it.

- **Smell**: a function whose ● marks in the cohesion matrix are all in columns that another module owns; a context function that takes a struct of another context and decides on its fields; a private helper with a copy in two use cases; a function in a use case that decides on the data of one context only.
- **Check**: the cohesion matrix, then the table below. Find the expected module for each function, and compare it with the module where the function is now.

  | The function | Expected module |
  |---|---|
  | Writes the records of one context | that context |
  | Only reads | the context that owns what it reads |
  | Writes the records of two contexts in one action | a use case above both |
  | Holds a rule that more than one workflow uses | the context that owns the data of the rule |
  | Holds a rule that combines facts from many contexts, for one workflow | the decision of that workflow |
  | Is a step that two use cases share | a context below both |
  | Is in an inbound adapter | none: an inbound adapter holds no rule |

- **Fix**: move the function to the expected module, and update its callers. When the move makes a dependency point up the layer list, follow "How to fix a dependency that points up" in `elixir/architecture-principles.md` §4. Do not move the function up.
- **Not a finding when**: the function is in a read model, which reads many contexts and owns none. Or the function is in an internal module of the same subject. Or the function only carries the data (○), such as an adapter that formats a message. Or the function is the decision of a use case, and it combines facts from many contexts on purpose.

Sources: `elixir/architecture-principles.md` §4 ("Where new code goes"); `elixir/project-structure.md` (rules 3 and 5, Use Cases); Stevens, Myers and Constantine, "Structured Design".

### E8 — A function composes with its neighbours without glue

The functions of one subject chain when each one takes the subject where the pipe puts it, and returns a value that the next one takes. When they do not, each caller writes glue: an anonymous function that moves the subject into place, or a `case` that takes the value out of a result between two steps.

- **Smell**: glue at a call site, such as an anonymous function or `then/2` that only moves the subject into place, `elem(_, 1)`, or a `case` between two steps only to take the value out of `{:ok, _}`; in a module of one subject, a public function that takes the subject in another position than the other functions of the module.
- **Check**: for each module of one subject, list the position of the subject and the return type of each public function. Count the glue with the scans of the language map, and at the call sites that Phase 2 reads.
- **Fix**:
  - Put the subject where the pipe of the language puts it. The language map says where: first in Elixir, last in a curried language such as F#.
  - When an operation cannot fail, return the type that it takes, so that the next operation takes it too. When one struct goes through a whole flow this way, it is a token, as `Plug.Conn`, `Ecto.Changeset` and `Ecto.Multi` are.
  - When an operation can fail, return one tagged shape, and compose the steps in a block that passes the error through (D4). Do not force them into a pipe.
- **Not a finding when**: a convention fixes the order, such as the scope as the first argument of a Phoenix context function, or the callback of a framework. Or the function is a constructor, or a decision over facts and the time. Or the glue is one call with no second caller. Or the module does not serve one narrow, well-defined flow: such a module needs no token.

Composition is a means, not a goal. Do not split a function, and do not remove the names of its arguments (point-free style), only so that it chains. A pipe with one step is not a finding in the other direction either.

Sources: `elixir/architecture-principles.md` §12; Föhring, "Architecting Flow in Elixir" (the token approach); Wlaschin, "Partial application" (the order of parameters); the F# style guide and the F# coding conventions (composition, and the limits of point-free style); the Elixir style guide (pipes); the Elixir naming conventions (the `!` variant when the caller expects success).

---

## Chapter F — Polymorphism

### F1 — A behaviour only at a boundary

A behaviour, or a module that config chooses, is for an outside service, or for a set of implementations that exist today. Everywhere else, the caller calls the module.

- **Smell**: a behaviour with one implementation and no fake; a module that config chooses for code that never changes; a fake for a module that has no I/O.
- **Check**: count the implementations of each behaviour, and find the code that chooses between them.
- **Fix**: delete the behaviour, and call the module.
- **Not a finding when**: the behaviour is a port for an outside service, and the fake is its second implementation.

Source: `elixir/architecture-principles.md` §3.

### F2 — One dispatch on a type, in one place

The same `case` on the type or the tag of a value in many modules means that a new variant needs an edit in each of them.

- **Smell**: a `case` on `%A{}`, `%B{}` and `%C{}`, or on a `:kind` field, in three or more modules.
- **Check**: the scan for the dispatch. Count the modules that hold the same set of cases.
- **Fix**: a protocol, with one implementation for each type. Or one module owns the dispatch, and the others call it.
- **Not a finding when**: there is one complete dispatch at a boundary, such as a decoder. Or the set of variants is closed.

Source: `oo-heuristics-by-language.md` (Elixir, 5.11 and 5.12).

### F3 — A macro only when a function cannot do it

`use` puts code into the caller that the reader does not see. A macro that only shares code is a function call that the reader must expand.

- **Smell**: a `__using__` that defines functions that the user then calls or overrides; a macro that a reader must expand to follow the code.
- **Check**: for each `__using__`, list what it puts into the caller. Can an `import`, an `alias` or a function call do the same?
- **Fix**: a function, or a behaviour for a contract.
- **Not a finding when**: the macro is the extension contract of a framework, such as `use Phoenix.LiveView` or `use Ecto.Schema`. Or it builds code at compile time that a function cannot build.

Sources: `oo-heuristics-by-language.md` (Elixir, 5.x); the Elixir macro anti-patterns.

---

## Chapter G — Processes and state

### G1 — A process only for a reason at run time

A process is for state that many callers share, for one caller at a time, for fault isolation, or for back-pressure. It is not a unit to organize code.

- **Smell**: a GenServer whose state never changes, or that only calls calculations; a GenServer for each "service"; a call to a process to compute a value that the caller can compute itself.
- **Check**: for each process, name its reason at run time. No reason is the finding.
- **Fix**: a module of functions that callers call directly.
- **Not a finding when**: the reason exists, however small the process.

Sources: `elixir/architecture-principles.md` §7; Elixir process anti-pattern "Code organization by process".

### G2 — The callbacks of a process call a calculation

Each change to the state of a process is a calculation. When the rules live in the callbacks, their tests need the process.

- **Smell**: a `handle_call/3` with many lines of domain rules; tests that start a process to check a rule.
- **Check**: the action map for the callbacks. Each callback with a ● in the "decides on data" column is a candidate.
- **Fix**: a module of calculations over the state. Each callback calls one function and replies.
- **Not a finding when**: the callback is a few lines, and it holds no domain rule.

Sources: `elixir/architecture-principles.md` §7; Jurić, *Elixir in Action* (a pure module under a server process).

### G3 — One module owns the calls to a process

When many modules send messages to one process, the message protocol has no owner.

- **Smell**: `GenServer.call/3`, `GenServer.cast/2` or `send/2` with the name of one process in more than one module.
- **Check**: the scan for these calls, grouped by the target process.
- **Fix**: one module with a function for each message. The other modules call those functions.
- **Not a finding when**: the calls are in framework code.

Sources: `elixir/architecture-principles.md` §7; Elixir process anti-pattern "Scattered process interfaces".

### G4 — Global state is a hidden input

ETS, `:persistent_term`, `Application.get_env/2` at run time and the process dictionary are hidden inputs to each function that reads them.

- **Smell**: a calculation that reads one of them; tests that set global state before a call, and that cannot run with `async: true`.
- **Check**: the "hidden in" column of the action map.
- **Fix**: read the value at the edge, and pass it in (A2). Config that does not change at run time comes from `Application.compile_env/3`.
- **Not a finding when**: the reader is in the shell, and the global is a cache that one process owns.

Sources: Normand, *Grokking Simplicity* (implicit inputs); `elixir/architecture-principles.md` §6.

---

## The balance check — decisions inside actions against structure with no rule

Most heuristics here push one way: take the calculation out, add a struct, add a type for each state, add a plan. With no limit, they give the opposite defect. A design can fail in two directions, so check it against both.

| | **Decisions inside actions** | **Structure with no rule** |
|---|---|---|
| Shape | the rules sit in the functions that do the I/O | layers, structs and types that carry no decision |
| Signs | branches on domain data in actions; tests of rules that need the database; the same check in a LiveView and in a worker | `Facts`, `Decision` and `Plan` for a write with no rule; a port with one implementation and no fake; a struct for each state when all states have the same fields; a pipeline of one-line functions that a reader follows one at a time |
| To a reader | one function explains the feature, in 80 lines of I/O and `case` | no file explains the feature: the reader opens six modules, and the rule is one comparison |
| Fix | take the calculation out (A1), and move the I/O to the start and the end (B1) | merge: call the context directly, put the decision back in its caller, delete the port |

Signs that a design has too much structure:

- A decision with one outcome, or a plan that holds exactly its input.
- A workflow over one context with no rule that combines facts. The context function is enough. In lending-library, the events `place_hold` and `pay_fine` call `Holds.place/3` and `Fines.pay/3` with no use case.
- A struct whose only job is to carry the arguments of one function to one other function.
- A rule that you cannot state without the names of four modules.

**In the report, say which of the two failure modes each finding claims.** A finding that does not say which way to move asks for change with no direction. When the design sits between the two, say so. "Balanced" is a verdict.

## Conflicts and their resolution

| Conflict | Resolution |
|---|---|
| **C1** (a struct for each state) against a database row | One table gives one schema. Keep the schema. Put the invariant in one constructor or changeset for each state, in the module that owns the table. A separate struct for each state is worth its cost only when many functions decide on the state. |
| **B1** (the full workflow) against a write to one context | A write to one context, with no rule over facts from many places, needs no use case. The context function checks its own changeset. |
| **A1** (take the calculation out) against a guard at the edge | A guard that only stops on a missing row stays in the action. Take the calculation out when the branch is a domain rule, or when a second caller needs it. |
| **B3** (an effect as data) against a direct call | Describe the effect when it must join a larger unit, such as a transaction, or when a caller must assert on it. Otherwise call it. |
| **C3** (a type for a value) against a language with no static types | A wrapper is worth its cost when the value has rules. A wrapper for an id adds code and buys nothing. |
| **E3** (one level in each function) against many small functions | Move a step into its own function when it has a name in the domain or a second caller. Do not do it only to make the levels even. |
| **B4** (values, not services) against a load that depends on the decision | Split the decision in two, with one load between. Do not pass a loader into the core. |
| **E7** (move the function to its owner) against the layer list | The layer list wins. A move that makes a dependency point up is not the fix. Use the order of fixes in `elixir/architecture-principles.md` §4: move the function down, let a caller above combine the results, or build the lower part as an `Ecto.Multi`. |
| **E1** (split a module with two blocks) against one large subject | Split along the blocks of the cohesion matrix only when the change drivers agree. A large module at the communicational level is one subject. |
| **E8** (functions that chain) against "The balance check" | A new step function is worth its cost only when it has a name in the domain or a second caller. Do not split a function, or make it point-free, only so that it chains. |
| **E8** (the subject where the pipe puts it) against a convention | The convention wins: the scope first in a Phoenix context, the order of a framework callback. Report the convention in the language map, not as a finding. |
| **A1**, **B2** and **C1** against "The balance check" | The bias of this catalogue. Before you propose a new struct, plan or decision module, check the merge direction too. |

---

## Sources

- W. P. Stevens, G. J. Myers and L. L. Constantine, "Structured Design" (IBM Systems Journal, 1974), and Edward Yourdon and Larry Constantine, *Structured Design* (1979): cohesion and its levels, defined for modules of procedures before objects.
- David Parnas, "On the Criteria To Be Used in Decomposing Systems into Modules" (Communications of the ACM, 1972): divide a system by the decisions that can change, not by the steps of the processing.
- Eric Normand, *Grokking Simplicity* (Manning, 2021): actions, calculations and data; implicit inputs and outputs; how actions spread; stratified design.
- Gary Bernhardt, "Functional Core, Imperative Shell" (Destroy All Software, 2012), and the talk "Boundaries" (2012).
- Mark Seemann, "Dependency rejection" (2017) and "Impureim sandwich" (2020), on blog.ploeh.dk.
- Scott Wlaschin, *Domain Modeling Made Functional* (Pragmatic Bookshelf, 2018): choice types, constrained simple types, workflows as pipelines, railway-oriented programming.
- Yaron Minsky, "Effective ML" (2010): make illegal states unrepresentable.
- Alexis King, "Parse, don't validate" (2019).
- Rich Hickey, "Maybe Not" (Clojure/conj, 2018): optional fields in a record.
- Jérémie Chassaing, "Functional Event Sourcing Decider" (2021).
- Saša Jurić, *Elixir in Action* (Manning): a pure module under a server process.
- René Föhring, "Architecting Flow in Elixir" (rrrene.org, 2018, and ElixirConf US 2018): the token approach, after `Plug.Conn` and `Ecto.Changeset`, for a narrow, well-defined flow.
- Scott Wlaschin, "Partial application" (fsharpforfunandprofit.com): put the data structure last in a curried language, so that it pipes.
- Microsoft, the F# style guide ("Five principles of good F# code") and the F# coding conventions: good F# code is composable, point-free style is not a virtue in itself, and no partial application in public APIs.
- Scott Wlaschin, "Against Railway-Oriented Programming" (2019): `Result` for domain errors only.
- Christopher Adams, the Elixir style guide: use the pipe to chain functions, and do not pipe only once.
- The Elixir documentation, from Elixir 1.16: the pages of code, design, process and macro anti-patterns.
- lending-library (`~/Personal/Code/lending-library`): the reference shape of a workflow, the table of rule owners, and effects as data.
