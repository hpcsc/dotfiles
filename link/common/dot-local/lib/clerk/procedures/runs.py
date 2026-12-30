"""Every run of a repository as one row, for a report over many runs. A row comes from the
ledger alone, so that many runs take no longer than one transcript: the tokens are the ones
that the ledger keeps from the end of the run."""

from clerk.base.lib import ClerkError
from clerk.base.repo import repo
from clerk.domain.ledger import Run, runs_root
from clerk.procedures.stats import SAVED, recover_round, windows


def severities(run):
    audit = run.read("audit.json") or {}
    counts = {}
    for r in (audit.get("rounds") or []) + (audit.get("finals") or []):
        for finding in recover_round(r).get("findings_list") or []:
            severity = finding.get("severity") or "none"
            counts[severity] = counts.get(severity, 0) + 1
    return counts


def audit_row(run, rounds):
    return {
        "rounds": [{k: r.get(k) for k in ("n", "seconds", "findings", "cost_usd", "agents")} for r in rounds],
        "findings": sum(r.get("findings") or 0 for r in rounds),
        "cost_usd": round(sum(r.get("cost_usd") or 0 for r in rounds), 4),
        "severities": severities(run),
    }


def run_row(run):
    saved = run.read(SAVED) or {}
    spans = saved or windows(run)
    land = run.section("land") or {}
    tokens = saved.get("tokens") or {}
    return {
        "run": run.slug,
        "request": run.meta.get("request"),
        "started_at": run.meta.get("started_at"),
        "finished_at": run.meta.get("finished_at"),
        "finished": run.finished,
        "landed_at": land.get("at") if land.get("landed") else None,
        "seconds": spans["total_seconds"],
        "steps": [{k: s.get(k) for k in ("step", "start", "seconds")} for s in spans["steps"]],
        "tasks": [{k: t.get(k) for k in ("task", "end", "seconds")} for t in spans["tasks"]],
        "tokens": tokens.get("total"),
        "waiting": saved.get("waiting"),
        "audit": audit_row(run, spans["audit_rounds"]),
    }


def every_run():
    common = repo().common_dir
    if not common:
        raise ClerkError("not a git repository")
    root = runs_root(common)
    found = [Run(d) for d in sorted(root.iterdir())] if root.is_dir() else []
    return sorted((run_row(r) for r in found if r.exists()), key=lambda r: r["started_at"] or "", reverse=True)
