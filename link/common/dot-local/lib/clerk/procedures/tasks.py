"""The breakdown's task record, and the two commands that read and write it.

`status` is progress for a human plus the next unblocked task for the step table; `finish`
marks one task done and stages its files with the task record, so the record and the change
land in one commit. Completion lives in the task record and nowhere else: mirrored into a
markdown checkbox as well, two files carried the one fact a resumed run depends on and
could disagree.
"""

import json
import re
from pathlib import Path

from clerk.procedures import lint
from clerk.procedures.durations import durations
from clerk.base.lib import ClerkError, Refusal, git, gitout
from clerk.base.repo import Repo, now, run_records_dir, task_record_for, tasks_hint

_TASK_HEADING = re.compile(r"^###\s+Task\s+(\d+):")
_CHECKBOX = re.compile(r"^\s*- \[([ xX])\]")


def load_task_record(side):
    try:
        return json.loads(Path(side).read_text())
    except (OSError, json.JSONDecodeError) as e:
        raise ClerkError(f"could not read {side}: {e}")


def criteria_counts(tasks_file):
    """Acceptance criteria per task section, counted from the breakdown. Not run progress:
    the record of which criteria were walked, ticked by hand. Only checkboxes inside a
    `### Task N:` section count, so a legacy progress list above the first is excluded."""
    counts = {}
    n = None
    for line in Path(tasks_file).read_text(errors="replace").splitlines():
        m = _TASK_HEADING.match(line)
        if m:
            n = int(m.group(1))
            counts.setdefault(n, {"total": 0, "ticked": 0})
            continue
        if n is None:
            continue
        m = _CHECKBOX.match(line)
        if m:
            counts[n]["total"] += 1
            if m.group(1) in "xX":
                counts[n]["ticked"] += 1
    return counts


def next_task(tasks):
    """The first task whose dependencies are all done, with the queue's shape."""
    done = {t["n"] for t in tasks if t.get("done") is True}
    open_ = [t for t in tasks if t["n"] not in done]
    ready = [t for t in open_ if all(d in done for d in (t.get("depends_on") or []))]
    first = min(ready, key=lambda t: t["n"]) if ready else None
    return {"done": not open_, "total": len(tasks), "remaining": len(open_),
            "blocked": len(open_) - len(ready), "task": first}


def status_of(tasks_file, side, archived, label=None):
    """Progress, for a human, plus the per-task assessment rolled up as `gears` — reported
    whatever the flag says, since the flag decides how a run drives, never whether the
    assessment is available to read."""
    tasks = load_task_record(side).get("tasks") or []
    crit = criteria_counts(tasks_file)
    done_n = {t["n"] for t in tasks if t.get("done") is True}
    total_c = sum(c["total"] for c in crit.values())
    ticked_c = sum(c["ticked"] for c in crit.values())
    progress = []
    unwalked = []
    for t in tasks:
        k = crit.get(t["n"], {"total": 0, "ticked": 0})
        if t.get("done") is True and k["total"] > k["ticked"]:
            unwalked.append(t["n"])
        progress.append({"n": t["n"], "title": t.get("title"), "done": t.get("done") is True,
                         "certainty": t.get("certainty"), "blast_radius": t.get("blast_radius"),
                         "criteria": {"total": k["total"], "ticked": k["ticked"], "unticked": k["total"] - k["ticked"]},
                         "blocked_by": [d for d in (t.get("depends_on") or []) if d not in done_n]})
    return {"tasks_file": label or tasks_file, "task_record": side, "archived": archived,
            "total": len(tasks), "done": len(done_n), "remaining": len(tasks) - len(done_n),
            "criteria": {"total": total_c, "ticked": ticked_c, "unticked": total_c - ticked_c},
            "done_with_unticked_criteria": unwalked,
            "gears": {"low_certainty": [t["n"] for t in tasks if t.get("certainty") == "low"],
                      "high_blast_radius": [t["n"] for t in tasks if t.get("blast_radius") == "high"],
                      "unassessed": [t["n"] for t in tasks if "certainty" not in t]},
            "progress": progress, "next": next_task(tasks)}


def breakdown_progress(tasks_file=None, every=False):
    from clerk.base.repo import breakdown_paths
    repo = Repo()
    th = repo.tasks_home
    if every:
        wt = repo.work_tree or ""
        out = []
        for f in breakdown_paths(th, include_archived=True):
            side = task_record_for(f)
            if not side:
                continue
            arch = "/completed/" in f
            # Relative to the work tree: the identifier every consumer already has.
            label = f[len(wt) + 1:] if f.startswith(wt + "/") else f
            out.append(status_of(f, side, arch, label))
        return {"breakdowns": out}
    tasks, rc = repo.breakdown_for(tasks_file)
    if rc != 0:
        raise ClerkError(tasks_hint(th, "status"))
    side = task_record_for(tasks)
    if not side:
        raise ClerkError(f"no task record beside {tasks} — a breakdown is bound with its tasks/<story>.json; decompose again, or write one by hand from the task sections")
    return status_of(tasks, side, False)


def finish_task(n, files, tasks_override=None):
    # Held across the staging below: `git add` changes the index, and nothing this asks
    # the repo — where tasks/ lives, which state dir, whether the record is ignored —
    # is an answer the index can change.
    repo = Repo()
    th = repo.tasks_home
    tasks, rc = repo.breakdown_for(tasks_override)
    if rc != 0:
        raise ClerkError(tasks_hint(th, "finish"))
    if not Path(tasks).is_file():
        raise ClerkError(f"task file not found: {tasks}")
    side = task_record_for(tasks)
    if not side:
        raise ClerkError(f"no task record beside {tasks} — a breakdown is bound with its tasks/<story>.json; decompose again, or write one by hand from the task sections")
    data = load_task_record(side)
    entry = next((t for t in data.get("tasks") or [] if t.get("n") == n), None)
    if entry is None:
        raise ClerkError(f"no Task {n} in {Path(side).name}")
    if entry.get("done") is True:
        raise ClerkError(f"Task {n} is already done — a task is never redone")
    for f in files:
        if not Path(f).exists():
            raise ClerkError(f"'{f}' does not exist — stage only what this task actually changed")

    # One task in flight. A finish whose commit never happened leaves its paths in the
    # index, and the next finish would sweep them into its own commit. So a path another
    # task's record claims, still staged and not named here, refuses this one.
    state = repo.state_dir
    records = Path(run_records_dir(state, tasks))
    owners = {}
    for rec in sorted(records.glob("*.json")) if records.is_dir() else []:
        try:
            r = json.loads(rec.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        for p in r.get("files") or []:
            owners.setdefault(p, r.get("n"))
    held = [f" {p} (task {owners[p]})" for p in (gitout("diff", "--cached", "--name-only") or "").splitlines()
            if p and p not in files and p in owners]
    if held:
        raise Refusal({"task": n, "done": False, "reason": "another-task-still-staged",
                       "detail": "the index still holds files clerk finish staged for another task:" + "".join(held)
                                 + " — commit that task (or unstage them) before finishing this one",
                       "named": list(files)}, 3)

    # Explicit paths only: `git add -A` sweeps whatever was left loose into this commit.
    if git("add", "--", *files).returncode != 0:
        raise ClerkError("staging failed — report this and stop; do not stage by hand")

    # The staged set is linted BEFORE the task is marked done, and a finding refuses the
    # whole step with the paths left staged. A lint that cannot run is reported and does
    # not block: hiding a finished task behind a tooling error would be the worse lie.
    refused, steps = {}, []
    lint_state = "clean"
    try:
        findings = staged_findings(repo.work_tree or repo.repo_root)
    except (ClerkError, Refusal):
        raise
    except Exception as e:  # noqa: BLE001
        findings, lint_state = [], f"could not run: {type(e).__name__}: {e}"
    if findings:
        refused["lint_findings"] = findings
        steps.append("lint: fix each finding — a defect, not an opinion.")

    # The design is judged after the lint, on the same staged set: a type the planned
    # design does not name is a decision the run must give a reason for, and the reason
    # is cheapest while the code is still in front of it.
    # A judgment that cannot run is reported and does not block, as the lint's is: exit 1
    # is this command's refusal, and a crash must not read as one.
    from clerk.domain import planned_design
    try:
        design_findings, design_state = planned_design.finish_findings(repo, side, n)
    except (ClerkError, Refusal):
        raise
    except Exception as e:  # noqa: BLE001
        design_findings, design_state = [], f"could not run: {type(e).__name__}: {e}"
    if design_findings:
        refused["design_findings"] = design_findings
        steps.append("design: change the code, or record why with clerk design note <name> \"<reason>\".")

    def refuse(reply, code):
        step = reply["next_step"] if not steps else " ".join(steps + [f"mutants: {reply['next_step']}"])
        raise Refusal({**refused, **reply, "next_step": step}, code)

    from clerk.domain.survivors import Survivors
    mutants_findings, kind, mutants_state = Survivors(repo.ledger_dir).check_finish(
        repo.work_tree or repo.repo_root, files)
    if kind == "tests_fail":
        refuse({"task": n, "done": False, "mutants_findings": mutants_findings, "staged": list(files),
              "next_step": "the tests fail with the real code, so the last clerk mutants got no verdict: "
                           "make them pass and run clerk mutants again; then run clerk finish again; "
                           "the paths stay staged"}, 1)
    if kind == "stale":
        refuse({"task": n, "done": False, "mutants_findings": mutants_findings, "staged": list(files),
              "next_step": "run clerk mutants --since-last-run: these files changed after its last run, or no "
                           "run read them, and it tests only the lines of those files that changed after that run; "
                           "then run clerk finish again; the paths stay staged"}, 1)
    if kind == "rows":
        refuse({"task": n, "done": False, "mutants_findings": mutants_findings, "staged": list(files),
              "next_step": "for each row, first name what a caller sees differently with the mutant. When a "
                           "caller sees a difference, add or change a test that calls the code through its "
                           "public API, and run clerk mutants --id <key> until it exits 0 (for a caller gap or "
                           "a group with no tests, add the test and run clerk mutants again; for a REJECTED "
                           "proposal, correct it and run clerk mutants --proposals again, with "
                           "--proposals-anywhere for a line that the task did not change). Do not kill a row "
                           "with a test that reads private state, a symbol exported only for the test, the "
                           "order or the count of calls to a fake, the text of a log line, or the text of an "
                           "error that the caller also gets with the mutant. Do not accept a row of a guard: kill "
                           "it with a test. A guard is a lock, an auth or sign-in check, or a check of a token, a "
                           "permission or an address that guards access. When no caller sees a difference, "
                           "for example when the caller gets an error either way or the same result after one "
                           "more call, remove the code, or record why no test is worth it with clerk mutants "
                           "accept <key> \"<reason>\"; then run clerk finish again; the paths stay staged"}, 1)
    if refused:
        raise Refusal({"task": n, "done": False, **refused, "staged": list(files),
                       "next_step": " ".join(steps) + " Then run clerk finish again; the paths stay staged."}, 1)

    for t in data["tasks"]:
        if t.get("n") == n:
            t["done"] = True
    try:
        Path(side).write_text(json.dumps(data, indent=2) + "\n")
    except OSError:
        raise ClerkError(f"could not rewrite {side} — report this and stop; do not mark it done by hand")

    # Tracked tasks/: the modified breakdown rides with the commit too, or its ticks are
    # stranded outside it and the dirty tree blocks the next step. Excluded tasks/: neither
    # file is ever committed, so rewriting the task record is the whole of the job.
    staged_tasks, tracked = False, True
    if repo.is_ignored(str(Path(side).parent), Path(side).name):
        tracked = False
    else:
        if git("diff", "--quiet", "--", tasks).returncode != 0:
            if git("add", "--", tasks).returncode != 0:
                raise ClerkError("could not stage the modified breakdown")
            staged_tasks = True
        if git("add", "--", side).returncode != 0:
            raise ClerkError("could not stage the task record — report this and stop. Marking the task done and staging it with its code is precisely what this command exists to do in one step")

    records.mkdir(parents=True, exist_ok=True)
    (records / f"{n}.json").write_text(json.dumps({"n": n, "at": now(), "files": list(files)}) + "\n")
    return {"task": n, "done": True, "task_record": side, "breakdown_staged": staged_tasks,
            "breakdown_tracked": tracked, "lint": lint_state, "design": design_state or "clean",
            "mutants": mutants_state, "staged": list(files),
            "next_step": "invoke the commit skill — the message is judgment, not mechanics"}


_EXIT_MARKER = re.compile(r"(?mi)^\s*clerk_exit=(\d+)\s*$")


def _recorded_exit(tail):
    """The exit code the run wrote into its own output, or None. The last marker wins: a
    command that tees several stages appends one per stage and the suite's is the last."""
    found = _EXIT_MARKER.findall(tail)
    return int(found[-1]) if found else None


def record_receipt(command, passed, output_file):
    """Record a suite run against the code tree it describes.

    The output file is the evidence and is required. Without it `passed` is an assertion
    with nothing behind it, and the vacuity check downstream degrades to a hint — which is
    the one shape a receipt exists to make impossible."""
    repo = Repo()
    sha = repo.head_sha
    if not sha:
        raise ClerkError("cannot resolve HEAD")
    state = repo.state_dir
    if not state:
        raise ClerkError("not a git repository")
    Path(state).mkdir(parents=True, exist_ok=True)
    if not output_file:
        raise ClerkError("--output-file is required: capture the suite's output and pass the file. A "
                         "receipt with no output cannot be checked, and an unfalsifiable green is what "
                         "this command exists to refuse")
    p = Path(output_file)
    if not p.is_file():
        raise ClerkError(f"no output file at {output_file} — pass the file the suite's output was captured to", 1)
    data = p.read_bytes()
    if not data.strip():
        raise ClerkError(f"{output_file} is empty — that is not evidence the suite ran", 1)
    tail = data[-4000:].decode("utf-8", errors="replace")

    # The suite must have run against the tree being described. An output file older than
    # HEAD was written before this commit existed, so whatever it proves, it is not this.
    head_time = gitout("show", "-s", "--format=%ct", "HEAD")
    mtime = int(p.stat().st_mtime)
    if head_time and mtime < int(head_time):
        raise ClerkError(f"{output_file} was last written {int(head_time) - mtime}s before HEAD ({sha[:8]}) was "
                         f"committed, so it describes an earlier tree. Re-run the suite and capture it again", 1)

    # A run that reported its own exit code settles pass/fail; a claim against it is wrong
    # rather than arguable.
    rc = _recorded_exit(tail)
    if rc is not None:
        if passed and rc != 0:
            raise ClerkError(f"the output records clerk_exit={rc} but --passed was given. Do not record a green "
                             f"the run itself did not report", 1)
        if not passed and rc == 0:
            raise ClerkError("the output records clerk_exit=0 but --failed was given", 1)

    rec = {"sha": sha, "command": command, "passed": passed, "at": now(), "output_tail": tail,
           "output_file": str(p), "output_bytes": len(data), "exit_code": rc,
           "durations": durations(data.decode("utf-8", errors="replace"))}
    earlier = _earlier_receipt(Path(state) / "receipt.json", command)
    if earlier:
        rec["earlier_receipt"] = earlier
    try:
        (Path(state) / "receipt.json").write_text(json.dumps(rec) + "\n")
    except OSError:
        raise ClerkError(f"cannot write {state}/receipt.json")
    # Everything but the tail and the durations. `clerk verify` reads those from the file;
    # echoing them back spends a thousand tokens replaying output the caller just watched run.
    return {k: v for k, v in rec.items() if k not in ("output_tail", "durations", "earlier_receipt")}


def _earlier_receipt(path, command):
    try:
        r = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(r, dict) or r.get("passed") is not True or r.get("command") != command:
        return None
    d = r.get("durations")
    packages = (d if isinstance(d, dict) else durations(r.get("output_tail") or "")).get("packages")
    return {"sha": r.get("sha"), "at": r.get("at"), "packages": packages} if packages else None


# ---------------------------------------------------------------------------
# certainty-unevidenced — a plan's assessment with nothing behind it.
#
# The convention rules of clerk-lint read code. This one reads the breakdown's task record,
# before any code exists, because that is where the mistake it catches is made and where fixing it costs a
# line rather than a run.
#
# `certainty` steers how hard a run drives itself, and it is assessed by the party with
# every incentive to say `high`: a plan whose tasks are all routine is a tidy plan. The
# guard is that `high` and `medium` both require a named precedent — so the field is only
# as honest as that requirement is enforced, and a requirement stated in prose for an agent
# to self-check is enforced exactly as often as the agent remembers it.
#
# Two things decide here without judgment, and nothing else does. Whether the variation a
# `medium` claims is really uncovered by the precedent is a judgment, so it stays a
# quality standard the agent weighs; whether a precedent was named at all, and whether the
# file it names is really there, are lookups.
# ---------------------------------------------------------------------------

NEEDS_PRECEDENT = ("high", "medium")
LINE_RANGE = re.compile(r":\d+(?:-\d+)?$")


def tasks_in_record(root, path):
    """The task array, if this file is a breakdown task record. Shape rather than location:
    `tasks/` is conventional but a repo may hold breakdowns elsewhere, and a rule that
    silently checks nothing because a path did not match is worse than one that is off."""
    if not path.endswith(".json"):
        return None
    try:
        doc = json.loads((Path(root) / path).read_text())
    except (OSError, json.JSONDecodeError, UnicodeDecodeError):
        return None
    if not isinstance(doc, dict):
        return None
    tasks = doc.get("tasks")
    if not isinstance(tasks, list) or not tasks:
        return None
    if not all(isinstance(t, dict) and "n" in t for t in tasks):
        return None
    return tasks


def certainty_lines(root, path):
    """Line number per task number, so a finding points at the assessment rather than at
    the top of the file. Falls back to line 1 for a task whose key is not on its own line."""
    at, cur, out = {}, None, {}
    try:
        text = (Path(root) / path).read_text()
    except OSError:
        return {}
    for i, line in enumerate(text.splitlines(), 1):
        m = re.search(r'"n"\s*:\s*(\d+)', line)
        if m:
            cur = int(m.group(1))
            at.setdefault(cur, i)
        if cur is not None and '"certainty"' in line:
            out.setdefault(cur, i)
    return {n: out.get(n, at.get(n, 1)) for n in at}


def check_certainty(root, path):
    tasks = tasks_in_record(root, path)
    if tasks is None:
        return []
    lines = certainty_lines(root, path)
    out = []
    for t in tasks:
        n = t["n"]
        line = lines.get(n, 1)
        certainty = t.get("certainty")
        if certainty is None:
            # Planned before the field existed. Reported by `clerk status` as unassessed,
            # which is the honest thing to say about it; inventing a finding here would
            # make every legacy breakdown fail a check it could not have passed.
            continue
        refs = t.get("patterns_to_follow")
        refs = refs if isinstance(refs, list) else []
        if certainty in NEEDS_PRECEDENT and not refs:
            out.append((path, line, "certainty-unevidenced",
                        f"task {n} is certainty '{certainty}' with an empty patterns_to_follow — "
                        f"name the precedent by file and line, or the task is 'low'"))
            continue
        for ref in refs:
            if not isinstance(ref, str) or not ref.strip():
                out.append((path, line, "certainty-unevidenced",
                            f"task {n} has an empty entry in patterns_to_follow"))
                continue
            ref = ref.strip()
            # A precedent an earlier task in this breakdown creates cannot exist yet, so it
            # is named as a task instead of a path. Anything else must resolve on disk: a
            # plausible path that is not there is an invented precedent, which is exactly
            # what the requirement to name one exists to prevent.
            if re.fullmatch(r"task:\d+", ref):
                if int(ref.split(":")[1]) not in {x["n"] for x in tasks}:
                    out.append((path, line, "certainty-unevidenced",
                                f"task {n} cites {ref}, which is not a task in this breakdown"))
                continue
            target = LINE_RANGE.sub("", ref)
            if not (Path(root) / target).exists():
                out.append((path, line, "certainty-unevidenced",
                            f"task {n} cites '{ref}' as a precedent, and {target} does not exist — "
                            f"a precedent that cannot be opened was not found, it was written"))
    return out


def assessment_findings(side_path, cwd=None):
    """The findings of the assessment rule for one task record, in the shape `clerk lint --json` prints."""
    r = Repo(cwd)
    root = r.work_tree or r.repo_root
    path = Path(side_path)
    try:
        rel = str(path.resolve().relative_to(Path(root).resolve()))
    except (ValueError, OSError):
        rel = str(path)
    found = sorted(check_certainty(root, rel), key=lambda x: (x[0], x[1]))
    return [{"file": f, "line": n, "rule": rule, "message": m} for f, n, rule, m in found]


def staged_findings(root):
    """What `clerk lint --staged` reports: the conventions, and the assessment rule over a staged task record."""
    files, rng = lint.files_in(root, staged=True)
    return lint.records(lint.findings(root, files, rng)
                              + [x for f in files for x in check_certainty(root, f)])


def open_task(repo):
    """The number of the task in flight: the first unblocked task that is not done, in the
    breakdown that a command works on. None when there is none, or when its record does
    not read."""
    tasks, rc = repo.breakdown_for(None)
    if rc != 0:
        return None
    side = task_record_for(tasks)
    try:
        record = json.loads(Path(side).read_text()) if side else {}
    except (OSError, json.JSONDecodeError):
        return None
    task = next_task(record.get("tasks") or []).get("task")
    return task.get("n") if task else None
