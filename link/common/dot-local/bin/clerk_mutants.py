import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import uuid
from contextlib import contextmanager
from pathlib import Path

from clerk_audit_panel import MUTATED_FILE_RE, TEST_PATH_RE, line_ranges
from clerk_repo import now, repo_root, resolve_mutants_env

INSTALL = "mise install github:hpcsc/mutants"
NEEDED_FLAGS = ("--caller-gaps", "--proposals", "--proposals-anywhere")
REPORTED = ("LIVED", "NOT COVERED", "TIMED OUT", "INFRA ERROR", "UNSTABLE")
SURVIVED = ("LIVED", "NOT COVERED")
NO_VERDICT = ("TIMED OUT", "INFRA ERROR", "UNSTABLE")
PROPOSED = "PROPOSED"
SAVED = "mutants.json"
ACCEPTED = "mutants-accepted.jsonl"
CLOSURES = "mutants-closures.jsonl"
LIMIT_SECONDS = 600
GRACE_SECONDS = 30
TIMED_OUT = 124
TESTS_FAIL = 1
NO_CHANGE = 3
TESTS_FAIL_TEXT = "fail with the real code"
ROWS_TO_CLOSE = 10
MUTANTS_NO_VERDICT = 1
RERUN_KILLED = 0
RERUN_SURVIVED = 10
REPLACE_REFS = "refs/worktree/clerk-mutants/"
MARK_ROUNDS = 8
INDENTATION_MATTERS = (".py",)
HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
MUTANTS_DIFF = ("-c", "core.quotePath=false", "diff", "--unified=0", "--inter-hunk-context=0", "--no-color",
                "--no-ext-diff", "--no-textconv", "--no-relative", "--src-prefix=a/", "--dst-prefix=b/")
IDENTITY = {"GIT_AUTHOR_NAME": "clerk", "GIT_AUTHOR_EMAIL": "clerk@localhost",
            "GIT_COMMITTER_NAME": "clerk", "GIT_COMMITTER_EMAIL": "clerk@localhost"}


def find_binary():
    explicit = os.environ.get("CLERK_MUTANTS_BIN")
    if explicit is not None:
        return explicit if os.access(explicit, os.X_OK) else None
    on_path = shutil.which("mutants")
    if on_path:
        return on_path
    # mise puts its tools on PATH only in a shell that activates it, which an agent's shell does not.
    if not shutil.which("mise"):
        return None
    r = subprocess.run(["mise", "which", "mutants"], capture_output=True, text=True)
    path = r.stdout.strip()
    return path if r.returncode == 0 and path and os.access(path, os.X_OK) else None


def locate():
    exe = find_binary()
    if not exe:
        return None, f"mutants is not installed: {INSTALL}"
    r = subprocess.run([exe, "run", "--help"], capture_output=True, text=True)
    missing = [f for f in NEEDED_FLAGS if f not in r.stdout + r.stderr]
    if missing:
        return None, f"{exe} has no {', '.join(missing)}: {INSTALL}"
    return exe, None


def not_run(reason, tests_fail=False):
    return {"ran": False, "reason": reason, "tests_fail": tests_fail, "complete": False, "base": None,
            "mutants": [], "no_tests": [], "caller_gaps": [], "proposals": None, "rejected": [],
            "proposed": [], "by_ref": {}, "killed": [], "kills": []}


def summarise(data, complete=True):
    rows, no_tests, by_ref, killed, kills, inside = [], {}, {}, [], [], {}
    for m in data.get("mutants") or []:
        for ref in m.get("refs") or []:
            by_ref[ref] = {"status": m.get("status"), "id": m.get("id"), "file": m.get("file"),
                           "line": m.get("line"), "detail": m.get("detail") or ""}
        if m.get("status") == "KILLED":
            killed.append(m.get("id"))
            kills.append({"id": m.get("id"), "file": m.get("file"), "line": m.get("line"),
                          "type": m.get("operator"), "original": m.get("original") or "",
                          "replacement": m.get("replacement") or "", "bug": m.get("bug") or None,
                          "test": m.get("detail") or "", "test_file": m.get("testFile") or None,
                          "internal_test": bool(m.get("internalTest"))})
        if m.get("status") not in REPORTED:
            continue
        # mutants gives one detail to each mutant of a group that no test runs, such as a
        # package with no test files.
        if m.get("status") == "NOT COVERED" and m.get("detail"):
            by_file = no_tests.setdefault(m["detail"], {})
            by_file[m.get("file")] = by_file.get(m.get("file"), 0) + 1
            continue
        if m.get("status") == "NOT COVERED" and m.get("inside"):
            inside[m["inside"]] = inside.get(m["inside"], 0) + 1
            continue
        rows.append({"id": m.get("id"), "file": m.get("file"), "line": m.get("line"),
                     "status": m.get("status"), "type": m.get("operator"),
                     "original": m.get("original") or "", "replacement": m.get("replacement") or "",
                     "bug": m.get("bug") or None})
    for row in rows:
        if row["id"] in inside:
            row["uncovered_inside"] = inside[row["id"]]
    proposals = data.get("proposals")
    rejections = []
    for rejected in (proposals or {}).get("rejected") or []:
        if rejected.get("ref"):
            by_ref[rejected["ref"]] = {"status": "REJECTED", "id": None, "file": rejected.get("file"),
                                       "line": None, "detail": rejected.get("reason") or ""}
        rejections.append({"key": rejected.get("bug") or "", "file": rejected.get("file"),
                           "reason": rejected.get("reason") or ""})
    proposed = [m.get("bug") or "" for m in data.get("mutants") or [] if m.get("operator") == PROPOSED]
    return {"ran": True, "reason": None, "tests_fail": False, "complete": complete, "base": data.get("base"),
            "mutants": rows,
            "no_tests": [no_tests_group(d, by_file) for d, by_file in sorted(no_tests.items())],
            "caller_gaps": [{"file": g.get("file"), "function": g.get("function"),
                             "lines": list(g.get("lines") or []), "callers": list(g.get("callers") or [])}
                            for g in data.get("callerGaps") or []],
            "proposals": proposals, "rejected": rejections, "proposed": proposed,
            "by_ref": by_ref, "killed": killed, "kills": kills}


def no_tests_group(detail, by_file):
    return {"detail": detail, "mutants": sum(by_file.values()), "files": sorted(by_file), "by_file": by_file}


def kills_by_line(kills):
    by_line = {}
    for k in kills:
        by_line.setdefault((str(k.get("file")), k.get("line") or 0), []).append(k.get("type"))
    if not by_line:
        return ""
    rows = []
    for (file, line), types in sorted(by_line.items()):
        counted = ", ".join(t if types.count(t) == 1 else f"{t} ({types.count(t)})" for t in dict.fromkeys(types))
        rows.append(f"  {file}:{line} {counted}\n")
    return "KILLED:\n" + "".join(rows)


def _with_kills(out, kills):
    """The counts of mutants stay last: a reader who cuts the output with tail must still see them."""
    lines = out.splitlines(keepends=True)
    at = next((i for i, line in enumerate(lines) if line.startswith("mutants: ")), len(lines))
    return "".join(lines[:at]) + kills_by_line(kills) + "".join(lines[at:])


def _read(stream, lines, echo):
    for line in stream:
        lines.append(line)
        if echo:
            sys.stderr.write(line)
            sys.stderr.flush()


def _env(cwd):
    root = repo_root(cwd)
    return {**(resolve_mutants_env(root) if root else {}), **os.environ}


def _limited(argv, cwd, echo, env=None):
    proc = subprocess.Popen(argv, cwd=cwd, text=True, errors="replace", env={**_env(cwd), **(env or {})},
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out, err = [], []
    readers = [threading.Thread(target=_read, args=(proc.stdout, out, False), daemon=True),
               threading.Thread(target=_read, args=(proc.stderr, err, echo), daemon=True)]
    for reader in readers:
        reader.start()
    try:
        proc.wait(timeout=LIMIT_SECONDS + GRACE_SECONDS)
        stopped = False
    except subprocess.TimeoutExpired:
        # mutants stops its test processes on SIGTERM, and cannot on SIGKILL.
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(timeout=GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        stopped = True
    for reader in readers:
        reader.join(timeout=GRACE_SECONDS)
    # mutants exits 130 when a signal stops it, which here means the run did not finish.
    code = TIMED_OUT if stopped or proc.returncode == 130 else proc.returncode
    return code, "".join(out), "".join(err)


def _failure(code, err):
    """mutants writes the test output after the line that says the tests fail, so the last line is not the reason."""
    lines = [line.strip() for line in err.splitlines() if line.strip()]
    failing = next((line for line in lines if TESTS_FAIL_TEXT in line), None)
    if failing:
        return failing.rstrip(":"), True
    return (lines[-1] if lines else f"mutants exited {code} with no report"), False


def run(cwd, base, *, proposals=None, anywhere=False, operators=None, caller_gaps=True, only=None, plan=None,
        echo=False):
    """result["only"] names the files that the run read, or is None when it read every changed file, as a
    mutants with no --only does. plan is what lines_to_test gives for files of only, and result["lines"] maps
    each file that the run read in part to the lines that mutants took as changed.

    A run in part is two runs of mutants. The first makes mutants only in those lines. The caller gaps and
    the proposals need each changed line of a caller, so the second makes no mutant and checks them."""
    exe, reason = locate()
    if not exe:
        return 2, not_run(reason)
    if not (only and takes_only(exe)):
        code, result = _run_once(exe, cwd, base, proposals=proposals, anywhere=anywhere, operators=operators,
                                 caller_gaps=caller_gaps, only=None, echo=echo)
        return code, _with_files(result, None, {})
    plan = {f: p for f, p in (plan or {}).items() if f in only}
    with _base_of_lines(cwd, base, plan) as (env, part):
        if not part:
            code, result = _run_once(exe, cwd, base, proposals=proposals, anywhere=anywhere, operators=operators,
                                     caller_gaps=caller_gaps, only=only, echo=echo)
            return code, _with_files(result, only, {})
        whole = [f for f in only if f not in part]
        made = whole + [f for f in only if part.get(f)]
        checks = bool(proposals) or (caller_gaps and any(f.endswith(".go") for f in only))
        if echo:
            _echo_part(part, whole)
        runs = []
        if made:
            runs.append(_run_once(exe, cwd, base, operators=operators, caller_gaps=caller_gaps and not checks,
                                  only=made, env=env, echo=echo,
                                  branch={f: set(plan[f]["branch"]) for f in part if part[f]}))
        if checks and all(r["ran"] and r["complete"] for _, r in runs):
            runs.append(_run_once(exe, cwd, base, proposals=proposals, anywhere=anywhere, operators="none",
                                  caller_gaps=caller_gaps, only=only, echo=echo))
    failed = next(((code, r) for code, r in runs if not r["ran"]), None)
    if failed:
        return failed
    code, result = _joined(runs)
    return code, _with_files(result, only, part)


def _with_files(result, only, part):
    if result["ran"]:
        result["only"], result["lines"] = only, part
    return result


def _echo_part(part, whole):
    shown = "; ".join(f"{f} {line_ranges(ls) or 'none'}" for f, ls in sorted(part.items()))
    sys.stderr.write(f"clerk: mutants: makes mutants only in these lines, which changed after the earlier run "
                     f"or hold one of its rows: {shown}"
                     + (f"; and in each changed line of {', '.join(whole)}" if whole else "") + "\n")
    sys.stderr.flush()


def _joined(runs):
    """The rows, kills and groups of each run, and the caller gaps and proposals of the run that checked them."""
    codes = {code for code, _ in runs}
    code = TIMED_OUT if TIMED_OUT in codes else ROWS_TO_CLOSE if ROWS_TO_CLOSE in codes else 0
    results = [r for _, r in runs] or [summarise({})]
    by_detail = {}
    for r in results:
        for g in r["no_tests"]:
            counts = by_detail.setdefault(g["detail"], {})
            for f, n in g["by_file"].items():
                counts[f] = counts.get(f, 0) + n
    joined = {k: [x for r in results for x in r[k]]
              for k in ("mutants", "caller_gaps", "rejected", "proposed", "killed", "kills")}
    return code, dict(results[0], **joined, complete=all(r["complete"] for r in results),
                      no_tests=[no_tests_group(d, by_file) for d, by_file in sorted(by_detail.items())],
                      proposals=next((r["proposals"] for r in results if r["proposals"] is not None), None),
                      by_ref={ref: m for r in results for ref, m in r["by_ref"].items()})


def _run_once(exe, cwd, base, *, proposals=None, anywhere=False, operators=None, caller_gaps=True, only=None,
              env=None, echo=False, branch=None):
    """branch maps a file to the lines that the branch changes in it: a mutant of the file whose edit touches
    none of them is not in the scope of a run on the whole branch, so it goes."""
    with tempfile.TemporaryDirectory(prefix="clerk-mutants-") as tmp:
        report = Path(tmp) / "report.json"
        argv = [exe, "run", "--base", base, "--limit", f"{LIMIT_SECONDS}s",
                "--json", str(report)]
        if caller_gaps:
            argv.append("--caller-gaps")
        if operators:
            argv.append(f"--operators={operators}")
        if proposals:
            argv += ["--proposals", str(proposals)]
        if anywhere:
            argv.append("--proposals-anywhere")
        argv += [a for path in only or [] for a in ("--only", path)]
        code, out, err = _limited(argv, cwd, echo, env)
        try:
            data = json.loads(report.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            data = None
    if code == MUTANTS_NO_VERDICT and isinstance(data, dict) and TESTS_FAIL_TEXT not in err:
        code = ROWS_TO_CLOSE
    if code not in (0, ROWS_TO_CLOSE, TIMED_OUT) or not isinstance(data, dict):
        _echo(out, echo)
        reason, tests_fail = _failure(code, err)
        if code == TIMED_OUT:
            return TIMED_OUT, not_run(reason)
        return (TESTS_FAIL if tests_fail else 2), not_run(reason, tests_fail)
    if branch:
        data["mutants"] = [m for m in data.get("mutants") or [] if _touches(m, branch)]
    result = summarise(data, complete=code != TIMED_OUT)
    _add_text(cwd, result["mutants"])
    _echo(_with_kills(out, result["kills"]), echo)
    return code, result


def _add_text(cwd, rows):
    """Each row gets "text": the lines of its file that the mutant changes, or None when the file has no such
    lines. An accept of the row records the text."""
    contents = {}
    for row in rows:
        path, start = row.get("file"), row.get("line")
        if path not in contents:
            try:
                contents[path] = (Path(cwd) / path).read_text(encoding="utf-8", errors="replace").splitlines()
            except (OSError, TypeError):
                contents[path] = []
        lines = contents[path]
        if not isinstance(start, int) or start < 1:
            row["text"] = None
            continue
        end = start + (row.get("original") or "").count("\n")
        row["text"] = "\n".join(lines[start - 1:end]) if end <= len(lines) else None


def _touches(mutant, branch):
    lines, start = branch.get(mutant.get("file")), mutant.get("line")
    if lines is None or not start:
        return True
    return any(n in lines for n in range(start, start + (mutant.get("original") or "").count("\n") + 1))


def takes_only(exe):
    r = subprocess.run([exe, "run", "--help"], capture_output=True, text=True)
    return "--only" in r.stdout + r.stderr


def _echo(out, echo):
    if echo:
        sys.stdout.write(out)
        sys.stdout.flush()


def rerun(cwd, mutant_id, capture=False, base=None):
    code, out, _ = rerun_reported(cwd, mutant_id, capture=capture, base=base)
    return code, out


def rerun_reported(cwd, mutant_id, capture=False, base=None):
    """(exit code, output, the mutant of the JSON report): the mutant is None when this mutants writes no
    report for a rerun."""
    exe, reason = locate()
    if not exe:
        return 2, reason, None
    flags = subprocess.run([exe, "rerun", "--help"], capture_output=True, text=True).stdout
    argv = [exe, "rerun"]
    # an older mutants has no --base and no --json on rerun
    if base and "--base" in flags:
        argv += ["--base", base]
    with tempfile.TemporaryDirectory(prefix="clerk-rerun-") as tmp:
        report = Path(tmp) / "report.json"
        if "--json" in flags:
            argv += ["--json", str(report)]
        r = subprocess.run([*argv, mutant_id], cwd=cwd, text=True, capture_output=capture, env=_env(cwd))
        try:
            reported = (json.loads(report.read_text(encoding="utf-8")).get("mutants") or [None])[0]
        except (OSError, json.JSONDecodeError, AttributeError):
            reported = None
    return r.returncode, (r.stdout + r.stderr) if capture else "", reported


# --------------------------------------------------------------------------------
# The last run of `clerk mutants`, kept in the run's ledger for `clerk finish`
# --------------------------------------------------------------------------------

def source_file(path):
    return bool(MUTATED_FILE_RE.search(path)) and not TEST_PATH_RE.search(path)


def _git(cwd, *args):
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None


def _git_with(cwd, args, env=None, stdin=None):
    data = stdin.encode() if isinstance(stdin, str) else stdin
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, input=data, env={**os.environ, **(env or {})})
    return r.stdout.decode(errors="replace") if r.returncode == 0 else None


def changed_sources(cwd, base):
    # mutants compares the work tree with the merge base, and reads the untracked files too
    diff = _git(cwd, "diff", "--name-only", "--no-renames", "--diff-filter=d", "--merge-base", base) or ""
    untracked = _git(cwd, "ls-files", "--others", "--exclude-standard") or ""
    return sorted({p for p in (diff + untracked).splitlines() if p and source_file(p)})


def sources_changed_since(cwd, commit):
    """Unlike changed_sources, no merge base: a fold after the commit rewrites the history and keeps the content."""
    diff = _git(cwd, "diff", "--name-only", "--no-renames", "--diff-filter=d", commit) or ""
    untracked = _git(cwd, "ls-files", "--others", "--exclude-standard") or ""
    return sorted({p for p in (diff + untracked).splitlines() if p and source_file(p)})


def changed_since_last_run(ldir, cwd, base):
    """(files, None): the changed source files whose content differs from what the kept run of every
    operator read, and the files it read that no longer change. (None, why) when no kept run can stand in."""
    saved = load(ldir)
    if not saved or not saved.get("ran") or not saved.get("files"):
        return None, "no run of every operator is kept"
    if saved.get("base") != base:
        return None, f"the kept run compared with {saved.get('base')}, not with {base}"
    if any("by_file" not in g for g in saved.get("no_tests") or []):
        return None, "the kept run does not count the mutants of each file that no test runs"
    current = changed_sources(cwd, base)
    hashes = content_hashes(cwd, current)
    read = saved["files"]
    return sorted({p for p in current if read.get(p) != hashes.get(p)} | (set(read) - set(current))), None


def lines_since_last_run(ldir, cwd, base, files):
    """lines_to_test against the kept run. A row that a rerun killed is closed, so its line needs no mutant."""
    saved = load(ldir) or {}
    killed = set(saved.get("killed") or [])
    rows = [r for r in saved.get("rows") or [] if r.get("id") not in killed]
    return lines_to_test(cwd, base, files, saved.get("files") or {}, rows, saved.get("no_tests"))


def lines_to_test(cwd, base, files, read, rows, no_tests):
    """{file: {"lines", "branch", "hunks"}} for each of files that a run can read in part. "lines" are the lines
    that the branch changes and that differ from read, or that hold one of rows: the id of a row counts the
    mutants above it in its function, so an edit there changes the id. "branch" are the lines that the branch
    changes, and "hunks" map each line of read to its line now.

    A file gets no entry, so a run makes mutants in each changed line of it, when it is untracked, a rename,
    a file whose content of read is not in the object store, or a file with mutants that no test runs."""
    without_tests = {f for g in no_tests or [] for f in g.get("by_file") or {}}
    untracked = set((_git(cwd, "ls-files", "--others", "--exclude-standard") or "").splitlines())
    skipped = untracked | without_tests | _renamed(cwd, base)
    candidates = [f for f in files if f not in skipped and read.get(f) and (Path(cwd) / f).is_file()
                  and _git(cwd, "cat-file", "-e", read[f]) is not None]
    current = store_contents(cwd, candidates)
    plan = {}
    for f in candidates:
        space = [] if f.endswith(INDENTATION_MATTERS) else ["--ignore-space-change"]
        since = _git(cwd, "diff", "--unified=0", "--no-color", "--no-ext-diff", "--no-textconv", *space,
                     read[f], current[f]) if f in current else None
        branch = _git(cwd, *MUTANTS_DIFF, "--merge-base", base, *space, "--", f)
        if since is None or branch is None:
            continue
        hunks, changed = _hunks(since), _added(_hunks(branch))
        held = {moved_line(hunks, r["line"]) for r in rows
                if r.get("file") == f and r.get("line") and r.get("type") != PROPOSED} - {None}
        plan[f] = {"lines": sorted((_added(hunks) | held) & changed), "branch": sorted(changed), "hunks": hunks}
    return plan


def _renamed(cwd, base):
    out = _git(cwd, "diff", "--merge-base", base, "--name-status", "-M", "--no-relative", "-z",
               "--diff-filter=R") or ""
    fields = [f for f in out.split("\0") if f]
    return set(fields[2::3])


def _hunks(diff):
    hunks = []
    for line in (diff or "").splitlines():
        m = HUNK_RE.match(line)
        if m:
            start, count, new_start, new_count = m.groups()
            hunks.append([int(start), 1 if count is None else int(count),
                          int(new_start), 1 if new_count is None else int(new_count)])
    return hunks


def _added(hunks):
    return {n for _, _, new_start, new_count in hunks for n in range(new_start, new_start + new_count)}


def moved_line(hunks, line):
    """The number that a line of the old content has in the new content, or None when the change changed it."""
    shift = 0
    for start, count, new_start, new_count in hunks:
        if count and start <= line < start + count:
            return None
        if (start + count - 1 if count else start) >= line:
            break
        shift += new_count - count
    return line + shift


@contextmanager
def _base_of_lines(cwd, base, plan):
    """(env, lines). Under env, the merge base of HEAD and base holds a copy of each file of plan in which its
    lines differ, so mutants makes mutants there. lines maps each file of plan that the run reads in part to the
    lines that git then gives as changed; a file that it leaves out gets each changed line."""
    wanted = {f: set(p["lines"]) for f, p in plan.items() if p["lines"]}
    empty = {f: [] for f, p in plan.items() if not p["lines"]}
    merge_base = (_git(cwd, "merge-base", base, "HEAD") or "").strip()
    # GIT_REPLACE_REF_BASE hides the replace refs of the user, so their history then differs.
    if not wanted or not merge_base or _git(cwd, "for-each-ref", "--count=1", "refs/replace/"):
        yield None, empty
        return
    _remove_stale_refs(cwd)
    prefix = f"{REPLACE_REFS}{os.getpid()}-{uuid.uuid4().hex[:8]}/"
    ref, env = prefix + merge_base, {"GIT_REPLACE_REF_BASE": prefix}
    try:
        done = _marks(cwd, base, merge_base, ref, env, wanted)
        if done and not _replace(cwd, merge_base, ref, {f: marked for f, (marked, _) in done.items()}):
            done = {}
        yield (env if done else None), {**empty, **{f: sorted(changed) for f, (_, changed) in done.items()}}
    finally:
        _git(cwd, "update-ref", "-d", ref)


def _marks(cwd, base, merge_base, ref, env, wanted):
    """{file: (marked lines, changed lines)} for each file of wanted whose changed lines hold its wanted lines.
    Git can take a marked line as unchanged when a line beside it has the same text, and then gives that line as
    changed; the next round marks that line too. Each round marks one line more, so the rounds end."""
    marked, done = {f: set(ls) for f, ls in wanted.items()}, {}
    for _ in range(MARK_ROUNDS):
        pending = [f for f in marked if f not in done]
        if not pending or not _replace(cwd, merge_base, ref, marked):
            break
        for f in pending:
            changed = [_changed(cwd, base, f, space, env) for space in ([], ["--ignore-space-change"])]
            if None in changed:
                del marked[f]
            elif all(wanted[f] <= c for c in changed):
                done[f] = (marked[f], changed[0 if f.endswith(INDENTATION_MATTERS) else 1])
            else:
                marked[f] = marked[f].union(*changed)
    return done


def _replace(cwd, merge_base, ref, shown):
    blobs = {f: _marked(cwd, f, ls) for f, ls in shown.items()}
    if not all(blobs.values()):
        return False
    with tempfile.TemporaryDirectory(prefix="clerk-mutants-") as tmp:
        index = {"GIT_INDEX_FILE": str(Path(tmp) / "index")}
        entries = "".join(f"{_mode(cwd, merge_base, f)} {blob}\t{f}\n" for f, blob in blobs.items())
        tree = (_git_with(cwd, ["read-tree", merge_base], env=index) is not None
                and _git_with(cwd, ["update-index", "--index-info"], env=index, stdin=entries) is not None
                and _git_with(cwd, ["write-tree"], env=index))
    if not tree:
        return False
    parents = [a for p in (_git(cwd, "rev-parse", f"{merge_base}^@") or "").split() for a in ("-p", p)]
    commit = _git_with(cwd, ["commit-tree", "--no-gpg-sign", tree.strip(), *parents, "-m", "clerk mutants"],
                       env=IDENTITY)
    return bool(commit) and _git(cwd, "update-ref", ref, commit.strip()) is not None


def _marked(cwd, path, lines):
    """A blob of the file with each of lines replaced by a line that no other line equals."""
    rows = re.findall(rb"[^\n]*\n|[^\n]+$", (Path(cwd) / path).read_bytes())
    token = uuid.uuid4().hex
    for n in lines:
        if 1 <= n <= len(rows):
            row = rows[n - 1]
            rows[n - 1] = f"clerk-mutants {token} {n}".encode() + row[len(row.rstrip(b"\r\n")):]
    blob = _git_with(cwd, ["hash-object", "-w", "--stdin"], stdin=b"".join(rows))
    return blob.strip() if blob else None


def _mode(cwd, commit, path):
    entry = (_git(cwd, "ls-tree", commit, "--", path) or "").split()
    return entry[0] if entry else "100644"


def _changed(cwd, base, path, space, env):
    diff = _git_with(cwd, [*MUTANTS_DIFF, "--merge-base", base, *space, "--", path], env=env)
    return None if diff is None else _added(_hunks(diff))


def _remove_stale_refs(cwd):
    """A run that a signal stopped leaves its replace ref, which names the process."""
    for ref in (_git(cwd, "for-each-ref", "--format=%(refname)", REPLACE_REFS) or "").split():
        pid = ref[len(REPLACE_REFS):].split("-", 1)[0]
        if pid.isdigit() and not _alive(int(pid)):
            _git(cwd, "update-ref", "-d", ref)


def _alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def outside(items, files):
    return [i for i in items or [] if i.get("file") not in files]


def merge_no_tests(kept, fresh, files):
    by_detail = {}
    for g in kept or []:
        left = {f: n for f, n in (g.get("by_file") or {}).items() if f not in files}
        if left:
            by_detail[g["detail"]] = left
    for g in fresh:
        by_detail[g["detail"]] = {**by_detail.get(g["detail"], {}), **g["by_file"]}
    return [no_tests_group(d, by_file) for d, by_file in sorted(by_detail.items())]


def merge(earlier, result, files, hunks=None):
    """A run with proposals runs each of them again, so the earlier proposed rows go. In a file that the run
    read in part, an earlier kill on a line that the run did not read stays, at the number of that line now."""
    files = set(files)
    proposed = result.get("proposals") is not None
    mutants = [m for m in outside(earlier.get("mutants"), files) if not (proposed and m.get("type") == PROPOSED)]
    return dict(result, mutants=mutants + result["mutants"],
                kills=outside(earlier.get("kills"), files) + _moved_kills(earlier, result, hunks or {})
                + result["kills"],
                no_tests=merge_no_tests(earlier.get("no_tests"), result["no_tests"], files),
                caller_gaps=outside(earlier.get("caller_gaps"), files) + result["caller_gaps"],
                complete=bool(earlier.get("complete")) and result["complete"])


def _moved_kills(earlier, result, hunks):
    kept = []
    for kill in earlier.get("kills") or []:
        tested = (result.get("lines") or {}).get(kill.get("file"))
        if tested is None or kill.get("file") not in hunks or not kill.get("line"):
            continue
        line = moved_line(hunks[kill["file"]], kill["line"])
        if line is not None and line not in tested:
            kept.append(dict(kill, line=line))
    return kept


def content_hashes(cwd, paths):
    return _hashes(cwd, paths)


def store_contents(cwd, paths):
    """content_hashes, with each blob written to the object store, so a later run can compare each line."""
    return _hashes(cwd, paths, "-w")


def _hashes(cwd, paths, *flags):
    paths = [p for p in paths if (Path(cwd) / p).is_file()]
    if not paths:
        return {}
    out = _git(cwd, "hash-object", *flags, "--", *paths)
    return dict(zip(paths, out.split())) if out else {}


def load(ldir):
    p = Path(ldir) / SAVED if ldir else None
    if not p or not p.is_file():
        return None
    try:
        return json.loads(p.read_text())
    except json.JSONDecodeError:
        return None


def _write(ldir, record):
    tmp = Path(ldir) / f"{SAVED}.tmp"
    tmp.write_text(json.dumps(record, indent=2) + "\n")
    tmp.replace(Path(ldir) / SAVED)


def open_proposals(saved, result):
    """The rows and the rejections of the saved proposals that this run did not run and no rerun
    killed: a run without the file of proposals cannot close them."""
    ran = set(result["proposed"]) | {r["key"] for r in result["rejected"]}
    killed = set(saved.get("killed") or [])
    rows = [r for r in saved.get("rows") or []
            if r.get("type") == PROPOSED and r.get("bug") not in ran and r.get("id") not in killed]
    rejections = [r for r in saved.get("rejected") or [] if r.get("key") not in ran]
    return rows, rejections


def save(ldir, cwd, base, result, every_operator, task=None):
    """A run of some operators adds its rows and never counts as a read of the content, so it
    cannot stand in for a run of every operator."""
    if not ldir or not Path(ldir).is_dir():
        return
    saved = load(ldir)
    kept = saved if saved and saved.get("ran") else {}
    proposal_rows, rejections = open_proposals(kept, result) if result["ran"] else ([], [])
    only = result.get("only")
    if every_operator and result["ran"] and only is not None and kept:
        files = set(only)
        read = {p: h for p, h in (kept.get("files") or {}).items() if p not in files}
        read.update(store_contents(cwd, [p for p in changed_sources(cwd, base) if p in files]))
        rows = [r for r in outside(kept.get("rows"), files) if r.get("type") != PROPOSED]
        record = dict(kept, at=now(), reason=result["reason"], tests_fail=result["tests_fail"],
                      complete=bool(kept.get("complete")) and result["complete"],
                      rows=rows + proposal_rows + result["mutants"], rejected=result["rejected"] + rejections,
                      no_tests=merge_no_tests(kept.get("no_tests"), result["no_tests"], files),
                      caller_gaps=outside(kept.get("caller_gaps"), files) + result["caller_gaps"],
                      killed=[k for k in kept.get("killed") or [] if k.split(":", 1)[0] not in files],
                      files=read)
    elif every_operator:
        record = {"at": now(), "base": base, "ran": result["ran"], "reason": result["reason"],
                  "tests_fail": result["tests_fail"],
                  "complete": result["complete"], "rows": result["mutants"] + proposal_rows,
                  "rejected": result["rejected"] + rejections, "no_tests": result["no_tests"],
                  "caller_gaps": result["caller_gaps"], "killed": [],
                  "files": store_contents(cwd, changed_sources(cwd, base)) if result["ran"] else {}}
    elif not result["ran"]:
        return
    elif kept:
        killed = set(result["killed"])
        fresh = {r["id"] for r in result["mutants"]}
        others = [r for r in kept.get("rows") or [] if r.get("type") != PROPOSED and r["id"] not in killed | fresh]
        record = dict(kept, rows=others + proposal_rows + result["mutants"],
                      rejected=result["rejected"] + rejections,
                      killed=sorted(set(kept.get("killed") or []) | killed))
    else:
        record = {"at": now(), "base": base, "ran": True, "reason": None, "complete": result["complete"],
                  "rows": result["mutants"], "rejected": result["rejected"], "no_tests": result["no_tests"],
                  "caller_gaps": result["caller_gaps"], "killed": [], "files": {}}
    _log_closures(ldir, closures(ldir, cwd, kept, record, result, task))
    _write(ldir, record)


def note_killed(ldir, mutant_id, reported=None, task=None):
    """reported is the mutant of the JSON report of the rerun, or None from a mutants that writes none."""
    saved = load(ldir)
    if not saved:
        return
    row = _rows_by_key(saved).get(mutant_id)
    if row and mutant_id not in (saved.get("killed") or []):
        reported = reported or {}
        how = "equivalent" if reported.get("status") == "EQUIVALENT" else "killed"
        _log_closures(ldir, [_closure(mutant_id, row, how, task, test=reported.get("detail") or "",
                                      test_file=reported.get("testFile") or None,
                                      internal_test=bool(reported.get("internalTest")))])
    saved["killed"] = sorted(set(saved.get("killed") or []) | {mutant_id})
    _write(ldir, saved)


# --------------------------------------------------------------------------------
# The history of how each row of the run closed, for a later count of tests, accepts and changes of the code
# --------------------------------------------------------------------------------

def _rows_by_key(saved):
    saved = saved or {}
    rows = {r.get("id"): {"status": r.get("status"), "type": r.get("type"), "file": r.get("file")}
            for r in saved.get("rows") or []}
    rows.update({gap_key(g): {"status": "CALLER GAP", "type": None, "file": g.get("file")}
                 for g in saved.get("caller_gaps") or []})
    rows.update({g.get("detail"): {"status": "NO TESTS", "type": None, "file": None}
                 for g in saved.get("no_tests") or []})
    rows.update({r.get("key"): {"status": "REJECTED", "type": PROPOSED, "file": r.get("file")}
                 for r in saved.get("rejected") or []})
    if incomplete_key(saved):
        rows[incomplete_key(saved)] = {"status": "INCOMPLETE", "type": None, "file": None}
    return rows


def closures(ldir, cwd, kept, record, result, task):
    before, after = _rows_by_key(kept), _rows_by_key(record)
    closed = set(kept.get("killed") or []) | set(accepted(ldir, kept.get("rows")))
    left = [key for key in before if key not in after and key not in closed]
    kills = {k["id"]: k for k in result.get("kills") or []}
    kills.update({k["bug"]: k for k in result.get("kills") or [] if k.get("bug")})
    read_all = bool(result.get("ran") and result.get("complete") and kept.get("base") == record.get("base"))
    files = sorted({before[key]["file"] for key in left if before[key]["file"]})
    hashes = content_hashes(cwd, files) if read_all and files else {}
    entries = []
    for key in left:
        row = before[key]
        if key in kills:
            kill = kills[key]
            entries.append(_closure(key, row, "killed", task, test=kill.get("test") or "",
                                    test_file=kill.get("test_file"), internal_test=kill.get("internal_test")))
        elif read_all:
            read = (kept.get("files") or {}).get(row["file"]) if row["file"] else None
            entries.append(_closure(key, row, "gone", task,
                                    source_changed=None if read is None else read != hashes.get(row["file"])))
    return entries


def _closure(key, row, how, task, **facts):
    return {"key": key, "how": how, **row, "at": now(), "task": task, **facts}


def _log_closures(ldir, entries):
    if not ldir or not entries:
        return
    with (Path(ldir) / CLOSURES).open("a") as fh:
        fh.writelines(json.dumps(entry) + "\n" for entry in entries)


def gap_key(gap):
    return f"{gap.get('file')}:{gap.get('function')}"


def incomplete_key(saved):
    if not saved or not saved.get("ran") or saved.get("complete", True):
        return None
    return f"incomplete run {saved.get('at')}"


def keys(saved):
    saved = saved or {}
    return ({r.get("id") for r in saved.get("rows") or []}
            | {gap_key(g) for g in saved.get("caller_gaps") or []}
            | {g.get("detail") for g in saved.get("no_tests") or []}
            | {r.get("key") for r in saved.get("rejected") or []}
            | ({incomplete_key(saved)} - {None}))


def accept(ldir, key, reason, task=None):
    saved = load(ldir)
    row = next((r for r in (saved or {}).get("rows") or [] if r.get("id") == key), None)
    with (Path(ldir) / ACCEPTED).open("a") as fh:
        fh.write(json.dumps({"key": key, "reason": reason, "at": now(), "task": task,
                             **line_and_change(row)}) + "\n")
    closed = _rows_by_key(saved).get(key) or {"status": None, "type": None, "file": None}
    _log_closures(ldir, [_closure(key, closed, "accepted", task, reason=reason)])


def line_and_change(row):
    """The fields of a mutant row that an accept records: all but the counter at the end of its id. A row from an
    older clerk has no text, and gives none."""
    if not row or row.get("text") is None:
        return {}
    return {"file": row.get("file"), "function": _function(row), "type": row.get("type"), "text": row["text"],
            "original": row.get("original") or "", "replacement": row.get("replacement") or ""}


def _function(row):
    """The function in a mutant id, which is <file>:<function>:<operator>#<counter>."""
    head = f"{row.get('file')}:"
    mutant_id = str(row.get("id") or "")
    if not mutant_id.startswith(head) or ":" not in mutant_id[len(head):]:
        return None
    return mutant_id[len(head):].rsplit(":", 1)[0]


def _accepts(ldir):
    """The last accept of each key and line: an accept again of the same row and line adds nothing."""
    p = Path(ldir) / ACCEPTED if ldir else None
    if not p or not p.is_file():
        return []
    out = {}
    for line in p.read_text().splitlines():
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(entry, dict) and entry.get("key") and entry.get("reason"):
            out[(entry["key"], entry.get("text"), entry.get("original"), entry.get("replacement"))] = entry
    return list(out.values())


def accepted(ldir, rows=()):
    """{key: reason} for each key that an accept closes. An accept that records the line of a mutant closes one row
    of rows with the same file, function, operator, text of the line and change. The counter in the id of that
    row can differ, as an edit above the row changes it. Each other accept closes its own key."""
    entries = _accepts(ldir)
    out = {e["key"]: e["reason"] for e in entries if "text" not in e}
    free = [e for e in entries if "text" in e]
    for same_key in (True, False):
        for row in rows or []:
            if row.get("id") in out:
                continue
            entry = next((e for e in free if _closes(e, row, same_key)), None)
            if entry:
                out[row["id"]] = entry["reason"]
                free.remove(entry)
    return out


def _closes(entry, row, same_key):
    if same_key and entry["key"] != row.get("id"):
        return False
    if row.get("text") is None:
        return same_key
    mine = line_and_change(row)
    return all(_same_text(row.get("file"), entry.get(f), mine[f]) for f in ("text", "original", "replacement")) \
        and all(entry.get(f) == mine[f] for f in ("file", "function", "type"))


def _same_text(path, a, b):
    if str(path).endswith(INDENTATION_MATTERS):
        return a == b
    return " ".join(str(a or "").split()) == " ".join(str(b or "").split())


def keyed(result):
    """(item, key) for each row, group, caller gap and rejection of result."""
    return ([(m, m.get("id")) for m in result.get("mutants") or []]
            + [(g, g.get("detail")) for g in result.get("no_tests") or []]
            + [(g, gap_key(g)) for g in result.get("caller_gaps") or []]
            + [(r, r.get("key")) for r in result.get("rejected") or []])


def mark_accepted(ldir, result):
    """Puts on each item of keyed(result) the reason of the accept that closes it."""
    taken = accepted(ldir, result.get("mutants"))
    for item, key in keyed(result):
        if key in taken:
            item["accepted"] = taken[key]
        else:
            item.pop("accepted", None)


def changed_after_accept(ldir, open_keys):
    """The keys of open_keys whose accept records a line or a change that the row now does not have."""
    named = {e["key"] for e in _accepts(ldir) if "text" in e}
    return [key for key in open_keys if key in named]


def _one_line(text):
    return " ".join(str(text or "").split())


def finish_check(root, ldir, files):
    """(findings, kind, state): kind is "tests_fail", "stale" or "rows" for a refusal, and None for a pass,
    whose state says what was checked."""
    top = Path(root).resolve()
    named = []
    for f in files:
        try:
            named.append(Path(f).resolve().relative_to(top).as_posix())
        except ValueError:
            continue
    sources = [p for p in named if source_file(p)
               and _git(root, "diff", "--quiet", "HEAD", "--", p) is None]
    if not sources:
        return [], None, "not checked: the task changes no Go, Python or Elixir file outside the tests"
    return check_sources(root, ldir, sources)


def check_sources(root, ldir, sources):
    """(findings, kind, state) as finish_check gives them, for source files named by the caller."""
    if not ldir:
        return [], None, "not checked: no run is open"
    saved = load(ldir)
    if saved and not saved.get("ran") and saved.get("tests_fail"):
        return ([{"file": ", ".join(sources), "status": "TESTS FAIL", "row": saved.get("reason")}],
                "tests_fail", None)
    if saved and not saved.get("ran"):
        return [], None, f"not checked: the last clerk mutants did not run: {saved.get('reason')}"
    hashes = content_hashes(root, sources)
    read = (saved or {}).get("files") or {}
    stale = [p for p in sources if read.get(p) != hashes.get(p)]
    if stale:
        exe, why = locate()
        if not exe:
            return [], None, f"not checked: {why}"
        return [{"file": p, "status": "CHANGED AFTER THE LAST RUN" if p in read else "NOT READ BY A RUN"}
                for p in stale], "stale", None

    taken, mine = accepted(ldir, saved.get("rows")), set(sources)
    closed = set(saved.get("killed") or []) | set(taken)
    findings = []
    for r in saved.get("rows") or []:
        if r.get("status") in SURVIVED + NO_VERDICT and r.get("file") in mine and r.get("id") not in closed:
            text = r["bug"] if r.get("bug") else (f"{r.get('type')}: {_one_line(r.get('original'))} -> "
                                                  f"{_one_line(r.get('replacement')) or '(nothing)'}")
            findings.append({"key": r.get("id"), "file": r.get("file"), "line": r.get("line"),
                             "status": r.get("status"), "row": text})
    for g in saved.get("caller_gaps") or []:
        if g.get("file") in mine and gap_key(g) not in taken:
            findings.append({"key": gap_key(g), "file": g.get("file"), "status": "CALLER GAP",
                             "row": f"lines {','.join(map(str, g.get('lines') or []))} not run by the tests of "
                                    f"{', '.join(g.get('callers') or [])}"})
    for g in saved.get("no_tests") or []:
        if mine & set(g.get("files") or []) and g.get("detail") not in taken:
            findings.append({"key": g.get("detail"), "file": ", ".join(sorted(mine & set(g["files"]))),
                             "status": "NO TESTS", "row": f"{g.get('mutants')} mutants"})
    for r in saved.get("rejected") or []:
        if r.get("key") not in taken:
            findings.append({"key": r.get("key"), "file": r.get("file"), "status": "REJECTED",
                             "row": r.get("reason")})
    incomplete = incomplete_key(saved)
    if incomplete and incomplete not in taken:
        findings.append({"key": incomplete, "file": ", ".join(sorted(mine)), "status": "INCOMPLETE",
                         "row": "the run stopped at its time limit, so its rows leave out each mutant "
                                "that got no verdict: run clerk mutants again, or accept this key "
                                "with the reason"})
    if findings:
        return findings, "rows", None
    state = "clean"
    if not saved.get("complete", True):
        state += "; the last run stopped at its time limit, so it holds only the mutants that got a verdict"
    return [], None, state
