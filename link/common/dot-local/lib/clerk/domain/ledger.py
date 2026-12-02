"""The run ledger, and the facts every clerk command reads from it.

A run lives under <git-common-dir>/clerk/runs/<slug>/ and its slug is the branch name,
which is the pairing `clerk prepare` already uses to match a worktree to its breakdown. It
sits in the common dir rather than the worktree's because the last steps of a run — the
fast-forward and the learnings — happen in the main checkout after the worktree is gone.

Most evidence of a run's position is a clerk command having run, so the core appends one
line per command to the run's events file, and clerk.domain.evidence reads that log. `Situation` is
`clerk prepare`'s facts for this tree, resolved once per call, with the run this call
belongs to.
"""

import fcntl
import json
import os
import subprocess
import threading
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

from clerk.base.claim import Claim
from clerk.base.lib import git
from clerk.base.repo import breakdown_side, find_archived, ledger_read, now, run_section

CALLERS = ("ui", "inbound", "outbound", "async", "exported")
# The request match has its own key in run.json, and the shell suites read it there.
CLAIM_SECTIONS = {"match-request": "match_request"}
_FILE_LOCKS = {}
_FILE_LOCKS_GUARD = threading.Lock()


# --------------------------------------------------------------------------------
# git
# --------------------------------------------------------------------------------

def ref_exists(branch, cwd):
    return git("show-ref", "--verify", "--quiet", f"refs/heads/{branch}", cwd=cwd).returncode == 0


def is_ancestor(branch, of, cwd):
    return git("merge-base", "--is-ancestor", branch, of, cwd=cwd).returncode == 0


def detect_harness():
    h = os.environ.get("CLERK_HARNESS")
    if h:
        return h
    if os.environ.get("CLAUDECODE"):
        return "claude"
    if any(k.startswith("OPENCODE") for k in os.environ):
        return "opencode"
    return "claude"


# --------------------------------------------------------------------------------
# The ledger
# --------------------------------------------------------------------------------

class Run:
    def __init__(self, path):
        self.dir = Path(path)
        self.slug = self.dir.name

    def exists(self):
        return (self.dir / "run.json").exists()

    def read(self, name, default=None):
        return ledger_read(self.dir / name, default)

    def section(self, name, default=None):
        return run_section(self.dir, name, default)

    def put(self, **fields):
        """Keys into run.json, the rest of the file untouched — the run's whole record
        lives there. audit.json stays its own file: a live round is written from the
        runner's worker threads as each agent lands, and folding it in would put a
        whole-file rewrite of the run's identity behind every one of those writes."""
        meta = self.read("run.json", {})
        meta.update(fields)
        self.write("run.json", meta)

    def write(self, name, obj):
        self.dir.mkdir(parents=True, exist_ok=True)
        tmp = self.dir / f"{name}.tmp"
        tmp.write_text(json.dumps(obj, indent=2) + "\n")
        tmp.replace(self.dir / name)

    def append(self, name, obj):
        self.dir.mkdir(parents=True, exist_ok=True)
        with (self.dir / name).open("a") as fh:
            fh.write(json.dumps(obj) + "\n")

    @contextmanager
    def locked(self, name):
        self.dir.mkdir(parents=True, exist_ok=True)
        path = str(self.dir / f"{name}.lock")
        with _FILE_LOCKS_GUARD:
            held = _FILE_LOCKS.setdefault(path, {"in_process": threading.RLock(), "depth": 0, "file": None})
        # A signal handler runs on the thread that it interrupts, and can save while that thread holds the lock.
        with held["in_process"]:
            if held["depth"] == 0:
                held["file"] = open(path, "a")
                fcntl.flock(held["file"], fcntl.LOCK_EX)
            held["depth"] += 1
            try:
                yield
            finally:
                held["depth"] -= 1
                if held["depth"] == 0:
                    held["file"].close()
                    held["file"] = None

    @property
    def meta(self):
        return self.read("run.json", {})

    @property
    def finished(self):
        return bool(self.meta.get("finished"))

    @property
    def done(self):
        return self.section("done", {})

    def mark(self, key, record):
        d = dict(self.done)
        d[key] = record
        self.put(done=d)

    def claim(self, step):
        section = CLAIM_SECTIONS.get(step)
        return Claim.from_record(self.section(section) if section else self.done.get(step))

    def record_claim(self, step, code_tree, **facts):
        claim = Claim(code_tree, now(), facts)
        section = CLAIM_SECTIONS.get(step)
        if section:
            self.put(**{section: claim.record()})
        else:
            self.mark(step, claim.record())
        return claim


def runs_root(common):
    return Path(common) / "clerk" / "runs"


def run_summary(run, cwd):
    bd = run.section("breakdown")
    progress = None
    side = breakdown_side(bd)
    side_path = Path(side) if side else None
    if side_path and not side_path.exists():
        side_path = find_archived(side_path) or side_path
    if side_path and side_path.exists():
        side = json.loads(side_path.read_text())
        tasks = side.get("tasks", [])
        progress = {"done": sum(1 for t in tasks if t.get("done")), "total": len(tasks)}
    return {"slug": run.slug, "request": run.meta.get("request"), "started_at": run.meta.get("started_at"),
            "finished": run.finished, "branch_exists": ref_exists(run.slug, cwd),
            "breakdown": bd["tasks_file"] if bd else None, "tasks": progress}


# --------------------------------------------------------------------------------
# Context: the facts every step reads
# --------------------------------------------------------------------------------

def session_id():
    return os.environ.get("CLAUDE_CODE_SESSION_ID") or os.environ.get("OPENCODE_SESSION_ID") or None


def age_seconds(at):
    try:
        then = datetime.strptime(at, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return float("inf")
    return (datetime.now(timezone.utc) - then).total_seconds()


def receipt_state(situation):
    """(fresh, receipt, why) as `clerk prepare` judged it — fresh when the receipt passed
    and describes HEAD's code tree. The same judgment land and verify make."""
    rs = situation.facts.get("receipt") or {}
    rec = rs if rs.get("recorded") else None
    return bool(rs.get("fresh")), rec, rs.get("why")


# --------------------------------------------------------------------------------
# The live audit round's runner
# --------------------------------------------------------------------------------


def runner_alive(pid):
    """Whether the process a live round names is still the one driving it. The pid alone
    does not say: numbers are reused, and a stranger's process would read as a runner."""
    try:
        os.kill(int(pid), 0)
    except (ProcessLookupError, TypeError, ValueError):
        return False
    except PermissionError:
        return True
    ps = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True)
    return "clerk" in ps.stdout
