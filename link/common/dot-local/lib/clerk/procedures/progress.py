"""The progress of a round, read back from the log that the audit runner writes.

The runner writes `progress.jsonl`, one record for each thing that happened, beside the
drawn `progress.log`. `read_records` reads the records; the drawn log is for a person.
"""

import json
import os
from pathlib import Path

from clerk.base.lib import ClerkError
from clerk.base.repo import repo

class Group:
    def __init__(self, title):
        self.title = title
        self.rows = {}      # row -> {"state", "detail", "doing", "cost"}
        self.order = []
        self.lines = []     # anything that belongs to the group rather than a row

    def row(self, name):
        if name not in self.rows:
            self.rows[name] = {"state": "run", "detail": "", "doing": "", "cost": None}
            self.order.append(name)
        return self.rows[name]


def read_records(lines):
    """The same groups and rows, from the records a runner writes beside its log. Each
    line is one `clerk.procedures.render.Progress`, so nothing here has to recognise a prefix or
    read a number back out of a rendered figure."""
    groups, tail = [], []
    for raw in lines:
        raw = raw.strip()
        if not raw:
            continue
        try:
            r = json.loads(raw)
        except json.JSONDecodeError:
            # A line still being written. The next frame is 0.3s away and will have it.
            continue
        kind, text = r.get("kind"), r.get("text", "")
        if kind == "summary":
            tail.append(raw)
            continue
        if kind == "step":
            groups.append(Group(text))
            continue
        if not groups:
            continue
        g = groups[-1]
        if kind == "started":
            g.row(r["row"])
        elif kind == "activity":
            if r.get("row"):
                g.row(r["row"])["doing"] = text
            elif g.order:
                g.rows[g.order[-1]]["doing"] = text
            else:
                g.lines.append(text)
        elif kind == "result":
            row = g.row(r.get("row") or text)
            row["state"] = "ok" if r.get("ok") else "bad"
            row["detail"] = text if r.get("row") else ""
            row["doing"] = ""
            row["cost"] = r.get("cost_usd")
        elif kind in ("note", "reply"):
            g.lines.append(text)
    return groups, tail


def find_log(explicit):
    """The log this call watches: the one named, else the open run's, else the branch's
    ad-hoc audit. Read-only — watching never opens a ledger that was not there."""
    if explicit:
        return explicit
    r = repo(os.getcwd())
    common = r.common_dir
    if not common:
        raise ClerkError("not a git repository")
    ldir = r.ledger_dir
    slug = Path(ldir).name if ldir else None
    branch = r.current_branch
    for p in ([Path(common) / "clerk" / "runs" / slug / "progress.log"] if slug else []) + \
             ([Path(common) / "clerk" / "audits" / str(branch).replace("/", "-") / "progress.log"]
              if branch else []):
        if p.exists():
            return str(p)
    raise ClerkError("no progress log here — `clerk audit status` prints the path a round will "
                     "write to, and one appears when a run or a round starts", 3)
