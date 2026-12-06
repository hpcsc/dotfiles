# Elixir Project Structure: Layers, Use Cases, Ports and Adapters

These rules apply when the project uses Phoenix and Ecto. They give each module one place, and they make every dependency point in one direction. Subjects that own the data sit at the bottom. Feature-shaped use cases combine them above. Adapters connect the app to the outside at the top.

A reference implementation is in `~/Personal/Code/lending-library`. Each rule below stands alone without it.

## The Layers

A module depends only on modules lower in this list. Inside one layer, the order of the project's list counts too.

| Layer | Folder | What it holds | What it can use |
|---|---|---|---|
| Inbound adapters | `lib/my_app_web/` for HTTP and LiveView, and `lib/my_app/adapters/inbound/` for the rest, such as Oban workers in `adapters/inbound/jobs/` | Code that the outside starts: LiveViews, controllers, webhook handlers, workers, Mix tasks | Use cases, contexts, the base, and the job structs that the layer list exports |
| Outbound adapters | `lib/my_app/adapters/outbound/<service>/` | Code that the app starts: the implementation of a port for email, SMS, a payment API, a file store | Its port and the base only |
| Use cases | `lib/my_app/use_cases/` | Feature-shaped modules that run one use case over more than one context, and read models | Contexts and the base |
| Contexts | A module with a folder, at the top of `lib/my_app/` | Subjects. Each one owns its tables and the rules for them. | Lower contexts and the base |
| Base | A single file at the top of `lib/my_app/` | The scope of the caller, values with no domain rule such as money, and the tools that write to the database: `Repo` for rows, `Jobs` for jobs. Also `PubSub`. | Lower base modules |

`MyApp.Application` and `config/` are the composition root. `MyApp.Application` starts the processes and can use any module. `config/` chooses the adapter for each port, and the worker for each job struct. In an app with event-sourced contexts, `MyApp.EventSourcing` and `MyApp.EventSourcing.Supervisor` are part of the composition root too.

## The Rules

1. **A module depends only on modules lower in the list.** An alias, a struct, a call, an enqueued job and an implemented behaviour all count.
2. **Code outside a top-level module uses only its top module, its schemas and its exported modules.** Other code can match on a schema, read its fields and join on its table. An adapter can use a module that the layer list exports: a port that it implements, or a job struct that it decodes. Neither exception changes the direction of rule 1.
3. **Only the context that owns a table builds its changesets and writes its rows.**
4. **An outbound adapter uses only the port that it implements and the base.** It never calls a use case or a context. The port data carries all that the adapter needs.
5. **A use case calls no other use case.** A step that two use cases share belongs in a context.
6. **A worker is an inbound adapter in `lib/my_app/adapters/inbound/jobs/`, and each job has one owner: the module whose function the worker calls.** The owner describes the job with a struct and enqueues it with `MyApp.Jobs.enqueue/4`. A map in `config/` names the worker for each struct, so the owner never names the worker. The worker decodes its args back into the struct with `MyApp.Jobs.decode/2`. Other modules add the job through a step function of the owner. A cron worker needs no struct, because only `config/` names it.
7. **A port is only for an outside service.** Oban needs no port: a job is a row in the same database, in the same transaction, so `MyApp.Jobs` is a base module, as `Repo` is. A message to an outside queue, such as SQS or Kafka, is an outbound call, so it gets a port.
8. **A new top-level module gets its place in the layer list in the same change that adds it.**

Rule 4 stops a hidden loop. An email adapter that loads the member to find the address makes the use case call the adapter, and the adapter call a context. Its read also happens after the commit, outside the transaction that locked the data.

## Folders

A folder groups whole modules by their role. It never splits one subject by the kind of code.

- `lib/my_app/use_cases/` holds whole use cases. Each one keeps all its code in its own folder, such as `use_cases/borrowing/`.
- A folder for each kind of code, such as `schemas/`, `queries/` and `services/` with a piece of `Loans` in each, is the organization by technical layer that this structure avoids.
- Contexts stay at the top of `lib/my_app/`, where `mix phx.gen.context` puts them. Do not add a `contexts/` folder.
- `lib/my_app/adapters/` has one folder for each direction: `inbound/` and `outbound/`. The folder shows which rule applies: an outbound adapter can use only its port and the base, and an inbound adapter calls the app. The long module names cost little, because only `config/` and the tests name an adapter.
- Do not add a `base/`, `shared/` or `utils/` folder. A folder like that collects helpers with no subject.
- Module names follow the folders: `MyApp.UseCases.Borrowing`, `MyApp.Adapters.Outbound.Mailer.SMTP`. A module that moves to another layer gets a new name, so the move shows in the review.
- Inside a large context or use case, sub-folders for its features are correct.
- If a change for one feature touches the folders of three layers, the code sits with its kind and not with its subject.

## Contexts

- A context owns at least one table: a schema in its folder declares it.
- Each write is a function that adds a step to an `Ecto.Multi`, such as `Loans.issue(multi, attrs)` and `Loans.close(multi, loan, returned_at, staff)`. The context builds its own changesets in those steps.
- A rule that more than one feature uses lives in a context, as a pure function. For example, `Fines.late_fee/2` serves the return and the member page, so the two cannot disagree.
- A module of rules inside the context, such as `Loans.Policy`, holds pure functions. The top module delegates to it with `defdelegate`.

## Use Cases

A use case runs five steps. The I/O happens only at the start and at the end.

```elixir
def borrow(%Scope{} = scope, params, opts \\ []) do
  now = Keyword.get_lazy(opts, :now, fn -> DateTime.utc_now(:second) end)

  with {:ok, request} <- Request.cast(params) do
    Multi.new()
    |> Multi.run(:facts, fn _repo, _changes -> load_facts(request) end)
    |> Multi.run(:plan, fn _repo, %{facts: facts} -> Decision.decide(facts, now) end)
    |> Multi.merge(fn %{plan: plan} -> write(scope, plan, now) end)
    |> Repo.transaction()
    |> finish()
  end
end
```

| Step | Where | Why |
|---|---|---|
| 1. Check the input | `UseCase.Request`, an embedded schema with `apply_action/2` | Only valid data reaches a query |
| 2. Load the facts | `Multi.run(:facts, ...)`, inside the transaction, with a row lock where two requests can race | A read that decides a write cannot change before the write |
| 3. Decide | `UseCase.Decision.decide/2`, a pure function of the facts and the time. It returns a plan or `{:error, reason}`. | The rules have tests with no database and no clock |
| 4. Write | `Multi.merge/2` with the `Multi` steps of the contexts | Each context writes only its own tables |
| 5. Publish | Broadcasts after `Repo.transaction/1` returns. A message that must go out is an Oban job that a step adds to the `Multi`, and its worker calls the outbound adapter. | A rollback cannot take back a message that went out. A job commits with the change, and Oban retries it. |

- **Facts and plans are structs with `@enforce_keys`** in the folder of the use case, such as `Borrowing.Facts` and `Borrowing.Plan`.
- **A rule that combines facts from more than one context, and that only one use case uses, lives in the `Decision` of that use case.** For example, who can borrow depends on facts from four contexts, so `Borrowing.Decision` owns it. When a second use case needs the rule, it moves down into a context.
- **The time is a value.** The use case reads the clock once at its edge, with `DateTime.utc_now(:second)`, and a `now:` option lets a test choose it. Randomness works the same way.
- **The use case translates errors into its own terms.** It matches the four-element error of the `Multi`. A unique-constraint error becomes a domain reason, such as `{:error, :copy_on_loan}`. A lookup that two steps share gets a private function, so each step returns its own reason, such as `:member_not_found` or `:copy_not_found`.
- **A use case that a job starts with ids that it reads itself has no step 1.** For example, a cron job that expires holds reads their ids, then runs steps 2 to 5 once for each hold, each in its own transaction, so one failure does not undo the others.
- **A read model is a use-case module that only reads.** It reads the tables of many contexts and owns none, such as `MemberActivity` for a member page. A projector of the events of more than one context is the one read model that owns a table, as "Event-Sourced Contexts" tells.

## Ports and Adapters

| | Inbound adapter | Outbound adapter |
|---|---|---|
| Who starts the action | The outside: a person, a job, a webhook | The app |
| How it depends on the app | It calls the public functions of the app. It needs no port. | It implements a port that the app defines. The dependency is inverted. |
| Its own work | Check the permission, decode the input, call one function, map the result to a page, a status or a job result | Timeouts, retries, and the translation of each error of the service into a value that the port allows |
| How to test it | Drive it with `Phoenix.LiveViewTest`, `Phoenix.ConnTest` or `Oban.Testing` | A fake replaces it in the tests of the app. A contract test can run the real adapter against the service. |

The role decides the kind, not the folder. An Oban worker in the folder of a context is an inbound adapter, because the queue starts it.

### A port and its adapter

`development-workflow.md` steps 3 to 7 give the code. In short:

- The module that calls the service defines the port: a use case, or a context when the call is a rule of its subject, such as `MyApp.Holds.Notice` for "a hold that becomes ready sends its member a notice". The layer list exports it.
- The adapter lives in `lib/my_app/adapters/outbound/<service>/` and declares `@behaviour` for the port.
- Config at the composition root chooses the adapter, and the caller reads it with `Application.compile_env!/2`, so its code never names the adapter.
- The fake lives in `test/support/`, and a test passes it as an option. A test never changes `Application` env.

### Jobs

A worker is an inbound adapter, because the queue starts it. It lives in `lib/my_app/adapters/inbound/jobs/`. It decodes its args, calls one function of its owner, and turns the result into the value that Oban expects.

The owner must add the job to its `Multi`, but it must not name the worker, which sits higher in the list. So the owner describes the job as its own data, and `MyApp.Jobs`, a base module, turns that data into an Oban job:

```elixir
# lib/my_app/jobs.ex: base layer, beside Repo
defmodule MyApp.Jobs do
  @workers Application.compile_env!(:my_app, [__MODULE__, :workers])

  def enqueue(%Ecto.Multi{} = multi, step, %job{} = description, opts \\ []) do
    args = encode(description)
    Oban.insert(multi, step, Map.fetch!(@workers, job).new(args, opts))
  end

  def decode(job, %{} = args) do
    fields = job.__struct__() |> Map.keys() |> List.delete(:__struct__)
    struct!(job, Map.new(fields, &{&1, Map.fetch!(args, Atom.to_string(&1))}))
  end

  # encode/1 turns each field into a string key, and refuses a value that is not plain, such as a map
end

# MyApp.Holds: the owner describes the job with its own struct
def mark_ready(%Multi{} = multi, %Hold{} = hold, %Date{} = ready_until) do
  multi
  |> Multi.update({:ready_hold, hold.id}, Hold.status_changeset(hold, :ready, ready_until))
  |> Jobs.enqueue({:ready_notice, hold.id}, %ReadyNotice{hold_id: hold.id})
end

# config/config.exs: the composition root maps each struct to its worker
config :my_app, MyApp.Jobs,
  workers: %{MyApp.Holds.ReadyNotice => MyApp.Adapters.Inbound.Jobs.SendReadyNotice}

# MyApp.Adapters.Inbound.Jobs.SendReadyNotice: the worker decodes the args into the struct
def perform(%Oban.Job{args: args}) do
  %ReadyNotice{hold_id: hold_id} = Jobs.decode(ReadyNotice, args)
  Holds.send_ready_notice(hold_id)
end
```

- `MyApp.Jobs` is the one module that knows Oban. It applies one rule to every job: the args carry only plain values, such as ids.
- `worker.new/2` still applies the worker's own options, such as its queue and `max_attempts`.
- The map holds module names as atoms, so `MyApp.Jobs` never references a worker at compile time.
- The struct defines the keys of the args on both sides, so the owner and the worker cannot drift apart. The layer list exports the struct, so that the worker can use it.
- No compiler checks the map. A test checks that each worker in the map is an Oban worker, and the test of each owner asserts its job with `assert_enqueued/1`.
- Two use cases that both make a hold ready call `Holds.mark_ready/3`. Neither one knows about the job.
- Step names carry the id, such as `{:ready_hold, hold.id}`, so one `Multi` can hold the step more than once.
- When a module needs the job without another change, the owner gives a separate step function for it.
- A cron worker needs no struct. Only `config/` names it, and it calls the use case that it runs.
- The worker of an outside queue is different: the publisher is an outbound adapter behind a port, and the consumer is a separate inbound adapter.
- Do not enqueue by a worker name in a string, such as `Oban.Job.new(args, worker: "MyApp...")`. The compiler and the lint cannot see a string, so a rename breaks it with no warning.

### What gets no port

| Dependency | Why it stays direct |
|---|---|
| `Repo` and Ecto | A changeset holds the validation rules of a context, and an `Ecto.Multi` lets several contexts write in one transaction. A repository port hides both, and each context then needs a second model. The decisions are pure functions over loaded facts, so the rules have tests with no database anyway, and the SQL sandbox makes database tests fast. |
| The clock and randomness | They are values at the edge of the use case. A behaviour is only for a process that reads them itself, such as a timer. |
| `Phoenix.PubSub` | A broadcast after the commit is a step at the edge of the use case, not a rule |
| Oban | `MyApp.Jobs` calls `Oban.insert/3` directly, as a base module beside `Repo`. A job is a row in the same database, inserted in the same transaction as the change. A port must still take an `Ecto.Multi`, so it hides little, and `Oban.Testing` gives `assert_enqueued/1` and `perform_job/3`. |

## Event-Sourced Contexts

These rules apply when a context keeps its data as events with Commanded and EventStore. The feature `commanded` of the catalog in `~/Personal/Code/feature-compose` is a reference implementation, with the sample context `Holds`.

An event-sourced subject is a context. Its stream holds its data in place of tables, and its aggregate holds its rules.

| Part | Layer | Place | Why |
|---|---|---|---|
| `MyApp.EventStore`, with `use EventStore` | Base | `lib/my_app/event_store.ex` | It stores events, as `Repo` stores rows. |
| `MyApp.Commands.dispatch/2` | Base | `lib/my_app/commands.ex` | It is the one module that knows the Commanded application. It reads the application from `config/`, as `MyApp.Jobs` reads the map of workers. |
| `MyApp.EventSourcing`, with `use Commanded.Application` | Composition root | `lib/my_app/event_sourcing.ex` | It names the router of each context, so it is above all contexts. |
| `MyApp.EventSourcing.Supervisor` | Composition root | `lib/my_app/event_sourcing/supervisor.ex` | It starts the Commanded application, and then each projector, handler and process manager with the option `application:`. |
| The aggregate | Context | `lib/my_app/<context>/<aggregate>.ex` | `execute/2` decides and `apply/2` changes the state. Both are pure functions. |
| The commands and the router | Context, not exported | `lib/my_app/<context>/commands/`, `lib/my_app/<context>/router.ex` | Only the context that owns a stream dispatches commands to it. |
| The events | Context | `lib/my_app/<context>/events/` | The layer list exports each event that a module of a higher layer matches on. |
| A projector of the events of one context, and its schema | Context | `lib/my_app/<context>/` | The table has one writer, its context. |
| A projector of the events of more than one context | Use case | `lib/my_app/use_cases/<read model>/` | It is a read model that owns one table. |
| A process manager over more than one context | Use case | `lib/my_app/use_cases/<use case>/` | It runs one use case over more than one context. The layer list exports the commands that it sends. |
| An event handler that calls an outside service | Inbound adapter | `lib/my_app/adapters/inbound/event_handlers/` | The stream starts it, as the queue starts a worker. It decodes the event and calls one function. |

The five steps of a use case change in an event-sourced context:

| Step | In an event-sourced context |
|---|---|
| 1. Check the input | The top module of the context casts the params with an embedded schema, and builds the command. |
| 2. Load the facts | Commanded loads the aggregate from its stream. The aggregate runs one command at a time, and the append checks the version of the stream. |
| 3. Decide | `execute/2` of the aggregate returns the events or `{:error, reason}`. |
| 4. Write | Commanded appends the events. |
| 5. Publish | Each handler and projector reads the stream after the append. The stream keeps each event, so it does the work of a job in the `Multi`. |

1. **No module outside the composition root names the Commanded application.** A context sends a command with `MyApp.Commands.dispatch/2`, and the supervisor gives each handler the application when it starts it. The lint skips each reference to a module of the composition root, so it does not find this dependency.
2. **An event-sourced context cannot join a `Multi`.** The process of the aggregate appends the events, and a transaction of `Repo` belongs to one process. A workflow over an event-sourced context and another context is a process manager or a handler, and the two contexts agree later.
3. **The time is a field of the command.** The top module of the context reads the clock once, with a `now:` option, so `execute/2` reads no clock.
4. **A projector is the one writer of its table.** It writes through the `Ecto.Multi` that `project` gives. A projector of the events of more than one context is a read model that owns its table, so it is a use case that writes.
5. **A context waits for its projectors when a page reads their tables after the command.** It dispatches with `consistency: :strong`, and the projector declares `consistency: :strong`.
6. **A handler must be safe to run again.** The stream gives each event at least once.

## The Lint

Each project with this structure has `mix xref.layers` in `lib/mix/tasks/`, and `mix precommit` runs it. Copy it from the reference implementation. The task holds the layer list as code:

```elixir
@layers [
  inbound: [MyAppWeb, MyApp.Adapters.Inbound],
  outbound: [MyApp.Adapters.Outbound],
  use_cases: [MyApp.UseCases.MemberActivity, MyApp.UseCases.ExpireHolds, MyApp.UseCases.Returning, MyApp.UseCases.Borrowing],
  contexts: [MyApp.Fines, MyApp.Holds, MyApp.Loans, MyApp.Catalog, MyApp.Members],
  base: [MyApp.Scope, MyApp.Money, MyApp.Repo, MyApp.Jobs, MyApp.PubSub]
]

@exports [MyApp.Holds.Notice, MyApp.Holds.ReadyNotice]
@may_use [outbound: [:base]]
@composition_root [MyApp.Application]
```

- It reads the syntax tree of each file in `lib/`, and resolves aliases, grouped aliases and `__MODULE__`. A module with `use Ecto.Schema` counts as a schema.
- It fails on four kinds of reference:
  - a dependency that points up the list
  - a module inside another top-level module that is not a schema and not exported
  - a reference from a limited layer, such as `outbound`, to a layer outside its `@may_use` list
  - a top-level module with no place in the list
- Its rules have tests that use small inline sources, one for each kind of failure.
- The `boundary` library is the alternative. It declares `deps` and `exports` in each module, but it is a new dependency and it needs a line in each top-level module.
- In an app that already breaks the rules, the lint starts with an allowlist. `architecture-principles.md` principle 4 says how to handle it.

## Tests for Each Layer

| What | How |
|---|---|
| A decision | `ExUnit.Case, async: true`, with no database. Build the facts as structs in the test, and give the time as a value. |
| A use case | `DataCase`. Call the public function with `now:` and the fake ports. Assert through the public API, for example the read model. After a refusal, read back and check that nothing changed. |
| A context | `DataCase`, through its public functions: the constraints, and the steps that a use case does not reach |
| A rule that a context owns | A pure test of the function, such as `Fines.late_fee/2`. Do not test it again through each use case that uses it. |
| An inbound adapter | `Phoenix.LiveViewTest`, with `render_async/1` before each assertion that needs loaded data |
| An outbound adapter | A contract test against the real service, with `@tag :integration` |
| A worker | `perform_job/3` from `Oban.Testing`, with `testing: :manual` in `config/test.exs`. The test of the module that adds the job asserts it with `assert_enqueued/1`. |
| An aggregate | `ExUnit.Case, async: true`, with no event store. Call `execute/2` and `apply/2` with structs that the test builds. |
| An event-sourced context | `DataCase` with `async: false`, through its public functions, with the in-memory event store of Commanded in `config/test.exs`. `config/test.exs` also stops `MyApp.Application` from the start of `MyApp.EventSourcing.Supervisor`, and each test starts it with `start_supervised!/1`. So each test gets an empty event store. The projectors write through the shared connection of the SQL sandbox, so the test cannot be `async`. |
| The lint | Inline sources, one for each kind of failure |

## Where New Code Goes

1. **A rule of one subject** goes in its context, for example a new fee rule in `Fines`.
2. **A write to the tables of one context** goes in that context, as a function or as a step for a `Multi`.
3. **A use case over two or more contexts** goes in a new module in `lib/my_app/use_cases/`, with the five steps.
4. **A page that shows the data of many contexts** gets a read model in `lib/my_app/use_cases/`.
5. **An outside service** gets a port in the module that calls it, an adapter in `lib/my_app/adapters/outbound/`, and a fake in `test/support/`.
6. **A new entry point**, such as a JSON API or a webhook, is an inbound adapter. It decodes its input and calls one function of the app.
7. **A new job** gets a struct in its owner, the module whose function it calls, and a worker in `lib/my_app/adapters/inbound/jobs/` that decodes its args with `MyApp.Jobs.decode/2`. An entry in the map of workers in `config/` links the two, and the layer list exports the struct. Other modules add the job through a step function of the owner. A cron worker needs no struct.
8. **A new top-level module** gets its place in the layer list in the same change.
9. **A subject that keeps its data as events** is a context with an aggregate, commands, events and a router. The Commanded application gets its router, and the supervisor gets its projectors.

## Checklist

- [ ] Each new top-level module has its place in the layer list, and `mix xref.layers` passes
- [ ] A use case runs the five steps: check, load inside the transaction, decide in a pure function, write through the contexts, publish after the commit
- [ ] A decision is a pure function of the facts and the time, with tests that need no database
- [ ] The time enters as a value, through a `now:` option
- [ ] Each write of a context is a function that adds a step to an `Ecto.Multi`
- [ ] A use case calls no other use case
- [ ] An outside service has a port in the module that calls it, an adapter in `lib/my_app/adapters/outbound/`, a fake in `test/support/`, and the choice of adapter in `config/`
- [ ] An outbound adapter uses only its port and the base
- [ ] A worker lives in `lib/my_app/adapters/inbound/jobs/`; its owner enqueues a struct with `MyApp.Jobs.enqueue/4`, `config/` maps the struct to the worker, the worker decodes with `MyApp.Jobs.decode/2`, and other modules add the job through a step function of the owner
- [ ] A message that must go out with a change is a job in the same `Multi`; a port only for an outside service, not for Oban
- [ ] An inbound adapter decodes, calls one function and maps the result. It holds no business rule.
- [ ] Folders group whole modules by role, module names follow the folders, and no folder splits a subject by the kind of code
- [ ] An event-sourced context dispatches with `MyApp.Commands.dispatch/2`, and no module outside the composition root names the Commanded application
- [ ] An aggregate decides in `execute/2` with the time from the command, and its tests need no event store
- [ ] A workflow over an event-sourced context and another context is a process manager or a handler, not one `Multi`
