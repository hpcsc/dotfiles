# Go Testing Patterns

## Core Principle: Test Behavior Through Public API Only
<!-- concept: public-api-only -->
> Use when: Foundation — all consumers

**Never test implementation details. Test observable behavior through exported functions and methods.**

Tests should verify **what** the system does (observable behaviors), not **how** it does it (implementation details). This creates tests that are more resilient to refactoring and focuses on business value.

### Why This Matters
- Tests remain valid during refactoring
- Tests document intended behavior
- Tests catch genuine bugs, not implementation changes

---

## Independent Verification
<!-- concept: independent-verification -->
> Use when: Reviewing test quality, judging expected values

A test provides independent verification when its expected values come from **outside the implementation** — from business requirements, specifications, or domain knowledge — rather than restating what the code does.

The key question: **if the implementation breaks, will this test catch it?**

### Degrees of Independence

| Degree | Expected value source | Can it fail on a bug? | Value |
|---|---|---|---|
| Strong | Domain knowledge / spec | Yes, and failure is self-evidently wrong | High |
| Moderate | Externally verified lookup | Yes, but correctness requires checking an external source | Medium |
| Weak | Copied from production code | Yes, but correctness requires checking production intent | Low (change detector) |
| None (tautology) | Computed from production code | No | Zero |

### Strong Independence

The test encodes domain knowledge the implementation must satisfy. The test and the implementation arrive at the same answer from different directions.

```go
// The test knows $10.50 = 1050 cents — a mathematical fact independent of how ConvertToCents works.
func TestConvertUSDToCents(t *testing.T) {
    require.Equal(t, int64(1050), ConvertToCents(10.50, "USD"))
}
```

### Weak Independence (Change Detectors)

The expected value was copied from production code. The test detects changes but cannot tell you whether the new value is correct.

```go
// Where does 2 come from? From looking at the production code.
func TestDefaultDecimalPlaces(t *testing.T) {
    require.Equal(t, 2, DefaultDecimalPlaces("USD"))
}
```

A particularly bad variant duplicates the production formula:

```go
// BAD: Same formula as production — fails on change but provides no guidance on correctness.
func TestDiscount(t *testing.T) {
    price := 100.0
    discount := 0.2
    expected := price - (price * discount)
    require.Equal(t, expected, ApplyDiscount(price, discount))
}
```

### No Independence (Tautologies)

The expected value is derived from the code under test at runtime. The test **cannot fail**.

```go
// BAD: Both sides evaluate the same code path — passes no matter what ApplyDiscount does.
func TestDiscount(t *testing.T) {
    expected := ApplyDiscount(100.0, 0.2)
    require.Equal(t, expected, ApplyDiscount(100.0, 0.2))
}
```

Other tautology forms:
- Asserting a mock returns what you told it to return
- Using a shared helper that computes both expected and actual values from the same source

### Prefer Higher-Level Behavioral Tests Over Change Detectors

When you notice a change-detector test, check whether a behavioral test already covers it. If so, the change detector is redundant. If not, write the behavioral test first.

```go
// Change detector: weak independence
func TestDefaultDecimalPlaces(t *testing.T) {
    require.Equal(t, 2, DefaultDecimalPlaces("USD"))
}

// Behavioral: strong independence — failure is self-evidently wrong
func TestFormatUSDAmount(t *testing.T) {
    require.Equal(t, "$10.50", FormatAmount(10.5, "USD"))
}
```

If someone changes `DefaultDecimalPlaces("USD")` to `3`, both fail. But the formatting test fails with `"$10.500" != "$10.50"` — self-evidently wrong. The change detector only says `3 != 2`.

### Identifying the Degree

Three checks, applied in order:

1. **Can the test fail at all?** If the expected value is derived from the code under test at runtime, it's a tautology (**None**). Remove it or replace it with a hardcoded expected value.
2. **Is the expected value an arbitrary label, constant, enum name, dropdown option, field name, or error message wording?** If yes, it's **Weak** at best — regardless of whether it appears in acceptance criteria. Changing "No payment history" to "No payments" isn't self-evidently wrong — you'd need to check the spec. AC that defines configuration choices does not elevate the degree.
3. **If the test fails, is the failure self-evidently wrong without consulting any spec, AC, or task description?**
   - Yes → **Strong** (e.g., `$10.50 = 1050 cents` — arithmetic fact; at least 2 distinct values from 50 random picks of 5 options — probability argument)
   - No, but an external source can confirm correctness → **Moderate** (e.g., ISO country code lookup)
   - No, you'd just update the expected value to match the new code → **Weak** (change detector)

| Expected value | Self-evidently wrong if changed? | Rating |
|---|---|---|
| `1050` cents for `$10.50` | Yes — arithmetic | **Strong** |
| At least 2 distinct values from 50 random picks of 5 options | Yes — probability (1/5)^49 ≈ 0 | **Strong** |
| Dropdown has option text "No payment history" | No — could be "No payments" | **Weak** |
| A `<select>` element exists for each customer | No — just restates requirement | **Weak** |
| Error message contains "insufficient funds" | No — wording could improve | **Weak** |

### Additional Data Point vs. New Behavior

Change detectors aside, the commonest redundant test is a *new data point* dressed up as a *new test*: a new enum value, field, config entry, or allow-list token driven through a path an existing test already covers. A behaviorally-valid test still earns its place only if it has a **different reason to fail** than every existing test.

Ask: **would this case fail for a reason no current test already covers?**

- **Same reason to fail** — same branch, same outcome class, same failure mode; the input differs only within an equivalence class an existing test already exercises → **data point**. Fold it into that test (another assertion, or a row in its table). A second test buys only a second thing to keep in sync.
- **New reason to fail** — a different branch, a new equivalence class, a boundary, or a new observable outcome → **new behavior**. Give it its own test.

| New case | Reason to fail vs. existing tests | Verdict |
|---|---|---|
| A new fact field is offered as a prompt placeholder when selected | Same as other fields → offered (one offering mechanism) | Data point → fold |
| That field's resolved value renders into the output through the reviewer | New: the resolve→render→guardrail path no offering test exercises | New behavior → own test |
| The 4th currency added to a formatter already covering 3 | Same formatting branch | Data point → table row |
| A currency whose rounding rule differs (JPY, 0 decimals) | New: a distinct rounding branch | New behavior → own row/test |

Rule of thumb (equivalence partitioning): one representative per class, plus the boundaries. A new input inside an already-covered class is redundant; one that crosses into an untested class or sits on a boundary is a new behavior.

---

## Coupling-Based Assertion Levels
<!-- concept: coupling-levels -->
> Use when: Choosing what interface to assert through

Integration strength classifies how much a test knows about the system under test:

| Level | What the test knows | Assertion target | Behavioral? |
|---|---|---|---|
| **Contract** | Public interface only | HTTP response, return value, API output | Yes |
| **Model** | Shared domain types | Domain object state after operation | Yes |
| **Functional** | Business logic details | Duplicated formula in test | No — change detector |
| **Intrusive** | Internal implementation | Private fields, call counts | No — breaks on refactors |

### Design Rule

Design every test at **contract or model** level. Start at contract — can you assert on the output visible through the public interface? If not, move to model — can you assert on domain object state? If you reach functional level (re-implementing the production formula in the test), redesign or drop.

### Volatility as Test Investment Signal

| Volatility | Domain type | Test investment |
|---|---|---|
| **High** | Core domain — competitive advantage | More scenarios at contract level |
| **Low** | Supporting/generic — stable, solved | Fewer scenarios suffice |

High volatility + contract-level assertions = maximum value. Low volatility + many tests = maintenance drag.

---

## Three Essential Qualities of Effective Tests
<!-- concept: test-qualities -->
> Use when: Designing or reviewing tests

Every test should maximize these interconnected qualities:

### 1. Fidelity: Tests Should Catch Defects
**High-fidelity tests are sensitive to defects in the code under test.**

Achieve fidelity by:
- Covering all critical code paths (especially error paths)
- Including comprehensive assertions about expected outcomes
- Testing edge cases and boundary conditions
- Asserting on actual values, not just that functions ran

### 2. Resilience: Tests Shouldn't Break from Harmless Changes
**Resilient tests only fail when breaking changes are made to the code under test.**

Achieve resilience by:
- Testing public APIs rather than internals
- Preferring fakes and in-memory implementations over mocks
- Avoiding verification of unnecessary dependency interactions
- Testing behavior, not implementation

**Note:** Flaky tests have poor resilience. Tests should be deterministic.

### 3. Precision: Failed Tests Should Pinpoint Problems
**High-precision tests tell you exactly where the defect lies.**

Achieve precision by:
- Keeping tests small and focused (one behavior per test)
- Using descriptive test names that explain what's being tested
- For integration tests, validating state at every boundary
- Using strict, specific assertions

### Balancing the Three Qualities

These qualities often conflict:
- It's easy to write highly resilient but low-fidelity tests (empty tests pass but catch nothing)
- Balancing resilience with fidelity requires deliberate effort
- Over-mocking increases precision but decreases resilience

**Apply all three qualities as a framework when designing tests:**
- Will this test catch the defect? (Fidelity)
- Will this test break when I refactor internals? (Resilience)
- Will this failure tell me exactly what's wrong? (Precision)

---

## What to Test
<!-- concept: what-to-test -->
> Use when: Deciding whether something is worth testing

✅ **Observable behavior**: outputs, return values, state changes, side effects
✅ **Business rules**: domain logic, validation rules, error conditions
✅ **Integration points**: how components interact through public interfaces

❌ **Implementation details**: internal method calls, private fields
❌ **Trivial code**: simple getters/setters, field assignments
❌ **Framework behavior**: Go language features

---

## What is a Unit of Behavior?
<!-- concept: unit-of-behavior -->
> Use when: Deciding test boundaries, filtering worthless tests

A **unit of behavior** is an observable outcome that a caller depends on. The "caller" might be a product user, another service, another package, or another developer on your team.

The key question: **"If this behavior changed, would someone outside this code need to know?"**

### Three Tiers of Behavioral Contracts

Not every behavior traces back to a user story. Infrastructure code has behavioral contracts too — the behavior just serves developers instead of end users.

| Tier | Who cares | Example |
|------|-----------|---------|
| **Domain** | Product owner, end user | "Paused accounts cannot receive payments" |
| **Contract** | Other services, other packages | "Events are published to SNS in order" |
| **Structural** | Other developers on your team | "Returns ErrNotFound when key is missing" |

All three tiers are valid behaviors worth testing. The distinction between behavior and implementation isn't about who the caller is — it's about whether any caller depends on it.

### How to Tell Behavior from Implementation

Ask: **"Does any caller of this code depend on this specific detail?"**

| Assertion | Caller depends on it? | Verdict |
|-----------|-----------------------|---------|
| `Get` returns the value after `Set` | Yes — that's the contract | **Behavior** |
| Items are stored in a `map[string]entry` | No — could be a slice, tree, anything | **Implementation** |
| Concurrent `Get`/`Set` don't panic | Yes — callers run this concurrently | **Behavior** |
| A `sync.RWMutex` is used internally | No — callers care about thread-safety, not the mechanism | **Implementation** |

### What is NOT a Unit of Behavior:

- Object existence (`require.NotNil(t, p)`)
- Constructor success (`NewX()` returns non-nil)
- A test that only checks `require.NoError(t, err)` with no other assertion
- Internal mechanisms (which data structure, which sync primitive, which call order)

### What IS a Unit of Behavior:

An observable outcome that a caller depends on:
- **"rejects invalid input"** - domain: business validation
- **"saves data to database"** - domain: side effect
- **"returns sorted results"** - domain: output correctness
- **"publishes events in version order"** - contract: downstream consumers depend on ordering
- **"returns ErrNotFound when key is missing"** - structural: callers handle this case
- **"notifies subscribers on error"** - contract: external communication

> **See also:** `~/.config/ai/guidelines/testing/caller-patterns.md` — identifies caller patterns (UI for reads, Inbound for state changes, Outbound, Async Processing, Exported API) that determine what to assert on vs. ignore for a given component.

---

## Detecting Implementation Detail Tests
<!-- concept: implementation-detail-tests -->
> Use when: Evaluating whether any test asserts on implementation vs behavior

The anti-patterns and checklists later in this guide cover known patterns. This section provides a **general decision procedure** for evaluating any assertion — including novel cases that don't match a known pattern.

### The Definitive Test: Refactor Invariance

> If you can restructure internals without changing any requirements, and the test breaks, it was testing implementation.

A behavioral test is invariant across all correct implementations. An implementation-detail test is coupled to one specific correct implementation.

**Apply this mentally**: imagine a plausible refactor (extract a helper, change a data structure, swap a dependency, restructure internal flow). If the behavior is preserved but the test would break, the test is asserting on implementation.

### The Companion Test: Substitution (Is the Code Under Test Even Exercised?)

Refactor invariance catches a test that breaks when it *shouldn't*. The mirror failure is a test that *passes* when it shouldn't — one whose assertions never exercise the code under test at all. Refactor invariance cannot catch this: a vacuous test is trivially refactor-invariant.

> Mentally replace the function under test with a trivial stub — one that returns a hardcoded constant, returns its input unchanged, or forwards a collaborator's value verbatim. If every assertion still passes, the test is not testing that function.

Two shapes fail this test:

- **Constant pin** — the expected value is a literal copied from the production source, and the code performs no transformation to produce it. `require.Equal(t, 1, schemaVersion)` where the code hardcodes `schemaVersion = 1`: any stub returning `1` passes. (This is the *Weak Independence* change detector, seen from the code's side.)
- **Passthrough** — the function returns a collaborator's output verbatim and the assertion pins that output, so the assertion really tests the collaborator, not the function.

```go
// Encode returns event.EventName() verbatim after a registry lookup.
// BAD — asserts on EventName(), not on Encode. The same assertion, rewritten
// WITHOUT the code under test, is identical:
//   require.Equal(t, "ReviewCompleted", event.ReviewCompleted{}.EventName())
// Encode's own logic (the registry lookup) is never exercised.
typeName, _, _, _ := event.Encode(event.ReviewCompleted{})
require.Equal(t, "ReviewCompleted", typeName)
```

**The tell:** if you can rewrite the assertion to produce the same expected value *without calling the code under test* — by calling the collaborator directly or just writing the constant — the code under test is not on trial.

**What legitimately survives substitution** (and is therefore NOT vacuous):
- A real transform — stub it and the assertion fails, because the code computes the value (`ConvertToCents(10.50, "USD") == 1050`).
- A **golden / contract test** over frozen external input — `Decode(frozenBytes)` stubbed to a constant no longer reproduces the expected struct, so it fails. The frozen input the code must interpret is what makes it real.

A test that survives substitution is exercising the code; a test that survives substitution *and* a behavior-preserving refactor is exercising it at the right altitude.

### Decision Procedure

For any assertion under review, apply these three questions in order:

**1. Does any caller depend on this specific detail?**

This is the primary filter. "Caller" means anyone outside the code under test: an end user, another service, another package, another developer on your team (see Three Tiers of Behavioral Contracts above).

| Assertion | Caller depends on it? | Verdict |
|---|---|---|
| `Withdraw` returns `ErrInsufficientFunds` | Yes — callers handle this error | **Behavior** |
| Withdrawal calls an internal `validateBalance` method | No — callers care about the rejection, not the mechanism | **Implementation** |
| `PublishEvents` sends events to the stream | Yes — downstream consumers read from it | **Behavior** |
| Events are batched internally before publishing | No — consumers care about receipt, not batching strategy | **Implementation** |

If no caller depends on it, it's an implementation detail. Stop here.

**2. Does the assertion verify an outcome or a mechanism?**

Outcomes are what changed after the action. Mechanisms are how the change was produced.

| Mechanism (implementation) | Outcome (behavior) |
|---|---|
| `require.True(t, mockValidator.called)` | `require.EqualError(t, err, "amount must be positive")` |
| `require.Equal(t, 1, spy.callCount)` | `require.Equal(t, "cust-123", recorder.lastRecipient)` |
| Asserting which internal function was invoked | Asserting on the return value, error, or side effect |

**Exception**: A side effect *is* an outcome when the side effect is the point. "Submitting an order publishes an OrderPlaced event" — the event publication is the observable outcome at the system boundary. The test is behavioral because a downstream caller depends on it.

**3. Would this test survive a behavior-preserving refactor?**

Mentally apply one of these refactors:
- Extract or inline an internal helper
- Change the internal data structure
- Swap one implementation of a dependency for another
- Reorder internal steps that have no externally observable ordering

If the test would break, it's coupled to implementation.

### Applying to Common Gray Areas

**Asserting on side effects at system boundaries:**
```go
// Behavioral — the requirement is that the email gets sent with correct data.
require.Equal(t, "cust-123", recorder.lastRecipient)
require.Equal(t, "Payment received", recorder.lastMessage)
```
The email sender is a system boundary. The caller (the customer) depends on receiving the email. This is an outcome, not a mechanism.

**Asserting on internal call ordering:**
```go
// Implementation — no caller depends on validation happening before persistence.
require.Equal(t, []string{"validate", "persist"}, spy.callOrder)
```
Unless the ordering is a contract (e.g., "events must be published in version order"), internal call ordering is a mechanism.

**Asserting on intermediate state:**
```go
// Implementation — no caller observes the internal cache state.
require.Equal(t, 1, cache.Len())

// Behavioral — the second call is faster (observable performance contract).
// But better: test the actual behavior (cache hit returns same result).
result1, _ := service.GetUser("123")
result2, _ := service.GetUser("123")
require.Equal(t, result1, result2)
```

**Asserting on a seam between two collaborating components:**

A tempting pattern is to test that component `A` passes a specific value to component `B` via a fake of `B`. If no external caller observes the `A → B` handoff directly — only the downstream output of `B` — then this test is asserting on a **private wiring detail**, even when the fake is owned by your code.

```go
// BAD — asserts on the internal seam. The caller of Compose never observes
// CustomerContext; they observe ComposeResult. If the next test down
// ("given an RTL customer, rendered HTML has dir=rtl") exists, this test
// only catches a broken wire one layer sooner — at the cost of fragility.
func TestEditor_Compose_PassesIsRTLToPrompt(t *testing.T) {
    p := prompts.NewFakePrompt(...)
    editor.Compose(ctx, arabicCustomer)
    require.True(t, p.ReceivedContext().IsRTL)
}

// GOOD — assert on what the caller actually observes.
func TestEditor_Compose_RendersRTL(t *testing.T) {
    result, _ := editor.Compose(ctx, arabicCustomer)
    require.Contains(t, result.HTML, `dir="rtl"`)
}
```

**The seam test is an implementation detail when all three are true:**
1. No caller of the code under test observes the seam directly.
2. The upstream side of the seam (here: `IsRTL` derivation) is tested against the boundary it actually serves (here: prompt rendering).
3. The downstream side of the seam (here: how `IsRTL` affects the output) is tested end-to-end.

If conditions 2 and 3 are already covered, the seam test adds cost (scaffolding, refactor fragility) without adding fidelity. Delete it and rely on the end-to-end test — a regression of the wire still fails that test, one stack frame further out.

**Write the seam test only when** the upstream and downstream cannot be covered together — e.g., the downstream is in another repo, behind a network call, or expensive to exercise. Then the seam is the closest available contract.

---

## HTTP Handlers: The Component Is the Endpoint
<!-- concept: http-handler-scope -->
> Use when: Testing HTTP endpoints (HTML, JSON, streaming)

An HTTP handler — whether it returns JSON, HTML, or streamed chunks — may be composed of multiple internal pieces (controllers, templates, view models, serializers, middleware). **These are implementation details. The unit of behavior is the HTTP response.**

The public API is: HTTP request in → HTTP response out. Test through `httptest.NewRecorder` and the handler function, asserting on what the caller (browser, API client, frontend) observes.

### What Is Observable Behavior

| Observable (test this) | Why |
|---|---|
| Status codes (200, 422, 500) | API contract — callers branch on this |
| Error messages shown to the user | User-visible feedback |
| Response body data values (IDs, amounts, names) | Correctness of business logic |
| Content-Type, Location, and other semantic headers | API contract — callers depend on these |
| Ordering of streamed chunks | Contract — frontend relies on skeleton-before-content |
| Presence of key content in rendered output | "Does the user see the error / the subject / the amount?" |

### What Is Implementation Detail

| Implementation (don't test this) | Why |
|---|---|
| Specific HTML tags or elements (`<iframe>`, `<details>`, `<div>`) | Template refactoring shouldn't break tests |
| CSS classes, inline styles, data-attributes | Presentation, not behavior |
| Number of DOM nodes, nesting depth | Structural, not behavioral |
| Whether a value is in a `<span>` vs `<p>` vs `<h4>` | Irrelevant to the user |
| Internal types (view models, template data structs) | Private to the handler package |
| Which template engine or serializer is used | Swappable without changing behavior |

### The Litmus Test

> "If I change **how** the response is built (swap template engine, restructure HTML, rename a view model field) but the user sees the **same content** — should any test break?"
>
> If yes, the test is asserting on implementation.

### Example: HTML Handler

```go
// BAD: Testing HTML structure
doc := parseHTML(w.Body)
require.Equal(t, 1, doc.Find("iframe").Length())
require.Equal(t, "day-card", doc.Find("div").First().AttrOr("class", ""))

// GOOD: Testing user-visible content
require.Equal(t, http.StatusOK, w.Result().StatusCode)
require.Contains(t, dayCard.HTML, "Day 42")
require.Contains(t, dayCard.HTML, "Test Subject")
require.Contains(t, dayCard.HTML, "provider unavailable")
```

### Example: API Handler

```go
// BAD: Testing JSON field ordering or internal serialization
require.JSONEq(t, `{"status":"ok","data":{"id":"123"}}`, w.Body.String())

// GOOD: Testing response contract and data values
require.Equal(t, http.StatusOK, w.Result().StatusCode)
require.Equal(t, "application/json", w.Result().Header.Get("Content-Type"))

var resp ResponseBody
require.NoError(t, json.Unmarshal(w.Body.Bytes(), &resp))
require.Equal(t, "123", resp.Data.ID)
require.Equal(t, "ok", resp.Status)
```

### When HTML Structure IS Behavior

Sometimes structure matters because a downstream caller depends on it (e.g., HTMX swap targets, streaming chunk `target` fields, accessibility landmarks). In those cases the structure is a **contract**, not an implementation detail, and is worth testing:

```go
// Target IDs are a contract — HTMX swaps depend on them
require.ElementsMatch(t, []string{"day-0-30", "day-0-31"}, targets)

// Streaming order is a contract — frontend renders progressively
require.Equal(t, "skeleton", chunks[0].Type)
require.Equal(t, "summary", chunks[len(chunks)-1].Type)
```

---

## Test Structure
<!-- concept: test-structure -->
> Use when: Writing new tests (templates, build tags)

```go
// Build tags for test categories
//go:build unit

package inmemory_test

// Subtest organization
func TestProvisioning(t *testing.T) {
    t.Run("scenario description", func(t *testing.T) {
        // Arrange - set up test data
        // Act - execute the behavior
        // Assert - verify observable outcomes
    })
}
```

### Template

```go
func TestFeatureName(t *testing.T) {
    t.Run("describes specific scenario", func(t *testing.T) {
        // Arrange - set up test data
        subject := NewSubject()

        // Act - execute the behavior
        result, err := subject.Method(input)

        // Assert - verify observable outcomes
        require.NoError(t, err)
        require.Equal(t, expected, result)
    })

    t.Run("describes error scenario", func(t *testing.T) {
        // Test error paths with same structure
    })
}
```

---

## Test Double Patterns
<!-- concept: test-doubles -->
> Use when: Writing or reviewing fakes, broken, recording, memory

**Use concrete implementations (memory, broken, recording) instead of mocks whenever possible.**

### Why Prefer These Over Mocks

1. **More realistic**: Behave like real implementations, testing actual code paths
2. **Less setup code**: No need to configure mock expectations
3. **Better resilience**: Tests survive internal refactoring without changes
4. **Easier debugging**: Behavior is transparent, not hidden behind mock expectations

### When to Use Each Type

| Priority | Type | File | Use When |
|----------|------|------|----------|
| 1st | Real implementation | - | Always prefer when feasible |
| 2nd | Memory | `memory.go` | Testing happy paths, verifying storage/retrieval |
| 3rd | Broken | `broken.go` | Testing error handling, resilience patterns |
| 4th | Recording | `fake.go` | Need to verify specific call details |
| Last | Mock | - | Last resort — verifying call sequences only |

When in doubt: prefer concrete implementations over mocks. They provide better test fidelity with less code.

### Pattern 1: Memory (Happy Path)

In-memory implementation for testing successful operations:

```go
// Fresh empty state
memoryStream := stream.NewMemoryStream()

// Or pre-populated state
memoryStore := store.NewMemory(map[string]uint64{
    "projection-1": 100,
})

s := store.New(memoryStream)
err := s.Save(streamID, aggregate, 0)
require.NoError(t, err)

// Verify actual behavior
events, _ := memoryStream.EventsForStream(ctx, streamID)
require.Len(t, events, 1)
```

### Pattern 2: Broken (Error Path)

Always-fails implementation with fluent API for configuring errors:

```go
// Configure specific errors
brokenStream := stream.NewBroken().
    WithSaveError(errors.New("save failed")).
    WithEventsForStreamError(errors.New("read failed"))

brokenStore := store.NewBroken().
    WithGetError(errors.New("get failed")).
    WithSetError(errors.New("set failed"))
```

Benefits:
- **Readable**: Intent is clear from method names
- **Flexible**: Configure only what you need
- **Type-safe**: Compile-time checking

### Pattern 3: Recording (Call Verification)

Use when you need to verify specific call details that aren't observable through the public API:

```go
type recordingEmailSender struct {
	calls []emailCall
}

type emailCall struct {
	recipient string
	message   string
}

func (r *recordingEmailSender) Send(to, msg string) error {
	r.calls = append(r.calls, emailCall{recipient: to, message: msg})
	return nil
}

func (r *recordingEmailSender) LastCall() emailCall {
	if len(r.calls) == 0 {
		return emailCall{}
	}
	return r.calls[len(r.calls)-1]
}
```

**Note**: Prefer memory/broken patterns first. Only use recording when you truly need to verify call details.

### Collocation

All test doubles live **alongside** the real implementation:

```
internal/domain/event/stream/
├── esdb.go        // Real implementation
├── memory.go      // In-memory for happy path
├── broken.go      // Always-fails for errors
└── fake.go       // Recording for call verification
```

Each implementation satisfies the same interface:

```go
var _ event.Stream = (*esdb)(nil)
var _ event.Stream = (*memory)(nil)
var _ event.Stream = (*broken)(nil)
```

---

## Shared Contract Tests Across Implementations
<!-- concept: contract-tests -->
> Use when: An interface has multiple real implementations

**When an interface has multiple real implementations (e.g. in-memory and SQL), extract one behavioral test suite that takes a constructor and run it against each implementation.**

An interface is a promise. Any type that satisfies it must behave the same way from the caller's perspective. The only way to enforce that promise is to run the same behavioral suite against every implementation — not a duplicated copy per type.

This is the practical mechanism that operationalises [refactor invariance](#the-definitive-test-refactor-invariance): a correct implementation passes the contract suite; an incorrect one fails. The suite becomes a machine-checkable specification of the interface.

### Shape

```go
// testRepositoryContract exercises the Repository interface contract.
// Any implementation (in-memory, SQL, etc.) is expected to pass it.
func testRepositoryContract(t *testing.T, newRepo func() collection.Repository) {
    t.Helper()

    t.Run("create then list returns the created collection", func(t *testing.T) {
        repo := newRepo()

        created, err := repo.Create("vim", "editor shortcuts")
        require.NoError(t, err)

        collections, err := repo.List()
        require.NoError(t, err)
        require.Len(t, collections, 1)
        require.Equal(t, created.ID, collections[0].ID)
    })

    // ... more scenarios
}

func TestMemoryRepository(t *testing.T) {
    testRepositoryContract(t, func() collection.Repository {
        return collection.NewMemory()
    })
}

func TestSQLRepository(t *testing.T) {
    testRepositoryContract(t, func() collection.Repository {
        return newSQLRepoForTest(t)
    })
}
```

### Why a Constructor, Not a Shared Instance

Each subtest calls `newRepo()` at the top. Fresh state, every time.

- **Independence:** no subtest can depend on state left behind by another. `t.Run` ordering isn't guaranteed under `-run` filters or parallelism.
- **Parallel-friendly:** nothing blocks adding `t.Parallel()` later.
- **SQL-friendly:** the constructor can spin up a clean schema or a transaction per test without changing a single subtest.

A shared instance would force every scenario to clean up after itself — exactly the kind of bookkeeping that breeds order-dependent flakes.

### What the Contract Test Catches

Divergence between implementations that a single-implementation suite cannot see:

- Case-sensitive SQL collation violating case-insensitive uniqueness that the in-memory version enforces in Go.
- Naive "delete then insert" rename in one implementation that leaks a missing row on collision.
- Timezone or timestamp precision mismatches between storage backends.

If `TestSQLRepository` fails where `TestMemoryRepository` passes, the contract suite caught a genuine divergence — not an implementation quirk.

### Design Rules

- **Assertions use the public interface only.** No reaching into the in-memory map, no checking mutex state, no asserting on SQL rows. If an assertion can't go through the interface, it isn't part of the contract.
- **Error identity, not error strings.** Use `errors.Is` against sentinel errors so implementations can wrap with context (`fmt.Errorf("inserting row: %w", ErrDuplicateName)`) without breaking the check.
- **Scenarios describe behavior, not methods.** `"after deleting, the name is free for Create again"` — not `"TestDelete_Success"`. Cross-operation scenarios are exactly the bugs single-method tests miss.

---

## Negative-Path Invariants
<!-- concept: negative-paths -->
> Use when: Testing error paths — ensuring rejected operations leave state unchanged

**When asserting that an operation is rejected, also assert that state is unchanged — but only through the interface's existing public API. "Rejected and inert" is one behavior, not two.**

A common mistake is to check only the error on a failed operation:

```go
// WEAK: passes even if the failed rename corrupted both records.
err = repo.Rename(b.ID, "alpha")
require.ErrorIs(t, err, collection.ErrDuplicateName)
```

A naive implementation (e.g. delete-then-insert rename, or SQL without a transaction) can return the right error *and* leave the store in an inconsistent state. The error-identity check alone doesn't catch it.

### The Constraint: Observe Through the Existing Public API

This pattern is only legitimate when the interface already exposes a way to observe the state — typically a read method that real callers use (`List`, `Get`, `Find`). If your interface has such a method, use it:

```go
t.Run("renaming to an existing name returns ErrDuplicateName and leaves both unchanged", func(t *testing.T) {
    repo := newRepo()

    a, err := repo.Create("alpha", "a")
    require.NoError(t, err)
    b, err := repo.Create("beta", "b")
    require.NoError(t, err)

    err = repo.Rename(b.ID, "alpha")
    require.ErrorIs(t, err, collection.ErrDuplicateName)

    collections, err := repo.List()
    require.NoError(t, err)
    require.Len(t, collections, 2)

    byID := map[string]collection.Instance{}
    for _, c := range collections {
        byID[c.ID] = c
    }
    require.Equal(t, "alpha", byID[a.ID].Name)
    require.Equal(t, "beta", byID[b.ID].Name)
})
```

### If There's No Public Read Method

**Never add a getter, export a field, or reach into internals just to verify "state unchanged."** That's [test-induced design damage](#principle-never-expose-internals-just-for-testing) and turns an implementation detail into part of the public contract.

Instead, observe the invariant indirectly through the next legitimate operation whose correctness depends on that state:

```go
// The interface has no List/Get. Probe via the next operation.
t.Run("failed withdrawal leaves balance available for a later successful withdrawal", func(t *testing.T) {
    account := newAccountWithBalance(t, 100)

    err := account.Withdraw(150)
    require.ErrorIs(t, err, ErrInsufficientFunds)

    // If the failed withdrawal had mutated balance, this would fail.
    require.NoError(t, account.Withdraw(100))
    require.ErrorIs(t, account.Withdraw(1), ErrInsufficientFunds)
})
```

The indirect probe works because a subsequent operation whose outcome depends on the pre-rejection state is itself public behavior — and it's exactly what a real caller would do next.

### When Neither Is Possible

If the invariant can be neither read nor probed through any public operation, that's a signal the invariant isn't actually part of the observable contract — skip it. No test is better than a test that mandates exposing internals.

### When to Apply

Any time the system under test accepts an operation that might be rejected *and* the invariant is observable through existing public behavior:

- Rejected writes leave prior state intact (validation failures, uniqueness collisions, optimistic-concurrency losses).
- Rejected deletes leave the target present (observable via a later read or a later operation that targets it).
- Rejected renames leave both the target and any collision victim unchanged.
- Partial failures in multi-step operations leave the store in a pre-operation state.

### Why This Counts as One Behavior, Not Two

The contract is "rejection is inert." Splitting it into two tests ("returns the error" and "leaves state unchanged") creates two ways for a single bug to be reported and two tests that must be kept in sync. One scenario covering both halves of the invariant is clearer and stricter.

---

## Principle: Never Expose Internals Just for Testing
<!-- concept: no-test-only-exposure -->
> Use when: When tempted to export private state for tests

**Don't make private fields or methods public just to achieve test coverage. Test as a regular client would use the API.**

### The Problem: Test-Induced Design Damage

> "Always write unit tests as if they were a regular client of the SUT, don't expose state getters solely for satisfying a test."
> — [Enterprise Craftsmanship](https://enterprisecraftsmanship.com/posts/exposing-private-state-to-enable-unit-testing/)

When you expose internal implementation details solely for testing, you:
- Break encapsulation
- Create brittle tests that break during refactoring
- Encourage testing HOW instead of WHAT
- Make future changes harder because internals become part of the public contract

### Decision Tree: When You Can't Test Through Public API

When logic seems untestable through the public interface:

#### 1. Can it be tested through the public interface via observable behavior?
- **YES** → Write tests through the public interface only
- **NO** → Continue to step 2

#### 2. Is the logic significant and independent enough to warrant its own component?
- **YES** → Refactor it into a separate component with its own public API and tests
- **NO** → Continue to step 3

#### 3. Is the logic complex enough that lack of direct testing creates unacceptable risk?
- **YES** → This is a design smell. The component is doing too much. Consider:
  - Extracting the complex logic into a pure function
  - Using functional approaches (operations returning values vs modifying hidden state)
  - Breaking coupling between collaborators
- **NO** → Skip the tests. Trust that the public interface tests provide sufficient coverage.

### Example: Private State

```go
// customer.go
package customer

type Customer struct {
    name   string
    status Status  // Internal state used to calculate discounts
}

func (c *Customer) Promote()            { c.status = Premium }
func (c *Customer) GetDiscount() float64 {
    if c.status == Premium { return 0.15 }
    return 0.0
}
```

❌ **WRONG**: Expose private state or add getter just for tests:
```go
require.Equal(t, Premium, customer.Status)       // Made field public
require.Equal(t, Premium, customer.GetStatus())   // Added getter for tests
```

✅ **CORRECT**: Test observable behavior:
```go
func TestCustomer_Promote(t *testing.T) {
    t.Run("regular customer gets no discount", func(t *testing.T) {
        customer := NewCustomer("Alice")
        require.Equal(t, 0.0, customer.GetDiscount())
    })

    t.Run("promoted customer gets premium discount", func(t *testing.T) {
        customer := NewCustomer("Alice")
        customer.Promote()
        require.Equal(t, 0.15, customer.GetDiscount())
    })
}
```

### Example: Complex Internal Logic

When private logic is too complex to test only through the public interface, extract it as a pure function:

```go
// Instead of making Order.recalculateTotal() public:
func CalculateTotal(items []Item) float64 {
    total := 0.0
    for _, item := range items {
        total += item.Price * (1 - item.Discount)
    }
    return total
}

// Test the pure function directly
func TestCalculateTotal(t *testing.T) {
    t.Run("calculates total with discounts", func(t *testing.T) {
        items := []Item{
            {Price: 100, Discount: 0.1},  // 90
            {Price: 50, Discount: 0.2},   // 40
        }
        require.Equal(t, 130.0, CalculateTotal(items))
    })
}

// And test Order through its public interface
func TestOrder_AddItem(t *testing.T) {
    order := &Order{}
    order.AddItem(Item{Price: 100, Discount: 0.1})
    order.AddItem(Item{Price: 50, Discount: 0.2})
    require.Equal(t, 130.0, order.GetTotal())
}
```

### Red Flags / Green Flags

**You're making a mistake if:**
- Adding a getter/exporting a field just so tests can inspect it
- Using reflection to access unexported fields
- Moving test files into the same package just for private access
- Adding `// exported for testing` comments

**You're doing it right if:**
- All tests call only exported functions/methods
- Tests verify behavior through inputs and observable outputs
- Complex internal logic is extracted to testable pure functions
- You can refactor internals without changing tests

### When to Legitimize Private State

Only make internal state public when:
1. **It becomes a genuine requirement**: External clients actually need to query this information
2. **It's part of the domain model**: The state represents a first-class domain concept
3. **It has independent meaning**: The state has value beyond just internal calculations

If you're only exposing it for tests, that's the wrong reason.

---

## Time: A Test Never Waits on the Real Clock
<!-- concept: no-real-clock -->
> Use when: Code waits, times out, schedules work or reads the time, or a test calls `time.Sleep`, `require.Eventually` or `require.Never`

**A test never waits on the real clock.** In Go, the first choice is `testing/synctest`. The test runs in a bubble with a fake clock, and the code uses the `time` package with no clock of its own. When synctest cannot cover the code, the code takes a clock from its constructor, and the test moves a fake clock.

A test that waits on the real clock is slow on every run, and it is not deterministic. `mutants` runs the tests of a package once for each mutant, so one wait of 15 seconds adds hours to an audit.

### Signs of a Wait on the Real Clock

- `time.Sleep` in a test that does not run in a synctest bubble.
- `require.Eventually` with a `waitFor` longer than about 1 second.
- `require.Never`. It waits for its full `waitFor` every time it passes.
- An interval or a timeout of the production code that a test makes short only for the test.

### First Choice: `testing/synctest`

`synctest.Test` (in the standard library since Go 1.25) runs a function in a bubble. In the bubble, `time.Now`, `time.Sleep`, `time.After`, timers and tickers use a fake clock. The fake clock moves forward when every goroutine in the bubble is durably blocked, so a wait of 15 seconds takes no real time. `synctest.Wait` returns when every other goroutine in the bubble is durably blocked. At that point the work that the clock started is complete.

The code needs no clock:

```go
func NewPoller(source Source, store Store, interval time.Duration) *Poller
```

```go
func TestPoller(t *testing.T) {
	t.Run("poll", func(t *testing.T) {
		t.Run("a second pass finds a change made after the first pass", func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				remote, saved := source.NewMemory(), store.NewMemory()
				go poll.NewPoller(remote, saved, 15*time.Second).Run(t.Context())
				synctest.Wait()

				remote.Push(change)
				time.Sleep(15 * time.Second)
				synctest.Wait()

				require.Equal(t, []poll.Change{change}, saved.Changes())
			})
		})

		t.Run("no pass runs before the interval ends", func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				remote, saved := source.NewMemory(), store.NewMemory()
				go poll.NewPoller(remote, saved, 15*time.Second).Run(t.Context())
				synctest.Wait()

				remote.Push(change)
				time.Sleep(14 * time.Second)
				synctest.Wait()

				require.Empty(t, saved.Changes())
			})
		})
	})
}
```

The second test replaces a `require.Never`. It takes milliseconds, and it fails when the poller runs a pass early.

- Call `synctest.Wait` after each `time.Sleep` of the test. When the test and the code wake at the same fake time, either one can run first. In Go 1.27 and later, `synctest.Sleep` does both steps.
- Call `synctest.Test` in each leaf subtest. In the bubble, `t.Run`, `t.Parallel` and `t.Deadline` must not be called.
- Start the goroutines of the code in the bubble, and stop them with `t.Context()`. `synctest.Test` returns only after every goroutine of the bubble ends.

### When synctest Cannot Cover the Code

A goroutine is durably blocked only when it waits on a channel of the bubble, in `time.Sleep`, in `sync.Cond.Wait` or in `sync.WaitGroup.Wait`. A goroutine that waits on a mutex, on network I/O or on a system call is not durably blocked, so the fake clock does not move while it waits. An `http.Client` keeps a goroutine that reads each open connection. So a bubble that calls an HTTP server, even an `httptest.Server` outside the bubble, stops until `go test` ends it at its timeout.

For code that waits on real network I/O, a process or a file, the code takes a clock from its constructor. `main` gives it the real clock, and a test gives it a fake clock. The clock is a dependency at the boundary, the same as a store, so a clock in the constructor is not an exposure for tests only.

Declare the port in the package that waits, with only the methods that the package calls:

```go
type Clock interface {
	Now() time.Time
	After(d time.Duration) <-chan time.Time
}

func NewPoller(clock Clock, source Source, store Store, interval time.Duration) *Poller
```

The real adapter and the fake live in one package, as the other test doubles do (see "Collocation"):

```go
// clock/clock.go
type Real struct{}

func (Real) Now() time.Time                         { return time.Now() }
func (Real) After(d time.Duration) <-chan time.Time { return time.After(d) }
```

```go
// clock/fake.go
type Fake struct {
	mu    sync.Mutex
	now   time.Time
	waits []wait
}

type wait struct {
	until time.Time
	ch    chan time.Time
}

func NewFake(now time.Time) *Fake { return &Fake{now: now} }

func (f *Fake) Now() time.Time {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.now
}

func (f *Fake) After(d time.Duration) <-chan time.Time {
	f.mu.Lock()
	defer f.mu.Unlock()
	ch := make(chan time.Time, 1)
	f.waits = append(f.waits, wait{until: f.now.Add(d), ch: ch})
	return ch
}

func (f *Fake) Waits() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.waits)
}

func (f *Fake) Advance(d time.Duration) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.now = f.now.Add(d)
	var open []wait
	for _, w := range f.waits {
		if w.until.After(f.now) {
			open = append(open, w)
			continue
		}
		w.ch <- f.now
	}
	f.waits = open
}
```

The test moves the fake clock. Then it waits until the code waits on the clock again, because at that point the work that the clock started is complete. A `require.Eventually` of 1 second is enough, because it ends as soon as the code calls `After`. To check that nothing happened, move the clock by less than the interval and assert in the same way.

```go
func TestPoller(t *testing.T) {
	t.Run("poll", func(t *testing.T) {
		t.Run("a second pass finds a change made after the first pass", func(t *testing.T) {
			fake := clock.NewFake(time.Date(2024, 1, 1, 0, 0, 0, 0, time.UTC))
			remote, saved := source.NewMemory(), store.NewMemory()
			go poll.NewPoller(fake, remote, saved, 15*time.Second).Run(t.Context())
			waitUntilWaiting(t, fake)

			remote.Push(change)
			fake.Advance(15 * time.Second)
			waitUntilWaiting(t, fake)

			require.Equal(t, []poll.Change{change}, saved.Changes())
		})
	})
}

func waitUntilWaiting(t *testing.T, fake *clock.Fake) {
	t.Helper()
	require.Eventually(t, func() bool { return fake.Waits() == 1 }, time.Second, time.Millisecond)
}
```

### The One Exception

A test of `clock.Real` itself uses the real clock. Keep its waits in milliseconds.

---

## Test Clarity: Include Only Relevant Details
<!-- concept: test-clarity -->
> Use when: Balancing helper abstraction vs inline detail

**Balance test clarity: include details necessary to understand what's being tested while hiding implementation noise that obscures the test's purpose.**

Tests should be self-documenting. A reader should understand what's being tested without jumping to helper functions or hunting through setup code.

### The Problem: Two Extremes

#### Extreme 1: Too Much Noise

```go
func TestAccount_GetBalance(t *testing.T) {
    settings := &BankSettings{
        FDICInsured: true, Regulated: true,
        Country: "US", Timezone: "America/New_York", Currency: "USD",
    }
    account := &Account{
        Settings: settings, ID: "acc-123", Balance: 1000,
        Address: "123 Main St", Name: "John Doe", Email: "john@example.com",
        Phone: "+1-555-0100", CreatedAt: time.Now(), Status: "active",
    }

    balance := account.GetBalance()
    require.Equal(t, 1000, balance)
}
```

**Problem**: Too much noise — the reader must mentally filter out irrelevant fields.

#### Extreme 2: Too Much Abstraction

```go
func TestAccount_GetBalance(t *testing.T) {
    account := createAccount()       // Where does 1000 come from?
    balance := account.GetBalance()
    require.Equal(t, 1000, balance)
}
```

**Problem**: Critical details hidden in the helper. Not obvious where `Balance` comes from.

### The Solution: Balanced Visibility

```go
func TestAccount_GetBalance(t *testing.T) {
    account := createAccountWithBalance(1000)

    balance := account.GetBalance()

    require.Equal(t, 1000, balance)
}
```

**When to expose** a detail in the test:
- It directly affects the assertion
- It explains why the expected outcome occurs
- It shows a relationship between input and output
- Hiding it would require jumping to another function to understand the test

**When to hide** a detail in a helper:
- It's required for object construction but irrelevant to the test
- It's the same boilerplate across many tests
- Exposing it adds noise that obscures the test's purpose

### Composable Helpers

```go
// Helper accepts parameters for values that matter
func createAccountWithBalance(balance int) *Account {
    return &Account{
        ID:        deterministicID("test-account"),
        Balance:   balance,
        Status:    "active",
        Validated: true,
        CreatedAt: time.Now(),
    }
}

// Separate helper for different scenarios
func createUnvalidatedAccount() *Account {
    return &Account{
        ID:        deterministicID("test-account"),
        Balance:   0,
        Status:    "active",
        Validated: false,
        CreatedAt: time.Now(),
    }
}
```

### Builder Pattern for Complex Objects

For objects with many fields, use the builder pattern to expose only relevant parameters.

```go
type AccountBuilder struct {
    account *Account
}

func NewAccountBuilder() *AccountBuilder {
    return &AccountBuilder{
        account: &Account{
            ID: deterministicID("test-account"),
            Balance: 0, Status: "active", Validated: true,
            CreatedAt: time.Now(), AccountType: "checking",
        },
    }
}

func (b *AccountBuilder) WithBalance(balance int) *AccountBuilder {
    b.account.Balance = balance
    return b
}

func (b *AccountBuilder) Unvalidated() *AccountBuilder {
    b.account.Validated = false
    return b
}

func (b *AccountBuilder) Build() *Account {
    return b.account
}
```

Usage:
```go
func TestAccount_Withdraw(t *testing.T) {
    t.Run("fails with insufficient funds", func(t *testing.T) {
        balance := 100
        account := NewAccountBuilder().WithBalance(balance).Build()

        err := account.Withdraw(balance + 50)

        require.EqualError(t, err, "insufficient funds")
    })
}
```

---

## Assertion Strictness: Match to What You're Testing
<!-- concept: assertions -->
> Use when: Choosing strict vs loose assertions

**Not all assertions should be strict. Match assertion strictness to the stability and importance of what you're verifying.**

### Use Strict Assertions For:

```go
// Business logic and data values
require.Equal(t, 1000, account.Balance)
require.Equal(t, "COMPLETED", payment.Status)

// Error codes and types
require.ErrorIs(t, err, vo.ErrInsufficientFunds)

// API contracts
require.Equal(t, 400, response.StatusCode)
require.Equal(t, "INVALID_AMOUNT", response.ErrorCode)
```

### Use Loose Assertions For:

```go
// User-facing display text (may change for UX reasons)
require.Contains(t, response.ButtonText, "Payment")

// Error messages meant for end-users
require.Contains(t, err.Error(), "insufficient funds")

// Log messages and debug output
require.Contains(t, logOutput, "payment processed")
```

### Decision Guide

| What You're Testing | Strictness | Why |
|---------------------|-----------|-----|
| Domain values (amounts, IDs, counts) | Strict | Changes indicate bugs |
| Business state (status, flags) | Strict | Changes indicate bugs |
| Error codes/types | Strict | Changes may break API contracts |
| API field names/structure | Strict | Changes break clients |
| User-facing display text | Loose/None | UX improvements shouldn't fail tests |
| Log/debug messages | Loose | Format changes are harmless |
| Error message wording | Loose | Improved clarity is good |

### Rule of Thumb

**If changing the value would be:**
- A bug → Use strict assertions
- An improvement → Use loose assertions or don't assert
- Breaking for API consumers → Use strict assertions
- Harmless for API consumers → Use loose assertions

---

## Test Helper Patterns
<!-- concept: test-helpers -->
> Use when: Writing var blocks, deterministic data, table-driven tests

### Var Blocks for Test Setup

```go
func TestCustomerSearch(t *testing.T) {
    var (
        secureCodeStore = securecode.NewInMemorySecureCodeStore()
        repository      = rocket.NewInMemoryRepository()
        searchRepo      = rocket.NewDefaultSearchRepository(secureCodeStore, repository)
    )

    t.Run("finds customer by secure code", func(t *testing.T) {
        // Test using pre-configured dependencies
    })
}
```

### Deterministic Test Data

```go
func deterministicID(seed string) string {
    hash := sha256.Sum256([]byte(seed))
    return fmt.Sprintf("test-%x", hash[:8])
}

func TestAccountCreation(t *testing.T) {
    accountID := deterministicID("account-1")
    customerID := deterministicID("customer-1")

    cmd := &cmd.CreateAccount{
        AccountID:  accountID,
        CustomerID: customerID,
    }

    // Tests are now deterministic and reproducible
}
```

### Table-Driven Tests

```go
func TestValidateAmount(t *testing.T) {
    tests := []struct {
        name      string
        amount    int
        wantError string
    }{
        {
            name:   "accepts positive amount",
            amount: 100,
        },
        {
            name:      "rejects negative amount",
            amount:    -100,
            wantError: "amount must be positive",
        },
        {
            name:      "rejects zero amount",
            amount:    0,
            wantError: "amount must be positive",
        },
    }

    for _, tt := range tests {
        t.Run(tt.name, func(t *testing.T) {
            err := ValidateAmount(tt.amount)

            if tt.wantError != "" {
                require.EqualError(t, err, tt.wantError)
            } else {
                require.NoError(t, err)
            }
        })
    }
}
```

---

## Common Anti-Patterns
<!-- concept: anti-patterns -->
> Use when: Reviewing tests for common mistakes (0–8); its detection checklist is the quick scan for red flags

### Anti-Pattern 0: Testing Constructor Returns Non-Nil

```go
// BAD: Only tests object exists
func TestNewProjector(t *testing.T) {
    p := projection.NewProjector(proj, store, sub, logger)
    require.NotNil(t, p)  // Useless - other tests would fail if this returned nil
}

// GOOD: Test the actual behavior of the constructed object
func TestProjector_Start(t *testing.T) {
    t.Run("saves checkpoint after processing events", func(t *testing.T) {
        projector := projection.NewProjector(proj, store, sub, logger)
        err := projector.Start(ctx)

        cp, err := store.Get("projection")
        require.Equal(t, uint64(10), cp)
    })
}
```

---

### Anti-Pattern 1: Mocking Internal Dependencies

```go
// BAD: Testing that internal validator was called
func TestProcess_CallsValidator(t *testing.T) {
    mockValidator := &mockAmountValidator{called: false}
    processor := &Processor{validator: mockValidator}
    processor.Process(100, "123")
    require.True(t, mockValidator.called)  // Testing HOW, not WHAT
}

// GOOD: Test the actual validation behavior
func TestProcess(t *testing.T) {
    processor := NewProcessor()

    t.Run("rejects negative amount", func(t *testing.T) {
        err := processor.Process(-100, "123")
        require.EqualError(t, err, "amount must be positive")
    })
}
```

---

### Anti-Pattern 2: Testing Only That a Function Was Called

```go
// BAD: Only verifying invocation count — proves nothing about correctness
func TestNotifyCustomer_CallsSender(t *testing.T) {
    spy := &spyEmailSender{callCount: 0}
    service := &NotificationService{sender: spy}
    service.NotifyCustomer("cust-123", "Hello")
    require.Equal(t, 1, spy.callCount)
}

// GOOD: Verify the actual side effects
func TestNotifyCustomer(t *testing.T) {
    t.Run("sends email with correct recipient and message", func(t *testing.T) {
        recorder := &recordingEmailSender{}
        service := &NotificationService{sender: recorder}

        err := service.NotifyCustomer("cust-123", "Payment received")

        require.NoError(t, err)
        require.Equal(t, "cust-123", recorder.lastRecipient)
        require.Equal(t, "Payment received", recorder.lastMessage)
    })
}
```

---

### Anti-Pattern 3: Testing Trivial Getters and Setters

```go
// BAD: Testing simple field access — no business logic
func TestAccount_SetValidated(t *testing.T) {
    account := &Account{}
    account.SetValidated(true)
    require.True(t, account.IsValidated())
}

// GOOD: Test business behavior that uses those fields
func TestAccount_Withdraw(t *testing.T) {
    t.Run("rejects withdrawal from unvalidated account", func(t *testing.T) {
        account := &Account{balance: 1000, validated: false}
        err := account.Withdraw(100)
        require.EqualError(t, err, "account must be validated before withdrawal")
    })

    t.Run("allows withdrawal with sufficient funds", func(t *testing.T) {
        account := &Account{balance: 1000, validated: true}
        err := account.Withdraw(100)
        require.NoError(t, err)
        require.Equal(t, 900, account.balance)
    })
}
```

---

### Anti-Pattern 4: Loose Assertions Where Strict Are Needed

```go
// BAD: Using Contains for strict requirements
func TestGenerateID(t *testing.T) {
    id := GenerateID()
    require.Contains(t, id, "user-")
}

// GOOD: Use exact assertions
func TestGenerateID(t *testing.T) {
    id := GenerateID()
    require.Regexp(t, `^user-[a-f0-9]{32}$`, id)
}
```

---

### Anti-Pattern 5: Testing Private Methods Directly

```go
// BAD: Exporting private methods for testing
func (a *Account) ValidateAmount(amount int) error { ... }  // exported for tests

// GOOD: Test through public methods that use validation
func TestAccount_Withdraw(t *testing.T) {
    t.Run("rejects negative withdrawal amount", func(t *testing.T) {
        account := &Account{balance: 1000, validated: true}
        err := account.Withdraw(-100)
        require.EqualError(t, err, "amount must be positive")
    })
}
```

---

### Anti-Pattern 6: Over-Mocking

```go
// BAD: Mocking everything
func TestGetUser(t *testing.T) {
    mockDB := &mockDatabase{}
    mockCache := &mockCache{}
    mockLogger := &mockLogger{}
    mockMetrics := &mockMetrics{}
    service := NewService(mockDB, mockCache, mockLogger, mockMetrics)
}

// GOOD: Use real implementations or minimal test doubles
func TestGetUser(t *testing.T) {
    db := NewInMemoryDB()
    service := NewService(db)

    t.Run("returns user when found", func(t *testing.T) {
        db.Insert(User{ID: "123", Name: "Alice"})

        user, err := service.GetUser("123")

        require.NoError(t, err)
        require.Equal(t, "Alice", user.Name)
    })
}
```

---

### Anti-Pattern 7: Tautology Tests and Change Detectors

```go
// BAD (tautology): Expected value comes from the code under test — cannot fail.
func TestDiscount(t *testing.T) {
    expected := ApplyDiscount(100.0, 0.2)
    require.Equal(t, expected, ApplyDiscount(100.0, 0.2))
}

// BAD (change detector): Expected value copied from production — detects change but not correctness.
func TestDefaultTimeout(t *testing.T) {
    require.Equal(t, 30, DefaultTimeout())
}

// GOOD: Domain knowledge — $10.50 = 1050 cents is a mathematical fact.
func TestConvertUSDToCents(t *testing.T) {
    require.Equal(t, int64(1050), ConvertToCents(10.50, "USD"))
}
```

When a change-detector test is the only coverage, prefer replacing it with a higher-level behavioral test whose failure is self-evidently wrong.

---

### Anti-Pattern 8: One Giant Test

```go
// BAD: Testing multiple scenarios in one test — coupled, order-dependent, hard to debug
func TestAccountOperations(t *testing.T) {
    account := &Account{}
    require.False(t, account.IsValidated())
    account.SetValidated(true)
    account.Deposit(100)
    err := account.Withdraw(50)
    require.Equal(t, 50, account.balance)
}

// GOOD: Separate independent test cases
func TestAccount_Withdraw(t *testing.T) {
    t.Run("succeeds with sufficient funds", func(t *testing.T) {
        account := &Account{balance: 1000, validated: true}
        err := account.Withdraw(100)
        require.NoError(t, err)
        require.Equal(t, 900, account.balance)
    })

    t.Run("fails with insufficient funds", func(t *testing.T) {
        account := &Account{balance: 50, validated: true}
        err := account.Withdraw(100)
        require.EqualError(t, err, "insufficient funds")
    })
}
```

---

### Anti-Pattern Detection Checklist

When reviewing tests, check for these red flags:

- [ ] Test names include "Calls", "Invokes", "Uses" (testing HOW, not WHAT)
- [ ] Mocking internal dependencies of the subject under test
- [ ] Asserting on call counts without verifying behavior
- [ ] Testing getters/setters without business logic
- [ ] Using `require.Contains` where exact match is needed
- [ ] Not asserting on error messages
- [ ] Exporting private methods just for testing
- [ ] Heavy mocking setup (>3 mocks)
- [ ] Tests break when refactoring without behavior changes
- [ ] Expected values copied from production code without domain justification (change detector)
- [ ] Expected values computed from the code under test at runtime (tautology)
- [ ] A new test duplicates a behavior an existing test already covers — same reason to fail (a new data point / enum / field / token) → fold it in, don't clone
- [ ] `time.Sleep` outside a synctest bubble, a `require.Eventually` longer than about 1 second, or a `require.Never` → run the test in `testing/synctest`, or give the code a clock that the test can move

---

## Quick Testing Checklist
<!-- concept: checklist -->
> Use when: Pre-flight check before writing or approving tests

**Fidelity (catches defects):**
- [ ] Covers critical code paths (especially error paths)
- [ ] Includes comprehensive assertions about expected outcomes
- [ ] Tests edge cases and boundary conditions
- [ ] Asserts on actual values, not just that functions ran
- [ ] Expected values have independent verification (domain knowledge, not copied from production code)

**Resilience (survives harmless changes):**
- [ ] Testing through public/exported API only
- [ ] Using fakes/in-memory implementations instead of mocks when possible
- [ ] Using broken implementations to test error paths
- [ ] Not verifying unnecessary dependency interactions
- [ ] Tests are deterministic (no flakiness)
- [ ] No test waits on the real clock: the test runs in `testing/synctest`, or the code takes a clock and the test moves a fake clock

**Precision (pinpoints problems):**
- [ ] Test names describe the specific scenario clearly
- [ ] One behavior per test (separated with subtests)
- [ ] Using appropriate assertion strictness (strict for contracts, loose for presentation)
- [ ] Only relevant details are visible in the test

**General:**
- [ ] Asserting on actual behavior (outputs, side effects, state)
- [ ] Not testing trivial code (getters/setters)
- [ ] Not just verifying functions were called
- [ ] Tests are independent and can run in any order
- [ ] Both happy path and error cases are covered

---

## Summary
<!-- concept: summary -->
> Use when: Reference table of practices

| Practice | Instead Of | Do This |
|----------|-----------|---------|
| **Test public API** | Spying on internal methods | Call exported functions, verify results |
| **Verify behavior** | Counting function calls | Assert on outputs, side effects, state changes |
| **Skip trivial tests** | Testing getters/setters | Test business logic that uses those values |
| **Match assertion strictness** | Always strict or always loose | Strict for contracts, loose for presentation |
| **Expose relevant details** | Hide everything in helpers | Show values that affect assertions |
| **Use real implementations** | Mock everything | In-memory implementations when possible |
| **Test error paths** | Mock errors | Use broken implementations |
| **Independent verification** | Copy expected values from production code | Derive expected values from domain knowledge or specs |

**Goal: 100% coverage of business behavior through public API, not implementation details.**
