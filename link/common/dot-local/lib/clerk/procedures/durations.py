import json
import re

DURATION = r"(?:\d+(?:\.\d+)?(?:h|ms|µs|us|ns|m|s))+"
GO_TEST_LINE = re.compile(r"^\s*--- (?:PASS|FAIL): (\S+) \((\d+(?:\.\d+)?)s\)")
TESTNAME_LINE = re.compile(r"^(?:PASS|FAIL) (\S+?)\.((?:Test|Example|Fuzz)\S*) \((\d+(?:\.\d+)?)s\)$")
GO_PACKAGE_LINE = re.compile(r"^(?:ok|FAIL)\s+(\S+)\s+(\d+(?:\.\d+)?s)(?:\s|$)")
GOTESTSUM_PACKAGE_LINE = re.compile(rf"^[✓✖]\s+(\S+)\s+\(({DURATION})\)")
DURATION_PART = re.compile(r"(\d+(?:\.\d+)?)(h|ms|µs|us|ns|m|s)")
UNIT_SECONDS = {"h": 3600, "m": 60, "s": 1, "ms": 1e-3, "µs": 1e-6, "us": 1e-6, "ns": 1e-9}
KEPT_TESTS = 50
REPORTED_TESTS = 10


def go_duration(text):
    return sum(float(n) * UNIT_SECONDS[unit] for n, unit in DURATION_PART.findall(text))


def durations(output):
    packages, tests, unplaced, cached = {}, [], [], set()
    for line in output.splitlines():
        if line.startswith("{"):
            _event(line, packages, tests, cached)
        elif m := GO_TEST_LINE.match(line):
            unplaced.append((m[1], float(m[2])))
        elif m := TESTNAME_LINE.match(line):
            tests.append(_test(m[1], m[2], float(m[3])))
        elif m := GO_PACKAGE_LINE.match(line) or GOTESTSUM_PACKAGE_LINE.match(line):
            packages[m[1]] = round(go_duration(m[2]), 3)
            # `go test -v` prints the tests of a package above the `ok` line of that package.
            tests += [_test(m[1], name, seconds) for name, seconds in unplaced]
            unplaced = []
    tests += [_test(None, name, seconds) for name, seconds in unplaced]
    tests.sort(key=lambda t: -t["seconds"])
    return {"packages": packages, "tests": tests[:KEPT_TESTS]}


def _test(package, name, seconds):
    return {"package": package, "test": name, "seconds": round(float(seconds), 3)}


def _event(line, packages, tests, cached):
    try:
        ev = json.loads(line)
    except json.JSONDecodeError:
        return
    if not isinstance(ev, dict) or not ev.get("Package"):
        return
    pkg = ev["Package"]
    if ev.get("Action") == "output" and not ev.get("Test") and "(cached)" in (ev.get("Output") or ""):
        cached.add(pkg)
    if ev.get("Action") not in ("pass", "fail") or not isinstance(ev.get("Elapsed"), (int, float)):
        return
    if ev.get("Test"):
        tests.append(_test(pkg, ev["Test"], ev["Elapsed"]))
    elif pkg not in cached:
        packages[pkg] = round(float(ev["Elapsed"]), 3)


def slow_findings(receipt, limits):
    d = receipt.get("durations")
    if not isinstance(d, dict):
        d = durations(receipt.get("output_tail") or "")
    earlier = receipt.get("earlier_receipt")
    return _slow_tests(d.get("tests") or [], limits) + _slow_packages(d, earlier if isinstance(earlier, dict) else {}, limits)


def _slow_tests(tests, limits):
    limit = limits["test_seconds"]
    if not limit:
        return []
    slow = sorted((t for t in tests if t["seconds"] > limit), key=lambda t: -t["seconds"])
    # Go counts the time of each subtest in its parent, and the subtest is the one to fix.
    leaves = [t for t in slow if not any(u["package"] == t["package"] and u["test"].startswith(t["test"] + "/")
                                         for u in slow)]
    out = []
    for t in leaves[:REPORTED_TESTS]:
        where = f" in {t['package']}" if t["package"] else ""
        out.append({"check": "slow-test", "severity": "warn", "test": t["test"], "package": t["package"],
                    "seconds": t["seconds"],
                    "detail": f"{t['test']}{where} took {t['seconds']:.1f}s, more than the limit of {limit}s for "
                              f"one test. A test this slow usually waits on the real clock: run it in testing/synctest, "
                              f"or give the code a clock that the test can move"})
    if len(leaves) > REPORTED_TESTS:
        out.append({"check": "slow-test", "severity": "warn",
                    "detail": f"{len(leaves) - REPORTED_TESTS} more tests took more than {limit}s each"})
    return out


def _slow_packages(d, earlier, limits):
    limit, percent, floor = limits["package_seconds"], limits["package_growth_percent"], limits["package_growth_seconds"]
    before = earlier.get("packages") if isinstance(earlier.get("packages"), dict) else {}
    out = []
    for pkg, seconds in sorted((d.get("packages") or {}).items(), key=lambda kv: -kv[1]):
        parts = []
        if limit and seconds > limit:
            parts.append(f"more than the limit of {limit}s for one package")
        was = before.get(pkg)
        grew = (bool(percent) and isinstance(was, (int, float)) and seconds - was >= floor
                and seconds > was * (1 + percent / 100))
        if grew:
            parts.append(f"against {was:.1f}s in the receipt before it, at {(earlier.get('sha') or '')[:8]}")
        if not parts:
            continue
        detail = f"{pkg} took {seconds:.1f}s, " + ", ".join(parts)
        if not d.get("tests"):
            detail += (". The output shows no time for each test: run the suite with `go test -v`, "
                       "`go test -json` or gotestsum `--format testname` to name the slow tests")
        f = {"check": "slow-package", "severity": "warn", "package": pkg, "seconds": seconds, "detail": detail}
        if grew:
            f["earlier_seconds"] = was
        out.append(f)
    return out
