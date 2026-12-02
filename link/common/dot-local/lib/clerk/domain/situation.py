"""What one call of clerk sees: the facts of the checkout, its settings and the request, and
the run that the call belongs to. `clerk prepare` prints the facts, and each command that
works on a run resolves its Situation once."""

import os
from dataclasses import dataclass, field
from pathlib import Path

from clerk.domain.receipt import Receipt
from clerk.base.lib import ClerkError, Refusal, gitout, worktree_for
from clerk.base.repo import Repo, archive_record, breakdown_paths, commit_skill_for, find_tasks_file
from clerk.base.settings import (detect_languages, request_learnings_path, resolve_delivery,
                                 resolve_flags, resolve_go_prefix, resolve_learnings_path, resolve_mutants_env,
                                 resolve_project_guidelines, resolve_test_commands)
from clerk.domain.breakdown import Breakdown
from clerk.domain.ledger import Run, detect_harness, is_ancestor, ref_exists, run_summary, runs_root


def list_breakdowns(home):
    out = []
    for f in breakdown_paths(home):
        side = f.removesuffix(".md") + ".json"
        try:
            breakdown = Breakdown.load(side, f) if Path(side).is_file() else None
        except ClerkError:
            breakdown = None
        if breakdown:
            p = breakdown.progress()
            out.append({"path": f, "task_record": side, "total": p["total"], "done": p["done"],
                        "started": p["done"] > 0, "finished": breakdown.finished})
        else:
            out.append({"path": f, "task_record": None, "total": None, "done": None, "started": None, "finished": None})
    return out


def resume_for(breakdowns, trees):
    """The part-built run to rejoin, or None: exactly one breakdown started and not
    finished, paired with the worktree whose branch is its slug."""
    live = [b for b in breakdowns if b.get("started") is True and b.get("finished") is False]
    if len(live) != 1:
        return None
    b = live[0]
    slug = Path(b["path"]).name.removesuffix(".md")
    wt = next((t for t in trees if t.get("branch") == slug), None)
    return {"breakdown": b, "slug": slug, "worktree": wt}


# --------------------------------------------------------------------------------
# prepare
# --------------------------------------------------------------------------------


def prepare(cwd=None, request=None, repo=None):
    """Every fact a run reads, as one object. The request is the top layer of the flags
    and the learnings path; once a run is open the ledger holds it verbatim, so a call
    without one reads it from there and says so in `request_source`.

    One Repo for the whole assembly, so the questions these facts share, such as the
    common dir, the work tree, and whether tasks/ is ignored, are asked once between them
    rather than once each. A caller that already holds one passes it in and shares it."""
    r = repo or Repo(cwd)
    root = r.repo_root
    if not root:
        raise ClerkError("not a git repository")
    request_source = "argument" if request else "none"
    if not request:
        request = r.request_from_ledger
        if request:
            request_source = "ledger"
    wt = r.work_tree
    th = r.tasks_home
    default = r.default_branch
    base = gitout("merge-base", "HEAD", default, cwd=cwd) if default else None
    learn, learn_src = resolve_learnings_path(root), "resolved"
    if request:
        override = request_learnings_path(request, root)
        if override:
            learn, learn_src = override, "request"
    tasks, _ = find_tasks_file(th)
    project, project_src = resolve_project_guidelines(root)
    trees = r.worktrees
    breakdowns = list_breakdowns(th)
    ld = r.ledger_dir
    facts = {
        "version": None,
        "repo_root": root,
        "build_tree": wt,
        "in_worktree": root != wt,
        "branch": r.current_branch,
        "default_branch": default or None,
        "base": base or None,
        "code_tree": r.code_tree("HEAD"),
        "run": Path(ld).name if ld else None,
        "runs_open": r.open_runs,
        "receipt": Receipt.at(r.state_dir).state(r, r.head_sha),
        "clean": r.tree_is_clean,
        "languages": detect_languages(root),
        "test_commands": resolve_test_commands(root),
        "go_tool_prefix": resolve_go_prefix(root),
        "mutants_env": resolve_mutants_env(root),
        "project_guidelines": project,
        "project_guidelines_source": project_src,
        "learnings_path": learn,
        "learnings_path_source": learn_src,
        "request_source": request_source,
        "commit_skill": commit_skill_for(wt),
        "tasks_file": tasks,
        "tasks_home": th,
        "tasks_tracked": not r.is_ignored(root, "tasks"),
        "breakdowns": breakdowns,
        "worktrees": trees,
        "resume": resume_for(breakdowns, trees),
    }
    tc = facts["test_commands"]
    facts["test_command"] = tc.get("default") if isinstance(tc, dict) else None
    facts.update(resolve_flags(root, request))
    facts["delivery"], facts["delivery_source"] = resolve_delivery(root, request)
    return facts


@dataclass
class Situation:
    """What one call sees, resolved once: the facts of `clerk prepare` — the checkout, its
    settings, the receipt it holds, HEAD's code tree — and the run that the call belongs to."""
    cwd: str
    common: str
    git_dir: str = None
    branch: str = None
    head: str = None
    head_ct: str = None
    default: str = None
    run: Run = None
    facts: dict = field(default_factory=dict)
    flags: dict = field(default_factory=dict)
    build_tree: str = None
    repo_root: str = None
    in_worktree: bool = False
    harness: str = None
    read_only: bool = False  # --status: look without recording anything
    adhoc: bool = False  # an audit of a branch with no implement run behind it
    full: bool = False  # --full: print the step's text even if this session has seen it
    branch_state: dict = None  # where the run's branch stands, resolved once by run_branch
    @classmethod
    def here(cls, explicit_run=None, harness=None, read_only=False, full=False, pick=False):
        cwd = os.getcwd()
        # One Repo for the whole call. Nothing here moves a ref, so prepare and the fields
        # below share the answers instead of asking git for each of them twice.
        r = Repo(cwd)
        common = r.common_dir
        if not common:
            raise ClerkError("not a git repository")
        # The facts are resolved in-process: prepare finds the run this tree belongs to and
        # applies that run's request itself. Only a `--run` naming a different run asks again,
        # with that run's request.
        prep = prepare(cwd, repo=r)
        situation = cls(cwd=cwd, common=common, git_dir=r.git_dir,
                  branch=prep.get("branch") or None, head=r.head_sha,
                  default=prep.get("default_branch"), facts=prep, read_only=read_only, full=full)
        situation.run = situation.resolve_run(explicit_run, pick=pick)
        if situation.run is not None and prep.get("run") != situation.run.slug:
            # The same checkout, so the same Repo: only the request differs.
            prep = prepare(cwd, situation.run.meta.get("request") or "", repo=r)
            situation.facts = prep
        situation.head_ct = prep.get("code_tree")
        situation.flags = prep.get("flags", {})
        situation.build_tree = prep.get("build_tree")
        situation.repo_root = prep.get("repo_root")
        situation.in_worktree = bool(prep.get("in_worktree"))
        situation.harness = harness or (situation.run.meta.get("harness") if situation.run else None) or detect_harness()
        return situation

    def run_branch(self):
        """Where the run's branch stands, resolved once per call: whether it still exists,
        whether the default branch already contains it, and which worktree holds it."""
        if self.branch_state is None:
            slug = self.run.slug
            self.branch_state = {"exists": ref_exists(slug, self.cwd),
                                 "merged": bool(self.default) and is_ancestor(slug, self.default, self.cwd),
                                 "worktree": worktree_for(slug, self.facts.get("worktrees"))}
        return self.branch_state

    def left_branch(self):
        """True when the run has left its branch for a reason the step table accepts: the
        branch was merged or deleted, or its worktree holds the archive record."""
        bd = self.run.section("breakdown")
        if not bd:
            return False
        b = self.run_branch()
        if not b["exists"] or b["merged"]:
            return True
        if b["worktree"]:
            gd = gitout("rev-parse", "--absolute-git-dir", cwd=b["worktree"])
            return bool(gd) and bool(archive_record(Path(gd) / "clerk", bd["tasks_file"]))
        return False

    def receipt(self):
        """(fresh, receipt, why) as the facts judged it: fresh when the receipt passed and
        describes HEAD's code tree. Land and verify make the same judgment."""
        rs = self.facts.get("receipt") or {}
        return bool(rs.get("fresh")), (rs if rs.get("recorded") else None), rs.get("why")

    def resolve_run(self, explicit, pick=False):
        """Which ledger this call belongs to: `--run`, else the one `clerk prepare` resolved
        (named by the branch, or the single open run from the default branch). Several open
        runs from there is a choice the caller has to make, the way `prepare` refuses to
        pick between breakdowns — unless the command has its own way of asking (`pick`)."""
        if explicit:
            run = Run(runs_root(self.common) / explicit)
            if not run.exists():
                raise ClerkError(f"no run '{explicit}' — `clerk step status` from the default branch lists them")
            return run
        slug = self.facts.get("run")
        if slug:
            return Run(runs_root(self.common) / slug)
        open_runs = self.facts.get("runs_open") or []
        on_feature = self.branch and self.branch not in (self.default, "HEAD")
        if len(open_runs) > 1 and not on_feature:
            if pick:
                return None
            raise Refusal({"step": "start", "blocked": True,
                           "reason": f"{len(open_runs)} runs are open; name the one this call is for with --run <slug>",
                           "open_runs": self.open_runs()}, 3)
        return None

    def open_runs(self):
        return [run_summary(Run(runs_root(self.common) / slug), self.cwd)
                for slug in self.facts.get("runs_open") or []]

    def all_runs(self):
        """Every run this repository has kept, finished or not, newest first."""
        root = runs_root(self.common)
        runs = [Run(d) for d in root.iterdir() if (d / "run.json").exists()] if root.is_dir() else []
        rows = [run_summary(r, self.cwd) for r in runs]
        rows.sort(key=lambda r: r.get("started_at") or "", reverse=True)
        return rows
