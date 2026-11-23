{{variant:frontmatter}}

Map this codebase so that a reader can learn how it works: $ARGUMENTS

The target is a repository, a project inside it, or one module. With nothing named, map the repository in the working directory.

The deliverable is one interactive page, `index.html` plus `data.js`, built on the engine in `~/.config/ai/method/explore-codebase/templates/`. Its heart is a **system map that drills down**. The first view shows the whole system in 10 to 16 boxes. Each box that holds more opens a closer map in the same place, level by level, with a breadcrumb back up. Every part on every map opens a card: what the part does step by step, its file path to copy, and links to the parts it touches. Other diagrams appear only where the code has their shape.

Write the files to `./.scratches/explore-codebase/<slug>/` unless the caller names another place. `<slug>` is the repository or module name in kebab case. Check that git ignores the folder (`git check-ignore -v <dir>/x`). When it does not, say so and ask before you write there.

---

## 1. Survey the repository yourself

Do one pass of about ten reads before you delegate anything. You need enough of a picture to cut the research into areas and to brief each one well.

- Read the repository's own guidance first: `README`, `CLAUDE.md` or `AGENTS.md`, `docs/architecture*`, ADRs. They name the rules the code keeps, and those rules explain many design choices.
- Find the entry points: how the process starts (application or supervision tree, `main`, server bootstrap), the router or handler table, the job configuration and its cron table, the message consumers, and the deploy files.
- List the top-level layout and count the files in each directory.
- Name the areas. Most systems have some of these: people and clients, the web or API layer, the core modules, background work, data stores, other processes (workers, agents, separate services), outside systems, and deploy.

For symbol questions, use the repository's own tooling where it exists, such as a language server or `ast-grep`. Use text search to find files.

## 2. Research the areas in parallel

{{variant:research}}

Write one brief for each area, four to six in all. Each brief:

- states the goal: facts for an interactive architecture map, read-only, nothing changed;
- names the files and docs to start at, and what you already know, so the agent does not repeat your survey;
- asks for the same fields for every item: the module and its file path; what starts it (a route, a schedule, a producer, an event); its inputs; what it does in two to five steps; what it writes (tables, files, topics); which outside systems it calls; what it starts next; and its failure rules;
- asks for the links between items as a list of `A -> B (when)` lines;
- asks for facts with file paths only, and for a plain statement when something was not found;
- asks for plain text with no preamble.

| Area | Ask for |
|---|---|
| Start-up and runtime | the process tree and its start order, ports, clustering, the configuration it reads at boot; how many copies of the process run in each deployment, what the copies share (a database, a cache, a queue), and what each copy keeps for itself (counters, caches, timers) |
| Web or API | every route with its auth boundary; for each page or handler: what it shows, reads and writes, its events, its live updates |
| Background work | every job, worker or consumer: queue, schedule, trigger, args, steps, retries, what it starts next; queue settings, and whether each limit applies to one copy of the process or to all copies; where the state of a job is kept, and what happens to a job when its copy stops while the job runs; the code that observes the jobs |
| The main flow, end to end | the 15 to 25 steps of the system's most important request, with the module of each step; the states of each record it changes, and the function that changes each state |
| Core modules and data | each module's purpose, main functions and the tables it owns; every table grouped by owner |
| Outside systems and deploy | each adapter, the system behind it and the direction of the calls; infrastructure, regions, and the release steps |

## 3. Verify before you draw

Readers believe a diagram more than prose, so an arrow that is plausible but wrong does more damage than a missing one. A research report is a summary: hold each claim in it as a claim until the code confirms it.

- Every file path must exist and every cross-reference must resolve. `check.js` checks both (step 7).
- Check each number you put on the page against the code: timeouts, limits, retry counts, schedules.
- For each limit, counter and cache, find out whether it applies to one copy of the process or to the whole deployment. A reader takes a bare number as the total. Write a value for one copy together with the number of copies, for example "2 on each node, 4 in a deployment of 2 nodes", and add it to the surprises.
- For each state change and each branch you draw, read the function that makes it. A test that asserts the behaviour is the best evidence; name it in the card.
- Keep a list of surprises: behaviour a reader would get wrong from the names alone. They go into the cards as "Good to know" and into your report.

## 4. Choose the diagrams

Every page has the system map. Add another diagram only when the code has its shape. When order and branches do not matter, cards or a table are enough.

| Diagram | Block | Use it when | Do not use it when |
|---|---|---|---|
| **System map that drills down** | `map` + `maps` | Always. The root shows the areas; each area with inner structure opens a closer map; generated maps cover queues and module groups. | — |
| **Runtime topology** | a hand-placed map in `maps`, with one zone for each copy | More than one copy of the process runs, and a limit, a counter or a state belongs to one copy. Put the parts that each copy has for itself in its zone, and each shared store outside the zones. A part appears once in each zone, and both boxes open the same card. Open the map from the box of the area that it explains. | Only one copy runs. |
| **Map tour** | `tour` on a hand-placed map | The order in which work moves between the boxes of one map matters, and so does the layout: for example, two copies that compete for the same rows, or a copy that stops while a job runs. Each step lights its boxes, moves a dot along its edges, and can change the text of a box to show a count. | The layout does not matter. Use a swimlane. |
| **Swimlane sequence** | `lanes` | A request or a job crosses process boundaries: browser, server, queue, a separate worker, an outside system, a callback. | The logic stays inside one module. |
| **State diagram** | `states` | A record has a status, stored or derived from timestamps, and named functions move it from one state to the next. | The states are labels that nothing changes. |
| **Path flow** | `flow` | A registry or classifier maps each input to reactions and to results: outcome handlers, routing tables, error mappers, pricing rules. Add modes when a setting changes the paths. | The steps happen one after the other in time. Use a swimlane. |
| **Decision chain** | `chain` | Ordered checks where the first one that fails wins: guards, middleware, validators, policy rules. Add toggles for settings that change the result. | The checks are independent of their order. Use a table. |
| **Queues and workers** | `groups` | Background jobs: which queue, how many at a time, which ones run on a schedule. | There are three jobs or fewer. Use cards. |
| **One hour of cron** | `timeline` | Jobs run every few minutes or every hour, and their overlap matters. | The schedules are daily or weekly. Use a table. |
| **Job chains** | `flows` | Job A enqueues job B, and that enqueues job C. | The graph has more than about six links. Use a generated `group` map. |
| **Request path** | `path` | A linear pipeline of four to eight hops: plugs, middleware, interceptors. | The path branches. Use a decision chain. |
| **Contract table** | `table` | Events, endpoints, tools, commands, environment variables: when the columns matter more than the shape. | — |
| **Tree** | `tree` | Start order, inheritance, "who copies code from whom", nested configuration. | — |
| **Cards** | `cards` | A catalog: rules, agents, adapters, stores. | — |

### The system map, level by level

- **Level 1, the root.** One box for each area, hand-placed in a grid of columns and rows so that no edge crosses a box. Edge labels are a verb or a protocol: `HTTPS`, `enqueue`, `webhooks`.
- **Level 2.** One map for each area that has inner structure. Hand-place it when the layout carries meaning, such as producers, then storage, then consumers. Use a `cols` map when the structure is a pipeline.
- **Level 3.** Generated maps: a `group` map for each queue or topic, and a `list` map for each group of modules. They derive their columns from the chains and the cross-references, so they stay true when the data changes.
- Stop when a box would hold fewer than three parts. A card explains those better than a map.
- A box on any level can open a map in another branch, for example "Core modules" on the jobs map. The breadcrumb records the path the reader took.

## 5. Write the data

Read `~/.config/ai/method/explore-codebase/templates/SCHEMA.md` in full before you write `data.js`. Keep `templates/data.example.js` open as the model for each shape.

- Make one node for each part a reader can ask about: each area, each module, page, worker and queue, each outside system, and each rule the code keeps. A box on a map is always one node.
- `sum` says what the part is for in one or two sentences. `steps` says what it does, in order, naming the functions and tables. `facts` holds what a reader scans (queue, route, permission, trigger, args, failure rules), the most useful first. `notes` holds the surprises, with their evidence.
- Link parts with `[[id]]` in any text. Each link becomes a chip that moves the card, and each card lists what mentions it.
- Box labels stay short. The full text lives in the card. `check.js` tells you when a label or a line is too long.

## 6. The design

The engine already draws all of this. The reasons are here so that a change keeps them.

- **Layout.** A top bar with search (`/` focuses it), a rail of sections on the left (a tab strip on phones), and one column of blocks.
- **Cards, not a sidebar.** Hover a part to see a short card: kind, name, file path with a Copy button, the summary, and the first four facts. **More details**, or a click, opens the full card in the same place: all facts, the steps, the chain, the notes, and the related parts. Chips inside the card move it to that part; the back arrow returns; ×, Escape or a click outside closes it. On phones it opens as a bottom sheet. The reader keeps the diagram in view the whole time.
- **The drill-down sign.** A box that opens a closer map shows a mini-map of that map in its corner, a `N PARTS ›` tag, and a zoom-in cursor, and the map bar has a key for the sign. Do not draw stacked boxes for this: a stack reads as several instances of one component. Do not use a small ⊕ alone: readers miss it.
- **Motion.** A zoom grows the new map from the box you clicked, and going up shrinks it back. Reduced motion turns this off. The breadcrumb, "Up a level", Backspace and "About <level>" move between levels. A map tour moves a dot along the edges of each step; reduced motion keeps the lit edges and removes the dot. A map opens with its tour stopped, so the whole map shows first.
- **Colour means category.** Seven tokens (`web`, `core`, `jobs`, `data`, `io`, `proc`, `ext`) in light and dark versions. Give each a role and keep it everywhere; the legend lists them.
- **Words.** Plain, short sentences in the active voice. Each claim has a file path behind it.

## 7. Build and check

```sh
DIR=./.scratches/explore-codebase/<slug>
mkdir -p "$DIR"
/bin/cp -f ~/.config/ai/method/explore-codebase/templates/index.html "$DIR/index.html"
# write $DIR/data.js, then put the page name in <title>: replace __TITLE__ in $DIR/index.html
node ~/.config/ai/method/explore-codebase/templates/check.js "$DIR" --repo .
```

Fix every problem `check.js` reports, then run it again, until it prints `no problems`. When a browser is available, look at the page once: the map, one card, one deeper map, and each diagram tab.

Change the engine only when the code needs a diagram that no block draws. Then add a renderer to `R` in `index.html`, its checks to `check.js`, and its shape to `SCHEMA.md` and `data.example.js`, in `~/.config/ai/method/explore-codebase/templates/`, so the next map gets it too.

## 8. Deliver

{{variant:deliver}}

Then report, briefly:

- where the page is, and what it holds: the sections, the number of maps and levels, and the diagrams;
- what you verified, and what you did not verify;
- three to seven surprises from step 3, each with its file path.
