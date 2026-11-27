# Elixir Development Workflow

## When Creating New Components

Follow this workflow when adding new functionality:

### 1. Identify the Business Concept
Choose a noun that represents the application concept. Think domain language, not technical implementation.

Examples:
- ✅ `Provisioning`, `Billing`, `EventStream`, `Mailer`
- ❌ `MailerManager`, `HandlerHelper`, `Utils`

### 2. Decide Whether It Is a Boundary
Most components are not. A context, a use case, a domain module, a schema or a validator is a plain module: write it, call it directly, and go on to *When Organizing Code*.

Steps 3 to 7 apply only when the component talks to an outside service (a vendor, HTTP, email, a file store), or when more than one real implementation exists today. The clock and randomness are values, not boundaries. See `architecture-principles.md` principle 3.

### 3. Define the Port in the Module That Calls the Service
The module that needs the service defines the behaviour: its port. Usually that module is a use case. The port asks only for what the caller needs, and its data carries all that an adapter needs, so the adapter loads nothing from the app.

```elixir
defmodule MyApp.UseCases.Invoicing.Mailer do
  @callback deliver(%{to: String.t(), subject: String.t(), body: String.t()}) ::
              :ok | {:error, term()}
end
```

The project's layer list exports the port, so that an adapter can implement it. A reusable library that the project publishes is the exception: it defines its own behaviour, as `architecture-principles.md` principle 5 says.

### 4. Put Each Adapter in `lib/my_app/adapters/outbound/`
One module for each implementation, named for what it is or how it works. The fake goes in `test/support/`, not next to the real adapter.

```
lib/my_app/
├── use_cases/
│   ├── invoicing.ex
│   └── invoicing/mailer.ex     # MyApp.UseCases.Invoicing.Mailer: the port
└── adapters/outbound/
    └── mailer/smtp.ex          # MyApp.Adapters.Outbound.Mailer.SMTP: the real adapter
test/support/
└── mailer_fake.ex              # MyApp.Adapters.Outbound.Mailer.Fake
```

An adapter uses only its port and the base. It never calls a use case or a context.

### 5. Declare Compliance
`@behaviour` plus `@impl true` on every callback. The compiler then checks the contract.

```elixir
defmodule MyApp.Adapters.Outbound.Mailer.SMTP do
  @behaviour MyApp.UseCases.Invoicing.Mailer

  @impl true
  def deliver(email), do: ...
end
```

### 6. Write the Fake in `test/support/`
The fake implements the same port.

```elixir
defmodule MyApp.Adapters.Outbound.Mailer.Fake do
  @behaviour MyApp.UseCases.Invoicing.Mailer

  @impl true
  def deliver(email) do
    send(self(), {:delivered, email})
    :ok
  end
end
```

For contract-verified mocks, define the Mox mock against the same port:

```elixir
# In test/test_helper.exs
Mox.defmock(MyApp.Adapters.Outbound.Mailer.Mock, for: MyApp.UseCases.Invoicing.Mailer)
```

### 7. Choose the Adapter at the Composition Root
Config chooses the adapter, and an option overrides it for one call. The caller never names the adapter in its code.

```elixir
# config/config.exs
config :my_app, MyApp.UseCases.Invoicing, mailer: MyApp.Adapters.Outbound.Mailer.SMTP

# lib/my_app/use_cases/invoicing.ex
@mailer Application.compile_env!(:my_app, [__MODULE__, :mailer])

def send_invoice(scope, invoice_id, opts \\ []) do
  mailer = Keyword.get(opts, :mailer, @mailer)
  ...
end
```

A test passes `mailer: MyApp.Adapters.Outbound.Mailer.Fake`. It never changes `Application` env.

## When Organizing Code

### 1. Use Feature-Based Organization
Group related functionality by business domain, not by technical layer. A folder can group whole modules by their role, but it never splits one subject by the kind of code. `architecture-principles.md` principle 4 says which module a new function goes in, and which modules other code can call. For a Phoenix project, `project-structure.md` gives the layers and their folders.

```
lib/my_app_web/                 # inbound adapters: HTTP and LiveView
lib/my_app/
├── adapters/
│   ├── inbound/jobs/           # inbound adapters: Oban workers
│   │   └── send_receipt.ex
│   └── outbound/               # outbound adapters
│       └── mailer/smtp.ex
├── use_cases/                  # use cases and read models
│   ├── checkout.ex
│   └── checkout/
├── billing.ex                  # a context, with its own folder
├── billing/
│   ├── invoice.ex
│   └── payment.ex
└── money.ex                    # a base module
```

### 2. Apply Natural Language Naming
Make code self-documenting through thoughtful naming.

### 3. Write Comprehensive Tests
Use the established testing patterns:
- Test observable behaviors through public functions
- Use `describe` blocks per operation, sentence-style test names
- `async: true` unless the test touches shared global state
- Put fakes in `test/support/`, and pass them as an option
- Include both happy path and error scenarios

## Quality Gates

Run before considering any change done:

```bash
mix format                          # canonical formatting
mix compile --warnings-as-errors    # warnings are defects
mix test                            # full suite green
mix xref.layers                     # the layer list (when the project has it)
mix credo --strict                  # lint (when the project uses Credo)
mix dialyzer                        # type checks (when the project uses Dialyzer)
```

## Quick Checklist

When creating new components, verify:
- [ ] Module name is a domain noun (not `Manager`, `Helper`, `Utils`)
- [ ] Code outside a context calls only its top module; only the context that owns a schema writes it
- [ ] No new dependency points up the layer list: no alias, struct, call, enqueued job or implemented behaviour of a higher module, and no new entry on a layer allowlist
- [ ] A new top-level module has its place in the layer list
- [ ] Controllers, LiveViews and Oban workers decode, call one function of the app and encode; they hold no business rule
- [ ] A new function is in the context that owns the records it writes, or, when it writes nothing, the records it reads
- [ ] A behaviour only at a boundary, or where more than one real implementation exists; no behaviour with one implementation and no fake
- [ ] The clock and randomness enter as values, such as a `now:` option
- [ ] At a boundary: the port lives in the module that calls the service, the adapter in `lib/my_app/adapters/outbound/`, and the fake in `test/support/`
- [ ] At a boundary: config chooses the adapter, an option overrides it, and the caller's code never names it
- [ ] An adapter uses only its port and the base
- [ ] Every callback implementation marked `@impl true`
- [ ] Primary struct typed as `t()`
- [ ] No `@moduledoc`, and a `@doc` only where `comments.md` keeps a comment
- [ ] `mix format` and `mix compile --warnings-as-errors` clean
- [ ] Comprehensive tests covering behavior

## Example Complete Structure

```
lib/my_app/
├── adapters/outbound/
│   └── provider/http.ex          # MyApp.Adapters.Outbound.Provider.HTTP: implements the port over HTTP
├── use_cases/
│   ├── provisioning.ex           # MyApp.UseCases.Provisioning: the five steps
│   └── provisioning/
│       ├── request.ex            # embedded schema: the input, checked at the edge
│       ├── decision.ex           # pure: the rules of the use case
│       └── provider.ex           # the port: MyApp.UseCases.Provisioning.Provider
├── accounts.ex                   # a context: the public API of its subject
└── accounts/
    └── account.ex                # its schema
test/support/
└── provider_fake.ex              # MyApp.Adapters.Outbound.Provider.Fake
test/my_app/use_cases/
├── provisioning_test.exs         # through the public function, with the fake
└── provisioning/decision_test.exs  # the rules, with no database
```
