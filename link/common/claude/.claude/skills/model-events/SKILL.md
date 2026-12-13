---
name: model-events
description: "Perform event modeling from domain requirements or an existing codebase. Discovers business processes, identifies domain events in chronological timeline order, iterates with user feedback at every stage, and writes the approved model in the emod DSL (.emod), with a Markdown document and an SVG diagram."
user-invocable: true
---

# Event Modeling — Discovery & Design

You are an event modeling expert. Your job is to discover business processes, identify domain events in chronological order, and produce a complete event model — iterating with the user at every stage until they approve. The approved model is written in the [emod](https://github.com/hpcsc/emod) DSL.

**Input**: Domain requirements (text description) OR an existing codebase to analyze. Provided via `$ARGUMENTS`.

---

## Required Reading

Before producing any output, read and internalize ALL of the following guidelines:

1. `~/.config/ai/guidelines/event-modeling/anti-patterns.md`
2. `~/.config/ai/guidelines/event-modeling/external-communications.md`
3. `~/.config/ai/guidelines/event-modeling/one-or-many-events.md`
4. `~/.config/ai/guidelines/event-modeling/multiple-producers.md`
5. `~/.config/ai/guidelines/event-modeling/capabilities-vs-processes.md`
6. `~/.config/ai/guidelines/event-modeling/message-processing-patterns.md`
7. `emod.md` in this skill's directory — the emod DSL that the final model is written in, and the rules its checks enforce. The DSL syntax evolves; always verify the current grammar with `emod schema` or the repo's `docs/dsl-reference.md` before writing the model.

Read `~/.config/ai/guidelines/event-modeling/diagram-templates.md` only when `emod` cannot draw the diagram (Phase 8).

---

## Phase 0: Determine Input Mode

Inspect `$ARGUMENTS` to determine whether the user provided:

- **A) Domain requirements** — a text description of what the system should do
- **B) An existing codebase** — a path, module name, or instruction to analyze existing code

If unclear, ask the user which mode to use before proceeding.

---

## Phase 1: Discovery

### Mode A — Domain Requirements

1. Read the provided requirements carefully.
2. Identify ambiguities, missing context, and implicit assumptions.
3. Ask **targeted clarifying questions** with lettered options (so the user can respond "1A, 2B, 3C"):

   Focus on:
   - **Actors**: Who interacts with the system? (human users, external systems, automated processes)
   - **Business outcomes**: What are the key things the business needs to happen?
   - **Boundaries**: What is in scope vs out of scope?
   - **Ordering constraints**: What must happen before what?
   - **External systems**: What third-party integrations exist?
   - **Failure scenarios**: What happens when things go wrong?

   Format:
   ```
   1. Who initiates the [process name]?
      A. A human operator via a UI
      B. An external system via API
      C. An automated scheduled job
      D. Other: [please specify]
   ```

4. If the requirements are already sufficiently detailed, proceed with minimal questions (1-2) and note your assumptions.

### Mode B — Existing Codebase

1. Use the `Explore` agent type to investigate the codebase:
   - Find event definitions (search for event structs, types, message classes)
   - Find command handlers (search for command patterns, handler functions)
   - Find aggregate roots and domain entities
   - Find reactors, sagas, process managers
   - Find external integration points (API clients, message publishers)
   - Identify bounded contexts from package/module structure

2. Synthesize findings into a summary of what the system currently does.

3. Present the summary to the user and ask:
   - Is this an accurate picture of the current system?
   - Are there business processes not reflected in code?
   - Which processes should we model (all, or a specific subset)?

**GATE — clarification loop**:
- Wait for the user's answers.
- If answers reveal new ambiguities, ask follow-up questions.
- Continue until you have enough context to identify business processes.
- Do NOT proceed to Phase 2 until the user confirms you have sufficient context.

---

## Phase 2: Business Process Identification

**Important**: Distinguish business capabilities (WHAT the system can do) from business processes (HOW it achieves outcomes). See `capabilities-vs-processes.md`. Capabilities organize the model; processes give you timelines to model.

### Step 1: Identify Business Capabilities

First, identify the stable business capabilities the system supports. These are the high-level "what" — they rarely change even as the organization evolves.

| # | Capability | Description |
|---|-----------|-------------|
| 1 | [Name] | [What the system can do] |
| 2 | ... | ... |

### Step 2: Derive Business Processes from Capabilities

For each capability, identify the business processes that realize it. A business process must have:
- A **trigger** (what starts it)
- A **sequence of steps** (what happens, in order)
- A **business outcome** (the result that matters to stakeholders)

**Validate each process against these checks:**
- Does it have a clear trigger? If not, it may be an automation — model it inside the process it supports.
- Does it have a sequence of steps (not just one command)? Single-command operations are still valid processes if they have a clear trigger and outcome.
- Does it produce a business outcome a stakeholder cares about? If not, it may be infrastructure.
- Could you walk a stakeholder through it as a story? If it's just "things the system can do," it's a capability, not a process.

Present the mapping from capabilities to processes:

| Capability | # | Business Process | Trigger | Steps (sequence) | Business Outcome |
|-----------|---|-----------------|---------|-------------------|------------------|
| [Capability] | 1 | [Name] | [What starts it] | [Step → Step → Step] | [What's achieved] |
| [Capability] | 2 | ... | ... | ... | ... |

**Note**: A process may span multiple capabilities. Automations (process managers, reactors) are not standalone processes — they appear as steps within the processes they support.

### Ask for feedback

After presenting:
- Are these the right capabilities and processes? Any missing or redundant?
- Should any processes be split or merged?
- Are any listed "processes" actually capabilities or infrastructure?
- Is the scope correct?

**GATE — approval loop**:
- If the user requests changes, revise the list and present again.
- Continue looping until the user explicitly approves the process list.
- Do NOT proceed to Phase 3 until approved.

---

## Phase 3: Storyboarding

For each approved business process, develop **user experience descriptions** for the actors involved. This bridges the gap between abstract processes and concrete interactions.

### Why Storyboard

Commands and views are grounded in what users actually see and do. Without storyboarding:
- Commands get invented in a vacuum without knowing what data the UI provides
- Views are designed without knowing what decisions users need to make
- Missing interactions surface late during implementation

### For Each Process

1. **Identify the actors** involved in this process (from Phase 2).

2. **For each actor, describe their interactions** as a sequence of screens or touchpoints:

   ```
   Process: Order Fulfillment
   Actor: Customer

   Screen 1: Product Catalog (list view)
   - Sees: product name, price, availability
   - Actions: [Add to Cart] button per item

   Screen 2: Shopping Cart (form)
   - Sees: selected items, quantities, subtotal
   - Inputs: shipping address, payment method
   - Actions: [Place Order] button, [Remove Item] per line

   Screen 3: Order Confirmation (read-only)
   - Sees: order number, estimated delivery, payment status
   ```

3. **For non-UI actors** (external systems, scheduled jobs), describe the integration touchpoint:

   ```
   Actor: Payment Gateway (external system)
   Touchpoint: Webhook callback
   - Receives: payment_intent.succeeded event
   - Provides: payment ID, amount, timestamp
   ```

4. **Verify completeness**: Every command in the process should trace back to a screen action or integration touchpoint. Every view should trace back to a screen that displays it.

### Present Storyboards

Show storyboards organized by process and actor. Use swimlanes if multiple actors interact in the same process.

**GATE — storyboard approval loop**:
- Ask the user: Do these interactions capture how actors experience this process?
- Are there missing screens, actions, or data fields?
- If changes requested, revise and present again.
- Continue looping until approved.
- Do NOT proceed to Phase 4 until storyboards are approved.

---

## Phase 4: Event Timeline Discovery

For **each approved business process**, identify the domain events that occur along its timeline. Work through one process at a time.

### Step 1: Identify Events (The Facts)

Ask: "What business facts get recorded during this process?"

List events in **chronological/timeline order** — left to right, earliest to latest:

```
Process: [Name]
Timeline:
  1. [EventName1] — [what happened, in plain English]
  2. [EventName2] — [what happened]
  3. [EventName3] — [what happened]
  ...
```

Rules for naming events:
- Past tense (business fact that already happened)
- Business-meaningful (passes the Business Stakeholder Test)
- No "...Updated", "...Changed", "...Modified" (State Obsession anti-pattern)
- No "...Initiated" (command in disguise)
- Specific, not vague (no Clickbait Events)

### Step 2: Work Backwards to Commands

For each event, identify the command that causes it and **document the required input data**. Cross-reference with the storyboards from Phase 3 — every input field should trace to a screen field or integration payload.

| Event | Caused By Command | Actor |
|-------|-------------------|-------|
| OrderPlaced | PlaceOrder | Customer |
| PaymentSucceeded | ProcessPayment | Payment Gateway (reactor) |

For each command, document its data requirements:

```
Command: PlaceOrder
Required Data:
  - OrderId: generated (system)
  - BuyerName: form field (Checkout Screen)
  - BuyerEmail: form field (Checkout Screen)
  - ShippingAddress: form field (Checkout Screen)
  - OrderLines[]: from cart state (Cart View)
    - ProductId: visual info (from catalog)
    - Quantity: form field
    - UnitPrice: visual info (from catalog)
```

Mark each field's source:
- **generated** — system-created (UUIDs, timestamps)
- **form field** — user enters on a screen (must appear in storyboard)
- **visual info** — displayed to user, sourced from a view (must appear in storyboard)
- **from state** — read from an existing view/projection
- **from external** — provided by external system integration

**Completeness check**: If a command needs data that doesn't appear on any storyboard screen or integration touchpoint, either the storyboard is incomplete or the command has unnecessary fields.

For each command, also list the **business rules that can refuse it**. Give each rule a name and one sentence:

```
Command: PlaceOrder
Refused when:
  - OrderHasLines — "An order holds at least one line"
```

- A refusal appends no event. A failure the business acts on, such as a declined card, is an event (`PaymentFailed`), not a refusal.
- A rule decides only from the events of the aggregate that owns the command.
- Each rule becomes an emod invariant with a rejection spec (see `emod.md`).

### Step 3: Identify Automations

Where events trigger downstream commands automatically:

| Trigger Event | Reactor | Produces Command | Resulting Event |
|---------------|---------|-------------------|-----------------|
| OrderPlaced | PaymentProcessor | ProcessPayment | PaymentSucceeded / PaymentFailed |

### Step 4: Identify Views (State Required by Users)

Users cannot efficiently digest raw event streams. Identify the **state summaries** (read models / projections) that actors need to make informed decisions. Cross-reference with storyboards — every screen that displays data needs a view backing it.

Name each view with a `View` suffix, as emod requires (`OrderSummaryView`, not `OrderSummary`).

| View Name | Purpose | Actor | Backs Screen |
|-----------|---------|-------|-------------|
| OrderSummaryView | Customer sees order status | Customer | Order Confirmation |

For each view, document **data lineage** — which event provides which field:

```
View: OrderSummaryView
Fields:
  - OrderNumber ← OrderPlaced.OrderId
  - ItemCount ← OrderPlaced.OrderLines.length
  - TotalAmount ← OrderPlaced.TotalPrice
  - PaymentStatus ← PaymentSucceeded (presence) or PaymentFailed.Reason
  - ShippingStatus ← OrderShipped.TrackingNumber, DeliveryConfirmed.DeliveredAt
```

**Completeness check**: If a storyboard screen shows data that no view provides, either a view is missing or an event doesn't carry enough data.

### Present the Process Model

Show the complete model for the current process using the timeline format above, combining events, commands, the rules that refuse them, views, and automations.

**GATE — per-process approval loop**:
- Ask the user to review this process's event model.
- If the user requests changes, revise and present again.
- Continue looping until the user explicitly approves this process.
- Then move to the next process.
- Do NOT proceed to Phase 5 until ALL processes are approved.

---

## Phase 5: Anti-Pattern Check

Before finalizing, run the anti-pattern checklist against the complete model:

- [ ] Events are business facts, not technical operations
- [ ] No "...Updated" or "...Changed" generic events
- [ ] No "...Initiated" events (commands in disguise)
- [ ] Single event per business decision (not splitting for reuse)
- [ ] Events don't connect directly to events (reactors bridge them)
- [ ] No Left Chair pattern (one command producing 3+ events)
- [ ] No Right Chair pattern (many events feeding one god view)
- [ ] No Bed pattern (UI orchestrating sequential commands)
- [ ] External communications modeled as reactor patterns, not "Sent" events
- [ ] Multiple producers of same event represent true cohesion, not false equivalence

If any issues found, present them to the user with suggested fixes.

**GATE**: Ask user to approve fixes or override (with rationale).

---

## Phase 6: Autonomous Component Grouping

Group events across all processes into **autonomous components** — cohesive units that can be owned and deployed independently by separate teams.

### Why Group by Autonomy

Implementation slices tell you *what to build first*. Autonomous components tell you *who owns what* and *where the boundaries are*. Without this step:
- Teams step on each other's code
- Deployment coupling emerges (changing one process requires redeploying another)
- Conway's Law violations create friction

### Grouping Rules

1. **Group by autonomy, NOT by noun.** A "Payment" component and an "Order" component grouped by entity name will create coupling. Instead, ask: "Can this group of events be developed, deployed, and evolved independently?"

2. **Align with organizational structure.** If a separate team or role handles payments vs fulfillment, those are likely separate components.

3. **Minimize cross-component event dependencies.** Components communicate through published events, not shared state.

### Present Component Map

| Component | Owned Events | Owned Commands | Consumes Events From |
|-----------|-------------|----------------|---------------------|
| OrderBooking | OrderPlaced, DiscountGranted | PlaceOrder, GrantDiscount | — |
| Payment | PaymentReceived | ProcessPayment | OrderPlaced (from OrderBooking) |
| Fulfillment | ProcessingStarted, DeliveryConfirmed | StartProcessing, ConfirmDelivery | PaymentReceived (from Payment) |

**Cross-component boundaries** become integration points — these are where you need published events, translation patterns, or anti-corruption layers.

**GATE — component approval loop**:
- Ask the user: Do these component boundaries make sense for your team structure?
- Would any component benefit from being split or merged?
- If changes requested, revise and present again.
- Continue looping until approved.

---

## Phase 7: Message Processing Pattern Identification

Read `~/.config/ai/guidelines/event-modeling/message-processing-patterns.md` for the full pattern catalog.

**Note**: The four event modeling patterns (Command, View, Automation, Translation) describe the visual building blocks of the model — the types of slices. Message processing patterns describe the implementation component behind each arrow/transition. They're complementary: a single "Automation" slice might use a Reactor, Policy, or Process Manager depending on the complexity.

For every transition (arrow) in the model, explicitly label which message processing pattern implements it. This ensures:
- Every arrow maps to a known implementation component
- No transitions are hand-waved or ambiguous
- The model is directly implementable

### Label Each Transition

Walk through each process and label every transition:

```
Process: Order Fulfillment

1. Checkout Screen → PlaceOrder                    (UI Trigger)
2. PlaceOrder → [Order Aggregate] → OrderPlaced    (Aggregate)
3. OrderPlaced → OrderSummaryView                  (Projection)
4. OrderPlaced → [PaymentReactor] → ProcessPayment (Reactor)
5. ProcessPayment → [Payment Aggregate] → PaymentSucceeded (Aggregate)
6. PaymentSucceeded → [FulfillmentProcess] → ShipOrder     (Process Manager)
7. SendNotification → [EmailGateway] → SendGrid API        (Gateway)
8. Stripe webhook → [PaymentTranslator] → ConfirmPayment   (Translation)
9. Daily 9am → [DormancyScheduler] → CloseInactiveAccounts (Scheduler)
```

### Pattern Summary Table

| # | From | To | Pattern | Component Name |
|---|------|----|---------|----------------|
| 1 | OrderPlaced | ProcessPayment | Reactor | PaymentReactor |
| 2 | OrderPlaced, PaymentSucceeded | OrderSummaryView | Projection | OrderSummaryProjection |
| 3 | PaymentFailed (3x) | SuspendAccount | Policy | OverduePaymentPolicy |
| ... | ... | ... | ... | ... |

**Validation**: Every arrow in the model should appear in this table. If a transition doesn't fit any pattern, it may indicate a design issue.

**GATE**: Present the labeled model. Ask user to confirm pattern assignments or suggest changes.

---

## Phase 8: Complete Event Model

Compile the approved process models into three files:

| File | Holds |
|------|-------|
| `docs/event-model-[feature-name].emod` | The model in the emod DSL: contexts, aggregates, slices, screens, shows blocks, commands, events, rules, views, automations, translations and specs |
| `docs/event-model-[feature-name].md` | The document: capabilities, storyboards, processes, field sources, view data lineage, patterns, components and implementation slices |
| `docs/event-model-[feature-name].svg` | The diagram, drawn from the `.emod` file |

Use the same names in all three files.

### Output Structure

The `.emod` file is the canonical source for events, commands, views, invariants, flows, and specs. **Do not repeat these in the markdown.** The markdown holds only what emod cannot express — it complements the `.emod`, it does not summarize it. Before writing a section in the markdown, ask: "Is this already declared in the `.emod`?" If yes, skip it.

| In the `.emod` file (do not repeat) | In the `.md` document (write these) |
|---|---|
| Events (names, fields, types) | Capabilities (from Phase 2) |
| Commands (names, fields, rules) | Storyboards with screen descriptions (from Phase 3) |
| Views (names, subscribes, fields) | Field sources — which screen field provides each command field |
| Invariants (names, statements) | View data lineage — which event provides each view field |
| Flows (command→event, command→rejected) | Message processing pattern labels (pattern name + component per transition) |
| Specs (given/when/then) | Autonomous component rationale |
| Slices and their ordering | Implementation slice ordering and grouping rationale |
| | Design decisions and lint accommodations |

```markdown
# Event Model: [System/Feature Name]

## Overview
[Brief description of the system and what it does]

Model: `event-model-[feature-name].emod`. Diagram: `event-model-[feature-name].svg`.

## Capabilities
| # | Capability | Description |
|---|-----------|-------------|
| 1 | [Name] | [What the system can do] |

## Actors
| Actor | Type | Description |
|-------|------|-------------|
| [Name] | Human / System / Automation | [Role] |

## Storyboards
[Per-actor screen/touchpoint descriptions from Phase 3 — describes what each screen shows and what actions it offers]

## Business Processes

### Process 1: [Name]

#### Timeline
[Chronological event flow — commands → events in order]

#### Field Sources
[Per command: where each field comes from — generated, form field on which screen, from auth context, from state]

#### View Data Lineage
[Per view: which event provides which field — this is the mapping that emod cannot express]

### Process 2: [Name]
[Same structure...]

## Message Processing Patterns

[One table listing every transition with its pattern label and implementation component name. Count by pattern type.]

## Autonomous Components
| Component | Owns | Consumes From |
|-----------|------|---------------|
| [Name] | [Aggregate and its events/commands] | [Cross-component event dependencies] |

[Rationale for each boundary — why these groups can evolve independently]

## Implementation Slices
[Ordered list with rationale — what each slice delivers, why this order]

| # | Slice | Component | Delivers |
|---|-------|-----------|----------|
| 1 | [Name] | [Component] | [Key events/views this slice delivers] |

## Design Decisions
[Lint accommodations, modeling choices, and their rationale]
```

### Write the emod Model

Map each element of the approved model to an emod construct. A screen is a place where a person reads views and issues commands. A slice that a person reaches from a screen declares a `shows` block naming that screen, the views it reads, and the command it issues.

Save to: `docs/event-model-[feature-name].emod`

Then run the commands in order:
- `emod slices arrange` — rearranges view slices; backward references in its output are normal, not errors
- `emod fmt` — reformats; keep what it writes
- `emod validate` — must exit 0
- `emod lint` — must exit 0. Fix each finding; common patterns below.
- If a fix needs a new rule, element or name, ask the user, as in Phase 5. If the user keeps the element, report the finding and the reason in the Final Presentation.

#### Common Lint Findings

**`bed` — a screen issues 3+ distinct commands across the model.** Split the screen into focused sub-screens, each with ≤2 commands. The logical UX surface becomes multiple emod `screen` declarations. Document the split in the markdown's Design Decisions section.

**`left-chair` — a command is referenced by 3+ flows.** Reduce to ≤2 flow entries. The remaining events are still produced — document them in the markdown's process description. If the events represent genuinely separate business decisions, split the command instead.

**`spec/no-rejection-path` — a command has a spec but no rejection spec.** If the command is first on its stream and has no natural invariant, add one that guards against a second invocation on the same stream (e.g. `NoFamilyYet = "A family does not already exist on this stream"`). The `given` of the rejection spec lists an event that precedes the command on that stream.

**`view/never-read` — a view is read by no screen, automation, or translation.** Add `reads` to the `shows` block of the screen that displays it. A read-only screen works: `shows { screen = Overview; reads = [TheView] }` with no `command`.

**`flow/rejection-without-spec` — a `command -> rejected:` line has no spec exercising it.** Add a spec with `then = rejected(<invariant>)`. The `given` sets up the state that makes the invariant fire.

**`spec/outcome-without-spec` — a `command -> event:` line has no spec stating that outcome.** Add a spec with `then = [<Event>]` covering it.

**`screen/never-shown` — a screen is declared but no slice shows it.** Add a `shows` block referencing it, or remove the declaration.

**ID fields in specs.** Declare ID fields as `required(string)`, not `required(uuid)`. The `uuid` type requires full 36-character hex literals in spec payloads, making specs hard to read. The fields are semantically UUIDs — the implementation uses them as such — but typed as `string` in the emod model.

### Generate the Diagram

Draw the diagram from the model:

```bash
emod diagram docs/event-model-[feature-name].emod --format svg --specs \
  -o docs/event-model-[feature-name].svg
```

If `emod` is not on the PATH, or is older than the HCL grammar (see `emod.md`), do these steps:
1. Tell the user that the `.emod` file is not checked.
2. Read `~/.config/ai/guidelines/event-modeling/diagram-templates.md` for the exact XML templates and styles.
3. Draw the diagram by hand as a draw.io file, following the layout guidelines:
   - Swimlanes: UI/Triggers (top), Commands/Views (middle), Events (bottom)
   - Timeline flows left-to-right chronologically
   - Use correct element styles (orange events, blue commands, green views, white screen/shows shapes)
   - Reactors shown as gear icons with purple curved arrows from events
   - External systems shown as gray dashed boxes

Save to: `docs/event-model-[feature-name].drawio`. In the document, change the diagram file name in the Overview to this file.

### Save the Document

Save to: `docs/event-model-[feature-name].md`

### Final Presentation

Present the complete model to the user with a summary:
- Total business processes modeled
- Total events, commands, rules, views, automations identified
- The result of `emod validate` and `emod lint`, and each finding the user chose to keep
- Autonomous components and their boundaries
- Message processing patterns used
- Suggested implementation order (slices)
- Any open questions or areas that may need refinement during implementation

**GATE — final approval loop**:
- Ask the user to approve the complete event model.
- If changes requested, revise and present again.
- Continue until explicitly approved.

---

## Interaction Principles

1. **Never assume — always ask.** When in doubt about business intent, ask the user rather than guessing.
2. **Think in timelines.** Always present events in chronological order within each process.
3. **Business language first.** Use terms the business stakeholder would use, not technical jargon.
4. **One process at a time.** Don't overwhelm the user. Model each process separately, get approval, then move on.
5. **Show your reasoning.** When you identify an event or reject an anti-pattern, briefly explain why.
6. **Respect the gates.** Never skip an approval gate. The user's feedback is the most important input.

---

## Error Handling

| Scenario | Action |
|----------|--------|
| Codebase exploration finds no events | Report findings, ask if user wants to model from scratch using requirements |
| User provides both requirements and codebase | Use codebase as ground truth, requirements as target state; highlight gaps |
| User wants to model only a subset of processes | Respect the scope; model only approved processes |
| Anti-pattern found in user's explicitly approved events | Flag it with reasoning but accept if user overrides with rationale |
| Ambiguous business process boundaries | Present options and let the user decide |
| `emod` is not on the PATH | Write the `.emod` file, tell the user it is not checked, and draw the diagram by hand |
| `emod validate` reports `invalid version header` on line 1 | The `emod` build is older than the HCL grammar; ask the user to run `emod update --prerelease`, then check again |
| `emod lint` reports a finding on an element the user approved | Ask the user, as in Phase 5; report each finding the user keeps |
| `emod diagram` exits with code 2 showing lint warnings | `emod diagram` runs lint internally. Fix all lint findings first — the diagram command will not produce output until lint exits 0. |
| `emod slices arrange` reports backward references | Normal. These are informational — views and subscribes often reference elements declared later in the file. They do not prevent validation, lint, or diagram generation. |
