"""The receipt of a checkout: the last run of the suite, the commit it ran against, and its
output. A receipt describes the code, so a commit that changes only tasks/ keeps it."""

import json
from pathlib import Path

from clerk.base.claim import Claim
from clerk.base.lib import ClerkError


class Receipt:
    """The last run of the suite in one checkout, as `clerk receipt` recorded it."""

    def __init__(self, path, record):
        self.path = Path(path) if path else None
        self.record = record

    @classmethod
    def at(cls, state):
        """The receipt in a state folder. A receipt that does not read counts as one with
        no facts, so it is never fresh."""
        path = Path(state) / "receipt.json" if state else None
        if not path or not path.is_file():
            return cls(path, None)
        try:
            record = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            record = {}
        return cls(path, record if isinstance(record, dict) else {})

    @property
    def passed(self):
        return bool(self.record) and self.record.get("passed") is True

    def state(self, repo, head):
        """Whether the receipt still describes HEAD: it passed, and the code it ran against
        is the code at HEAD by code tree."""
        if self.record is None:
            return {"recorded": False, "fresh": False, "passed": False, "sha": None, "command": None,
                    "at": None, "why": "no suite receipt recorded"}
        r = self.record
        sha = r.get("sha") or ""
        fresh, why = False, None
        if not self.passed:
            why = f"the recorded receipt failed: {r.get('command') or ''}"
        elif sha != head and not Claim(repo.code_tree(sha)).holds_at(repo.code_tree(head)):
            why = (f"the receipt describes {sha[:8]}, HEAD is {(head or '')[:8]} — the tree changed after "
                   f"the suite ran, and the code changed with it, not only tasks/; re-run it")
        else:
            fresh = True
        return {"recorded": True, "fresh": fresh, "passed": self.passed, "sha": sha,
                "command": r.get("command") or "", "at": r.get("at") or "", "why": why}

    def earlier_passing(self, command):
        """The record of this receipt when it is a passing run of the same command, for the
        durations that a slow test is measured against."""
        return self.record if self.passed and self.record.get("command") == command else None

    def save(self):
        try:
            self.path.write_text(json.dumps(self.record) + "\n")
        except OSError:
            raise ClerkError(f"cannot write {self.path}")
