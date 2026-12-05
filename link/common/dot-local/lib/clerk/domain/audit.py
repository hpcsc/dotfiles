import copy
import os
import re
import subprocess
from pathlib import Path

from clerk.base.claim import Claim
from clerk.base.lib import ClerkError, Refusal

SEVERITY_RANK = {"high": 0, "medium": 1, "low": 2}

NOISE = {
    "a", "an", "and", "any", "are", "as", "at", "be", "been", "but", "by", "can", "could",
    "did", "do", "does", "for", "from", "had", "has", "have", "in", "is", "it", "its",
    "no", "not", "of", "on", "or", "so", "that", "the", "their", "them", "there", "these",
    "they", "this", "those", "to", "was", "were", "which", "with", "would",
}


def content_words(text):
    """The content words of a claim or a gap, to recognise one that is said again in
    other words. Agents write that prose fresh every round, so exact matching sees two
    unrelated texts."""
    return frozenset(w for w in re.findall(r"[a-z0-9_]+", str(text).lower()) if w not in NOISE)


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


class Finding:
    """A defect that a lens claims: the record that the lens wrote, and the rules over it."""

    def __init__(self, record):
        self.record = record

    @property
    def id(self):
        return str(self.record.get("id") or "")

    @property
    def severity(self):
        return self.record.get("severity")

    @property
    def runtime(self):
        return self.record.get("nature") == "runtime"

    @property
    def serious(self):
        return self.severity in ("high", "medium")

    @property
    def rank(self):
        """Most severe first, and a runtime report ahead of a quality one at equal severity:
        the copy that says the most about what the defect costs."""
        return SEVERITY_RANK.get(self.severity, 3) * 2 + (0 if self.runtime else 1)

    @property
    def reproduced(self):
        """A runtime finding that its lens showed with a run of its own, with the command and
        the output of that run."""
        r = self.record.get("reproduction")
        return self.runtime and isinstance(r, dict) and bool(str(r.get("command") or "").strip()) \
            and bool(str(r.get("output") or "").strip())

    def reproduction_verdict(self):
        """The verdict that the reproduction gives, in place of a refuter's."""
        r = self.record["reproduction"]
        return {"finding_id": self.id, "refuted": False,
                "basis": f"reproduced by the lens that raised it: `{r['command']}`\n{r['output']}"}

    def earns_another(self):
        """High, or medium and runtime: a defect that something executes. A test's strength
        or a convention is fixed and proven by hand, and a round over it buys nothing."""
        return self.severity == "high" or (self.severity == "medium" and self.runtime)

    def restates(self, declined):
        """The declined finding that this one raises again, or None. Lenses reuse the id
        when they raise one again; when they reword it, the content words still overlap."""
        mine = self.id.lower()
        words = content_words(self.record.get("claim") or "")
        for d in declined:
            if mine and mine == str(d.get("id") or "").lower():
                return d
            theirs = content_words(d.get("claim") or "")
            smaller = min(len(words), len(theirs))
            if smaller >= 4 and len(words & theirs) / smaller >= 0.6:
                return d
        return None


class Verdict:
    """What a refuter says about a finding. A refuter that could not run has not refuted
    anything: counting it as a vote would let a missing toolchain delete a real defect."""

    def __init__(self, record):
        self.record = record

    @property
    def finding_id(self):
        return self.record.get("finding_id") or self.record.get("id")

    @property
    def usable(self):
        return not self.record.get("blocked")

    @property
    def refutes(self):
        return self.usable and bool(self.record.get("refuted"))

    @property
    def basis(self):
        return self.record.get("basis")


def earns_another(rows, declined_ids=()):
    """The findings of a round that earn a further round, less the ones the author declined."""
    declined = {str(i).lower() for i in declined_ids}
    return [f for f in rows or [] if Finding(f).earns_another() and Finding(f).id.lower() not in declined]


PHASES = ("scope", "review", "dedupe", "refute", "report")


def _merged(members):
    """One finding standing for several: the most telling copy, carrying every lens that
    raised one of them and the ids it stands for."""
    rep = dict(sorted(members, key=lambda f: Finding(f).rank)[0])
    if not Finding(rep).reproduced:
        shown = next((m for m in members if Finding(m).reproduced), None)
        if shown and rep.get("nature") == "runtime":
            rep["reproduction"] = shown["reproduction"]
    if len(members) > 1:
        lenses = []
        for m in members:
            for k in str(m.get("lens") or "").split("+"):
                k = k.strip()
                if k and k not in lenses:
                    lenses.append(k)
        rep["lens"] = " + ".join(lenses)
        rep["merged_from"] = [m["id"] for m in members]
    return rep


def _merge_clusters(candidates, clusters):
    """(merged, collapsed, reason). The grouping is accepted only when it accounts for
    every finding exactly once. An agent that drops an id would delete a defect here,
    silently and permanently — the one failure this stage must not have. Rejecting a
    grouping costs the redundant refutations it meant to save; losing a finding costs
    the audit its point."""
    by_id = {f["id"]: f for f in candidates}
    proposed = [c.get("ids") or [] for c in (clusters or [])]
    flat = [i for ids in proposed for i in ids]
    complete = (len(flat) == len(candidates)
                and len(set(flat)) == len(candidates)
                and all(i in by_id for i in flat))
    if not complete:
        return candidates, 0, ("the grouping did not account for every finding exactly once, "
                               "so it was dropped and each finding verified on its own")
    merged = []
    for ids in proposed:
        members = [by_id[i] for i in ids]
        merged.append(_merged(members))
    return merged, len(candidates) - len(merged), None


def _premerge(candidates):
    """(merged, collapsed): findings several lenses raised under one id become one
    finding carrying every lens, before any agent is asked to group anything. Lenses
    that re-raise a rechecked finding reuse its id verbatim, and a grouping agent has
    been seen to hand those back as separate clusters, so the identical case is settled
    here and only the judgment calls reach it."""
    by_id, order = {}, []
    for f in candidates:
        key = str(f.get("id") or "").strip().lower()
        if not key or key not in by_id:
            by_id[key or id(f)] = [f]
            order.append(key or id(f))
        else:
            by_id[key].append(f)
    merged = []
    for key in order:
        members = by_id[key]
        merged.append(_merged(members))
    return merged, len(candidates) - len(merged)


CONFIDENCE = ("confirmed", "plausible")
# What a lens may say about a finding beyond the fields every report row has.
LENS_EXTRAS = ("failure_scenario", "suggested_fix", "quality_kind", "mutant_id")


def _finding_row(c, grade):
    """One report row: the finding as its lens raised it and its refuter left it, with the
    report agent's grade on top. No grade leaves the lens's severity in place."""
    f, g = c["finding"], grade or {}
    severity = g.get("severity") if g.get("severity") in SEVERITY_RANK else f.get("severity")
    if c.get("blocked") or c.get("unverified"):
        confidence = "plausible"
    else:
        confidence = g.get("confidence") if g.get("confidence") in CONFIDENCE else "confirmed"
    evidence = str(c.get("basis") or "")
    if c.get("blocked"):
        evidence = f"NOT EXECUTED — the check could not run: {evidence}"
    note = str(g.get("note") or "").strip()
    if note:
        evidence = f"{evidence} — {note}" if evidence else note
    row = {"id": f.get("id"), "severity": severity, "file": f.get("file"), "line": f.get("line"),
           "claim": f.get("claim"), "nature": f.get("nature"), "lens": f.get("lens"),
           "confidence": confidence, "evidence": evidence}
    row.update({k: f[k] for k in LENS_EXTRAS if f.get(k)})
    if grade is None:
        row["ungraded"] = True
    return row


def _lint_rows(scope):
    return [{"id": f"lint-{m.get('rule')}-{Path(str(m.get('file') or '')).name}-{m.get('line') or 0}",
             "severity": "low", "file": m.get("file"), "line": m.get("line"), "claim": m.get("message"),
             "nature": "quality", "lens": "clerk-lint", "confidence": "confirmed",
             "evidence": f"`clerk lint` rule {m.get('rule')}"}
            for m in (scope or {}).get("mechanical") or []]


class Round:
    """One review of the branch while it is live: scope, review, dedupe, refute, report, then
    done. It holds the record that audit.json keeps under `live`, and moves it from phase to
    phase. A phase takes only its own replies."""

    def __init__(self, record):
        self.record = record

    @property
    def number(self):
        return self.record["round"]

    @property
    def name(self):
        return "the final pass" if self.record.get("final") else f"round {self.number}"

    @property
    def phase(self):
        return self.record["phase"]

    def take(self, phase, read_replies):
        """Record the replies of the phase that the round is on, and move to the next phase.
        The replies are read only once the phase is right. Returns what the reply of the
        command adds."""
        if phase != self.phase:
            raise Refusal({"recorded": False, "phase": self.phase,
                           "reason": f"this round is on '{self.phase}', not '{phase}' — "
                                     f"`clerk audit next` says what it wants"}, 3)
        data = read_replies()
        ph = self.phase

        if ph == "scope":
            self.record["scope"] = data if isinstance(data, dict) else (data[0] if data else {})
            self.record["phase"] = "review"
        elif ph == "review":
            rows = data if isinstance(data, list) else [data]
            self.record["reviews"] = rows
            cands, notes = [], []
            for r in rows:
                if not isinstance(r, dict):
                    continue
                if r.get("note"):
                    notes.append(f"{r.get('lens', r.get('id', 'lens'))}: {r['note']}")
                for f in r.get("findings") or []:
                    f.setdefault("lens", r.get("lens") or r.get("id"))
                    cands.append(f)
            declined = [r for r in self.record["args"].get("recheck") or [] if r.get("decision") == "declined"]
            kept, suppressed = [], []
            for f in cands:
                d = Finding(f).restates(declined)
                if d:
                    suppressed.append({"id": f.get("id"), "lens": f.get("lens"), "declined": d.get("id")})
                    notes.append(f"{f.get('lens')}: re-raised the declined finding {d.get('id')} as "
                                 f"{f.get('id')}; dropped as settled")
                else:
                    kept.append(f)
            cands, premerged = _premerge(kept)
            self.record["candidates"], self.record["lens_notes"] = cands, notes
            self.record["suppressed"], self.record["premerged"] = suppressed, premerged
            # One finding needs no grouping pass, and none needs no refutation either.
            self.record["phase"] = "dedupe" if len(cands) > 1 else ("refute" if cands else "report")
        elif ph == "dedupe":
            clusters = data.get("clusters") if isinstance(data, dict) else None
            merged, collapsed, why = _merge_clusters(self.record["candidates"], clusters)
            self.record["candidates"] = merged
            if why:
                self.record["not_run"].append(f"dedupe — {why}")
            self.record["dedupe_collapsed"] = collapsed
            self.record["phase"] = "refute" if self.record["candidates"] else "report"
        elif ph == "refute":
            rows = data if isinstance(data, list) else [data]
            # A batched refuter answers with `verdicts`, one per claim it was given.
            from_agents = [v for r in rows
                           for v in (r["verdicts"] if isinstance(r, dict) and isinstance(r.get("verdicts"), list)
                                     else [r])]
            self.record["verdicts"] = list(self.record.get("clerk_verdicts") or []) + self.reproduced() + from_agents
            self.record["phase"] = "report"
        elif ph == "report":
            self.record["report"] = self.report(data if isinstance(data, dict) else (data[0] if data else {}))
            self.record["phase"] = "done"
        else:
            raise ClerkError(f"unknown phase '{ph}'")
        if ph == "review":
            return {"suppressed": self.record["suppressed"], "premerged": self.record["premerged"]}
        return {}

    def prepare_review(self, not_run, precedents):
        """What the review phase holds back, and the precedents it shows the lenses. Mutants
        that did not run are held back too, with the reason."""
        self.record["not_run"], self.record["precedents"] = not_run, precedents
        scope = self.record["scope"]
        if scope.get("mutants_reason") and not scope.get("mutants_ran"):
            self.record["not_run"].append(f"mutants — {scope['mutants_reason']}")

    def settle(self, verdicts, tried, seconds):
        """The verdicts that clerk gave itself with `mutants`, before any refuter runs."""
        self.record["clerk_verdicts"] = verdicts
        if tried:
            self.record["clerk_settled"] = {"tried": tried, "refuted": sum(1 for v in verdicts if v["refuted"]),
                                             "stood": sum(1 for v in verdicts if not v["refuted"]),
                                             "seconds": seconds}

    def reproduced(self):
        """The verdicts of the findings that their lens reproduced. No refuter runs for them:
        over 113 runs the refuters dropped 5 of 213 runtime claims."""
        return [Finding(f).reproduction_verdict() for f in self.record["candidates"] if Finding(f).reproduced]

    def tally(self):
        """(confirmed, refuted): the majority over the usable verdicts on each finding."""
        by_finding = {}
        for v in map(Verdict, self.record["verdicts"]):
            by_finding.setdefault(v.finding_id, []).append(v)
        confirmed, refuted = [], []
        for f in self.record["candidates"]:
            votes = by_finding.get(f["id"], [])
            usable = [v for v in votes if v.usable]
            blocked = bool(votes) and not usable
            against = [v for v in votes if v.refutes]
            basis = votes[0].basis if votes else "no refuter returned a result"
            if usable and len(against) * 2 > len(usable):
                refuted.append({"finding": f, "basis": against[0].basis or basis})
            else:
                confirmed.append({"finding": f, "basis": basis, "blocked": blocked, "unverified": not votes})
        return confirmed, refuted

    def report(self, graded):
        """The round's report: the report agent's grades and ranking, joined onto what the
        ledger already holds for each survivor.

        The agent writes a grade, not a finding. The claim, file, lens and evidence were in the
        ledger before it ran, and writing them out again kept each round waiting minutes on
        output. The join must never lose a defect or make one up, so a survivor the agent
        leaves out is reported at its lens's grade, and an id it invents is dropped."""
        graded = graded if isinstance(graded, dict) else {}
        confirmed, _ = self.tally()
        by_id = {str(c["finding"].get("id")): c for c in confirmed}
        grades = {}
        for g in graded.get("findings") or []:
            gid = str(g.get("id")) if isinstance(g, dict) else None
            if gid in by_id and gid not in grades:
                grades[gid] = g
        rows = [_finding_row(by_id[i], g) for i, g in grades.items()]
        rows += [_finding_row(c, None) for i, c in by_id.items() if i not in grades]
        rows += _lint_rows(self.record.get("scope"))
        # Stable, so the agent's ranking holds inside each grade.
        rows.sort(key=lambda r: SEVERITY_RANK.get(r.get("severity"), 3))
        return {"findings": rows, "coverage_gaps": list(graded.get("coverage_gaps") or []),
                "summary": graded.get("summary") or ""}

    def mutants(self):
        """What `mutants` did in the round, kept with the round for clerk stats. None for a
        round whose scope never got to mutants."""
        scope = self.record.get("scope") or {}
        if "mutants_ran" not in scope:
            return None
        by_status = {}
        for m in scope.get("mutants") or []:
            by_status[m.get("status")] = by_status.get(m.get("status"), 0) + 1
        return {"ran": scope["mutants_ran"], "reason": scope.get("mutants_reason"),
                "complete": scope.get("mutants_complete"), "seconds": scope.get("mutants_seconds"),
                "rows": by_status,
                "no_tests": sum(e.get("mutants") or 0 for e in scope.get("mutants_no_tests") or []),
                "caller_gaps": len(scope.get("caller_gaps") or []),
                "settled": self.record.get("clerk_settled")}

    def runner(self):
        """The process that drives the round, as a reader sees it, or None."""
        r = self.record.get("runner")
        if not r:
            return None
        agents = (self.record.get("agents") or {}).get(r.get("phase")) or {}
        return {"pid": r.get("pid"), "alive": runner_alive(r.get("pid")), "phase": r.get("phase"),
                "started_at": r.get("started_at"),
                "finished_at": r.get("finished_at"), "died": r.get("died"),
                "landed": sorted(k for k, a in agents.items() if a.get("landed_at")),
                "in_flight": sorted(k for k, a in agents.items() if not a.get("landed_at"))}


def _differs(one, other, key):
    return (key in one) != (key in other) or one.get(key) != other.get(key)


class Audit:
    def __init__(self, run):
        self.run = run
        self.data = run.read("audit.json", {"rounds_planned": None, "rounds": [], "accepts": []})
        self._as_read = copy.deepcopy(self.data)

    def save(self):
        with self.run.locked("audit.json"):
            self._take_other_writes(self.run.read("audit.json", {}))
            self.run.write("audit.json", self.data)
            self._as_read = copy.deepcopy(self.data)

    def _take_other_writes(self, on_disk):
        for key in set(self.data) | set(self._as_read) | set(on_disk):
            if _differs(self.data, self._as_read, key) or not _differs(on_disk, self._as_read, key):
                continue
            if key in on_disk:
                self.data[key] = on_disk[key]
            else:
                self.data.pop(key, None)

    @property
    def rounds(self):
        return self.data.setdefault("rounds", [])

    @property
    def last_round(self):
        return self.rounds[-1] if self.rounds else None

    @property
    def rounds_planned(self):
        return self.data.get("rounds_planned")

    @property
    def last_scope(self):
        """The scope of the last round or final pass, or None."""
        return self.data.get("last_scope")

    @property
    def final(self):
        """The final pass that follows the last round, or None. A round after a final pass
        changes the code that the pass read, so that pass no longer counts."""
        finals = self.data.get("finals") or []
        last = finals[-1] if finals else None
        return last if last and last.get("after_round") == len(self.rounds) else None

    @property
    def live(self):
        """The round in flight, or None."""
        return Round(self.data["live"]) if self.data.get("live") else None

    def runner(self):
        """The process that drives the round in flight, or None."""
        return self.live.runner() if self.live else None

    def take(self, phase, read_replies):
        """The replies of a phase, recorded in the live round. The scope of a round is also
        the starting point of the next round, so the audit keeps it."""
        took = self.live.take(phase, read_replies)
        if phase == "scope":
            self.data["last_scope"] = self.live.record["scope"]
        return took

    @property
    def acceptance(self):
        return Claim.from_record((self.data.get("accepts") or [None])[-1])

    @property
    def decisions(self):
        return self.data.get("plan_decisions") or []

    @property
    def incidents(self):
        return self.data.get("incidents") or []

    def begin(self, args, at, restart=False, rounds=None, declined_ids=(), final=False):
        live = self.live
        if live and not restart:
            raise Refusal({"began": False, "phase": live.phase, "round": live.number,
                           "reason": "a round is already in flight here — continue it with `clerk audit next`, "
                                     "or start it over with --restart"})
        if final:
            return self._begin_final(args, at)
        if rounds is not None:
            self.data["rounds_planned"] = rounds
        last = self.last_round
        if last and last.get("findings_list") is not None:
            if not earns_another(last["findings_list"], declined_ids):
                raise Refusal({
                    "began": False, "round": last.get("n"),
                    "reason": f"round {last.get('n')} upheld nothing that earns another round: no finding was "
                              f"high, or medium and runtime, that you did not decline. Fix what it found, prove "
                              f"the fixes by hand, run the suite, and `clerk audit accept --early \"<why>\"`.",
                    "findings": last["findings_list"]})
        prior = None
        if self.rounds:
            prior = (self.data.get("last_scope") or None)
            # A round the severity rule allowed is a round the plan holds: refusing it again at
            # record time, for a count set before anything was found, would ask for the
            # same decision twice.
            self.data["rounds_planned"] = max(self.rounds_planned or 0, len(self.rounds) + 1)
        self.data["live"] = {"round": len(self.rounds) + 1, "phase": "scope", "args": args,
                             "scope": None, "reviews": [], "candidates": [], "verdicts": [],
                             "not_run": [], "lens_notes": [], "report": None, "prior_scope": prior,
                             "started_at": at}
        return self.live

    def _begin_final(self, args, at):
        """The final pass: the same phases as a round, over the branch after the last round.
        It is not a round, so the plan of rounds and the rule that earns a round do not
        apply to it."""
        if not self.rounds:
            raise Refusal({"began": False,
                           "reason": "the final pass reads the branch after the last round, and no round is "
                                     "recorded — run a round first"})
        self.data["live"] = {"round": "final", "final": True, "phase": "scope", "args": args,
                             "scope": None, "reviews": [], "candidates": [], "verdicts": [],
                             "not_run": [], "lens_notes": [], "report": None,
                             "prior_scope": self.last_scope or None, "started_at": at}
        return self.live

    def close_round(self, read_summary, report, code_tree, sha, at, suite_fresh, suite_why, clean, replan=None):
        if not suite_fresh:
            raise Refusal({"recorded": False,
                           "reason": f"the suite must be green at this code tree before an audit round counts: {suite_why}"})
        if not clean:
            raise Refusal({"recorded": False,
                           "reason": "the tree is dirty — a refuter left residue or work is in flight; restore the branch tip first"})
        if (self.data.get("live") or {}).get("final"):
            return self._close_final(read_summary(), report, code_tree, sha, at)
        if replan is not None:
            self.data["rounds_planned"] = replan
        planned = self.rounds_planned
        if planned is not None and len(self.rounds) >= planned:
            raise Refusal({"recorded": False,
                           "reason": f"{planned} round(s) were planned and {len(self.rounds)} recorded — say why another is needed with --replan <n>"})
        entry = self._entry(len(self.rounds) + 1, read_summary(), report, code_tree, sha, at)
        self.rounds.append(entry)
        # Recording is the statement that this round is over, so the live round retires with
        # it. Left in place it still reads as a round in flight, and `clerk audit run` skips
        # `begin` for exactly that reason — then finds the phase already `done`, breaks out
        # of the loop before spawning anything, and re-emits the round just recorded. That
        # answer costs $0.00 and carries no phases, but is otherwise shaped like a fresh round
        # that happened to find the same things, so the next round silently never runs.
        self.data["live"] = None
        return entry

    def _close_final(self, summary, report, code_tree, sha, at):
        entry = {**self._entry("final", summary, report, code_tree, sha, at),
                 "final": True, "after_round": len(self.rounds)}
        self.data.setdefault("finals", []).append(entry)
        self.data["live"] = None
        return entry

    def _entry(self, n, summary, report, code_tree, sha, at):
        """The record of the live round, or of the live final pass, as it ends."""
        live = self.data.get("live") or {}
        landed = {ph: {jid: rec for jid, rec in by_id.items() if rec.get("landed_at")}
                  for ph, by_id in (live.get("agents") or {}).items()}
        ended = max((rec.get("at") for by_id in landed.values() for rec in by_id.values() if rec.get("at")),
                    default=None)
        return {"n": n, "at": at, "sha": sha, "code_tree": code_tree,
                "started_at": live.get("started_at"), "ended_at": ended or (at if live else None),
                "suppressed": live.get("suppressed") or [],
                "report": report, **summary,
                "incidents": [i for i in self.incidents if i.get("round") == n],
                "mutants": Round(live).mutants(),
                "agents": [{"phase": ph, "id": jid, "ok": rec.get("ok"), "seconds": rec.get("seconds"),
                            "cost_usd": rec.get("cost_usd"), "attempts": rec.get("attempts"),
                            "session_id": rec.get("session_id"), "at": rec.get("at")}
                           for ph, by_id in landed.items() for jid, rec in by_id.items()]}

    def accept(self, code_tree, sha, at, early=None, survivors_after=lambda last: None, needs_final=False):
        rounds = self.rounds
        if not rounds:
            raise Refusal({"accepted": False, "reason": "no audit round is recorded — record one first"})
        at_head = [r for r in rounds if r.get("code_tree") == code_tree]
        earned = earns_another(rounds[-1].get("findings_list"))
        if not at_head and earned and not early:
            ids = ", ".join(str(f.get("id")) for f in earned)
            raise Refusal({"accepted": False,
                           "reason": f"round {rounds[-1].get('n')} found {ids}, which earn another round, "
                                     "and no round describes this code tree — run it, or pass --early "
                                     "\"<why the fixes need no re-audit>\""})
        planned = self.rounds_planned
        if planned is not None and len(rounds) < planned and not early:
            raise Refusal({"accepted": False,
                           "reason": f"{planned} rounds planned, {len(rounds)} recorded — run the rest, or pass --early \"<why>\""})
        if needs_final and not early and not self.final:
            raise Refusal({"accepted": False,
                           "reason": "the guidelines and design lenses run once, in a final pass after the last "
                                     "round, and no final pass follows round "
                                     f"{len(rounds)} — `clerk audit run --final`, then `clerk audit round "
                                     "--report <its report>`, fold what you fix, and accept again; or pass "
                                     "--early \"<why>\""})
        held = survivors_after(rounds[-1])
        if held:
            raise Refusal({"accepted": False, **held})
        claim = Claim(code_tree, at, {"sha": sha, "rounds": len(rounds), "reason": early})
        self.data.setdefault("accepts", []).append(claim.record())
        return claim

    def decide(self, finding_id, plan, chosen, code_tree, at):
        passes = sorted(self.rounds + (self.data.get("finals") or []), key=lambda r: r.get("at") or "")
        found = next(((r.get("n"), f) for r in reversed(passes)
                      for f in r.get("findings_list") or [] if str(f.get("id")) == finding_id), None)
        if not found:
            raise Refusal({"decided": False,
                           "reason": f"no recorded round or final pass has a finding '{finding_id}': record it first"})
        n, finding = found
        entry = {"finding": finding_id, "round": n, "file": finding.get("file"), "plan": plan, "chosen": chosen,
                 "at": at, "code_tree": code_tree}
        self.data["plan_decisions"] = [d for d in self.decisions if d.get("finding") != finding_id] + [entry]
        return entry

    def add_incident(self, entry):
        self.data.setdefault("incidents", []).append(entry)

    def note_runner_dead(self, view, at):
        """The incident for a runner that is gone without having said so, written once."""
        if not view or view["alive"] or view["finished_at"] or view["died"]:
            return None
        live = self.data["live"]
        live["runner"]["died"] = at
        entry = {"at": at, "kind": "runner-died", "round": live["round"], "phase": view["phase"],
                 "pid": view["pid"], "kept": view["landed"], "lost": view["in_flight"]}
        self.add_incident(entry)
        return entry
