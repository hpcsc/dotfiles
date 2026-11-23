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
- A module gets a behaviour where it talks to something outside the app: a vendor, HTTP, email, a file store, the clock, randomness. A module also gets one where more than one real implementation exists today, such as a set of tools or rules
- At a boundary, the consumer depends on the behaviour, and the composition root selects the implementation. The fake for tests is the second implementation, so the behaviour is not a guess
- Every other module is a plain module that callers call directly: a context, a domain module, a schema, a validator. Its tests go through its public functions, with the database sandbox where it reads or writes
- A behaviour with one implementation and no fake is speculative generality. Remove it and call the module

### 4. Single Responsibility Principle (SRP)
- Each context owns one well-defined domain responsibility
- Behaviours are small and focused
- Clear separation between concerns — a context exposes intent-revealing functions, not its schemas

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
- Pass the implementing module as an argument or option (`mailer: MyApp.Mailer.Fake`), or
- Resolve it from config at the composition root (`Application.compile_env(:my_app, :mailer, MyApp.Mailer.SMTP)`)
- Never call the real implementation of a boundary from domain logic; go through its behaviour
- Avoid mutating `Application` env in tests — inject per call instead

### 7. Processes Are Runtime Concerns, Not Code Organization
- Reach for a process (GenServer, Agent) only for runtime properties: shared state, serialization, fault isolation, backpressure
- Never wrap pure logic in a GenServer just to "structure" code — modules and functions are the unit of organization
- A process added without a runtime justification is a bottleneck and a test burden

### 8. Let It Crash — for Unexpected Errors Only
- Expected, recoverable failures return tagged tuples (`{:error, :not_found}`) the caller handles
- Unexpected failures (bugs, violated invariants) raise and let the supervisor restart
- Don't write defensive `try/rescue` around code that should crash; don't crash on input the caller can reasonably send

### 9. `with` Passes the Error Through
- When every clause returns `{:ok, value}` or `{:error, reason}`, write `with` without an `else`. The error goes back to the caller unchanged, and its reason names the step that failed.
- Add an `else` only to change a value into the caller's terms, for example a `:error` from `Map.fetch/2` into `{:error, :missing_token}`. Each `else` clause matches a shape that only one clause can return.
- Never write an `else` that must guess which clause failed, or a catch-all such as `_ -> {:error, :failed}`. It removes the reason. When two clauses return the same bare shape, change it in a private function that the clause calls, so the reason exists before `with` sees it.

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

## Application

These principles work together to create:
- **Highly maintainable code** — pure core logic that is easy to understand and modify
- **Testable components** — every boundary dependency can be replaced via its behaviour
- **Readable business logic** — contexts express domain concepts naturally
- **Resilient runtime** — supervision handles the unexpected, tagged tuples handle the expected
