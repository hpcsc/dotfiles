"""The decisions that an orchestrator records for one story, in tasks/<story>/decisions.md: a
section for each, with its fields. The file is the only record, and a person can edit it, so a
change here touches one section and leaves the rest as it is written."""

import re

from clerk.base.lib import ClerkError

HEADING = re.compile(r"^## (\d+)\. (.+?) · (.+) · (\d{4}-\d\d-\d\d(?: \d\d:\d\d)?)\s*$")
FIELD = re.compile(r"^(Message|Decision|Why|Review|Reviewed):\s*(.*)$")
REQUIRED = ("kind", "on", "message", "decision", "why", "review")


def fields_of(lines):
    fields, name = {}, None
    for line in lines:
        m = FIELD.match(line)
        if m:
            name = m[1]
            fields[name] = [m[2]]
        elif name:
            fields[name].append(line)
    return {name: "\n".join(value).strip() for name, value in fields.items()}


def entry_text(n, at, entry):
    review = "yes" if entry["review"] else "no"
    note = (entry.get("note") or "").strip()
    return [f"## {n}. {entry['kind'].strip()} · {entry['on'].strip()} · {at}",
            f"Message: {entry['message'].strip()}",
            f"Decision: {entry['decision'].strip()}",
            f"Why: {entry['why'].strip()}",
            f"Review: {review}" + (f". {note}" if note else "")]


class Decisions:
    def __init__(self, text):
        self.head, self.sections = [], []
        for line in text.splitlines():
            if line.startswith("## "):
                self.sections.append([line])
            elif self.sections:
                self.sections[-1].append(line)
            else:
                self.head.append(line)

    def text(self):
        return "\n".join([*self.head, *(line for section in self.sections for line in section)]).rstrip() + "\n"

    def entries(self):
        """Each decision, with its place in the file as its `id`. A section that a person or
        an agent wrote in another form is one too, when it names a decision."""
        found = []
        for i, (heading, *body) in enumerate(self.sections, 1):
            m, fields = HEADING.match(heading), fields_of(body)
            if not m and "Decision" not in fields:
                continue
            review = fields.get("Review", "")
            found.append({
                "id": i,
                "n": int(m[1]) if m else None,
                "kind": m[2] if m else "decision",
                "on": m[3] if m else heading.removeprefix("## ").strip(),
                "at": m[4] if m else None,
                "message": fields.get("Message", ""),
                "decision": fields.get("Decision", ""),
                "why": fields.get("Why", ""),
                "review": review.lower().startswith("yes"),
                "note": re.sub(r"^(yes|no)\b[.:,]?\s*", "", review, flags=re.I),
                "reviewed_at": fields.get("Reviewed") or None,
            })
        return found

    def add(self, entry, at):
        missing = [k for k in REQUIRED if entry.get(k) in (None, "")]
        if missing:
            raise ClerkError(f"the entry has no {', '.join(missing)}")
        if not isinstance(entry["review"], bool):
            raise ClerkError("review is true for a decision made without the user, and false for one that the user made")
        if any("\n" in entry[k] or " · " in entry[k] for k in ("kind", "on")):
            raise ClerkError("kind and on are one line each, with no ' · '")
        if any(line.startswith("## ") for k in REQUIRED[:-1] for line in entry[k].splitlines()):
            raise ClerkError("a line of an entry cannot start with '## ', because the file starts each decision with it")
        n = max((e["n"] or 0 for e in self.entries()), default=0) + 1
        last = self.sections[-1] if self.sections else self.head
        if last and last[-1].strip():
            last.append("")
        self.sections.append(entry_text(n, at, entry))
        return n

    def mark_reviewed(self, entry_id, at):
        """`at` is the day of the review, or None to take the mark away."""
        if entry_id not in [e["id"] for e in self.entries()]:
            raise ClerkError(f"no decision {entry_id}")
        section = [line for line in self.sections[entry_id - 1] if not line.startswith("Reviewed:")]
        if at:
            end = len(section)
            while not section[end - 1].strip():
                end -= 1
            section.insert(end, f"Reviewed: {at}")
        self.sections[entry_id - 1] = section
