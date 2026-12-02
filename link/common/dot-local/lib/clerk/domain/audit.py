import copy
import re

from clerk.base.claim import Claim
from clerk.base.lib import Refusal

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


def tally(live):
    """Majority over the usable verdicts on each finding."""
    by_finding = {}
    for v in map(Verdict, live["verdicts"]):
        by_finding.setdefault(v.finding_id, []).append(v)
    confirmed, refuted = [], []
    for f in live["candidates"]:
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


def mutants_record(live):
    """What `mutants` did in the round, kept with the round for clerk stats. None for a
    round whose scope never got to mutants."""
    scope = live.get("scope") or {}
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
            "settled": live.get("clerk_settled")}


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
    def live(self):
        return self.data.get("live")

    @property
    def acceptance(self):
        return Claim.from_record((self.data.get("accepts") or [None])[-1])

    @property
    def decisions(self):
        return self.data.get("plan_decisions") or []

    @property
    def incidents(self):
        return self.data.get("incidents") or []

    def begin(self, args, at, restart=False, rounds=None, declined_ids=()):
        live = self.live
        if live and not restart:
            raise Refusal({"began": False, "phase": live["phase"], "round": live["round"],
                           "reason": "a round is already in flight here — continue it with `clerk audit next`, "
                                     "or start it over with --restart"})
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
        return self.data["live"]

    def close_round(self, read_summary, report, code_tree, sha, at, suite_fresh, suite_why, clean, replan=None):
        if not suite_fresh:
            raise Refusal({"recorded": False,
                           "reason": f"the suite must be green at this code tree before an audit round counts: {suite_why}"})
        if not clean:
            raise Refusal({"recorded": False,
                           "reason": "the tree is dirty — a refuter left residue or work is in flight; restore the branch tip first"})
        if replan is not None:
            self.data["rounds_planned"] = replan
        planned = self.rounds_planned
        if planned is not None and len(self.rounds) >= planned:
            raise Refusal({"recorded": False,
                           "reason": f"{planned} round(s) were planned and {len(self.rounds)} recorded — say why another is needed with --replan <n>"})
        summary = read_summary()
        live = self.live or {}
        landed = {ph: {jid: rec for jid, rec in by_id.items() if rec.get("landed_at")}
                  for ph, by_id in (live.get("agents") or {}).items()}
        ended = max((rec.get("at") for by_id in landed.values() for rec in by_id.values() if rec.get("at")),
                    default=None)
        n = len(self.rounds) + 1
        entry = {"n": n, "at": at, "sha": sha, "code_tree": code_tree,
                 "started_at": live.get("started_at"), "ended_at": ended or (at if live else None),
                 "suppressed": live.get("suppressed") or [],
                 "report": report, **summary,
                 "incidents": [i for i in self.incidents if i.get("round") == n],
                 "mutants": mutants_record(live),
                 "agents": [{"phase": ph, "id": jid, "ok": rec.get("ok"), "seconds": rec.get("seconds"),
                             "cost_usd": rec.get("cost_usd"), "attempts": rec.get("attempts"),
                             "session_id": rec.get("session_id"), "at": rec.get("at")}
                            for ph, by_id in landed.items() for jid, rec in by_id.items()]}
        self.rounds.append(entry)
        # Recording is the statement that this round is over, so the live round retires with
        # it. Left in place it still reads as a round in flight, and `clerk audit run` skips
        # `begin` for exactly that reason — then finds the phase already `done`, breaks out
        # of the loop before spawning anything, and re-emits the round just recorded. That
        # answer costs $0.00 and carries no phases, but is otherwise shaped like a fresh round
        # that happened to find the same things, so the next round silently never runs.
        self.data["live"] = None
        return entry

    def accept(self, code_tree, sha, at, early=None, survivors_after=lambda last: None):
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
        held = survivors_after(rounds[-1])
        if held:
            raise Refusal({"accepted": False, **held})
        claim = Claim(code_tree, at, {"sha": sha, "rounds": len(rounds), "reason": early})
        self.data.setdefault("accepts", []).append(claim.record())
        return claim

    def decide(self, finding_id, plan, chosen, code_tree, at):
        found = next(((r.get("n"), f) for r in reversed(self.rounds)
                      for f in r.get("findings_list") or [] if str(f.get("id")) == finding_id), None)
        if not found:
            raise Refusal({"decided": False,
                           "reason": f"no recorded round has a finding '{finding_id}': record the round first"})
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
        live = self.live
        live["runner"]["died"] = at
        entry = {"at": at, "kind": "runner-died", "round": live["round"], "phase": view["phase"],
                 "pid": view["pid"], "kept": view["landed"], "lost": view["in_flight"]}
        self.add_incident(entry)
        return entry
