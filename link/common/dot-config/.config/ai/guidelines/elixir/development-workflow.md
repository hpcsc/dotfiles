# Elixir Development Workflow

## When Creating New Components

Follow this workflow when adding new functionality:

### 1. Identify the Business Concept
Choose a noun that represents the application concept. Think domain language, not technical implementation.

Examples:
- ✅ `Provisioning`, `Billing`, `EventStream`, `Mailer`
- ❌ `MailerManager`, `HandlerHelper`, `Utils`

### 2. Decide Whether It Is a Boundary
Most components are not. A context, a domain module, a schema or a validator is a plain module: write it, call it directly, and go on to *When Organizing Code*.

Steps 3 to 7 apply only when the component talks to something outside the app (a vendor, HTTP, email, a file store, the clock, randomness), or when more than one real implementation exists today. See `architecture-principles.md` principle 3.

### 3. Define the Behaviour in the Parent Module
The capability is the parent module; it holds the contract and (optionally) the public API that dispatches to the configured implementation.

```elixir
defmodule MyApp.Mailer do
  @callback deliver(Email.t()) :: {:ok, map()} | {:error, term()}

  def deliver(email), do: impl().deliver(email)

  defp impl, do: Application.get_env(:my_app, :mailer, MyApp.Mailer.SMTP)
end
```

### 4. Create Implementation Submodules
Separate implementations from the contract, one submodule per implementation, named for what it is or how it works.

```
lib/my_app/
├── mailer.ex          # Behaviour + public API
└── mailer/
    ├── smtp.ex        # Real implementation
    └── fake.ex        # Test double
```

### 5. Declare Compliance
`@behaviour` plus `@impl true` on every callback — the compiler verifies the contract.

```elixir
defmodule MyApp.Mailer.SMTP do
  @behaviour MyApp.Mailer

  @impl true
  def deliver(email), do: ...
end
```

### 6. Create Test Doubles in the Implementation Subpackage
Test doubles and real implementations co-located, both implementing the same behaviour.

```elixir
# In lib/my_app/mailer/fake.ex (or test/support/ if test-only)
defmodule MyApp.Mailer.Fake do
  @behaviour MyApp.Mailer

  @impl true
  def deliver(email) do
    send(self(), {:delivered, email})
    {:ok, %{id: "fake"}}
  end
end
```

For contract-verified mocks, define the Mox mock against the same behaviour:

```elixir
# In test/test_helper.exs
Mox.defmock(MyApp.Mailer.Mock, for: MyApp.Mailer)
```

### 7. Inject the Implementation
Pass the module as an option for per-call injection, or configure it per environment:

```elixir
# config/test.exs
config :my_app, :mailer, MyApp.Mailer.Mock
```

## When Organizing Code

### 1. Use Feature-Based Organization
Group related functionality by business domain (context), not by technical layer. `architecture-principles.md` principle 4 says which context a new function goes in, and which modules of a context other code can call.

```
lib/my_app/
├── provisioning/
│   ├── request.ex
│   ├── validator.ex
│   └── handler.ex
├── billing/
│   ├── invoice.ex
│   └── payment.ex
└── event_stream.ex
    event_stream/
```

### 2. Apply Natural Language Naming
Make code self-documenting through thoughtful naming.

### 3. Write Comprehensive Tests
Use the established testing patterns:
- Test observable behaviors through public functions
- Use `describe` blocks per operation, sentence-style test names
- `async: true` unless the test touches shared global state
- Co-locate test doubles with implementations
- Include both happy path and error scenarios

## Quality Gates

Run before considering any change done:

```bash
mix format                          # canonical formatting
mix compile --warnings-as-errors    # warnings are defects
mix test                            # full suite green
mix credo --strict                  # lint (when the project uses Credo)
mix dialyzer                        # type checks (when the project uses Dialyzer)
```

## Quick Checklist

When creating new components, verify:
- [ ] Module name is a domain noun (not `Manager`, `Helper`, `Utils`)
- [ ] Code outside a context calls only its top module; only the context that owns a schema writes it
- [ ] No new call goes to a context in a higher layer, and no two contexts call each other
- [ ] Controllers, LiveViews and Oban workers decode, call one context function and encode; they hold no business rule
- [ ] A new function is in the context that owns the records it writes, or, when it writes nothing, the records it reads
- [ ] A behaviour only at a boundary, or where more than one real implementation exists; no behaviour with one implementation and no fake
- [ ] At a boundary: the behaviour lives in the parent module, and the implementations in submodules with descriptive names
- [ ] Every callback implementation marked `@impl true`
- [ ] At a boundary: the implementation is selected via config or an injected argument, not hardcoded
- [ ] At a boundary: test doubles co-located with real implementations (or a Mox mock defined against the behaviour)
- [ ] Primary struct typed as `t()`
- [ ] No `@moduledoc`, and a `@doc` only where `comments.md` keeps a comment
- [ ] `mix format` and `mix compile --warnings-as-errors` clean
- [ ] Comprehensive tests covering behavior

## Example Complete Structure

```
lib/my_app/
├── provisioning.ex             # Context: public API for the domain
├── provisioning/
│   ├── request.ex              # Domain struct
│   ├── validator.ex            # Plain module: the domain rules, called directly
│   ├── provider.ex             # MyApp.Provisioning.Provider behaviour: the vendor's API
│   └── provider/
│       ├── http.ex             # Real implementation, over HTTP
│       └── fake.ex             # Fake for tests
test/my_app/
└── provisioning_test.exs       # Tests through the context's public API
```
