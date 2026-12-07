# Functional Design Heuristics by Language

Companion to `fp-design-heuristics.md`: what each heuristic means in each language, the scans that build the measurements, and which heuristics do not apply.

## Core Principle

**Fix the language map before you apply any heuristic.** Say in the review which heuristics do not apply to the language, and why.

**A heuristic that does not apply is never a finding.** Write "does not apply to <language>" and go on. Do not change it into a rule that the catalogue does not state, and then report that rule.

**A language with no section here gets no review.** Say so and stop. Do not make up the map during the review. Add a section first: the table of concepts, the scans for leaf actions, and the list of heuristics that do not apply.

---

## Elixir

Elixir is a functional language. Data is immutable, and a module is a set of functions. So the stance of the catalogue is the normal style of the language. The review asks where the I/O sits, and which shapes the data allows.

| Concept | In Elixir |
|---|---|
| Data | Structs, maps, tuples, atoms and lists. An Ecto schema is a struct. |
| Calculation | A function that calls no action, directly or through another function |
| Leaf action | A call to `Repo`, `Oban`, `Phoenix.PubSub`, `GenServer`, `Agent`, `Task`, `send/2`, `File`, `System`, an HTTP client such as `Req`, the clock, `:rand`, `Ecto.UUID.generate/0`, `:ets`, `:persistent_term`, `Process.put/2` or `Process.get/1`, or `Application.get_env/2` and its relatives at run time |
| Effect as data | An `Ecto.Changeset`, an `Ecto.Query`, an `Ecto.Multi` and its steps, a job struct before `Jobs.enqueue/4` adds it, a message struct. A function that builds one of these is a calculation. Only the `Repo` call that runs it is an action. |
| Hidden output that does not count | `Logger` and `:telemetry`. Record them in the "hidden out" column. They do not make a calculation into an action. |
| Constant | A module attribute, and config that `Application.compile_env/3` or `compile_env!/2` reads. Neither is a hidden input. |
| Sum type | No static sum type. The options are a tagged tuple (`{:ok, value}`, `{:ready, until}`), several structs that one function matches, or an atom field. The type checker of the compiler and Dialyzer report some wrong patterns, but neither refuses an illegal struct. |
| Boundary cast | An embedded schema with `Ecto.Changeset.cast/4` and `apply_action/2`, or a `from_params/1` constructor that returns `{:ok, struct}` or `{:error, reason}` |
| Polymorphism | Protocols, and pattern matching on the struct |
| Position of the subject | First (`architecture-principles.md` §12). `\|>` passes the value as the first argument, and the standard library puts the subject first. Two conventions win over it: the scope is the first argument of a Phoenix 1.8 context function, and a framework fixes the order of its callbacks. |
| Token | A struct that each function of one flow takes first and returns: `Plug.Conn`, `Ecto.Changeset`, `Ecto.Multi`, `Ecto.Query`. In lending-library, the `Multi` step functions of the contexts. |
| Composition of steps that can fail | `with`, with no `else` (`architecture-principles.md` §9). A `!` variant fits in a pipe when the caller expects success. |
| Process | GenServer, Agent, Task, `:gen_statem` |

**Example from lending-library.** `Fines.charge/2` adds a step to a `Multi`, so it is a calculation. `Fines.unpaid_total/1` calls `Repo.one/1`, so it is an action. `Borrowing.Decision.decide/2` calls `Loans.due_on/1` and `Loans.max_open_loans/0`. Both are calculations, so `decide/2` stays a calculation, although `Loans` also has actions.

### The scans

Run them from the root of the project. Each hit is a place to read, not a finding.

**Leaf actions**, for the action map:

```bash
for m in Repo Oban Phoenix.PubSub GenServer Agent Task File System Req :ets :persistent_term :rand Process Application; do
  ast-grep -p "$m.\$F(\$\$\$)" --lang=elixir <path>
done
ast-grep -p 'DateTime.utc_now($$$)' --lang=elixir <path>
ast-grep -p 'Date.utc_today($$$)' --lang=elixir <path>
ast-grep -p 'NaiveDateTime.utc_now($$$)' --lang=elixir <path>
ast-grep -p 'Ecto.UUID.generate($$$)' --lang=elixir <path>
ast-grep -p 'send($$$)' --lang=elixir <path>
```

A module can alias `Repo` under its full name, or call `Library.Repo` with no alias. Read the `alias` lines of each module, and run the scan again for each name. For the step "mark each function that calls a marked function", `mix xref callers <Module>` lists the files that call a module. Read the calls in those files.

**Records and states**, for the state matrix:

```bash
ast-grep -p 'field :status, $$$' --lang=elixir <path>
rg -n --type elixir 'defstruct|embedded_schema|Ecto\.Enum|@enforce_keys' <path>
```

**The boundary**, for the boundary map:

```bash
rg -n --type elixir '\w+\["\w+"\]' <path>              # string-key access
ast-grep -p 'Map.get($M, $K)' --lang=elixir <path>
ast-grep -p 'Map.get($M, $K, $D)' --lang=elixir <path>
rg -n --type elixir 'apply_action|from_params|Jobs\.decode|Map\.fetch!' <path>
```

**Records as maps**: see "Records as maps" in `oo-heuristics-by-language.md`. The same scan serves C4.

**The data of each function**, for the cohesion matrix:

```bash
rg -n --type elixir '^\s*def [a-z_]+[?!]?\(' <module file>          # the rows: public functions
rg -n --type elixir '%[A-Z][\w.]*\{' <module file>                 # structs in heads and bodies
rg -n --type elixir 'from\(\w+ in [A-Z][\w.]*' <module file>        # schemas in queries
fd -e ex . lib/<app>                                                # the folder of each struct names its owner
```

The owner of a schema is the context whose folder holds it: `Library.Holds.Hold` belongs to `Holds`. A struct in the folder of a use case, such as `Borrowing.Facts`, belongs to that use case. Skip the structs of the standard library and of other libraries, such as `%DateTime{}` and `%Ecto.Multi{}`: they are not columns. The scans find the columns. Read each function body to choose between ● and ○.

**Return shapes and errors**:

```bash
rg -n --type elixir '\{:error, ' <path>
rg -nU --type elixir 'else\s*\n\s*_\w* ->' <path>      # catch-all else in a with
rg -n --type elixir '\brescue\b|\bcatch\b|\bthrow\(' <path>
```

**Glue between steps**, for E8:

```bash
ast-grep -p 'fn $X -> $F($A, $X) end' --lang=elixir <path>    # moves the subject out of first place
ast-grep -p 'fn $X -> $F($A, $X, $$$) end' --lang=elixir <path>
ast-grep -p 'then(&$F($A, &1))' --lang=elixir <path>
rg -n --type elixir 'then\(|elem\(' <path>
```

**Dispatch, macros and processes**:

```bash
rg -n --type elixir '^\s*%[A-Z][\w.]*\{.*\} ->' <path>  # case clauses on a struct
rg -n --type elixir 'defmacro __using__' <path>
rg -n --type elixir 'use (GenServer|Agent|Supervisor)|GenServer\.(call|cast)|:ets\.|:persistent_term\.|Process\.(put|get)\(' <path>
```

### Names in Elixir

The conventions in `elixir/naming-patterns.md` and `elixir/architecture-principles.md` §1 apply to every module and every function. The scans find each break, so this check covers all the names, not only the call sites that the review reads.

| Rule | Source | Check |
|---|---|---|
| A module name is a domain noun. It does not name a kind of code. | `naming-patterns.md` §1 | scan 1 |
| An implementation takes its name from what it is or how it works, not `Impl` or `Default` | `naming-patterns.md` §1 | scan 1 |
| A port has no `Behaviour` or `Contract` suffix. It takes its name from its role for its caller, and it lives in the folder of its caller. | `naming-patterns.md` §2 | scan 1, then scan 4 and the folder of each port |
| A predicate ends in `?`. Only a guard starts with `is_`. | `naming-patterns.md` §3 | scan 2 |
| A function that returns a field has no `get_` prefix | `naming-patterns.md` §3 | scan 2 |
| `fetch` returns a tagged tuple, `fetch!` raises, and `get` returns a value or a default | `naming-patterns.md` §3 | scan 3, then the return shapes of 2.6 |
| `new` cannot fail. `from_params` returns `{:ok, struct}` or `{:error, reason}`. | `naming-patterns.md` §4 | scan 3, then the return shapes of 2.6 |
| The module and the function read as a phrase, such as `Billing.create_invoice` | `architecture-principles.md` §1 | the call sites that the review reads |

```bash
# 1. module names that name a kind of code, or say nothing
rg -n --type elixir 'defmodule \S*(Manager|Helper|Helpers|Util|Utils|Common|Misc|Service|Services|Impl|Default|Behaviour|Contract)\b' <path>
# 2. is_ outside a guard, and get_ prefixes
rg -n --type elixir '^\s*defp? (is_|get_)\w+' <path>
# 3. the functions with a contract in their name
rg -n --type elixir '^\s*def (fetch|get|new|from_params)\w*[!?]?\(' <path>
# 4. the ports
rg -n --type elixir '@callback' <path>
```

A break of a return contract, such as a `fetch` that returns `nil`, is a D2 finding, not a naming nit.

### What each chapter means in Elixir

- **A1**: the usual form is a `case` on a field of a row that `Repo` returned, or a `with` that mixes `Repo` calls with checks of rules. The fix is the shape of a use case in `elixir/project-structure.md`: a `Facts` struct, a pure `Decision.decide/2`, and a `Plan` struct.
- **A2**: `Application.get_env/2` inside a calculation is a hidden input. An adapter that `compile_env!` chooses is a constant, and the option that overrides it in tests is an argument (`elixir/architecture-principles.md` §6).
- **A4**: the clock calls are `DateTime.utc_now/0,1`, `Date.utc_today/0`, `NaiveDateTime.utc_now/0` and `System.os_time/0,1`. The fix is a `now:` option with `Keyword.get_lazy/3`, read once at the edge.
- **B1**: in a `Multi`, a `Multi.run/3` step that calls `Repo` is a load. A `Multi.run/3` step that calls a decision is a calculation inside the transaction, which is the target shape. The order `:facts`, `:plan`, then `Multi.merge/2` for the writes, matches the five steps of `project-structure.md`.
- **B3**: the effects as data are the `Multi` steps that a context gives, such as `Loans.issue/2`, and the job structs that `Jobs.enqueue/4` adds. A context function that calls `Repo.transaction/1` itself cannot join the transaction of a use case. That is the finding when a use case needs it.
- **B4**: a module argument that a calculation calls to load data. The port of an adapter is different: it belongs in the shell, where `compile_env!` chooses it.
- **C1**: `elixir/architecture-principles.md` §11 states the rule. The usual case is an Ecto schema with an `Ecto.Enum` status and fields that have a meaning only in some statuses. The cheap fix is one changeset for each change of state, with `validate_required/2` for the fields of that state. Use tagged tuples, or one struct for each state, for values that live only in memory, such as facts and plans.
- **C2**: params and Oban args are maps with string keys. The rules in `elixir/ecto-oban-patterns.md` ("Data From Outside") apply: `Map.fetch!/2` for a required key, and a cast through a changeset before a query.
- **C3**: the usual case is an amount of money as an integer in many modules. `Money` in lending-library is the example of a value module.
- **C5**: `@enforce_keys` on the `Facts` and `Plan` structs of each use case.
- **C6**: replace the booleans with an `Ecto.Enum` field, or with one atom field in a struct.
- **C7**: the usual form is an Ecto field that both an outside source and a rule write, such as a `status` that a webhook sets and a job later overwrites with a conclusion. Keep the field for what the source said, and put the conclusion in a field of its own, or in the outcome or the plan that the use case returns.
- **D1 to D4**: `elixir/architecture-principles.md` §8 to §10, and the `fetch`/`fetch!`/`get` contracts in `elixir/naming-patterns.md` §3.
- **E1**: a context holds one subject, and its internals live in its folder (`elixir/project-structure.md`, Folders).
- **E2**: a rule that a LiveView holds breaks `elixir/phoenix-patterns.md` ("LiveView Modules") and `architecture-principles.md` §4. An inbound adapter decodes, calls one function and maps the result.
- **E7**: the table of expected modules follows `elixir/architecture-principles.md` §4 and `elixir/project-structure.md`. Two Elixir forms are common: a context function that takes the struct of a higher context, which also breaks the layer list; and a private function with a copy in two use cases, which `project-structure.md` rule 5 sends down into a context.
- **E8**: a `then/2` is correct for one step that does not take the value first, such as a library function. Two or more in one chain, or the same glue around one function at many call sites, is the finding: the function takes its subject in the wrong place. A `|>` into `case` is a matter of style, not of composition: Phoenix uses it too.
- **F1**: `elixir/architecture-principles.md` §3 and §6 give the rule and the mechanism.
- **F2**: a protocol with one `defimpl` for each struct is the fix.
- **F3**: `use Phoenix.LiveView`, `use Ecto.Schema`, `use Oban.Worker`, `use ExUnit.Case` and the `use MyAppWeb, :live_view` of the project are framework contracts. They are not findings.
- **G1 to G4**: `elixir/architecture-principles.md` §7 and `elixir/concurrency-patterns.md`. The concurrency defects themselves, such as a race in ETS, belong to a concurrency review, not to this one.

### Do not apply in Elixir

None of the heuristics is void in Elixir. Two of them apply in a weaker form:

- **C1**: the language cannot refuse an illegal struct at compile time. So "no public function builds an illegal state" means: every function that builds or changes the struct sets a legal combination, and the functions that read it match only legal shapes.
- **C3**: the language has no static types, so a wrapper struct for an id buys nothing. Give a type only to a value that has rules.

---

## Other languages

Go, TypeScript and Python have no section yet. Add one when a review needs it. Until then, the skill stops for those languages and says so.

---

## When the stance does not apply

Say so and stop. Do not review these against the catalogue:

- **A design that is object-oriented on purpose**: a rich domain model, where each type holds its data and the rules over that data. Use `review-oo-design`.
- **Adapters and the shell**: an inbound or outbound adapter, a repository, a migration. Their job is I/O. Grade only whether they hold a rule (E2).
- **Generated code**: the components that `phx.new` generates, protobuf and OpenAPI output.
- **Vendored and third-party code.**
- **Test fixtures and builders.**
- **Scripts and tools that run once.**

If most of the target is one of these, say that in the verdict. Do not report findings against code that has the correct shape for its job.
