# Elixir Ecto and Oban Patterns

These rules apply when the project uses Ecto, and the Oban section when it uses Oban.

## Transactions

### Side effects run after the commit

An HTTP call, an email or a PubSub broadcast runs after `Repo.transaction/1` returns `{:ok, _}`. It never runs inside `Repo.transaction(fn -> ... end)` or inside an `Ecto.Multi.run/3` step.

A job that must happen with the change is the exception: insert it with `Oban.insert/3` in the same `Multi`, so that it commits or rolls back with the rest.

- Why: a rollback cannot take back an email that was sent or a call that was made. The outside world then holds a state that the database does not.

```elixir
# ✅ Good — the job commits with the invoice; the broadcast waits for the commit
Multi.new()
|> Multi.insert(:invoice, Invoice.changeset(%Invoice{}, params))
|> Oban.insert(:receipt, fn %{invoice: invoice} -> SendReceipt.new(%{"invoice_id" => invoice.id}) end)
|> Repo.transaction()
|> case do
  {:ok, %{invoice: invoice}} ->
    Phoenix.PubSub.broadcast(MyApp.PubSub, "invoices", {:invoice_created, invoice.id})
    {:ok, invoice}

  {:error, _step, changeset, _changes} ->
    {:error, changeset}
end

# ❌ Avoid — the broadcast goes out even when the transaction rolls back
Repo.transaction(fn ->
  invoice = Repo.insert!(Invoice.changeset(%Invoice{}, params))
  Phoenix.PubSub.broadcast(MyApp.PubSub, "invoices", {:invoice_created, invoice.id})
  invoice
end)
```

### A `Multi` error has four elements

`Repo.transaction/1` on a `Multi` returns `{:error, step, value, changes_so_far}`. Match all four. A match on `{:error, reason}` never matches, and the failure becomes a `CaseClauseError`.

### Read inside the transaction what decides the write

A read that decides what the transaction writes belongs inside it. A read before the transaction can change before the write, and a failed read inside it rolls the write back, so a retry does the whole step again.

## Writes

- A rule of the form "one X for each Y" is a unique index in the migration and a `unique_constraint/3` in the changeset. A check and then an insert lets two requests both pass the check.
- Use `on_conflict` only when silent handling of a duplicate is the operation's contract, for example an idempotent retry. Otherwise let the constraint return its error.
- Money is `:decimal`, or integer minor units with a currency column. Never `:float`.
- Bulk writes use `Repo.insert_all/3` or `Repo.update_all/3`, not one `Repo.insert` for each row in a loop.

## Data From Outside

Params, Oban args and decoded JSON are maps with string keys.

- Read a required key with `Map.fetch!/2`. Bracket access returns `nil` for a missing key, and the `nil` travels until it fails somewhere unrelated.
- Use bracket access only for a key that is optional by contract.
- Cast params through a changeset before they reach a query. For a schemaless changeset, get the result with `Ecto.Changeset.apply_action/2`, not with `valid?` and `apply_changes/1` by hand.
- Pin every value in a query with `^`. Never interpolate a string into `fragment/1`.

## Migrations

Migrations run while the old release still serves traffic.

- **Explicit `up/0` and `down/0`, never `change/0`.** `change/0` hides an irreversible step. When `down/0` cannot restore what `up/0` removed, `down/0` raises, and its message says what it cannot restore.
- **Expand, deploy, then contract.** Add a column, deploy the code that writes it, then make it required in a later migration. A rename, a type change or a removed column that the running code still reads breaks the old release during the deploy.
- **An index on a large table is built `concurrently: true`,** with `@disable_ddl_transaction true` and `@disable_migration_lock true`. A normal index locks the table, and every request that touches it waits.
- **No backfill inside a migration.** Run it as a task after the deploy. An `update_all` or an `execute("UPDATE ...")` over a whole table holds its locks for the whole run.
- **No schema module in a migration.** Use `execute/1` or a schemaless query. A later rename of the module breaks the old migration.
- A destructive step (a dropped table or column, a narrowed type) says why in the commit message.

## Oban

A worker is an inbound adapter: the queue starts it, as a request starts a controller. It lives in `lib/my_app/adapters/inbound/jobs/`. `perform/1` decodes its args, calls one use case or one context function, and turns the result into the value that Oban expects. It holds no business rule, so the rule also works for a call that does not come from a job.

### Args

- Args are JSON. A struct, a tuple or an atom key does not survive the trip: `perform/1` gets string keys and string values.
- Args carry ids, never whole records. A record in the args is old by the time the job runs, and it puts personal data in the jobs table.
- Build and read the args in one place, so that no producer and `perform/1` disagree on the keys. In the structure of `project-structure.md`, the owner of the job defines a struct, `MyApp.Jobs.enqueue/4` encodes it, and the worker decodes the args back into it with `MyApp.Jobs.decode/2`. Other modules add the job through a step function of the owner.

```elixir
# ✅ Good — one place builds the args, and perform/1 reads them with fetch!
def new_for(invoice), do: new(%{"invoice_id" => invoice.id})

@impl Oban.Worker
def perform(%Oban.Job{args: args}) do
  invoice_id = Map.fetch!(args, "invoice_id")
  ...
end

# ❌ Avoid — the struct becomes a map of strings, and atom keys do not match
SendReceipt.new(%{invoice: invoice})
```

### Delivery

- A job runs at least once. A retry runs the whole of `perform/1` again, so every write in it is safe to repeat: a unique constraint, a state check, or an idempotency key at the external service.
- `perform/1` returns `:ok` or `{:ok, value}` on success, `{:error, reason}` to retry, `{:cancel, reason}` when a retry cannot help, and `{:snooze, seconds}` to wait. A raise also retries.
- A worker never bare-matches `{:ok, x} = Context.fun(...)`. Return `{:error, reason}` for a failure that a retry can fix, and `{:cancel, reason}` for one that it cannot.
- Every queue that a worker names exists in the Oban config. A job in a queue with no config waits forever.
- `unique:` stops a duplicate job inside its window. It does not make the side effect idempotent.
- Each queued job stores the name of its worker module, and a cron entry in config names it too. To move or rename a worker, keep an Oban worker at the old name whose `perform/1` calls the new worker, for one release. Remove it when no job with the old name is left in the queue.

### Tests

- Use `Oban.Testing`: `perform_job/3` runs a worker with JSON-encoded args, as production does, and `assert_enqueued/1` checks what a producer inserted.
- A test for a producer asserts the args that it enqueued. A test for the worker builds its args through the same function that the producer uses.

## Review Checklist

- [ ] No HTTP call, email or broadcast inside a transaction or a `Multi.run/3` step
- [ ] Jobs that must happen with a change are inserted in the same `Multi`
- [ ] `Multi` errors are matched as `{:error, step, value, changes}`
- [ ] A read that decides a write is inside the transaction
- [ ] Each "one X for each Y" rule is a unique index plus `unique_constraint/3`; no check-then-insert
- [ ] `on_conflict` only where a silent duplicate is the contract
- [ ] Money is `:decimal` or integer minor units with a currency
- [ ] Required keys of params and args are read with `Map.fetch!/2`
- [ ] Every query value is pinned with `^`; no string in `fragment/1`
- [ ] Migrations have explicit `up/0` and `down/0`, work with the running release, build large indexes concurrently, and backfill nothing
- [ ] Oban args have string keys and ids only, and one function builds them
- [ ] `perform/1` is safe to repeat and returns a tagged result on every path
- [ ] Every queue a worker names is configured
- [ ] A moved or renamed worker keeps a module at its old name for one release, and the cron entries name the new one
