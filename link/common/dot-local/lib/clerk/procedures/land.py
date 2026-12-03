"""Landing, and the branch or worktree a run builds on.

`isolate` gives the run somewhere of its own: a worktree beside the git dir, or a branch
in the main checkout when `in_place` is on. `land` archives the breakdown on the feature
branch and, only when asked, puts the branch on the default one. Integration is opt-in
because it is the one irreversible step and every input to it is something the caller
assessed about its own work: a branch left standing costs one fast-forward later, a bad
fast-forward costs a history rewrite.
"""

import json
import os
import shutil
from pathlib import Path

from clerk.domain.receipt import Receipt
from clerk.domain.breakdown import Breakdown
from clerk.base.lib import ClerkError, Refusal, copy_untracked_build_files, git, gitout
from clerk.domain.ledger import Run
from clerk.base.repo import (Repo, archive_path, archive_record, ledger_dir, now, run_records_dir,
                        tasks_hint)
from clerk.base.settings import env_get, resolve_flag


def run_breakdown():
    """The breakdown the run this call belongs to bound, or None outside a run."""
    ldir = ledger_dir()
    bd = Run(ldir).section("breakdown") if ldir else None
    return bd.get("tasks_file") if bd else None


def breakdown_or_archive(repo, state, tasks_override):
    """(breakdown, rc, archive record) for a land. Once a land archived the breakdown that
    the run bound, its archive record comes first: the search of tasks/ then finds only the
    breakdowns of other stories, and with one of them it takes that one."""
    bound = None if tasks_override else run_breakdown()
    rec = archive_record(state, bound) if bound else None
    if rec:
        return None, 0, rec
    tasks, rc = repo.breakdown_for(tasks_override)
    return tasks, rc, None


def stamp_land(record):
    """The run's land record, when this call belongs to one. `clerk land` also archives a
    breakdown outside any run, and then there is no ledger to write to."""
    ldir = ledger_dir()
    if ldir:
        Run(ldir).put(land=record)


def land_from_worktree(root, wt, default, branch, archived, integrate_src):
    """Fast-forward the default branch in the main checkout to the branch that this worktree
    holds, then remove the worktree and the branch. clerk does each step itself, so that the
    run types no merge into the default branch."""
    held = Repo(root).current_branch
    if held != default:
        raise Refusal({"landed": False, "rebased": False,
                       "reason": f"the main checkout at {root} is on {'a detached HEAD' if held in ('', 'HEAD') else held}, "
                                 f"and the fast-forward moves the branch that the main checkout holds",
                       "next_step": f"ask the person who uses the main checkout to put it back on {default}, "
                                    f"then run clerk land --integrate here again",
                       "worktree": wt, "archived": archived}, 3)
    r = git("merge", "--ff-only", branch, cwd=root)
    if r.returncode != 0:
        raise Refusal({"landed": False,
                       "reason": f"merge --ff-only in the main checkout refused: {(r.stderr or r.stdout).strip()}",
                       "next_step": "run 'clerk land --integrate' again: it rebases onto the moved base, and its reply names the steps that come next"}, 1)
    # The ledger is resolved from this worktree, which the cleanup below removes.
    ldir = ledger_dir()
    record = {"archived": archived, "integrate": True, "integrate_source": integrate_src,
              "landed": True, "deleted_branch": False, "at": now()}
    if ldir:
        Run(ldir).put(land=record)
    removed = git("worktree", "remove", wt, cwd=root).returncode == 0
    deleted = removed and git("branch", "-d", branch, cwd=root).returncode == 0
    if deleted and ldir:
        Run(ldir).put(land={**record, "deleted_branch": True})
    if deleted:
        left = None
    elif removed:
        left = f"{branch} still exists: git branch -d refused it. Find out why before deleting it by hand."
    else:
        left = f"the worktree at {wt} stays, and so does {branch}: git worktree remove refused it."
    return {"landed": True, "integrate_source": integrate_src, "archived": archived, "base_branch": default,
            "branch": branch, "deleted_branch": branch if deleted else None, "branch_left": left,
            "worktree_removed": removed, "pushed": False,
            "next_step": f"cd {root} && clerk step --run {branch}",
            "log": (gitout("log", "--oneline", "-5", cwd=root) or "").split("\n")}


# --------------------------------------------------------------------------------
# isolate
# --------------------------------------------------------------------------------

def worktree_dir(root):
    """CLERK_WORKTREE_DIR, then `worktree_dir` in tasks/.environment, then the harness's
    own directory: Claude Code's EnterWorktree waves through a path under
    `.claude/worktrees/` and prompts for every other one, and no other harness has a
    reason to carry Claude's directory in its repos."""
    if os.environ.get("CLERK_WORKTREE_DIR"):
        return os.environ["CLERK_WORKTREE_DIR"].rstrip("/")
    v = env_get(Path(root) / "tasks" / ".environment", "worktree_dir")
    if v:
        return v.rstrip("/")
    return ".claude/worktrees" if os.environ.get("CLAUDECODE") else ".worktrees"


def _usable_name(name):
    if not name:
        raise ClerkError("name the feature, in kebab-case")
    if git("check-ref-format", "--branch", name).returncode != 0:
        raise ClerkError(f"'{name}' is not a usable branch name")


def make_worktree(name, base=None):
    _usable_name(name)
    common = Repo().common_dir
    if not common:
        raise ClerkError("not a git repository")
    parent = str(Path(common).parent)
    d = worktree_dir(parent)
    path = f"{parent}/{d}/{name}"

    # Already has a home: adopt it. The main checkout is in the list too, and it is the one
    # match that must not be adopted — that is --in-place arrived at by accident.
    existing = None
    p = None
    for line in (gitout("worktree", "list", "--porcelain") or "").splitlines():
        if line.startswith("worktree "):
            p = line[len("worktree "):]
        elif line == f"branch refs/heads/{name}":
            existing = p
            break
    if existing == parent:
        raise ClerkError(f"'{name}' is checked out in the main tree at {parent} — switch it away, or build there with --in-place")
    if existing:
        return {"mode": "worktree", "path": existing, "branch": name, "created": False, "adopted": True,
                "excluded": None, "copied": copy_untracked_build_files(parent, existing),
                "note": "this feature already has a worktree; enter it rather than creating a second"}

    excluded = False
    exclude = Path(common) / "info" / "exclude"
    lines = exclude.read_text().splitlines() if exclude.is_file() else []
    if f"{d}/" not in lines:
        exclude.parent.mkdir(parents=True, exist_ok=True)
        with exclude.open("a") as fh:
            fh.write(f"{d}/\n")
        excluded = True

    if Path(path).exists():
        raise ClerkError(f"{path} exists but is not a worktree of this repo")
    branch_exists = git("show-ref", "--verify", "--quiet", f"refs/heads/{name}").returncode == 0
    if branch_exists:
        # A run whose tree was removed and whose commits are still on the branch: a resume.
        if git("worktree", "add", path, name).returncode != 0:
            raise ClerkError(f"git worktree add failed for existing branch '{name}'")
    else:
        if git("worktree", "add", "-b", name, path, *([base] if base else [])).returncode != 0:
            raise ClerkError(f"git worktree add failed (is '{name}' checked out elsewhere?)")
    return {"mode": "worktree", "path": path, "branch": name, "dir": d, "created": not branch_exists,
            "adopted": branch_exists, "excluded": excluded, "base": base or None,
            "copied": copy_untracked_build_files(parent, path),
            "note": ("the branch already existed; its commits are here" if branch_exists
                     else "branched from HEAD" + (f" via {base}" if base else ""))}


def make_branch(name):
    """The in-place counterpart: a feature branch when standing on the default one, a
    switch when it already exists, a no-op when already off the default branch. The flag
    turns off the worktree, not the branch."""
    _usable_name(name)
    if not gitout("rev-parse", "--git-dir"):
        raise ClerkError("not a git repository")
    here = Repo()
    default, cur = here.default_branch, here.current_branch
    if cur != default:
        return {"mode": "in-place", "branch": cur, "default_branch": default, "created": False, "switched": False,
                "note": "already off the default branch; the work has somewhere of its own to land"}
    if git("show-ref", "--verify", "--quiet", f"refs/heads/{name}").returncode == 0:
        if git("switch", "-q", name).returncode != 0:
            raise ClerkError(f"could not switch to existing branch '{name}'")
        return {"mode": "in-place", "branch": name, "default_branch": default, "created": False, "switched": True,
                "note": "the branch already existed; its commits are here"}
    if git("switch", "-qc", name).returncode != 0:
        raise ClerkError(f"could not create '{name}'")
    return {"mode": "in-place", "branch": name, "default_branch": default, "created": True, "switched": True,
            "note": "branched from the default branch; the work lands here rather than on it"}


def isolate(name, in_place=None, base=None):
    """A worktree, or a branch in the main checkout when `in_place` is on — from the
    flag typed here, else from the run's request and the repo's settings."""
    if in_place is None:
        root = Repo().repo_root
        if not root:
            raise ClerkError("not a git repository")
        from clerk.base.repo import request_from_ledger
        in_place, _ = resolve_flag(root, "in_place", request_from_ledger() or "")
    return make_branch(name) if in_place else make_worktree(name, base)


# --------------------------------------------------------------------------------
# The land checks: what the step table does not look at
# --------------------------------------------------------------------------------

def land_checks(audit_accepted=False, tasks_override=None):
    # Safe to hold one here and nowhere else in this file: these are the checks, they run
    # before anything in `land` moves a ref, and they are the only stretch of it that
    # reads without writing. `land` itself reads either side of a rebase on purpose.
    repo = Repo()
    wt = repo.work_tree
    state = repo.state_dir
    head = repo.head_sha
    checks = []

    tasks, _, rec = breakdown_or_archive(repo, state, tasks_override)
    # Archiving needs every task closed, so the archive record IS that evidence, and a
    # second `land` after a rebase does not refuse a run that already satisfied it. It
    # must be this run's archive: the record outlives the run that wrote it.
    if not rec and not tasks:
        rec = archive_record(state, run_breakdown())
    if rec:
        ok, detail = True, f"breakdown already archived at {rec.get('path')}"
    elif not tasks:
        ok, detail = False, f"no task file found under {wt}/tasks (pass --tasks-file to name it)"
    elif not Path(tasks).is_file():
        ok, detail = False, f"task file not found: {tasks}"
    else:
        breakdown = Breakdown.beside(tasks)
        if breakdown:
            open_ = breakdown.open_tasks
            if not open_:
                ok, detail = True, f"every task marked done in {breakdown.record_path.name}"
            else:
                ok, detail = False, f"{len(open_)} task(s) still open in {breakdown.record_path.name}"
        else:
            ok, detail = False, f"no task record beside {tasks} — a breakdown is bound with its tasks/<story>.json"
    checks.append({"name": "tasks-complete", "ok": ok, "detail": detail})

    dirty = [ln for ln in (gitout("status", "--porcelain") or "").split("\n") if ln]
    checks.append({"name": "tree-clean", "ok": not dirty,
                   "detail": "working tree clean" if not dirty else f"uncommitted changes: {';'.join(dirty[:5])}"})

    rs = Receipt.at(state).state(repo, head)
    if rs["fresh"]:
        ok, detail = True, f"green at {(head or '')[:8]}: {rs['command']}"
    else:
        ok, detail = False, rs["why"] or ""
        if not rs["recorded"]:
            detail += (" — run the suite, capture its output, and "
                       "'clerk receipt --command ... --passed --output-file <f>'")
    checks.append({"name": "receipt-fresh", "ok": ok, "detail": detail})

    # The judgment one — asserted, never inferred. In a run driven by `clerk step` the
    # assertion is `clerk audit accept`, and `land` reads it through step's answer.
    checks.append({"name": "audit-accepted", "ok": audit_accepted,
                   "detail": ("caller asserted audit findings are fixed or explicitly accepted" if audit_accepted
                              else "pass --audit-accepted once the audit's findings are fixed or the user has accepted them")})
    return {"ok": all(c["ok"] for c in checks), "checks": checks}


# --------------------------------------------------------------------------------
# land
# --------------------------------------------------------------------------------

def step_says(cwd=None):
    """The row `clerk step` would return here, or None when no run ledger is open. Read
    without recording: the real `clerk step` call is the one that caches a verify pass."""
    if not ledger_dir(cwd):
        return None
    from clerk.domain.situation import Situation
    from clerk.procedures.steps import evaluate
    try:
        situation = Situation.here(read_only=True)
    except (ClerkError, Refusal):
        return {}
    return evaluate(situation) if situation.run is not None else {}


def rebase_refusal(before, after, in_run):
    repo = Repo()
    code_changed = repo.code_tree(before) != repo.code_tree(after)
    if not code_changed:
        next_step = ("the rebase brought no code, only files under tasks/, so the code tree is the same and "
                     "the receipt still holds: run 'clerk land --integrate' again")
    elif in_run:
        next_step = ("re-run the full suite and record it with 'clerk receipt'. The acceptance of the audit and "
                     "the match against the request also hold at the code before the rebase, so then run "
                     "'clerk step' and close each step that it gives until it gives land. Then run "
                     "'clerk land --integrate' again")
    else:
        next_step = "re-run the full suite, record it with 'clerk receipt', then run 'clerk land --integrate' again"
    return Refusal({"landed": False, "rebased": True, "reason": "the rebase replayed commits onto a moved base",
                    "was": before, "now": after, "code_changed": code_changed, "next_step": next_step}, 3)


def land(integrate=None, audit=False, name=None, tasks_override=None, check=False):
    # In a run driven by `clerk step`, whether the branch may land is step's answer: the
    # land row is reached only past the audit's acceptance, the request re-read and the
    # verify pass at this code tree, so a `land` typed directly cannot walk past any of
    # them. These checks then keep what the table does not look at — a dirty tree, a stale
    # receipt — and the acceptance it would ask to be asserted is step's to vouch for.
    row = step_says()
    if row is not None:
        step_id = row.get("step") or "unknown"
        if step_id != "land":
            raise Refusal({"landed": False, "step": step_id, "blocked": bool(row.get("blocked")),
                           "reason": f"the run is at the {step_id} step, not land: "
                                     f"{row.get('reason') or row.get('why_not_done') or 'clerk step could not answer'}"}, 1)
        audit = True

    g = land_checks(audit, tasks_override)
    if check:
        if not g["ok"]:
            raise Refusal(g, 1)
        return g
    if not g["ok"]:
        raise Refusal({"landed": False, "reason": "a land check failed", "land_checks": g}, 1)

    # One Repo per phase, never one for the function. Everything to the archive commit
    # below is read off the checkout as it stands now; past that it has moved, and a second
    # Repo is how this file says so. A `Repo.moved()` to call afterwards would be the same
    # pairing that `os.chdir` and a cwd field were — a rule held by memory, not by code.
    here = Repo()
    root, wt, th, state = here.repo_root, here.work_tree, here.tasks_home, here.state_dir
    default, branch = here.default_branch, here.current_branch

    # Nothing typed means the request of the run decides, then the repo, after those checks:
    # neither can change whether the branch is fit to land, only whether a fit branch goes on
    # to be merged.
    integrate_src = "request"
    if integrate is None:
        integrate, integrate_src = resolve_flag(root, "integrate", here.request_from_ledger or "")

    tasks, rc, prior = breakdown_or_archive(here, state, tasks_override)
    if rc == 3:
        raise ClerkError(tasks_hint(th, "land"))
    if rc != 0:
        tasks = None

    # Archive first, on the feature branch, so the archive commit rides with the work it
    # belongs to. It also has to come before any rebase: `git mv` leaves a dirty tree.
    archived = prior.get("path") if prior else None
    if tasks and Path(tasks).is_file() and archive_path(tasks) == Path(tasks):
        archived = os.path.relpath(Path(tasks).resolve(), wt)
    elif tasks and Path(tasks).is_file():
        target = archive_path(tasks)
        done_dir = next((p for p in target.parents if p.name == "completed"), target.parent)
        name = name or target.relative_to(done_dir).as_posix().removesuffix(".md")
        target.parent.mkdir(parents=True, exist_ok=True)
        side = Path(tasks).with_suffix(".json")
        side_target = archive_path(side)
        if here.is_ignored(str(Path(tasks).parent), Path(tasks).name):
            # Machine-local: a plain move and no archive commit.
            try:
                shutil.move(tasks, target)
                if side.is_file():
                    shutil.move(str(side), side_target)
            except OSError:
                raise ClerkError(f"could not archive {tasks}")
            archived = str(target)
        else:
            if git("mv", tasks, str(target)).returncode != 0:
                raise ClerkError(f"could not archive {tasks}")
            if side.is_file():
                git("mv", str(side), str(side_target))
            if git("commit", "-qm", f"Archive completed task: {name}").returncode != 0:
                raise ClerkError("archive commit failed")
            archived = os.path.relpath(target, wt)
        Path(state).mkdir(parents=True, exist_ok=True)
        (Path(state) / "archived.json").write_text(
            json.dumps({"path": archived, "name": name, "source": str(Path(tasks).resolve())}) + "\n")
        # The records stop meaning anything once the breakdown has left tasks/.
        shutil.rmtree(run_records_dir(state, tasks), ignore_errors=True)

    stamp_land({"archived": archived, "integrate": bool(integrate),
                "integrate_source": integrate_src, "landed": False, "at": now()})

    if not integrate:
        return {"landed": False, "archived": archived, "branch": branch, "default_branch": default,
                "build_tree": wt, "integrate": False, "integrate_source": integrate_src,
                "note": ("integration is opt-in and was not requested" if integrate_src in ("request", "default")
                         else f"integration is off in {integrate_src}"),
                "to_land": f"git -C <main checkout> merge --ff-only {branch} (rebase onto {default} first if the base moved)"}

    if not default:
        raise ClerkError("cannot resolve a default branch")
    if branch == default:
        raise ClerkError(f"already on {default} — nothing to integrate")

    # A Repo each side of the rebase, because the whole check is that these two differ.
    # One instance would answer the second read from the first, and the check would pass
    # for every branch — including the ones whose green the replay had just invalidated.
    before = Repo().head_sha
    if git("rebase", default).returncode != 0:
        git("rebase", "--abort")
        raise Refusal({"landed": False, "reason": f"rebase onto {default} conflicted; branch left exactly as it was",
                       "note": "resolve it yourself or hand it to the user — do not resolve someone else's merge"}, 1)
    after = Repo().head_sha
    if before != after:
        raise rebase_refusal(before, after, in_run=row is not None)

    if root != wt:
        return land_from_worktree(root, wt, default, branch, archived, integrate_src)

    if git("switch", "-q", default).returncode != 0:
        raise ClerkError(f"could not switch to {default}")
    if git("merge", "--ff-only", branch).returncode != 0:
        git("switch", "-q", branch)
        raise Refusal({"landed": False, "reason": "merge --ff-only refused: the base moved again",
                       "next_step": "run 'clerk land --integrate' again: it rebases onto the moved base, and its reply names the steps that come next"}, 1)
    deleted, holder = True, ""
    if git("branch", "-d", branch).returncode != 0:
        deleted = False
        p = None
        for line in (gitout("worktree", "list", "--porcelain") or "").splitlines():
            if line.startswith("worktree "):
                p = line[len("worktree "):]
            elif line == f"branch refs/heads/{branch}":
                holder = p
                break
    stamp_land({"archived": archived, "integrate": True, "integrate_source": integrate_src,
                "landed": True, "deleted_branch": deleted, "at": now()})
    if deleted:
        left = None
    elif holder:
        left = f"{branch} still exists: the worktree at {holder} has it checked out. Remove that worktree, then: git branch -d {branch}"
    else:
        left = f"{branch} still exists: git branch -d refused it. Find out why before deleting it by hand."
    return {"landed": True, "integrate_source": integrate_src, "archived": archived, "base_branch": default,
            "branch": branch, "deleted_branch": branch if deleted else None, "branch_left": left,
            "pushed": False, "log": (gitout("log", "--oneline", "-5") or "").split("\n")}
