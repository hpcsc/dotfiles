"""The delivery of a feature: its stories with their dependencies and goals, the plans of the
stories, and the deliverables of each plan. The states here come from the records that the
procedures read from files and git; nothing here reads them itself."""

from clerk.base.lib import ClerkError

IN_FLIGHT = {"planned", "approved", "in-progress", "awaiting-merge"}
ADVANCE = ["blocked", "ready", "planned", "approved", "in-progress", "awaiting-merge", "merged"]
CLOSED = {"merged", "moved", "deferred"}
OVER = {"merged", "stopped"}


class FeatureError(ClerkError):
    """A feature that clerk cannot read, or whose files a check refuses."""


def _plural(names, one, many):
    return f"{', '.join(names)} {one if len(names) == 1 else many}"


def count_states(deliverables):
    counts = {}
    for d in deliverables:
        counts[d["state"]] = counts.get(d["state"], 0) + 1
    return ", ".join(f"{n} {state}" for state, n in sorted(counts.items()))


def state_from_plans(plans, blocked_by):
    every = [d for p in plans for d in p["deliverables"]]
    deliverables = [d for d in every if d["state"] not in ("deferred", "stopped")]
    deferred = sum(1 for d in every if d["state"] == "deferred")
    states = {d["state"] for d in deliverables}
    if deliverables and states == {"merged"}:
        merged = f"every deliverable is merged ({len(deliverables)})"
        return "merged", f"{merged}, except {deferred} deferred" if deferred else merged
    if deliverables and states <= {"merged", "awaiting-merge"}:
        return "awaiting-merge", count_states(every)
    if states - {"ready", "blocked"}:
        return "in-progress", count_states(every)
    if blocked_by:
        return "blocked", f"{', '.join(blocked_by)} not merged"
    unapproved = [p["plan"] for p in plans if not p.get("approved")]
    if unapproved:
        return "planned", f"no approved: line in {', '.join(unapproved)}"
    return "approved", f"approved on {', '.join(sorted({str(p['approved']) for p in plans}))}"


def plans_index(plans):
    by_ticket, by_story = {}, {}
    for p in plans:
        if p["deliverables"] and all(d["state"] == "stopped" for d in p["deliverables"]):
            continue
        if p.get("ticket"):
            by_ticket.setdefault(p["ticket"], []).append(p)
        if p.get("story_id"):
            by_story.setdefault(p["story_id"], []).append(p)
    return by_ticket, by_story


def plans_of(story, index):
    by_ticket, by_story = index
    found = (by_ticket.get(story["ticket"], []) if story["ticket"] else []) + by_story.get(story["key"], [])
    unique = {}
    for p in found:
        unique.setdefault(p["plan"], p)
    return list(unique.values())


def files_of_unmerged_deliverables(plans):
    return sorted({f for p in plans for d in p["deliverables"] if d["state"] != "merged"
                   for f in d.get("affected_files") or []})


class Feature:
    """The work that one proposal defines: its stories in their dependency order, and its
    goals. Built from the stories, and from the derived record once each story has a state."""

    def __init__(self, stories, goals=(), record=None):
        self.stories = stories
        self.goals = list(goals)
        self.record = record

    @classmethod
    def of(cls, record):
        return cls(record["stories"], record["goals"], record)

    def cycle(self):
        stories = self.stories
        deps = {s["key"]: s["depends_on"] for s in stories}
        state = {}

        def visit(node, trail):
            state[node] = "open"
            for dep in deps[node]:
                if state.get(dep) == "open":
                    return trail[trail.index(dep):] + [dep]
                if dep not in state:
                    found = visit(dep, trail + [dep])
                    if found:
                        return found
            state[node] = "closed"
            return None

        for node in deps:
            if node not in state:
                found = visit(node, [node])
                if found:
                    return found
        return None

    def check(self, f):
        stories, goals = self.stories, self.goals
        name = f["feature"]
        keys = [s["key"] for s in stories]
        repeated = sorted({k for k in keys if keys.count(k) > 1})
        if repeated:
            raise FeatureError(f"{name} names {', '.join(repeated)} more than once")
        tickets = [s["ticket"] for s in stories if s["ticket"]]
        shared = sorted({t for t in tickets if tickets.count(t) > 1})
        if shared:
            raise FeatureError(f"{name} gives {', '.join(shared)} to more than one story")
        unknown = [f"{s['key']} -> {d}" for s in stories for d in s["depends_on"] if d not in keys]
        if unknown:
            raise FeatureError(f"{name} has stories that depend on stories it does not hold: {', '.join(unknown)}")
        cycle = self.cycle()
        if cycle:
            raise FeatureError(f"{name} has a dependency cycle: {' -> '.join(cycle)}")
        ids = {g["id"] for g in goals}
        for s in stories:
            missing = [g for g in s["goals"] if g not in ids]
            if missing and not f["proposal"]:
                raise FeatureError(f"{s['key']} names {', '.join(missing)}, and {s['stories_file']} names no proposal")
            if missing:
                raise FeatureError(f"{s['key']} names {', '.join(missing)}, and {f['proposal']} has no such goal")

    def dependents(self):
        stories = self.stories
        waiting = {s["key"]: [] for s in stories}
        for s in stories:
            for dep in s["depends_on"]:
                waiting[dep].append(s["key"])
        return waiting

    def unblocks(self):
        """For each story, how many stories wait on it, directly or through another story."""
        waiting = self.dependents()

        def reach(node, seen):
            for nxt in waiting[node]:
                if nxt not in seen:
                    seen.add(nxt)
                    reach(nxt, seen)
            return seen

        return {node: len(reach(node, set())) for node in waiting}

    def in_order(self):
        stories = self.stories
        by_key = {s["key"]: s for s in stories}
        done, order = set(), []

        def visit(story):
            if story["key"] in done:
                return
            done.add(story["key"])
            for dep in story["depends_on"]:
                visit(by_key[dep])
            order.append(story)

        for s in stories:
            visit(s)
        return order

    def steps(self):
        """{key: (step, critical)}. A story's step is one more than the step of its deepest
        dependency, and a story is critical when it is on a longest chain."""
        order = self.in_order()
        waiting = self.dependents()
        step, height = {}, {}
        for s in order:
            step[s["key"]] = 1 + max((step[d] for d in s["depends_on"]), default=0)
        for s in reversed(order):
            height[s["key"]] = 1 + max((height[w] for w in waiting[s["key"]]), default=0)
        longest = max(step.values(), default=0)
        return {k: (step[k], step[k] + height[k] - 1 == longest) for k in step}

    def shared_files(self):
        stories = self.stories
        active = [s for s in stories if s["state"] in IN_FLIGHT and s["files"]]
        overlaps = []
        for i, a in enumerate(active):
            for b in active[i + 1:]:
                shared = sorted(set(a["files"]) & set(b["files"]))
                if shared:
                    overlaps.append({"stories": [a["key"], b["key"]], "files": shared})
        return overlaps

    def goal_states(self):
        goals, stories = self.goals, self.stories
        state_of = {s["key"]: s["state"] for s in stories}
        derived = []
        for g in goals:
            serving = [s["key"] for s in stories if g["id"] in s["goals"]]
            if g["decision"]:
                state = g["decision"]
            elif not serving:
                state = "no-story"
            else:
                state = min((state_of[k] for k in serving), key=ADVANCE.index)
            derived.append({"id": g["id"], "text": g["text"], "state": state, "stories": serving, "moved_to": g["moved_to"]})
        return derived

    def state(self, f, outside):
        stories, goals = self.stories, self.goals
        merged = sum(1 for s in stories if s["state"] == "merged")
        no_story = [g["id"] for g in goals if g["state"] == "no-story"]
        parts = [f"{merged}/{len(stories)} stories merged"] if stories else [f"no stories file names {f['proposal']}"]
        if goals:
            parts.append(f"{sum(1 for g in goals if g['state'] in CLOSED)}/{len(goals)} goals done")
        if no_story and stories:
            parts.append(_plural(no_story, "has no story", "have no story"))
        if outside:
            parts.append(_plural(outside, "serves no goal", "serve no goal"))
        evidence = "; ".join(parts)
        if not stories:
            return "proposed", evidence
        if merged == len(stories) and all(g["state"] in CLOSED for g in goals):
            return "merged", evidence
        if all(s["state"] in ("ready", "blocked") for s in stories):
            return "ready", evidence
        return "in-progress", evidence

    def summary(self):
        feature = self.record
        return {
            **{k: feature[k] for k in ("feature", "proposal", "title", "state", "evidence", "archived", "stories_files")},
            "stories_total": len(feature["stories"]),
            "stories_merged": sum(1 for s in feature["stories"] if s["state"] == "merged"),
            "goals_total": len(feature["goals"]),
            "goals_done": sum(1 for g in feature["goals"] if g["state"] in CLOSED),
            "story_keys": [s["key"] for s in feature["stories"]],
            "story_tickets": [s["ticket"] for s in feature["stories"] if s["ticket"]],
        }

    def next_actions(self, limit):
        stories, feature = self.stories, self.record
        stories = feature["stories"]
        position = {s["key"]: i for i, s in enumerate(stories)}
        by_priority = sorted(stories, key=lambda s: (-s["unblocks"], position[s["key"]]))
        budget = max(0, limit - len(feature["running"]))

        def brief(s):
            return {"id": s["id"], "key": s["key"], "ticket": s["ticket"], "title": s["title"],
                    "stories_file": s["stories_file"], "unblocks": s["unblocks"]}

        start, left = [], budget
        for s in by_priority:
            if s["blocked_by"] or s["state"] not in ("approved", "in-progress") or not left:
                continue
            for plan in s["plans"]:
                ready = [d["id"] for d in s["deliverables"] if d["plan"] == plan and d["state"] == "ready"][:left]
                if ready:
                    start.append({**brief(s), "plan": plan, "deliverables": ready})
                    left -= len(ready)
        return {
            "limit": limit,
            "running": feature["running"],
            "budget": budget,
            "plan": [brief(s) for s in by_priority if s["state"] == "ready"],
            "approve": [{**brief(s), "plans": s["plans"]} for s in by_priority if s["state"] == "planned"],
            "start": start,
            "shared_files": self.shared_files(),
        }


class Deliverable:
    """A part of a story that lands on its own, on its own branch, as `clerk story` describes it."""

    def __init__(self, record):
        self.record = record

    def merge_evidence(self):
        """Why the deliverable counts as merged, or None when it does not. A branch deleted after
        merging leaves nothing to compare, so its task record answers for it."""
        d = self.record
        landed_by_pr = d.pop("landed_by_pr", False)
        finished = d["total"] > 0 and d["done"] >= d["total"]
        if not d["branch_exists"] and d.get("run_finished"):
            return f"the run finished, and branch {d['branch']} is gone"
        if not d["branch_exists"]:
            return f"branch {d['branch']} is gone and the task record reports {d['done']}/{d['total']}" if finished else None
        if d["ahead"] == 0:
            return "branch carries no commit the default branch lacks" if finished else None
        if d["unmerged_commits"] == 0:
            return "every commit on the branch is patch-present in the default branch"
        if landed_by_pr:
            return f"PR #{d['pr']['number']} is merged on GitHub"
        return None

    def pr_base(self, by_id, default_branch):
        """A stacked deliverable targets its prerequisite's branch — but only while that
        prerequisite is still unmerged. Once it lands, its branch is the mainline plus
        nothing, and a PR still pointing at it shows an empty or misleading diff. That is
        the retarget every stack needs and nobody remembers to do."""
        d = self.record
        base = d.get("base") or ""
        prereq = by_id.get(base)
        if prereq is None:
            return default_branch, None
        if prereq.get("merged"):
            return default_branch, f"{base} has merged"
        if not prereq.get("branch_exists"):
            return default_branch, f"{base} has no branch yet"
        return prereq.get("branch_alias") or prereq["branch"], None


def settle(deliverables):
    """Merged first, because it decides what unblocks everything else."""
    for d in deliverables:
        d["evidence"] = Deliverable(d).merge_evidence()
        d["merged"] = d["evidence"] is not None

    landed = {d["id"] for d in deliverables if d["merged"]}
    for d in deliverables:
        blocked = [dep for dep in d["depends_on"] if dep not in landed]
        d["blocked_by"] = blocked
        deferred, run_finished = d.pop("deferred"), d.pop("run_finished", None)
        if d["merged"]:
            d["state"] = "merged"
        elif run_finished is not None and not d["branch_exists"]:
            d["state"], d["evidence"] = "stopped", f"the run did not finish, and branch {d['branch']} is gone"
        elif run_finished is not None:
            d["state"] = "awaiting-merge" if run_finished else "in-progress"
        elif deferred:
            d["state"] = "deferred"
        elif d["total"] > 0 and d["done"] >= d["total"]:
            d["state"] = "awaiting-merge"
        elif d["done"] > 0 or d["ahead"] > 0:
            d["state"] = "in-progress"
        elif blocked:
            d["state"] = "blocked"
        elif d["worktree"] is not None:
            d["state"] = "scaffolded"
        else:
            d["state"] = "ready"
    return deliverables


def order(deliverables):
    """Dependency order, so a PR is never opened before the branch it targets exists on
    the remote. Ties break on wave then id, which keeps the printed stack stable between
    runs. A cycle cannot be ordered; plan.yaml is validated acyclic, so treat one as a
    corrupt plan rather than silently emitting a partial stack."""
    by_id = {d["id"]: d for d in deliverables}
    done, out = set(), []
    remaining = sorted(deliverables, key=lambda d: (d.get("wave", 1), d["id"]))
    while remaining:
        ready = [d for d in remaining if all(x in done or x not in by_id for x in d["depends_on"])]
        if not ready:
            raise ClerkError("dependency cycle among " + ", ".join(d["id"] for d in remaining))
        for d in ready:
            out.append(d)
            done.add(d["id"])
        remaining = [d for d in remaining if d["id"] not in done]
    return out
