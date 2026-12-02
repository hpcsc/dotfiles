"""The step table of an implement run: each row answers whether it is done, and if not,
why and what does it.

`clerk step` reads the rows from the top and returns the first that is not done, with the
method text for it. There is no counter: position is recomputed on every call from git
state and the ledger, so a stopped run continues with the same call and the model cannot
move past a step by saying so. Receipts and acceptances are compared by code tree, the
HEAD tree minus the breakdown files under tasks/, so a tasks/-only commit — the
section, the archive — does not send a run back to the suite.
"""

import hashlib
import json
import os
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path

from clerk_audit import Audit
from clerk_lib import CLERK, ClerkError, Refusal, copy_untracked_build_files, git, gitout, worktree_for
from clerk_method import Renderer
from clerk_planned_design import PlannedDesign, load_planned
from clerk_repo import (Repo, archive_record, breakdown_side, clear_archive_record, find_archived, prepare,
                        resolve_tasks_arg)
from clerk_tasks import assessment_findings, load_task_record, next_task, status_of
from clerk_verify import verify
from clerk_ledger import (Run, age_seconds, build_ctx, detect_harness, fixup_ambiguities, gear, guidelines_read,
                          is_ancestor, learn_written, now, open_run_summaries, receipt_state, ref_exists,
                          run_summary, runner_view, runs_root, session_id, task_signals)

MATCH_QUESTIONS = [
    "What does the request ask for that this branch does not do?",
    "Where does the branch satisfy a task's acceptance criteria by measuring a proxy for what was asked rather than the thing itself?",
    "Where did a criterion the request stated as a category become a list in the breakdown? Check the list against the source that defines the set.",
    "Which test fails when a criterion is violated? Name one per criterion, and make the headline one fail.",
]


# --------------------------------------------------------------------------------
# Instructions — the method text for a step, or a built-in summary of it
# --------------------------------------------------------------------------------

# The method's step files are the instructions, and `clerk step` prints the one for the
# step it returns. Only two steps have no file: `start`, because a run that has not
# opened has nothing to render yet, and `finished`, which is a sentence. Every other
# step used to carry a built-in copy of its text as well, for a machine without the
# method — a second source, and it drifted from the first within a week.
BUILTIN = {
    "start": "No run is open here. Record the request verbatim: `clerk step start <kebab-slug> --request \"<the request>\"`. The slug becomes the branch name.",
    "finished": "The run is complete.",
}


def method_dir():
    return Path(os.environ.get("CLERK_METHOD_DIR") or Path.home() / ".config" / "ai" / "method" / "implement")


def render_method(text, harness):
    """One step file with its markers resolved for one harness, by the same resolver
    `gen-skills.sh` renders whole bodies with. A missing fragment is marked in place
    rather than fatal: a step printed mid-run is worth more with a hole named than not
    printed at all."""
    mdir = method_dir()
    return Renderer(mdir.parent, mdir / "variants" / harness, strict=False).render_text(text).strip("\n")


# The gears pause is a moment inside the build step, and the method text for it is the
# build step's; the built-in summary says what to show and where to stop.
STEP_TEXT_ALIAS = {"pause": "build"}

# How long a printed text is taken to still be in the caller's view. Claude Code names
# its session, so a new session is told apart outright; a harness that does not gets
# the window alone.
SHOWN_FOR = 2 * 60 * 60


def instructions_for(step_id, harness):
    p = method_dir() / "steps" / f"{STEP_TEXT_ALIAS.get(step_id, step_id)}.md"
    if p.exists():
        return render_method(p.read_text(), harness)
    if step_id in BUILTIN:
        return BUILTIN[step_id]
    return (f"no method text for the {step_id} step: {p} does not exist. `done_by` names "
            f"the command that moves the run on; set CLERK_METHOD_DIR to the implement "
            f"method directory for the full text.")


def instructions_text(ctx, step_id):
    """(text, elided) — the method text in full the first time this session reaches a
    step, and a one-line pointer while the same text would only be repeated. The task
    text is ten kilobytes and the task row comes back once per task; printing it every
    time was most of what a run paid clerk for, and all of it sat in the caller's context
    already. The pointer goes only to the session that saw the text, within SHOWN_FOR;
    `--full` prints it again on demand, after a context compaction say."""
    key = STEP_TEXT_ALIAS.get(step_id, step_id)
    text = instructions_for(step_id, ctx.harness)
    if ctx.run is None or ctx.full or step_id in BUILTIN:
        return text, False
    shown = ctx.run.read("shown.json") or {}
    if (shown.get("text") == key and shown.get("session") == session_id()
            and age_seconds(shown.get("at")) < SHOWN_FOR):
        return (f"unchanged: the {key} step's text was printed by the reply that first reached this "
                f"step, and `done_by` says what to run; `clerk step --full` prints it again"), True
    if not ctx.read_only:
        ctx.run.write("shown.json", {"text": key, "at": now(), "session": session_id()})
    return text, False


# --------------------------------------------------------------------------------
# The step table. Each row answers: is it done, and if not, why and what does it.
# --------------------------------------------------------------------------------

def row(step_id, done, **fields):
    r = {"step": step_id, "done": done}
    r.update(fields)
    return r


def breakdown_files(ctx):
    """(tasks_file, task record, archived) for the bound breakdown. `clerk land` moves both
    into tasks/completed/, and a run that has landed still reads them from there."""
    bd = ctx.run.section("breakdown")
    if not bd:
        return None, None, False
    tf, side = Path(bd["tasks_file"]), Path(breakdown_side(bd))
    if tf.exists():
        return tf, side, False
    atf = find_archived(tf, legacy=True)
    if atf:
        return atf, atf.with_suffix(".json"), True
    return tf, side, False


def task_record_tasks(ctx):
    bd = ctx.run.section("breakdown")
    if not bd:
        return None, None
    _, side, _ = breakdown_files(ctx)
    if not side.exists():
        return bd, None
    return bd, json.loads(side.read_text()).get("tasks", [])


def row_ground(ctx):
    rec = guidelines_read(ctx.run) or ctx.run.done.get("ground")
    if rec and rec.get("caller"):
        return row("ground", True, caller=rec["caller"], source=rec.get("source", "asserted"))
    if not ctx.prepare.get("clean"):
        return row("ground", False, blocked=True, stop=True,
                   reason="the tree is dirty — never build on top of someone else's loose work; stop and ask",
                   why_not_done="tree dirty")
    return row("ground", False,
               why_not_done="no `clerk guidelines --caller <pattern>` has run for this run",
               done_by="clerk guidelines; then clerk guidelines --caller <pattern> --only [--dom] [--state]; then clerk step. "
                       "(A repo with no guidelines directory: clerk step done ground --caller <pattern>)")


def run_branch(ctx):
    """Where the run's branch stands, resolved once per call: whether it still exists,
    whether the default branch already contains it, and which worktree holds it. The
    isolate and land rows and `landed_elsewhere` each derived a part of this on their own."""
    if ctx.branch_state is None:
        slug = ctx.run.slug
        ctx.branch_state = {"exists": ref_exists(slug, ctx.cwd),
                            "merged": bool(ctx.default) and is_ancestor(slug, ctx.default, ctx.cwd),
                            "worktree": worktree_for(slug, ctx.prepare.get("worktrees"))}
    return ctx.branch_state


def landed_elsewhere(ctx):
    """True when the run has left its branch for a reason the table accepts: the branch
    was merged or deleted, or its worktree holds the archive record."""
    bd = ctx.run.section("breakdown")
    if not bd:
        return False
    b = run_branch(ctx)
    if not b["exists"] or b["merged"]:
        return True
    if b["worktree"]:
        gd = gitout("rev-parse", "--absolute-git-dir", cwd=b["worktree"])
        return bool(gd) and bool(archive_record(Path(gd) / "clerk", bd["tasks_file"]))
    return False


def row_isolate(ctx):
    slug = ctx.run.slug
    if ctx.branch == slug:
        in_place = bool(ctx.flags.get("in_place"))
        mode = "worktree" if ctx.in_worktree else "in-place"
        fallback = (not ctx.in_worktree) and (not in_place)
        return row("isolate", True, mode=mode, fallback=fallback, path=ctx.build_tree)
    if landed_elsewhere(ctx):
        return row("isolate", True, mode="landed", note="the run has left its branch; it landed")
    b = run_branch(ctx)
    if b["exists"]:
        wt = b["worktree"]
        if wt:
            return row("isolate", False, action="enter", path=wt,
                       why_not_done=f"the run's worktree is {wt} and this call is not in it",
                       done_by=f"enter {wt} (EnterWorktree with that path on Claude Code; cd elsewhere), then clerk step")
        return row("isolate", False, action="switch",
                   why_not_done=f"branch {slug} exists with no worktree; this run builds in place",
                   done_by=f"clerk isolate {slug} — it returns the step that follows as next")
    if ctx.flags.get("in_place"):
        return row("isolate", False, action="branch",
                   why_not_done="in_place is on and the run has no branch yet",
                   done_by=f"clerk isolate {slug} — it returns the step that follows as next")
    return row("isolate", False, action="worktree",
               why_not_done="the run has no worktree yet",
               done_by=f"clerk isolate {slug}; enter the path it reports; then clerk step")


def file_hash(path):
    return hashlib.sha1(Path(path).read_bytes()).hexdigest()


def row_decompose(ctx):
    bd = ctx.run.section("breakdown")
    resume = ctx.prepare.get("resume")
    if not bd:
        return row("decompose", False,
                   why_not_done="no breakdown is bound to this run",
                   resume=resume, breakdowns=ctx.prepare.get("breakdowns"),
                   done_by="clerk step done decompose --tasks-file <tasks/<story>.md> [--approved]")
    tf, side, archived = breakdown_files(ctx)
    if archived:
        return row("decompose", True, tasks_file=str(tf), task_record=str(side), archived=True)
    if not side.exists():
        return row("decompose", False, tasks_file=bd["tasks_file"],
                   why_not_done=f"no task record at {side} — a breakdown is bound with its tasks/<story>.json",
                   done_by=f"decompose again, or write the task record by hand from the task sections; then clerk step done decompose --tasks-file {bd['tasks_file']}")
    if file_hash(side) != bd.get("lint_hash"):
        findings = assessment_findings(side, ctx.cwd)
        if findings:
            return row("decompose", False, tasks_file=bd["tasks_file"], findings=findings,
                       why_not_done="the task record changed and `lint certainty-unevidenced` now reports findings",
                       done_by="correct the assessments, then clerk step done decompose --tasks-file again")
    if ctx.flags.get("review_breakdown") and not bd.get("approved"):
        return row("decompose", False, stop=True, tasks_file=bd["tasks_file"],
                   why_not_done="review_breakdown is on and the breakdown is not approved",
                   done_by=f"show the breakdown and wait for approval; then clerk step done decompose --tasks-file {bd['tasks_file']} --approved")
    return row("decompose", True, tasks_file=bd["tasks_file"], task_record=breakdown_side(bd))


def pending_design_check(ctx, tasks):
    """The first design change whose task is done and that no design check has judged."""
    done = {t["n"] for t in tasks if t.get("done") is True}
    return PlannedDesign(ctx.run.dir).unconfirmed(done)


def row_build(ctx):
    tf, side, _ = breakdown_files(ctx)
    if tf is None or not side.exists():
        return row("build", False, why_not_done="no task record to read tasks from")
    tasks = load_task_record(side).get("tasks") or []
    # `next_task` owns which task is ready — the dependency rule is applied, not repeated.
    nx = next_task(tasks)
    total, remaining = nx.get("total", 0), nx.get("remaining", 0)
    progress = {"done": total - remaining, "total": total, "remaining": remaining, "blocked": nx.get("blocked", 0)}
    # Before the next task, which would build on the change.
    change = pending_design_check(ctx, tasks)
    if change:
        return row("design-check", False, change=change, progress=progress,
                   tree_dirty=not ctx.prepare.get("clean"),
                   why_not_done=f"design change {change['id']} (`{change['name']}`) has no design check",
                   done_by=f"commit the task if it is not committed; clerk design prompt {change['id']}; "
                           f"spawn one agent with that prompt; fix what it finds with clerk fixup; "
                           f"clerk design words --file <its table>; then clerk step done design-check "
                           f"{change['id']} [--fixed]")
    if nx.get("done"):
        return row("build", True, progress=progress)
    cur = nx.get("task")
    if cur is None:
        return row("build", False, blocked=True, stop=True, progress=progress,
                   reason="open tasks remain but none is unblocked — the dependency graph has a cycle or names a task that is not there",
                   why_not_done="no ready task")
    n = cur["n"]
    gears = bool(ctx.flags.get("gears"))
    certainty = cur.get("certainty")
    blast = cur.get("blast_radius")
    signals, order = task_signals(ctx.run)
    g = gear(signals, order)
    reasons = [r for r, hit in (("certainty low", certainty == "low"), ("blast radius high", blast == "high"),
                                ("the run downshifted", g == "low")) if hit]
    pauses = gears and bool(reasons)
    shown = str(n) in (ctx.run.done.get("pause") or {})
    fields = dict(n=n, task=cur, certainty=certainty, blast_radius=blast,
                  unassessed=(certainty is None and blast is None), gear=g,
                  last_task_signals=(signals.get(order[-1]) if order else None),
                  tree_dirty=not ctx.prepare.get("clean"), progress=progress,
                  commit_skill=ctx.prepare.get("commit_skill"))
    if pauses and not shown:
        return row("pause", False, stop=True,
                   why_not_done=f"task {n} pauses after its tests ({', '.join(reasons)}) and they were not shown",
                   done_by=f"write the tests, run them red, show the assertions, stop; then clerk step done pause {n}",
                   **fields)
    return row("build", False, pause_after_tests=pauses,
               why_not_done=f"task {n} is open",
               done_by=f"clerk finish {n} [--retried] -- <files> (it lints the staged set and returns the step after the commit as after_commit); commit with the {fields['commit_skill']} skill; then act on after_commit",
               **fields)


def row_suite(ctx):
    fresh, rec, why = receipt_state(ctx)
    if fresh:
        return row("suite", True, receipt={"sha": rec["sha"], "command": rec["command"], "at": rec.get("at")})
    cmd = ctx.prepare.get("test_command")
    return row("suite", False, why_not_done=why, test_command=cmd, build_tree=ctx.build_tree,
               done_by=f"run `{cmd}` in {ctx.build_tree}, capturing output and appending clerk_exit=$? to it; clerk receipt --command \"{cmd}\" --passed --output-file <file>")


def row_audit(ctx):
    audit = Audit(ctx.run)
    rounds = audit.rounds
    accepted = audit.acceptance
    fields = dict(request=ctx.run.meta.get("request"), base=ctx.prepare.get("base"),
                  test_commands=ctx.prepare.get("test_commands"),
                  rounds_planned=audit.rounds_planned, rounds_done=len(rounds),
                  last_round_fresh=bool(rounds) and rounds[-1].get("code_tree") == ctx.head_ct)
    if accepted and accepted.holds_at(ctx.head_ct):
        return row("audit", True, rounds_done=len(rounds), accepted_at=accepted.at)
    live = audit.live
    runner = runner_view(live)
    if runner:
        fields["runner"] = runner
    if runner and runner["alive"]:
        why = (f"round {live['round']} is running: pid {runner['pid']}, in {runner['phase']} — "
               f"`clerk audit wait` waits for it and ends on its summary")
    elif runner and not runner.get("finished_at"):
        why = (f"round {live['round']} is in flight but its runner (pid {runner['pid']}) is gone — "
               f"it entered {runner['phase']} at {runner['started_at']}, {len(runner['landed'])} agent(s) "
               f"kept, {len(runner['in_flight'])} to run again; `clerk audit run` resumes it")
    elif not rounds:
        why = "no audit round is recorded for this run"
    elif not accepted:
        why = f"{len(rounds)} round(s) recorded, findings not yet accepted"
    else:
        why = "the acceptance describes an earlier code tree — the code changed since"
    return row("audit", False, why_not_done=why,
               done_by="clerk audit plan --rounds <n>; audit-implement; clerk audit round --report <json>; fix + clerk fixup + suite + clerk receipt; ...; clerk audit accept",
               **fields)


def row_match_request(ctx):
    claim = ctx.run.claim("match-request")
    base = ctx.prepare.get("base")
    log = gitout("log", "--oneline", f"{base}..HEAD", cwd=ctx.cwd) if base else gitout("log", "--oneline", "-20", cwd=ctx.cwd)
    fields = dict(request=ctx.run.meta.get("request"), log=(log or "").splitlines(), questions=MATCH_QUESTIONS)
    if claim and claim.holds_at(ctx.head_ct):
        return row("match-request", True)
    why = "the request was not re-read against this code tree" if not claim else "matched at an earlier code tree — the code changed since"
    return row("match-request", False, why_not_done=why,
               done_by='clerk step done match-request --guarded-by "<the test that failed when you broke the headline>"',
               **fields)



def row_verify_run(ctx):
    # A pass is recorded at its code tree, so the tasks/-only commits that follow — the
    # archive — does not send the run back through the checks, and a run that
    # has landed is not re-verified.
    passed = ctx.run.claim("verify-clean")
    if passed and passed.holds_at(ctx.head_ct):
        return row("verify-run", True, cached=True)
    tf, _, archived = breakdown_files(ctx)
    data = verify(str(tf) if tf is not None and not archived else None, ctx.cwd)
    clean = bool(data.get("clean"))
    not_checked = data.get("not_checked", [])
    if not ctx.read_only:
        # Which check fired, every time the step asks. The event log records that `clerk
        # verify` ran and what it exited, and answering "is this step worth its blocks"
        # needs the rules — twelve runs of ledgers could say it blocked 53 times out of 60
        # and not say what any of them was.
        findings = data.get("findings") or []
        ctx.run.append("verify-log.jsonl", {
            "at": now(), "code_tree": ctx.head_ct, "clean": clean,
            "blocks": sorted({f.get("check") for f in findings if f.get("severity") == "block"}),
            "warns": sorted({f.get("check") for f in findings if f.get("severity") != "block"}),
            "not_checked": len(not_checked), "hints": len(data.get("hints") or [])})
    reviewed = ctx.run.claim("verify-run")
    reviewed_ok = bool(reviewed) and reviewed.holds_at(ctx.head_ct)
    if clean and (not not_checked or reviewed_ok):
        if not ctx.read_only:
            ctx.run.record_claim("verify-clean", ctx.head_ct, not_checked=not_checked)
        return row("verify-run", True, findings=data.get("findings", []), not_checked=not_checked)
    if not clean:
        why = "clerk verify reports a block"
        done_by = "fix the block; then clerk step"
    else:
        why = "clerk verify left checks in not_checked that need judgment"
        done_by = ("spawn run-verifier, passing it the `not_checked` list verbatim so it works "
                   "those gaps rather than the whole branch; then clerk step done verify-run")
    return row("verify-run", False, why_not_done=why,
               verify=data, done_by=done_by)


def fast_forward_at(ctx):
    """When the default branch fast-forwarded to the branch of the run, from its reflog, or
    None. A run in a worktree lands by a fast-forward that runs outside `clerk land`, so
    its land record cannot say that it landed."""
    out = gitout("reflog", "show", "--date=unix", "--format=%gd%x09%gs", f"refs/heads/{ctx.default}", cwd=ctx.cwd) or ""
    for line in out.splitlines():
        selector, _, subject = line.partition("\t")
        if subject == f"merge {ctx.run.slug}: Fast-forward":
            seconds = selector[selector.rfind("{") + 1:].rstrip("}")
            if seconds.isdigit():
                return datetime.fromtimestamp(int(seconds), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return None


def row_land(ctx):
    slug = ctx.run.slug
    stamp = ctx.run.section("land")
    if stamp and stamp.get("landed"):
        return row("land", True, archived=True, integrated=True, source="the run's land record")
    if ctx.branch == slug:
        bd = ctx.run.section("breakdown")
        archived = bool(stamp) or bool(bd and archive_record(Path(ctx.git_dir) / "clerk", bd["tasks_file"]))
        if not archived:
            return row("land", False, action="archive", why_not_done="the breakdown is not archived",
                       integrate=ctx.flags.get("integrate"),
                       done_by="clerk land [--integrate|--no-integrate] — it returns the step that follows as next")
        integrate = stamp.get("integrate") if stamp else ctx.flags.get("integrate")
        if integrate and ctx.in_worktree:
            return row("land", False, action="leave",
                       why_not_done="archived; integration is on and cannot finish from inside the worktree",
                       done_by=f"leave the worktree keeping the branch (ExitWorktree keep on Claude Code), run the command `clerk land` printed in {ctx.repo_root}, then clerk step --run {slug} there")
        return row("land", True, archived=True, integrated=False)
    b = run_branch(ctx)
    if not b["exists"]:
        if stamp and stamp.get("integrate") and not ctx.read_only:
            at = fast_forward_at(ctx)
            if at:
                ctx.run.put(land={**stamp, "landed": True, "at": at})
        return row("land", True, archived=True, integrated=True)
    wt = b["worktree"]
    if b["merged"]:
        if wt:
            return row("land", False, action="cleanup", why_not_done=f"merged; the worktree at {wt} remains",
                       done_by=f"git worktree remove {wt} && git branch -d {slug}; then clerk step --run {slug}")
        return row("land", False, action="cleanup", why_not_done=f"merged; branch {slug} remains",
                   done_by=f"git branch -d {slug}; then clerk step --run {slug}")
    if ctx.default and ctx.branch != ctx.default:
        return row("land", False, action="switch",
                   why_not_done=f"archived on {slug}, but the main checkout is on {ctx.branch or 'a detached HEAD'}, "
                                f"and the fast-forward moves the branch that the main checkout holds",
                   done_by=f"ask the person who uses the main checkout to put it back on {ctx.default}; then clerk step --run {slug}")
    if ctx.default and not is_ancestor(ctx.default, slug, ctx.cwd):
        where = f"in {wt}" if wt else f"on {slug}"
        return row("land", False, action="rebase",
                   why_not_done=f"archived on {slug}, but {ctx.default} has commits that {slug} lacks, so it cannot fast-forward",
                   done_by=f"{where}, run clerk land --integrate: it rebases onto {ctx.default} and asks for the suite again; then clerk step there")
    cmd = f"git -C {ctx.repo_root} merge --ff-only {slug}"
    if wt:
        cmd += f" && git -C {ctx.repo_root} worktree remove {wt}"
    cmd += f" && git -C {ctx.repo_root} branch -d {slug}"
    return row("land", False, action="merge", why_not_done=f"archived on {slug}, not yet on {ctx.default}",
               done_by=f"{cmd}; then clerk step --run {slug}")


def breakdown_signals(ctx):
    """What this run observed about the breakdown, for the reflection: the tasks it
    called routine that were not, the ones it called hard that were, and the fixups that
    found a task boundary drawn across one file."""
    _, tasks = task_record_tasks(ctx)
    signals, order = task_signals(ctx.run)
    by_n = {t["n"]: t for t in (tasks or [])}
    hard = lambda n: bool(signals.get(n, {}).get("retried") or signals.get(n, {}).get("lint_findings"))
    return {
        "signals": {str(n): signals[n] for n in sorted(signals)},
        "high_certainty_but_hard": [n for n in order if by_n.get(n, {}).get("certainty") == "high" and hard(n)],
        "low_certainty_but_clean": [n for n in order if by_n.get(n, {}).get("certainty") == "low" and not hard(n)],
        "fixup_ambiguous": fixup_ambiguities(ctx.run),
    }


def row_learn(ctx):
    rec = learn_written(ctx.run) or ctx.run.done.get("learn")
    if rec:
        return row("learn", True, none=bool(rec.get("none")), source=rec.get("source", "asserted"))
    # Merged and deleted without clerk ever being told: nobody is coming back to write a
    # learning for a run they finished elsewhere, and holding it open is how a ledger
    # stays open for months. A run that DID reach `land` keeps its learn step, because
    # land hands it over as the next thing to do and the reader is still there.
    if not ctx.run.section("land") and not run_branch(ctx)["exists"] and landed_elsewhere(ctx):
        return row("learn", True, none=False, source="skipped: merged and deleted outside clerk")
    return row("learn", False, why_not_done="no learning was written for this run",
               learnings_path=ctx.prepare.get("learnings_path"), breakdown_signals=breakdown_signals(ctx),
               done_by=f"clerk learn list; clerk learn add --type ... --title ... --learning ... --apply-when ... --feature {ctx.run.slug}; "
                       f"or, for a run with nothing that generalises: clerk step done learn --none")


ROWS = [("ground", row_ground), ("isolate", row_isolate), ("decompose", row_decompose), ("build", row_build),
        ("suite", row_suite), ("audit", row_audit), ("match-request", row_match_request),
        ("verify-run", row_verify_run), ("land", row_land), ("learn", row_learn)]


def active_rows(ctx):
    """A run that has left its branch by landing is past everything the branch held: only
    the integration and the learnings remain, and both are read from the main checkout."""
    if ctx.branch != ctx.run.slug and landed_elsewhere(ctx):
        return [(n, f) for n, f in ROWS if n in ("land", "learn")]
    return ROWS


def evaluate(ctx):
    """The first row that is not done, or the finished marker."""
    for _, fn in active_rows(ctx):
        r = fn(ctx)
        if not r["done"]:
            return r
    return row("finished", True)


def next_step(ctx):
    """The step that follows, as `clerk step` would print it. Returned by every command
    that closes a step — --start, each --done, audit accept — so the caller acts on it
    instead of asking for it in a second call. The one write is the run's own
    `finished` and the commit it ends on, stamped the first time the table is walked to
    its end."""
    r = evaluate(ctx)
    if r["step"] == "finished" and not ctx.run.finished and not ctx.read_only:
        # The commit the run handed over. What changes after it is what a person corrected.
        ctx.run.put(finished=True, finished_at=now(), finished_commit=ctx.head)
    if r["step"] == "finished":
        r["stats"] = run_stats_text(ctx)
    return present(ctx, r)


def run_stats_text(ctx):
    """The run's time and token table, for the closing message. A failure here is
    reported in place of the table, never as a failed `clerk step`."""
    try:
        import clerk_stats
        return clerk_stats.render(clerk_stats.collect(ctx.run, ctx.run.meta.get("launch_cwd") or ctx.cwd))
    except Exception as e:  # noqa: BLE001
        return f"(statistics unavailable: {e})"


# What the caller reads from `facts`: the repo as prepare resolved it, minus what clerk
# keeps for itself — the receipt, the run, the worktrees, the breakdown list, the code
# tree (its own field). Every row already carries the fact it turns on, so the rest is
# orientation; the rest was also a third of every reply, repeated on every call.
FACTS_KEYS = ("repo_root", "build_tree", "in_worktree", "branch", "default_branch", "base", "clean",
              "languages", "test_commands", "test_command", "go_tool_prefix", "project_guidelines",
              "learnings_path", "learnings_path_source", "commit_skill",
              "tasks_file", "tasks_home", "tasks_tracked", "flags", "flag_sources", "resume")


def facts_for(ctx):
    return {k: ctx.prepare.get(k) for k in FACTS_KEYS if k in ctx.prepare}


_CLERK_SUB = re.compile(r"\bclerk ([a-z][a-z-]*)")
_USAGE = {}


def usage_block(text):
    """The USAGE section of a `--help`: the heading, then the indented lines under it.
    Every command writes it that way, and tests/clerk-step-test.sh holds them to it."""
    lines = (text or "").splitlines()
    for i, line in enumerate(lines):
        if line.strip() != "USAGE":
            continue
        block = []
        for x in lines[i + 1:]:
            if x.strip() and not x.startswith((" ", "\t")):
                break
            block.append(x)
        return "\n".join(block).strip("\n") or None
    return None


def command_usage(done_by):
    """How to call every clerk command this step names. A run spent one round trip on
    `--help` before its first use of each of six of them, and the model is reading the
    step's text at that moment anyway."""
    out = {}
    for sub in dict.fromkeys(_CLERK_SUB.findall(done_by or "")):
        if sub == "step":
            continue
        if sub not in _USAGE:
            r = subprocess.run([str(CLERK), sub, "--help"], capture_output=True, text=True)
            _USAGE[sub] = usage_block(r.stdout)
        if _USAGE[sub]:
            out[sub] = _USAGE[sub]
    return out


def present(ctx, r):
    out = {"run": ctx.run.slug, "step": r["step"]}
    for k, v in r.items():
        if k in ("step", "done"):
            continue
        out[k] = v
    out.setdefault("stop", False)
    out.setdefault("blocked", False)
    out["code_tree"] = ctx.head_ct
    out["harness"] = ctx.harness
    out["instructions"], out["instructions_elided"] = instructions_text(ctx, r["step"])
    if not out["instructions_elided"]:
        usage = command_usage(r.get("done_by"))
        if usage:
            out["usage"] = usage
    out["facts"] = facts_for(ctx)
    return out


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
            **({"copied": copied} if copied else {}), "next": next_step(build_ctx(slug, harness))}


def bind_breakdown(ctx, tasks_file, approved=False):
    """Bind the breakdown to the run, with its task record and its planned design. A
    breakdown that was approved once stays approved."""
    tf = Path(resolve_tasks_arg(tasks_file, ctx.prepare.get("tasks_home") or ctx.cwd))
    if not tf.exists():
        raise ClerkError(f"no breakdown at {tasks_file}", 1)
    tf = tf.resolve()
    side = tf.with_suffix(".json")
    if not side.exists():
        raise Refusal({"bound": False, "reason": f"no task record beside {tf} — a breakdown is bound with its tasks/<story>.json; decompose again, or write one by hand from the task sections"}, 1)
    findings = assessment_findings(side, ctx.cwd)
    if findings:
        raise Refusal({"bound": False, "reason": "lint certainty-unevidenced reports findings — correct the assessment, do not delete the reference",
                       "findings": findings}, 1)
    planned, design_file = bind_planned_design(ctx, tf, side)
    prev = ctx.run.section("breakdown") or {}
    approved = bool(approved) or bool(prev.get("approved"))
    ctx.run.put(breakdown={"tasks_file": str(tf), "task_record": str(side), "approved": approved,
                           "lint_hash": file_hash(side), "at": now()})
    st = status_of(str(tf), str(side), False)
    return {"bound": True, "tasks_file": str(tf), "approved": approved,
            "design": planned["design"] if planned else "not planned: the task record names no design_file",
            "design_file": design_file, "breakdown": st.get("progress"), "gears": st.get("gears")}


def bind_planned_design(ctx, tf, side):
    """(planned design, its path) when the task record names one, else (None, None). The
    copy kept in the ledger is the design as planned: the run's later reasons are measured
    against it, and nothing else keeps it once the file changes."""
    record = json.loads(Path(side).read_text())
    name = record.get("design_file")
    planned_design = PlannedDesign(ctx.run.dir)
    if not name:
        planned_design.bind_none()
        planned_design.save()
        return None, None
    path = Path(name) if Path(name).is_absolute() else Path(ctx.prepare.get("tasks_home") or ctx.cwd) / name
    if not path.is_file() and (tf.parent / Path(name).name).is_file():
        path = tf.parent / Path(name).name
    planned, errors = load_planned(path)
    if errors:
        raise Refusal({"bound": False, "reason": f"the planned design at {path} does not read", "errors": errors}, 1)
    planned_design.bind(planned, str(path), now())
    planned_design.save()
    return planned, str(path)


def step_status(ctx):
    """Every row, evaluated in order and only up to the first that is not done: every later
    row reads state the earlier ones produce, and verify runs git grep over the diff. The
    context is read-only, so looking records nothing."""
    if ctx.run is None:
        return {"run": None, "step": "start", "open_runs": open_run_summaries(ctx)}
    rows = []
    current = "finished"
    active = dict(active_rows(ctx))
    for name, fn in ROWS:
        if name not in active:
            rows.append({"step": name, "done": True, "note": "landed"})
            continue
        if current != "finished":
            rows.append({"step": name, "done": None})
            continue
        r = fn(ctx)
        rows.append({k: v for k, v in r.items() if k in ("step", "done", "why_not_done", "n", "mode", "fallback", "path", "progress", "blocked")})
        if not r["done"]:
            current = r["step"]
    return {"run": ctx.run.slug, "request": ctx.run.meta.get("request"), "finished": ctx.run.finished,
            "current": current, "rows": rows}


def current_step(ctx):
    """The next step, or `start` when no run is open here."""
    if ctx.run is None:
        return {"run": None, "step": "start", "stop": False, "blocked": False,
                "why_not_done": "no run is open for this branch",
                "done_by": "clerk step start <slug> --request \"<the request, verbatim>\"",
                "open_runs": open_run_summaries(ctx), "resume": ctx.prepare.get("resume"),
                "instructions": instructions_for("start", ctx.harness), "facts": facts_for(ctx)}
    return next_step(ctx)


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
