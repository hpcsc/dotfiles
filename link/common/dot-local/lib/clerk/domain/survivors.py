import json
from pathlib import Path

from clerk.base.lib import git_ok
from clerk.adapters.mutants import (INDENTATION_MATTERS, NO_VERDICT, PROPOSED, SURVIVED, changed_sources, content_hashes,
                           lines_to_test, locate, merge_no_tests, outside, source_file, store_contents)
from clerk.base.repo import now

SAVED = "mutants.json"
ACCEPTED = "mutants-accepted.jsonl"
CLOSURES = "mutants-closures.jsonl"


class Survivors:
    def __init__(self, ldir):
        self.dir = Path(ldir) if ldir else None

    def load(self):
        p = self.dir / SAVED if self.dir else None
        if not p or not p.is_file():
            return None
        try:
            return json.loads(p.read_text())
        except json.JSONDecodeError:
            return None

    def _write(self, record):
        tmp = self.dir / f"{SAVED}.tmp"
        tmp.write_text(json.dumps(record, indent=2) + "\n")
        tmp.replace(self.dir / SAVED)

    def save(self, cwd, base, result, every_operator, task=None):
        """A run of some operators adds its rows and never counts as a read of the content, so it
        cannot stand in for a run of every operator."""
        if not self.dir or not self.dir.is_dir():
            return
        saved = self.load()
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
        self._log_closures(self._closures(cwd, kept, record, result, task))
        self._write(record)

    def note_killed(self, mutant_id, reported=None, task=None):
        """reported is the mutant of the JSON report of the rerun, or None from a mutants that writes none."""
        saved = self.load()
        if not saved:
            return
        row = _rows_by_key(saved).get(mutant_id)
        if row and mutant_id not in (saved.get("killed") or []):
            reported = reported or {}
            how = "equivalent" if reported.get("status") == "EQUIVALENT" else "killed"
            self._log_closures([_closure(mutant_id, row, how, task, test=reported.get("detail") or "",
                                         test_file=reported.get("testFile") or None,
                                         internal_test=bool(reported.get("internalTest")))])
        saved["killed"] = sorted(set(saved.get("killed") or []) | {mutant_id})
        self._write(saved)

    def _closures(self, cwd, kept, record, result, task):
        before, after = _rows_by_key(kept), _rows_by_key(record)
        closed = set(kept.get("killed") or []) | set(self.accepted(kept.get("rows")))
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

    def _log_closures(self, entries):
        if not self.dir or not entries:
            return
        with (self.dir / CLOSURES).open("a") as fh:
            fh.writelines(json.dumps(entry) + "\n" for entry in entries)

    def accept(self, key, reason, task=None):
        saved = self.load()
        row = next((r for r in (saved or {}).get("rows") or [] if r.get("id") == key), None)
        with (self.dir / ACCEPTED).open("a") as fh:
            fh.write(json.dumps({"key": key, "reason": reason, "at": now(), "task": task,
                                 **line_and_change(row)}) + "\n")
        closed = _rows_by_key(saved).get(key) or {"status": None, "type": None, "file": None}
        self._log_closures([_closure(key, closed, "accepted", task, reason=reason)])

    def _accepts(self):
        """The last accept of each key and line: an accept again of the same row and line adds nothing."""
        p = self.dir / ACCEPTED if self.dir else None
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

    def accepted(self, rows=()):
        """{key: reason} for each key that an accept closes. An accept that records the line of a mutant closes one
        row of rows with the same file, function, operator, text of the line and change. The counter in the id of
        that row can differ, as an edit above the row changes it. Each other accept closes its own key."""
        entries = self._accepts()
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

    def mark_accepted(self, result):
        """Puts on each item of keyed(result) the reason of the accept that closes it."""
        taken = self.accepted(result.get("mutants"))
        for item, key in keyed(result):
            if key in taken:
                item["accepted"] = taken[key]
            else:
                item.pop("accepted", None)

    def changed_after_accept(self, open_keys):
        """The keys of open_keys whose accept records a line or a change that the row now does not have."""
        named = {e["key"] for e in self._accepts() if "text" in e}
        return [key for key in open_keys if key in named]

    def changed_since_last_run(self, cwd, base):
        """(files, None): the changed source files whose content differs from what the kept run of every
        operator read, and the files it read that no longer change. (None, why) when no kept run can stand in."""
        saved = self.load()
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

    def lines_since_last_run(self, cwd, base, files):
        """lines_to_test against the kept run. A row that a rerun killed is closed, so its line needs no mutant."""
        saved = self.load() or {}
        killed = set(saved.get("killed") or [])
        rows = [r for r in saved.get("rows") or [] if r.get("id") not in killed]
        return lines_to_test(cwd, base, files, saved.get("files") or {}, rows, saved.get("no_tests"))

    def check_finish(self, root, files):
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
                   and not git_ok("diff", "--quiet", "HEAD", "--", p, cwd=root)]
        if not sources:
            return [], None, "not checked: the task changes no Go, Python or Elixir file outside the tests"
        return self.open_in(root, sources)

    def open_in(self, root, sources):
        """(findings, kind, state) as check_finish gives them, for source files named by the caller."""
        if not self.dir:
            return [], None, "not checked: no run is open"
        saved = self.load()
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

        taken, mine = self.accepted(saved.get("rows")), set(sources)
        closed = set(saved.get("killed") or []) | set(taken)
        findings = []
        for r in saved.get("rows") or []:
            if r.get("status") in SURVIVED + NO_VERDICT and r.get("file") in mine and r.get("id") not in closed:
                text = r["bug"] if r.get("bug") else (f"{r.get('type')}: {_one_line(r.get('original'))} -> "
                                                      f"{_one_line(r.get('replacement')) or '(nothing)'}")
                findings.append({"key": r.get("id"), "file": r.get("file"), "line": r.get("line"),
                                 "status": r.get("status"), "row": text})
        for g in saved.get("caller_gaps") or []:
            if g.get("file") in mine and caller_gap_key(g) not in taken:
                findings.append({"key": caller_gap_key(g), "file": g.get("file"), "status": "CALLER GAP",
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


def open_proposals(saved, result):
    """The rows and the rejections of the saved proposals that this run did not run and no rerun
    killed: a run without the file of proposals cannot close them."""
    ran = set(result["proposed"]) | {r["key"] for r in result["rejected"]}
    killed = set(saved.get("killed") or [])
    rows = [r for r in saved.get("rows") or []
            if r.get("type") == PROPOSED and r.get("bug") not in ran and r.get("id") not in killed]
    rejections = [r for r in saved.get("rejected") or [] if r.get("key") not in ran]
    return rows, rejections


def _rows_by_key(saved):
    saved = saved or {}
    rows = {r.get("id"): {"status": r.get("status"), "type": r.get("type"), "file": r.get("file")}
            for r in saved.get("rows") or []}
    rows.update({caller_gap_key(g): {"status": "CALLER GAP", "type": None, "file": g.get("file")}
                 for g in saved.get("caller_gaps") or []})
    rows.update({g.get("detail"): {"status": "NO TESTS", "type": None, "file": None}
                 for g in saved.get("no_tests") or []})
    rows.update({r.get("key"): {"status": "REJECTED", "type": PROPOSED, "file": r.get("file")}
                 for r in saved.get("rejected") or []})
    if incomplete_key(saved):
        rows[incomplete_key(saved)] = {"status": "INCOMPLETE", "type": None, "file": None}
    return rows


def _closure(key, row, how, task, **facts):
    return {"key": key, "how": how, **row, "at": now(), "task": task, **facts}


def caller_gap_key(gap):
    return f"{gap.get('file')}:{gap.get('function')}"


def incomplete_key(saved):
    if not saved or not saved.get("ran") or saved.get("complete", True):
        return None
    return f"incomplete run {saved.get('at')}"


def keys(saved):
    saved = saved or {}
    return ({r.get("id") for r in saved.get("rows") or []}
            | {caller_gap_key(g) for g in saved.get("caller_gaps") or []}
            | {g.get("detail") for g in saved.get("no_tests") or []}
            | {r.get("key") for r in saved.get("rejected") or []}
            | ({incomplete_key(saved)} - {None}))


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
            + [(g, caller_gap_key(g)) for g in result.get("caller_gaps") or []]
            + [(r, r.get("key")) for r in result.get("rejected") or []])


def _one_line(text):
    return " ".join(str(text or "").split())
