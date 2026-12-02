"""The life of a run: start it on a branch, bind its breakdown with the planned design,
record the steps whose completion is a judgment, and remove it. The step table in
clerk.procedures.steps says what the run does next."""

import json
import os
from pathlib import Path

from clerk.base.lib import ClerkError, Refusal, copy_untracked_build_files, git, gitout
from clerk.domain.ledger import Run, detect_harness, now, run_summary, runs_root, session_id
from clerk.domain.planned_design import PlannedDesign, load_planned
from clerk.base.repo import Repo, clear_archive_record, resolve_tasks_arg
from clerk.domain.situation import Situation, prepare
from clerk.procedures.steps import file_hash, next_step, skipped_steps
from clerk.procedures.tasks import assessment_findings
from clerk.domain.breakdown import Breakdown


def start_run(slug, request, harness=None):
    """Open a run on this branch: its ledger, with the request verbatim and the commit
    that it starts from."""
    if not slug or not request:
        raise ClerkError("--start <slug> needs --request \"<the request, verbatim>\"")
    cwd = os.getcwd()
    if git("check-ref-format", "--branch", slug, cwd=cwd).returncode != 0:
        raise ClerkError(f"'{slug}' is not a usable branch name")
    common = gitout("rev-parse", "--path-format=absolute", "--git-common-dir", cwd=cwd)
    if not common:
        raise ClerkError("not a git repository")
    prep = prepare(cwd)
    if slug == prep.get("default_branch"):
        raise ClerkError(f"'{slug}' is the default branch; a run needs a branch of its own")
    run = Run(runs_root(common) / slug)
    if run.exists() and not run.finished:
        raise Refusal({"started": False, "reason": f"run '{slug}' is open — continue it with `clerk step`, or `clerk step rm {slug}` to abandon it",
                       "run": run_summary(run, cwd)}, 3)
    if run.exists():
        for p in run.dir.iterdir():
            p.unlink()
    clear_archive_record(Repo(cwd).state_dir)
    # The commit the run starts from. A run's own changes are the ones after it, also for a
    # deliverable stacked on a sibling branch, where the merge-base with the default branch
    # would count the sibling's commits as this run's.
    run.write("run.json", {"slug": slug, "request": request, "started_at": now(), "launch_cwd": cwd,
                           "launch_branch": prep.get("branch"), "start_commit": gitout("rev-parse", "HEAD", cwd=cwd),
                           "harness": harness or detect_harness(), "session_id": session_id(), "finished": False})
    # A worktree that another tool made, such as workmux for a deliverable, has none of the
    # ignored files the tests need; `clerk isolate` copies them into the trees it makes.
    top = gitout("rev-parse", "--show-toplevel", cwd=cwd)
    copied = copy_untracked_build_files(Path(common).parent, top) if top else []
    return {"started": True, "run": slug, "ledger": str(run.dir), "request": request,
            **({"copied": copied} if copied else {}), "next": next_step(Situation.here(slug, harness))}


def bind_breakdown(situation, tasks_file):
    """Bind the breakdown to the run, with its task record and its planned design."""
    tf = Path(resolve_tasks_arg(tasks_file, situation.facts.get("tasks_home") or situation.cwd))
    if not tf.exists():
        raise ClerkError(f"no breakdown at {tasks_file}", 1)
    tf = tf.resolve()
    side = tf.with_suffix(".json")
    if not side.exists():
        raise Refusal({"bound": False, "reason": f"no task record beside {tf} — a breakdown is bound with its tasks/<story>.json; decompose again, or write one by hand from the task sections"}, 1)
    findings = assessment_findings(side, situation.cwd)
    if findings:
        raise Refusal({"bound": False, "reason": "lint certainty-unevidenced reports findings — correct the assessment, do not delete the reference",
                       "findings": findings}, 1)
    planned, design_file = bind_planned_design(situation, tf, side)
    situation.run.put(breakdown={"tasks_file": str(tf), "task_record": str(side),
                           "lint_hash": file_hash(side), "at": now()})
    st = Breakdown.load(side, tf).status()
    return {"bound": True, "tasks_file": str(tf),
            "design": planned["design"] if planned else "not planned: the task record names no design_file",
            "design_file": design_file, "breakdown": st.get("progress"), "gears": st.get("gears")}


def bind_planned_design(situation, tf, side):
    """(planned design, its path) when the task record names one, else (None, None). The
    copy kept in the ledger is the design as planned: the run's later reasons are measured
    against it, and nothing else keeps it once the file changes."""
    record = json.loads(Path(side).read_text())
    name = record.get("design_file")
    planned_design = PlannedDesign(situation.run.dir)
    if not name:
        planned_design.bind_none()
        planned_design.save()
        return None, None
    path = Path(name) if Path(name).is_absolute() else Path(situation.facts.get("tasks_home") or situation.cwd) / name
    if not path.is_file() and (tf.parent / Path(name).name).is_file():
        path = tf.parent / Path(name).name
    planned, errors = load_planned(path)
    if errors:
        raise Refusal({"bound": False, "reason": f"the planned design at {path} does not read", "errors": errors}, 1)
    planned_design.bind(planned, str(path), now())
    planned_design.save()
    return planned, str(path)


def record_pause(situation, n):
    taken = situation.run.done.get("pause") or {}
    taken[str(n)] = {"at": now(), "code_tree": situation.head_ct}
    situation.run.mark("pause", taken)
    return {"done": "pause", "n": n}


def record_design_check(situation, change, fixed):
    planned_design = PlannedDesign(situation.run.dir)
    if planned_design.confirm(change, fixed, situation.head_ct, now()) is None:
        raise ClerkError(f"no design change {change} in this run", 1)
    planned_design.save()
    return {"done": "design-check", "id": change, "fixed": fixed}


def record_match_request(situation, guarded_by=None, no_guard=None):
    situation.run.record_claim("match-request", situation.head_ct, guarded_by=guarded_by, no_guard=no_guard)
    return {"done": "match-request", **({"guarded_by": guarded_by} if guarded_by else {"no_guard": no_guard})}


def record_verify_run(situation):
    situation.run.record_claim("verify-run", situation.head_ct)
    return {"done": "verify-run"}


def record_learn(situation, none):
    situation.run.mark("learn", {"none": none, "at": now()})
    return {"done": "learn", "none": none}


def record_merged_outside(situation, reason):
    """Close the land step of a run whose branch merged outside clerk, with the reason and
    the steps that the merge skipped."""
    b = situation.run_branch()
    if b["exists"] and not b["merged"]:
        raise Refusal({"done": False, "reason": f"{situation.run.slug} is not merged into {situation.default or 'the default branch'}; "
                                                f"`clerk land` lands it"}, 3)
    skipped = skipped_steps(situation)
    situation.run.put(land={"landed": True, "merged_outside": reason, "skipped": skipped, "at": now()})
    return {"done": "land", "merged_outside": reason, "skipped": skipped}


def remove_run(slug):
    """Abandon a run: its ledger goes."""
    cwd = os.getcwd()
    common = gitout("rev-parse", "--path-format=absolute", "--git-common-dir", cwd=cwd)
    if not common:
        raise ClerkError("not a git repository")
    run = Run(runs_root(common) / slug)
    if not run.exists():
        raise ClerkError(f"no run '{slug}'")
    for p in run.dir.iterdir():
        p.unlink()
    run.dir.rmdir()
    return {"removed": slug}
