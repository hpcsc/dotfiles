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

from clerk.domain.audit import Audit
from clerk.domain.evidence import fixup_ambiguities, gear, guidelines_read, learn_written, task_signals
from clerk.domain.ledger import age_seconds, is_ancestor, now, receipt_state, ref_exists, session_id
from clerk.domain.situation import open_run_summaries
from clerk.base.lib import CLERK, gitout, worktree_for
from clerk.procedures.method import Renderer
from clerk.domain.planned_design import PlannedDesign
from clerk.base.repo import archive_record, breakdown_side, find_archived
from clerk.procedures.tasks import assessment_findings, load_task_record, next_task
from clerk.procedures.verify import verify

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


def instructions_text(situation, step_id):
    """(text, elided) — the method text in full the first time this session reaches a
    step, and a one-line pointer while the same text would only be repeated. The task
    text is ten kilobytes and the task row comes back once per task; printing it every
    time was most of what a run paid clerk for, and all of it sat in the caller's context
    already. The pointer goes only to the session that saw the text, within SHOWN_FOR;
    `--full` prints it again on demand, after a context compaction say."""
    key = STEP_TEXT_ALIAS.get(step_id, step_id)
    text = instructions_for(step_id, situation.harness)
    if situation.run is None or situation.full or step_id in BUILTIN:
        return text, False
    shown = situation.run.read("shown.json") or {}
    if (shown.get("text") == key and shown.get("session") == session_id()
            and age_seconds(shown.get("at")) < SHOWN_FOR):
        return (f"unchanged: the {key} step's text was printed by the reply that first reached this "
                f"step, and `done_by` says what to run; `clerk step --full` prints it again"), True
    if not situation.read_only:
        situation.run.write("shown.json", {"text": key, "at": now(), "session": session_id()})
    return text, False


# --------------------------------------------------------------------------------
# The step table. Each row answers: is it done, and if not, why and what does it.
# --------------------------------------------------------------------------------

def row(step_id, done, **fields):
    r = {"step": step_id, "done": done}
    r.update(fields)
    return r


def breakdown_files(situation):
    """(tasks_file, task record, archived) for the bound breakdown. `clerk land` moves both
    into tasks/completed/, and a run that has landed still reads them from there."""
    bd = situation.run.section("breakdown")
    if not bd:
        return None, None, False
    tf, side = Path(bd["tasks_file"]), Path(breakdown_side(bd))
    if tf.exists():
        return tf, side, False
    atf = find_archived(tf)
    if atf:
        return atf, atf.with_suffix(".json"), True
    return tf, side, False


def task_record_tasks(situation):
    bd = situation.run.section("breakdown")
    if not bd:
        return None, None
    _, side, _ = breakdown_files(situation)
    if not side.exists():
        return bd, None
    return bd, json.loads(side.read_text()).get("tasks", [])


def row_ground(situation):
    rec = guidelines_read(situation.run)
    if rec:
        return row("ground", True, caller=rec["caller"], source=rec["source"])
    if not situation.facts.get("clean"):
        return row("ground", False, blocked=True, stop=True,
                   reason="the tree is dirty — never build on top of someone else's loose work; stop and ask",
                   why_not_done="tree dirty")
    return row("ground", False,
               why_not_done="no `clerk guidelines --caller <pattern>` has run for this run",
               done_by="clerk guidelines; then clerk guidelines --caller <pattern> --only [--dom] [--state]; then clerk step")


def run_branch(situation):
    """Where the run's branch stands, resolved once per call: whether it still exists,
    whether the default branch already contains it, and which worktree holds it. The
    isolate and land rows and `landed_elsewhere` each derived a part of this on their own."""
    if situation.branch_state is None:
        slug = situation.run.slug
        situation.branch_state = {"exists": ref_exists(slug, situation.cwd),
                            "merged": bool(situation.default) and is_ancestor(slug, situation.default, situation.cwd),
                            "worktree": worktree_for(slug, situation.facts.get("worktrees"))}
    return situation.branch_state


def landed_elsewhere(situation):
    """True when the run has left its branch for a reason the table accepts: the branch
    was merged or deleted, or its worktree holds the archive record."""
    bd = situation.run.section("breakdown")
    if not bd:
        return False
    b = run_branch(situation)
    if not b["exists"] or b["merged"]:
        return True
    if b["worktree"]:
        gd = gitout("rev-parse", "--absolute-git-dir", cwd=b["worktree"])
        return bool(gd) and bool(archive_record(Path(gd) / "clerk", bd["tasks_file"]))
    return False


def row_isolate(situation):
    slug = situation.run.slug
    if situation.branch == slug:
        in_place = bool(situation.flags.get("in_place"))
        mode = "worktree" if situation.in_worktree else "in-place"
        fallback = (not situation.in_worktree) and (not in_place)
        return row("isolate", True, mode=mode, fallback=fallback, path=situation.build_tree)
    if landed_elsewhere(situation):
        return row("isolate", True, mode="landed", note="the run has left its branch; it landed")
    b = run_branch(situation)
    if b["exists"]:
        wt = b["worktree"]
        if wt:
            return row("isolate", False, action="enter", path=wt,
                       why_not_done=f"the run's worktree is {wt} and this call is not in it",
                       done_by=f"enter {wt} (EnterWorktree with that path on Claude Code; cd elsewhere), then clerk step")
        return row("isolate", False, action="switch",
                   why_not_done=f"branch {slug} exists with no worktree; this run builds in place",
                   done_by=f"clerk isolate {slug} — it returns the step that follows as next")
    if situation.flags.get("in_place"):
        return row("isolate", False, action="branch",
                   why_not_done="in_place is on and the run has no branch yet",
                   done_by=f"clerk isolate {slug} — it returns the step that follows as next")
    return row("isolate", False, action="worktree",
               why_not_done="the run has no worktree yet",
               done_by=f"clerk isolate {slug}; enter the path it reports; then clerk step")


def file_hash(path):
    return hashlib.sha1(Path(path).read_bytes()).hexdigest()


def row_decompose(situation):
    bd = situation.run.section("breakdown")
    resume = situation.facts.get("resume")
    if not bd:
        return row("decompose", False,
                   why_not_done="no breakdown is bound to this run",
                   resume=resume, breakdowns=situation.facts.get("breakdowns"),
                   done_by="clerk step done decompose --tasks-file <tasks/<story>.md>")
    tf, side, archived = breakdown_files(situation)
    if archived:
        return row("decompose", True, tasks_file=str(tf), task_record=str(side), archived=True)
    if not side.exists():
        return row("decompose", False, tasks_file=bd["tasks_file"],
                   why_not_done=f"no task record at {side} — a breakdown is bound with its tasks/<story>.json",
                   done_by=f"decompose again, or write the task record by hand from the task sections; then clerk step done decompose --tasks-file {bd['tasks_file']}")
    if file_hash(side) != bd.get("lint_hash"):
        findings = assessment_findings(side, situation.cwd)
        if findings:
            return row("decompose", False, tasks_file=bd["tasks_file"], findings=findings,
                       why_not_done="the task record changed and `lint certainty-unevidenced` now reports findings",
                       done_by="correct the assessments, then clerk step done decompose --tasks-file again")
    return row("decompose", True, tasks_file=bd["tasks_file"], task_record=breakdown_side(bd))


def pending_design_check(situation, tasks):
    """The first design change whose task is done and that no design check has judged."""
    done = {t["n"] for t in tasks if t.get("done") is True}
    return PlannedDesign(situation.run.dir).unconfirmed(done)


def row_build(situation):
    tf, side, _ = breakdown_files(situation)
    if tf is None or not side.exists():
        return row("build", False, why_not_done="no task record to read tasks from")
    tasks = load_task_record(side).get("tasks") or []
    # `next_task` owns which task is ready — the dependency rule is applied, not repeated.
    nx = next_task(tasks)
    total, remaining = nx.get("total", 0), nx.get("remaining", 0)
    progress = {"done": total - remaining, "total": total, "remaining": remaining, "blocked": nx.get("blocked", 0)}
    # Before the next task, which would build on the change.
    change = pending_design_check(situation, tasks)
    if change:
        return row("design-check", False, change=change, progress=progress,
                   tree_dirty=not situation.facts.get("clean"),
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
    gears = bool(situation.flags.get("gears"))
    certainty = cur.get("certainty")
    blast = cur.get("blast_radius")
    signals, order = task_signals(situation.run)
    g = gear(signals, order)
    reasons = [r for r, hit in (("certainty low", certainty == "low"), ("blast radius high", blast == "high"),
                                ("the run downshifted", g == "low")) if hit]
    pauses = gears and bool(reasons)
    shown = str(n) in (situation.run.done.get("pause") or {})
    fields = dict(n=n, task=cur, certainty=certainty, blast_radius=blast,
                  unassessed=(certainty is None and blast is None), gear=g,
                  last_task_signals=(signals.get(order[-1]) if order else None),
                  tree_dirty=not situation.facts.get("clean"), progress=progress,
                  commit_skill=situation.facts.get("commit_skill"))
    if pauses and not shown:
        return row("pause", False, stop=True,
                   why_not_done=f"task {n} pauses after its tests ({', '.join(reasons)}) and they were not shown",
                   done_by=f"write the tests, run them red, show the assertions, stop; then clerk step done pause {n}",
                   **fields)
    return row("build", False, pause_after_tests=pauses,
               why_not_done=f"task {n} is open",
               done_by=f"clerk finish {n} [--retried] -- <files> (it lints the staged set and returns the step after the commit as after_commit); commit with the {fields['commit_skill']} skill; then act on after_commit",
               **fields)


def row_suite(situation):
    fresh, rec, why = receipt_state(situation)
    if fresh:
        return row("suite", True, receipt={"sha": rec["sha"], "command": rec["command"], "at": rec.get("at")})
    cmd = situation.facts.get("test_command")
    return row("suite", False, why_not_done=why, test_command=cmd, build_tree=situation.build_tree,
               done_by=f"run `{cmd}` in {situation.build_tree}, capturing output and appending clerk_exit=$? to it; clerk receipt --command \"{cmd}\" --passed --output-file <file>")


def row_audit(situation):
    audit = Audit(situation.run)
    rounds = audit.rounds
    accepted = audit.acceptance
    fields = dict(request=situation.run.meta.get("request"), base=situation.facts.get("base"),
                  test_commands=situation.facts.get("test_commands"),
                  rounds_planned=audit.rounds_planned, rounds_done=len(rounds),
                  last_round_fresh=bool(rounds) and rounds[-1].get("code_tree") == situation.head_ct)
    if accepted and accepted.holds_at(situation.head_ct):
        return row("audit", True, rounds_done=len(rounds), accepted_at=accepted.at)
    live = audit.live
    runner = audit.runner()
    if runner:
        fields["runner"] = runner
    if runner and runner["alive"]:
        why = (f"round {live.number} is running: pid {runner['pid']}, in {runner['phase']} — "
               f"`clerk audit wait` waits for it and ends on its summary")
    elif runner and not runner.get("finished_at"):
        why = (f"round {live.number} is in flight but its runner (pid {runner['pid']}) is gone — "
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


def row_match_request(situation):
    claim = situation.run.claim("match-request")
    base = situation.facts.get("base")
    log = gitout("log", "--oneline", f"{base}..HEAD", cwd=situation.cwd) if base else gitout("log", "--oneline", "-20", cwd=situation.cwd)
    fields = dict(request=situation.run.meta.get("request"), log=(log or "").splitlines(), questions=MATCH_QUESTIONS)
    if claim and claim.holds_at(situation.head_ct):
        return row("match-request", True)
    why = "the request was not re-read against this code tree" if not claim else "matched at an earlier code tree — the code changed since"
    return row("match-request", False, why_not_done=why,
               done_by='clerk step done match-request --guarded-by "<the test that failed when you broke the headline>"',
               **fields)


def row_verify_run(situation):
    # A pass is recorded at its code tree, so the tasks/-only commits that follow — the
    # archive — does not send the run back through the checks, and a run that
    # has landed is not re-verified.
    passed = situation.run.claim("verify-clean")
    if passed and passed.holds_at(situation.head_ct):
        return row("verify-run", True, cached=True)
    tf, _, archived = breakdown_files(situation)
    data = verify(str(tf) if tf is not None and not archived else None, situation.cwd)
    clean = bool(data.get("clean"))
    not_checked = data.get("not_checked", [])
    if not situation.read_only:
        # Which check fired, every time the step asks. The event log records that `clerk
        # verify` ran and what it exited, and answering "is this step worth its blocks"
        # needs the rules — twelve runs of ledgers could say it blocked 53 times out of 60
        # and not say what any of them was.
        findings = data.get("findings") or []
        situation.run.append("verify-log.jsonl", {
            "at": now(), "code_tree": situation.head_ct, "clean": clean,
            "blocks": sorted({f.get("check") for f in findings if f.get("severity") == "block"}),
            "warns": sorted({f.get("check") for f in findings if f.get("severity") != "block"}),
            "not_checked": len(not_checked), "hints": len(data.get("hints") or [])})
    reviewed = situation.run.claim("verify-run")
    reviewed_ok = bool(reviewed) and reviewed.holds_at(situation.head_ct)
    if clean and (not not_checked or reviewed_ok):
        if not situation.read_only:
            situation.run.record_claim("verify-clean", situation.head_ct, not_checked=not_checked)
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


def fast_forward_at(situation):
    """When the default branch fast-forwarded to the branch of the run, from its reflog, or
    None. A run in a worktree lands by a fast-forward that runs outside `clerk land`, so
    its land record cannot say that it landed."""
    out = gitout("reflog", "show", "--date=unix", "--format=%gd%x09%gs", f"refs/heads/{situation.default}", cwd=situation.cwd) or ""
    for line in out.splitlines():
        selector, _, subject = line.partition("\t")
        if subject == f"merge {situation.run.slug}: Fast-forward":
            seconds = selector[selector.rfind("{") + 1:].rstrip("}")
            if seconds.isdigit():
                return datetime.fromtimestamp(int(seconds), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return None


def row_land(situation):
    slug = situation.run.slug
    stamp = situation.run.section("land")
    if stamp and stamp.get("landed"):
        return row("land", True, archived=True, integrated=True, source="the run's land record")
    if situation.branch == slug:
        bd = situation.run.section("breakdown")
        archived = bool(stamp) or bool(bd and archive_record(Path(situation.git_dir) / "clerk", bd["tasks_file"]))
        if not archived:
            return row("land", False, action="archive", why_not_done="the breakdown is not archived",
                       integrate=situation.flags.get("integrate"),
                       done_by="clerk land [--integrate|--no-integrate] — it returns the step that follows as next")
        integrate = stamp.get("integrate") if stamp else situation.flags.get("integrate")
        if integrate and situation.in_worktree:
            return row("land", False, action="leave",
                       why_not_done="archived; integration is on and cannot finish from inside the worktree",
                       done_by=f"leave the worktree keeping the branch (ExitWorktree keep on Claude Code), run the command `clerk land` printed in {situation.repo_root}, then clerk step --run {slug} there")
        return row("land", True, archived=True, integrated=False)
    b = run_branch(situation)
    if not b["exists"]:
        if stamp and stamp.get("integrate") and not situation.read_only:
            at = fast_forward_at(situation)
            if at:
                situation.run.put(land={**stamp, "landed": True, "at": at})
        return row("land", True, archived=True, integrated=True)
    wt = b["worktree"]
    if b["merged"]:
        if wt:
            return row("land", False, action="cleanup", why_not_done=f"merged; the worktree at {wt} remains",
                       done_by=f"git worktree remove {wt} && git branch -d {slug}; then clerk step --run {slug}")
        return row("land", False, action="cleanup", why_not_done=f"merged; branch {slug} remains",
                   done_by=f"git branch -d {slug}; then clerk step --run {slug}")
    if situation.default and situation.branch != situation.default:
        return row("land", False, action="switch",
                   why_not_done=f"archived on {slug}, but the main checkout is on {situation.branch or 'a detached HEAD'}, "
                                f"and the fast-forward moves the branch that the main checkout holds",
                   done_by=f"ask the person who uses the main checkout to put it back on {situation.default}; then clerk step --run {slug}")
    if situation.default and not is_ancestor(situation.default, slug, situation.cwd):
        where = f"in {wt}" if wt else f"on {slug}"
        return row("land", False, action="rebase",
                   why_not_done=f"archived on {slug}, but {situation.default} has commits that {slug} lacks, so it cannot fast-forward",
                   done_by=f"{where}, run clerk land --integrate: it rebases onto {situation.default} and asks for the suite again; then clerk step there")
    cmd = f"git -C {situation.repo_root} merge --ff-only {slug}"
    if wt:
        cmd += f" && git -C {situation.repo_root} worktree remove {wt}"
    cmd += f" && git -C {situation.repo_root} branch -d {slug}"
    return row("land", False, action="merge", why_not_done=f"archived on {slug}, not yet on {situation.default}",
               done_by=f"{cmd}; then clerk step --run {slug}")


def breakdown_signals(situation):
    """What this run observed about the breakdown, for the reflection: the tasks it
    called routine that were not, the ones it called hard that were, and the fixups that
    found a task boundary drawn across one file."""
    _, tasks = task_record_tasks(situation)
    signals, order = task_signals(situation.run)
    by_n = {t["n"]: t for t in (tasks or [])}
    hard = lambda n: bool(signals.get(n, {}).get("retried") or signals.get(n, {}).get("lint_findings"))
    return {
        "signals": {str(n): signals[n] for n in sorted(signals)},
        "high_certainty_but_hard": [n for n in order if by_n.get(n, {}).get("certainty") == "high" and hard(n)],
        "low_certainty_but_clean": [n for n in order if by_n.get(n, {}).get("certainty") == "low" and not hard(n)],
        "fixup_ambiguous": fixup_ambiguities(situation.run),
    }


def row_learn(situation):
    rec = learn_written(situation.run) or situation.run.done.get("learn")
    if rec:
        return row("learn", True, none=bool(rec.get("none")), source=rec.get("source", "asserted"))
    return row("learn", False, why_not_done="no learning was written for this run",
               learnings_path=situation.facts.get("learnings_path"), breakdown_signals=breakdown_signals(situation),
               done_by=f"clerk learn list; clerk learn add --type ... --title ... --learning ... --apply-when ... --feature {situation.run.slug}; "
                       f"or, for a run with nothing that generalises: clerk step done learn --none")


ROWS = [("ground", row_ground), ("isolate", row_isolate), ("decompose", row_decompose), ("build", row_build),
        ("suite", row_suite), ("audit", row_audit), ("match-request", row_match_request),
        ("verify-run", row_verify_run), ("land", row_land), ("learn", row_learn)]


def skipped_steps(situation):
    """The steps after the build that have no record in the ledger. After a merge, the
    rows before them read files that were on the branch, so they cannot be checked."""
    have = {"audit": bool(Audit(situation.run).acceptance), "match-request": bool(situation.run.claim("match-request")),
            "verify-run": bool(situation.run.claim("verify-run") or situation.run.claim("verify-clean"))}
    return [step for step, recorded in have.items() if not recorded]


def row_merged_outside(situation):
    skipped = skipped_steps(situation)
    return row("land", False, action="merged-outside", stop=True, skipped=skipped,
               why_not_done=f"{situation.run.slug} merged outside clerk before its land step"
                            + (f"; these steps have no record: {', '.join(skipped)}" if skipped else ""),
               done_by=f'ask the person who merged it; then clerk step --run {situation.run.slug} done land '
                       f'--merged-outside "<reason>"')


def active_rows(situation):
    """A run that has left its branch by landing is past everything the branch held: only
    the integration and the learnings remain, and both are read from the main checkout. A
    run whose branch merged before its land step stays at land, which names the steps that
    the merge skipped."""
    if situation.branch != situation.run.slug and landed_elsewhere(situation):
        if not situation.run.section("land"):
            return [("land", row_merged_outside)]
        return [(n, f) for n, f in ROWS if n in ("land", "learn")]
    return ROWS


def evaluate(situation):
    """The first row that is not done, or the finished marker."""
    for _, fn in active_rows(situation):
        r = fn(situation)
        if not r["done"]:
            return r
    return row("finished", True)


def next_step(situation):
    """The step that follows, as `clerk step` would print it. Returned by every command
    that closes a step — --start, each --done, audit accept — so the caller acts on it
    instead of asking for it in a second call. The one write is the run's own
    `finished` and the commit it ends on, stamped the first time the table is walked to
    its end."""
    r = evaluate(situation)
    if r["step"] == "finished" and not situation.run.finished and not situation.read_only:
        # The commit the run handed over. What changes after it is what a person corrected.
        situation.run.put(finished=True, finished_at=now(), finished_commit=situation.head)
    if r["step"] == "finished":
        r["stats"] = run_stats_text(situation)
    return present(situation, r)


def run_stats_text(situation):
    """The run's time and token table, for the closing message. A failure here is
    reported in place of the table, never as a failed `clerk step`."""
    try:
        from clerk.procedures import stats
        return stats.render(stats.collect(situation.run, situation.run.meta.get("launch_cwd") or situation.cwd))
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


def facts_for(situation):
    return {k: situation.facts.get(k) for k in FACTS_KEYS if k in situation.facts}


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


def present(situation, r):
    out = {"run": situation.run.slug, "step": r["step"]}
    for k, v in r.items():
        if k in ("step", "done"):
            continue
        out[k] = v
    out.setdefault("stop", False)
    out.setdefault("blocked", False)
    out["code_tree"] = situation.head_ct
    out["harness"] = situation.harness
    out["instructions"], out["instructions_elided"] = instructions_text(situation, r["step"])
    if not out["instructions_elided"]:
        usage = command_usage(r.get("done_by"))
        if usage:
            out["usage"] = usage
    out["facts"] = facts_for(situation)
    return out


def step_status(situation):
    """Every row, evaluated in order and only up to the first that is not done: every later
    row reads state the earlier ones produce, and verify runs git grep over the diff. The
    context is read-only, so looking records nothing."""
    if situation.run is None:
        return {"run": None, "step": "start", "open_runs": open_run_summaries(situation)}
    rows = []
    current = "finished"
    active = dict(active_rows(situation))
    for name, fn in ROWS:
        if name not in active:
            rows.append({"step": name, "done": True, "note": "landed"})
            continue
        if current != "finished":
            rows.append({"step": name, "done": None})
            continue
        r = fn(situation)
        rows.append({k: v for k, v in r.items() if k in ("step", "done", "why_not_done", "n", "mode", "fallback", "path", "progress", "blocked")})
        if not r["done"]:
            current = r["step"]
    return {"run": situation.run.slug, "request": situation.run.meta.get("request"), "finished": situation.run.finished,
            "current": current, "rows": rows}


def current_step(situation):
    """The next step, or `start` when no run is open here."""
    if situation.run is None:
        return {"run": None, "step": "start", "stop": False, "blocked": False,
                "why_not_done": "no run is open for this branch",
                "done_by": "clerk step start <slug> --request \"<the request, verbatim>\"",
                "open_runs": open_run_summaries(situation), "resume": situation.facts.get("resume"),
                "instructions": instructions_for("start", situation.harness), "facts": facts_for(situation)}
    return next_step(situation)
