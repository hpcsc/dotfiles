import json
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache
from pathlib import Path

from clerk.domain.delivery import OVER, settle
from clerk.domain.breakdown import Breakdown
from clerk.base.lib import ClerkError, git, git_ok, gitout, worktree_for
from clerk.base.repo import archive_path, breakdown_paths, find_archived, ledger_read, repo, resolve_tasks_arg, run_section

GITHUB_REMOTE = re.compile(r"github\.com[:/](?P<owner>[^/]+)/(?P<name>[^/]+?)(?:\.git)?/?$")
PR_FIELDS = (
    "number state isDraft headRefOid reviewDecision url "
    "commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }"
)
REVIEWS = {"APPROVED": "approved", "CHANGES_REQUESTED": "changes-requested", "REVIEW_REQUIRED": "review-required"}
CHECKS = {"SUCCESS": "pass", "FAILURE": "fail", "ERROR": "fail", "PENDING": "pending", "EXPECTED": "pending"}


@lru_cache(maxsize=None)
def commit_of(ref):
    return gitout("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}") or None


def fetch(default_branch):
    """False when origin did not answer. True when there is no origin to ask."""
    if not git_ok("remote", "get-url", "origin"):
        return True
    try:
        p = git("fetch", "--quiet", "origin", default_branch, timeout=30, env={"GIT_TERMINAL_PROMPT": "0"})
    except subprocess.TimeoutExpired:
        return False
    return p.returncode == 0


def local_branches():
    return [ref.removeprefix("refs/heads/") for ref in (gitout("for-each-ref", "--format=%(refname)", "refs/heads") or "").splitlines()]


def find_plans(tasks_home, archived=False):
    """Every plan under tasks/ that has not been archived, unless asked for those too.
    Archived ones are still plans; they describe work that is over, and listing them by
    default would bury the live ones."""
    root = Path(tasks_home) / "tasks"
    found = []
    for path in sorted(root.rglob("*")):
        if path.name not in ("plan.yaml", "plan.yml") or not path.is_file():
            continue
        if not archived and "completed" in path.parts:
            continue
        found.append(str(path))
    return found


def breakdowns_without_plan(tasks_home, plans, archived=False):
    """Each breakdown with its task record that no plan holds, as decompose-to-tasks writes
    it. A plan holds every file in its folder, and in the archive of its folder, where
    `clerk land` moves the breakdown of a deliverable that landed."""
    held = [Path(p).parent for p in plans]
    held += [archive_path(h) for h in held]
    return [b for b in breakdown_paths(tasks_home, include_archived=archived)
            if Path(b).with_suffix(".json").is_file() and not any(h in Path(b).parents for h in held)]


def in_archive(path, tasks_home):
    try:
        parts = Path(path).resolve().relative_to((Path(tasks_home) / "tasks").resolve()).parts
    except ValueError:
        return False
    return "completed" in parts[:-1]


def record_of(breakdown):
    try:
        return json.loads(Path(breakdown).with_suffix(".json").read_text())
    except (OSError, json.JSONDecodeError):
        return {}


def runs_by_breakdown(checkout):
    """{breakdown: the runs that bound it}. A run is named by its branch."""
    found = {}
    if checkout.runs_dir and checkout.runs_dir.is_dir():
        for d in sorted(checkout.runs_dir.iterdir()):
            bd = run_section(str(d), "breakdown")
            if isinstance(bd, dict) and bd.get("tasks_file"):
                found.setdefault(str(Path(bd["tasks_file"]).resolve()), []).append(d.name)
    return found


def title_of_breakdown(path):
    return next((line[2:].strip() for line in Path(path).read_text().splitlines() if line.startswith("# ")), None)


def breakdown_plan(path, tasks_home, runs, branches):
    """A breakdown that no plan holds, as a plan with one deliverable. Its branch is the one
    its run is named for, else its slug, the branch that deliverable-open starts it on."""
    home = Path(tasks_home).resolve()
    p = Path(path).resolve()
    if home / "tasks" not in p.parents:
        raise ClerkError(f"{path} is not under {home / 'tasks'}")
    slug = p.stem if p.parent in (home / "tasks", home / "tasks" / "completed") else p.parent.name
    title = title_of_breakdown(p) or slug
    bound = runs.get(str(p), [])
    branch = next((b for b in bound if b in branches), bound[0] if bound else slug)
    deliverable = {"id": slug, "title": title, "branch": branch, "handle": slug, "tasks": str(p.relative_to(home))}
    return {"story": title, "story_slug": slug, "story_id": record_of(p).get("story_id"), "deliverables": [deliverable]}


def path_in_tasks(tasks_file):
    """tasks/<story>/tasks.md for the path of a breakdown in any worktree, also one that is gone."""
    return "tasks/" + str(tasks_file).rsplit("/tasks/", 1)[-1]


def runs_without_plan(checkout, tasks_home, docs):
    """(path, doc) for each run that no plan and no breakdown in `docs` holds. Its breakdown is
    in its own worktree, where a listing of tasks/ does not find it, and a run that did not
    decompose yet has none."""
    planned = {d.get("branch") for doc in docs for d in doc.get("deliverables") or []}
    found = []
    for run_dir in sorted(checkout.runs_dir.iterdir()) if checkout.runs_dir and checkout.runs_dir.is_dir() else []:
        meta = ledger_read(run_dir / "run.json")
        if not isinstance(meta, dict) or run_dir.name in planned:
            continue
        bound = (meta.get("breakdown") or {}).get("tasks_file")
        rel = path_in_tasks(bound) if bound else None
        if rel and ((Path(tasks_home) / rel).is_file() or find_archived(Path(tasks_home) / rel)):
            continue
        breakdown = next((p for p in (bound and Path(bound), bound and find_archived(Path(bound))) if p and p.is_file()), None)
        found.append((str(breakdown or run_dir / "run.json"), run_doc(run_dir.name, meta, breakdown, rel)))
    return found


def run_doc(name, meta, breakdown, rel):
    """A run as a story with one deliverable, both named for the run."""
    request = (meta.get("request") or "").strip()
    title = (title_of_breakdown(breakdown) if breakdown else None) or (request.splitlines() or [name])[0]
    deliverable = {"id": name, "title": title, "branch": name, "handle": name, "tasks": rel or [],
                   "run_finished": bool(meta.get("finished"))}
    return {"story": title, "story_slug": name, "story_id": record_of(breakdown).get("story_id") if breakdown else None,
            "request": request, "run": True, "deliverables": [deliverable]}


def load_story(path, tasks_home, runs, branches):
    if path.endswith(".md"):
        return breakdown_plan(path, tasks_home, runs, branches)
    return load_plan(path)


def load_plan(path):
    """yq parses, this shapes. The only YAML in clerk's world is the plan, and one
    conversion to JSON is cheaper than teaching every reader about YAML."""
    try:
        p = subprocess.run(
            ["yq", "-o=json", "-I=0", ".", path], capture_output=True, text=True, check=False
        )
    except FileNotFoundError:
        raise ClerkError("missing required tool: yq")
    if p.returncode != 0:
        raise ClerkError(f"could not read {path}: {p.stderr.strip()}")
    try:
        return json.loads(p.stdout or "{}") or {}
    except json.JSONDecodeError:
        raise ClerkError(f"{path} is not valid YAML")


def task_files_of(deliverable):
    files = deliverable.get("tasks") or []
    return [files] if isinstance(files, str) else list(files)


def task_record_progress(tasks_home, task_files):
    """(tasks, archived, affected files) from the breakdowns' task records, which are the
    run's own record of what it finished — written in the same commit as the code they stand
    for. `archived` is true when every record is in tasks/completed/: `clerk land` moves it
    there at the end of the run, after the audit, which can still rewrite the branch."""
    tasks = []
    affected = set()
    archived = bool(task_files)
    for rel in task_files:
        side = Path(tasks_home) / (rel[:-3] + ".json" if rel.endswith(".md") else rel + ".json")
        # `clerk land` moves a landed deliverable's breakdown into tasks/completed/.
        if not side.is_file():
            side = find_archived(side) or side
        archived = archived and side.is_file() and in_archive(side, tasks_home)
        try:
            breakdown = Breakdown.load(side)
        except ClerkError:
            continue
        tasks += breakdown.tasks
        affected |= breakdown.affected_files()
    return tasks, archived, sorted(affected)


def branch_alias_for(deliverable_id, branches):
    """A branch not carrying the planned name is what makes a driver scaffold a second
    worktree for work already under way. Find the one that looks like it and answer for
    that, rather than reporting the deliverable as untouched."""
    # The id as a whole path segment or dash-separated word: `auth` is found in
    # `feat/auth` and `auth-v2`, and not inside `reauth-fix`.
    pat = re.compile(rf"(^|[/-]){re.escape(deliverable_id)}([/-]|$)")
    for name in branches:
        if pat.search(name):
            return name
    return None


def unmerged_count(ref, branch):
    """`--is-ancestor` asks whether the branch TIP is in the default branch's history,
    which is false for every rebase- or squash-merged branch: the work is in, under new
    SHAs. `git cherry` compares patch ids and marks `+` only what has no counterpart
    upstream, so no `+` lines means everything here already landed, however it got there.
    A squash of more than one commit has a patch id of its own, so only its PR can say."""
    out = gitout("cherry", ref, branch) or ""
    return sum(1 for line in out.splitlines() if line.startswith("+"))


def base_commit(base, described):
    """A base naming a sibling deliverable means this one stacks on that branch — the
    branch the sibling is really on, alias included, which is why this runs after every
    deliverable is described. Anything else names a ref, preferring its remote: local and
    origin can diverge, and branching from the wrong one silently omits work already
    pushed."""
    if not base:
        return None
    for sib in described:
        if sib.get("id") == base:
            return commit_of(sib.get("branch_alias") or sib.get("branch") or "")
    return commit_of(f"origin/{base}") or commit_of(base)


def tmux_panes():
    """(window, path) for every tmux pane, as `session:index`. None outside tmux."""
    try:
        p = subprocess.run(
            ["tmux", "list-panes", "-a", "-F", "#{session_name}:#{window_index}\t#{pane_current_path}"],
            capture_output=True, text=True, timeout=5,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired):
        return []
    if p.returncode != 0:
        return []
    return [tuple(line.split("\t", 1)) for line in p.stdout.splitlines() if "\t" in line]


def windows_by_worktree(worktrees, panes):
    """{worktree path: the first window with a pane inside it}."""
    # Deepest first: the main checkout holds every path under .worktrees/ as well.
    paths = sorted((w["path"] for w in worktrees if w.get("path")), key=len, reverse=True)
    found = {}
    for window, cwd in panes:
        owner = next((p for p in paths if cwd == p or cwd.startswith(p + "/")), None)
        if owner:
            found.setdefault(owner, window)
    return found


def pull_request(node):
    commits = (node.get("commits") or {}).get("nodes") or [{}]
    rollup = ((commits[-1].get("commit") or {}).get("statusCheckRollup") or {}).get("state")
    return {
        "number": node.get("number"),
        "state": (node.get("state") or "").lower(),
        "draft": bool(node.get("isDraft")),
        "review": REVIEWS.get(node.get("reviewDecision")),
        "checks": CHECKS.get(rollup),
        "head": node.get("headRefOid"),
        "url": node.get("url"),
    }


def pull_requests(branches):
    """({branch: its PR}, the error when GitHub could not say). One query for every branch,
    because a list of the repo's PRs takes longer than ten seconds on a large repo. An open
    PR wins over a merged one, and a merged one over a closed one."""
    m = GITHUB_REMOTE.search(gitout("remote", "get-url", "origin") or "")
    if not branches or not m:
        return {}, None
    aliases = " ".join(
        f"b{i}: pullRequests(headRefName: {json.dumps(b)}, first: 5, "
        f"orderBy: {{field: CREATED_AT, direction: DESC}}) {{ nodes {{ {PR_FIELDS} }} }}"
        for i, b in enumerate(branches)
    )
    query = f"query($owner: String!, $name: String!) {{ repository(owner: $owner, name: $name) {{ {aliases} }} }}"
    try:
        p = subprocess.run(
            ["gh", "api", "graphql", "-f", f"query={query}", "-f", f"owner={m['owner']}", "-f", f"name={m['name']}"],
            capture_output=True, text=True, timeout=30,
        )
    except FileNotFoundError:
        return {}, "gh is not installed"
    except subprocess.TimeoutExpired:
        return {}, "gh did not answer in 30 seconds"
    if p.returncode != 0:
        return {}, (p.stderr.strip().splitlines() or [f"gh exited {p.returncode}"])[-1]
    try:
        found = json.loads(p.stdout)["data"]["repository"] or {}
    except (json.JSONDecodeError, KeyError, TypeError):
        return {}, "gh did not return the PRs"
    prs = {}
    for i, branch in enumerate(branches):
        nodes = (found.get(f"b{i}") or {}).get("nodes") or []
        pick = next((n for s in ("OPEN", "MERGED", "CLOSED") for n in nodes if n.get("state") == s), None)
        if pick:
            prs[branch] = pull_request(pick)
    return prs, None


def landed_through(pr, branch):
    if not pr or pr["state"] != "merged":
        return False
    # A head this clone never fetched, as the Update branch button on GitHub makes, holds no
    # commit made here.
    if not git_ok("cat-file", "-e", f"{pr['head']}^{{commit}}"):
        return True
    return git_ok("merge-base", "--is-ancestor", branch, pr["head"])


def handle_prefix(doc):
    """The story slug comes last: it is the title of the story as a sentence, which is too
    long for the name of a tmux window."""
    story_id = (doc.get("story_id") or "").rsplit("/", 1)[-1]
    return (doc.get("ticket") or story_id or doc.get("story_slug") or "").lower()


def describe(deliverable, tasks_home, ref, checkout, branches, prefix):
    d = deliverable
    did = d.get("id") or ""
    branch = d.get("branch") or ""
    task_files = task_files_of(d)
    tasks, archived, affected = task_record_progress(tasks_home, task_files)

    alias = None
    effective = branch
    exists = bool(branch) and branch in branches
    if not exists and "run_finished" not in d:
        alias = branch_alias_for(did, branches)
        if alias:
            effective, exists = alias, True

    # A worktree is a claim on the deliverable, not evidence of work in it — one standing
    # at the base with no commits is scaffolding a launch left behind, which is resumable
    # and must not read as work under way.
    ahead = unmerged = 0
    worktree = None
    if exists:
        ahead = int(gitout("rev-list", "--count", f"{ref}..{effective}") or 0)
        unmerged = unmerged_count(ref, effective)
        worktree = worktree_for(effective, checkout.worktrees)

    # When the deliverable has a worktree on a different checkout, read the task record
    # from that worktree: the branch there carries every task-done commit, which the
    # current checkout on another branch may not have.
    if worktree and worktree != checkout.repo_root:
        in_worktree = task_record_progress(worktree, task_files)
        if in_worktree[0]:
            tasks, archived, affected = in_worktree

    linked = worktree if worktree and worktree != checkout.repo_root else None

    return {
        "id": did,
        "title": d.get("title") or "",
        "wave": d.get("wave", 1),
        "branch": branch,
        "tasks_file": str(Path(tasks_home) / task_files[0]) if task_files else "",
        "base": d.get("base") or None,
        "base_commit": None,
        "depends_on": list(d.get("depends_on") or []),
        "branch_exists": exists,
        "branch_alias": alias,
        "worktree": worktree,
        "handle": Path(linked).name if linked else (d.get("handle") or f"{prefix}-{did}"),
        "window": None,
        "pr": None,
        "ahead": ahead,
        "unmerged_commits": unmerged,
        "total": len(tasks),
        "done": sum(1 for t in tasks if t.done),
        "tasks": [t.record for t in tasks],
        "affected_files": affected,
        "archived": archived,
        "deferred": d.get("status") == "deferred",
        "run_finished": d.get("run_finished"),
    }


def checkout():
    r = repo()
    if not r.default_branch:
        raise ClerkError("no default branch resolved, and every merged test is taken against one")
    return r, r.tasks_home or r.repo_root


def no_plan(tasks_home, breakdowns):
    what = "plan.yaml or breakdown" if breakdowns else "plan.yaml"
    return ClerkError(f"no {what} under {tasks_home}/tasks outside completed/ — name one, or decompose a story first")


def plans_named(plan_arg, tasks_home, breakdowns=False, archived=False):
    if plan_arg:
        plan = resolve_tasks_arg(plan_arg, tasks_home)
        if not Path(plan).is_file():
            raise ClerkError(f"plan not found: {plan}")
        return [plan]
    plans = find_plans(tasks_home, archived)
    if breakdowns:
        plans += breakdowns_without_plan(tasks_home, plans, archived)
    if not plans and not archived and not breakdowns:
        raise no_plan(tasks_home, breakdowns)
    return plans


def compare_ref(default_branch, no_fetch, warn=True):
    if not no_fetch and not fetch(default_branch) and warn:
        print(f"clerk story: could not fetch origin {default_branch}; the states are as of the last fetch",
              file=sys.stderr)
    # Compare against origin/<default> when it exists, not the local branch of that name.
    # A local default left unpulled is behind the remote, and every branch cut from the
    # remote then measures as that many commits "ahead" — work that is really the gap
    # between the two, which reads as a deliverable under way when nothing was built.
    return f"origin/{default_branch}" if commit_of(f"origin/{default_branch}") else default_branch


def without_tasks(deliverables):
    """The deliverables with the count of their tasks only: the callers of `clerk story` are
    mostly agents, and the task records are long."""
    return [{k: v for k, v in d.items() if k != "tasks"} for d in deliverables]


def stories_of(plans, checkout, tasks_home, ref, with_runs=False, with_tasks=False):
    branches = local_branches()
    windows = windows_by_worktree(checkout.worktrees, tmux_panes())
    runs = runs_by_breakdown(checkout) if any(p.endswith(".md") for p in plans) else {}
    with ThreadPoolExecutor() as pool:
        docs = list(pool.map(lambda p: load_story(p, tasks_home, runs, branches), plans))
        if with_runs:
            unplanned = runs_without_plan(checkout, tasks_home, docs)
            plans = [*plans, *(path for path, _ in unplanned)]
            docs += [doc for _, doc in unplanned]
        started = []
        for doc in docs:
            prefix = handle_prefix(doc)
            siblings = doc.get("deliverables") or []
            started.append([pool.submit(describe, d, tasks_home, ref, checkout, branches, prefix)
                            for d in siblings if d.get("id")])
        described_plans = [(path, doc, [f.result() for f in futures]) for path, doc, futures in zip(plans, docs, started)]
        bases = [[pool.submit(base_commit, d["base"], described) for d in described] for _, _, described in described_plans]
        for (_, _, described), futures in zip(described_plans, bases):
            for d, base in zip(described, futures):
                d["base_commit"] = base.result()
                d["window"] = windows.get(d["worktree"])

    unlanded = [d for _, _, described in described_plans for d in described if d["unmerged_commits"] > 0]
    prs, pr_error = pull_requests([d["branch_alias"] or d["branch"] for d in unlanded])
    for d in unlanded:
        d["pr"] = prs.get(d["branch_alias"] or d["branch"])
        d["landed_by_pr"] = landed_through(d["pr"], d["branch_alias"] or d["branch"])

    return [
        {
            "plan": path,
            "story": doc.get("story") or "",
            "story_slug": doc.get("story_slug") or "",
            "story_id": doc.get("story_id") or None,
            "ticket": doc.get("ticket") or None,
            "request": doc.get("request") or None,
            "run": bool(doc.get("run")),
            "approved": doc.get("approved") or None,
            "default_branch": checkout.default_branch,
            "pr_error": pr_error,
            "deliverables": settle(described) if with_tasks else without_tasks(settle(described)),
        }
        for path, doc, described in described_plans
    ]


def files_to_archive(breakdown, tasks_home, tasks_dir):
    """(the files to archive, the folder to remove) for a breakdown that no plan holds: its
    folder when it is in one, else the files beside it that share its name."""
    lone = [Path(b).resolve() for b in breakdowns_without_plan(tasks_home, find_plans(tasks_home))]
    if breakdown not in lone:
        raise ClerkError(f"{breakdown} is not a breakdown that no plan holds")
    folder = None if breakdown.parent == tasks_dir else breakdown.parent
    if folder:
        files = sorted(p for p in folder.rglob("*") if p.is_file())
    else:
        files = sorted(p for p in tasks_dir.iterdir() if p.is_file() and p.name.startswith(breakdown.stem + "."))
    other = next((b for b in lone if b != breakdown and b in files), None)
    if other:
        raise ClerkError(f"not archived, because {other} is another breakdown, and it would move too")
    return files, folder


def move_to_archive(files, tasks_dir, name):
    """Each file to its path under tasks/completed/. A file that git tracks moves with
    `git mv`, and one commit takes those paths alone, so that other staged work stays out
    of it. An ignored file moves on disk."""
    clash = next((archive_path(p) for p in files if archive_path(p).exists()), None)
    if clash:
        raise ClerkError(f"not archived, because {clash} is in the archive already")
    listed = gitout("ls-files", "-z", "--", *map(str, files), cwd=str(tasks_dir)) or ""
    tracked = {tasks_dir / f for f in listed.split("\0") if f}
    moved = []
    for f in files:
        target = archive_path(f)
        target.parent.mkdir(parents=True, exist_ok=True)
        if f in tracked:
            if not git_ok("mv", str(f), str(target), cwd=str(tasks_dir)):
                raise ClerkError(f"could not archive {f}")
            moved += [str(f), str(target)]
        else:
            shutil.move(str(f), str(target))
    if moved and not git_ok("commit", "-qm", f"Archive story: {name}", "--", *moved, cwd=str(tasks_dir)):
        raise ClerkError("the archive commit failed")


def remove_folder(folder):
    for d in sorted((d for d in folder.rglob("*") if d.is_dir()), reverse=True) + [folder]:
        try:
            d.rmdir()
        except OSError:
            pass


def stories(plan_arg=None, breakdowns=False, archived=False, no_fetch=False, warn=True, with_tasks=False):
    """The stories of the named plan, or of every live plan, with the state of each deliverable derived."""
    r, tasks_home = checkout()
    plans = plans_named(plan_arg, tasks_home, breakdowns, archived)
    with_runs = breakdowns and not plan_arg
    found = stories_of(plans, r, tasks_home, compare_ref(r.default_branch, no_fetch, warn), with_runs, with_tasks)
    if not archived:
        found = [s for s in found if s["plan"] in plans or not all(d["state"] in OVER for d in s["deliverables"])]
        if not found:
            raise no_plan(tasks_home, breakdowns)
    return found


def fast_forward_of(branch, default):
    """(before, after): the tips of the default branch around the `merge --ff-only` of the branch."""
    log = gitout("log", "-g", "--format=%H %gs", f"refs/heads/{default}") or ""
    entries = [line.split(" ", 1) for line in log.splitlines() if " " in line]
    for i, (after, subject) in enumerate(entries[:-1]):
        if subject == f"merge {branch}: Fast-forward":
            return entries[i + 1][0], after
    return None


def land_of(plan_path, deliverable_id, no_fetch=False):
    r, tasks_home = checkout()
    default = r.default_branch
    plans = stories_of(plans_named(None, tasks_home, breakdowns=True, archived=True), r, tasks_home,
                       compare_ref(default, no_fetch))
    plan = next((p for p in plans if Path(p["plan"]).resolve() == Path(plan_path).resolve()), None)
    if plan is None:
        raise ClerkError(f"no plan at {plan_path}")
    mine = next((d for d in plan["deliverables"] if d["id"] == deliverable_id), None)
    if mine is None:
        raise ClerkError(f"{plan_path} has no deliverable {deliverable_id}")
    span = fast_forward_of(mine["branch"], default)
    if span is None:
        raise ClerkError(f"the reflog of {default} has no fast-forward of {mine['branch']}, so {deliverable_id} did not land in this clone")
    files = sorted((gitout("diff", "--name-only", *span) or "").splitlines())
    affected = []
    for p in plans:
        for d in p["deliverables"]:
            if d["state"] in ("merged", "deferred") or d is mine:
                continue
            shared = sorted(set(files) & set(d.get("affected_files") or []))
            if shared:
                affected.append({"plan": p["plan"], "deliverable": d["id"], "state": d["state"],
                                 "handle": d.get("handle"), "files": shared})
    return {"plan": plan["plan"], "deliverable": deliverable_id, "branch": mine["branch"],
            "range": f"{span[0]}..{span[1]}", "files": files, "affected": affected}


def archive_story(plan_arg=None, force=False, no_fetch=False):
    """Move the folder of a story to tasks/completed/, or a breakdown that no plan holds with
    the files that share its name. Refuses while a deliverable is not merged, unless forced."""
    r, tasks_home = checkout()
    plans = plans_named(plan_arg, tasks_home)
    if len(plans) > 1:
        raise ClerkError(f"{len(plans)} live plans under {tasks_home}/tasks — name the one to archive")
    plan = Path(plans[0]).resolve()
    tasks_dir = (Path(tasks_home) / "tasks").resolve()
    if plan.suffix == ".md":
        files, folder = files_to_archive(plan, tasks_home, tasks_dir)
    else:
        folder = plan.parent
        if tasks_dir not in folder.parents or "completed" in folder.relative_to(tasks_dir).parts:
            raise ClerkError(f"{plan} is not in the folder of a story under {tasks_dir}")
        files = sorted(p for p in folder.rglob("*") if p.is_file())

    story = stories_of([str(plan)], r, tasks_home, compare_ref(r.default_branch, no_fetch))[0]
    unmerged = [d for d in story["deliverables"] if not d["merged"]]
    if unmerged and not force:
        raise ClerkError("not archived, because " + ", ".join(f"{d['id']} is {d['state']}" for d in unmerged)
                         + " — pass --force to archive it anyway")
    move_to_archive(files, tasks_dir, story["story_slug"] or plan.parent.name)
    if folder:
        remove_folder(folder)
    return {
        "archived": str(tasks_dir / "completed" / (folder or plan).relative_to(tasks_dir)),
        "story_slug": story["story_slug"],
        "not_merged": [d["id"] for d in unmerged],
    }
