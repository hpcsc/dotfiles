#!/usr/bin/env bash
# Fixture-repo tests for the runs of `clerk mutants --since-last-run` and of a later audit round, which make
# mutants only in the lines that changed after the earlier run. Run with: tests/clerk-mutants-test.sh
#
# The stub of mutants reads the changed lines with git, as mutants does, so the base that clerk gives git
# decides what it tests. Each line that holds "call" is one mutant. A mutant lives when its line holds
# "live", and a line that holds "gap" is a caller gap. The id counts the mutants of the file from its top,
# so it does not depend on the diff, and a new line above a mutant changes its id, as in mutants.

set -uo pipefail

BIN="$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-local/bin"
CLERK="$BIN/clerk"
export PATH="$BIN:$PATH"
unset CLAUDECODE CLAUDE_CODE_SESSION_ID
export CLERK_HARNESS=claude
export CLERK_AUDIT_PROMPTS="$BIN/../../dot-config/.config/ai/method/audit-implement/prompts"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

new_repo() {
  local d
  d=$(cd "$(mktemp -d)" && pwd -P)
  git -C "$d" init -q -b main
  git -C "$d" config user.email clerk@test
  git -C "$d" config user.name  Clerk
  git -C "$d" config commit.gpgsign false
  git -C "$d" config tag.gpgsign false
  printf 'seed\n' > "$d/README.md"
  git -C "$d" add -A && git -C "$d" commit -qm "Seed"
  printf '%s' "$d"
}
run() { (cd "$1" && shift && "$CLERK" "$@"); }
commit_all() { git -C "$1" add -A && git -C "$1" commit -qm "$2"; }
open_run() {  # dir
  mkdir -p "$1/tasks"
  printf '# story\n\n## Tasks\n\n### Task 1: One\n- [ ] a\n' > "$1/tasks/story.md"
  printf '{"story":"story","tasks_file":"tasks/story.md","tasks":[{"n":1,"title":"One","language":"Go","depends_on":[],"affected_files":["a.go"]}]}\n' > "$1/tasks/story.json"
  commit_all "$1" "Plan"
  run "$1" step start story --request "a story" >/dev/null 2>&1
  git -C "$1" switch -qc story
}
lines() {  # file of lines -> the file
  printf '%s\n' "$@"
}

MS=$(cd "$(mktemp -d)" && pwd -P)
cat > "$MS/mutants" <<'EOF'
#!/usr/bin/env python3
import json, os, re, subprocess, sys
from pathlib import Path

here = Path(__file__).resolve().parent
args = sys.argv[1:]
if len(args) > 1 and args[1] == "--help":
    print("--base --json --only --caller-gaps --operators --proposals --proposals-anywhere")
    sys.exit(0)


def git(*a):
    return subprocess.run(["git", *a], capture_output=True, text=True).stdout


def opt(name):
    values, prev = [], None
    for a in args:
        if prev == name:
            values.append(a)
        elif a.startswith(name + "="):
            values.append(a.split("=", 1)[1])
        prev = a
    return values


def log(entry):
    with open(here / "calls.jsonl", "a") as fh:
        fh.write(json.dumps(entry) + "\n")


base = (opt("--base") or ["origin/HEAD"])[0]
entry = {"cmd": args[0], "replace": os.environ.get("GIT_REPLACE_REF_BASE")}
if args[0] == "rerun":
    log(entry)
    sys.exit(0)
changed, path = {}, None
diff = git("-c", "core.quotePath=false", "diff", "--merge-base", base, "--unified=0", "--no-color",
           "--no-ext-diff", "--ignore-space-change", "--src-prefix=a/", "--dst-prefix=b/", "--", "*.go")
for line in diff.splitlines():
    if line.startswith("+++ "):
        path = None if line[4:] == "/dev/null" else line[6:]
    m = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", line)
    if m and path:
        start, count = int(m.group(1)), int(1 if m.group(2) is None else m.group(2))
        changed.setdefault(path, set()).update(range(start, start + count))
for f in git("ls-files", "--others", "--exclude-standard", "--", "*.go").splitlines():
    changed[f] = set(range(1, len(Path(f).read_text().splitlines()) + 1))
only = opt("--only")
scope = {f: ls for f, ls in changed.items() if (not only or f in only) and Path(f).is_file()}
operators = (opt("--operators") or [None])[0]
mutants, gaps = [], []
for f, ls in sorted(scope.items()):
    rows = Path(f).read_text().splitlines()
    sites = [(n, text) for n, text in enumerate(rows, 1) if "call" in text]
    for k, (n, text) in enumerate(sites, 1):
        if n in ls and operators != "none":
            m = {"id": f"{f}:F:STATEMENT_REMOVE#{k}", "file": f, "line": n, "operator": "STATEMENT_REMOVE",
                 "status": "LIVED" if "live" in text else "KILLED", "original": text.strip(), "replacement": ""}
            if f.startswith("notest/"):
                m.update(status="NOT COVERED", detail="package notest has no test files")
            mutants.append(m)
    if "--caller-gaps" in args:
        found = [n for n, text in enumerate(rows, 1) if n in ls and "gap" in text]
        if found:
            gaps.append({"file": f, "function": "F", "lines": found, "callers": ["app"]})
entry.update(only=only, operators=operators, caller_gaps="--caller-gaps" in args,
             lines={f: sorted(ls) for f, ls in sorted(scope.items())})
log(entry)
report = {"base": git("merge-base", base, "HEAD").strip(), "mutants": mutants, "callerGaps": gaps}
for out in opt("--json"):
    Path(out).write_text(json.dumps(report))
sys.exit(10 if gaps or any(m["status"] != "KILLED" for m in mutants) else 0)
EOF
chmod +x "$MS/mutants"
export CLERK_MUTANTS_BIN="$MS/mutants"
calls() { : > "$MS/calls.jsonl"; }
call() {  # <index from the end, 1 the last> <jq filter>
  jq -s -r --argjson n "$1" ".[length - \$n] | $2" "$MS/calls.jsonl"
}
ncalls() { jq -s 'length' "$MS/calls.jsonl"; }

# --------------------------------------------------------------------------------
printf '\nclerk mutants --since-last-run — the lines that changed after the last run\n'

R=$(new_repo)
lines 'package a' '' 'func H() {' '	call(7)' '	call(8)' '}' > "$R/c.go"
commit_all "$R" "Base"
git -C "$R" tag base
open_run "$R"
L="$R/.git/clerk/runs/story"
lines 'package a' '' 'func F() {' '	call(1)' '	call(2) live' '	call(3)' '	call(4)' '	call(5)' '}' > "$R/a.go"
lines 'package a' '' 'func G() {' '	call(6) live' '}' > "$R/b.go"
lines 'package a' '' 'func H() {' '	call(7)' '	call(88) live' '}' > "$R/c.go"
commit_all "$R" "Work"
mut() { (cd "$R" && "$CLERK" mutants --base base "$@"); }
rows() { jq -r '[.rows[] | "\(.id)@\(.line)"] | sort | join(",")' "$L/mutants.json"; }

calls; mut >/dev/null 2>&1
eq "the first run reads each changed line of the branch, in one run" \
   "1|null|a.go:F:STATEMENT_REMOVE#2@5,b.go:F:STATEMENT_REMOVE#1@4,c.go:F:STATEMENT_REMOVE#2@5" \
   "$(ncalls)|$(call 1 '.only | if length == 0 then null else . end')|$(rows)"

sed -i.bak 's/call(4)/call(44)/' "$R/a.go" && rm -f "$R/a.go.bak"
calls; J=$(mut --since-last-run --json 2>/dev/null); RC=$?
eq "after an edit of one line, the run makes mutants only in that line and in the line of the open row of the file" \
   "2|a.go|[5,7]|true|false" \
   "$(ncalls)|$(call 2 '.only | join(",")')|$(call 2 '.lines["a.go"] | tojson')|$(call 2 '.replace != null')|$(call 2 '.caller_gaps')"
eq "a second run makes no mutant and checks the caller gaps against each changed line of the file, with the real base" \
   "none|true|true|[1,2,3,4,5,6,7,8,9]" \
   "$(call 1 '.operators')|$(call 1 '.caller_gaps')|$(call 1 '.replace == null')|$(call 1 '.lines["a.go"] | tojson')"
eq "the JSON names the lines, the exit is that of the rows, and the rows of the other files stay" \
   '{"a.go":[5,7]}|10|a.go:F:STATEMENT_REMOVE#2@5,b.go:F:STATEMENT_REMOVE#1@4,c.go:F:STATEMENT_REMOVE#2@5' \
   "$(printf '%s' "$J" | jq -c '.lines')|$RC|$(rows)"
eq "the run removes its replace ref, and git outside the run sees the real base" "|a.go,b.go,c.go" \
   "$(git -C "$R" for-each-ref refs/worktree/clerk-mutants/)|$(git -C "$R" diff --merge-base base --name-only -- '*.go' | paste -sd, -)"

awk 'NR==4{print "\tcall(0)"} {print}' "$R/a.go" > "$R/a.go.new" && /bin/mv -f "$R/a.go.new" "$R/a.go"
calls; mut --since-last-run >/dev/null 2>&1
eq "a new line above a row moves the row: the run makes mutants at its new line, and the row gets the id that counts the new line" \
   "[4,6]|a.go:F:STATEMENT_REMOVE#3@6" \
   "$(call 2 '.lines["a.go"] | tojson')|$(rows | tr ',' '\n' | grep '^a.go' | paste -sd, -)"

calls; mut --id 'a.go:F:STATEMENT_REMOVE#3' >/dev/null 2>&1
sed -i.bak 's/call(5)/call(55)/' "$R/a.go" && rm -f "$R/a.go.bak"
calls; mut --since-last-run >/dev/null 2>&1
eq "a row that --id killed needs no new mutant, and its row and its kill go with the run" \
   "[9]||" \
   "$(call 2 '.lines["a.go"] | tojson')|$(rows | tr ',' '\n' | grep '^a.go' | paste -sd, -)|$(jq -r '[.killed[] | select(startswith("a.go"))] | join(",")' "$L/mutants.json")"

lines 'package a' '' 'func H() {' '	call(77)' '	call(8)' '}' > "$R/c.go"
calls; mut --since-last-run >/dev/null 2>&1
eq "a line that the fix brings back to the base gets no mutant, and its row goes" \
   "[4]|" \
   "$(call 2 '.lines["c.go"] | tojson')|$(rows | tr ',' '\n' | grep '^c.go' | paste -sd, -)"

sed -i.bak 's/call(1)/call(1) gap/' "$R/a.go" && rm -f "$R/a.go.bak"
calls; mut --since-last-run >/dev/null 2>&1; RC=$?
eq "a caller gap comes from the run with the real base, and it makes the exit 10" \
   "[5]|false|10|a.go:F:5" \
   "$(call 2 '.lines["a.go"] | tojson')|$(call 2 '.caller_gaps')|$RC|$(jq -r '[.caller_gaps[] | "\(.file):\(.function):\(.lines | join(","))"] | join(",")' "$L/mutants.json")"

lines 'package a' '' 'func D() {' '	call(9) live' '	call(10)' '}' > "$R/d.go"
calls; mut --since-last-run >/dev/null 2>&1
sed -i.bak 's/call(10)/call(11)/' "$R/d.go" && rm -f "$R/d.go.bak"
calls; mut --since-last-run >/dev/null 2>&1
eq "an untracked file gets each of its lines, in one run with the caller gaps, as before" \
   "1|d.go|[1,2,3,4,5,6]|true|true" \
   "$(ncalls)|$(call 1 '.only | join(",")')|$(call 1 '.lines["d.go"] | tojson')|$(call 1 '.replace == null')|$(call 1 '.caller_gaps')"
rm -f "$R/d.go"

mkdir -p "$R/notest"
lines 'package notest' '' 'func E() {' '	call(1)' '	call(2)' '}' > "$R/notest/e.go"
commit_all "$R" "No tests"
calls; mut --since-last-run >/dev/null 2>&1
sed -i.bak 's/call(2)/call(22)/' "$R/notest/e.go" && rm -f "$R/notest/e.go.bak"
calls; mut --since-last-run >/dev/null 2>&1
eq "a file with mutants that no test runs gets each changed line, so the count of its group stays whole" \
   "1|[1,2,3,4,5,6]|2 notest/e.go" \
   "$(ncalls)|$(call 1 '.lines["notest/e.go"] | tojson')|$(jq -r '[.no_tests[] | "\(.mutants) \(.files | join(","))"] | join(",")' "$L/mutants.json")"
rm -rf "$R"

# Git can take a marked line as unchanged when a line beside it has the same text. The run then marks the
# line that git gives as changed in its place, and a mutant there that touches no line of the branch goes.
R=$(new_repo)
lines 'package a' '' 'func I() {' '	call(3) live' '	call(1)' '}' > "$R/i.go"
commit_all "$R" "Base"
git -C "$R" tag base
open_run "$R"
L="$R/.git/clerk/runs/story"
lines 'package a' '' 'func I() {' '	call(1)' '	call(2)' '}' > "$R/i.go"
commit_all "$R" "Work"
mut() { (cd "$R" && "$CLERK" mutants --base base "$@"); }
calls; mut >/dev/null 2>&1
lines 'package a' '' 'func I() {' '	call(2)' '	call(3) live' '	call(3) live' '	call(2)' '}' > "$R/i.go"
calls; J=$(mut --since-last-run --json 2>/dev/null)
eq "when git aligns a marked line with an equal line, the run marks that line too, and drops the row of line 5, which the branch does not change" \
   "@@ -3,0 +4 @@ @@ -5 +6,2 @@|[4,5,6]|[4,5,6]|6" \
   "$(git -C "$R" diff --merge-base base --unified=0 -- i.go | grep '^@@' | cut -d' ' -f1-4 | paste -sd' ' -)|$(call 2 '.lines["i.go"] | tojson')|$(printf '%s' "$J" | jq -c '.lines["i.go"]')|$(jq -r '[.rows[] | .line] | join(",")' "$L/mutants.json")"
rm -rf "$R"

# --------------------------------------------------------------------------------
printf '\nclerk mutants accept — an accept closes its row in a later run while the line of the row stays the same\n'

accepted_repo() {  # -> a repo whose first run gave one live row, a.go:F:STATEMENT_REMOVE#2 at line 5, and accepted it
  local d
  d=$(new_repo)
  lines 'package a' > "$d/a.go"
  commit_all "$d" "Base"
  git -C "$d" tag base
  open_run "$d"
  lines 'package a' '' 'func F() {' '	call(1)' '	call(2) live' '}' > "$d/a.go"
  run "$d" mutants --base base >/dev/null 2>&1
  run "$d" mutants accept 'a.go:F:STATEMENT_REMOVE#2' 'call(2) only writes a log line' >/dev/null 2>&1
  printf '%s' "$d"
}
insert_line() {  # dir, line number, text
  awk -v n="$2" -v text="$3" 'NR==n{print text} {print}' "$1/a.go" > "$1/a.go.new" && /bin/mv -f "$1/a.go.new" "$1/a.go"
}
mut() { (cd "$R" && "$CLERK" mutants --base base "$@"); }

R=$(accepted_repo)
L="$R/.git/clerk/runs/story"
eq "the accept records the file, the function, the operator, the text of the line and the change of the row" \
   "a.go|F|STATEMENT_REMOVE|	call(2) live|call(2) live|" \
   "$(jq -r '[.file, .function, .type, .text, .original, .replacement] | join("|")' "$L/mutants-accepted.jsonl")"
insert_line "$R" 4 '	call(0)'
OUT=$(mut --since-last-run 2>/dev/null); RC=$?
eq "after a new line above the row, the row gets a new id, the run names the earlier accept that closes it, and exits 0" \
   "0|a.go:F:STATEMENT_REMOVE#3@6|  [a.go:F:STATEMENT_REMOVE#3] call(2) only writes a log line" \
   "$RC|$(rows)|$(printf '%s\n' "$OUT" | grep -F '[a.go:F:STATEMENT_REMOVE#3]')"
F=$(run "$R" finish 1 -- a.go); FRC=$?
eq "clerk finish takes the row of the new id as accepted, and no closure says that the row of the old id is gone" \
   "0|clean|accepted" \
   "$FRC|$(printf '%s' "$F" | jq -r '.mutants')|$(jq -rs 'map(.how) | join(",")' "$L/mutants-closures.jsonl")"
rm -rf "$R"

R=$(accepted_repo)
insert_line "$R" 6 '	call(3)'
calls; OUT=$(mut --since-last-run 2>/dev/null); RC=$?
eq "a later run that makes the row again under the same id names the earlier accept, and exits 0" \
   "[5,6]|0|  [a.go:F:STATEMENT_REMOVE#2] call(2) only writes a log line" \
   "$(call 2 '.lines["a.go"] | tojson')|$RC|$(printf '%s\n' "$OUT" | grep -F '[a.go:F:STATEMENT_REMOVE#2]')"
rm -rf "$R"

R=$(accepted_repo)
L="$R/.git/clerk/runs/story"
sed -i.bak 's/call(2) live/call(2, true) live/' "$R/a.go" && rm -f "$R/a.go.bak"
OUT=$(mut --since-last-run 2>/dev/null); RC=$?
eq "after an edit of the line of the row, the accept does not close the row: the run says so, and exits 10" "10|true" \
   "$RC|$(printf '%s' "$OUT" | grep -qF 'so the row is open again: a.go:F:STATEMENT_REMOVE#2' && echo true || echo false)"
F=$(run "$R" finish 1 -- a.go); FRC=$?
eq "and clerk finish refuses the task by the row" "1|a.go:F:STATEMENT_REMOVE#2" \
   "$FRC|$(printf '%s' "$F" | jq -r '[.mutants_findings[].key] | join(",")')"
rm -rf "$R"

R=$(accepted_repo)
insert_line "$R" 6 '	call(2) live'
J=$(mut --since-last-run --json 2>/dev/null); RC=$?
eq "an accept closes one row: a new row with the same line and the same change stays open" \
   "10|a.go:F:STATEMENT_REMOVE#2|a.go:F:STATEMENT_REMOVE#3" \
   "$RC|$(printf '%s' "$J" | jq -r '[.mutants[] | select(.accepted) | .id] | join(",")')|$(printf '%s' "$J" | jq -r '[.mutants[] | select(.accepted | not) | .id] | join(",")')"
rm -rf "$R"

# --------------------------------------------------------------------------------
printf '\nclerk audit — a round after another makes mutants only in the lines that changed after it\n'

R=$(new_repo)
open_run "$R"
PR=$(cd "$(mktemp -d)" && pwd -P); mkdir -p "$PR/audit-implement/prompts"
for f in scope-open scope-rules review-open review-rules finding-contract lens-semantic \
         lens-guidelines lens-tests lens-concurrency lens-performance lens-security lens-deliverables \
         precedents project-rules dedupe-open dedupe-rules dedupe-output refute-open refute-file-rule \
         refute-runtime refute-quality report-open report-rules report-tail regrade mechanical \
         mechanical-tail mutants propose kills; do printf 'FRAGMENT %s\n' "$f" > "$PR/audit-implement/prompts/$f.md"; done
cp "$BIN/../../dot-config/.config/ai/method/audit-implement/schemas.json" "$PR/audit-implement/schemas.json"
export CLERK_AUDIT_PROMPTS="$PR/audit-implement/prompts"
lines 'package a' '' 'func F() {' '	call(1)' '	call(2) live' '	call(3)' '	call(4)' '	call(5)' '}' > "$R/a.go"
commit_all "$R" "Work"
cat > "$R/scope.json" <<'JSON'
{"base":"main","head":"HEAD","summary":"adds F","files":["a.go"],"languages":["Go"],
 "by_language":[{"language":"Go","files":["a.go"]}],
 "signals":{"tests_changed":false,"concurrency":false,"performance":false},"has_code":true}
JSON
AJ="$R/.git/clerk/runs/story/audit.json"
run "$R" mutants --base main >/dev/null 2>&1
run "$R" mutants accept 'a.go:F:STATEMENT_REMOVE#2' 'call(2) only writes a log line' >/dev/null 2>&1
calls
run "$R" audit begin --base main >/dev/null 2>&1
run "$R" audit record --phase scope --results "$R/scope.json" >/dev/null 2>&1
eq "round 1 reads each changed line, and keeps the content that it read" "1|true" \
   "$(ncalls)|$(jq -r --arg h "$(git -C "$R" hash-object a.go)" '.live.scope.mutants_read["a.go"] == $h' "$AJ")"
python3 - "$AJ" "$(git -C "$R" rev-parse HEAD)" <<'PY'
import json, sys
path, sha = sys.argv[1], sys.argv[2]
aud = json.load(open(path))
aud.update(last_scope=aud["live"]["scope"], live=None, rounds=[{"n": 1, "sha": sha}])
json.dump(aud, open(path, "w"))
PY
awk 'NR==4{print "\tcall(0)"} {print}' "$R/a.go" > "$R/a.go.new" && /bin/mv -f "$R/a.go.new" "$R/a.go"
commit_all "$R" "Fix"
calls
run "$R" audit begin --base main --restart >/dev/null 2>&1
run "$R" audit record --phase scope --results "$R/scope.json" >/dev/null 2>&1
eq "round 2 makes mutants only in the new line and at the moved line of the row of round 1" \
   "2|[4,6]|a.go:F:STATEMENT_REMOVE#3@6" \
   "$(ncalls)|$(call 2 '.lines["a.go"] | tojson')|$(jq -r '[.live.scope.mutants[] | "\(.id)@\(.line)"] | join(",")' "$AJ")"
eq "the row of the moved line shows the accept made at build, under its new id" "call(2) only writes a log line" \
   "$(jq -r '.live.scope.mutants[0].accepted' "$AJ")"
eq "the kills of round 1 on the other lines stay, at the numbers of their lines now" "4,5,7,8,9" \
   "$(jq -r '[.live.scope.mutants_kills[] | .line] | sort | map(tostring) | join(",")' "$AJ")"
eq "the reason says which lines ran" "true" \
   "$(jq -r '.live.scope.mutants_reason | contains("mutants ran only on the 2 lines that changed after round 1, or that hold a row of round 1, in 1 source files")' "$AJ")"
rm -rf "$R" "$PR"

rm -rf "$MS"
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
