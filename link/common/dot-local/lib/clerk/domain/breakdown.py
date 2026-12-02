"""The breakdown of one deliverable: the tasks that a person writes in tasks/<story>.md, and
the task record that clerk keeps beside it in tasks/<story>.json. A task is done once, and
in the order that its dependencies allow."""

import json
import re
from pathlib import Path

from clerk.base.lib import ClerkError
from clerk.base.repo import breakdown_side, find_archived, task_record_for

NEEDS_PATTERNS = ("high", "medium")
_TASK_HEADING = re.compile(r"^###\s+Task\s+(\d+):")
_CHECKBOX = re.compile(r"^\s*- \[([ xX])\]")


class Assessment:
    """How sure the breakdown is of how to build a task, and what being wrong would cost.
    The two answer different questions, so they are kept apart."""

    def __init__(self, record):
        self.record = record

    @property
    def certainty(self):
        return self.record.get("certainty")

    @property
    def blast_radius(self):
        return self.record.get("blast_radius")

    @property
    def patterns(self):
        refs = self.record.get("patterns_to_follow")
        return refs if isinstance(refs, list) else []

    @property
    def assessed(self):
        return self.certainty is not None or self.blast_radius is not None

    def needs_patterns(self):
        """A high or medium certainty claims that the repository already shows how, so it
        must name where."""
        return self.certainty in NEEDS_PATTERNS and not self.patterns

    def pause_reasons(self):
        """Why the task pauses after its tests when the gears are on."""
        return [reason for reason, hit in (("certainty low", self.certainty == "low"),
                                           ("blast radius high", self.blast_radius == "high")) if hit]


class Task:
    """One unit of a breakdown: its number, its dependencies, and its done flag."""

    def __init__(self, record):
        self.record = record

    @property
    def n(self):
        return self.record["n"]

    @property
    def done(self):
        return self.record.get("done") is True

    @property
    def depends_on(self):
        return self.record.get("depends_on") or []

    @property
    def assessment(self):
        return Assessment(self.record)

    def blocked_by(self, done):
        return [d for d in self.depends_on if d not in done]


class Breakdown:
    """The tasks of one deliverable, read from the task record beside the breakdown."""

    def __init__(self, record_path, data, tasks_file=None, archived=False):
        self.record_path = Path(record_path)
        self.data = data
        self.tasks_file = Path(tasks_file) if tasks_file else self.record_path.with_suffix(".md")
        self.archived = archived

    @classmethod
    def load(cls, record_path, tasks_file=None, archived=False):
        """The breakdown of a task record. A record that does not read ends the command."""
        try:
            data = json.loads(Path(record_path).read_text())
        except (OSError, json.JSONDecodeError, UnicodeDecodeError) as e:
            raise ClerkError(f"could not read {record_path}: {e}")
        if not isinstance(data, dict):
            raise ClerkError(f"{record_path} is not a task record")
        return cls(record_path, data, tasks_file, archived)

    @classmethod
    def beside(cls, tasks_file):
        """The breakdown of a tasks/<story>.md, or None when no task record is beside it."""
        side = task_record_for(tasks_file)
        return cls.load(side, tasks_file) if side else None

    @staticmethod
    def locate(run):
        """(breakdown file, task record, archived) of the breakdown that the run bound, or
        (None, None, False). `clerk land` moves both into tasks/completed/, and a run that
        has landed still reads them from there."""
        bd = run.section("breakdown") if run else None
        if not bd:
            return None, None, False
        tf, side = Path(bd["tasks_file"]), Path(breakdown_side(bd))
        if tf.exists():
            return tf, side, False
        atf = find_archived(tf)
        if atf:
            return atf, atf.with_suffix(".json"), True
        return tf, side, False

    @classmethod
    def of(cls, run):
        """The breakdown that the run bound, or None when it bound none or its task record
        is gone."""
        tf, side, archived = cls.locate(run)
        if tf is None or not side.exists():
            return None
        return cls.load(side, tf, archived)

    @property
    def tasks(self):
        return [Task(t) for t in self.data.get("tasks") or [] if isinstance(t, dict)]

    def task(self, n):
        return next((t for t in self.tasks if t.n == n), None)

    @property
    def done(self):
        return {t.n for t in self.tasks if t.done}

    @property
    def open_tasks(self):
        return [t for t in self.tasks if not t.done]

    @property
    def finished(self):
        return not self.open_tasks

    def progress(self):
        return {"done": len(self.done), "total": len(self.tasks)}

    def next(self):
        """The first task whose dependencies are all done, with the shape of the queue."""
        done, open_ = self.done, self.open_tasks
        ready = [t for t in open_ if not t.blocked_by(done)]
        first = min(ready, key=lambda t: t.n) if ready else None
        return {"done": not open_, "total": len(self.tasks), "remaining": len(open_),
                "blocked": len(open_) - len(ready), "task": first.record if first else None}

    def criteria(self):
        """The acceptance criteria of each task section, counted from the breakdown file. It
        is the record of which criteria someone walked, ticked by hand, not run progress.
        Only a checkbox inside a `### Task N:` section counts."""
        counts, n = {}, None
        for line in self.tasks_file.read_text(errors="replace").splitlines():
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

    def status(self, label=None):
        """Progress for a person, with the assessment of each task rolled up as `gears`,
        whatever the flag says: the flag decides how a run drives, not whether the
        assessment is there to read."""
        tasks, crit, done = self.tasks, self.criteria(), self.done
        progress, unwalked = [], []
        for t in tasks:
            k = crit.get(t.n, {"total": 0, "ticked": 0})
            if t.done and k["total"] > k["ticked"]:
                unwalked.append(t.n)
            a = t.assessment
            progress.append({"n": t.n, "title": t.record.get("title"), "done": t.done,
                             "certainty": a.certainty, "blast_radius": a.blast_radius,
                             "criteria": {"total": k["total"], "ticked": k["ticked"],
                                          "unticked": k["total"] - k["ticked"]},
                             "blocked_by": t.blocked_by(done)})
        total_c = sum(c["total"] for c in crit.values())
        ticked_c = sum(c["ticked"] for c in crit.values())
        return {"tasks_file": label or str(self.tasks_file), "task_record": str(self.record_path),
                "archived": self.archived,
                "total": len(tasks), "done": len(done), "remaining": len(tasks) - len(done),
                "criteria": {"total": total_c, "ticked": ticked_c, "unticked": total_c - ticked_c},
                "done_with_unticked_criteria": unwalked,
                "gears": {"low_certainty": [t.n for t in tasks if t.assessment.certainty == "low"],
                          "high_blast_radius": [t.n for t in tasks if t.assessment.blast_radius == "high"],
                          "unassessed": [t.n for t in tasks if "certainty" not in t.record]},
                "progress": progress, "next": self.next()}

    def task_to_finish(self, n):
        """Task n, when it can be finished: it is in the record, and it is not done. A task
        is never redone."""
        task = self.task(n)
        if task is None:
            raise ClerkError(f"no Task {n} in {self.record_path.name}")
        if task.done:
            raise ClerkError(f"Task {n} is already done — a task is never redone")
        return task

    def finish(self, n):
        self.task_to_finish(n).record["done"] = True

    def save(self):
        try:
            self.record_path.write_text(json.dumps(self.data, indent=2) + "\n")
        except OSError:
            raise ClerkError(f"could not rewrite {self.record_path} — report this and stop; do not mark it done by hand")

    def precedents(self):
        """(text, task number) for each pattern that a task names to follow."""
        return [(text, t.n) for t in self.tasks for text in t.assessment.patterns]

    def affected_files(self):
        return {f for t in self.tasks for f in t.record.get("affected_files") or []}
