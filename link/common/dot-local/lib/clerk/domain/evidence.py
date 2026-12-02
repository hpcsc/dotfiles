"""The evidence log of a run: the line that the dispatcher appends for each clerk command
that counts as evidence, and the readers that turn the log into the signals that the
step table and the reflection read."""

import json

from clerk.domain.ledger import CALLERS


def events(run):
    p = run.dir / "events.jsonl"
    if not p.exists():
        return []
    out = []
    for line in p.read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            out.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return out


def flag_value(argv, flag):
    if flag in argv:
        i = argv.index(flag)
        if i + 1 < len(argv):
            return argv[i + 1]
    return None


def guidelines_read(run):
    """The `clerk guidelines` run that counts: it succeeded and named the caller pattern."""
    for e in events(run):
        if e.get("cmd") != "guidelines" or e.get("exit") != 0:
            continue
        argv = e.get("argv", [])
        caller = flag_value(argv, "--caller")
        if caller in CALLERS:
            return {"caller": caller, "dom": "--dom" in argv, "state": "--state" in argv, "at": e.get("at"),
                    "source": "clerk guidelines"}
    return None


def learn_written(run):
    for e in events(run):
        if e.get("cmd") == "learn" and e.get("exit") == 0 and "--title" in e.get("argv", []):
            return {"at": e.get("at"), "title": flag_value(e.get("argv", []), "--title"), "source": "clerk learn"}
    return None


def task_signals(run):
    """Per task, the two observed signals the method reads as the plan being wrong about
    it: `clerk finish N --retried` (the first shape reached for was not the one that went
    green) and a `finish N` that refused on a lint finding. Returns ({n: {...}}, [n in
    finish order])."""
    signals = {}
    order = []
    for e in events(run):
        cmd, argv, rc = e.get("cmd"), e.get("argv", []), e.get("exit")
        if cmd == "finish" and argv and str(argv[0]).isdigit():
            n = int(argv[0])
            sig = signals.setdefault(n, {"retried": False, "lint_findings": False, "attempts": 0})
            sig["attempts"] += 1
            if rc == 1:
                sig["lint_findings"] = True
            elif rc == 0:
                sig["retried"] = sig["retried"] or "--retried" in argv
                if n not in order:
                    order.append(n)
    return signals, order


def gear(signals, order):
    """`low` once a task showed a signal, `normal` again after two clean tasks in a row —
    a pause that arrives on every task stops carrying information."""
    low, streak = False, 0
    for n in order:
        sig = signals.get(n, {})
        if sig.get("retried") or sig.get("lint_findings"):
            low, streak = True, 0
        else:
            streak += 1
            if low and streak >= 2:
                low, streak = False, 0
    return "low" if low else "normal"


def fixup_ambiguities(run):
    return sum(1 for e in events(run) if e.get("cmd") == "fixup" and e.get("exit") == 3)
