#!/usr/bin/env node
// Checks a system map before anyone opens it.
// Usage: node check.js <dir with index.html and data.js> [--repo <repo root>] [--no-files]
const fs = require("fs");
const path = require("path");

const argv = process.argv.slice(2);
const opt = name => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : null; };
const dir = argv.find((a, i) => !a.startsWith("--") && argv[i - 1] !== "--repo") || ".";
const repo = opt("--repo") || process.cwd();
const checkFiles = !argv.includes("--no-files");

const problems = new Map();
const warn = (area, msg) => { const k = `${area}: ${msg}`; problems.set(k, (problems.get(k) || 0) + 1); };

const el = () => ({ innerHTML: "", hidden: true, style: {}, dataset: {}, classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } },
  addEventListener() {}, setAttribute() {}, querySelector() { return null; }, querySelectorAll() { return []; }, getBoundingClientRect() { return { top: 100, bottom: 120, left: 0, right: 0 }; }, focus() {} });
const els = {};
global.window = global;
global.innerWidth = 1400; global.innerHeight = 900; global.scrollX = 0; global.scrollY = 0;
global.document = { querySelector: s => (els[s] = els[s] || el()), querySelectorAll: () => [], addEventListener() {} };
global.location = { hash: "" };
global.addEventListener = () => {};
global.scrollTo = () => {};
window.__ATLAS_TEST__ = {};

const html = fs.readFileSync(path.join(dir, "index.html"), "utf8");
const engine = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]).join("\n");
if (/__TITLE__/.test(html)) warn("page", "the <title> still says __TITLE__");
try { eval(fs.readFileSync(path.join(dir, "data.js"), "utf8")); } catch (e) { console.error("data.js does not run:", e.message); process.exit(2); }
try { eval(engine); } catch (e) { console.error("the page script does not run:", e.stack); process.exit(2); }
const T = window.__ATLAS_TEST__, A = T.A, byId = T.byId;

/* 1. ids and references */
const seen = new Set();
for (const n of A.nodes) { if (seen.has(n.id)) warn("nodes", `duplicate id ${n.id}`); seen.add(n.id); if (!A.kinds[n.kind]) warn("nodes", `${n.id} has kind ${n.kind}, which kinds does not define`); }
const need = (id, where) => { if (id && !byId.has(id)) warn("refs", `${where} points at ${id}, which is not a node`); };
const files = new Set();
function walk(o, key, where) {
  if (typeof o === "string") {
    for (const m of o.matchAll(/\[\[([\w.:-]+)/g)) need(m[1], where);
    if (key === "node" || key === "cronNode") need(o, where);
    if (key === "file") files.add(o);
    return;
  }
  if (Array.isArray(o)) {
    if (["ids", "mods", "rel", "center", "endMods"].includes(key)) o.forEach(x => typeof x === "string" && need(x, where));
    if (key === "cols" && o.every(Array.isArray)) o.forEach(c => c.forEach(x => need(typeof x === "string" ? x : x.node, where)));
    if (key === "chains") o.forEach(c => { need(c[0], where); need(c[1], where); });
    if (key === "from" || key === "to") o.forEach(x => need([].concat(x)[0], where));
    if (key === "chain") o.forEach(x => { if (typeof x === "string" && /^[a-z][\w-]*\.[\w.-]+$/.test(x) && !byId.has(x)) warn("refs", `${where}: "${x}" looks like a node id but is not one`); });
    o.forEach(x => walk(x, null, where));
    return;
  }
  if (o && typeof o === "object") for (const [k, v] of Object.entries(o)) walk(v, k, where === "data" && k === "nodes" ? "a node" : where);
}
walk(A.nodes, "nodes", "nodes");
walk(A.chains, "chains", "chains");
for (const [id, m] of Object.entries(A.maps)) walk(m, null, `map ${id}`);
for (const s of A.sections) walk(s, null, `section ${s.id}`);
for (const [k, v] of Object.entries(A.nodeMaps)) { need(k, "nodeMaps"); if (!A.maps[v]) warn("nodeMaps", `${k} opens map ${v}, which does not exist`); }
if (!A.maps.root) warn("maps", "there is no root map");

/* 2. file paths */
if (checkFiles) for (const f of files) if (!fs.existsSync(path.resolve(repo, f))) warn("files", `${f} does not exist under ${repo}`);

/* 3. maps */
const overlap = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
let mapCount = 0;
for (const id of Object.keys(A.maps)) {
  let M;
  try { M = T.getMap(id); T.drawMap(M); mapCount++; } catch (e) { warn(`map ${id}`, `does not build: ${e.message}`); continue; }
  const ids = new Set([...M.boxes.map(b => b.id), ...(M.zones || []).map(z => z.id)]);
  if (!M.boxes.length) warn(`map ${id}`, "has no boxes");
  for (const e of M.edges) if (!ids.has(e.from) || !ids.has(e.to)) warn(`map ${id}`, `edge ${e.from} → ${e.to} has a missing end`);
  for (let i = 0; i < M.boxes.length; i++) for (let j = i + 1; j < M.boxes.length; j++) if (overlap(M.boxes[i], M.boxes[j])) warn(`map ${id}`, `boxes ${M.boxes[i].id} and ${M.boxes[j].id} overlap`);
  for (const b of M.boxes) {
    if (b.x < 0 || b.y < 0 || b.x + b.w > M.w + 0.5 || b.y + b.h > M.h + 0.5) warn(`map ${id}`, `box ${b.id} is outside the drawing`);
    if (!M.curved) {
      if (b.label.length * 7.8 > b.w - 16) warn(`map ${id}`, `box ${b.id}: the label "${b.label}" is too long for its width`);
      (b.sub || "").split("\n").forEach(l => { if (l.length * 6.3 > b.w - 16) warn(`map ${id}`, `box ${b.id}: the line "${l}" is too long`); });
      const lines = (b.sub || "").split("\n").length;
      if (54 + 15 * (lines - 1) + 6 > b.h) warn(`map ${id}`, `box ${b.id}: ${lines} lines need more height than ${b.h}`);
    }
  }
  if (M.tour && M.curved) warn(`map ${id}`, "has a tour, but only a hand-placed map can have one");
  if (M.tour && !M.curved) M.tour.forEach((s, i) => {
    const where = `map ${id} tour step ${i + 1}`;
    if (!s.text) warn(where, "has no text");
    (s.on || []).forEach(x => { if (!ids.has(x)) warn(where, `lights ${x}, which is not a box or a zone of this map`); });
    (s.move || []).forEach(k => {
      const [a, b] = k.split(">");
      if (!M.edges.some(e => (e.from === a && e.to === b) || (e.from === b && e.to === a))) warn(where, `moves along ${k}, which is not an edge of this map`);
    });
    for (const [bid, sub] of Object.entries(s.sub || {})) {
      const b = M.boxes.find(x => x.id === bid);
      if (!b) { warn(where, `changes the sub of ${bid}, which is not a box of this map`); continue; }
      const lines = sub.split("\n");
      lines.forEach(l => { if (l.length * 6.3 > b.w - 16) warn(where, `box ${bid}: the line "${l}" is too long`); });
      if (54 + 15 * (lines.length - 1) + 6 > b.h) warn(where, `box ${bid}: ${lines.length} lines need more height than ${b.h}`);
    }
    try { T.drawMap(M, s); } catch (e) { warn(where, `does not draw: ${e.message}`); }
  });
}

/* 4. sections, and every tab of every tabs block */
const all = [];
const collect = bs => (bs || []).forEach(b => { all.push(b); if (b.type === "grid") collect(b.blocks); if (b.type === "tabs") b.tabs.forEach(t => collect(t.blocks)); });
for (const s of A.sections) {
  try { T.renderSection(s); } catch (e) { warn(`section ${s.id}`, `does not render: ${e.message}`); }
  collect(s.blocks);
}
for (const b of all.filter(b => b.type === "tabs")) for (const t of b.tabs) { T.st[b.id] = { tab: t.id }; try { T.renderBlock(b, b.id); } catch (e) { warn(`tab ${t.id}`, `does not render: ${e.message}`); } }

/* 5. the diagrams */
const rects = (svg, cls) => [...svg.matchAll(new RegExp(`<g class="${cls}[^"]*"[^>]*>\\s*(?:<title>[^<]*</title>)?\\s*(?:<text[^>]*>[^<]*</text>\\s*)?<rect x="([\\d.-]+)" y="([\\d.-]+)" width="([\\d.-]+)" height="([\\d.-]+)"`, "g"))].map(m => m.slice(1, 5).map(Number)).map(([x, y, w, h]) => ({ x, y, w, h }));
for (const b of all) {
  try {
    if (b.type === "lanes") {
      const lanes = b.lanes || A.lanes || {}, order = (b.order || A.laneOrder || Object.keys(lanes)).filter(l => b.steps.some(x => x.lane === l || x.from === l));
      b.steps.forEach((x, i) => { if (!lanes[x.lane]) warn(`lanes ${b.id}`, `step ${i + 1} uses lane ${x.lane}, which is not defined`); if (x.from && !lanes[x.from]) warn(`lanes ${b.id}`, `step ${i + 1} comes from lane ${x.from}, which is not defined`); });
      const BW = Math.min((1000 - 54) / order.length - 16, 176);
      b.steps.forEach((x, i) => { if (x.title.length * 6.6 > BW - 8) warn(`lanes ${b.id}`, `step ${i + 1}: the title "${x.title}" is too long`); });
      const svg = T.R.lanes(b, {}), msgs = rects(svg, "lmsg"), boxes = rects(svg, "lstep");
      for (const m of msgs) for (const s of boxes) if (overlap(m, s)) warn(`lanes ${b.id}`, "an arrow label covers a step box: shorten the msg or reorder the lanes");
    }
    if (b.type === "states") for (const m of b.machines) {
      const svg = T.fsmHtml(m, null, b.id), lbs = rects(svg, "tr lb"), sts = rects(svg, "st");
      for (let i = 0; i < lbs.length; i++) for (let j = i + 1; j < lbs.length; j++) if (overlap(lbs[i], lbs[j])) warn(`states ${m.id}`, "two arrow labels overlap: move one with lp or ctrl");
      for (const l of lbs) for (const s of sts) if (overlap(l, s)) warn(`states ${m.id}`, "an arrow label covers a state: widen the gap or use lp");
      for (const r of [...sts, ...lbs]) if (r.x < 0 || r.y < 0 || r.x + r.w > m.w || r.y + r.h > m.h) warn(`states ${m.id}`, "a state or label is outside the drawing: grow w or h");
      const ids = new Set(m.states.map(s => s.id));
      m.trans.forEach((t, i) => { if (t.from !== "start" && !ids.has(t.from)) warn(`states ${m.id}`, `transition ${i} starts at ${t.from}, which is not a state`); if (!ids.has(t.to)) warn(`states ${m.id}`, `transition ${i} ends at ${t.to}, which is not a state`); });
    }
    if (b.type === "flow") {
      const modes = (b.modes || []).map(x => x[0]), sels = [null, ...b.rows, ...b.mid, ...b.end].map(x => x && x.id), ids = new Set(sels);
      b.rows.forEach(r => r.path.forEach(e => { if (!ids.has(e[0]) || !ids.has(e[1])) warn(`flow ${b.id}`, `row ${r.id} has an edge ${e[0]} → ${e[1]} with a missing end`); }));
      b.rows.forEach(r => { if (r.label.length * 6.9 + (r.sub ? r.sub.length * 5.7 + 12 : 0) > 310) warn(`flow ${b.id}`, `row ${r.id}: label and sub are too long`); });
      for (const mode of modes.length ? modes : [null]) for (const sel of sels) {
        const svg = T.R.flow(b, { mode, sel }), bs = rects(svg, "fn"), ls = rects(svg, "elab");
        for (let i = 0; i < bs.length; i++) for (let j = i + 1; j < bs.length; j++) if (overlap(bs[i], bs[j])) { warn(`flow ${b.id}`, "two boxes overlap: change a row value"); break; }
        for (const l of ls) for (const x of bs) if (overlap(l, x)) warn(`flow ${b.id}`, `with ${sel} selected, a branch label covers a box: shorten it`);
      }
    }
    if (b.type === "chain") {
      const prefix = b.whenPrefix ?? "blocks when";
      b.steps.forEach(g => {
        if ((prefix + " " + g.when).length * 5.8 > 296) warn(`chain ${b.id}`, `${g.name}: "when" is too long`);
        for (const r of [g.result, ...(g.alt || [])]) { if (r.r1 && r.r1.length * 7 > 386) warn(`chain ${b.id}`, `${g.name}: r1 is too long`); if (r.r2 && r.r2.length * 6.6 > 386) warn(`chain ${b.id}`, `${g.name}: r2 is too long`); }
      });
      const combos = (b.toggles || []).reduce((acc, t) => acc.flatMap(c => t.options.map(([v]) => ({ ...c, ["t:" + t.id]: v }))), [{}]);
      for (const c of combos) for (const sel of [null, "end", ...b.steps.map(g => g.id)]) T.R.chain(b, { ...c, sel });
    }
  } catch (e) { warn(`${b.type} ${b.id}`, `does not render: ${e.message}`); }
}

const counts = Object.entries(all.reduce((a, b) => ((a[b.type] = (a[b.type] || 0) + 1), a), {})).map(([k, v]) => `${v} ${k}`).join(", ");
console.log(`nodes ${A.nodes.length} · maps ${mapCount} · sections ${A.sections.length} · blocks: ${counts}${checkFiles ? ` · files ${files.size}` : ""}`);
if (problems.size) { console.log(`\n${problems.size} problem(s):`); for (const [p, n] of problems) console.log("  - " + p + (n > 1 ? ` (${n} times)` : "")); process.exit(1); }
console.log("no problems");
