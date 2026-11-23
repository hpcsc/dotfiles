# The data.js format

`data.js` sets one global, `window.ATLAS`. The engine in `index.html` reads it and draws everything; nothing in the page is written by hand. `data.example.js` uses every field below. Copy its shapes.

Build the nodes with a small helper so each entry stays one readable call:

```js
(() => {
const N = [];
const add = (kind, id, name, o = {}) => N.push({ kind, id, name, ...o });
add("ctx", "x.orders", "Shop.Orders", { file: "lib/shop/orders.ex", sum: "…" });
window.ATLAS = { nodes: N, /* … */ };
})();
```

Code that builds data from data (one node for each queue, one map for each group) goes after `window.ATLAS = …` and before the closing `})();`.

## Top level

| Key | Required | What it holds |
|---|---|---|
| `meta` | yes | `{ title, subtitle }` for the top bar. Also put the title in `<title>` of `index.html` (replace `__TITLE__`). |
| `nodes` | yes | Every part a reader can ask about. See Nodes. |
| `kinds` | yes | `{ kind: { label, color } }`. `color` is one of the seven tokens below. |
| `sections` | yes | The pages in the left rail, each a list of blocks. The first section opens first and must hold the `map` block. |
| `maps` | yes | `{ root: …, <id>: … }`. See Maps. |
| `legend` | no | `{ color: label }` shown under the rail. List only the colours you use. |
| `kindSection` | no | `{ kind: sectionId }`: the section a search hit opens. A node's own `section` wins. |
| `chains` | no | `[[fromId, toId, "when"]]`: one thing starts another (job A enqueues job B). Cards show them; `group` maps draw them. |
| `words` | no | `{ chain, starts, startedBy }`: the words a card uses for chains, for example `"Job chain"`, `"enqueues"`, `"enqueues this"`. |
| `nodeMaps` | no | `{ nodeId: mapId }`. Usually not needed: every map with a `node` opens from a box of that node. |
| `sideSkipKinds` | no | Kinds that generated maps never put in a side column (rules, map-only nodes). |
| `leftSkipKinds` | no | Kinds kept out of the "mentioned by" column of `list` maps. Default `["area"]`. |
| `lanes`, `laneOrder` | no | The default lanes for `lanes` blocks: `{ key: { label, color } }` and their left-to-right order. |

### Colours

Seven tokens, light and dark versions built in. Give each a role and keep that role on every map and diagram.

| Token | Use for |
|---|---|
| `web` | pages, routes, controllers, plugs, the UI |
| `core` | domain or core modules, business logic |
| `jobs` | background jobs, queues, schedulers |
| `data` | databases, tables, buckets, final states |
| `io` | messaging, realtime, the API between processes |
| `proc` | other processes: workers, agents, services, also "stop" results |
| `ext` | outside systems, people, rules, deploy |

## Nodes

```js
{ kind, id, name,          // required
  short, file, sum, one, facts, steps, stepsTitle, notes, notesTitle, rel,
  plain, section, tags, pills, badge, boxSub, kindLabel,
  queue, cron, from, to }  // any other key is free for your own `group` maps
```

| Field | What it is |
|---|---|
| `id` | Unique. Prefix by kind so ids read well in links: `w.` worker, `x.` module, `lv.` page, `e.` outside, `m.` area, `l.` rule. |
| `name` | The real name: the module, the class, the table. Shown in mono unless `plain: true`. |
| `short` | The name on chips, cards and boxes when `name` is long (`PlaceCall` for `App.Workers.PlaceCall`). |
| `file` | Path from the repository root. A directory is fine for an area. The card shows it with a Copy button. `check.js` checks it exists. |
| `sum` | One or two sentences: what the part is for. The first sentence also shows on cards and generated map boxes, unless `one` is set. |
| `facts` | `[["Label", "value"], …]`: the things a reader scans. The hover card shows the first four, so put the most useful first. |
| `steps` | What it does, in order. Each step names the function, the table or the next part. `stepsTitle` renames the heading. |
| `notes` | What a reader gets wrong from the names alone. Cite the test or the line that shows it. `notesTitle` renames the heading. |
| `rel` | Ids of related parts that the text does not already link. |
| `plain` | `true` for a name that is words, not code (areas, outside systems). |
| `section` | The section a search hit opens. Falls back to `kindSection`, then the first section. |
| `pills`, `badge`, `boxSub` | Short extras: pills under a card, a tag on a chip in `groups` (for example `"cron"`), the second line on a generated map box. |
| `queue`, `cron` | For jobs: the queue a `group` map collects by, and the cron expression drawn as an edge label from the scheduler box. |
| `from`, `to` | For `group` maps: what starts this part and what it reaches, as ids or `[id, "label"]`. |

### Text inside any string

- `` `code` `` becomes inline code.
- `[[id]]` becomes a chip that opens that node's card. `[[id|label]]` sets the chip text.
- `check.js` fails on a `[[id]]` that is not a node.

Write plain, short sentences in the active voice. State what the code does, not what it is meant to do. A box label stays short; the full text belongs in the card.

## Maps

`maps.root` is the first view. Every other map opens from a box, so the whole set is a tree you can walk down and back up. A box opens a map when the box sets `map`, or when some map names the box's node as its `node`. Each map with a `node` also gets an "About" button for that node.

Every map has `title` (the breadcrumb text) and may have `intro` and `node`.

### Hand-placed maps

```js
{ title, node, intro, w: 1100, h: 730,
  boxes: [{ id, node, x, y, w, h, color, kicker, label, sub }],  // sub: up to 3 lines with "\n"
  edges: [{ from, to, label, both, dash, a: [x, y], b: [x, y], lo: [dx, dy] }],
  zones: [{ id, x, y, w, h, label }],
  tourIntro: "…",                                             // optional
  tour: [{ text, on: [boxOrZoneIds], move: ["from>to"], sub: { boxId: "line\nline" } }] }
```

Use them for the root and for any level whose layout carries meaning (producers → storage → consumers). Rules that keep them readable:

- About 10 to 16 boxes. A grid of columns and rows, 200 to 240 wide, 76 to 116 high, with gaps of 50 or more for edge labels.
- An edge from `from` to `to` runs between box centres and stops at the box edges. When it would cross a box, give `a` and `b` (exact end points) to route it through a gap.
- Labels are short verbs or protocols: `HTTPS`, `enqueue`, `webhooks`. `lo` moves a label off a crossing.
- An edge can end at a zone: give the zone an `id`.
- `check.js` fails on overlapping boxes, boxes outside the drawing, and lines too long for their box.

A `tour` plays, step by step, the order in which work moves across the map. The map gets Previous, Next and Play buttons, and the text of each step above the drawing.

- `on` lights the boxes and zones of the step and dims the other boxes.
- `move` lights an edge and sends a dot along it, from the first id to the second, in either direction of the edge. For a reader who asks for reduced motion, the edge stays lit and the dot does not show.
- `sub` replaces the sub text of a box for the step, to show a count or a state that changes, for example `1 of 2 slots used`.
- 4 to 12 steps. `text` is one or two sentences, and can link with `[[id]]`. `tourIntro` shows before the first step.
- Only a hand-placed map can have a tour. `check.js` fails on an id that is not on the map, a move with no edge, and a sub that does not fit its box.

### Generated maps

```js
{ auto: "cols",  title, node, intro, heads: [...], cols: [[id | { id, node, label, sub, kicker, color }], …], edges: [[from, to, "label"]] }
{ auto: "group", title, node, intro, heads: [...], prop: "queue", value: "billing", cronNode: "o.cron", cronLabel: "Cron" }
{ auto: "list",  title, node, intro, heads: [...], center: [ids…] }
```

- `cols`: you name 2 to 5 columns and the edges. Use it for pipelines and fan-outs.
- `group`: the centre is every node with `node[prop] === value`. The left column is what starts them (`chains`, `from`, and the scheduler when a node has `cron`); the right column is what they reach (`chains`, `to`). Use it for each queue, each topic, each consumer group.
- `list`: the centre is the ids you name. The right column is what they link to (`rel` and `[[ids]]` in their text); the left column is what links to them. Use it for a group of modules.
- Edges between columns are curves; edges inside one column are arcs. Up to 12 parts go in each side column, the most connected first.

## Sections and blocks

```js
sections: [{ id, title, color, heading, intro, blocks: [ … ] }]
```

Every block takes `title` and `sub`. Blocks that remember a selection need a stable `id`; the engine makes one from the position when you leave it out.

| `type` | Fields | Draws |
|---|---|---|
| `map` | — | The zoomable system map, starting at `maps.root`. Use it once, in the first section. |
| `cards` | `ids` or `kind` | A grid of cards. |
| `table` | `cols`, `rows`, `mono` | A table. A row is an array of cells, or `{ cells, node }` to open a card. The first column is mono unless `mono: false`. |
| `groups` | `groups: [{ label, slots, about, ids \| where: { prop: value } }]` | Rows of chips, for example queues with their workers. `slots` draws that many bars. |
| `timeline` | `rows: [{ expr, period, offset, node }]` | One hour of a cron schedule. `period` and `offset` are minutes. |
| `flows` | `flows: [{ title, chain: [id \| "text" \| { w: "when" } \| "\|"] }]` | Chip chains. `{ w }` draws an arrow with a condition; `"\|"` starts a new line. |
| `path` | `hops: [{ label, text, node }]` | A row of steps with arrows: a request pipeline. |
| `tree` | `items: [{ name, node, desc, kids }]` | A nested list: start order, inheritance. |
| `notes` | `items: ["…"]` | A list of short facts. |
| `grid` | `blocks: [ … ]` | Its blocks side by side, two or more columns. |
| `tabs` | `tabs: [{ id, title, intro, blocks: [ … ] }]` | A tab bar; each tab holds its own blocks. |
| `lanes` | `steps`, `lanes`, `order` | A swimlane sequence. See below. |
| `states` | `machines: [ … ]` | State diagrams. See below. |
| `flow` | `rows`, `mid`, `end`, `heads`, `modes`, `modeNotes`, `mods`, `panel`, `color`, `notes` | A path flow from inputs to reactions to results. See below. |
| `chain` | `steps`, `toggles`, `start`, `end`, `endText`, `endMods`, `whenPrefix`, `whenLabel`, `panel`, `color`, `notes`, `mods` | An ordered decision chain. See below. |

### `lanes`

```js
{ type: "lanes", lanes: { key: { label, color } }, order: [keys…],
  steps: [{ lane, title, text, node, mods: [ids], from, msg }] }
```

- `lane`: where the step happens. `from`: the lane the work comes from; it defaults to the previous step's lane, and `from: null` draws no arrow (a start, or a second way in).
- `msg`: the message on an arrow that crosses lanes (`POST /events`, `enqueue`). Keep it short: `check.js` fails when it covers a box.
- `title`: 2 to 4 words. `text`: one or two sentences for the panel. `node` and `mods`: the chips under the text.
- 8 to 25 steps. Order the lanes so that most arrows cross one lane, not five.

### `states`

```js
{ type: "states", machines: [{ id, title, intro, wide, w, h, start: [x, y],
  states: [{ id, label, sub, x, y, w, h, term, ghost, desc, mods }],
  trans: [{ from: "start" | stateId, to, label, text, mods, dash, ctrl: [x, y], lp: [x, y] }] }] }
```

- One machine for each record whose status code changes: a status column, or a state you derive from timestamps.
- `label` on an arrow is the function that makes the change. `text` says who calls it and what else it writes; cite the test that proves an odd case.
- `term`: a final state (shaded). `ghost`: a dashed state, for "a new row takes over".
- `ctrl` bends an arrow through that point; `lp` moves its label. Use them for a pair of arrows between the same two states.
- `wide: true` spans both columns. Small machines are about 560 × 150 to 210.

### `flow`

```js
{ type: "flow", heads: ["Outcome", "Reaction", "Result"], panel: "Outcome flow", color: "jobs",
  modes: [["loop", "Loop tenant"], ["batch", "Batch tenant"]], modeNotes: { batch: "…" }, mods: [ids],
  rows: [{ id, label, sub, text, mods, path: [[fromId, toId, mode?, "branch label"?]] }],
  mid:  [{ id, label, sub, row, file, text, mods }],
  end:  [{ id, label, row, color, text, mods }] }
```

- Each row is one input (one outcome, one route, one error code). Its `path` lists every edge it uses; an edge with a mode shows only in that mode.
- `mid` and `end` boxes go next to the rows they connect to. `row` (in row units, may be fractional) places one by hand.
- A click on any box lights every path through it.

### `chain`

```js
{ type: "chain", panel, start: "…", end: "All pass: …", endText, endMods, whenPrefix: "blocks when",
  toggles: [{ id, options: [[value, "Label"], …] }],
  steps: [{ id, name, file, when, text, mods,
            result: { r1: "Book again in 1 h", r2: "reason_code" },
            alt: [{ if: { toggleId: value }, r1, r2, note }] }] }
```

- The steps run in order and the first that stops the flow wins; the later ones are "not checked".
- `when` is the stop condition, a few words. `result` is what happens then. `alt` replaces the result (or only adds a `note`) when the toggles match.

## Checks

```sh
node ~/.config/ai/method/explore-codebase/templates/check.js <dir> --repo <repository root>
```

It loads the page in Node and fails on: a duplicate id; an unknown kind; a reference to a node that does not exist; a file path that does not exist (skip with `--no-files`); a map that does not build, has overlapping boxes, boxes outside the drawing, edges with a missing end, or text too long for a box; a section or tab that does not render; a lane title too long or an arrow label over a step; state labels that overlap or leave the drawing; flow boxes or branch labels that overlap; chain texts too long. It prints each problem once and exits with code 1.
