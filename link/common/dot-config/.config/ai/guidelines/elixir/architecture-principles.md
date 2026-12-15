# Elixir Architecture Principles

## Core Principles

### 1. Natural Language Readability
- Module names combined with function names create English phrases (`Billing.create_invoice`, `Mailer.deliver`)
- Code reads like documentation
- Domain terminology drives naming

### 2. Functional Core, Imperative Shell
- Domain logic lives in pure functions over plain data (structs) — no processes, no I/O
- Side effects (Repo calls, HTTP, message publishing) happen at the edges, in thin orchestrating modules
- Pure core functions are trivially testable without doubles; only the shell needs them

### 3. Behaviours Only at a Boundary
- A module gets a behaviour where it talks to an outside service: a vendor, HTTP, email, a file store. A module also gets one where more than one real implementation exists today, such as a set of tools or rules
- At a boundary, the module that calls the service defines the behaviour (its port), and the composition root selects the implementation (the adapter). The fake for tests is the second implementation, so the behaviour is not a guess
- The clock and randomness are values, not behaviours. The caller reads them once at its edge and passes them in, for example with a `now:` option. A behaviour is only for a process that reads them itself, such as a timer
- Every other module is a plain module that callers call directly: a context, a domain module, a schema, a validator. Its tests go through its public functions, with the database sandbox where it reads or writes
- A behaviour with one implementation and no fake is speculative generality. Remove it and call the module

### 4. A Context Has One Public Module, and Dependencies Point Down
A context is a top-level module that owns tables, such as `Billing`: a schema in its folder declares at least one table. The modules under it, such as `Billing.Pricing`, are its internals. A top-level module that owns no table is not a context. It is a use case, a read model, an adapter or a base module. Phoenix does not say which modules other code can call, or which module can depend on which. These rules say it.

For a Phoenix project, `project-structure.md` gives the layers, their folders, the shape of a use case, and ports and adapters. The rules below apply to any Elixir project.

**What other code can use**
- Code outside a context calls only its top module. When an internal function is already the right API, the top module delegates to it with `defdelegate`.
- A schema is one exception to this rule. Other code can match on it, read its fields and join on its table. Only the context that owns the schema builds its changesets and writes its rows.
- A port that the project's layer list exports is the other exception: an adapter can implement it.
- Neither exception changes the direction of a dependency. A module never reads the tables of a context higher in the list, by a query or by a struct.

**Direction**
- Each top-level module has one place in an ordered list of layers. Use the list that the project's guidelines give. For a Phoenix project with no list of its own, use the list in `project-structure.md`.
- A module depends only on modules lower in the list. Inside one layer, the order of the list counts too. A dependency is any reference: an alias, a struct, a call, a job that the module enqueues, or a behaviour that it implements.
- So no two modules depend on each other, and no loop of three or more modules exists.
- A new top-level module gets its place in the list in the same change that adds it.
- Domain code references nothing in the web layer. A link in a message comes from a base module that reads the base URL from config. A broadcast goes through `Phoenix.PubSub`, not through the endpoint.

**How to fix a dependency that points up**

Try these fixes in this order:
1. Move the function to the module that owns the data that it reads.
2. Let a caller higher in the list call both modules and combine the results. For a page that shows the data of many contexts, that caller is a read model in the use-case layer. It reads their tables and owns none.
3. When one action must change the tables of two contexts in one transaction, the lower context builds its part as an `Ecto.Multi`. The higher context adds its own steps and runs the whole `Multi`. Give the function of the lower context a new name, so each old call site fails to compile until it moves.
4. Pass values, not a struct of a higher context. A function that takes `%Call{}` depends on the context that owns `Call`.
5. Publish an event that the higher module reacts to. When the reaction must happen, write the event in the same transaction as the change, because PubSub loses a message that no process receives. An event adds code and a delay, so it is the last choice.

**Where new code goes**
- Interface code, an inbound adapter in `project-structure.md`, decodes its input, calls one function of the app and encodes the result. It holds no business rule. A line that a second interface for the same action must copy is a business rule, and it goes in the app.
- A new function goes in the context that owns the records that it writes. A function that only reads goes in the context that owns what it reads.
- A function that writes the records of two contexts in one action goes in a use case above both, such as `Checkout` over `Orders` and `Payments`.
- A context holds one subject. When its public functions form groups that share no schema and no private function, it holds two: split it. One context for each table is the opposite mistake.

**Tools that check the list**
- When the project uses the `boundary` library, a new context declares `use Boundary` with its `deps` and `exports`. A `deps` entry that points up the list is a defect.
- When a lint keeps an allowlist of old dependencies that point up, never add an entry to it. An entry goes away only when a fix removes the dependency. A new dependency that points up is a defect, even when the lint lets the old ones pass.

```elixir
# ✅ Good — the LiveView calls the top module
def handle_event("issue", %{"invoice" => params}, socket) do
  case Billing.issue_invoice(socket.assigns.current_scope, params) do
    {:ok, invoice} -> {:noreply, push_navigate(socket, to: ~p"/invoices/#{invoice}")}
    {:error, changeset} -> {:noreply, assign(socket, form: to_form(changeset))}
  end
end

# ❌ Avoid — the LiveView calls internal modules and holds the order of the steps
def handle_event("issue", %{"invoice" => params}, socket) do
  total = Billing.Pricing.total(params["lines"])
  {:ok, invoice} = Billing.Invoices.insert(params, total)
  ...
end
```

### 5. Role Behaviour Pattern
- Define behaviours based on what consumers need, not what implementers provide
- A behaviour represents the role a collaborator plays in a specific interaction
- Expose only the callbacks required for that interaction

**Two Approaches:**
- **Provider-Defined**: module defines a behaviour for pluggable implementations (e.g., `MyApp.EventStream`, `MyApp.Mailer`)
- **Consumer-Defined**: consumer defines a behaviour for only what it needs (e.g., wrapping the Stripe SDK)

**Rule of Thumb:**
- Building reusable infrastructure → provider-defined behaviour
- Consuming external dependencies → consumer-defined (role) behaviour
- In doubt → start with consumer-defined (easier to refactor later)
- Both apply only where principle 3 gives a module a behaviour

### 6. Dependency Injection
These apply to a boundary from principle 3. A plain module needs no injection.
- The composition root chooses the adapter in config: `config :my_app, MyApp.UseCases.Invoicing, mailer: MyApp.Adapters.Outbound.Mailer.SMTP`. The caller reads it with `Application.compile_env!(:my_app, [__MODULE__, :mailer])`, so its code never names the adapter
- An option overrides the config for one call: `mailer: MyApp.Adapters.Outbound.Mailer.Fake`. Tests use the option
- Never call the real implementation of a boundary from domain logic; go through its behaviour
- Do not change `Application` env in tests. Inject per call instead

### 7. Processes Are Runtime Concerns, Not Code Organization
- Reach for a process (GenServer, Agent) only for runtime properties: shared state, serialization, fault isolation, backpressure
- Never wrap pure logic in a GenServer just to "structure" code — modules and functions are the unit of organization
- A process added without a runtime justification is a bottleneck and a test burden
- The callbacks of a process hold no domain rule. Each callback calls a function of a pure module over the state, and replies with its result. The rules then have tests that start no process.
- One module owns the calls to a process. It has one public function for each message. No other module calls `GenServer.call/3`, `GenServer.cast/2` or `send/2` with the name of that process.

### 8. Let It Crash — for Unexpected Errors Only
- Expected, recoverable failures return tagged tuples (`{:error, :not_found}`) the caller handles
- Unexpected failures (bugs, violated invariants) raise and let the supervisor restart
- Don't write defensive `try/rescue` around code that should crash; don't crash on input the caller can reasonably send

### 9. `with` Passes the Error Through
- When every clause returns `{:ok, value}` or `{:error, reason}`, write `with` without an `else`. The error goes back to the caller unchanged, and its reason names the step that failed.
- Add an `else` only to change a value into the caller's terms, for example a `:error` from `Map.fetch/2` into `{:error, :missing_token}`. Each `else` clause matches a shape that only one clause can return.
- Never write an `else` that must guess which clause failed, or a catch-all such as `_ -> {:error, :failed}`. It removes the reason. When two clauses return the same bare shape, change it in a private function that the clause calls, so the reason exists before `with` sees it.
- Use the existing reason when a step returns a closed set of reasons that the module owns, such as `:not_configured` or `:unknown_provider`.
- When a step returns an open or borrowed reason from another library or subsystem, normalize it before `with` into a step-specific shape, such as `{:error, {:register_person, reason}}`. Do this in a private function or a small reusable helper. Keep the original reason for logs and debugging; do not replace it with a generic `:failed`.

```elixir
# ✅ Good — each step returns its own tagged error, and with passes it through
with {:ok, account} <- Accounts.fetch(scope, id),
     {:ok, plan} <- Plans.propose(account, params) do
  Plans.save(scope, plan)
end

# ❌ Avoid — the caller cannot tell a missing account from a refused plan
with {:ok, account} <- Accounts.fetch(scope, id),
     {:ok, plan} <- Plans.propose(account, params) do
  Plans.save(scope, plan)
else
  _ -> {:error, :failed}
end
```

### 10. A Handled Failure Leaves a Log Line
- When code turns an `{:error, reason}` into something else, such as a flash, an empty state, a default, a cancelled job or a `:ok`, it logs the failure with `Logger.warning` or `Logger.error`. Otherwise nothing records that it happened.
- Put the event and the kind of failure in structured metadata, with the ids that find the record. Never log personal data: no `inspect/1` of a struct, a changeset, params or a message.
- Store a constant reason, such as `"llm_evaluation_failed"`, never the error text of an external service. The log line carries the detail.
- Work that can run for minutes logs when it starts, with how many items it has, and when it ends. A log that shows only the result cannot tell a slow run from a stuck one.

### 11. The Shape of Data Allows Only Legal States
- No public function builds a state that the domain forbids. For a schema with a status, give each change of state its own changeset, which sets the fields of that state and clears the others. For a value in memory, use a tagged tuple or one struct for each state, such as `{:ready, until}`.
- One atom field replaces a set of booleans that together say one state. Two booleans that the domain never sets together are one field with three values.
- A map that more than one module reads with the same keys becomes a struct, with `@enforce_keys` for the keys that must be there. Params and job args stay maps only until the cast at the boundary.
- Parameters that go together through several functions become one struct, with the name that the domain uses for it.

```elixir
# ✅ Good — each change of state sets the fields of that state
def pay_changeset(%Order{} = order, %DateTime{} = paid_at),
  do: change(order, status: :paid, paid_at: paid_at)

def cancel_changeset(%Order{} = order),
  do: change(order, status: :cancelled, paid_at: nil)

# ❌ Avoid — a caller can set :paid with no paid_at, or :cancelled with one
def status_changeset(%Order{} = order, status, paid_at),
  do: change(order, status: status, paid_at: paid_at)
```

### 12. The Functions of One Subject Compose
- A function takes its subject as the first argument, because `|>` passes the value there. Two conventions come before this rule: the scope is the first argument of a context function, and a framework fixes the order of its callbacks.
- An operation that cannot fail returns the type that it takes, so that the caller can chain the next operation. `Ecto.Multi`, `Ecto.Changeset` and `Plug.Conn` work this way. A context gives each write as a function that takes a `Multi` first and returns it.
- A step that can fail returns `{:ok, value}` or `{:error, reason}`, and the steps go in a `with` (principle 9). In a pipe, use the `!` variant only when the caller expects success and a failure is a bug.
- Composition is a means, not a goal. Do not split a function only so that its parts chain. A token struct, such as `Plug.Conn`, is for one narrow flow that many functions share, not for every module.

```elixir
# ✅ Good — each step takes the Multi first and returns it
Multi.new()
|> Invoices.issue(invoice)
|> Payments.charge(payment)
|> Repo.transaction()

# ❌ Avoid — the Multi is the last argument, so each step needs glue
Multi.new()
|> then(&Invoices.issue(invoice, &1))
|> then(&Payments.charge(payment, &1))
|> Repo.transaction()
```

## Application

These principles work together to create:
- **Highly maintainable code** — pure core logic that is easy to understand and modify
- **Testable components** — every boundary dependency can be replaced via its behaviour
- **Readable business logic** — contexts express domain concepts naturally
- **Resilient runtime** — supervision handles the unexpected, tagged tuples handle the expected
