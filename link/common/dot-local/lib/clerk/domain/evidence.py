"""The evidence log of a run: the line that the dispatcher appends for each clerk command
that counts as evidence, and the facts that the step table and the reflection read from it."""

import json
from functools import cached_property

CALLERS = ("ui", "inbound", "outbound", "async", "exported")


def _flag_value(argv, flag):
    if flag in argv:
        i = argv.index(flag)
        if i + 1 < len(argv):
            return argv[i + 1]
    return None


class EvidenceLog:
    """The events.jsonl of one run, read once, and the facts that it holds."""

    def __init__(self, run):
        self.run = run

    @cached_property
    def events(self):
        p = self.run.dir / "events.jsonl"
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

    def guidelines_read(self):
        """The `clerk guidelines` run that counts: it succeeded and named the caller pattern."""
        for e in self.events:
            if e.get("cmd") != "guidelines" or e.get("exit") != 0:
                continue
            argv = e.get("argv", [])
            caller = _flag_value(argv, "--caller")
            if caller in CALLERS:
                return {"caller": caller, "dom": "--dom" in argv, "state": "--state" in argv, "at": e.get("at"),
                        "source": "clerk guidelines"}
        return None

    def learn_written(self):
        for e in self.events:
            if e.get("cmd") == "learn" and e.get("exit") == 0 and {"--title", "--entries"} & set(e.get("argv", [])):
                return {"at": e.get("at"), "title": _flag_value(e.get("argv", []), "--title"), "source": "clerk learn"}
        return None

    def task_signals(self):
        """Per task, the two signals that the method reads as the plan being wrong about it:
        `clerk finish N --retried` (the first shape reached for was not the one that went
        green) and a `finish N` that refused on a lint finding. Returns ({n: {...}}, [n in
        finish order])."""
        signals, order = {}, []
        for e in self.events:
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

    def gear(self):
        """`low` once a task showed a signal, `normal` again after two clean tasks in a row:
        a pause that arrives on every task stops carrying information."""
        signals, order = self.task_signals()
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

    def fixup_ambiguities(self):
        return sum(1 for e in self.events if e.get("cmd") == "fixup" and e.get("exit") == 3)
