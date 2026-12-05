"""The process that drives an audit round, and the commands that start it, wait for it, stop
it and report its status.

No model reads the phase table or walks it: `drive` is the loop, and it calls a model only
where a judgment is wanted. The loop runs in a process of its own, which no command owns,
and the command that starts it only relays what it prints.
"""

import contextlib
import json
import os
import signal
import sys
import tempfile
import threading
import time
from pathlib import Path

import clerk.procedures.audit_panel as panel
from clerk.procedures.audit_round import begin_round, next_phase, record_phase
from clerk.domain.audit import runner_alive
from clerk.domain.ledger import age_seconds, now
from clerk.base.lib import ClerkError, Refusal, process_alive
from clerk.procedures.render import Out


def progress_path(situation):
    """Where a round writes what it is doing. Predictable, so it can be tailed without
    first finding the temp file a background launch happened to pick."""
    return str(situation.run.dir / "progress.log")


def note_runner_dead(audit):
    entry = audit.note_runner_dead(audit.runner(), now())
    if entry:
        audit.save()
    return entry


def status(situation, audit):
    p = progress_path(situation)
    runner = runner_state(audit)
    return {**audit.data, "runner": runner, "progress": p, "watch": f"clerk watch {p}"}


def runner_state(audit):
    """The runner of the live round, as it was before a dead one was noted dead."""
    runner = audit.runner()
    if runner and not runner["alive"]:
        note_runner_dead(audit)
    return runner


def _short_id(job_id):
    """`review:semantic:Go` reads as `semantic:Go`. The phase is already the line above."""
    return job_id.split(":", 1)[1] if ":" in job_id else job_id


def _phase_line(nxt, jobs, kept=()):
    n = len(jobs)
    how = "concurrently" if nxt.get("concurrent") and n > 1 else "one at a time"
    held = nxt.get("held_back") or []
    notes = ([f"{len(held)} held back"] if held else []) + ([f"{len(kept)} kept"] if kept else [])
    tail = f"  ({', '.join(notes)})" if notes else ""
    return f"{nxt['phase']} · {_pass_name(nxt['round'])} · {n} agent{'s' if n != 1 else ''}, {how}{tail}"


def _pass_name(number):
    return "final pass" if number == "final" else f"round {number}"


class Runner:
    """The process driving a round, and the record it keeps of itself in the live round as
    it goes: each agent's start, and its reply the moment it lands, under
    `agents[phase][id]` — so a resume spawns only what has not landed, and a reader can
    tell what a runner that died had kept — plus what ended the process, when something
    did. Every ledger write from a worker thread goes through `lock`; it is re-entrant
    because a signal handler runs on the main thread, which may already hold it."""

    def __init__(self, situation, out):
        self.situation, self.out = situation, out
        self.lock = threading.RLock()
        self.audit = self.lv = None

    def bind(self, audit):
        self.audit, self.lv = audit, audit.live.record

    def save(self):
        with self.lock:
            self.audit.save()
            live = self.audit.live
            self.lv = live.record if live else None

    def record(self):
        return self.lv.setdefault("runner", {"pid": os.getpid(), "started_at": now()})

    def agents(self, phase=None):
        phase = phase or self.record().get("phase") or self.lv["phase"]
        return self.lv.setdefault("agents", {}).setdefault(phase, {})

    def reusable(self, phase, jobs):
        kept = self.agents(phase)
        return {j["id"]: kept[j["id"]] for j in jobs
                if kept.get(j["id"], {}).get("ok") and kept[j["id"]].get("landed_at")
                and kept[j["id"]].get("code_tree") == self.situation.head_ct}

    def phase_started(self, phase, kept):
        """Only what this phase keeps stays on record; the rest is about to be spawned
        again, and a stale start would read as an agent still out."""
        with self.lock:
            self.lv["runner"] = {"pid": os.getpid(), "phase": phase, "started_at": now()}
            self.lv.setdefault("agents", {})[phase] = {k: v for k, v in self.agents(phase).items() if k in kept}
            self.save()

    def agent_started(self, j):
        with self.lock:
            self.agents()[j["id"]] = {"started_at": now()}
            self.save()

    def agent_landed(self, j, r):
        """Returns how long the agent took, from the start it recorded. Once the runner is
        marked dead nothing more lands: the agent the signal handler killed returns here
        before the process exits, and recording it would contradict the incident that
        names it lost."""
        with self.lock:
            if self.record().get("died"):
                return 0
            a = self.agents().setdefault(j["id"], {})
            since = age_seconds(a.get("started_at"))
            a.update({**r, "landed_at": now(), "at": now(), "code_tree": self.situation.head_ct,
                      "seconds": int(since) if since != float("inf") else None})
            self.save()
            return a["seconds"] or 0

    def roster(self):
        """(landed, in flight) for the phase being driven."""
        ag = self.agents()
        return (sorted(k for k, a in ag.items() if a.get("landed_at")),
                sorted(k for k, a in ag.items() if not a.get("landed_at")))

    def incident(self, kind, **fields):
        with self.lock:
            entry = {"at": now(), "kind": kind, "round": self.lv["round"],
                     "phase": self.record().get("phase") or self.lv["phase"], **fields}
            self.audit.add_incident(entry)
            self.save()
            return entry

    def finish(self):
        with self.lock:
            if self.lv and self.lv.get("runner"):
                self.lv["runner"]["finished_at"] = now()
                self.save()


def _verdict(r):
    """One phrase for what an agent came back with, per phase. A count is what a reader
    watching wants; the whole reply is in the report."""
    if not r.get("ok"):
        return (r.get("error") or "no usable reply")[:28]
    d = r.get("data")
    if not isinstance(d, dict):
        return "ok"
    if "findings" in d and isinstance(d["findings"], list):
        n = len(d["findings"])
        return f"{n} finding{'s' if n != 1 else ''}" if n else "pass"
    if isinstance(d.get("verdicts"), list):
        refuted = sum(1 for v in d["verdicts"] if isinstance(v, dict) and v.get("refuted"))
        return f"{len(d['verdicts']) - refuted} upheld, {refuted} refuted"
    if "refuted" in d:
        return "refuted" if d.get("refuted") else ("blocked" if d.get("blocked") else "upheld")
    if "files" in d and isinstance(d["files"], list):
        return f"{len(d['files'])} file(s), {', '.join(d.get('languages') or []) or 'no language'}"
    if "clusters" in d:
        return f"{len(d['clusters'] or [])} cluster(s)"
    return "ok"


def drive(situation, audit, mode, dry_run=False, harness_cmd=None, model=None, restart=False, round_options=None):
    """Drive a whole round from here: no model reads the phase table, walks it, or decides
    what to spawn. The loop is this function; the model is called only where a judgment is
    actually wanted, and `clerk audit next` still describes each phase for a reader or for
    a harness that would rather drive it by hand.

    `round_options` are what a new round is told. A new round opens when there is none, or
    with `restart`."""
    import clerk.adapters.harness as ex
    out = Out(mode, log_path=None if dry_run else progress_path(situation),
              beat=None if dry_run else {"dir": situation.cwd, "slug": f"audit {situation.run.slug}"})
    out.opening()
    harness = harness_cmd or ex.harness_cmd()
    if not harness and not dry_run:
        raise ClerkError("no coding harness found on PATH — install `claude` or `opencode`, or pass "
                         "--harness-cmd, or use --dry-run to see the plan without spawning anything", 3)
    schemas = panel.load_schemas()
    if not schemas and not dry_run:
        raise ClerkError(f"no schemas.json beside {panel.prompts_dir()} — a headless agent has no schema "
                         f"enforced for it, so the runner cannot validate what comes back")

    if not audit.live or restart:
        begin_round(situation, audit, restart=True, **(round_options or {}))
        audit = situation.run.audit

    runner = Runner(situation, out)
    runner.bind(audit)
    trace, spent = [], 0.0
    prior = (runner.lv.get("runner") or {})
    if prior.get("pid") and prior["pid"] != os.getpid() and not prior.get("finished_at"):
        if runner_alive(prior["pid"]):
            out.final({"ran": False, "phase": runner.lv["phase"], "cost_usd": 0.0,
                       "reason": already_driving(prior["pid"])}, 3)
        died = note_runner_dead(audit)
        if died:
            out.note(f"the previous runner (pid {died['pid']}) died in {died['phase']}: "
                     f"{len(died['kept'])} agent(s) kept, {len(died['lost'])} to run again")

    def on_signal(signum, frame):
        name = signal.Signals(signum).name
        stopped = stop_requested(situation) == os.getpid()
        # The roster and the mark under one lock, so an agent lands before both or not at
        # all: agent_landed checks the mark under the same lock.
        with runner.lock:
            landed, in_flight = runner.roster()
            runner.record()["died"] = now()
            if stopped:
                runner.incident("runner-stopped", by="clerk audit stop", kept=landed, lost=in_flight)
            else:
                runner.incident("runner-killed", signal=name, kept=landed, lost=in_flight)
        ex.stop_all()
        try:
            out.final({"ran": False, "phase": runner.record().get("phase") or runner.lv["phase"],
                       "cost_usd": round(spent, 4),
                       "reason": "stopped by `clerk audit stop`" if stopped else f"killed by {name}",
                       "kept": landed, "lost": in_flight}, 128 + signum)
        except SystemExit:
            pass
        write_exit_record(situation, 128 + signum)
        os._exit(128 + signum)
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, on_signal)

    while True:
        nxt = next_phase(situation, audit)
        if nxt["phase"] == "done":
            break
        jobs = nxt.get("spawn") or []
        if dry_run:
            trace.append({"phase": nxt["phase"], "jobs": [
                {"id": j["id"], "agent": j.get("agent"), "isolation": j.get("isolation"),
                 "schema": j.get("schema_name"), "prompt_chars": len(j["prompt"]),
                 "allowed_tools": j.get("allowed_tools") or [],
                 "precedents": j.get("precedents") or []} for j in jobs],
                "held_back": nxt.get("held_back") or []})
            lv = audit.live.record
            # Nothing came back, so nothing can advance; a dry run reports the first phase
            # and stops rather than inventing results for the ones after it.
            out.final({"dry_run": True, "phase": nxt["phase"], "plan": trace,
                       "precedents": lv.get("precedents", lv["args"].get("precedents") or []),
                       "note": "no agent was spawned; record a phase to advance"})
        kept = runner.reusable(nxt["phase"], jobs)
        out.step(_phase_line(nxt, jobs, kept))
        for jid, r in kept.items():
            out.note(f"{_short_id(jid)} landed at {(r.get('at') or '')[11:16]}Z, kept")
        todo = [j for j in jobs if j["id"] not in kept]
        runner.phase_started(nxt["phase"], kept)
        def began(j):
            runner.agent_started(j)
            out.started(_short_id(j["id"]))
        def landed(j, r):
            took = runner.agent_landed(j, r)
            cost = float(r.get("cost_usd") or 0)
            out.result(f"{_verdict(r):<28} {took}s · ${cost:.2f}",
                       row=_short_id(j["id"]), ok=bool(r.get("ok")), seconds=took, cost_usd=cost)
        def event(jid, e):
            if out.wants_events:
                out.event(e, _short_id(jid))
        fresh = ex.run_batch(todo, schemas, harness=harness, cwd=situation.cwd,
                             concurrent=bool(nxt.get("concurrent")), model=model,
                             log=out.note, on_start=began, on_done=landed, on_event=event)
        by_id = {r["id"]: r for r in fresh}
        results = [kept[j["id"]] if j["id"] in kept else by_id[j["id"]] for j in jobs]
        spent += sum(r.get("cost_usd") or 0 for r in fresh)
        failed = [r for r in results if not r.get("ok")]
        if failed and nxt["phase"] in ("scope", "report"):
            # These phases are one agent and everything after depends on it.
            runner.incident("phase-failed", agents=[r["id"] for r in failed],
                            error=failed[0].get("error"))
            runner.finish()
            out.final({"ran": False, "phase": nxt["phase"], "cost_usd": round(spent, 4),
                       "reason": failed[0].get("error")}, 3)
        payload = _payload_for(nxt["phase"], jobs, results)
        trace.append({"phase": nxt["phase"], "jobs": len(jobs), "kept": sorted(kept),
                      "failed": [r["id"] for r in failed],
                      "cost_usd": round(sum(r.get("cost_usd") or 0 for r in fresh), 4)})
        tmp = Path(tempfile.mkdtemp(prefix="clerk-audit-")) / "results.json"
        tmp.write_text(json.dumps(payload), encoding="utf-8")
        with runner.lock:
            record_phase(situation, audit, nxt["phase"], str(tmp))
            audit = situation.run.audit
            runner.bind(audit)

    runner.finish()
    lv = audit.live.record
    out.step(f"{_pass_name(lv['round'])} done · ${round(spent, 4)}")
    # Every exit from the round goes through the renderer, so `--raw` stays one stream and
    # the summary is its last line rather than a second, differently-shaped document.
    out.final({"ran": True, "round": lv["round"], "cost_usd": round(spent, 4),
               "phases": trace, "held_back": lv.get("not_run") or [], "report": lv.get("report"),
               "suppressed": lv.get("suppressed") or [],
               "next": ("work the findings; there is no run here to record a round against"
                        if situation.adhoc
                        else "clerk audit round --report <write the report above to a file>")})


def _payload_for(phase, jobs, results):
    """Shape each phase's replies the way `record` reads them."""
    ok = {r["id"]: r.get("data") for r in results if r.get("ok")}
    if phase in ("scope", "dedupe", "report"):
        return next(iter(ok.values()), {})
    if phase == "review":
        rows = []
        for j in jobs:
            d = ok.get(j["id"])
            if isinstance(d, dict):
                d.setdefault("lens", j["id"].split("review:", 1)[-1])
                rows.append(d)
        return rows
    if phase == "refute":
        rows = []
        for j in jobs:
            d = ok.get(j["id"])
            if j.get("finding_ids"):
                got = {}
                for v in (d.get("verdicts") or []) if isinstance(d, dict) else []:
                    if isinstance(v, dict) and v.get("finding_id") in j["finding_ids"]:
                        got.setdefault(v["finding_id"], v)
                # A claim the batch returned nothing for was not checked, and is kept
                # rather than dropped: the same rule as a refuter that could not run.
                rows += [got.get(fid) or {"finding_id": fid, "refuted": False, "blocked": True,
                                          "basis": "the batched refuter returned no verdict for it"}
                         for fid in j["finding_ids"]]
                continue
            if isinstance(d, dict):
                d.setdefault("finding_id", j["id"].split("refute:", 1)[-1].split("#", 1)[0])
                rows.append(d)
            else:
                # A refuter that could not run has refuted nothing, and saying so is what
                # keeps a missing toolchain from deleting a real defect.
                rows.append({"finding_id": j["id"].split("refute:", 1)[-1].split("#", 1)[0],
                             "refuted": False, "blocked": True,
                             "basis": "the refuter returned nothing usable"})
        return rows
    return []



# --------------------------------------------------------------------------------
# The round in a process of its own. Claude Code's low-memory guard stops a background
# command on a busy machine, and it took the runner with it: every round of three runs
# lost the agents it had in flight that way. What survived was a runner no command owned,
# so the round now runs as one and the command that starts it only relays what it prints.
# --------------------------------------------------------------------------------

POLL_S = 0.2
RUNNER_OUT, RUNNER_ERR = "runner.out", "runner.err"


def already_driving(pid):
    return (f"a runner (pid {pid}) is already driving this round — `clerk audit wait` waits for "
            f"it and ends on its summary, `clerk audit stop` ends it")


def write_exit_record(situation, code):
    """How the runner ended, for a waiter that is not its parent and so cannot wait() for
    it. Flushed first: the waiter takes the record as its cue to read the last output."""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.flush()
        except (OSError, ValueError):
            pass
    code = 0 if code is None else (code if isinstance(code, int) else 1)
    try:
        situation.run.write("runner-exit.json", {"pid": os.getpid(), "code": code, "at": now()})
    except OSError:
        pass


@contextlib.contextmanager
def exit_recorded(situation):
    """In the runner's own process: however it ends, the exit record says how."""
    try:
        yield
    except SystemExit as e:
        write_exit_record(situation, e.code)
        raise
    except (ClerkError, Refusal) as e:
        write_exit_record(situation, e.code)
        raise
    except BaseException:
        write_exit_record(situation, 1)
        raise


def exit_code(situation, pid):
    rec = situation.run.read("runner-exit.json", None) or {}
    return rec.get("code") if rec.get("pid") == pid else None


def stop_requested(situation):
    return (situation.run.read("runner-stop.json", None) or {}).get("pid")


def _detach(argv, ledger):
    """Start `argv` as a process no command owns, and return its pid.

    Twice forked, so its parent is init rather than this process: a guard that stops a
    background command stops the command's descendants with it, and a session of its own
    alone is not enough to leave that tree. Its output goes to files in the ledger, which
    is also what keeps it from holding the caller's pipe open."""
    ledger.mkdir(parents=True, exist_ok=True)
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        try:
            os.close(r)
            os.setsid()
            if os.fork():
                os._exit(0)
            fi = os.open(os.devnull, os.O_RDONLY)
            fo = os.open(ledger / RUNNER_OUT, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            fe = os.open(ledger / RUNNER_ERR, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            os.dup2(fi, 0)
            os.dup2(fo, 1)
            os.dup2(fe, 2)
            os.write(w, str(os.getpid()).encode())
            os.closerange(3, 1024)
            os.execv(argv[0], argv)
        finally:
            os._exit(127)
    os.close(w)
    os.waitpid(pid, 0)
    got = os.read(r, 32)
    os.close(r)
    return int(got) if got else None


def relay(situation, pid, from_start):
    """Copy what the runner prints to this process's own streams until it ends, and return
    the code it ended with. A SIGTERM or SIGHUP here ends the wait and leaves the round running; a
    Ctrl-C is a person asking the round itself to stop."""
    ledger = situation.run.dir
    streams = [(ledger / RUNNER_ERR, sys.stderr), (ledger / RUNNER_OUT, sys.stdout)]
    offsets = {}
    for path, _ in streams:
        try:
            offsets[path] = 0 if from_start else path.stat().st_size
        except OSError:
            offsets[path] = 0
    gone = [False]

    def pump():
        for path, stream in streams:
            try:
                with open(path, "rb") as fh:
                    fh.seek(offsets[path])
                    chunk = fh.read()
            except OSError:
                continue
            offsets[path] += len(chunk)
            if chunk and not gone[0]:
                try:
                    stream.buffer.write(chunk)
                    stream.buffer.flush()
                except (BrokenPipeError, ValueError, OSError):
                    gone[0] = True

    def leave(signum, frame):
        pump()
        msg = (f"clerk: audit: stopped waiting — the round goes on as pid {pid}. `clerk audit wait` "
               f"picks it up, `clerk audit stop` ends it\n")
        try:
            os.write(2, msg.encode())
        except OSError:
            pass
        os._exit(128 + signum)

    def stop(signum, frame):
        signal.signal(signal.SIGINT, leave)
        _signal_stop(situation, pid)

    signal.signal(signal.SIGTERM, leave)
    signal.signal(signal.SIGHUP, leave)
    signal.signal(signal.SIGINT, stop)
    while process_alive(pid) and exit_code(situation, pid) is None:
        pump()
        time.sleep(POLL_S)
    # The record lands just before the runner exits; what it printed last lands with it.
    for _ in range(50):
        if not process_alive(pid):
            break
        time.sleep(POLL_S)
    pump()
    code = exit_code(situation, pid)
    if code is None:
        audit = situation.run.audit
        died = note_runner_dead(audit) if audit.live else None
        raise Refusal({"ran": False, "reason": f"the runner (pid {pid}) ended without saying how — "
                                               f"`clerk audit status` says what it kept, `clerk audit run` resumes it",
                       "died": died}, 1)
    return code


def _signal_stop(situation, pid):
    situation.run.write("runner-stop.json", {"pid": pid, "at": now()})
    try:
        os.kill(pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        pass


def launch(situation, audit, argv):
    """`clerk audit run`: start `argv`, the runner of the round, detached, then relay it to
    the end. Returns the code the runner ended with."""
    r = audit.runner()
    if r and r["alive"] and not r.get("finished_at"):
        raise Refusal({"ran": False, "phase": audit.live.phase, "cost_usd": 0.0,
                       "reason": already_driving(r["pid"])}, 3)
    pid = _detach(argv, situation.run.dir)
    if not pid:
        raise ClerkError("the round's runner did not start", 1)
    return relay(situation, pid, from_start=True)


def wait(situation, audit):
    """Wait for the round a runner is driving and end on its summary — or, for a round that
    ended while nobody was waiting, hand back the summary it left. Returns the code the
    runner ended with."""
    r = audit.runner()
    if not r or not r.get("pid"):
        raise Refusal({"waited": False,
                       "reason": "no runner has driven a round here — `clerk audit run` starts one"}, 3)
    pid = int(r["pid"])
    if r["alive"]:
        return relay(situation, pid, from_start=False)
    code = exit_code(situation, pid)
    if code is not None:
        try:
            sys.stdout.buffer.write((situation.run.dir / RUNNER_OUT).read_bytes())
            sys.stdout.buffer.flush()
        except (OSError, ValueError):
            pass
        return code
    note_runner_dead(audit)
    raise Refusal({"waited": False, "reason": f"the runner (pid {pid}) is gone and left no summary — "
                                              f"`clerk audit run` resumes the round",
                   "runner": audit.runner()}, 3)


def stop(situation, audit):
    """End the round a runner is driving. What had landed stays kept; `clerk audit run`
    resumes it later, spawning only the rest."""
    number = audit.live.number if audit.live else None
    r = audit.runner()
    if not r or not r["alive"] or r.get("finished_at"):
        raise Refusal({"stopped": False, "reason": "no runner is driving a round here"}, 3)
    pid = int(r["pid"])
    _signal_stop(situation, pid)
    for _ in range(150):
        if not process_alive(pid):
            break
        time.sleep(POLL_S)
    v = situation.run.audit.runner() or {}
    return {"stopped": not process_alive(pid), "pid": pid, "round": number, "phase": v.get("phase"),
            "kept": v.get("landed") or [], "lost": v.get("in_flight") or []}
