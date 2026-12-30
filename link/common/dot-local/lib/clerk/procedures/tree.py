"""The work of a repository as one tree: its features, their stories, the deliverables of each
story and the tasks of each deliverable, and the work that no feature holds."""

from pathlib import Path

from clerk.base.lib import ClerkError
from clerk.base.repo import repo
from clerk.domain.delivery import FeatureError, state_from_plans
from clerk.procedures.feature import catalog, derive, every_plan, refused_summary
from clerk.procedures.story import compare_ref


def is_plan(path):
    return Path(path).name in ("plan.yaml", "plan.yml")


def without_archived_copies(deliverables):
    """A landed deliverable is in its plan, and again as its breakdown in tasks/completed/."""
    planned = {d["id"] for d in deliverables if is_plan(d["plan"])}
    return [d for d in deliverables if is_plan(d["plan"]) or d["id"] not in planned]


def without_feature(plan):
    """A story that no stories file names, or a run that no plan holds: it has one
    deliverable, and the state of that deliverable."""
    if is_plan(plan["plan"]):
        state, evidence = state_from_plans([plan], [])
        return {**plan, "planned": True, "state": state, "evidence": evidence}
    run = plan["deliverables"][0]
    return {**plan, "planned": False, "state": run["state"], "evidence": run["evidence"]}


def feature_of(f, root, plans, ref):
    try:
        feature = derive(f, root, plans, ref)
    except FeatureError as e:
        return {**refused_summary(f, str(e)), "goals": [], "stories": []}
    stories = [{**s, "deliverables": without_archived_copies(s["deliverables"])} for s in feature["stories"]]
    return {**feature, "stories": stories}


def tree(no_fetch):
    r = repo()
    root = r.work_tree
    if not root:
        raise ClerkError("not inside a git repository")
    ref = compare_ref(r.default_branch, no_fetch=True)
    plans = every_plan(no_fetch, with_tasks=True)
    found = catalog(root)
    features = [feature_of(found[name], root, plans, ref) for name in sorted(found)]
    held = {path for f in features for s in f["stories"] for path in s.get("plans") or []}
    return {
        "root": r.repo_root,
        "default_branch": r.default_branch,
        "features": features,
        "without_feature": [without_feature(p) for p in plans if p["plan"] not in held and p["deliverables"]],
    }
