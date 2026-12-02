"""Mutation testing of a branch: run the mutants tool over the lines that changed, keep the
mutants that no test kills, and the accepts of the rows that no test is worth."""

import sys
from dataclasses import dataclass

import clerk.adapters.mutants as mutants
from clerk.adapters.design_reader import run_base
from clerk.base.lib import ClerkError, gitout
from clerk.domain.survivors import Survivors, keyed, keys
from clerk.procedures.tasks import open_task


def accept_row(r, key, reason):
    """Record why no test is worth it for one row of the last clerk mutants run."""
    ldir = r.ledger_dir
    if not ldir:
        raise ClerkError("no run is open, so there is no clerk mutants run to accept a row of")
    survivors = Survivors(ldir)
    saved = survivors.load()
    if not saved:
        raise ClerkError("no clerk mutants run is kept for this run — run clerk mutants first")
    if key not in keys(saved):
        raise ClerkError(f"the last clerk mutants run has no row with the key {key!r}: a key is a mutant id, "
                         f"<file>:<function> of a caller gap, the text of a group that no test runs, "
                         f"or the bug of a rejected proposal")
    task = open_task(r)
    survivors.accept(key, reason, task)
    return {"accepted": key, "reason": reason, "task": task}


def rerun(r, root, mutant_id, base):
    """Run one mutant again, and record a kill against the open task. Returns the exit code."""
    code, why, reported = mutants.rerun_reported(root, mutant_id, base=base)
    if why:
        print(f"clerk: mutants: {why}", file=sys.stderr)
    if code == mutants.RERUN_KILLED:
        Survivors(r.ledger_dir).note_killed(mutant_id, reported, open_task(r))
    return code


def nothing_changed(root, base):
    """Whether base is a commit, and no source file outside the tests changes against it."""
    return bool(gitout("rev-parse", "--verify", "--quiet", f"{base}^{{commit}}", cwd=root)) \
        and not mutants.changed_sources(root, base)


def no_change_reason(r, base):
    start = run_base(r.ledger_dir, r.work_tree) if r.ledger_dir else None
    return (f"no Go, Python or Elixir file outside the tests changes against {base}, so no mutant "
            f"ran. To check work that is already in a commit, pass --base <the commit before it>"
            + (f": the changes of this run start at {start[:10]}" if start else ""))


@dataclass
class Outcome:
    """What a run of the mutants tool found, with the rows that an accept closes and the
    accepted rows whose line or change differs now."""
    code: int
    result: dict
    rows: int
    still_open: list
    closed: list
    reopened: list

    @property
    def exit_code(self):
        if self.code == mutants.ROWS_TO_CLOSE and self.rows and not self.still_open:
            return 0
        return self.code


def not_run(reason):
    return Outcome(mutants.NO_CHANGE, mutants.not_run(reason), 0, [], [], [])


def run_mutants(r, root, base, operators=None, proposals=None, anywhere=False, since_last_run=False, echo=True):
    """Run the mutants tool and keep its rows for the run. Nothing runs when no source file
    changes against base, or when --since-last-run finds no file changed after the last run,
    so its rows stand."""
    if not proposals and nothing_changed(root, base):
        return not_run(no_change_reason(r, base))
    survivors = Survivors(r.ledger_dir)
    only, plan = None, None
    if since_last_run:
        only, why = survivors.changed_since_last_run(root, base)
        if only is None:
            print(f"clerk: mutants: {why}, so this run reads every changed file", file=sys.stderr)
        elif not only:
            return not_run("no Go, Python or Elixir file changed after the last clerk mutants run, "
                           "so its rows stand")
        else:
            plan = survivors.lines_since_last_run(root, base, only)
    code, result = mutants.run(root, base, proposals=proposals, anywhere=anywhere,
                               operators=operators, only=only, plan=plan, echo=echo)
    survivors.save(root, base, result, every_operator=not operators, task=open_task(r))
    survivors.mark_accepted(result)
    items = keyed(result)
    still_open = [key for item, key in items if not item.get("accepted")]
    closed = [(key, item["accepted"]) for item, key in items if item.get("accepted")]
    return Outcome(code, result, len(items), still_open, closed, survivors.changed_after_accept(still_open))
