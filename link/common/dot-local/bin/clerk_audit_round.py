"""One audit round: its phases, what each phase asks for and what it records, and the
summaries of a round and of an accepted audit.

The audit is a phase machine on the same shape as the step table: scope, propose, review,
dedupe, refute, report. `next_phase` hands out one phase's batch of agents with every
prompt resolved, and `record_phase` takes their replies and advances. `begin_round`
opens a round, `close_round` records the report that ends it, and `accept` closes the
audit.
"""

import json
import re
import sys
import tempfile
import time
from pathlib import Path

import clerk_audit_panel as panel
from clerk_audit import Audit, earns_another, tally
from clerk_ledger import Run, age_seconds, now, receipt_state
from clerk_lib import ClerkError, Refusal, git, git_ok
from clerk_stats import finding_rows, span, unwrap_report
from clerk_steps import breakdown_files
from clerk_survivors import Survivors


def report_summary(path):
    text = sys.stdin.read() if path == "-" else Path(path).read_text()
    try:
        raw = json.loads(text)
    except json.JSONDecodeError:
        raise ClerkError(f"{path} is not valid JSON")
    rep = unwrap_report(raw)
    if rep is None:
        keys = ", ".join(sorted(raw)) if isinstance(raw, dict) else type(raw).__name__
        raise ClerkError(f"{path} is not an audit report: no `findings` list at its top level or under `report` "
                         f"(it has: {keys}). Pass the report the round returned, or the whole reply that carries it.")

    def count(k):
        v = rep.get(k)
        return len(v) if isinstance(v, list) else None

    def texts(k):
        v = rep.get(k)
        return [str(x) for x in v] if isinstance(v, list) else []

    rows = finding_rows(rep)
    return {"findings": count("findings"), "refuted": count("refuted"), "coverage_gaps": count("coverage_gaps"),
            "lenses": rep.get("lenses"), "lenses_not_run": rep.get("lenses_not_run"),
            # Kept, not just counted. A gap that comes back is the audit saying it will
            # never cover that ground however many rounds run, and a count cannot say it.
            "gaps_text": texts("coverage_gaps"), "findings_list": rows}


def _between(a, b):
    x, y = age_seconds(a), age_seconds(b)
    return None if float("inf") in (x, y) else x - y


def round_summary(entry, repeated=()):
    """One block a reader can be shown as it is, for a round just recorded: what it
    cost, what it found, what it could not cover."""
    agents = entry.get("agents") or []
    cost = sum(a.get("cost_usd") or 0 for a in agents) if agents else None
    wall = _between(entry.get("started_at"), entry.get("ended_at"))
    head = [f"round {entry.get('n')}", span(wall),
            f"${cost:.2f}" if cost is not None else "$-",
            f"{len(agents)} agents" if agents else "no agent record",
            f"{len(entry.get('incidents') or [])} incident(s)"]
    rows = sorted(entry.get("findings_list") or [],
                  key=lambda f: (panel.SEVERITY_RANK.get(f.get("severity"), 9), f.get("id") or ""))
    by_sev = {}
    for f in rows:
        by_sev[f.get("severity") or "?"] = by_sev.get(f.get("severity") or "?", 0) + 1
    sev = ", ".join(f"{n} {k}" for k, n in sorted(by_sev.items(), key=lambda kv: panel.SEVERITY_RANK.get(kv[0], 9)))
    lines = [" · ".join(head),
             f"findings {entry.get('findings') if entry.get('findings') is not None else 0}"
             + (f" ({sev})" if sev else "")
             + (f" · refuted {entry['refuted']}" if entry.get("refuted") is not None else "")
             + f" · gaps {entry.get('coverage_gaps') or 0}"
             + (f" ({len(repeated)} repeated)" if repeated else "")]
    for f in rows:
        where = f"{f.get('file') or '?'}" + (f":{f['line']}" if f.get("line") else "")
        lines.append(f"  {(f.get('severity') or '?'):<7} {(f.get('nature') or '-'):<11} {where}  {f.get('id') or ''}")
    if entry.get("suppressed"):
        lines.append(f"  ({len(entry['suppressed'])} re-raised as declined and dropped)")
    earning = earns_another(entry.get("findings_list"))
    lines.append("another round: " + (f"earned by {', '.join(f.get('id') or '?' for f in earning)} "
                                      f"unless declined" if earning
                                      else "not earned — fix, prove by hand, suite, accept"))
    return "\n".join(lines)


def audit_summary(audit, accepted_at=None):
    rounds = audit.rounds
    cost = sum(a.get("cost_usd") or 0 for r in rounds for a in (r.get("agents") or []))
    priced = any(r.get("agents") for r in rounds)
    first = next((r.get("started_at") for r in rounds if r.get("started_at")), None)
    wall = _between(first, accepted_at)
    incidents = sum(len(r.get("incidents") or []) for r in rounds)
    counts = " / ".join(str(r.get("findings") if r.get("findings") is not None else "?") for r in rounds)
    line = " · ".join(["audit accepted", f"{len(rounds)} round(s)", span(wall),
                       f"${cost:.2f}" if priced else "$-", f"findings {counts or 'none'}",
                       f"{incidents} incident(s)"])
    decisions = audit.decisions
    if decisions:
        line += f"\ndecided against the plan: {len(decisions)}"
        for d in decisions:
            line += f"\n  {d.get('finding')} (round {d.get('round')}) — plan: {d.get('plan')} · now: {d.get('chosen')}"
    return line


GAP_NOISE = {
    "a", "an", "and", "any", "are", "as", "at", "be", "been", "but", "by", "can", "could",
    "did", "do", "does", "for", "from", "had", "has", "have", "in", "is", "it", "its",
    "no", "not", "of", "on", "or", "so", "that", "the", "their", "them", "there", "these",
    "they", "this", "those", "to", "was", "were", "which", "with", "would",
}


def gap_key(text):
    """A gap's content words, for recognising one an earlier round already reported.

    Gaps are prose an agent writes fresh every round, so the same uncovered ground comes
    back reworded and exact matching sees two unrelated gaps."""
    return frozenset(w for w in re.findall(r"[a-z0-9_]+", str(text).lower()) if w not in GAP_NOISE)


def repeated_gaps(current, earlier):
    """Gaps in `current` that one of `earlier` already covers.

    Measured by containment rather than similarity: one round names the same uncovered
    ground in half the words of another, and set similarity reads a shorter retelling as
    a different gap — which is the case this exists to catch."""
    out = []
    for gap in current:
        key = gap_key(gap)
        if len(key) < 4:
            continue
        for prior in earlier:
            smaller = min(len(key), len(prior))
            if smaller and len(key & prior) / smaller >= 0.6:
                out.append(gap)
                break
    return out


def adhoc_ledger(ctx):
    """Somewhere to keep a round for a branch with no implement run behind it.

    This skill is for work already built — a colleague's branch, or something done by
    hand — as often as for a run clerk drove, and those have no ledger. The round lives
    beside the runs rather than among them, so `clerk step` never mistakes one for a run
    in flight.
    """
    name = (ctx.branch or "HEAD").replace("/", "-")
    return Run(Path(ctx.common) / "clerk" / "audits" / name)


def open_audit(ctx):
    """The audit of the run, or of an ad hoc ledger when no run is open here."""
    if ctx.run is None:
        ctx.run = adhoc_ledger(ctx)
        ctx.adhoc = True
    return Audit(ctx.run)


def begin_round(ctx, audit, target=None, base=None, brief=None, request=None, depth=None, fixed_files=None,
                lenses=None, recheck=(), another=None, test_commands=None, precedents=(), restart=False,
                rounds=None):
    """Open a round with what its agents are told, and return its first phase."""
    tasks_file, record, _ = breakdown_files(ctx)
    args = {
        "target": target or "branch",
        "base_ref": base,
        "brief": brief or "",
        "request": request or "",
        "depth": depth or "standard",
        "fixed_files": fixed_files or [],
        "lenses": lenses or [],
        "recheck": recheck,
        "another": another or None,
        "test_commands": test_commands if test_commands is not None else
                         (ctx.prepare.get("test_commands") or {}),
        "breakdown": str(tasks_file) if tasks_file else None,
        "precedents": panel.group_precedents(list(precedents) + record_precedents(record)),
        "project_guidelines": ctx.prepare.get("project_guidelines") or [],
    }
    live = audit.begin(args, now(), restart=restart, rounds=rounds, another=another,
                       declined_ids=[r["id"] for r in recheck if r.get("decision") == "declined"])
    audit.save()
    return {"began": True, "round": live["round"], "phase": "scope", "next": next_phase(ctx, audit)}


def close_round(ctx, audit, report, replan=None):
    """Record the round that `report` ends."""
    fresh, _, why = receipt_state(ctx)
    earlier = [gap_key(g) for r in audit.rounds for g in r.get("gaps_text", [])]
    entry = audit.close_round(lambda: report_summary(report),
                              None if report == "-" else str(Path(report).resolve()),
                              ctx.head_ct, ctx.head, now(), fresh, why, bool(ctx.prepare.get("clean")),
                              replan=replan)
    audit.save()
    again = repeated_gaps(entry["gaps_text"], earlier)
    earning = earns_another(entry.get("findings_list"))
    out = {"recorded": True, "round": entry, "rounds_planned": audit.rounds_planned,
           "another_round": {"earned": bool(earning), "by": [f.get("id") for f in earning]},
           "summary": round_summary(entry, again)}
    # Surfaced on the round that repeats it, not left for a reader to notice across three
    # JSON blobs. This is the one signal that says a further round will not reach it.
    if again:
        out["gaps_repeated"] = again
    return out


def accept(ctx, audit, early=None):
    claim = audit.accept(ctx.head_ct, ctx.head, now(), early=early,
                         survivors_after=lambda last: mutants_after_last_round(ctx, last))
    audit.save()
    summary = audit_summary(audit, claim.at)
    if early:
        summary += f"\nreason: {early}"
    return {"accepted": True, "rounds": len(audit.rounds), "early": early, "summary": summary}


def decide(ctx, audit, finding, plan, chosen):
    entry = audit.decide(finding, plan, chosen, ctx.head_ct, now())
    audit.save()
    return {"decided": True, "decision": entry, "plan_decisions": len(audit.decisions)}


def mutants_after_last_round(ctx, last):
    """No audit round reads a fix made after the last one, so the last `clerk mutants` must."""
    import clerk_mutants
    sha = last.get("sha")
    if not sha or not git_ok("cat-file", "-e", f"{sha}^{{commit}}", cwd=ctx.cwd):
        return None
    sources = clerk_mutants.sources_changed_since(ctx.cwd, sha)
    if not sources:
        return None
    findings, kind, _ = Survivors(ctx.run.dir).open_in(ctx.cwd, sources)
    if not kind:
        return None
    start = (ctx.run.meta.get("start_commit") or "")[:10] or "<the base of the run>"
    reason = {
        "tests_fail": "the tests of the last clerk mutants fail with the real code: make them pass, "
                      f"run clerk mutants --base {start} --since-last-run again, then accept again",
        "stale": f"a fix after round {last.get('n')} changed these files, and no clerk mutants run read them "
                 f"since: run clerk mutants --base {start} --since-last-run, close each row, then accept again",
        "rows": "a row of the last clerk mutants is open in a file that a fix after the last round changed: "
                "when a caller sees what the mutant changes, kill it with a test through the public API and "
                "clerk mutants --id <key>; when no caller sees it, for example when the caller gets an error "
                "either way or the same result after one more call, remove the code, or record why no test is "
                "worth it with clerk mutants accept <key> \"<reason>\"; do not accept a row of a guard, but kill "
                "it with a test: a guard is a lock, an auth or sign-in check, or a check of a token, a permission "
                "or an address that guards access; then accept again",
    }[kind]
    return {"reason": reason, "mutants_findings": findings}


# ---------------------------------------------------------------------------------
# The audit as a phase machine. `next` hands the caller one phase's batch of agents to
# spawn; `record` takes their results and advances. Every decision between the two —
# which lenses, what remit, what a later round's fixes still reach, how many refuters a
# claim earns and whether one needs a tree — is made here, so the two harnesses differ
# only in how they spawn an agent. Before this, that judgment was JavaScript on one side
# and prose on the other and nothing checked they agreed.
# ---------------------------------------------------------------------------------

def declined_match(finding, declined):
    """The declined finding this one restates, or None. Lenses reuse the id verbatim
    when they re-raise; when they reword, the claim's content words still overlap."""
    fid = str(finding.get("id") or "").lower()
    key = gap_key(finding.get("claim") or "")
    for d in declined:
        if fid and fid == str(d.get("id") or "").lower():
            return d
        dk = gap_key(d.get("claim") or "")
        smaller = min(len(key), len(dk))
        if smaller >= 4 and len(key & dk) / smaller >= 0.6:
            return d
    return None


def record_precedents(record):
    if not record:
        return []
    try:
        tasks = json.loads(Path(record).read_text()).get("tasks") or []
    except (OSError, json.JSONDecodeError, AttributeError):
        return []
    return [(text, t.get("n")) for t in tasks if isinstance(t, dict)
            and isinstance(t.get("patterns_to_follow"), list) for text in t["patterns_to_follow"]]


def precedents_at_base(precedents, scope, cwd):
    def lines_at_base(path):
        # bytes, not text: a precedent that is not UTF-8 fails to decode and stops the round.
        r = git("cat-file", "-p", f"{scope.get('base')}:{path}", cwd=cwd, text=False)
        return r.stdout.count(b"\n") if r.returncode == 0 else None
    return panel.select_precedents(precedents, lines_at_base)


READ_TOOLS = ["Bash(clerk:*)", "Bash(rg:*)", "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)",
              "Bash(git status:*)", "Bash(git grep:*)", "Bash(git rev-parse:*)", "Bash(git merge-base:*)",
              "Bash(git ls-files:*)", "Bash(git blame:*)"]
TWO_WORD_RUNNERS = ("go", "make", "npm", "pnpm", "yarn", "mix", "cargo", "task", "bundle", "uv")
# The commands that run one test or build the code, for a language whose suite a repo
# runs through a wrapper such as `make test`: a refuter proves a claim with one test file.
LANGUAGE_TOOLS = {"Elixir": ["Bash(mix test:*)", "Bash(mix compile:*)"]}


def job_tools(test_commands, isolation="none", languages=()):
    """What a headless agent may run without asking. A `-p` session has nobody to answer
    a permission prompt, so anything not on this list is silently refused — which is how
    every `clerk lint` and `clerk guidelines` in a round came back "refused by the
    permission check" while the lens went on reading guideline files by hand. The repo's
    test commands are allowed by their leading words; an agent given a worktree of its
    own may also edit it."""
    tools = list(READ_TOOLS)
    for cmd in (test_commands or {}).values():
        words = str(cmd or "").split()
        if not words or words[0].startswith("("):
            continue
        head = " ".join(words[:2]) if words[0] in TWO_WORD_RUNNERS and len(words) > 1 else words[0]
        for pat in ([f"Bash({head}:*)"] + (["Bash(go vet:*)", "Bash(go build:*)"] if words[0] == "go" else [])):
            if pat not in tools:
                tools.append(pat)
    for lang in languages:
        for pat in LANGUAGE_TOOLS.get(panel.canonical_lang(lang), []):
            if pat not in tools:
                tools.append(pat)
    if isolation == "worktree":
        tools += ["Edit", "Write", "MultiEdit"]
    return tools


def _spawn(job_id, prompt, schema, agent=None, isolation="none", tools=None, finding_ids=None,
           precedents=None):
    job = {"id": job_id, "prompt": prompt, "schema_name": schema,
           "agent": agent, "isolation": isolation, "allowed_tools": tools or []}
    if finding_ids:
        job["finding_ids"] = finding_ids
    if precedents:
        job["precedents"] = precedents
    return job


def add_design_signal(scope, cwd):
    """Whether the diff has a design for the design lens to judge, decided from the code
    once per round rather than by the scope agent: the reader settles it without judgment."""
    signals = scope.setdefault("signals", {})
    if "design" in signals:
        return
    import clerk_design
    langs = [panel.canonical_lang(l) for l in scope.get("languages") or []]
    if not {"Go", "Elixir"} & set(langs):
        signals["design"], signals["design_reason"] = False, "clerk reads the design of Go and Elixir code only"
        return
    signals["design"], signals["design_reason"] = clerk_design.audit_signal(cwd, scope.get("base"), scope.get("head"))


def add_mutants(scope, cwd, ldir, proposals=None, prior=None, last_round=None):
    """One run of `mutants` for each round. It takes minutes, so clerk runs it and no agent waits."""
    if "mutants_ran" in scope:
        return
    if not panel.mutated_files(scope) or scope.get("has_code") is False:
        scope["mutants_ran"], scope["mutants_reason"] = False, "the diff changes no Go, Python or Elixir code outside the tests"
        return
    import clerk_mutants
    base = scope.get("base") or "HEAD"
    earlier = earlier_mutants(prior, base, last_round, cwd)
    read = prior.get("mutants_read") if earlier else None
    only = clerk_mutants.sources_changed_since(cwd, last_round["sha"]) if earlier else None
    plan = clerk_mutants.lines_to_test(cwd, base, only, read, earlier["mutants"], earlier["no_tests"]) \
        if read and only else {}
    started = time.monotonic()
    if only == []:
        result = earlier
        scope["mutants_read"] = read
    else:
        now_read = clerk_mutants.store_contents(cwd, clerk_mutants.changed_sources(cwd, base))
        _, result = clerk_mutants.run(cwd, base, proposals=proposals, only=only, plan=plan)
        if result["ran"]:
            scope["mutants_read"] = now_read
        if result.get("only") is not None:
            result = clerk_mutants.merge(earlier, result, result["only"], {f: p["hunks"] for f, p in plan.items()})
    scope["mutants_seconds"] = round(time.monotonic() - started)
    scope["mutants_complete"] = result["complete"]
    reasons = [result["reason"]] if result["reason"] else []
    n = last_round.get("n") if last_round else None
    if result is earlier:
        reasons.append(f"no source file changed after round {n}, so the rows are those of round {n}")
    elif result.get("lines"):
        whole = [f for f in only if f not in result["lines"]]
        reasons.append(f"mutants ran only on the {sum(len(ls) for ls in result['lines'].values())} lines that "
                       f"changed after round {n}, or that hold a row of round {n}, in "
                       f"{len(result['lines'])} source files"
                       + (f", and on each changed line of {len(whole)} other source files" if whole else "")
                       + f"; the kills of the other lines and the rows of the other files are those of round {n}")
    elif result.get("only") is not None:
        reasons.append(f"mutants ran only on the {len(only)} source files that changed after round "
                       f"{n}, and the rows of the other files are those of round {n}")
    if result["ran"] and not result["complete"]:
        reasons.append("mutants stopped at its time limit, so the rows hold only the mutants that got a verdict")
    if result["ran"] and base == "HEAD":
        reasons.append("the target is the staged changes, and mutants reads the whole work tree")
    scope["mutants_ran"] = result["ran"]
    scope["mutants_reason"] = "; ".join(reasons) or None
    Survivors(ldir).mark_accepted(result)
    scope["mutants"] = result["mutants"]
    scope["mutants_kills"] = result["kills"]
    scope["mutants_no_tests"] = result["no_tests"]
    scope["caller_gaps"] = result["caller_gaps"]
    if proposals and result is earlier:
        scope["proposals"] = prior.get("proposals")
    elif proposals:
        scope["proposals"] = _proposal_summary(result)


def earlier_mutants(prior, base, last_round, cwd):
    """None when the round before cannot stand in for the files that did not change after it. A round from an
    older clerk has no count of each file that no test runs, so it cannot."""
    sha = (last_round or {}).get("sha")
    if not prior or not prior.get("mutants_ran") or prior.get("base") != base or not sha \
            or any("by_file" not in g for g in prior.get("mutants_no_tests") or []) \
            or not git_ok("cat-file", "-e", f"{sha}^{{commit}}", cwd=cwd):
        return None
    return {"ran": True, "reason": None, "complete": bool(prior.get("mutants_complete")),
            "mutants": prior.get("mutants") or [], "kills": prior.get("mutants_kills") or [],
            "no_tests": prior.get("mutants_no_tests") or [], "caller_gaps": prior.get("caller_gaps") or []}


def _proposal_summary(result):
    proposals = result.get("proposals") or {}
    return {"accepted": proposals.get("accepted") or 0,
            "survived": sum(1 for m in result["mutants"]
                            if m["type"] == "PROPOSED" and m["status"] in ("LIVED", "NOT COVERED")),
            "rejected": [{"bug": r.get("bug"), "reason": r.get("reason")} for r in proposals.get("rejected") or []]}


def wants_proposals(ctx, lv):
    scope = lv["scope"] or {}
    return (bool(ctx.flags.get("proposals")) and lv["round"] == 1 and bool(panel.mutated_files(scope))
            and scope.get("has_code") is not False)


def stored_proposals(audit):
    path = audit.data.get("proposals_file")
    return path if path and Path(path).is_file() else None


def add_proposals(ctx, audit, lv, data):
    scope = lv["scope"]
    given = (data or {}).get("proposals") if isinstance(data, dict) else None
    usable = [q for q in given or [] if isinstance(q, dict)
              and all(isinstance(q.get(k), str) for k in ("file", "old", "new", "bug")) and q["old"]]
    if not usable:
        scope["proposals"] = {"accepted": 0, "survived": 0, "rejected": []}
        return
    path = ctx.run.dir / "audit-proposals.jsonl"
    ctx.run.dir.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps({k: q[k] for k in ("file", "old", "new", "bug")}) + "\n" for q in usable),
                    encoding="utf-8")
    audit.data["proposals_file"] = str(path)
    import clerk_mutants
    started = time.monotonic()
    _, result = clerk_mutants.run(ctx.cwd, scope.get("base") or "HEAD", proposals=path,
                                  operators="none", caller_gaps=False)
    scope["proposals_seconds"] = round(time.monotonic() - started)
    if not result["ran"]:
        scope["proposals_reason"] = result["reason"]
        return
    scope["mutants"] = (scope.get("mutants") or []) + result["mutants"]
    scope["mutants_kills"] = (scope.get("mutants_kills") or []) + result["kills"]
    scope["proposals"] = _proposal_summary(result)


def _usable_mutation(m):
    return isinstance(m, dict) and all(isinstance(m.get(k), str) for k in ("file", "old", "new")) and bool(m["old"])


def settle_mutations(lv, cwd):
    """Verdicts that clerk gives itself, with `mutants`, for the findings that name a
    mutation. A finding that `mutants` cannot settle goes to an agent refuter."""
    if "clerk_verdicts" in lv:
        return
    import clerk_mutants
    started = time.monotonic()
    verdicts = []
    for f in lv["candidates"]:
        if not f.get("mutant_id"):
            continue
        code, output = clerk_mutants.rerun(cwd, f["mutant_id"], capture=True,
                                           base=(lv.get("scope") or {}).get("base"))
        if code in (clerk_mutants.RERUN_KILLED, clerk_mutants.RERUN_SURVIVED):
            first = next((line.strip() for line in output.splitlines() if line.strip()), "")
            verdicts.append({"finding_id": f["id"], "refuted": code == clerk_mutants.RERUN_KILLED,
                             "basis": f"`clerk mutants --id {f['mutant_id']}`: {first}"})
    settled = {v["finding_id"] for v in verdicts}
    edits = [f for f in lv["candidates"]
             if f["id"] not in settled and not f.get("mutant_id") and _usable_mutation(f.get("mutation"))]
    if edits:
        with tempfile.TemporaryDirectory(prefix="clerk-audit-") as tmp:
            proposals = Path(tmp) / "proposals.jsonl"
            proposals.write_text("".join(
                json.dumps({"file": f["mutation"]["file"], "old": f["mutation"]["old"], "new": f["mutation"]["new"],
                            "bug": f.get("claim") or f["id"], "ref": f["id"]}) + "\n" for f in edits), encoding="utf-8")
            _, result = clerk_mutants.run(cwd, (lv.get("scope") or {}).get("base") or "HEAD", proposals=proposals,
                                          anywhere=True, operators="none", caller_gaps=False)
        for f in edits:
            r = result["by_ref"].get(f["id"])
            if not r or r["status"] not in ("LIVED", "NOT COVERED", "KILLED"):
                continue
            where = f"{r.get('file')}:{r.get('line')}"
            if r["status"] == "KILLED":
                basis = f"mutants: KILLED at {where}: {r.get('detail') or 'a test fails with this edit'}"
            elif r["status"] == "LIVED":
                basis = f"mutants: LIVED at {where}: the tests pass with this edit"
            else:
                basis = f"mutants: NOT COVERED at {where}: no test runs this line"
            verdicts.append({"finding_id": f["id"], "refuted": r["status"] == "KILLED", "basis": basis})
    lv["clerk_verdicts"] = verdicts
    tried = sum(1 for f in lv["candidates"] if f.get("mutant_id") or _usable_mutation(f.get("mutation")))
    if tried:
        lv["clerk_settled"] = {"tried": tried, "refuted": sum(1 for v in verdicts if v["refuted"]),
                               "stood": sum(1 for v in verdicts if not v["refuted"]),
                               "seconds": round(time.monotonic() - started)}


def next_phase(ctx, audit):
    """The batch of agents that the phase of the live round wants, with every prompt resolved."""
    lv = audit.live
    if not lv:
        raise Refusal({"phase": None, "reason": "no round is in flight — `clerk audit begin` first"}, 3)
    a = lv["args"]
    prompts = panel.load_prompts()
    if not prompts:
        raise ClerkError(f"no audit prompt fragments under {panel.prompts_dir()} — set CLERK_AUDIT_PROMPTS "
                         f"or CLERK_METHOD_DIR to the method directory")
    phase = lv["phase"]

    tools = job_tools(a.get("test_commands"), languages=(lv.get("scope") or {}).get("languages") or ())
    if phase == "scope":
        return {"phase": "scope", "round": lv["round"], "concurrent": False,
                "spawn": [_spawn("scope", panel.scope_prompt(
                    prompts, target=a["target"], base_ref=a["base_ref"],
                    prior_scope=lv.get("prior_scope")), "SCOPE_SCHEMA", tools=tools)],
                "record_with": "clerk audit record --phase scope --results <file>"}

    if phase == "propose":
        add_mutants(lv["scope"], ctx.cwd, ctx.run.dir, prior=lv.get("prior_scope"),
                    last_round=audit.last_round)
        if not lv["scope"].get("mutants_ran"):
            lv["phase"] = "review"
            audit.save()
            return next_phase(ctx, audit)
        audit.save()
        ctxb = panel._PromptCtx(lv["scope"], prompts, a["request"], a["brief"], (), a["test_commands"])
        return {"phase": "propose", "round": lv["round"], "concurrent": False,
                "spawn": [_spawn("propose", ctxb.propose(), "PROPOSALS_SCHEMA", tools=tools)],
                "record_with": "clerk audit record --phase propose --results <file>"}

    if phase == "review":
        add_design_signal(lv["scope"], ctx.cwd)
        add_mutants(lv["scope"], ctx.cwd, ctx.run.dir, proposals=stored_proposals(audit),
                    prior=lv.get("prior_scope"), last_round=audit.last_round)
        precedents, held_back = precedents_at_base(a.get("precedents") or [], lv["scope"], ctx.cwd)
        lenses, not_run = panel.build_panel(
            lv["scope"], prompts, fixed_files=a["fixed_files"], lenses_override=a["lenses"],
            request=a["request"], brief=a["brief"], recheck=a["recheck"],
            test_commands=a["test_commands"], precedents=precedents, breakdown=a.get("breakdown"),
            project_guidelines=a.get("project_guidelines") or [])
        lv["not_run"], lv["precedents"] = not_run + held_back, precedents
        if lv["scope"].get("mutants_reason") and not lv["scope"].get("mutants_ran"):
            lv["not_run"].append(f"mutants — {lv['scope']['mutants_reason']}")
        if lv["scope"].get("proposals_reason"):
            lv["not_run"].append(f"proposed mutants — {lv['scope']['proposals_reason']}")
        audit.save()
        return {"phase": "review", "round": lv["round"], "concurrent": True,
                "spawn": [_spawn(f"review:{l['key']}", l["prompt"], "REVIEW_SCHEMA", l["agent"], tools=tools,
                                 precedents=l.get("precedents"))
                          for l in lenses],
                "held_back": lv["not_run"],
                "record_with": "clerk audit record --phase review --results <file>"}

    if phase == "dedupe":
        ctxb = panel._PromptCtx(lv["scope"], prompts, a["request"], a["brief"], (), a["test_commands"])
        return {"phase": "dedupe", "round": lv["round"], "concurrent": False,
                "spawn": [_spawn("dedupe", ctxb.dedupe(lv["candidates"]), "DEDUP_SCHEMA", tools=tools)],
                "record_with": "clerk audit record --phase dedupe --results <file>"}

    if phase == "refute":
        settle_mutations(lv, ctx.cwd)
        audit.save()
        settled = {v["finding_id"] for v in lv["clerk_verdicts"]}
        jobs = panel.refute_jobs(lv["scope"], prompts, [f for f in lv["candidates"] if f["id"] not in settled],
                                 a["depth"],
                                 request=a["request"], brief=a["brief"],
                                 test_commands=a["test_commands"])
        return {"phase": "refute", "round": lv["round"], "concurrent": True,
                "spawn": [_spawn(f"refute:{j['id']}", j["prompt"], j["schema"],
                                 isolation=j["isolation"],
                                 tools=job_tools(a.get("test_commands"), j["isolation"],
                                                 (lv.get("scope") or {}).get("languages") or ()),
                                 finding_ids=j.get("finding_ids")) for j in jobs],
                "settled_by_clerk": sorted(settled),
                "record_with": "clerk audit record --phase refute --results <file>"}

    if phase == "report":
        confirmed, refuted = tally(lv)
        ctxb = panel._PromptCtx(lv["scope"], prompts, a["request"], a["brief"], (), a["test_commands"])
        return {"phase": "report", "round": lv["round"], "concurrent": False,
                "spawn": [_spawn("report", ctxb.synth(confirmed, refuted, lv["lens_notes"],
                                                      lv["not_run"]), "SYNTH_SCHEMA", tools=tools)],
                "record_with": "clerk audit record --phase report --results <file>"}

    return {"phase": "done", "round": lv["round"],
            "report": lv.get("report"),
            "record_with": "clerk audit round --report <the report you were handed>"}


CONFIDENCE = ("confirmed", "plausible")
# What a lens may say about a finding beyond the fields every report row has.
LENS_EXTRAS = ("failure_scenario", "suggested_fix", "quality_kind", "mutant_id")


def _finding_row(c, grade):
    """One report row: the finding as its lens raised it and its refuter left it, with the
    report agent's grade on top. No grade leaves the lens's severity in place."""
    f, g = c["finding"], grade or {}
    severity = g.get("severity") if g.get("severity") in panel.SEVERITY_RANK else f.get("severity")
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


def _report(lv, graded):
    """The round's report: the report agent's grades and ranking, joined onto what the
    ledger already holds for each survivor.

    The agent writes a grade, not a finding. The claim, file, lens and evidence were in the
    ledger before it ran, and writing them out again kept each round waiting minutes on
    output. The join must never lose a defect or make one up, so a survivor the agent
    leaves out is reported at its lens's grade, and an id it invents is dropped."""
    graded = graded if isinstance(graded, dict) else {}
    confirmed, _ = tally(lv)
    by_id = {str(c["finding"].get("id")): c for c in confirmed}
    grades = {}
    for g in graded.get("findings") or []:
        gid = str(g.get("id")) if isinstance(g, dict) else None
        if gid in by_id and gid not in grades:
            grades[gid] = g
    rows = [_finding_row(by_id[i], g) for i, g in grades.items()]
    rows += [_finding_row(c, None) for i, c in by_id.items() if i not in grades]
    rows += _lint_rows(lv.get("scope"))
    # Stable, so the agent's ranking holds inside each grade.
    rows.sort(key=lambda r: panel.SEVERITY_RANK.get(r.get("severity"), 3))
    return {"findings": rows, "coverage_gaps": list(graded.get("coverage_gaps") or []),
            "summary": graded.get("summary") or ""}


def _read_results(pathish):
    raw = sys.stdin.read() if pathish == "-" else Path(pathish).read_text(encoding="utf-8")
    try:
        return json.loads(raw)
    except json.JSONDecodeError as e:
        raise ClerkError(f"--results is not JSON: {e}")


def record_phase(ctx, audit, phase, results):
    """Take the replies of the phase that the live round is on, and advance it."""
    lv = audit.live
    if not lv:
        raise Refusal({"recorded": False, "reason": "no round is in flight — `clerk audit begin` first"}, 3)
    if not phase:
        raise ClerkError("record needs --phase <scope|propose|review|dedupe|refute|report>")
    if phase != lv["phase"]:
        raise Refusal({"recorded": False, "phase": lv["phase"],
                       "reason": f"this round is on '{lv['phase']}', not '{phase}' — "
                                 f"`clerk audit next` says what it wants"}, 3)
    if not results:
        raise ClerkError("record needs --results <file|-> ")
    data = _read_results(results)
    ph = lv["phase"]

    if ph == "scope":
        lv["scope"] = data if isinstance(data, dict) else (data[0] if data else {})
        audit.data["last_scope"] = lv["scope"]
        lv["phase"] = "propose" if wants_proposals(ctx, lv) else "review"
    elif ph == "propose":
        add_proposals(ctx, audit, lv, data)
        lv["phase"] = "review"
    elif ph == "review":
        rows = data if isinstance(data, list) else [data]
        lv["reviews"] = rows
        cands, notes = [], []
        for r in rows:
            if not isinstance(r, dict):
                continue
            if r.get("note"):
                notes.append(f"{r.get('lens', r.get('id', 'lens'))}: {r['note']}")
            for f in r.get("findings") or []:
                f.setdefault("lens", r.get("lens") or r.get("id"))
                cands.append(f)
        declined = [r for r in lv["args"].get("recheck") or [] if r.get("decision") == "declined"]
        kept, suppressed = [], []
        for f in cands:
            d = declined_match(f, declined)
            if d:
                suppressed.append({"id": f.get("id"), "lens": f.get("lens"), "declined": d.get("id")})
                notes.append(f"{f.get('lens')}: re-raised the declined finding {d.get('id')} as "
                             f"{f.get('id')}; dropped as settled")
            else:
                kept.append(f)
        cands, premerged = panel.premerge(kept)
        lv["candidates"], lv["lens_notes"] = cands, notes
        lv["suppressed"], lv["premerged"] = suppressed, premerged
        # One finding needs no grouping pass, and none needs no refutation either.
        lv["phase"] = "dedupe" if len(cands) > 1 else ("refute" if cands else "report")
    elif ph == "dedupe":
        clusters = data.get("clusters") if isinstance(data, dict) else None
        merged, collapsed, why = panel.merge_clusters(lv["candidates"], clusters)
        lv["candidates"] = merged
        if why:
            lv["not_run"].append(f"dedupe — {why}")
        lv["dedupe_collapsed"] = collapsed
        lv["phase"] = "refute" if lv["candidates"] else "report"
    elif ph == "refute":
        rows = data if isinstance(data, list) else [data]
        # A batched refuter answers with `verdicts`, one per claim it was given.
        from_agents = [v for r in rows
                       for v in (r["verdicts"] if isinstance(r, dict) and isinstance(r.get("verdicts"), list)
                                 else [r])]
        lv["verdicts"] = list(lv.get("clerk_verdicts") or []) + from_agents
        lv["phase"] = "report"
    elif ph == "report":
        lv["report"] = _report(lv, data if isinstance(data, dict) else (data[0] if data else {}))
        lv["phase"] = "done"
    else:
        raise ClerkError(f"unknown phase '{ph}'")

    audit.save()
    out = {"recorded": True, "phase": ph, "next": next_phase(ctx, audit)}
    if ph == "review":
        out["suppressed"], out["premerged"] = lv["suppressed"], lv["premerged"]
    return out
