"""A feature: the work that one proposal defines, its goals and its stories, with the state
of each derived from the plans and from git. The command clerk-feature says how.
"""

import re
import shutil
from pathlib import Path

from clerk.base.lib import ClerkError, git_ok, gitout
from clerk.domain.delivery import (Feature, FeatureError, files_of_unmerged_deliverables, plans_index,
                                   plans_of, state_from_plans)
from clerk.procedures.story import stories

PROPOSAL_DIRS = ("docs/proposals", ".scratches/propose-feature")
STORIES_DIRS = ("user-stories", ".scratches/write-user-story", ".scratches/deliver-feature")
TITLE = re.compile(r"^#\s+(.+?)\s*$")
STORY_HEADING = re.compile(r"^###\s+([A-Z][A-Z0-9]*-\d+):\s*(.+?)\s*$")
SECTION_END = re.compile(r"^#{1,3}\s")
FIELD = re.compile(r"^\*\*(Ticket|Depends on|Goals|Proposal):\*\*\s*(.*?)\s*$")
PROPOSAL_LINE = re.compile(r"^\*\*Proposal:\*\*.*$", re.M)
TICKET = re.compile(r"[A-Z][A-Z0-9]*-\d+")
STORY_REF = re.compile(r"(?:(?<![\w./-])([a-z0-9][a-z0-9._-]*)/)?(?<![\w-])([A-Z][A-Z0-9]*-\d+)")
GOAL_REF = re.compile(r"\bG\d+\b")
GOAL_LINE = re.compile(r"^\s*(?:[-*+]\s+)?\*\*(G\d+):\*\*\s*(.*)$")
LIST_ITEM = re.compile(r"^\s*(?:[-*+]|\d+\.)\s")
GOAL_DECISION = re.compile(r"\s*\((deferred|moved to\s+`?([^`()\s]+)`?)\)\s*$")
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
STARTED = {"in-progress", "scaffolded"}
DEFAULT_LIMIT = 2


def rel(path, root):
    p = Path(path).resolve()
    try:
        return str(p.relative_to(Path(root).resolve()))
    except ValueError:
        return str(p)


def in_completed(path):
    return "completed" in Path(path).parts[:-1]


def read(path):
    try:
        return Path(path).read_text()
    except OSError as e:
        raise FeatureError(f"cannot read {path}: {e.strerror}")


def lines_outside_fences(text):
    fenced = False
    for line in text.splitlines():
        if line.lstrip().startswith("```"):
            fenced = not fenced
            continue
        if not fenced:
            yield line


def title_of(text):
    return next((m[1] for m in map(TITLE.match, lines_outside_fences(text)) if m), None)


def has_goals(path):
    return any(GOAL_LINE.match(line) for line in lines_outside_fences(read(path)))


def has_stories(path):
    return any(STORY_HEADING.match(line) for line in lines_outside_fences(read(path)))


def read_goals(path, root):
    """The `**G<n>:**` lines of a proposal. A goal goes on over the indented lines under it,
    as a Markdown list item does, and its decision is the bracket at its end."""
    goals, current = [], None
    for line in lines_outside_fences(read(path)):
        m = GOAL_LINE.match(line)
        if m:
            current = {"id": m[1], "text": m[2].strip()}
            goals.append(current)
        elif current and line.strip() and line[:1].isspace() and not LIST_ITEM.match(line):
            current["text"] += " " + line.strip()
        else:
            current = None
    for g in goals:
        d = GOAL_DECISION.search(g["text"])
        g["decision"] = None if not d else "deferred" if d[1] == "deferred" else "moved"
        g["moved_to"] = d[2] if d else None
        if d:
            g["text"] = g["text"][:d.start()].rstrip()
    ids = [g["id"] for g in goals]
    repeated = sorted({i for i in ids if ids.count(i) > 1}, key=lambda i: int(i[1:]))
    if repeated:
        raise FeatureError(f"{rel(path, root)} names {', '.join(repeated)} more than once")
    return goals


def proposal_path(value, stories_path, root):
    """The path that a **Proposal:** line names: from the repo root, else from the folder of
    the stories file, the way a Markdown link reads."""
    link = LINK.search(value)
    target = (link[1] if link else value).strip().strip("`").split("#", 1)[0].strip()
    if not target:
        return None
    for base in (Path(root), Path(stories_path).parent):
        if (base / target).is_file():
            return rel(base / target, root)
    return rel(Path(root) / target, root)


def read_stories_file(path, root):
    """A stories file as it is written: its title, the proposal it names and its stories.
    The key of a story is the name of its file and its ID, so that two files of one feature
    can each hold a US-001."""
    stem = Path(path).stem
    doc = {"path": rel(path, root), "title": None, "proposal": None, "stories": []}
    current = None
    for line in lines_outside_fences(read(path)):
        title = TITLE.match(line)
        if title and doc["title"] is None:
            doc["title"] = title[1]
            continue
        heading = STORY_HEADING.match(line)
        if heading:
            current = {"id": heading[1], "key": f"{stem}/{heading[1]}", "title": heading[2], "ticket": None,
                       "depends_on": [], "goals": [], "stories_file": doc["path"]}
            doc["stories"].append(current)
            continue
        if SECTION_END.match(line):
            current = None
            continue
        field = FIELD.match(line)
        if not field:
            continue
        name, value = field[1], field[2]
        if name == "Proposal":
            if current is None and doc["proposal"] is None:
                doc["proposal"] = proposal_path(value, path, root)
        elif current is None:
            continue
        elif name == "Ticket":
            ids = TICKET.findall(value)
            current["ticket"] = ids[0] if ids else None
        elif name == "Depends on":
            current["depends_on"] = [f"{m[1] or stem}/{m[2]}" for m in STORY_REF.finditer(value)]
        else:
            current["goals"] = GOAL_REF.findall(value)
    return doc


def markdown_under(root, dirs):
    for d in dirs:
        base = Path(root) / d
        if base.is_dir():
            yield from sorted(p for p in base.rglob("*.md") if p.is_file())


def catalog(root, extra=()):
    """{feature: its proposal and its stories files} for each feature that the files of the
    repo define. A feature is named by its proposal, or by its stories file when that file
    names no proposal."""
    features, seen = {}, set()
    for p in [*markdown_under(root, STORIES_DIRS), *extra]:
        key = rel(p, root)
        if key in seen or not has_stories(p):
            continue
        seen.add(key)
        doc = read_stories_file(p, root)
        name = doc["proposal"] or doc["path"]
        features.setdefault(name, {"feature": name, "proposal": doc["proposal"], "stories_files": []})
        features[name]["stories_files"].append(doc)
    for p in [*markdown_under(root, PROPOSAL_DIRS), *extra]:
        key = rel(p, root)
        if key not in features and key not in seen and has_goals(p):
            features[key] = {"feature": key, "proposal": key, "stories_files": []}
    return features


def feature_named(arg, root):
    path = Path(arg).resolve()
    if not path.is_file():
        raise ClerkError(f"{arg} not found")
    features = catalog(root, [path])
    key = rel(path, root)
    if key in features:
        return features[key]
    for f in features.values():
        if any(d["path"] == key for d in f["stories_files"]):
            return f
    raise ClerkError(f"{arg} is neither a proposal with **G1:** goal lines nor a stories file with '### US-001: Title' headings")


def ticket_pattern(tickets):
    return rf"(^|[^A-Z0-9-])({'|'.join(re.escape(t) for t in tickets)})([^0-9]|$)"


def tickets_in_history(ref, tickets):
    """{ticket: number of commits on ref whose message names it}."""
    if not tickets:
        return {}
    log = gitout("log", ref, "-E", f"--grep={ticket_pattern(tickets)}", "--format=%B%x1e") or ""
    found = {t: 0 for t in tickets}
    for message in log.split("\x1e"):
        for t in {m[2] for m in re.finditer(ticket_pattern(tickets), message, re.M)}:
            found[t] += 1
    return found


def ticket_branch(ref, ticket):
    """(branch, unmerged commits) for a local branch named after the ticket, the way a
    tracker names one: `age-967` or `age-967-<title>`."""
    prefix = ticket.lower()
    for name in (gitout("for-each-ref", "--format=%(refname:short)", "refs/heads") or "").splitlines():
        if name != prefix and not name.startswith(prefix + "-"):
            continue
        cherry = gitout("cherry", ref, name) or ""
        unmerged = sum(1 for line in cherry.splitlines() if line.startswith("+"))
        if unmerged:
            return name, unmerged
    return None, 0


def state_without_plan(story, blocked_by, ref, history):
    ticket = story["ticket"]
    if ticket:
        branch, unmerged = ticket_branch(ref, ticket)
        if branch:
            return "in-progress", f"branch {branch} has {unmerged} commits that are not on {ref}, and no plan names {ticket}"
        if history.get(ticket):
            return "merged", f"commits on {ref} that name {ticket}: {history[ticket]}, and no plan names it"
    if in_completed(story["stories_file"]):
        return "merged", f"{story['stories_file']} is archived, and no plan names {ticket or story['key']}"
    if blocked_by:
        return "blocked", f"{', '.join(blocked_by)} not merged"
    return "ready", f"no plan names {ticket or story['key']}"


def derive_stories(stories, plans, ref):
    index = plans_index(plans)
    history = tickets_in_history(ref, [s["ticket"] for s in stories if s["ticket"] and not plans_of(s, index)])
    feature = Feature(stories)
    unblocks = feature.unblocks()
    steps = feature.steps()
    waiting = feature.dependents()
    by_key = {}
    for s in feature.in_order():
        blocked_by = [d for d in s["depends_on"] if by_key[d]["state"] != "merged"]
        mine = plans_of(s, index)
        if mine:
            state, evidence = state_from_plans(mine, blocked_by)
        else:
            state, evidence = state_without_plan(s, blocked_by, ref, history)
        by_key[s["key"]] = {
            **s,
            "blocked_by": blocked_by,
            "unblocks": unblocks[s["key"]],
            "dependents": waiting[s["key"]],
            "step": steps[s["key"]][0],
            "critical": steps[s["key"]][1],
            "state": state,
            "evidence": evidence,
            "plans": [p["plan"] for p in mine],
            "deliverables": [{"plan": p["plan"], "story_slug": p["story_slug"], **d} for p in mine for d in p["deliverables"]],
            "files": files_of_unmerged_deliverables(mine),
        }
    return [by_key[s["key"]] for s in stories]


def derive(f, root, plans, ref):
    proposal = f["proposal"]
    goals = []
    if proposal and not (Path(root) / proposal).is_file():
        named_by = ", ".join(d["path"] for d in f["stories_files"])
        raise FeatureError(f"{named_by} names {proposal}, and that file does not exist")
    if proposal:
        goals = read_goals(Path(root) / proposal, root)
    stories = [s for d in f["stories_files"] for s in d["stories"]]
    Feature(stories, goals).check(f)
    stories = derive_stories(stories, plans, ref)
    goals = Feature(stories, goals).goal_states()
    outside = [s["key"] for s in stories if goals and not s["goals"]]
    state, evidence = Feature(stories, goals).state(f, outside)
    title = title_of(read(Path(root) / proposal)) if proposal else None
    return {
        "feature": f["feature"],
        "proposal": proposal,
        "title": title or next((d["title"] for d in f["stories_files"] if d["title"]), f["feature"]),
        "state": state,
        "evidence": evidence,
        "archived": in_completed(f["feature"]),
        "stories_files": [d["path"] for d in f["stories_files"]],
        "default_branch": ref,
        "goals": goals,
        "outside": outside,
        "stories": stories,
        "running": [f"{p['story_slug'] or p['plan']}/{d['id']}" for p in plans if not p["run"]
                    for d in p["deliverables"] if d["state"] in STARTED],
    }


def refused_summary(f, message):
    return {"feature": f["feature"], "proposal": f["proposal"], "title": f["feature"], "state": "refused",
            "evidence": message, "archived": in_completed(f["feature"]),
            "stories_files": [d["path"] for d in f["stories_files"]],
            "stories_total": 0, "stories_merged": 0, "goals_total": 0, "goals_done": 0,
            "story_keys": [], "story_tickets": []}


def every_plan(no_fetch, with_tasks=False):
    """Every plan and every breakdown that no plan holds, live and archived, from `clerk
    story`: an archived one is how a story with no ticket reads as merged."""
    return stories(breakdowns=True, archived=True, no_fetch=no_fetch, warn=False, with_tasks=with_tasks)


def archive_target(path):
    p = Path(path)
    return p.parent / "completed" / p.name


def archive(f, root, feature):
    if feature["state"] != "merged":
        raise ClerkError(f"not archived, because the feature is {feature['state']}: {feature['evidence']}")
    named = ([f["proposal"]] if f["proposal"] else []) + [d["path"] for d in f["stories_files"]]
    moves = [(Path(root) / p, archive_target(Path(root) / p)) for p in named if not in_completed(p)]
    if not moves:
        raise ClerkError(f"{f['feature']} and its stories files are archived already")
    clash = next((dst for _, dst in moves if dst.exists()), None)
    if clash:
        raise ClerkError(f"not archived, because {rel(clash, root)} exists already")
    listed = gitout("ls-files", "-z", "--", *(str(src) for src, _ in moves), cwd=root) or ""
    tracked = {(Path(root) / name).resolve() for name in listed.split("\0") if name}
    committed = []
    for src, dst in moves:
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.resolve() in tracked:
            if not git_ok("mv", str(src), str(dst), cwd=root):
                raise ClerkError(f"could not move {rel(src, root)}")
            committed += [str(src), str(dst)]
        else:
            shutil.move(str(src), str(dst))
    moved = {rel(src, root): rel(dst, root) for src, dst in moves}
    proposal = moved.get(f["proposal"], f["proposal"])
    stories_files = [moved.get(d["path"], d["path"]) for d in f["stories_files"]]
    if proposal:
        for path in stories_files:
            text = (Path(root) / path).read_text()
            (Path(root) / path).write_text(PROPOSAL_LINE.sub(f"**Proposal:** `{proposal}`", text, count=1))
    if committed and not git_ok("commit", "-qm", f"Archive feature: {feature['title']}", "--", *committed, cwd=root):
        raise ClerkError("the archive commit failed")
    return {"feature": proposal or stories_files[0], "archived": sorted(moved.values())}


def summaries(root, ref, no_fetch=False, archived=False):
    """One summary for each feature of the repository, and for a feature that a check
    refuses, a summary that says why."""
    features = catalog(root)
    plans = every_plan(no_fetch)
    out = []
    for name in sorted(features):
        f = features[name]
        if in_completed(name) and not archived:
            continue
        try:
            out.append(Feature.of(derive(f, root, plans, ref)).summary())
        except FeatureError as e:
            out.append(refused_summary(f, str(e)))
    return out


def next_actions(feature, limit):
    """What to plan, approve and start next, within the limit on runs at the same time."""
    return Feature.of(feature).next_actions(limit)

