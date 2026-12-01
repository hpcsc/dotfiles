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

from clerk_repo import repo_root, resolve_mutants_env

INSTALL = "mise install github:hpcsc/mutants"
NEEDED_FLAGS = ("--caller-gaps", "--proposals", "--proposals-anywhere")
REPORTED = ("LIVED", "NOT COVERED", "TIMED OUT", "INFRA ERROR", "UNSTABLE")
SURVIVED = ("LIVED", "NOT COVERED")
NO_VERDICT = ("TIMED OUT", "INFRA ERROR", "UNSTABLE")
PROPOSED = "PROPOSED"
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

TEST_PATH_RE = re.compile(r"(_test\.go|\.test\.[jt]sx?|\.spec\.[jt]sx?|_test\.exs|(^|/)test/.+\.ex|(^|/)test_[^/]*\.py|_test\.py|(^|/)conftest\.py)$")
# mutants has an adapter for these languages.
MUTATED_FILE_RE = re.compile(r"\.(go|py|ex)$")


def line_ranges(lines):
    out, start, prev = [], None, None
    for n in sorted(lines or []):
        if start is not None and n == prev + 1:
            prev = n
            continue
        if start is not None:
            out.append(f"{start}-{prev}" if prev != start else f"{start}")
        start = prev = n
    if start is not None:
        out.append(f"{start}-{prev}" if prev != start else f"{start}")
    return ",".join(out)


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
