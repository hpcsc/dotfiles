#!/usr/bin/env bash
# Fixture-repo tests for `clerk step` and `clerk audit`. No framework: each case builds a
# throwaway git repo, runs the command, and asserts on its JSON. Run with:
# tests/clerk-step-test.sh
#
# The property under test is the one the step table claims: no step is reachable without
# the evidence of the step before it. Each row of the table gets at least one case that
# shows what holds it closed and what opens it.
set -uo pipefail
BIN="$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-local/bin"
LIB="$(cd "$BIN/../lib" && pwd)"
CLERK="$BIN/clerk"
# The dispatcher finds clerk-step on PATH; a fresh checkout has not stowed it yet.
export PATH="$BIN:$PATH"
# The worktree directory depends on this; the assertions read paths from output, but a
# deterministic run is easier to read when it fails.
unset CLAUDECODE CLAUDE_CODE_SESSION_ID
export CLERK_HARNESS=claude
# `clerk finish` reads the last `clerk mutants` run once mutants is installed, so these cases
# point it at nothing and do not depend on the machine. The mutants cases point it at a stub.
export CLERK_MUTANTS_BIN=/nonexistent/mutants
# The audit's prompts from this checkout, until the fixture prompts below replace them.
# Without it clerk reads ~/.config/ai/method, which a CI runner does not have.
export CLERK_AUDIT_PROMPTS="$BIN/../../dot-config/.config/ai/method/audit-implement/prompts"
# The runner cases need two agents at once. Left to the machine, a runner with three
# cores runs one, and the cases fail for the machine rather than for the code.
export CLERK_WORKERS=4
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

# A receipt now needs its evidence file, and the file must not sit in the repo or the
# tree it describes goes dirty. These build a throwaway green log outside it; the cases
# that assert receipt semantics build their own output instead.
receipt_ok() {
  local d=$1 cmd=${2:-"go test ./..."} f
  f=$(mktemp); printf 'ok  \tt/a\t0.1s\nclerk_exit=0\n' > "$f"
  run "$d" receipt --command "$cmd" --passed --output-file "$f"; local rc=$?
  rm -f "$f"; return $rc
}
receipt_failed() {
  local d=$1 cmd=${2:-"go test ./..."} f
  f=$(mktemp); printf 'FAIL\tt/a\t0.1s\nclerk_exit=1\n' > "$f"
  run "$d" receipt --command "$cmd" --failed --output-file "$f"; local rc=$?
  rm -f "$f"; return $rc
}
# Exit code of a command whose output is not wanted.
rc() { run "$@" >/dev/null 2>&1; printf '%s' $?; }
field() { jq -r "$1"; }

# A two-task breakdown whose task record takes extra per-task fields as a JSON object.
seed() {  # repo slug t1-extra t2-extra
  local repo=$1 slug=$2 x1=${3:-{\}} x2=${4:-{\}}
  mkdir -p "$repo/tasks"
  printf '# %s\n\n## Tasks\n\n### Task 1: One\n- [ ] a\n\n### Task 2: Two\n- [ ] b\n' "$slug" > "$repo/tasks/$slug.md"
  jq -n --arg s "$slug" --argjson x1 "$x1" --argjson x2 "$x2" \
    '{story: $s, tasks_file: ("tasks/" + $s + ".md"), tasks: [
       ({n: 1, title: "One", language: "Go", depends_on: [], affected_files: ["a.go"], done: false} + $x1),
       ({n: 2, title: "Two", language: "Go", depends_on: [1], affected_files: ["b.go"], done: false} + $x2)]}' \
    > "$repo/tasks/$slug.json"
}
commit_all() { git -C "$1" add -A && git -C "$1" commit -qm "$2"; }
# Walk a run to the point where every task is done and committed.
build_tasks() {  # dir
  printf 'a\n' > "$1/a.go"; run "$1" finish 1 -- a.go >/dev/null; commit_all "$1" "Task 1"
  printf 'b\n' > "$1/b.go"; run "$1" finish 2 -- b.go >/dev/null; commit_all "$1" "Task 2"
}

# --------------------------------------------------------------------------------
printf '\nstart — a run is opened with the request, once\n'

R=$(new_repo)
eq "a fresh repo has no run, and step says so" "start|null" \
   "$(run "$R" step | jq -r '[.step, (.run|tostring)] | join("|")')"
eq "and exits 0 — asking what to do is never an error" "0" "$(rc "$R" step)"
eq "--start without a request is a usage error" "2" "$(rc "$R" step start w1)"
eq "the default branch is not a slug" "2" "$(rc "$R" step start main --request x)"
eq "a name git would refuse is refused" "2" "$(rc "$R" step start 'bad name' --request x)"
S=$(run "$R" step start w1 --request "Add a widget --gears")
eq "--start opens the run" "true|w1" "$(printf '%s' "$S" | jq -r '[(.started|tostring), .run] | join("|")')"
eq "and returns the first step under next" "ground" "$(printf '%s' "$S" | jq -r '.next.step')"
eq "with how to call the commands it names, so no round trip is spent on --help" "true" \
   "$(printf '%s' "$S" | jq -r '.next.usage.guidelines | contains("--caller") | tostring')"
eq "and only where the step's text is printed, not on every later call" "false" \
   "$(run "$R" step | jq -r 'has("usage")')"
# Every command, not only the ones a step names: `clerk step` reads the USAGE block out of
# each --help it needs, so a command that answers in another shape answers with nothing.
CMDS="audit decide design feature finish fixup guidelines isolate land learn lint prepare receipt runs stats status step story tree verify watch"
HELPED=0; MISSING=""
for c in $CMDS; do
  if "$CLERK" $c --help 2>/dev/null | grep -q '^USAGE'; then
    HELPED=$((HELPED + 1))
  else
    MISSING="$MISSING $c"
  fi
done
eq "every command answers --help with a USAGE block" "$(printf '%s' "$CMDS" | wc -w | tr -d ' ')" "$HELPED"
eq "and none answers in another shape" "" "$MISSING"
eq "the ledger lives under the common git dir" "$R/.git/clerk/runs/w1" "$(printf '%s' "$S" | field .ledger)"
eq "the request is kept verbatim" "Add a widget --gears" "$(jq -r .request "$R/.git/clerk/runs/w1/run.json")"
eq "and the commit the run starts from" "$(git -C "$R" rev-parse HEAD)" "$(jq -r .start_commit "$R/.git/clerk/runs/w1/run.json")"
eq "a second --start on an open run is refused" "3" "$(rc "$R" step start w1 --request again)"
eq "and names the run it would have clobbered" "w1" \
   "$(run "$R" step start w1 --request again 2>/dev/null | field .run.slug)"
eq "the first step is ground" "ground" "$(run "$R" step | field .step)"
eq "and its facts are clerk prepare, with the request's flags applied" "true|request" \
   "$(run "$R" step | jq -r '[(.facts.flags.gears|tostring), .facts.flag_sources.gears] | join("|")')"
eq "a bare prepare inside the run reads the request from the ledger itself" "ledger|true" \
   "$(run "$R" prepare | jq -r '[.request_source, (.flags.gears|tostring)] | join("|")')"
eq "and one typed on the command line still outranks it" "argument|false" \
   "$(run "$R" prepare --request "no --no-gears" | jq -r '[.request_source, (.flags.gears|tostring)] | join("|")')"
eq "facts carry what the caller reads, not what clerk keeps for itself" "true|true|false|false|false" \
   "$(run "$R" step | jq -r '[(.facts | has("build_tree")), (.facts | has("commit_skill")), (.facts | has("receipt")), (.facts | has("worktrees")), (.facts | has("runs_open"))] | map(tostring) | join("|")')"
eq "without a method step file the instructions say so and defer to done_by" "true|true" \
   "$(CLERK_METHOD_DIR="$R/no-method" run "$R" step --full | jq -r '[(.instructions | contains("no method text")), (.done_by | contains("clerk guidelines"))] | map(tostring) | join("|")')"

# --------------------------------------------------------------------------------
printf '\nground — the guidelines are recorded as read; a dirty tree stops the run\n'

printf 'loose\n' > "$R/loose.txt"
G=$(run "$R" step)
eq "a dirty tree at ground is blocked, not skipped" "ground|true|true" \
   "$(printf '%s' "$G" | jq -r '[.step, (.blocked|tostring), (.stop|tostring)] | join("|")')"
rm "$R/loose.txt"
eq "step done takes no ground: a guidelines run closes it" "2" "$(rc "$R" step done ground --caller ui)"
eq "a guidelines run with no caller pattern does not close it" "ground" \
   "$(run "$R" guidelines >/dev/null; run "$R" step | field .step)"
eq "a guidelines run that names a caller pattern closes it, and the run moves to isolate" "isolate|worktree" \
   "$(run "$R" guidelines --caller ui --only >/dev/null; run "$R" step | jq -r '[.step, .action] | join("|")')"

# --------------------------------------------------------------------------------
printf '\nisolate — the run gets a branch of its own, and step follows it there\n'

I=$(run "$R" step)
eq "with in_place off the action is a worktree, named with the slug" "worktree|true" \
   "$(printf '%s' "$I" | jq -r '[.action, (.done_by | contains("clerk isolate w1") | tostring)] | join("|")')"
WT=$(run "$R" isolate w1 --worktree | field .path)
I=$(run "$R" step)
eq "once the worktree exists, step from the main checkout says enter it" "enter|$WT" \
   "$(printf '%s' "$I" | jq -r '[.action, .path] | join("|")')"
eq "inside the worktree the run is found by its branch" "w1|decompose" \
   "$(run "$WT" step | jq -r '[.run, .step] | join("|")')"
eq "--status reports isolate as a worktree" "true|worktree" \
   "$(run "$WT" step status | jq -r '.rows[] | select(.step == "isolate") | [(.done|tostring), .mode] | join("|")')"

# Two open runs from the main checkout is an ambiguity to name, not a guess.
run "$R" step start w2 --request "Second" >/dev/null
eq "two open runs from the default branch is refused" "3" "$(rc "$R" step)"
eq "and both are listed" "w1 w2" "$(run "$R" step 2>/dev/null | jq -r '[.open_runs[].slug] | join(" ")')"
eq "--run names the one meant" "w2" "$(run "$R" step --run w2 | field .run)"
eq "a feature branch with no run of its own is a fresh start, with the open runs listed" "start|2" \
   "$(git -C "$R" checkout -q -b stray && run "$R" step | jq -r '[.step, (.open_runs|length|tostring)] | join("|")'; git -C "$R" checkout -q main)"
run "$R" step rm w2 >/dev/null
eq "--rm removes a ledger" "false" "$([ -d "$R/.git/clerk/runs/w2" ] && echo true || echo false)"

RI=$(new_repo)
mkdir -p "$RI/tasks" && printf '{"in_place": true}\n' > "$RI/tasks/clerk.json" && commit_all "$RI" "Config"
run "$RI" step start ip --request "In place" >/dev/null
run "$RI" guidelines --caller inbound --only >/dev/null
eq "with in_place on the action is a branch" "branch" "$(run "$RI" step | field .action)"
run "$RI" isolate ip --in-place >/dev/null
eq "on that branch isolate is done in place" "true|in-place|false" \
   "$(run "$RI" step status | jq -r '.rows[] | select(.step == "isolate") | [(.done|tostring), .mode, (.fallback|tostring)] | join("|")')"

# --------------------------------------------------------------------------------
printf '\nplan — a breakdown is bound, and its assessments are linted before it counts\n'

eq "--done decompose needs --tasks-file" "2" "$(rc "$WT" step done decompose)"
mkdir -p "$WT/tasks" && printf '### Task 1: Only\n' > "$WT/tasks/w1.md"
eq "a breakdown without a task record is refused" "1" "$(rc "$WT" step done decompose --tasks-file tasks/w1.md)"
eq "and says what recovers one" "true" \
   "$(run "$WT" step done decompose --tasks-file tasks/w1.md 2>/dev/null | jq -r '.reason | contains("tasks/<story>.json")')"
seed "$WT" w1 '{"certainty": "high", "blast_radius": "low", "patterns_to_follow": []}'
eq "a high certainty with no precedent is refused by the lint" "1" "$(rc "$WT" step done decompose --tasks-file tasks/w1.md)"
eq "with the findings in the reply" "1" \
   "$(run "$WT" step done decompose --tasks-file tasks/w1.md 2>/dev/null | jq -r '.findings | length')"
eq "and the run stays at decompose" "decompose" "$(run "$WT" step | field .step)"
seed "$WT" w1 '{"certainty": "low", "blast_radius": "low"}' '{"certainty": "high", "blast_radius": "high", "patterns_to_follow": ["task:1"]}'
B=$(run "$WT" step done decompose --tasks-file tasks/w1.md)
eq "--done decompose returns the first task under next — here pausing for its tests" "pause|1" \
   "$(printf '%s' "$B" | jq -r '[.next.step, (.next.n|tostring)] | join("|")')"
eq "a clean task record binds" "true|2" "$(printf '%s' "$B" | jq -r '[(.bound|tostring), (.breakdown|length|tostring)] | join("|")')"
eq "and the reply is the plan table, certainty and blast radius included" "1:low/low 2:high/high" \
   "$(printf '%s' "$B" | jq -r '[.breakdown[] | "\(.n):\(.certainty)/\(.blast_radius)"] | join(" ")')"
eq "the bound path is absolute" "$WT/tasks/w1.md" "$(jq -r .breakdown.tasks_file "$R/.git/clerk/runs/w1/run.json")"
eq "--status shows decompose done" "true" "$(run "$WT" step status | jq -r '.rows[] | select(.step == "decompose") | .done')"

# The lint is re-run when the task record changes under the binding.
jq '.tasks[1].patterns_to_follow = []' "$WT/tasks/w1.json" > "$WT/tasks/w1.tmp" && /bin/mv -f "$WT/tasks/w1.tmp" "$WT/tasks/w1.json"
eq "a task record edited into a finding reopens decompose" "decompose|1" \
   "$(run "$WT" step | jq -r '[.step, (.findings|length|tostring)] | join("|")')"
jq '.tasks[1].patterns_to_follow = ["task:1"]' "$WT/tasks/w1.json" > "$WT/tasks/w1.tmp" && /bin/mv -f "$WT/tasks/w1.tmp" "$WT/tasks/w1.json"
commit_all "$WT" "Breakdown"


RP=$(new_repo)
mkdir -p "$RP/tasks" && printf '{"in_place": true}\n' > "$RP/tasks/clerk.json" && commit_all "$RP" "Config"
run "$RP" step start rp --request "Plain" >/dev/null; run "$RP" guidelines --caller ui --only >/dev/null; run "$RP" isolate rp --in-place >/dev/null
seed "$RP" rp
run "$RP" step done decompose --tasks-file tasks/rp.md >/dev/null
eq "a bound breakdown with a clean task record opens the build" "build" "$(run "$RP" step | field .step)"

# --------------------------------------------------------------------------------
printf '\ntask — the first unblocked task, until none is open; gears pauses a hard one after its tests\n'

# w1 has --gears in its request and task 1 is low certainty.
T=$(run "$WT" step)
eq "a gears run pauses a low-certainty task before any code" "pause|1|true" \
   "$(printf '%s' "$T" | jq -r '[.step, (.n|tostring), (.stop|tostring)] | join("|")')"
eq "--done pause needs the task number" "2" "$(rc "$WT" step done pause)"
run "$WT" step done pause 1 >/dev/null
T=$(run "$WT" step)
eq "shown, the same task is the step, and it says it paused" "build|1|true" \
   "$(printf '%s' "$T" | jq -r '[.step, (.n|tostring), (.pause_after_tests|tostring)] | join("|")')"
eq "with progress and its assessment on the task object" "0/2|low|low" \
   "$(printf '%s' "$T" | jq -r '[(.progress.done|tostring) + "/" + (.progress.total|tostring), .certainty, .blast_radius] | join("|")')"
eq "task 2 is blocked behind 1" "1" "$(printf '%s' "$T" | field .progress.blocked)"
printf 'a\n' > "$WT/a.go"
eq "a dirty tree mid-task is the task in flight, not a block" "build|true|false" \
   "$(run "$WT" step | jq -r '[.step, (.tree_dirty|tostring), (.blocked|tostring)] | join("|")')"
F=$(run "$WT" finish 1 -- a.go); commit_all "$WT" "Task 1"
eq "finish returns the step after the commit as after_commit — task 2, pausing for its tests" "pause|2" \
   "$(printf '%s' "$F" | jq -r '[.after_commit.step, (.after_commit.n|tostring)] | join("|")')"
T=$(run "$WT" step)
eq "once 1 is done and committed, 2 is next — and a high-blast task pauses too" "pause|2" \
   "$(printf '%s' "$T" | jq -r '[.step, (.n|tostring)] | join("|")')"
run "$WT" step done pause 2 >/dev/null
printf 'b\n' > "$WT/b.go"; F=$(run "$WT" finish 2 -- b.go); commit_all "$WT" "Task 2"
eq "the last finish hands over the suite" "suite" "$(printf '%s' "$F" | jq -r '.after_commit.step')"
eq "every task done moves the run to suite" "suite" "$(run "$WT" step | field .step)"

# Without gears the assessments are reported and nothing pauses.
eq "a run without gears never pauses, and says when a task was not assessed" "build|false|true" \
   "$(run "$RP" step | jq -r '[.step, (.pause_after_tests|tostring), (.unassessed|tostring)] | join("|")')"

RC=$(new_repo)
run "$RC" step start cyc --request "Cycle" >/dev/null; run "$RC" guidelines --caller ui --only >/dev/null
git -C "$RC" checkout -q -b cyc
seed "$RC" cyc '{"depends_on": [2]}'
run "$RC" step done decompose --tasks-file tasks/cyc.md >/dev/null
eq "a dependency cycle is a block with a reason, not a silent stall" "build|true" \
   "$(run "$RC" step | jq -r '[.step, (.blocked|tostring)] | join("|")')"

# --------------------------------------------------------------------------------
printf '\nsuite — the receipt must be green at this code tree; a tasks/-only commit keeps it\n'

eq "no receipt: suite, with the reason" "suite|no suite receipt recorded" \
   "$(run "$WT" step | jq -r '[.step, .why_not_done] | join("|")')"
receipt_failed "$WT" "go test ./..." >/dev/null
eq "a failed receipt does not open it" "true" "$(run "$WT" step | jq -r '.why_not_done | contains("failed")')"
receipt_ok "$WT" "go test ./..." >/dev/null
eq "a green receipt at HEAD moves to audit" "audit" "$(run "$WT" step | field .step)"
printf '\nnotes\n' >> "$WT/tasks/w1.md"; commit_all "$WT" "Breakdown notes"
eq "a commit touching only tasks/ leaves the receipt fresh" "audit" "$(run "$WT" step | field .step)"
eq "step's code tree is the one clerk prepare reports" \
   "$(run "$WT" prepare | field .code_tree)" "$(run "$WT" step | field .code_tree)"
# A file in a language clerk does not extract symbols from: the check says so rather
# than passing over it, and that is residue a reader has to settle.
mkdir -p "$WT/web" && printf 'export function widget() {}\n' > "$WT/web/widget.js"
printf 'c\n' > "$WT/c.go"; commit_all "$WT" "Code after the suite"
eq "a commit touching code sends the run back to suite" "suite|true" \
   "$(run "$WT" step | jq -r '[.step, (.why_not_done | contains("code changed") | tostring)] | join("|")')"
receipt_ok "$WT" "go test ./..." >/dev/null

# --------------------------------------------------------------------------------
printf '\naudit — rounds are recorded against a fresh receipt and a clean tree; acceptance is asserted\n'

A=$(run "$WT" step)
eq "the audit step hands over the request verbatim" "Add a widget --gears" "$(printf '%s' "$A" | field .request)"
eq "and the base ref the work started from" "$(git -C "$WT" merge-base HEAD main)" "$(printf '%s' "$A" | field .base)"
# Saved as the runner's whole reply, report inside, which is what a run that keeps the
# reply it was handed passes on; the report is read out of it.
REP=$(mktemp); printf '{"ran": true, "round": 1, "phases": [], "report": {"findings": [1, 2], "refuted": [3], "coverage_gaps": ["documentation and fixtures were reviewed by nobody"], "lenses": ["semantic:Go"]}}' > "$REP"
BADREP=$(mktemp); printf '{"ran": true, "phases": [], "progress": "x"}' > "$BADREP"
eq "a round needs a report" "2" "$(rc "$WT" audit round)"
printf 'x\n' > "$WT/probe.txt"
eq "a round on a dirty tree is refused — a verifier's residue is not the branch" "3" "$(rc "$WT" audit round --report "$REP")"
rm "$WT/probe.txt"
printf 'd\n' > "$WT/d.go"; commit_all "$WT" "More code"
eq "a round on a stale receipt is refused — the suite comes first" "3" "$(rc "$WT" audit round --report "$REP")"
receipt_ok "$WT" "go test ./..." >/dev/null
eq "accepting with no round recorded is refused" "3" "$(rc "$WT" audit accept)"
eq "a final pass before any round is refused: it reads the branch after the last round" "3" \
   "$(rc "$WT" audit begin --final --base main)"
run "$WT" audit begin --base main --rounds 1 >/dev/null 2>&1
eq "a file with no findings in it, top level or under report, is not a report and is refused" "2" \
   "$(rc "$WT" audit round --report "$BADREP")"
eq "saying what it did find in the file" "1" \
   "$(run "$WT" audit round --report "$BADREP" 2>&1 >/dev/null | grep -c 'it has: phases, progress, ran' | tr -d ' ')"
RD=$(run "$WT" audit round --report "$REP")
eq "a round records its counts against the code tree" "true|1|2|1|1" \
   "$(printf '%s' "$RD" | jq -r '[(.recorded|tostring), (.round.n|tostring), (.round.findings|tostring), (.round.refuted|tostring), (.round.coverage_gaps|tostring)] | join("|")')"
eq "and carries the incidents of its running, even when there were none" "[]" \
   "$(printf '%s' "$RD" | jq -c '.round.incidents')"
eq "a round whose scope never reached mutants records no mutants work" "null" \
   "$(printf '%s' "$RD" | jq -c '.round.mutants')"
eq "and hands back a summary the reader can be shown as it is" "true" \
   "$(printf '%s' "$RD" | jq -r '.summary | startswith("round 1 · ") and contains("findings 2") and contains("gaps 1")')"
eq "a second round past the plan is refused" "3" "$(rc "$WT" audit round --report "$REP")"
# What mutants did in the round lives in the live round until the round is recorded.
AJR="$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir)/clerk/runs/w1/audit.json"
jq '.live = {"round": 2, "phase": "report",
             "scope": {"mutants_ran": true, "mutants_reason": null, "mutants_complete": true, "mutants_seconds": 197,
                       "mutants": [{"id": "a", "type": "BRANCH_IF", "status": "LIVED"},
                                   {"id": "b", "type": "STATEMENT_REMOVE", "status": "NOT COVERED"}],
                       "mutants_no_tests": [{"detail": "package x has no test files", "mutants": 19}],
                       "caller_gaps": [{"file": "b.go", "function": "B", "lines": [3], "callers": ["app"]}]},
             "clerk_settled": {"tried": 4, "refuted": 1, "stood": 2, "seconds": 21}}' "$AJR" > "$AJR.new" && /bin/mv -f "$AJR.new" "$AJR"
REP2=$(mktemp); printf '{"findings":[{"id":"f1","severity":"high","nature":"runtime","file":"a.go","line":3,"claim":"boom","confidence":"high","lens":"semantic:Go","mutant_id":"a.go:F:BRANCH_IF#1"},{"id":"f2","severity":"low","nature":"convention","file":"b.go","claim":"meh","confidence":"low","lens":"guidelines:Go"}],"coverage_gaps":["fixtures and documentation reviewed by nobody"],"summary":"s"}' > "$REP2"
RD2=$(run "$WT" audit round --report "$REP2" --replan 2)
eq "--replan lets it through, on purpose" "2" "$(printf '%s' "$RD2" | field .round.n)"
eq "the round keeps what mutants did: its time, rows by status, groups and caller gaps" \
   "true|true|197|1|1|19|1" \
   "$(printf '%s' "$RD2" | jq -r '.round.mutants | [.ran, .complete, .seconds, .rows.LIVED, .rows["NOT COVERED"], .no_tests, .caller_gaps] | map(tostring) | join("|")')"
eq "and what the settled claims came to" "4|2|1|21" \
   "$(printf '%s' "$RD2" | jq -r '.round.mutants | [.settled.tried, .settled.stood, .settled.refuted, .settled.seconds] | map(tostring) | join("|")')"
eq "the summary lists each finding by severity, with its nature and where it is" "true" \
   "$(printf '%s' "$RD2" | jq -r '.summary | contains("findings 2 (1 high, 1 low)") and contains("high    runtime     a.go:3  f1") and contains("(1 repeated)")')"
eq "and the round keeps those findings, minus the prose, for a later reader" "f1,f2" \
   "$(printf '%s' "$RD2" | jq -r '[.round.findings_list[].id] | join(",")')"
eq "with the mutant row that each finding names, so a later reader can count the findings that mutants gave" \
   "a.go:F:BRANCH_IF#1,null" \
   "$(printf '%s' "$RD2" | jq -r '[.round.findings_list[].mutant_id | tostring] | join(",")')"
eq "a round says whether it earns another: not when all it upheld were counts" "false" \
   "$(printf '%s' "$RD" | jq -r '.another_round.earned | tostring')"
eq "and yes when it upheld a high finding, naming it, in the summary too" "true|f1|true" \
   "$(printf '%s' "$RD2" | jq -r '[(.another_round.earned|tostring), (.another_round.by|join(",")), (.summary | contains("another round: earned by f1") | tostring)] | join("|")')"
eq "status shows both rounds" "2|2" "$(run "$WT" audit status | jq -r '[(.rounds_planned|tostring), (.rounds|length|tostring)] | join("|")')"
# The plan is a first design: a finding that conflicts with it wins, and the run records
# the decision for the person to review after the run.
eq "decide refuses a finding that no recorded round has" "3" \
   "$(rc "$WT" audit decide --finding nope --plan "a field on the event" --chosen "no field")"
eq "decide needs both what the plan chose and what the code does now" "2" \
   "$(rc "$WT" audit decide --finding f1 --plan "a field on the event")"
D=$(run "$WT" audit decide --finding f1 --plan "a VerificationID field on the drafted event" --chosen "a field")
eq "decide records the decision against the plan, with the round and the file of the finding" "true|2|a.go" \
   "$(printf '%s' "$D" | jq -r '[(.decided|tostring), (.decision.round|tostring), .decision.file] | join("|")')"
run "$WT" audit decide --finding f1 --plan "a VerificationID field on the drafted event" \
  --chosen "the drafted event stores the reply identity" >/dev/null
eq "a later decision on the same finding replaces the earlier one" "1|the drafted event stores the reply identity" \
   "$(run "$WT" audit status | jq -r '[(.plan_decisions | length | tostring), .plan_decisions[0].chosen] | join("|")')"
# The guidelines and design lenses are not in a round. They run once, in a final pass after
# the last round, and accept asks for that pass when the scope has a guidelines lens.
GOSCOPE=$(mktemp); printf '{"base":"main","head":"HEAD","summary":"s","files":["a.go"],"languages":["Go"],"by_language":[{"language":"Go","files":["a.go"]}],"signals":{"design":false,"design_reason":"the change adds no exported name"}}' > "$GOSCOPE"
jq --slurpfile s "$GOSCOPE" '.last_scope = $s[0]' "$AJR" > "$AJR.new" && /bin/mv -f "$AJR.new" "$AJR"
eq "accept asks for the final pass when none follows the last round" "3|true" \
   "$(rc "$WT" audit accept)|$(run "$WT" audit accept 2>&1 | jq -Rsr 'contains("clerk audit run --final") | tostring')"
F=$(run "$WT" audit begin --final --base main)
eq "the final pass opens on the scope phase, named apart from the rounds" "true|final|scope" \
   "$(printf '%s' "$F" | jq -r '[(.began|tostring), (.round|tostring), .next.phase] | join("|")')"
N=$(run "$WT" audit record --phase scope --results "$GOSCOPE")
eq "it spawns the guidelines lens of each language, and no lens of a round" "review|review:guidelines:Go" \
   "$(printf '%s' "$N" | jq -r '[.next.phase, ([.next.spawn[].id] | join(","))] | join("|")')"
eq "and names the design lens that the change does not need" "true" \
   "$(printf '%s' "$N" | jq -r '[.next.held_back[] | select(startswith("design"))] | length == 1 | tostring')"
FREV=$(mktemp); printf '[{"lens":"guidelines:Go","verdict":"pass","findings":[],"note":null}]' > "$FREV"
FREP=$(mktemp); printf '{"findings":[{"id":"n1","severity":"low","nature":"quality","file":"a.go","claim":"one concept has two words","lens":"guidelines:Go"}],"coverage_gaps":[],"summary":"one name"}' > "$FREP"
run "$WT" audit record --phase review --results "$FREV" >/dev/null
run "$WT" audit record --phase report --results "$FREP" >/dev/null
FR=$(run "$WT" audit round --report "$FREP")
eq "audit round records the final pass apart from the rounds, with its own summary" "true|true|2|true" \
   "$(printf '%s' "$FR" | jq -r '[(.recorded|tostring), (.final.final|tostring)] | join("|")')|$(run "$WT" audit status | jq -r '.rounds|length')|$(printf '%s' "$FR" | jq -r '.summary | startswith("final pass · ") | tostring')"
eq "a finding of the final pass can be decided against the plan too" "final" \
   "$(run "$WT" audit decide --finding n1 --plan "the plan named it Ledger" --chosen "Sections" | jq -r '.decision.round')"
A=$(run "$WT" audit accept)
eq "accept lists each decision against the plan in its summary, for the person to review" "true" \
   "$(printf '%s' "$A" | jq -r '.summary | contains("decided against the plan: 2") and contains("f1 (round 2) — plan: a VerificationID field on the drafted event · now: the drafted event stores the reply identity") and contains("n1 (final pass) — plan: the plan named it Ledger · now: Sections")')"
eq "accept records the acceptance" "true|2" "$(printf '%s' "$A" | jq -r '[(.accepted|tostring), (.rounds|tostring)] | join("|")')"
eq "and sums the audit up for the reader: rounds, findings per round, the final pass, incidents" "true" \
   "$(printf '%s' "$A" | jq -r '.summary | startswith("audit accepted · 2 round(s)") and contains("findings 2 / 2 · final pass 1") and contains("0 incident(s)")')"
eq "and returns the step that follows under next" "match-request" "$(printf '%s' "$A" | jq -r '.next.step')"
eq "and the run moves to match-request" "match-request" "$(run "$WT" step | field .step)"
printf 'e\n' > "$WT/e.go"; commit_all "$WT" "Fix after acceptance"
receipt_ok "$WT" "go test ./..." >/dev/null
eq "code changed after acceptance reopens the audit" "audit|true" \
   "$(run "$WT" step | jq -r '[.step, (.why_not_done | contains("earlier code tree") | tostring)] | join("|")')"
eq "accept with no round at this tree needs --early and a reason" "3" "$(rc "$WT" audit accept)"
eq "given one, it is recorded" "trivial fix" "$(run "$WT" audit accept --early "trivial fix" | field .early)"
/bin/cp -f "$AJR" "$AJR.keep"
jq '.rounds[-1].findings_list |= map(.severity = "low")' "$AJR" > "$AJR.new" && /bin/mv -f "$AJR.new" "$AJR"
A=$(run "$WT" audit accept)
eq "after a last round that earns no other round, accept takes the fixes of that round with no --early" "true|null" \
   "$(printf '%s' "$A" | jq -r '[(.accepted|tostring), (.early|tostring)] | join("|")')"
/bin/mv -f "$AJR.keep" "$AJR"

# No round reads a fix made after the last one, so accept reads the last clerk mutants instead.
MK=$(cd "$(mktemp -d)" && pwd -P)
cat > "$MK/mutants" <<'EOF'
#!/usr/bin/env bash
dir=$(dirname "$0")
if [ "$2" = --help ]; then printf -- '--caller-gaps --proposals --proposals-anywhere\n'; exit 0; fi
prev=""; for a in "$@"; do [ "$prev" = --json ] && cp "$dir/report" "$a"; prev=$a; done
exit "$(cat "$dir/exit")"
EOF
chmod +x "$MK/mutants"
printf '{"base":"main","mutants":[{"id":"f.go:F:BRANCH_IF#1","file":"f.go","line":1,"status":"LIVED","operator":"BRANCH_IF","original":"{ f() }","replacement":"{}"}],"callerGaps":[]}\n' > "$MK/lived.json"
mstub_k() { printf '%s' "$1" > "$MK/exit"; cp "$2" "$MK/report"; }
printf 'f\n' > "$WT/f.go"; commit_all "$WT" "Fix after the last round"
receipt_ok "$WT" "go test ./..." >/dev/null
A=$(CLERK_MUTANTS_BIN="$MK/mutants" run "$WT" audit accept --early "a small fix")
eq "a Go file that a fix after the last round changed, and that no clerk mutants run read, holds the acceptance" \
   "false|e.go,f.go|NOT READ BY A RUN|true" \
   "$(printf '%s' "$A" | jq -r '[(.accepted|tostring), ([.mutants_findings[].file] | join(",")), .mutants_findings[0].status, (.reason | contains("run clerk mutants --base")|tostring)] | join("|")')"
# The plugin alone, not through clerk: the cases of clerk stats below count the logged runs of this run.
mut_k() { (cd "$WT" && CLERK_MUTANTS_BIN="$MK/mutants" "$BIN/clerk-mutants" "$@"); }
mstub_k 10 "$MK/lived.json"; mut_k --base main >/dev/null 2>&1
A=$(CLERK_MUTANTS_BIN="$MK/mutants" run "$WT" audit accept --early "a small fix")
eq "after a run reads it, a row left open in such a file holds it, by its key" "false|f.go:F:BRANCH_IF#1|LIVED" \
   "$(printf '%s' "$A" | jq -r '[(.accepted|tostring), .mutants_findings[0].key, .mutants_findings[0].status] | join("|")')"
mut_k accept 'f.go:F:BRANCH_IF#1' 'the branch only logs' >/dev/null
eq "and with the row closed, the audit is accepted" "true" \
   "$(CLERK_MUTANTS_BIN="$MK/mutants" run "$WT" audit accept --early "a small fix" | field .accepted)"
# Runs in worktrees land one after another, so a run rebases onto a default branch that the
# land of another run moved. The files of that land are not changes of this run.
WTHEAD=$(git -C "$WT" rev-parse HEAD)
printf 'package g\n' > "$R/g.go"; git -C "$R" add g.go && git -C "$R" commit -qm "Another run lands g.go"
git -C "$WT" rebase -q main
receipt_ok "$WT" "go test ./..." >/dev/null
A=$(CLERK_MUTANTS_BIN="$MK/mutants" run "$WT" audit accept --early "a rebase")
eq "a Go file that came from the default branch through a rebase does not hold the acceptance" "true|" \
   "$(printf '%s' "$A" | jq -r '[(.accepted|tostring), ([.mutants_findings[]?.file] | join(","))] | join("|")')"
git -C "$WT" reset -q --hard "$WTHEAD"; git -C "$R" reset -q --hard HEAD~1
receipt_ok "$WT" "go test ./..." >/dev/null
CLERK_MUTANTS_BIN="$MK/mutants" run "$WT" audit accept --early "a small fix" >/dev/null
rm -rf "$MK"

# --------------------------------------------------------------------------------
# --------------------------------------------------------------------------------
printf '\nthe verbs — positional, the way clerk audit and clerk story spell theirs\n'

RV=$(new_repo)
eq "start opens the run" "true" "$(run "$RV" step start v1 --request "Add a widget" | field .started)"
eq "and hands over the first step" "ground" "$(run "$RV" step start v2 --request "x" >/dev/null 2>&1; run "$RV" step --run v1 | field .step)"
eq "status is read-only and lists every row" "10" "$(run "$RV" step --run v1 status | jq -r '.rows | length')"
# A caller should not have to remember whether the modifier comes before or after the verb.
eq "the verb reads the same either side of a modifier" "ground|ground" \
   "$(printf '%s|%s' "$(run "$RV" step --run v1 status | field .current)" \
                     "$(run "$RV" step status --run v1 | field .current)")"
eq "done takes the step id positionally, and its own flags stay its own" "TestWidget" \
   "$(run "$RV" step --run v1 done match-request --guarded-by TestWidget | field .guarded_by)"
eq "an unknown verb names the four rather than guessing" "2" "$(rc "$RV" step bogus)"
eq "and done with no step names the six" "2" "$(rc "$RV" step done)"
# The flag spelling is gone, and gone loudly: a silently ignored --done would report a
# step as asserted that never was.
eq "the old flag spelling is refused, not ignored" "2" "$(rc "$RV" step --done learn --none)"
eq "a request that is itself a verb word is still the request" "status" \
   "$(run "$RV" step start v3 --request "status" | field .request)"
eq "rm abandons a run" "v3" "$(run "$RV" step rm v3 | field .removed)"

printf '\nmatch-request — the request is re-read against the branch, and the reading is asserted\n'

V=$(run "$WT" step)
eq "match-request hands over the request and the log" "Add a widget --gears|true" \
   "$(printf '%s' "$V" | jq -r '[.request, ((.log|length) > 3 | tostring)] | join("|")')"
eq "and the three questions, with the diff of the fixes since the last audit round" "3|true" \
   "$(printf '%s' "$V" | jq -r '[(.questions | length | tostring), (.fixes_since_last_round | startswith("git diff ") | tostring)] | join("|")')"
# Residue for the section below, seeded before the step that closes match-request: a
# `--done` computes the next row too, and a clean verify-run caches its pass.
WTREC="$(git -C "$WT" rev-parse --absolute-git-dir)/clerk/tasks/w1"
jq '.files = ["a.go", "b.go"]' "$WTREC/2.json" > "$WTREC/2.tmp" && /bin/mv -f "$WTREC/2.tmp" "$WTREC/2.json"

eq "the reading is refused with no test that guards the headline, and with both answers at once" "2|2|match-request" \
   "$(run "$WT" step done match-request >/dev/null 2>&1; printf '%s|' $?; run "$WT" step done match-request --guarded-by t --no-guard w >/dev/null 2>&1; printf '%s|' $?; run "$WT" step | field .step)"
eq "and the refusal names both ways to close it" "true|true" \
   "$(run "$WT" step done match-request 2>&1 | jq -Rsr '[contains("--guarded-by"), contains("--no-guard")] | map(tostring) | join("|")')"
run "$WT" step done match-request --guarded-by "widget_test.go: TestWidget/renders the title" >/dev/null
eq "asserted with its guard, the run moves on, and the run keeps the guard" "verify-run|widget_test.go: TestWidget/renders the title" \
   "$(run "$WT" step | field .step)|$(jq -r '.match_request.guarded_by' "$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir)/clerk/runs/w1/run.json")"

# A tasks/-only commit still must not stale the receipt — the archive is one.
printf '\nnotes again\n' >> "$WT/tasks/w1.md"; commit_all "$WT" "Breakdown notes"

# --------------------------------------------------------------------------------
printf '\nverify-run — clerk verify runs; blocks hold, residue is asserted reviewed\n'

eq "verify-run is reached with the receipt still fresh — that commit touched only tasks/" "verify-run|true" \
   "$(run "$WT" step | jq -r '[.step, (.verify.clean | tostring)] | join("|")')"
Y=$(run "$WT" step)
eq "clean with residue holds the step: not_checked is non-empty" "verify-run|true" \
   "$(printf '%s' "$Y" | jq -r '[.step, ((.verify.not_checked|length) > 0 | tostring)] | join("|")')"
run "$WT" step done verify-run >/dev/null
eq "--done verify-run opens it" "land" "$(run "$WT" step | field .step)"

# What fired, kept per call. The event log says `clerk verify` ran and what it exited,
# which is not enough to answer whether the step earns its blocks.
VLOG="$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir)/clerk/runs/w1/verify-log.jsonl"
eq "each run of the check is recorded with the rules that fired" "true" \
   "$([ -s "$VLOG" ] && echo true || echo false)"
eq "and it names blocks and warns apart" "true" \
   "$(tail -1 "$VLOG" | jq -r 'has("blocks") and has("warns") and has("not_checked")')"
BEFORE=$(wc -l < "$VLOG" | tr -d ' ')
run "$WT" step status >/dev/null
eq "--status looks without recording, here as everywhere" "$BEFORE" "$(wc -l < "$VLOG" | tr -d ' ')"

# --------------------------------------------------------------------------------
printf '\nland — archive, then integrate only when asked; step follows the run to the main checkout\n'

eq "not archived: land, with the command" "true" "$(run "$WT" step | jq -r '.done_by | contains("clerk land")')"
eq "land needs no flag: step vouches for the acceptance clerk audit recorded" "true" \
   "$(run "$WT" land | jq -r '.archived != null')"
eq "archived without integration: the run is landed on its branch" "learn" "$(run "$WT" step | field .step)"
eq "--done learn needs nothing else when there is nothing to record" "learn|true" \
   "$(run "$WT" step done learn --none | jq -r '[.done, (.none|tostring)] | join("|")')"
eq "and the run is finished" "finished" "$(run "$WT" step | field .step)"
eq "and the finished reply carries the run's statistics for the closing message" "true" \
   "$(run "$WT" step | jq -r '.stats | startswith("run w1 ") and contains("build")')"
eq "which the ledger records" "true" "$(jq -r .finished "$R/.git/clerk/runs/w1/run.json")"
eq "with the commit the run hands over, so a later correction is told apart from the run's work" \
   "$(git -C "$WT" rev-parse HEAD)" "$(jq -r .finished_commit "$R/.git/clerk/runs/w1/run.json")"

RUNDIR="$R/.git/clerk/runs/w1"
eq "the step that finishes a run keeps its statistics in the ledger" "w1" "$(jq -r .run "$RUNDIR/stats.json")"
eq "clerk runs gives the run as one row, with its steps, its tasks and its audit" "w1|true|9|2|3" \
   "$(run "$WT" runs | jq -r '.[] | select(.run=="w1") | [.run, .finished, (.steps|length), (.tasks|length), (.audit.rounds|length)] | map(tostring) | join("|")')"
eq "and no tokens, while the ledger has none" "null" "$(run "$WT" runs | jq -c '.[0].tokens')"
TK=$(mktemp -d); mkdir -p "$TK/any"
/bin/cp -f "$RUNDIR/run.json" "$TK/run.keep.json"
jq -c '{type:"assistant", timestamp:.started_at, message:{id:"m1", model:"test-model", usage:{input_tokens:1, output_tokens:47}, content:[]}}' \
  "$RUNDIR/run.json" > "$TK/any/kept-1.jsonl"
jq '.finished = false | .session_id = "kept-1"' "$TK/run.keep.json" > "$RUNDIR/run.json"
CLERK_TRANSCRIPTS_DIR="$TK" run "$WT" step >/dev/null
eq "a run that finishes with a transcript keeps its tokens" "47" "$(jq -r '.tokens.total.output' "$RUNDIR/stats.json")"
rm "$TK/any/kept-1.jsonl"
eq "clerk stats still has them when the transcript is gone" "47" \
   "$(CLERK_TRANSCRIPTS_DIR="$TK" run "$WT" stats --run w1 --json | jq -r '.tokens.total.output')"
eq "and so does clerk runs" "47" "$(CLERK_TRANSCRIPTS_DIR="$TK" run "$WT" runs | jq -r '.[0].tokens.output')"
eq "clerk runs --text has a line for each run under its heading" "2" "$(run "$WT" runs --text | wc -l | tr -d ' ')"
/bin/cp -f "$TK/run.keep.json" "$RUNDIR/run.json"; rm "$RUNDIR/stats.json"

# --------------------------------------------------------------------------------
printf '\nstats — where the run went, from the ledger; tokens from the transcript once the session is known\n'

S=$(run "$WT" stats --run w1 --json)
eq "every step of the table is listed, in order" "ground,decompose,build,suite,audit,match-request,verify-run,land,learn" \
   "$(printf '%s' "$S" | jq -r '[.steps[].step] | join(",")')"
eq "the steps the run stamped have a span, and they add up to the run" "true" \
   "$(printf '%s' "$S" | jq -r '(.total_seconds >= 0) and ([.steps[] | select(.step | IN("build","suite","audit","land","learn")) | .seconds >= 0] | all) and (([.steps[].seconds // 0] | add) == .total_seconds) | tostring')"
eq "each finished task has its own span" "2" "$(printf '%s' "$S" | jq -r '.tasks | length')"
AJW="$R/.git/clerk/runs/w1/audit.json"
jq '.rounds[0].findings = null | .rounds[0].coverage_gaps = null | .rounds[0].findings_list = null' "$AJW" > "$AJW.new" && /bin/mv -f "$AJW.new" "$AJW"
eq "a round recorded without its counts gets them back from the report file it named" "2|1|true" \
   "$(run "$WT" stats --run w1 --json | jq -r '.audit_rounds[0] | [(.findings|tostring), (.coverage_gaps|tostring), (.recovered_from_report|tostring)] | join("|")')"
eq "and each recorded round and the final pass, with its incidents and the agents it kept" "3|final|0|0" \
   "$(printf '%s' "$S" | jq -r '[(.audit_rounds | length), .audit_rounds[-1].n, .audit_rounds[0].incidents, .audit_rounds[0].agents] | map(tostring) | join("|")')"
eq "with no session on record there are no tokens, and the reason is said" "null|true" \
   "$(printf '%s' "$S" | jq -r '[(.tokens|tostring), (.note | contains("no session id"))] | map(tostring) | join("|")')"
eq "--text renders the same as a table that opens with the run" "run w1" \
   "$(run "$WT" stats --run w1 --text | head -1 | cut -d' ' -f1-2)"

# The audit ends where it was FIRST accepted. A later step can send the run back — match-request
# re-reads the story and finds a criterion nothing guards — and the re-acceptance that follows
# belongs to the step that found it.
A0=$(printf '%s' "$S" | jq -r '.steps[] | select(.step=="audit") | .end')
jq --arg a "2030-01-01T00:00:00Z" '.accepts += [{at: $a}]' "$AJW" > "$AJW.new" \
  && /bin/mv -f "$AJW.new" "$AJW"
eq "a re-acceptance does not stretch the audit over the steps after it" "$A0" \
   "$(run "$WT" stats --run w1 --json | jq -r '.steps[] | select(.step=="audit") | .end')"

# A transcript the harness might have written, in the folder it keeps for the run's
# working directory: one turn streamed as two lines, and one turn from after the run.
TD=$(cd "$(mktemp -d)" && pwd -P)
PD="$TD/$(printf '%s' "$WT" | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$PD/sess-1/subagents"
T0=$(jq -r .started_at "$R/.git/clerk/runs/w1/run.json")
cat > "$PD/sess-1.jsonl" <<EOF
{"type":"user","timestamp":"$T0","message":{"role":"user","content":"do the thing"}}
{"type":"assistant","timestamp":"$T0","message":{"id":"m1","model":"test-model","usage":{"input_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":50,"output_tokens":10},"content":[{"type":"text","text":"a"}]}}
{"type":"assistant","timestamp":"$T0","message":{"id":"m1","model":"test-model","usage":{"input_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":50,"output_tokens":40},"content":[{"type":"tool_use","name":"Bash","input":{}}]}}
{"type":"assistant","timestamp":"2099-01-01T00:00:00Z","message":{"id":"m2","model":"test-model","usage":{"input_tokens":1,"cache_read_input_tokens":1,"cache_creation_input_tokens":1,"output_tokens":7},"content":[]}}
EOF
printf '{"agentType":"commit","description":"Commit task 1"}\n' > "$PD/sess-1/subagents/agent-1.meta.json"
cat > "$PD/sess-1/subagents/agent-1.jsonl" <<EOF
{"type":"assistant","timestamp":"$T0","message":{"id":"s1","model":"test-model","usage":{"input_tokens":5,"cache_read_input_tokens":500,"cache_creation_input_tokens":20,"output_tokens":30},"content":[]}}
{"type":"user","timestamp":"$T0","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}
EOF
S=$(CLERK_TRANSCRIPTS_DIR="$TD" run "$WT" stats --run w1 --session sess-1 --json)
eq "a session named on the command line is found in the run's working directory's folder" "true" \
   "$(printf '%s' "$S" | jq -r '.transcript != null')"
eq "a turn streamed as several lines is counted once, with the largest output it reported" "2|101|1001|51|47" \
   "$(printf '%s' "$S" | jq -r '.tokens.total | [.turns, .input, .cache_read, .cache_creation, .output] | map(tostring) | join("|")')"
eq "the turn inside the run lands in a step; the one after it is set aside, not lost" "1|1" \
   "$(printf '%s' "$S" | jq -r '[([.steps[].tokens.turns] | add), .tokens.outside_run.turns] | map(tostring) | join("|")')"
eq "the session's subagents are listed by type, with their tokens" "commit|30" \
   "$(printf '%s' "$S" | jq -r '[.subagents[0].type, (.subagents[0].tokens.output|tostring)] | join("|")')"

# A step's wall clock counts the time the session sat still. What ended the wait says
# whose it was: a person, or background work the session had started.
LE=$(printf '%s' "$S" | jq -r '.steps[] | select(.step=="land") | .end')
at() { jq -rn --arg t "$LE" --argjson s "$1" '($t|fromdateiso8601) + $s | todateiso8601'; }
RJ="$R/.git/clerk/runs/w1/run.json"
/bin/cp -f "$RJ" "$TD/run.keep.json"
jq --arg e "$(at 10800)" '.finished_at = $e' "$TD/run.keep.json" > "$RJ"
cat > "$PD/sess-2.jsonl" <<EOF
{"type":"user","timestamp":"$(at 60)","message":{"role":"user","content":"go on"}}
{"type":"assistant","timestamp":"$(at 61)","message":{"id":"w1","content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{}}]}}
{"type":"user","timestamp":"$(at 1861)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"q1","content":"answered"}]}}
{"type":"assistant","timestamp":"$(at 1870)","message":{"id":"w2","content":[{"type":"tool_use","id":"b1","name":"Bash","input":{}}]}}
{"type":"user","timestamp":"$(at 1871)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"b1","content":"running in background"}]}}
{"type":"system","timestamp":"$(at 1872)"}
{"type":"queue-operation","timestamp":"$(at 2472)"}
{"type":"assistant","timestamp":"$(at 2480)","message":{"id":"w3","content":[{"type":"text","text":"done"}]}}
{"type":"system","timestamp":"$(at 2481)"}
{"type":"user","timestamp":"$(at 3381)","message":{"role":"user","content":"back again"}}
{"type":"assistant","timestamp":"$(at 3390)","message":{"id":"w4","content":[{"type":"text","text":"ok"}]}}
EOF
S2=$(CLERK_TRANSCRIPTS_DIR="$TD" run "$WT" stats --run w1 --session sess-2 --json)
eq "a step's wall splits into waiting on a person, waiting on background work, and the rest" "2700|600|7500" \
   "$(printf '%s' "$S2" | jq -r '.steps[] | select(.step=="learn") | [.waiting.person, .waiting.background, .active_seconds] | map(tostring) | join("|")')"
eq "and the run's totals say the same" "2700|600" \
   "$(printf '%s' "$S2" | jq -r '[.waiting.person, .waiting.background] | map(tostring) | join("|")')"
eq "--text says where the wall clock went" "true" \
   "$(CLERK_TRANSCRIPTS_DIR="$TD" run "$WT" stats --run w1 --session sess-2 --text | grep -q '45.0m waiting on a person, 10.0m on background work' && echo true || echo false)"
/bin/cp -f "$TD/run.keep.json" "$RJ"

jq '.rounds[0].agents = [{"phase":"review","seconds":600,"cost_usd":1.5},{"phase":"review","seconds":300,"cost_usd":0.5},
                         {"phase":"refute","seconds":120,"cost_usd":0.25}]' "$AJW" > "$AJW.new" && /bin/mv -f "$AJW.new" "$AJW"
eq "an audit round breaks down by phase: its agents, the slowest, their agent time, their cost" "review|2|600|900|true|refute|1|120" \
   "$(run "$WT" stats --run w1 --json | jq -r '.audit_rounds[0].phases | [.[0].phase, .[0].agents, .[0].critical_seconds, .[0].agent_seconds, (.[0].cost_usd == 2), .[1].phase, .[1].agents, .[1].critical_seconds] | map(tostring) | join("|")')"
jq '.rounds[0].agents = []' "$AJW" > "$AJW.new" && /bin/mv -f "$AJW.new" "$AJW"
eq "a round carries what mutants did in it" "197|4" \
   "$(run "$WT" stats --run w1 --json | jq -r '.audit_rounds[1].mutants | [.seconds, .settled.tried] | map(tostring) | join("|")')"
jq '.rounds[1].agents = [{"phase":"refute","seconds":60,"cost_usd":0.1},{"phase":"scope","seconds":50,"cost_usd":0.1},
                         {"phase":"review","seconds":300,"cost_usd":1}]' \
   "$AJW" > "$AJW.new" && /bin/mv -f "$AJW.new" "$AJW"
SR=$(run "$WT" stats --run w1 --text)
eq "--text puts the work of clerk where the round waits for it, between the agent phases" \
   "scope,mutants,review,settle,refute" \
   "$(printf '%s\n' "$SR" | sed -n '/^  round 2/,/^[^ ]/p' | awk '/^      [a-z]/{print $1}' | paste -sd, -)"
eq "and says what it came to" "true|true" \
   "$(printf '%s\n' "$SR" | grep -q 'mutants   clerk    3.3m · 2 rows (1 LIVED, 1 NOT COVERED) · 19 with no tests · 1 caller gaps' && echo true || echo false)|$(printf '%s\n' "$SR" | grep -q 'settle    clerk     21s · 4 claims: 2 stood, 1 refuted, 1 to agents' && echo true || echo false)"
jq '.rounds[1].agents = []' "$AJW" > "$AJW.new" && /bin/mv -f "$AJW.new" "$AJW"
EVW="$R/.git/clerk/runs/w1/events.jsonl"
/bin/cp -f "$EVW" "$TD/events.keep.jsonl"
# Times of its own, so that no task finishes in the second its window opens.
D=$(run "$WT" stats --run w1 --json | jq -r '.steps[] | select(.step=="decompose") | .end')
plus() { jq -rn --arg t "$D" --argjson s "$1" '($t|fromdateiso8601) + $s | todateiso8601'; }
jq -c --arg f1 "$(plus 100)" --arg f2 "$(plus 200)" \
   'if .cmd == "finish" then .at = (if .argv[0] == "1" then $f1 else $f2 end) else . end' \
   "$TD/events.keep.jsonl" > "$EVW"
for e in '"argv":["--base","main"],"exit":10,"seconds":120' '"argv":["--id","a"],"exit":10,"seconds":8' '"argv":["--id","a"],"exit":0,"seconds":7'; do
  printf '{"cmd":"mutants",%s,"at":"%s","head":"x"}\n' "$e" "$(plus 50)" >> "$EVW"
done
eq "a task counts its clerk mutants runs from the event log: runs, --id runs, time and the last exit" "3|2|135|0" \
   "$(run "$WT" stats --run w1 --json | jq -r '.tasks[0].mutants | [.runs, .reruns, .seconds, .last_exit] | map(tostring) | join("|")')"
eq "and --text shows them on the task's row" "true" \
   "$(run "$WT" stats --run w1 --text | grep -q 'mutants ×3 (2 --id) · 2.2m · exit 0 on the last run' && echo true || echo false)"
eq "a task with no clerk mutants run has none" "null" "$(run "$WT" stats --run w1 --json | jq -c '.tasks[1].mutants')"
/bin/cp -f "$TD/events.keep.jsonl" "$EVW"
eq "a session the run recorded is used without being named" "sess-1" \
   "$(jq '.session_id = "sess-1"' "$R/.git/clerk/runs/w1/run.json" > "$TD/run.json" && /bin/cp -f "$TD/run.json" "$R/.git/clerk/runs/w1/run.json"
      CLERK_TRANSCRIPTS_DIR="$TD" run "$WT" stats --run w1 --json | jq -r '.session')"
eq "a run without one offers the transcripts that overlap it, for --session" "sess-1" \
   "$(jq 'del(.session_id)' "$R/.git/clerk/runs/w1/run.json" > "$TD/run.json" && /bin/cp -f "$TD/run.json" "$R/.git/clerk/runs/w1/run.json"
      CLERK_TRANSCRIPTS_DIR="$TD" CLERK_INTERACTIVE=0 run "$WT" stats --run w1 --json | jq -r '.candidates[0].session')"

# Choosing. The harness runs clerk with no terminal, so the picker must never appear
# for it; a person with fzf gets the list, and a cancelled pick is not an answer.
run "$R" step start w2 --request "Second" >/dev/null
FZ=$(cd "$(mktemp -d)" && pwd -P)
printf '#!/usr/bin/env bash\ngrep -m1 "^w2 "\n' > "$FZ/fzf"; chmod +x "$FZ/fzf"
FZC=$(cd "$(mktemp -d)" && pwd -P)
printf '#!/usr/bin/env bash\ncat >/dev/null; exit 130\n' > "$FZC/fzf"; chmod +x "$FZC/fzf"
eq "with fzf and a terminal, --pick offers every run and takes the choice" "w2" \
   "$(cd "$R" && PATH="$FZ:$PATH" CLERK_INTERACTIVE=1 "$CLERK" stats --pick --json | jq -r '.run')"
eq "without a terminal, --pick lists the runs and asks the caller to name one" "3" \
   "$(cd "$R" && CLERK_INTERACTIVE=0 "$CLERK" stats --pick >/dev/null 2>&1; printf '%s' $?)"
eq "and the list has every run, newest first" "w2,w1" \
   "$(cd "$R" && CLERK_INTERACTIVE=0 "$CLERK" stats --pick 2>/dev/null | jq -r '[.runs[].slug] | join(",")')"
eq "a cancelled pick is not an answer" "3" \
   "$(cd "$R" && PATH="$FZC:$PATH" CLERK_INTERACTIVE=1 "$CLERK" stats --pick >/dev/null 2>&1; printf '%s' $?)"
run "$R" step rm w2 >/dev/null
# --------------------------------------------------------------------------------
printf '\nthe gate — a further round is earned by what the last one upheld, or refused\n'

DECL='[{"id":"f1","claim":"boom","decision":"declined","note":"by design"}]'
eq "the last round upheld a high finding, so another round begins" "true" \
   "$(run "$WT" audit begin --base main --restart | jq -r '.began')"
eq "and the plan grows to hold the round the gate let through" "3" \
   "$(run "$WT" audit status | jq -r '.rounds_planned')"
eq "--rounds on the launch records the plan, as the method says it does" "4" \
   "$(run "$WT" audit begin --base main --restart --rounds 4 >/dev/null; run "$WT" audit status | jq -r '.rounds_planned')"
eq "declining that finding leaves nothing to earn a round, and it is refused" "3" \
   "$(rc "$WT" audit begin --base main --restart --recheck "$DECL")"
eq "with the reason saying what would earn one" "true" \
   "$(run "$WT" audit begin --base main --restart --recheck "$DECL" 2>/dev/null | jq -r '.reason | contains("earns another round")')"
eq "a decision that is neither fixed nor declined is refused before anything is spawned" "2" \
   "$(rc "$WT" audit begin --base main --restart --recheck '[{"id":"f1","claim":"boom","decision":"maybe"}]')"

RX=$(new_repo)
CLAUDE_CODE_SESSION_ID=sess-9 run "$RX" step start x1 --request "stamp me" >/dev/null
eq "--start stamps the session it was run from, so a later stats finds the transcript" "sess-9" \
   "$(jq -r '.session_id' "$RX/.git/clerk/runs/x1/run.json")"
rm -rf "$TD" "$FZ" "$FZC" "$RX"
eq "a finished slug can be started again" "true" "$(run "$WT" step start w1 --request "Round two" | field .started)"
run "$WT" step rm w1 >/dev/null

# Integration from a worktree finishes in the main checkout, and step follows.
RL=$(new_repo)
run "$RL" step start lz --request "Land it" >/dev/null; run "$RL" guidelines --caller ui --only >/dev/null
WL=$(run "$RL" isolate lz --worktree | field .path)
seed "$WL" lz; run "$WL" step done decompose --tasks-file tasks/lz.md >/dev/null; commit_all "$WL" "Breakdown"
build_tasks "$WL"
receipt_ok "$WL" true >/dev/null
run "$WL" audit round --report "$REP" >/dev/null; run "$WL" audit accept >/dev/null
run "$WL" step done match-request --no-guard "the fixture states no behaviour" >/dev/null
receipt_ok "$WL" true >/dev/null
run "$WL" step done verify-run >/dev/null
eq "the worktree run reaches land" "land" "$(run "$WL" step | field .step)"
# The fast-forward moves the branch that the main checkout holds, so a main checkout on
# another branch holds the land.
git -C "$RL" switch -q -c elsewhere
LW=$(run "$WL" land --audit-accepted --integrate 2>/dev/null); LWRC=$?
eq "land --integrate in a worktree stops before the fast-forward while the main checkout is on another branch" "3|true" \
   "$LWRC|$(printf '%s' "$LW" | jq -r '.reason | contains("on elsewhere")')"
eq "and moves no branch" "$(git -C "$RL" rev-parse main)" "$(git -C "$RL" rev-parse elsewhere)"
eq "its reply names the breakdown that it archived, because the archive commit is made" "tasks/completed/lz.md" \
   "$(printf '%s' "$LW" | jq -r '.archived')"
eq "its stamp records that integration was asked for, by the request" "true|false|request" \
   "$(jq -r '.land | [(.integrate|tostring), (.landed|tostring), .integrate_source] | join("|")' "$RL/.git/clerk/runs/lz/run.json")"
eq "and step reads the stamp — no config says integrate — and says to land from the worktree" "land|true" \
   "$(run "$WL" step | jq -r '[.action, (.done_by | startswith("clerk land --integrate") | tostring)] | join("|")')"
eq "from the main checkout, step says the same thing" "switch|true" \
   "$(run "$RL" step --run lz | jq -r '[.action, (.why_not_done | contains("on elsewhere")) | tostring] | join("|")')"
git -C "$RL" switch -q main
L=$(run "$RL" step)
eq "from the main checkout the same run is found, at land" "lz|land" "$(printf '%s' "$L" | jq -r '[.run, .step] | join("|")')"
eq "with the fast-forward command" "merge|true" "$(printf '%s' "$L" | jq -r '[.action, (.done_by | contains("merge --ff-only lz") | tostring)] | join("|")')"
eq "and the next step names the run, because other runs can be open on the default branch" "true" \
   "$(printf '%s' "$L" | jq -r '.done_by | endswith("clerk step --run lz")')"
# The run that lands here brings the breakdown of another story, so after the rebase the
# worktree has a breakdown in tasks/ that is not the one of this run.
mkdir -p "$RL/tasks"
printf -- '### Task 1: Other\n' > "$RL/tasks/other.md"
printf '{"tasks":[{"n":1,"title":"Other","depends_on":[],"done":false}]}\n' > "$RL/tasks/other.json"
git -C "$RL" add tasks/other.md tasks/other.json && git -C "$RL" commit -q -m "Another run lands, with the breakdown of another story"
eq "a default branch that moved after the rebase holds the land, and step says to rebase in the worktree" "rebase|true" \
   "$(run "$RL" step --run lz | jq -r --arg wt "$WL" '[.action, (.done_by | contains("in " + $wt + ", run clerk land --integrate") | tostring)] | join("|")')"
eq "land --integrate in the worktree rebases onto the moved branch, and says that the code did not change, so it asks for no new suite run" "true|false|false" \
   "$(run "$WL" land --integrate 2>/dev/null | jq -r '[.rebased, .code_changed, (.next_step | contains("clerk receipt"))] | map(tostring) | join("|")')"
git -C "$RL" switch -q elsewhere
eq "with no new receipt, land finds the breakdown of the run in the archive, beside the breakdown of the other story, and stops at the main checkout on another branch" "3" \
   "$(rc "$WL" land --integrate)"
eq "a land named the archived breakdown does not archive it again" "3|no" \
   "$(rc "$WL" land --integrate --tasks-file tasks/completed/lz.md)|$([ -e "$WL/tasks/completed/completed" ] && echo yes || echo no)"
git -C "$RL" switch -q main
eq "and the fast-forward is possible again" "merge" "$(run "$RL" step --run lz | field .action)"
LZ=$(git -C "$RL" rev-parse lz)
LF=$(run "$WL" land --integrate 2>/dev/null)
eq "from the worktree, land --integrate fast-forwards the default branch in the main checkout, then removes the worktree and the branch" \
   "true|$LZ|no|no" \
   "$(printf '%s' "$LF" | jq -r '.landed')|$(git -C "$RL" rev-parse main)|$([ -d "$WL" ] && echo yes || echo no)|$(git -C "$RL" rev-parse -q --verify refs/heads/lz >/dev/null && echo yes || echo no)"
eq "and its reply names the step that follows, from the main checkout" "true" \
   "$(printf '%s' "$LF" | jq -r '.next_step | endswith("clerk step --run lz")')"
eq "the branch brought one archive commit, in the archive" "1|yes" \
   "$(git -C "$RL" log --oneline main | grep -c 'Archive completed task')|$([ -f "$RL/tasks/completed/lz.md" ] && echo yes || echo no)"
eq "merged and gone, the run moves to learn in the main checkout" "learn" "$(run "$RL" step | field .step)"
eq "and its land record says that it landed and deleted the branch" "true|true" \
   "$(jq -r '.land | "\(.landed)|\(.deleted_branch)"' "$RL/.git/clerk/runs/lz/run.json")"
eq "whose learnings path is reported" "$RL/tasks/learnings.md" "$(run "$RL" step | field .learnings_path)"
# Runs in worktrees land one after another, so another run is often open on the default
# branch, and the main checkout no longer names the run that landed.
run "$RL" step start other --request "Another story" >/dev/null
eq "with another run open there, the learn step names its run in the command" "true" \
   "$(run "$RL" step --run lz | jq -r '.done_by | contains("clerk learn add") and contains("--run lz")')"
eq "a learning for a run that does not exist is refused before it is written" "2|no" \
   "$(rc "$RL" learn add --run nope --type convention --title "T" --learning "x" --apply-when "y")|$([ -f "$RL/tasks/learnings.md" ] && echo yes || echo no)"
NR=$(run "$RL" learn add --path "$RL/tasks/no-run.md" --type convention --title "No run named" --learning "x" --apply-when "y"); NRRC=$?
eq "with two runs open on the default branch, a learning that names no run is written, and committed for neither" "0|null|yes" \
   "$NRRC|$(printf '%s' "$NR" | jq -r '.committed')|$([ -f "$RL/tasks/no-run.md" ] && echo yes || echo no)"
rm -f "$RL/tasks/no-run.md"
LF1=$(mktemp)
printf '[{"type": "pattern", "title": "First of a run", "learning": "A fact.", "apply_when": "Always."},
 {"type": "constraint", "title": "Second of a run", "learning": "A fact.", "apply_when": "Always.", "task": 2}]' > "$LF1"
LH=$(git -C "$RL" rev-parse main)
LN1=$(run "$RL" learn add --run lz --entries "$LF1" --feature lz)
eq "a run that landed on the default branch commits the learnings of one call there, as one commit of that file" \
   "1|Add learnings from the lz run|tasks/learnings.md||$(git -C "$RL" rev-parse --short main)" \
   "$(git -C "$RL" rev-list --count "$LH"..main)|$(git -C "$RL" log -1 --format=%s main)|$(git -C "$RL" show --name-only --format= HEAD)|$(git -C "$RL" status --porcelain)|$(printf '%s' "$LN1" | jq -r '.committed')"
eq "and its body lists the new entries" "- First of a run,- Second of a run|0" \
   "$(git -C "$RL" log -1 --format=%b main | grep '^- ' | paste -sd, -)|$(git -C "$RL" log -1 --format=%b main | grep -c '^Entries that get a new case:')"
eq "the learnings of the call count for the run it names, so that run is finished" "finished|finished" \
   "$(printf '%s' "$LN1" | jq -r '.next.step')|$(run "$RL" step --run lz | field .step)"
LL=$(run "$RL" learn add --run lz --type convention --title "Land from the main checkout" --learning "A fact." \
     --apply-when "Always." --feature lz)
eq "one learning keeps the subject of one learning" \
   "true|Record the learning \"Land from the main checkout\"|tasks/learnings.md|" \
   "$(printf '%s' "$LL" | jq -r '.committed != null')|$(git -C "$RL" log -1 --format=%s main)|$(git -C "$RL" show --name-only --format= HEAD)|$(git -C "$RL" status --porcelain)"
printf '[{"type": "pattern", "title": "Third of a run", "learning": "A fact.", "apply_when": "Always."},
 {"type": "convention", "title": "Land from the main checkout", "learning": "A better fact.", "apply_when": "Always.", "replace": true}]' > "$LF1"
LN2=$(run "$RL" learn add --run lz --entries "$LF1" --feature lz)
eq "a changed entry is listed apart from the new ones" \
   "New entries:|- Third of a run|Entries that get a new case:|- Land from the main checkout" \
   "$(git -C "$RL" log -1 --format=%b main | grep -E '^(New entries:|Entries that get a new case:|- )' | paste -sd'|' -)"
rm -f "$LF1"
run "$RL" step rm other >/dev/null

# The request typed to `clerk step start` outranks the repo's files for every flag, so a
# bare land reads it from the ledger, as step and isolate do.
reach_land() {  # repo slug request
  run "$1" step start "$2" --request "$3" >/dev/null; run "$1" guidelines --caller ui --only >/dev/null
  run "$1" isolate "$2" --in-place >/dev/null
  seed "$1" "$2"; run "$1" step done decompose --tasks-file "tasks/$2.md" >/dev/null; commit_all "$1" "Breakdown"
  build_tasks "$1"
  receipt_ok "$1" true >/dev/null
  run "$1" audit round --report "$REP" >/dev/null; run "$1" audit accept >/dev/null
  run "$1" step done match-request --no-guard "the fixture states no behaviour" >/dev/null
  receipt_ok "$1" true >/dev/null
  run "$1" step done verify-run >/dev/null
}
RQ=$(new_repo)
reach_land "$RQ" rq "Land it --integrate"
eq "an in-place run whose request says --integrate reaches land" "land" "$(run "$RQ" step | field .step)"
eq "a bare land integrates it, and names the request as the source" "true|request" \
   "$(run "$RQ" land | jq -r '[(.landed|tostring), .integrate_source] | join("|")')"
eq "and main holds the work of the run" "main|1" \
   "$(git -C "$RQ" branch --show-current)|$(git -C "$RQ" log --oneline main | grep -c 'Task 2')"

RN=$(new_repo)
mkdir -p "$RN/tasks" && printf '{"integrate": true}\n' > "$RN/tasks/clerk.json" && commit_all "$RN" "Config"
reach_land "$RN" rn "Land it --no-integrate"
eq "a request that says --no-integrate wins over a clerk.json that says to integrate" "false|request" \
   "$(run "$RN" land | jq -r '[(.landed|tostring), .integrate_source] | join("|")')"

RB=$(new_repo)
reach_land "$RB" rb "Land it --integrate"
git -C "$RB" switch -q main && printf 'theirs\n' > "$RB/theirs.go" && commit_all "$RB" "Another run lands its code"
git -C "$RB" switch -q rb
LB=$(run "$RB" land 2>/dev/null); LBRC=$?
eq "a land that rebases onto new code stops, says that the code changed, and sends the run to clerk step" "3|true|true" \
   "$LBRC|$(printf '%s' "$LB" | jq -r '.code_changed')|$(printf '%s' "$LB" | jq -r '.next_step | contains("clerk step")')"
eq "clerk step then gives the suite" "suite" "$(run "$RB" step | field .step)"
receipt_ok "$RB" true >/dev/null
eq "and after a new receipt, the audit, because its acceptance holds at the code before the rebase" "audit" \
   "$(run "$RB" step | field .step)"

# A deliverable stacked on the branch of another deliverable that is not merged yet: the audit
# reads the changes of this run, and not the commits of the branch under it.
RST=$(new_repo)
git -C "$RST" switch -qc under && printf 'under\n' > "$RST/under.go" && commit_all "$RST" "The deliverable under this one"
git -C "$RST" switch -qc rst
run "$RST" step start rst --request "Stack it" >/dev/null; run "$RST" guidelines --caller ui --only >/dev/null
run "$RST" isolate rst --in-place >/dev/null
seed "$RST" rst; run "$RST" step done decompose --tasks-file tasks/rst.md >/dev/null; commit_all "$RST" "Breakdown"
build_tasks "$RST"
receipt_ok "$RST" true >/dev/null
eq "a run stacked on another branch gives the audit the commit that it started at as the base, not the merge base" \
   "audit|$(git -C "$RST" rev-parse under)" "$(run "$RST" step | jq -r '[.step, .base] | join("|")')"

# A branch merged and deleted before its land step, without clerk ever being told: the merge
# skipped the steps after the build, so the run stays open at land and names them.
RX=$(new_repo); mkdir -p "$RX/tasks"
printf -- '### Task 1: Only\n' > "$RX/tasks/x.md"
printf '{"tasks":[{"n":1,"title":"Only","depends_on":[],"done":true}]}\n' > "$RX/tasks/x.json"
git -C "$RX" add -A && git -C "$RX" commit -qm "Plan"
RXRUNS="$(git -C "$RX" rev-parse --path-format=absolute --git-common-dir)/clerk/runs/x"
mkdir -p "$RXRUNS"
jq -n --arg t "$RX/tasks/x.md" --arg s "$RX/tasks/x.json" \
   '{slug:"x", request:"y", started_at:"2026-01-01T00:00:00Z", finished:false,
     breakdown:{tasks_file:$t, task_record:$s}}' > "$RXRUNS/run.json"
git -C "$RX" switch -qc x && printf 'a\n' > "$RX/a.go" && commit_all "$RX" "Work"
eq "a branch that is not merged cannot be closed as merged outside clerk" "3" \
   "$(rc "$RX" step --run x done land --merged-outside "merged by hand")"
git -C "$RX" switch -q master 2>/dev/null || git -C "$RX" switch -q main
git -C "$RX" merge -q --ff-only x && git -C "$RX" branch -qd x
eq "merged and deleted before its land step, the run stays at land and names the skipped steps" \
   "land|merged-outside|true|audit,match-request,verify-run" \
   "$(run "$RX" step | jq -r '[.step, .action, (.stop|tostring), (.skipped | join(","))] | join("|")')"
eq "and the ledger keeps it open" "false" "$(jq -r '.finished' "$RXRUNS/run.json")"
eq "a person closes it with the reason, the skipped steps are recorded, and learn follows" \
   "land|audit,match-request,verify-run|learn" \
   "$(run "$RX" step --run x done land --merged-outside "merged with the release" | jq -r '[.done, (.skipped | join(",")), .next.step] | join("|")')"
eq "the land record keeps the reason" "merged with the release" "$(jq -r '.land.merged_outside' "$RXRUNS/run.json")"
# A run that DID reach land keeps its learn step: land hands it over and the reader is there.
jq '.finished = false | .land = {landed: true}' "$RXRUNS/run.json" > "$RXRUNS/tmp" && /bin/mv -f "$RXRUNS/tmp" "$RXRUNS/run.json"
eq "but a run that reached land still gets its learn step" "learn" "$(run "$RX" step | field .step)"

# --------------------------------------------------------------------------------
printf '\ninstructions — the method step file is printed when it exists, variants resolved per harness\n'

MD=$(mktemp -d); mkdir -p "$MD/implement/steps" "$MD/implement/variants/claude" "$MD/implement/variants/opencode" "$MD/shared"
printf 'Ground yourself.\n{{variant:enter}}\n{{include:shared/note.md}}\n' > "$MD/implement/steps/ground.md"
printf 'EnterWorktree\n' > "$MD/implement/variants/claude/enter.md"
printf 'cd into it\n' > "$MD/implement/variants/opencode/enter.md"
printf 'shared note\n' > "$MD/shared/note.md"
RM=$(new_repo); run "$RM" step start m --request "Method" >/dev/null
eq "the step file replaces the built-in text, with the claude variant" "Ground yourself.|EnterWorktree|shared note" \
   "$(CLERK_METHOD_DIR="$MD/implement" run "$RM" step --full | jq -r '.instructions | split("\n") | join("|")')"
# The text travels once per step per session; the same step asked again is a pointer.
eq "the same step asked again is a pointer that names --full" "true|true" \
   "$(CLERK_METHOD_DIR="$MD/implement" run "$RM" step | jq -r '[(.instructions_elided|tostring), (.instructions | contains("clerk step --full") | tostring)] | join("|")')"
eq "another session is sent the text" "false|Ground yourself." \
   "$(CLAUDE_CODE_SESSION_ID=elsewhere CLERK_METHOD_DIR="$MD/implement" run "$RM" step | jq -r '[(.instructions_elided|tostring), (.instructions | split("\n") | .[0])] | join("|")')"
eq "and the opencode variant when asked" "cd into it" \
   "$(CLERK_METHOD_DIR="$MD/implement" run "$RM" step --harness opencode --full | jq -r '.instructions | split("\n") | .[1]')"

# The real method: the step files the generator concatenates are the ones step prints.
REAL="$(cd "$BIN/../../dot-config/.config/ai/method/implement" && pwd -P)"
eq "ground prints its step file, with the shared prepare fragment resolved" "true|true" \
   "$(CLERK_METHOD_DIR="$REAL" run "$RM" step --full | jq -r '[(.instructions | contains("## Load the guidelines") | tostring), (.instructions | contains("### Read the environment off the step") | tostring)] | join("|")')"
eq "a step change prints the new step's text in full, unasked" "isolate|false" \
   "$(run "$RM" guidelines --caller ui --only >/dev/null; CLERK_METHOD_DIR="$REAL" run "$RM" step | jq -r '[.step, (.instructions_elided|tostring)] | join("|")')"
eq "isolate prints the claude worktree variant" "true" \
   "$(CLERK_METHOD_DIR="$REAL" run "$RM" step --full | jq -r '.instructions | contains("call **EnterWorktree** with its `path`")')"
eq "or the opencode one" "true" \
   "$(CLERK_METHOD_DIR="$REAL" run "$RM" step --harness opencode --full | jq -r '.instructions | contains("`cd` to its `path` and carry on")')"

# --------------------------------------------------------------------------------
printf '\nevents — the commands that produce evidence log their run to the ledger on the way out\n'

RE=$(new_repo)
receipt_ok "$RE" x >/dev/null
eq "without a run, nothing is logged and nothing is created" "false" "$([ -d "$RE/.git/clerk/runs" ] && echo true || echo false)"
run "$RE" step start ev --request "Events" >/dev/null
receipt_ok "$RE" "go test ./..." >/dev/null
EV="$RE/.git/clerk/runs/ev/events.jsonl"
eq "from the default branch, the one open run is the ledger" "receipt|--command go test ./... --passed|0" \
   "$(tail -1 "$EV" | jq -r '[.cmd, (.argv | (index("--output-file") as $i | if $i then .[0:$i] else . end) | join(" ")), (.exit|tostring)] | join("|")')"
eq "and the event carries the HEAD it ran at" "$(git -C "$RE" rev-parse HEAD)" "$(tail -1 "$EV" | jq -r .head)"
eq "and how long the command took" "true" "$(tail -1 "$EV" | jq -r '.seconds | type == "number" and . >= 0')"
run "$RE" lint --rule certainty-unevidenced --json README.md >/dev/null 2>&1
eq "a logged plugin is recorded too" "lint|0" "$(tail -1 "$EV" | jq -r '[.cmd, (.exit|tostring)] | join("|")')"
eq "an exit other than 0 is recorded as it happened" "land|1" \
   "$(run "$RE" land >/dev/null 2>&1; tail -1 "$EV" | jq -r '[.cmd, (.exit|tostring)] | join("|")')"
eq "a usage error dies before the log and is not evidence" "land|1" \
   "$(run "$RE" finish 9 -- nope >/dev/null 2>&1; tail -1 "$EV" | jq -r '[.cmd, (.exit|tostring)] | join("|")')"
eq "reads are not logged" "3" "$(run "$RE" prepare >/dev/null; run "$RE" status >/dev/null 2>&1; run "$RE" step >/dev/null; wc -l < "$EV" | tr -d ' ')"
SE=$(cd "$(mktemp -d)" && pwd -P)
cat > "$SE/mutants" <<'EOF'
#!/usr/bin/env bash
if [ "$2" = --help ]; then printf -- '--caller-gaps --proposals --proposals-anywhere\n'; exit 0; fi
prev=""; for a in "$@"; do [ "$prev" = --json ] && printf '{"base":"x","mutants":[],"callerGaps":[]}' > "$a"; prev=$a; done
exit 0
EOF
chmod +x "$SE/mutants"
printf 'package m\n' > "$RE/m.go"
eq "clerk mutants is logged as evidence" "mutants|0" \
   "$(CLERK_MUTANTS_BIN="$SE/mutants" run "$RE" mutants >/dev/null 2>&1; tail -1 "$EV" | jq -r '[.cmd, (.exit|tostring)] | join("|")')"
eq "and so is a clerk mutants that exits 2 because mutants is missing" "mutants|2" \
   "$(CLERK_MUTANTS_BIN="$SE/none" run "$RE" mutants >/dev/null 2>&1; tail -1 "$EV" | jq -r '[.cmd, (.exit|tostring)] | join("|")')"
rm -rf "$SE" "$RE/m.go"
WE=$(run "$RE" isolate ev --worktree | field .path)
eq "isolate is logged against the run it isolates" "isolate|ev" "$(tail -1 "$EV" | jq -r '[.cmd, .argv[0]] | join("|")')"
receipt_ok "$WE" inner >/dev/null
eq "inside the worktree the branch names the ledger" "receipt|inner" "$(tail -1 "$EV" | jq -r '[.cmd, .argv[1]] | join("|")')"
run "$RE" step start ev2 --request "Second" >/dev/null
receipt_ok "$RE" ambiguous >/dev/null
eq "two open runs from the default branch: nothing is logged rather than the wrong ledger" "0" \
   "$(cat "$EV" "$RE/.git/clerk/runs/ev2/events.jsonl" 2>/dev/null | grep -c ambiguous)"

# land leaves a stamp with what it decided, before and after integration.
RJ=$(new_repo)
mkdir -p "$RJ/tasks" && printf '{"in_place": true, "integrate": true}\n' > "$RJ/tasks/clerk.json" && commit_all "$RJ" "Config"
run "$RJ" step start ij --request "In place, integrated" >/dev/null; run "$RJ" guidelines --caller ui --only >/dev/null
run "$RJ" isolate ij --in-place >/dev/null
seed "$RJ" ij; run "$RJ" step done decompose --tasks-file tasks/ij.md >/dev/null; commit_all "$RJ" "Breakdown"
build_tasks "$RJ"
receipt_ok "$RJ" true >/dev/null
run "$RJ" audit round --report "$REP" >/dev/null; run "$RJ" audit accept >/dev/null
run "$RJ" step done match-request --guarded-by "a_test.go: TestA" >/dev/null
receipt_ok "$RJ" true >/dev/null
run "$RJ" step done verify-run >/dev/null
eq "the in-place run reaches land" "land" "$(run "$RJ" step | field .step)"

# The archive record is one file per checkout, and it outlives the run that wrote it: an
# earlier story's record closed the land row of every in-place run that followed, and the
# run reached `finished` without archiving or integrating anything.
printf '{"path": "tasks/completed/earlier.md", "name": "earlier"}\n' > "$RJ/.git/clerk/archived.json"
eq "an earlier story's archive record does not archive this run" "land|archive" \
   "$(run "$RJ" step | jq -r '[.step, .action] | join("|")')"
rm -f "$RJ/.git/clerk/archived.json"

LJ=$(run "$RJ" land --audit-accepted)
eq "land --integrate in place fast-forwards and deletes the branch" "true|ij" \
   "$(printf '%s' "$LJ" | jq -r '[(.landed|tostring), .deleted_branch] | join("|")')"
eq "and the stamp says so, with where integration was decided" "true|true|tasks/clerk.json|true" \
   "$(jq -r '.land | [(.landed|tostring), (.integrate|tostring), .integrate_source, (.deleted_branch|tostring)] | join("|")' "$RJ/.git/clerk/runs/ij/run.json")"
eq "the land event is logged to the run although it ended on main" "land|0" \
   "$(tail -1 "$RJ/.git/clerk/runs/ij/events.jsonl" | jq -r '[.cmd, (.exit|tostring)] | join("|")')"
eq "and step, from main, moves the run to learn" "learn" "$(run "$RJ" step | field .step)"
eq "the learn step carries what the run observed about the plan" "0|0" \
   "$(run "$RJ" step | jq -r '[(.breakdown_signals.fixup_ambiguous|tostring), (.breakdown_signals.high_certainty_but_hard|length|tostring)] | join("|")')"
LN=$(run "$RJ" learn add --type convention --title "Keep it" --learning "A fact." --apply-when "Always." --feature ij --path "$RJ/learned.md")
eq "a clerk learn write is the evidence: no --done needed, and learn hands over the end" "finished" \
   "$(printf '%s' "$LN" | jq -r '.next.step')"
eq "which stamps the run finished" "true" "$(jq -r '.finished' "$RJ/.git/clerk/runs/ij/run.json")"
eq "landing wrote an archive record naming this run's breakdown" "ij" \
   "$(jq -r .name "$RJ/.git/clerk/archived.json")"
run "$RJ" step start ij2 --request "The next story in this checkout" >/dev/null
eq "and the next run in this checkout starts without it" "false" \
   "$([ -f "$RJ/.git/clerk/archived.json" ] && echo true || echo false)"

# --------------------------------------------------------------------------------
printf '\nsignals — ground is the guidelines run; gears shifts on what the run observed\n'

GD=$(mktemp -d)
RG=$(new_repo)
run "$RG" step start g --request "Guided" >/dev/null
run "$RG" guidelines --guidelines-dir "$GD" --language Go >/dev/null 2>&1
eq "clerk guidelines without a caller pattern does not ground the run" "ground" "$(run "$RG" step | field .step)"
run "$RG" guidelines --guidelines-dir "$GD" --language Go --caller async >/dev/null 2>&1
eq "with one, the run is grounded by the event — no --done" "isolate" "$(run "$RG" step | field .step)"
eq "and --status names the source" "true" "$(run "$RG" step status | jq -r '.rows[] | select(.step == "ground") | .done')"

# Five unassessed tasks in a chain, gears on: nothing pauses until the run observes a signal.
seed_chain() {  # repo slug n
  local repo=$1 slug=$2 n=$3 i
  mkdir -p "$repo/tasks"
  { printf '# %s\n\n## Tasks\n\n' "$slug"; for i in $(seq 1 "$n"); do printf '### Task %s: T%s\n- [ ] c\n\n' "$i" "$i"; done; } > "$repo/tasks/$slug.md"
  jq -n --arg s "$slug" --argjson n "$n" \
    '{story: $s, tasks_file: ("tasks/" + $s + ".md"),
      tasks: [range(1; $n + 1) | {n: ., title: ("T" + tostring), language: "Go", depends_on: (if . == 1 then [] else [. - 1] end), affected_files: [], done: false}]}' \
    > "$repo/tasks/$slug.json"
}
RS=$(new_repo)
mkdir -p "$RS/tasks" && printf '{"in_place": true, "gears": true}\n' > "$RS/tasks/clerk.json" && commit_all "$RS" "Config"
run "$RS" step start sg --request "Shifting" >/dev/null; run "$RS" guidelines --caller ui --only >/dev/null; run "$RS" isolate sg --in-place >/dev/null
seed_chain "$RS" sg 5; run "$RS" step done decompose --tasks-file tasks/sg.md >/dev/null; commit_all "$RS" "Breakdown"
eq "an unassessed task in a gears run builds straight through, gear normal" "build|1|normal|false" \
   "$(run "$RS" step | jq -r '[.step, (.n|tostring), .gear, (.pause_after_tests|tostring)] | join("|")')"
printf 'a\n' > "$RS/a.go"; run "$RS" finish 1 --retried -- a.go >/dev/null; commit_all "$RS" "T1"
eq "a retried task downshifts the run: the next task pauses" "pause|2|low|true" \
   "$(run "$RS" step | jq -r '[.step, (.n|tostring), .gear, (.why_not_done | contains("downshifted") | tostring)] | join("|")')"
eq "and the signal that did it is reported" "true|false" \
   "$(run "$RS" step | jq -r '[(.last_task_signals.retried|tostring), (.last_task_signals.lint_findings|tostring)] | join("|")')"
run "$RS" step done pause 2 >/dev/null
printf 'b\n' > "$RS/b.go"; run "$RS" finish 2 -- b.go >/dev/null; commit_all "$RS" "T2"
eq "one clean task is not enough to upshift" "pause|3|low" "$(run "$RS" step | jq -r '[.step, (.n|tostring), .gear] | join("|")')"
run "$RS" step done pause 3 >/dev/null
printf 'c\n' > "$RS/c.go"; run "$RS" finish 3 -- c.go >/dev/null; commit_all "$RS" "T3"
eq "two clean tasks in a row upshift: the next builds straight through" "build|4|normal|false" \
   "$(run "$RS" step | jq -r '[.step, (.n|tostring), .gear, (.pause_after_tests|tostring)] | join("|")')"
printf 'package d\n\n// Fixes ABC-123\nvar D = 1\n' > "$RS/d.go"
eq "a finish whose staged set has a lint finding is refused, and that refusal is on the record" "1" "$(rc "$RS" finish 4 -- d.go)"
printf 'package d\n\nvar D = 1\n' > "$RS/d.go"; run "$RS" finish 4 -- d.go >/dev/null; commit_all "$RS" "T4"
eq "and it downshifts again, naming the lint" "pause|5|low|true" \
   "$(run "$RS" step | jq -r '[.step, (.n|tostring), .gear, (.last_task_signals.lint_findings|tostring)] | join("|")')"

# --------------------------------------------------------------------------------
printf '\naudit oracle — clerk decides the phase, the harness only spawns\n'

# The panel and its narrowing used to be JavaScript on one side and prose on the other.
# These cases are the contract both consumers now read.
RA=$(new_repo)
seed "$RA" story
git -C "$RA" add -A && git -C "$RA" commit -qm "Plan"
run "$RA" step start story --request "a story" >/dev/null 2>&1
git -C "$RA" switch -qc story 2>/dev/null
PR=$(cd "$(mktemp -d)" && pwd -P); mkdir -p "$PR/audit-implement/prompts"
for f in scope-open scope-rules review-open review-rules finding-contract lens-semantic \
         lens-guidelines lens-tests lens-concurrency lens-performance lens-security semantic-unowned \
         precedents project-rules criteria fixes reproduce dedupe-open \
         dedupe-rules dedupe-output refute-open refute-file-rule refute-runtime \
         refute-quality report-open report-rules report-tail regrade mechanical \
         mechanical-tail mutants kills; do printf 'FRAGMENT %s\n' "$f" > "$PR/audit-implement/prompts/$f.md"; done
cp "$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-config/.config/ai/method/audit-implement/schemas.json" \
   "$PR/audit-implement/schemas.json"
export CLERK_AUDIT_PROMPTS="$PR/audit-implement/prompts"
# A stub stands in for `mutants`, as in clerk-test.sh: files beside it give the report it
# writes and its exit code, and it keeps the arguments it was given. By default it reports
# nothing, so the panel is what the scope alone earns.
MA=$(cd "$(mktemp -d)" && pwd -P)
cat > "$MA/mutants" <<'EOF'
#!/usr/bin/env bash
dir=$(dirname "$0")
if [ "$2" = --help ]; then printf -- '--caller-gaps --proposals --proposals-anywhere --only\n'; exit 0; fi
printf '%s\n' "$@" > "$dir/argv"
if [ "$1" = rerun ]; then cat "$dir/rerun_out"; exit "$(cat "$dir/rerun_exit")"; fi
prev=""; for a in "$@"; do [ "$prev" = --json ] && cp "$dir/report" "$a"; prev=$a; done
exit "$(cat "$dir/exit")"
EOF
chmod +x "$MA/mutants"
mstub() { printf '%s' "$1" > "$MA/exit"; cp "$2" "$MA/report"; rm -f "$MA/argv"; }
printf '{"base":"abc","mutants":[],"callerGaps":[]}\n' > "$MA/empty.json"
mstub 0 "$MA/empty.json"
export CLERK_MUTANTS_BIN="$MA/mutants"

eq "next before begin is refused" "3" "$(rc "$RA" audit next)"

B=$(run "$RA" audit begin --base main --brief "a brief" --request "the request")
eq "begin opens a round and hands over the scope phase" "true|1|scope" \
   "$(printf '%s' "$B" | jq -r '[(.began|tostring), (.round|tostring), .next.phase] | join("|")')"
eq "a first round reviews the whole change set, with no fixes to focus on" "null" \
   "$(run "$RA" audit status | jq -r '.live.args.since')"
eq "and asks for exactly one scope agent" "1|scope|SCOPE_SCHEMA" \
   "$(printf '%s' "$B" | jq -r '[(.next.spawn|length|tostring), .next.spawn[0].id, .next.spawn[0].schema_name] | join("|")')"
eq "the scope prompt carries the base it was given" "true" \
   "$(printf '%s' "$B" | jq -r '.next.spawn[0].prompt | contains("`main` resolves") | tostring')"
eq "a second begin is refused rather than losing the round in flight" "3" \
   "$(rc "$RA" audit begin --base main)"
eq "recording the wrong phase is refused" "3" \
   "$(printf '{}' > "$RA/r.json"; rc "$RA" audit record --phase review --results "$RA/r.json")"

# A Go+JS diff where JS owns four files: both panels are earned.
cat > "$RA/scope.json" <<'JSON'
{"base":"abc","head":"def","summary":"adds a thing","files":["a.go","b.go","c.go","x.js","y.js","z.js","w.js"],
 "languages":["Go","JavaScript/TypeScript"],
 "by_language":[{"language":"Go","files":["a.go","b.go","c.go"]},
                {"language":"JavaScript/TypeScript","files":["x.js","y.js","z.js","w.js"]}],
 "signals":{"tests_changed":false,"concurrency":false,"performance":false}}
JSON
N=$(run "$RA" audit record --phase scope --results "$RA/scope.json")
eq "scope advances to review and both language panels are earned" "review|semantic:Go,semantic:JavaScript/TypeScript" \
   "$(printf '%s' "$N" | jq -r '[.next.phase, ([.next.spawn[].id | sub("^review:";"")] | join(","))] | join("|")')"
eq "each lens is told which agent it is" "go-semantic-reviewer" \
   "$(printf '%s' "$N" | jq -r '.next.spawn[0].agent')"
eq "the lenses that did not run are named, not dropped" "true" \
   "$(printf '%s' "$N" | jq -r '[.next.held_back[] | select(test("test integrity"))] | length > 0 | tostring')"
eq "a remit keeps a lens off the other language's files" "true" \
   "$(printf '%s' "$N" | jq -r '.next.spawn[0].prompt | contains("YOUR REMIT") | tostring')"
eq "the brief and story reach the lens as data" "true" \
   "$(printf '%s' "$N" | jq -r '.next.spawn[0].prompt | (contains("<request>") and contains("a brief")) | tostring')"
eq "clerk ran mutants once for the round, against the base the scope resolved" "true|abc" \
   "$(run "$RA" audit status | jq -r '.live.scope.mutants_ran | tostring')|$(grep -A1 -x -- --base "$MA/argv" | tail -1)"
eq "and kept how long it took and whether it finished" "number|true" \
   "$(run "$RA" audit status | jq -r '.live.scope | [(.mutants_seconds|type), (.mutants_complete|tostring)] | join("|")')"
rm -f "$MA/argv"; run "$RA" audit next >/dev/null
eq "asking for the review again does not run it again" "false" "$([ -f "$MA/argv" ] && echo true || echo false)"

cat > "$MA/rows.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:F:BRANCH_IF#1","file":"a.go","line":3,"status":"LIVED","operator":"BRANCH_IF","original":"{ return 1 }","replacement":"{}"},
 {"id":"a.go:F:ERROR_REMOVE#1","file":"a.go","line":4,"status":"NOT COVERED","operator":"ERROR_REMOVE","original":"err","replacement":"nil","inside":"a.go:F:BRANCH_IF#1"},
 {"id":"a.go:F:PROPOSED#123456","file":"a.go","line":5,"status":"LIVED","operator":"PROPOSED","original":"x","replacement":"y","bug":"the window ends at the wrong event"},
 {"id":"a.go:F:CONDITIONALS_NEGATION#1","file":"a.go","line":6,"status":"KILLED","operator":"CONDITIONALS_NEGATION","original":"a == b","replacement":"a != b","detail":"--- FAIL: TestF (0.00s)","testFile":"a_test.go","internalTest":true},
 {"id":"cmd/x/main.go:main:STATEMENT_REMOVE#1","file":"cmd/x/main.go","line":5,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"run()","replacement":"","detail":"package cmd/x has no test files"},
 {"id":"cmd/x/main.go:main:STATEMENT_REMOVE#2","file":"cmd/x/main.go","line":6,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"stop()","replacement":"","detail":"package cmd/x has no test files"}],
 "callerGaps":[{"file":"b.go","function":"(*B).Check","lines":[102,103,104,106],"callers":["app/handler"]}]}
EOF
mstub 10 "$MA/rows.json"
printf '%s\n' '{"key":"a.go:F:PROPOSED#123456","reason":"the window has no test clock yet","at":"x","task":1}' \
  '{"key":"b.go:(*B).Check","reason":"only a log line","at":"x","task":1}' > "$RA/.git/clerk/runs/story/mutants-accepted.jsonl"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
N=$(run "$RA" audit record --phase scope --results "$RA/scope.json")
TL=$(printf '%s' "$N" | jq -r '[.next.spawn[] | select(.id == "review:tests:Go")][0].prompt')
eq "survivors earn the Go tests lens, though no test file changed" "true|false" \
   "$(printf '%s' "$TL" | jq -Rsr 'length > 0 | tostring')|$(printf '%s' "$N" | jq -r '[.next.held_back[] | select(test("test integrity — no test file changed"))] | length > 0 | tostring')"
eq "the lens reads each row by id, a proposed one by its bug" "true|true|true" \
   "$(printf '%s' "$TL" | jq -Rsr 'contains("[a.go:F:BRANCH_IF#1] LIVED a.go:3 BRANCH_IF: { return 1 } -> {}") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("LIVED a.go:5 the window ends at the wrong event") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("FRAGMENT mutants") | tostring')"
eq "a mutant that no test runs inside another row is counted on that row, not shown as its own" "true|false" \
   "$(printf '%s' "$TL" | jq -Rsr 'contains("{ return 1 } -> {} (and 1 mutants inside it that no test runs)") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("ERROR_REMOVE") | tostring')"
eq "a row that the build accepted carries its reason, a caller gap too" "true|true" \
   "$(printf '%s' "$TL" | jq -Rsr 'contains("the window ends at the wrong event — accepted at build: the window has no test clock yet") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("app/handler — accepted at build: only a log line") | tostring')"
rm -f "$RA/.git/clerk/runs/story/mutants-accepted.jsonl"
eq "a package with no tests is one row, and a caller gap names its lines and callers" "true|true" \
   "$(printf '%s' "$TL" | jq -Rsr 'contains("package cmd/x has no test files: 2 mutants") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("b.go:102-104,106 (*B).Check, not run by the tests of app/handler") | tostring')"
eq "the other lenses do not get the rows" "false" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[] | select(.id == "review:semantic:Go")][0].prompt | contains("MUTANTS:") | tostring')"
KR='a.go:6 CONDITIONALS_NEGATION: a == b -> a != b — --- FAIL: TestF (0.00s) (internal test: a_test.go)'
eq "the tests and semantic lenses get each change that a test caught, with the test and its file when it is internal" \
   "true|true|true" \
   "$(printf '%s' "$TL" | jq -Rsr --arg r "$KR" 'contains("FRAGMENT kills\n\nKILLED:\n  " + $r) | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("[a.go:F:CONDITIONALS_NEGATION#1]") | not | tostring')|$(printf '%s' "$N" | jq -r --arg r "$KR" '[.next.spawn[] | select(.id == "review:semantic:Go")][0].prompt | contains($r) | tostring')"

jq '.languages = ["JavaScript/TypeScript"] | .by_language = [.by_language[1]] | .files = ["x.js","y.js","z.js","w.js"]' "$RA/scope.json" > "$RA/scope-js.json"
mstub 0 "$MA/empty.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope-js.json" >/dev/null 2>&1
eq "a diff with no Go, Python or Elixir runs no mutants, and says why" "false|the diff changes no Go, Python or Elixir code outside the tests|false" \
   "$(run "$RA" audit status | jq -r '.live.scope | [(.mutants_ran|tostring), .mutants_reason] | join("|")')|$([ -f "$MA/argv" ] && echo true || echo false)"
jq '.files = ["a_test.go"] | .by_language = [{language: "Go", files: ["a_test.go"]}] | .languages = ["Go"]' "$RA/scope.json" > "$RA/scope-tests.json"
mstub 0 "$MA/empty.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope-tests.json" >/dev/null 2>&1
eq "a diff that changes only tests runs no mutants" "false|false" \
   "$(run "$RA" audit status | jq -r '.live.scope.mutants_ran | tostring')|$([ -f "$MA/argv" ] && echo true || echo false)"
cat > "$RA/scope-py.json" <<'JSON'
{"base":"abc","head":"def","summary":"adds a thing","files":["svc/a.py","svc/b.py","svc/tests/test_a.py"],
 "languages":["Python"],
 "by_language":[{"language":"Python","files":["svc/a.py","svc/b.py","svc/tests/test_a.py"]}],
 "signals":{"tests_changed":false,"concurrency":false,"performance":false}}
JSON
cat > "$MA/rows-py.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"svc/a.py:f:BRANCH_IF#1","file":"svc/a.py","line":3,"status":"LIVED","operator":"BRANCH_IF","original":"return 1","replacement":"pass"},
 {"id":"svc/b.py:g:STATEMENT_REMOVE#1","file":"svc/b.py","line":2,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"run()","replacement":"","detail":"no test imports svc/b.py"}],
 "callerGaps":[]}
EOF
mstub 10 "$MA/rows-py.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
N=$(run "$RA" audit record --phase scope --results "$RA/scope-py.json")
TL=$(printf '%s' "$N" | jq -r '[.next.spawn[] | select(.id == "review:tests:Generic")][0].prompt')
eq "a Python diff runs mutants, and its rows earn the tests lens" "true|true|true" \
   "$(run "$RA" audit status | jq -r '.live.scope.mutants_ran | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("[svc/a.py:f:BRANCH_IF#1] LIVED svc/a.py:3") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("no test imports svc/b.py: 1 mutants") | tostring')"
mstub 0 "$MA/empty.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
N=$(CLERK_MUTANTS_BIN="$MA/none" run "$RA" audit record --phase scope --results "$RA/scope.json")
eq "when mutants cannot run, the round names it among what did not run" "true" \
   "$(printf '%s' "$N" | jq -r '[.next.held_back[] | select(startswith("mutants — mutants is not installed"))] | length > 0 | tostring')"

# Rebuild the round the following cases continue from, with one mutant that a test killed.
printf '{"base":"abc","mutants":[{"id":"a.go:F:BRANCH_IF#1","file":"a.go","line":3,"status":"KILLED","operator":"BRANCH_IF","original":"{ f() }","replacement":"{}","detail":"--- FAIL: TestF (0.00s)"}],"callerGaps":[]}\n' > "$MA/kills.json"
mstub 0 "$MA/kills.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1

# One review round, two findings of different natures.
cat > "$RA/rev.json" <<'JSON'
[{"lens":"semantic:Go","verdict":"fail","note":"looked at the fixture",
  "findings":[{"id":"f1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"},
              {"id":"f2","severity":"low","nature":"quality","file":"b.go","claim":"naming"}]}]
JSON
N=$(run "$RA" audit record --phase review --results "$RA/rev.json")
eq "two findings go to dedupe before anything is paid to verify them" "dedupe|1" \
   "$(printf '%s' "$N" | jq -r '[.next.phase, (.next.spawn|length|tostring)] | join("|")')"
printf '{"clusters":[{"ids":["f1"]},{"ids":["f2"]}]}' > "$RA/dd.json"
N=$(run "$RA" audit record --phase dedupe --results "$RA/dd.json")
# The one failure this stage must not have: a grouping that loses an id would delete a
# defect permanently, so an incomplete one is dropped rather than trusted.
printf '{"clusters":[{"ids":["f1"]}]}' > "$RA/bad.json"
eq "a grouping that drops a finding is refused, and both still get verified" "2|true" \
   "$(run "$RA" audit begin --base main --restart >/dev/null 2>&1
      run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
      run "$RA" audit record --phase review --results "$RA/rev.json" >/dev/null 2>&1
      run "$RA" audit record --phase dedupe --results "$RA/bad.json" \
      | jq -r '[(.next.spawn|length|tostring), ([.next.spawn[].id]|join(",")|contains("f1")|tostring)] | join("|")')"
# Rebuild the round the following cases continue from.
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
run "$RA" audit record --phase review --results "$RA/rev.json" >/dev/null 2>&1
N=$(run "$RA" audit record --phase dedupe --results "$RA/dd.json")
eq "a runtime claim gets a tree, a non-test quality claim does not" "worktree|none" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[0].isolation, .next.spawn[1].isolation] | join("|")')"
eq "and refute runs them concurrently" "true|refute" \
   "$(printf '%s' "$N" | jq -r '[(.next.concurrent|tostring), .next.phase] | join("|")')"

# A blocked refuter has refuted nothing; a refuting one carries the claim out.
cat > "$RA/vd.json" <<'JSON'
[{"finding_id":"f1","refuted":false,"basis":"ran it, it broke"},
 {"finding_id":"f2","refuted":true,"basis":"the rule does not exist"}]
JSON
N=$(run "$RA" audit record --phase refute --results "$RA/vd.json")
eq "the report is handed what survived and what did not" "report|true|true" \
   "$(printf '%s' "$N" | jq -r '[.next.phase, (.next.spawn[0].prompt | contains("SURVIVED refutation (1)") | tostring), (.next.spawn[0].prompt | contains("REFUTED and dropped (1)") | tostring)] | join("|")')"
eq "a lens note reaches the report rather than dying with the lens" "true" \
   "$(printf '%s' "$N" | jq -r '.next.spawn[0].prompt | contains("looked at the fixture") | tostring')"
eq "and so does each change that a test caught, so that a gap does not say nobody tried it" "true" \
   "$(printf '%s' "$N" | jq -r '.next.spawn[0].prompt | contains("KILLED:\n  a.go:3 BRANCH_IF: { f() } -> {} — --- FAIL: TestF (0.00s)\n") | tostring')"
printf '{"findings":[],"summary":"done"}' > "$RA/rep.json"
N=$(run "$RA" audit record --phase report --results "$RA/rep.json")
eq "the round ends pointing at the command that records it" "done|true" \
   "$(printf '%s' "$N" | jq -r '[.next.phase, (.next.record_with | contains("clerk audit round") | tostring)] | join("|")')"

# The report agent writes grades. The finding itself — claim, file, lens, evidence — is in
# the ledger already, and clerk joins it onto the grade.
report_row() {  # <id> <jq expression over that row>
  run "$RA" audit status | jq -r --arg id "$1" "[.live.report.findings[] | select(.id == \$id)][0] | $2"
}
eq "a survivor the report leaves out is still reported, at its lens's grade, with its refuter's evidence" \
   "high|a.go|boom|semantic:Go|true|ran it, it broke" \
   "$(report_row f1 '[.severity, .file, .claim, .lens, (.ungraded|tostring), .evidence] | join("|")')"
eq "and a refuted one is not" "0" \
   "$(run "$RA" audit status | jq -r '[.live.report.findings[] | select(.id=="f2")] | length')"
to_report() {  # <scope file> <verdicts file> <report file> [review file]
  run "$RA" audit begin --base main --restart >/dev/null 2>&1
  run "$RA" audit record --phase scope --results "$1" >/dev/null 2>&1
  run "$RA" audit record --phase review --results "${4:-$RA/rev.json}" >/dev/null 2>&1
  run "$RA" audit record --phase dedupe --results "$RA/dd.json" >/dev/null 2>&1
  run "$RA" audit record --phase refute --results "$2" >/dev/null 2>&1
  run "$RA" audit record --phase report --results "$3" >/dev/null 2>&1
}
printf '{"findings":[{"id":"f1","severity":"medium","confidence":"confirmed","note":"bounded to one retry"},{"id":"ghost","severity":"high","confidence":"confirmed"}],"coverage_gaps":["nobody ran the e2e"],"summary":"s"}' > "$RA/rep2.json"
jq '.[0].findings[0].mutant_id = "a.go:F:BRANCH_IF#1"' "$RA/rev.json" > "$RA/rev-mutant.json"
printf 'LIVED: a.go:3 BRANCH_IF: { return 1 } -> {}\n' > "$MA/rerun_out"; printf '10' > "$MA/rerun_exit"
to_report "$RA/scope.json" "$RA/vd.json" "$RA/rep2.json" "$RA/rev-mutant.json"
rm -f "$MA/rerun_out" "$MA/rerun_exit"
eq "a finding that names a mutant row keeps the id of the row in the report" "a.go:F:BRANCH_IF#1" \
   "$(report_row f1 '.mutant_id')"
to_report "$RA/scope.json" "$RA/vd.json" "$RA/rep2.json"
eq "a grade lands on the finding clerk holds, and its note joins the evidence" "medium|boom|true|null" \
   "$(report_row f1 '[.severity, .claim, (.evidence | contains("bounded to one retry") and contains("ran it, it broke") | tostring), (.ungraded|tostring)] | join("|")')"
eq "an id the report invents is dropped, and its gaps and summary are kept" "1|nobody ran the e2e|s" \
   "$(run "$RA" audit status | jq -r '.live.report | [(.findings|length|tostring), .coverage_gaps[0], .summary] | join("|")')"
cat > "$RA/vd-blocked.json" <<'JSON'
[{"finding_id":"f1","refuted":false,"blocked":true,"basis":"no go toolchain"},
 {"finding_id":"f2","refuted":true,"basis":"the rule does not exist"}]
JSON
printf '{"findings":[{"id":"f1","severity":"high","confidence":"confirmed"}],"coverage_gaps":[],"summary":"s"}' > "$RA/rep3.json"
to_report "$RA/scope.json" "$RA/vd-blocked.json" "$RA/rep3.json"
eq "a survivor nobody could check stays plausible whatever the grade says, and says it was not executed" "plausible|true" \
   "$(report_row f1 '[.confidence, (.evidence | startswith("NOT EXECUTED")|tostring)] | join("|")')"
jq '.mechanical_ran = true | .mechanical = [{"file":"b.go","line":3,"rule":"comment-restates","message":"restates the code"}]' \
   "$RA/scope.json" > "$RA/scope-lint.json"
to_report "$RA/scope-lint.json" "$RA/vd.json" "$RA/rep2.json"
eq "what clerk lint found is added by clerk, confirmed, under its own lens" "clerk-lint|confirmed|restates the code" \
   "$(run "$RA" audit status | jq -r '[.live.report.findings[] | select(.lens=="clerk-lint")][0] | [.lens, .confidence, .claim] | join("|")')"

# Quality claims settled by reading share one reader, grouped by file. A runtime claim and
# a claim about a test keep a refuter each.
cat > "$RA/rev-q.json" <<'JSON'
[{"lens":"semantic:Go","verdict":"fail","findings":[
  {"id":"r1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"},
  {"id":"q1","severity":"low","nature":"quality","file":"b.go","claim":"a name"},
  {"id":"q2","severity":"low","nature":"quality","file":"c.go","claim":"a comment"},
  {"id":"q3","severity":"low","nature":"quality","file":"b.go","claim":"another name"},
  {"id":"t1","severity":"low","nature":"quality","file":"a_test.go","claim":"a vacuous test"},
  {"id":"t2","severity":"low","nature":"quality","file":"svc/tests/test_a.py","claim":"a vacuous Python test"},
  {"id":"t3","severity":"low","nature":"quality","file":"svc/conftest.py","claim":"a fixture that hides a failure"}]}]
JSON
printf '{"clusters":[{"ids":["r1"]},{"ids":["q1"]},{"ids":["q2"]},{"ids":["q3"]},{"ids":["t1"]},{"ids":["t2"]},{"ids":["t3"]}]}' > "$RA/dd-q.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
run "$RA" audit record --phase review --results "$RA/rev-q.json" >/dev/null 2>&1
N=$(run "$RA" audit record --phase dedupe --results "$RA/dd-q.json")
eq "quality claims settled by reading share one reader; runtime and test claims keep their own" \
   "refute:r1,refute:t1,refute:t2,refute:t3,refute:quality-batch-1|q1,q3,q2|none|VERDICTS_SCHEMA" \
   "$(printf '%s' "$N" | jq -r '[([.next.spawn[].id] | join(",")), (.next.spawn[4].finding_ids | join(",")), .next.spawn[4].isolation, .next.spawn[4].schema_name] | join("|")')"
cat > "$RA/vd-q.json" <<'JSON'
[{"finding_id":"r1","refuted":false,"basis":"ran it"},
 {"finding_id":"t1","refuted":true,"basis":"the test fails with the feature removed"},
 {"finding_id":"t2","refuted":true,"basis":"the test fails with the feature removed"},
 {"finding_id":"t3","refuted":true,"basis":"the fixture lets the failure through"},
 {"verdicts":[{"finding_id":"q1","refuted":true,"basis":"no such rule"},
              {"finding_id":"q3","refuted":false,"basis":"naming.md line 12"}]}]
JSON
N=$(run "$RA" audit record --phase refute --results "$RA/vd-q.json")
eq "a batched reply is read as one verdict per claim" "report|true|true" \
   "$(printf '%s' "$N" | jq -r '[.next.phase, (.next.spawn[0].prompt | contains("SURVIVED refutation (3)") | tostring), (.next.spawn[0].prompt | contains("REFUTED and dropped (4)") | tostring)] | join("|")')"
printf '{"findings":[],"coverage_gaps":[],"summary":"s"}' > "$RA/rep-q.json"
run "$RA" audit record --phase report --results "$RA/rep-q.json" >/dev/null 2>&1
eq "a claim no verdict came back for is reported as unchecked, not as confirmed" "plausible" \
   "$(report_row q2 '.confidence')"

# A claim that names a mutation is settled by clerk with mutants, and only the rest get agents.
cat > "$RA/rev-m.json" <<'JSON'
[{"lens":"tests:Go","verdict":"fail","findings":[
  {"id":"m1","severity":"medium","nature":"quality","file":"a.go","claim":"no test pins the branch","mutant_id":"a.go:F:BRANCH_IF#1"},
  {"id":"m2","severity":"medium","nature":"quality","file":"a_test.go","claim":"the test passes without the check","mutation":{"file":"a.go","old":"x","new":"y"}},
  {"id":"m3","severity":"medium","nature":"quality","file":"a_test.go","claim":"the test passes without the sum","mutation":{"file":"a.go","old":"p","new":"q"}},
  {"id":"m4","severity":"medium","nature":"quality","file":"a_test.go","claim":"an edit that does not build","mutation":{"file":"a.go","old":"r","new":"s"}},
  {"id":"r1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"}]}]
JSON
cat > "$MA/settle.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:F:PROPOSED#100001","file":"a.go","line":4,"status":"LIVED","operator":"PROPOSED","original":"x","replacement":"y","bug":"m2","refs":["m2"]},
 {"id":"a.go:F:PROPOSED#100002","file":"a.go","line":6,"status":"KILLED","operator":"PROPOSED","original":"p","replacement":"q","bug":"m3","refs":["m3"],"detail":"--- FAIL: TestSum (0.00s)"},
 {"id":"a.go:F:PROPOSED#100003","file":"a.go","line":8,"status":"NOT VIABLE","operator":"PROPOSED","original":"r","replacement":"s","bug":"m4","refs":["m4"]}],
 "proposals":{"accepted":3,"rejected":[]}}
EOF
printf 'LIVED: a.go:3 BRANCH_IF: { return 1 } -> {}\n' > "$MA/rerun_out"; printf '10' > "$MA/rerun_exit"
mstub 0 "$MA/empty.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
run "$RA" audit record --phase review --results "$RA/rev-m.json" >/dev/null 2>&1
printf '{"clusters":[{"ids":["m1"]},{"ids":["m2"]},{"ids":["m3"]},{"ids":["m4"]},{"ids":["r1"]}]}' > "$RA/dd-m.json"
mstub 0 "$MA/settle.json"
N=$(run "$RA" audit record --phase dedupe --results "$RA/dd-m.json")
eq "clerk settles the claims that name a mutation; one that does not build and a runtime claim keep their agents" \
   "m1,m2,m3|refute:m4,refute:r1" \
   "$(printf '%s' "$N" | jq -r '[(.next.settled_by_clerk | join(",")), ([.next.spawn[].id] | join(","))] | join("|")')"
eq "the edits run once, as proposals only, on any line, with no caller gaps" "true|true|false" \
   "$(grep -qx -- --operators=none "$MA/argv" && echo true || echo false)|$(grep -qx -- --proposals-anywhere "$MA/argv" && echo true || echo false)|$(grep -qx -- --caller-gaps "$MA/argv" && echo true || echo false)"
printf '[{"finding_id":"m4","refuted":true,"basis":"could not build it"},{"finding_id":"r1","refuted":false,"basis":"ran it"}]' > "$RA/vd-m.json"
N=$(run "$RA" audit record --phase refute --results "$RA/vd-m.json")
eq "clerk's verdicts join the agents': the lived ones survive, the killed one is refuted" "report|true|true" \
   "$(printf '%s' "$N" | jq -r '[.next.phase, (.next.spawn[0].prompt | contains("SURVIVED refutation (3)") | tostring), (.next.spawn[0].prompt | contains("REFUTED and dropped (2)") | tostring)] | join("|")')"
eq "clerk counts the claims it tried, how many it refuted and how many stood, and the time" "4|1|2|number" \
   "$(run "$RA" audit status | jq -r '.live.clerk_settled | [.tried, .refuted, .stood, (.seconds|type)] | map(tostring) | join("|")')"
eq "and each verdict says what mutants did" "true|true" \
   "$(run "$RA" audit status | jq -r '[(.live.verdicts[] | select(.finding_id=="m3") | .basis | contains("KILLED at a.go:6: --- FAIL: TestSum")), (.live.verdicts[] | select(.finding_id=="m1") | .basis | contains("LIVED: a.go:3"))] | map(tostring) | join("|")')"
mstub 0 "$MA/empty.json"

# Fix-scoped narrowing, the three cases that must not narrow.
narrow() {  # <fixed-file args...> -> the lens keys that would run
  run "$RA" audit begin --base main --restart >/dev/null 2>&1
  run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
  run "$RA" audit begin --base main --restart "$@" >/dev/null 2>&1
  run "$RA" audit record --phase scope --results "$RA/scope.json" \
    | jq -r '[.next.spawn[].id | sub("^review:";"")] | join(",")'
}
eq "fixes in one language drop the other language's panel" "semantic:Go" \
   "$(narrow --fixed-file a.go)"
eq "fixes spanning both languages narrow nothing" "semantic:Go,semantic:JavaScript/TypeScript" \
   "$(narrow --fixed-file a.go --fixed-file x.js)"
eq "fixes touching a file no language owns narrow nothing" "semantic:Go,semantic:JavaScript/TypeScript" \
   "$(narrow --fixed-file docs/readme.md)"
eq "and the held-back lens says why" "true" \
   "$(run "$RA" audit begin --base main --restart --fixed-file a.go >/dev/null 2>&1
      run "$RA" audit record --phase scope --results "$RA/scope.json" \
      | jq -r '[.next.held_back[] | select(test("held back: nothing this round"))] | length > 0 | tostring')"

# A secondary language with too little to own does not buy a panel.
cat > "$RA/thin.json" <<'JSON'
{"base":"abc","head":"def","summary":"mostly go","files":["a.go","b.go","c.go","x.js"],
 "languages":["Go","JavaScript/TypeScript"],
 "by_language":[{"language":"Go","files":["a.go","b.go","c.go"]},
                {"language":"JavaScript/TypeScript","files":["x.js"]}],
 "signals":{"tests_changed":false,"concurrency":false,"performance":false}}
JSON
run "$RA" audit begin --base main --restart >/dev/null 2>&1
N=$(run "$RA" audit record --phase scope --results "$RA/thin.json")
eq "one file in a secondary language is read by hand, not by a panel" "semantic:Go" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[].id | sub("^review:";"")] | join(",")')"
eq "and the reader is told which files nobody reviewed" "true" \
   "$(printf '%s' "$N" | jq -r '[.next.held_back[] | select(test("too few to earn a panel"))] | length > 0 | tostring')"

# A file no language owns is still where a criterion can land: a README that documents a
# step, a workflow that must not build the thing. The semantic lens of the first language
# owns those files and judges there whether what the request asked for is guarded.
cat > "$RA/docs.json" <<'JSON'
{"base":"abc","head":"def","summary":"go plus a readme","files":["a.go","b.go","c.go","README.md",".github/workflows/ci.yml"],
 "languages":["Go"],
 "by_language":[{"language":"Go","files":["a.go","b.go","c.go"]}],
 "signals":{"tests_changed":false,"concurrency":false,"performance":false}}
JSON
run "$RA" audit begin --base main --restart >/dev/null 2>&1
N=$(run "$RA" audit record --phase scope --results "$RA/docs.json")
eq "files no language owns earn no lens of their own" "semantic:Go" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[].id | sub("^review:";"")] | join(",")')"
eq "the semantic lens of the first language reads them, with what to judge there" "true" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[] | select(.id == "review:semantic:Go")][0].prompt | (contains("README.md") and contains(".github/workflows/ci.yml") and contains("FRAGMENT semantic-unowned")) | tostring')"
eq "in a change of two languages, it holds them in its remit, and the other lens does not" "true|false" \
   "$(cd "$LIB" && python3 -c '
import clerk.procedures.audit_panel as p
scope = {"base": "a", "head": "b", "summary": "s", "files": ["a.go", "b.go", "c.go", "x.js", "y.js", "z.js", "README.md"],
         "languages": ["Go", "JavaScript/TypeScript"],
         "by_language": [{"language": "Go", "files": ["a.go", "b.go", "c.go"]},
                         {"language": "JavaScript/TypeScript", "files": ["x.js", "y.js", "z.js"]}], "signals": {}}
lenses, _ = p.build_panel(scope, p.load_prompts())
prompt = {l["key"]: l["prompt"] for l in lenses}
remit = lambda key: prompt[key].split("YOUR REMIT")[1].split("Context, not remit")[0]
print("|".join(str("README.md" in remit(k)).lower() for k in ("semantic:Go", "semantic:JavaScript/TypeScript")))
')"
jq '.files += ["README.md"]' "$RA/scope.json" >| "$RA/scope-readme.json"
eq "a fix in one of those files keeps the semantic lens of the first language, and drops the other" "semantic:Go" \
   "$(run "$RA" audit begin --base main --restart >/dev/null 2>&1
      run "$RA" audit record --phase scope --results "$RA/scope-readme.json" >/dev/null 2>&1
      run "$RA" audit begin --base main --restart --fixed-file README.md >/dev/null 2>&1
      run "$RA" audit record --phase scope --results "$RA/scope-readme.json" | jq -r '[.next.spawn[].id | sub("^review:";"")] | join(",")')"
eq "a diff every changed file of which a language owns gets no such text" "false" \
   "$(run "$RA" audit begin --base main --restart >/dev/null 2>&1
      run "$RA" audit record --phase scope --results "$RA/scope.json" \
      | jq -r '[.next.spawn[] | select(.id == "review:semantic:Go")][0].prompt | contains("FRAGMENT semantic-unowned") | tostring')"

# A finding the author declined last round is settled. A lens that raises it again —
# by the same id, or reworded — is dropped before anyone is paid to refute it.
run "$RA" audit begin --base main --restart \
    --recheck '[{"id":"g1","claim":"the reactor wiring is provably always empty on the automatic path","decision":"declined","note":"by design"}]' >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
cat > "$RA/review.json" <<'JSON'
[{"lens":"semantic:Go","verdict":"fail","findings":[{"id":"g1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"}],"note":null},
 {"lens":"tests:Go","verdict":"fail","findings":[{"id":"reactor-wiring-always-empty","severity":"medium","nature":"runtime","file":"a.go","claim":"the reactor wiring on the automatic path is provably always empty"}],"note":null},
 {"lens":"guidelines:Go","verdict":"fail","findings":[{"id":"g2","severity":"low","nature":"quality","file":"b.go","claim":"meh"}],"note":null}]
JSON
RV=$(run "$RA" audit record --phase review --results "$RA/review.json")
eq "a finding that restates a declined one is dropped, whether by its id or by its wording" "g1,reactor-wiring-always-empty" \
   "$(printf '%s' "$RV" | jq -r '[.suppressed[].id] | join(",")')"
eq "and what remains goes straight to refutation" "refute|refute:g2" \
   "$(printf '%s' "$RV" | jq -r '[.next.phase, .next.spawn[].id] | join("|")')"
eq "the drop is said where the report reads it, not hidden" "2" \
   "$(run "$RA" audit status | jq -r '[.live.lens_notes[] | select(contains("dropped as settled"))] | length')"

# Two lenses raising one id is one defect; no grouping agent is paid to say so.
run "$RA" audit begin --base main --restart --test-commands '{"Go":"go test ./..."}' >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
cat > "$RA/review2.json" <<'JSON'
[{"lens":"semantic:Go","verdict":"fail","findings":[{"id":"g1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"}],"note":null},
 {"lens":"guidelines:Go","verdict":"fail","findings":[{"id":"G1","severity":"medium","nature":"runtime","file":"a.go","claim":"boom again"}],"note":null}]
JSON
RV=$(run "$RA" audit record --phase review --results "$RA/review2.json")
eq "one id raised by two lenses is one finding, carrying both lenses, with no dedupe pass" "1|refute|semantic:Go + guidelines:Go" \
   "$(printf '%s' "$RV" | jq -r '[(.premerged|tostring), .next.phase] | join("|")')|$(run "$RA" audit status | jq -r '.live.candidates[0].lens')"
eq "a refuter given a worktree may edit it and run the repo's tests, vet and build" "true" \
   "$(printf '%s' "$RV" | jq -r '.next.spawn[0].allowed_tools | (index("Edit") != null) and (index("Bash(go test:*)") != null) and (index("Bash(go vet:*)") != null) and (index("Bash(clerk:*)") != null)')"

# A lens with a checkout of its own can show a runtime claim with a run, and a claim that
# carries that run goes to no refuter: its output is its evidence.
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
cat > "$RA/review-shown.json" <<'JSON'
[{"lens":"semantic:Go","verdict":"fail","findings":[
  {"id":"r1","severity":"medium","nature":"runtime","file":"a.go","claim":"boom","reproduction":{"command":"go test -run TestBoom ./...","output":"--- FAIL: TestBoom"}},
  {"id":"r2","severity":"medium","nature":"runtime","file":"b.go","claim":"bang"},
  {"id":"r3","severity":"low","nature":"quality","file":"c.go","claim":"a name","reproduction":{"command":"go vet ./...","output":"ok"}}],"note":null}]
JSON
run "$RA" audit record --phase review --results "$RA/review-shown.json" >/dev/null
printf '{"clusters":[{"ids":["r1"]},{"ids":["r2"]},{"ids":["r3"]}]}' >| "$RA/dedupe-shown.json"
RV=$(run "$RA" audit record --phase dedupe --results "$RA/dedupe-shown.json")
eq "a runtime claim that its lens reproduced goes to no refuter, and a quality claim with a run still does" "refute:r2,refute:r3" \
   "$(printf '%s' "$RV" | jq -r '[.next.spawn[].id] | sort | join(",")')"
printf '[{"finding_id":"r2","refuted":false,"basis":"ran it"},{"finding_id":"r3","refuted":false,"basis":"naming.md line 3"}]' >| "$RA/refute-shown.json"
run "$RA" audit record --phase refute --results "$RA/refute-shown.json" >/dev/null
printf '{"findings":[{"id":"r1"},{"id":"r2"},{"id":"r3"}],"coverage_gaps":[],"summary":"s"}' >| "$RA/report-shown.json"
run "$RA" audit record --phase report --results "$RA/report-shown.json" >/dev/null
eq "and the report keeps it as confirmed, with the run as its evidence" "confirmed|true" \
   "$(run "$RA" audit status | jq -r '.live.report.findings[] | select(.id == "r1") | [.confidence, (.evidence | contains("go test -run TestBoom") and contains("--- FAIL: TestBoom") | tostring)] | join("|")')"

# The runner: the loop is a program, so the plan can be inspected without spending
# anything, and the executor's parsing is tested against replies rather than agents.
run "$RA" audit begin --base main --restart >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope.json" >/dev/null 2>&1
DR=$(run "$RA" audit run --dry-run)
eq "a dry run reports the phase it would spawn and spawns nothing" "true|review|2" \
   "$(printf '%s' "$DR" | jq -r '[(.dry_run|tostring), .phase, (.plan[0].jobs|length|tostring)] | join("|")')"
eq "and names the agent behind each job" "go-semantic-reviewer" \
   "$(printf '%s' "$DR" | jq -r '.plan[0].jobs[0].agent')"
# A headless session has nobody to answer a permission prompt, so what a job may run is
# said up front: clerk always, the repo's test command by its leading words, and a
# checkout's edits only for the agent that was given one.
eq "every job may run clerk without asking, and a lens with a checkout of its own may edit it" "true|worktree|true" \
   "$(printf '%s' "$DR" | jq -r '[([.plan[0].jobs[].allowed_tools | index("Bash(clerk:*)") != null] | all), .plan[0].jobs[0].isolation, (.plan[0].jobs[0].allowed_tools | index("Edit") != null)] | map(tostring) | join("|")')"
eq "a Go diff gets no Mix command" "false" \
   "$(printf '%s' "$DR" | jq -r '.plan[0].jobs[0].allowed_tools | index("Bash(mix test:*)") != null')"
# A Mix project's suite often runs through `make test`, and a refuter proves a claim with one
# test file, so an Elixir diff may also run `mix test` and `mix compile`.
jq '.languages = ["Elixir"] | .by_language = [{language: "Elixir", files: ["lib/a.ex"]}] | .files = ["lib/a.ex"]' \
   "$RA/scope.json" > "$RA/scope-ex.json"
run "$RA" audit begin --base main --restart --test-commands '{"default":"make test"}' >/dev/null 2>&1
run "$RA" audit record --phase scope --results "$RA/scope-ex.json" >/dev/null 2>&1
DRX=$(run "$RA" audit run --dry-run)
eq "an Elixir diff lets each job run one test file and the build, beside the repo's test command" "true|true|true" \
   "$(printf '%s' "$DRX" | jq -r '.plan[0].jobs[0].allowed_tools | [index("Bash(make test:*)") != null, index("Bash(mix test:*)") != null, index("Bash(mix compile:*)") != null] | map(tostring) | join("|")')"
# A sign-in or a session is reviewed for what an attacker reaches, by one reviewer for every
# language, only when the scoping pass found such code in the diff.
run "$RA" audit begin --base main --restart >/dev/null 2>&1
NN=$(run "$RA" audit record --phase scope --results "$RA/scope.json")
eq "a diff with no security signal names the lens it did not run, and why" "false|1" \
   "$(printf '%s' "$NN" | jq -r '[([.next.spawn[].id] | index("review:security") != null | tostring), ([.next.held_back[] | select(startswith("security — the diff does not touch"))] | length | tostring)] | join("|")')"
jq '.signals.security = true' "$RA/scope.json" > "$RA/scope-sec.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
NS=$(run "$RA" audit record --phase scope --results "$RA/scope-sec.json")
eq "a diff with one earns one security lens, on the security reviewer, with its own lens text" "security-reviewer|true|1" \
   "$(printf '%s' "$NS" | jq -r '[.next.spawn[] | select(.id == "review:security")] | [.[0].agent, (.[0].prompt | contains("FRAGMENT lens-security") | tostring), (length | tostring)] | join("|")')"
eq "with no harness on PATH a real run refuses rather than hanging" "3" \
   "$(CLERK_HARNESS_CMD= PATH=/usr/bin:/bin rc "$RA" audit run)"
for flag in -h --help; do
  HO=$(CLERK_HARNESS_CMD= PATH=/usr/bin:/bin run "$RA" audit run "$flag" 2>&1); HC=$?
  eq "audit run $flag prints the usage and starts no round" "0|1" \
     "$HC|$(printf '%s' "$HO" | grep -c '^USAGE')"
done
eq "a word after the verb that no verb takes is refused, not run as a round" "2" \
   "$(CLERK_HARNESS_CMD= PATH=/usr/bin:/bin rc "$RA" audit run 3)"

# A whole round driven end to end. The harness is a stub that answers from the prompt it
# is handed, so the loop, the retry and every phase hand-off are exercised for nothing.
FAKE=$(cd "$(mktemp -d)" && pwd -P)
cat > "$FAKE/claude" <<'STUB'
#!/usr/bin/env bash
ARGS="$*"
p=$(cat)
# Answers in whichever format it was asked for, so the streamed path — and the tool
# lines the progress log is made of — are exercised rather than assumed.
emit() {
  case "$ARGS" in
    *stream-json*)
      printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"a.go"}}]}}\n'
      printf '{"type":"result","subtype":"success","is_error":false,"result":%s,"total_cost_usd":0.01}\n' "$(jq -Rs . <<< "$1")" ;;
    *) printf '{"is_error":false,"total_cost_usd":0.01,"result":%s}\n' "$(jq -Rs . <<< "$1")" ;;
  esac
}
case "$p" in
  *"FRAGMENT scope-open"*)
    emit '{"base":"abc","head":"def","summary":"s","files":["a.go","b.go","c.go"],"languages":["Go"],"by_language":[{"language":"Go","files":["a.go","b.go","c.go"]}],"signals":{"tests_changed":false,"concurrency":true,"performance":false},"has_code":true}' ;;
  *"FRAGMENT lens-semantic"*)
    # Slower than the lens submitted after it, which is the only way a fixture can show
    # that a phase reports on completion rather than in the order it queued.
    sleep 1
    emit 'Here you go:
```json
{"verdict":"fail","findings":[{"id":"g1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"}],"note":null}
```' ;;
  *"FRAGMENT refute-open"*) emit '{"finding_id":"g1","refuted":false,"blocked":false,"basis":"ran it"}' ;;
  *"FRAGMENT report-open"*) emit '{"findings":[{"id":"g1"}],"coverage_gaps":[],"summary":"one real defect"}' ;;
  *"FRAGMENT lens-concurrency"*) emit 'not json at all' ;;
  *) emit '{"verdict":"pass","findings":[],"note":null}' ;;
esac
STUB
chmod +x "$FAKE/claude"

run "$RA" audit begin --base main --restart >/dev/null 2>&1
RR=$(PATH="$FAKE:$PATH" run "$RA" audit run --restart)
eq "the runner walks every phase without a model driving it" "true|scope,review,refute,report" \
   "$(printf '%s' "$RR" | jq -r '[(.ran|tostring), ([.phases[].phase]|join(","))] | join(",")' | sed 's/^true,/true|/')"
eq "it reports what the round cost" "true" \
   "$(printf '%s' "$RR" | jq -r '(.cost_usd > 0) | tostring')"
eq "the report it ends on is the agent's, not a summary of one" "one real defect" \
   "$(printf '%s' "$RR" | jq -r '.report.summary')"
eq "one finding needs no dedupe pass, so none is paid for" "false" \
   "$(printf '%s' "$RR" | jq -r '[.phases[].phase] | contains(["dedupe"]) | tostring')"
# The concurrency lens in the stub never returns JSON: it must exhaust its retries and be
# named, not quietly drop out of a panel the reader thinks ran whole.
eq "a lens that never returns usable JSON is reported as failed" "review:concurrency" \
   "$(printf '%s' "$RR" | jq -r '[.phases[] | select(.phase=="review") | .failed[]] | join(",")')"

# A batched reader that answers for some of its claims and not for the others: the rest
# are kept as not executed, and the one it refuted is gone.
FAKE3=$(cd "$(mktemp -d)" && pwd -P)
cat > "$FAKE3/claude" <<'STUB'
#!/usr/bin/env bash
ARGS="$*"
p=$(cat)
emit() {
  case "$ARGS" in
    *stream-json*)
      printf '{"type":"result","subtype":"success","is_error":false,"result":%s,"total_cost_usd":0.01}\n' "$(jq -Rs . <<< "$1")" ;;
    *) printf '{"is_error":false,"total_cost_usd":0.01,"result":%s}\n' "$(jq -Rs . <<< "$1")" ;;
  esac
}
saw() { printf '%s\n' "$1" >> "$(dirname "$0")/spawns"; }
case "$p" in
  *"FRAGMENT scope-open"*)
    emit '{"base":"abc","head":"def","summary":"s","files":["a.go","b.go","c.go"],"languages":["Go"],"by_language":[{"language":"Go","files":["a.go","b.go","c.go"]}],"signals":{"tests_changed":false,"concurrency":true,"performance":false},"has_code":true}' ;;
  *"FRAGMENT lens-semantic"*)
    emit '{"verdict":"fail","findings":[{"id":"g1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"},{"id":"q1","severity":"low","nature":"quality","file":"b.go","claim":"a name"},{"id":"q2","severity":"low","nature":"quality","file":"b.go","claim":"a comment"},{"id":"q3","severity":"low","nature":"quality","file":"c.go","claim":"a doc"}],"note":null}' ;;
  *"FRAGMENT dedupe-open"*) emit '{"clusters":[{"ids":["g1"]},{"ids":["q1"]},{"ids":["q2"]},{"ids":["q3"]}]}' ;;
  *"checks them together"*) saw batch
    emit '{"verdicts":[{"finding_id":"q1","refuted":true,"basis":"no such rule"},{"finding_id":"q2","refuted":false,"basis":"comments.md line 4"}]}' ;;
  *"FRAGMENT refute-open"*) saw refute; emit '{"finding_id":"g1","refuted":false,"blocked":false,"basis":"ran it"}' ;;
  *"FRAGMENT report-open"*)
    emit '{"findings":[{"id":"g1","severity":"high","confidence":"confirmed"},{"id":"q2","severity":"low","confidence":"confirmed"}],"coverage_gaps":[],"summary":"graded"}' ;;
  *) emit '{"verdict":"pass","findings":[],"note":null}' ;;
esac
STUB
chmod +x "$FAKE3/claude"
: > "$FAKE3/spawns"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
RB=$(PATH="$FAKE3:$PATH" run "$RA" audit run --restart --quiet 2>/dev/null)
eq "three quality claims on two files cost one reader, and the runtime claim its own refuter" "1|1" \
   "$(grep -c '^batch$' "$FAKE3/spawns" | tr -d ' ')|$(grep -c '^refute$' "$FAKE3/spawns" | tr -d ' ')"
eq "a claim the reader refuted is gone from the report" "0" \
   "$(printf '%s' "$RB" | jq -r '[.report.findings[] | select(.id=="q1")] | length')"
eq "a claim it returned no verdict for is kept, as not executed" "plausible|true" \
   "$(printf '%s' "$RB" | jq -r '[.report.findings[] | select(.id=="q3")][0] | [.confidence, (.evidence|startswith("NOT EXECUTED")|tostring)] | join("|")')"
rm -rf "$FAKE3"

# A round after another runs mutants only on the source files that changed after that round,
# and keeps the rows of the other files from it.
AJ="$RA/.git/clerk/runs/story/audit.json"
/bin/cp -f "$AJ" "$RA/audit-before-round-2.json"
python3 - "$AJ" "$(git -C "$RA" rev-parse HEAD)" <<'PY'
import json, sys
path, sha = sys.argv[1], sys.argv[2]
aud = json.load(open(path))
def row(f):
    return {"id": f"{f}:F:BRANCH_IF#1", "file": f, "line": 3, "status": "LIVED", "type": "BRANCH_IF",
            "original": "{ f() }", "replacement": "{}", "bug": None}
aud.update(live=None, rounds=[{"n": 1, "sha": sha}], last_scope={
    "base": "abc", "mutants_ran": True, "mutants_complete": True, "mutants": [row("a.go"), row("b.go")],
    "mutants_kills": [], "mutants_no_tests": [], "caller_gaps": []})
json.dump(aud, open(path, "w"))
PY
printf 'package a\n' > "$RA/a.go"
printf '{"base":"abc","mutants":[{"id":"a.go:F:BRANCH_IF#1","file":"a.go","line":3,"status":"KILLED","operator":"BRANCH_IF","original":"{ f() }","replacement":"{}"}],"callerGaps":[]}\n' > "$MA/round2.json"
mstub 0 "$MA/round2.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
TL=$(run "$RA" audit record --phase scope --results "$RA/scope.json" | jq -r '[.next.spawn[] | select(.id == "review:tests:Go")][0].prompt')
eq "a round after another runs mutants only on the files that changed after it, and keeps the rows of the other files from it" \
   "true|true|false|true|false|true|true" \
   "$(grep -qxF -- --only "$MA/argv" && echo true || echo false)|$(grep -qxF a.go "$MA/argv" && echo true || echo false)|$(grep -qxF b.go "$MA/argv" && echo true || echo false)|$(printf '%s' "$TL" | jq -Rsr 'contains("[b.go:F:BRANCH_IF#1] LIVED b.go:3") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("[a.go:F:BRANCH_IF#1]") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("KILLED:\n  a.go:3 BRANCH_IF") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("the rows of the other files are those of round 1") | tostring')"
/bin/rm -f "$RA/a.go"
mstub 0 "$MA/round2.json"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
TL=$(run "$RA" audit record --phase scope --results "$RA/scope.json" | jq -r '[.next.spawn[] | select(.id == "review:tests:Go")][0].prompt')
eq "with no source file changed after the round before, it runs no mutants and keeps the rows and kills of that round" \
   "false|true|true|true" \
   "$([ -f "$MA/argv" ] && echo true || echo false)|$(printf '%s' "$TL" | jq -Rsr 'contains("[b.go:F:BRANCH_IF#1] LIVED b.go:3") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("KILLED:\n  a.go:3 BRANCH_IF") | tostring')|$(printf '%s' "$TL" | jq -Rsr 'contains("no source file changed after round 1") | tostring')"
# A round after another reviews the fixes since that round, and the files that they changed
# narrow its panel with no --fixed-file.
SINCE=$(git -C "$RA" rev-parse HEAD)
printf 'let x = 1\n' > "$RA/x.js"; git -C "$RA" add x.js; git -C "$RA" commit -qm "Fix x"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
eq "a round after another keeps the round and the commit that its fixes start from" "1|$SINCE" \
   "$(run "$RA" audit status | jq -r '.live.args.since | "\(.round)|\(.sha)"')"
N=$(run "$RA" audit record --phase scope --results "$RA/scope.json")
eq "the files that the fixes changed narrow its panel" "semantic:JavaScript/TypeScript" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[].id | sub("^review:";"")] | join(",")')"
eq "and each lens reviews the fixes, with the diff that holds them" "true" \
   "$(printf '%s' "$N" | jq -r --arg d "\`git diff $SINCE HEAD\`" '.next.spawn[0].prompt | (contains("FRAGMENT fixes") and contains($d)) | tostring')"
git -C "$RA" reset -q --hard HEAD~1
/bin/mv -f "$RA/audit-before-round-2.json" "$AJ"
mstub 0 "$MA/empty.json"

# --------------------------------------------------------------------------------
printf '\naudit precedents — the lenses that judge behaviour get the code the work follows\n'

RP=$(new_repo)
mkdir -p "$RP/lib"
seq 1 300 > "$RP/lib/fold.go"; seq 1 2500 > "$RP/lib/huge.go"; seq 1 20 > "$RP/lib/small.go"
seed "$RP" story '{"patterns_to_follow": ["lib/huge.go", "lib/fold.go:10-40"]}' \
  '{"patterns_to_follow": ["lib/fold.go:10-40", "./lib/fold.go:100-120", "task:1", "lib/gone.go:1-5", "lib/small.go"]}'
commit_all "$RP" "Plan"
run "$RP" step start story --request "a story" >/dev/null 2>&1
git -C "$RP" switch -qc story
run "$RP" step done decompose --tasks-file tasks/story.md >/dev/null 2>&1
printf 'more\n' >> "$RP/lib/small.go"
printf 'package lib\n' > "$RP/lib/new.go"; printf 'package lib\n' > "$RP/lib/new_test.go"
commit_all "$RP" "Work"
SCOPE_P=$(mktemp)
jq -n --arg b "$(git -C "$RP" rev-parse main)" --arg h "$(git -C "$RP" rev-parse HEAD)" \
  '{base: $b, head: $h, summary: "s", files: ["lib/new.go", "lib/new_test.go", "lib/small.go"], languages: ["Go"],
    by_language: [{language: "Go", files: ["lib/new.go", "lib/new_test.go", "lib/small.go"]}],
    signals: {tests_changed: true, concurrency: true, performance: false, design: true}}' >| "$SCOPE_P"
lens_prompt() {  # <reply> <job id>
  printf '%s' "$1" | jq -r --arg id "$2" '.next.spawn[] | select(.id == $id) | .prompt'
}
holds() {  # <text> <line>
  if printf '%s' "$1" | grep -qF -- "$2"; then printf true; else printf false; fi
}

run "$RP" audit begin --base main >/dev/null 2>&1
eq "begin reads the precedents of the bound breakdown, one for each file, and leaves out task:N" \
   "lib/huge.go,lib/fold.go,lib/gone.go,lib/small.go" \
   "$(run "$RP" audit status | jq -r '[.live.args.precedents[].path] | join(",")')"
eq "a range that two tasks name is one range with both tasks" "10-40:1,2|100-120:2" \
   "$(run "$RP" audit status | jq -r '[.live.args.precedents[] | select(.path == "lib/fold.go") | .ranges[]
      | "\(.lines | map(tostring) | join("-")):\(.tasks | map(tostring) | join(","))"] | join("|")')"
eq "a dry run before the scope phase shows the precedents that the round names" \
   "lib/huge.go,lib/fold.go,lib/gone.go,lib/small.go" \
   "$(run "$RP" audit run --dry-run | jq -r '[.precedents[].path] | join(",")')"

mstub 0 "$MA/kills.json"
N=$(run "$RP" audit record --phase scope --results "$SCOPE_P")
P=$(lens_prompt "$N" review:semantic:Go)
eq "the semantic and specialist lenses get a checkout of their own and are told how to use it, and the tests lens does not" \
   "review:semantic:Go=worktree,review:tests:Go=none,review:concurrency=worktree|true|false" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[] | "\(.id)=\(.isolation)"] | join(",")')|$(holds "$P" 'FRAGMENT reproduce')|$(holds "$(lens_prompt "$N" review:tests:Go)" 'FRAGMENT reproduce')"
eq "the semantic lens checks each criterion of the bound breakdown, and the tests lens does not" "true|true|false" \
   "$(holds "$P" 'FRAGMENT criteria')|$(holds "$P" "The breakdown: $RP/tasks/story.md")|$(holds "$(lens_prompt "$N" review:tests:Go)" 'FRAGMENT criteria')"
eq "the concurrency lens gets each change that a test caught too" "true" \
   "$(holds "$(lens_prompt "$N" review:concurrency)" '  a.go:3 BRANCH_IF: { f() } -> {} — --- FAIL: TestF (0.00s)')"
eq "the lenses that judge behaviour get the precedents, and the lenses of names and structure do not" \
   "review:semantic:Go,review:tests:Go,review:concurrency" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[] | select(.prompt | contains("FRAGMENT precedents")) | .id] | join(",")')"
eq "each precedent is a file with its lines and the tasks that name them" "true" \
   "$(holds "$P" '  lib/fold.go: lines 10-40 (tasks 1, 2), lines 100-120 (task 2)')"
eq "the prompt names the breakdown, which can explain a difference" "true" \
   "$(holds "$P" "The breakdown is $RP/tasks/story.md.")"
eq "a precedent that the diff changes is read at the base" "true" \
   "$(holds "$P" "  lib/small.go: the whole file (task 2) — the diff changes this file, so read it at the base: \`git show $(git -C "$RP" rev-parse main):lib/small.go\`")"
eq "a precedent that is not at the base is held back, and the round says so" "1|false" \
   "$(printf '%s' "$N" | jq -r '[.next.held_back[] | select(startswith("precedent lib/gone.go — not in the repository at the base"))] | length')|$(holds "$P" 'lib/gone.go')"
eq "a precedent past the line limit is held back, and a later one that fits is still given" "1|true" \
   "$(printf '%s' "$N" | jq -r '[.next.held_back[] | select(startswith("precedent lib/huge.go — it names 2500 lines"))] | length')|$(holds "$P" '  lib/small.go:')"
eq "a dry run after the scope phase shows which precedents each lens prompt carries" \
   "semantic:Go=lib/fold.go,lib/small.go" \
   "$(run "$RP" audit run --dry-run | jq -r '[.plan[0].jobs[] | select(.id == "review:semantic:Go")
      | "\(.id | sub("^review:"; ""))=\(.precedents | join(","))"] | join("|")')"

REV_P=$(mktemp)
printf '[{"lens":"semantic:Go","verdict":"fail","findings":[{"id":"p1","severity":"high","nature":"runtime","file":"lib/new.go","claim":"lib/new.go leaves out what lib/fold.go:10-40 adds"}]}]' >| "$REV_P"
eq "a refuter reads the precedent that the claim names, and gets no list of precedents" "refute|false" \
   "$(run "$RP" audit record --phase review --results "$REV_P" | jq -r '[.next.phase, (.next.spawn[0].prompt | contains("FRAGMENT precedents") | tostring)] | join("|")')"

run "$RP" audit begin --base main --restart --fixed-file lib/new.go >/dev/null 2>&1
eq "a fix-scoped re-audit reads the breakdown again and keeps the precedents" "true" \
   "$(holds "$(lens_prompt "$(run "$RP" audit record --phase scope --results "$SCOPE_P")" review:semantic:Go)" '  lib/fold.go: lines 10-40')"

run "$RP" audit begin --base main --restart --precedent lib/fold.go:200-210 >/dev/null 2>&1
eq "a --precedent comes first, and a file that the breakdown also names keeps both sets of lines" \
   "lib/fold.go,lib/huge.go|200-210:" \
   "$(run "$RP" audit status | jq -r '[.live.args.precedents[].path][0:2] | join(",")')|$(run "$RP" audit status | jq -r '.live.args.precedents[0].ranges[-1] | "\(.lines | map(tostring) | join("-")):\(.tasks | join(","))"')"
eq "--precedent refuses a task:N entry, which names no file" "2" \
   "$(rc "$RP" audit begin --base main --restart --precedent task:1)"

RQ=$(new_repo)
mkdir -p "$RQ/lib"; seq 1 50 > "$RQ/lib/x.go"; commit_all "$RQ" "Add x"
git -C "$RQ" switch -qc work
printf 'package lib\n' > "$RQ/lib/y.go"; commit_all "$RQ" "Add y"
SCOPE_Q=$(mktemp)
jq -n --arg b "$(git -C "$RQ" rev-parse main)" --arg h "$(git -C "$RQ" rev-parse HEAD)" \
  '{base: $b, head: $h, summary: "s", files: ["lib/y.go"], languages: ["Go"],
    by_language: [{language: "Go", files: ["lib/y.go"]}],
    signals: {tests_changed: false, concurrency: false, performance: false, design: false}}' >| "$SCOPE_Q"
run "$RQ" audit begin --base main --precedent lib/x.go:3-7 --precedent lib/x.go:9 >/dev/null 2>&1
P=$(lens_prompt "$(run "$RQ" audit record --phase scope --results "$SCOPE_Q")" review:semantic:Go)
eq "a branch with no breakdown gets the files given with --precedent, and names no breakdown" "true|false" \
   "$(holds "$P" '  lib/x.go: lines 3-7, line 9')|$(holds "$P" 'The breakdown is')"
eq "a branch with no breakdown has no criteria to check" "false" "$(holds "$P" 'FRAGMENT criteria')"
eq "with two languages, only the semantic lens of the first one holds the criteria" "semantic:Go" \
   "$(cd "$LIB" && python3 -c '
import clerk.procedures.audit_panel as p
scope = {"base": "a", "head": "b", "summary": "s", "files": ["a.go", "b.go", "c.go", "x.js", "y.js", "z.js"],
         "languages": ["Go", "JavaScript/TypeScript"],
         "by_language": [{"language": "Go", "files": ["a.go", "b.go", "c.go"]},
                         {"language": "JavaScript/TypeScript", "files": ["x.js", "y.js", "z.js"]}], "signals": {}}
lenses, _ = p.build_panel(scope, p.load_prompts(), breakdown="tasks/story.md")
print(",".join(l["key"] for l in lenses if "FRAGMENT criteria" in l["prompt"]))
')"
rm -f "$SCOPE_P" "$REV_P" "$SCOPE_Q"

# --------------------------------------------------------------------------------
printf '\naudit project rules — the lenses that judge rules get the repo'"'"'s own review files\n'

RR=$(new_repo)
mkdir -p "$RR/lib" "$RR/tasks" "$RR/docs"
printf '# Review\n' > "$RR/docs/review.md"
printf '{"project_guidelines": ["docs/review.md"]}\n' > "$RR/tasks/clerk.json"
seq 1 5 > "$RR/lib/x.go"; commit_all "$RR" "Add x"
git -C "$RR" switch -qc work
printf 'package lib\n' > "$RR/lib/y.go"; printf 'package lib\n' > "$RR/lib/y_test.go"; commit_all "$RR" "Add y"
SCOPE_R=$(mktemp)
jq -n --arg b "$(git -C "$RR" rev-parse main)" --arg h "$(git -C "$RR" rev-parse HEAD)" \
  '{base: $b, head: $h, summary: "s", files: ["lib/y.go", "lib/y_test.go"], languages: ["Go"],
    by_language: [{language: "Go", files: ["lib/y.go", "lib/y_test.go"]}],
    signals: {tests_changed: true, concurrency: true, performance: false, security: true, design: false}}' >| "$SCOPE_R"
run "$RR" audit begin --base main >/dev/null 2>&1
eq "begin keeps the repo's review files with the round's arguments" "docs/review.md" \
   "$(run "$RR" audit status | jq -r '.live.args.project_guidelines | join(",")')"
N=$(run "$RR" audit record --phase scope --results "$SCOPE_R")
eq "the semantic and security lenses of a round get them, and the others do not" \
   "review:semantic:Go,review:security" \
   "$(printf '%s' "$N" | jq -r '[.next.spawn[] | select(.prompt | contains("FRAGMENT project-rules")) | .id] | join(",")')"
eq "with each file named" "true" "$(holds "$(lens_prompt "$N" review:semantic:Go)" '  docs/review.md')"
rm -f "$SCOPE_R"

# --------------------------------------------------------------------------------
printf '\nthe audit as it happens — a round is watchable, not a wait with a number\n'

run "$RA" audit begin --base main --restart >/dev/null 2>&1
PROG=$(cd "$RA" && PATH="$FAKE:$PATH" "$CLERK" audit run --restart 2>&1 >/dev/null)
eq "each phase says how many agents and whether they run at once" "true" \
   "$(printf '%s\n' "$PROG" | grep -q 'review · round 1 · .* concurrently' && echo true || echo false)"
eq "and a held-back lens is counted rather than left unsaid" "true" \
   "$(printf '%s\n' "$PROG" | grep -q 'held back' && echo true || echo false)"
eq "every agent reports what it came back with, and what it cost" "true" \
   "$(printf '%s\n' "$PROG" | grep -qE '✓ semantic:Go .*finding.*\$0\.' && echo true || echo false)"
eq "an agent that never returned usable JSON is marked, not dropped" "true" \
   "$(printf '%s\n' "$PROG" | grep -q '✗ concurrency' && echo true || echo false)"

# The point of `as_completed`: a reader sees the panel drain rather than nothing for as
# long as its slowest member. semantic is queued first and sleeps; concurrency is queued
# second and must still be reported first.
eq "a concurrent phase reports each agent as it lands, not as it queued" "true" \
   "$(printf '%s\n' "$PROG" | awk '/[✓✗] concurrency/{g=NR} /[✓✗] semantic:Go/{s=NR} END{print (g && s && g < s) ? "true" : "false"}')"

run "$RA" audit begin --base main --restart >/dev/null 2>&1
Q=$(cd "$RA" && PATH="$FAKE:$PATH" "$CLERK" audit run --restart --quiet 2>&1 >/dev/null)
eq "--quiet keeps the phases and the results and drops the tool calls" "0" \
   "$(printf '%s\n' "$Q" | grep -c '⋯' | tr -d ' ')"

run "$RA" audit begin --base main --restart >/dev/null 2>&1
RAW=$(cd "$RA" && PATH="$FAKE:$PATH" "$CLERK" audit run --restart --raw 2>/dev/null)
eq "--raw is one JSON value per line, so it pipes" "true" \
   "$(printf '%s\n' "$RAW" | jq -e . >/dev/null 2>&1 && echo true || echo false)"
eq "and the round's summary is its last line" "summary" \
   "$(printf '%s\n' "$RAW" | tail -1 | jq -r '.kind')"
eq "--quiet and --raw together are refused" "2" \
   "$(cd "$RA" && PATH="$FAKE:$PATH" "$CLERK" audit run --quiet --raw >/dev/null 2>&1; printf '%s' $?)"

# A round launched into the background is watchable only if the path is knowable before
# it starts. Quiet console, complete file: that is what the log is for.
LOG=$(run "$RA" audit status | jq -r '.progress')
eq "the path to watch is known before a round is launched" "true" \
   "$(printf '%s' "$LOG" | grep -q 'clerk/runs/.*/progress.log' && echo true || echo false)"
run "$RA" audit begin --base main --restart >/dev/null 2>&1
QERR=$(cd "$RA" && PATH="$FAKE:$PATH" "$CLERK" audit run --restart --quiet 2>&1 >/dev/null)
eq "it is announced on the first line, before anything is spawned" "true" \
   "$(printf '%s\n' "$QERR" | head -1 | grep -q '^progress: ' && echo true || echo false)"
eq "and the second line is the command that draws it, ready to paste" "watch: clerk watch $LOG" \
   "$(printf '%s\n' "$QERR" | sed -n 2p)"
eq "audit status names the same command before a round is launched" "clerk watch $LOG" \
   "$(run "$RA" audit status | jq -r '.watch')"
eq "--quiet keeps the tool calls out of the terminal" "0" \
   "$(printf '%s\n' "$QERR" | grep -c '⋯' | tr -d ' ')"
eq "and the log has them anyway" "true" \
   "$([ "$(grep -c '⋯' "$LOG" | tr -d ' ')" -gt 0 ] && echo true || echo false)"
eq "the summary says where the log is, for a reader who missed the first line" "$LOG" \
   "$(cd "$RA" && PATH="$FAKE:$PATH" "$CLERK" audit run --restart --quiet 2>/dev/null | jq -r '.progress')"

# --------------------------------------------------------------------------------
printf '\nthe runner keeps its own record — a killed round resumes where it stopped, and says what ended it\n'

# The same stub, with a semantic lens that takes as long as SLOW says and a note of every
# spawn, so a resume can be shown to spawn only what had not landed.
FAKE2=$(cd "$(mktemp -d)" && pwd -P)
cat > "$FAKE2/claude" <<'STUB'
#!/usr/bin/env bash
ARGS="$*"
p=$(cat)
emit() {
  case "$ARGS" in
    *stream-json*)
      printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"a.go"}}]}}\n'
      printf '{"type":"result","subtype":"success","is_error":false,"result":%s,"total_cost_usd":0.01}\n' "$(jq -Rs . <<< "$1")" ;;
    *) printf '{"is_error":false,"total_cost_usd":0.01,"result":%s}\n' "$(jq -Rs . <<< "$1")" ;;
  esac
}
saw() { printf '%s\n' "$1" >> "$(dirname "$0")/spawns"; }
case "$p" in
  *"FRAGMENT scope-open"*) saw scope
    [ -n "${BAD_SCOPE:-}" ] && { emit 'not json at all'; exit 0; }
    emit '{"base":"abc","head":"def","summary":"s","files":["a.go","b.go","c.go"],"languages":["Go"],"by_language":[{"language":"Go","files":["a.go","b.go","c.go"]}],"signals":{"tests_changed":false,"concurrency":true,"performance":false},"has_code":true}' ;;
  *"FRAGMENT lens-semantic"*) saw semantic; sleep "${SLOW:-0}"
    emit '{"verdict":"fail","findings":[{"id":"g1","severity":"high","nature":"runtime","file":"a.go","claim":"boom"}],"note":null}' ;;
  *"FRAGMENT refute-open"*) saw refute; emit '{"finding_id":"g1","refuted":false,"blocked":false,"basis":"ran it"}' ;;
  *"FRAGMENT report-open"*) saw report; emit '{"findings":[{"id":"g1"}],"coverage_gaps":[],"summary":"one real defect"}' ;;
  *) saw concurrency; emit '{"verdict":"pass","findings":[],"note":null}' ;;
esac
STUB
chmod +x "$FAKE2/claude"

run "$RA" audit begin --base main --restart >/dev/null 2>&1
LOG=$(run "$RA" audit status | jq -r '.progress')
AJ=$(dirname "$LOG")/audit.json
: > "$FAKE2/spawns"
(cd "$RA" && PATH="$FAKE2:$PATH" SLOW=8 "$CLERK" audit run --restart --quiet >/dev/null 2>&1) &
BG=$!
for _ in $(seq 1 150); do grep -q '✓ concurrency' "$LOG" 2>/dev/null && break; sleep 0.2; done
PID=$(jq -r '.live.runner.pid' "$AJ")
kill -TERM "$PID" 2>/dev/null
wait "$BG" 2>/dev/null
eq "the lens that had landed is in the ledger before the round is over" "true" \
   "$(jq -r '.live.agents.review["review:concurrency"].ok' "$AJ")"
eq "the one still running is not" "false" \
   "$(jq -r '.live.agents.review["review:semantic:Go"] | has("landed_at")' "$AJ")"
eq "the kill is on record: what sent it, what was kept, what was lost" "runner-killed|SIGTERM|review:concurrency|review:semantic:Go" \
   "$(jq -r '.incidents[-1] | [.kind, .signal, (.kept|join(",")), (.lost|join(","))] | join("|")' "$AJ")"
eq "and the progress log closes on it rather than trailing off" "true" \
   "$(grep -q 'killed by SIGTERM' "$LOG" && echo true || echo false)"
eq "status says the runner is gone, and does not write the same death twice" "false|1" \
   "$(run "$RA" audit status | jq -r '[(.runner.alive|tostring), ([.incidents[] | select(.kind|startswith("runner"))] | length | tostring)] | join("|")')"

RS=$(cd "$RA" && PATH="$FAKE2:$PATH" SLOW=0 "$CLERK" audit run --quiet 2>/dev/null)
eq "the resume takes up the phase the kill interrupted" "review,refute,report" \
   "$(printf '%s' "$RS" | jq -r '[.phases[].phase] | join(",")')"
eq "and keeps the lens that had landed rather than paying for it again" "review:concurrency" \
   "$(printf '%s' "$RS" | jq -r '.phases[0].kept | join(",")')"
eq "so the harness saw the kept lens once and the interrupted one twice" "1|2" \
   "$(grep -c '^concurrency$' "$FAKE2/spawns" | tr -d ' ')|$(grep -c '^semantic$' "$FAKE2/spawns" | tr -d ' ')"
eq "the progress log names what it kept" "true" \
   "$(grep -q 'concurrency landed at .*, kept' "$LOG" && echo true || echo false)"
eq "and the round still ends on the agent's report" "one real defect" \
   "$(printf '%s' "$RS" | jq -r '.report.summary')"

# A runner that got SIGKILL, or a machine that rebooted, sends nothing. The pid it left
# in the ledger is the evidence.
run "$RA" audit begin --base main --restart >/dev/null 2>&1
sleep 60 & GHOST=$!
kill -9 "$GHOST"; wait "$GHOST" 2>/dev/null
plant() {  # pid
  jq --argjson p "$1" '.live.runner = {pid: $p, phase: "review", started_at: "2026-01-01T00:00:00Z"}
       | .live.agents = {review: {"review:concurrency": {started_at: "s", landed_at: "l"},
                                  "review:semantic:Go": {started_at: "s"}}}' "$AJ" > "$AJ.new" && /bin/mv -f "$AJ.new" "$AJ"
}
plant "$GHOST"
ST=$(run "$RA" audit status)
eq "a runner that vanished without a word is reported dead, in the phase it was in" "false|review" \
   "$(printf '%s' "$ST" | jq -r '[(.runner.alive|tostring), .runner.phase] | join("|")')"
eq "and its death is written down with what it kept and what it lost" "runner-died|review:concurrency|review:semantic:Go" \
   "$(printf '%s' "$ST" | jq -r '.incidents[-1] | [.kind, (.kept|join(",")), (.lost|join(","))] | join("|")')"
eq "asking again does not write it again" "$(printf '%s' "$ST" | jq '.incidents | length')" \
   "$(run "$RA" audit status | jq '.incidents | length')"
plant $$
eq "a round another runner is still driving is refused, not driven twice" "3" \
   "$(cd "$RA" && PATH="$FAKE2:$PATH" "$CLERK" audit run --quiet >/dev/null 2>&1; printf '%s' $?)"

run "$RA" audit begin --base main --restart >/dev/null 2>&1
(cd "$RA" && PATH="$FAKE2:$PATH" SLOW=0 "$CLERK" audit run --restart --quiet >/dev/null 2>&1)
eq "a round that ran to the end leaves no death behind it" "true" \
   "$(run "$RA" audit status | jq -r '[(.runner.finished_at != null), ([.incidents[] | select(.kind=="runner-died")] | length == 1)] | all | tostring')"

# The phases with one agent end the round when that agent fails; the ledger should say
# so, not just the console of whoever launched it.
run "$RA" audit begin --base main --restart >/dev/null 2>&1
eq "a scope agent that never answers usably ends the round" "3" \
   "$(cd "$RA" && PATH="$FAKE2:$PATH" BAD_SCOPE=1 "$CLERK" audit run --restart --quiet >/dev/null 2>&1; printf '%s' $?)"
eq "and the round records which agent failed it, and why" "phase-failed|scope|true" \
   "$(jq -r '.incidents[-1] | [.kind, (.agents|join(",")), (.error | contains("attempts") | tostring)] | join("|")' "$AJ")"
eq "an ending the runner chose is not a death" "0" \
   "$(run "$RA" audit status | jq -r '[.incidents[] | select(.kind=="runner-died" and .phase=="scope")] | length')"

# --------------------------------------------------------------------------------
printf '\nthe round outlives the command that started it — a stopped wait is not a stopped round\n'

# Claude Code's low-memory guard stops a background command, and a runner under that
# command went with it. `exec` makes the background job the command itself, so killing
# $BG stops exactly what the guard stops.
landed_fresh() {  # until this round's runner is on record and its concurrency lens has landed
  for _ in $(seq 1 150); do
    [ -n "$(jq -r '.live.runner.pid // empty' "$AJ" 2>/dev/null)" ] && grep -q '✓ concurrency' "$LOG" 2>/dev/null && return
    sleep 0.2
  done
}
run "$RA" audit begin --base main --restart >/dev/null 2>&1
KILLS=$(jq '[.incidents[]? | select(.kind=="runner-killed")] | length' "$AJ")
: > "$LOG"
(cd "$RA" && exec env PATH="$FAKE2:$PATH" SLOW=4 "$CLERK" audit run --restart --quiet >/dev/null 2>&1) &
BG=$!
landed_fresh
PID=$(jq -r '.live.runner.pid' "$AJ")
eq "the round's runner is a process of its own, not a child of the command that started it" "true" \
   "$([ -n "$PID" ] && [ "$PID" != "$BG" ] && [ "$(ps -o ppid= -p "$PID" | tr -d ' ')" != "$BG" ] && echo true || echo false)"
kill -TERM "$BG" 2>/dev/null; wait "$BG" 2>/dev/null
eq "stopping that command leaves the round running" "true" \
   "$(kill -0 "$PID" 2>/dev/null && echo true || echo false)"
W=$(cd "$RA" && PATH="$FAKE2:$PATH" "$CLERK" audit wait 2>/dev/null)
eq "audit wait takes the round up and ends on its summary" "true|one real defect" \
   "$(printf '%s' "$W" | jq -r '[(.ran|tostring), .report.summary] | join("|")')"
eq "and nothing killed the round, so no kill is on record" "$KILLS" \
   "$(jq '[.incidents[]? | select(.kind=="runner-killed")] | length' "$AJ")"
eq "a round that ended with nobody waiting still hands back its summary" "one real defect" \
   "$(cd "$RA" && "$CLERK" audit wait 2>/dev/null | jq -r '.report.summary')"

run "$RA" audit begin --base main --restart >/dev/null 2>&1
: > "$LOG"
(cd "$RA" && exec env PATH="$FAKE2:$PATH" SLOW=30 "$CLERK" audit run --restart --quiet >/dev/null 2>&1) &
BG=$!
landed_fresh
eq "a second launch while a runner drives the round is refused, --restart or not" "3" \
   "$(cd "$RA" && PATH="$FAKE2:$PATH" "$CLERK" audit run --restart --quiet >/dev/null 2>&1; printf '%s' $?)"
STP=$(run "$RA" audit stop)
eq "audit stop ends the round and says what it kept and what it lost" "true|review:concurrency|review:semantic:Go" \
   "$(printf '%s' "$STP" | jq -r '[(.stopped|tostring), (.kept|join(",")), (.lost|join(","))] | join("|")')"
wait "$BG" 2>/dev/null
eq "the stop is on record as a stop, not as a kill" "runner-stopped" "$(jq -r '.incidents[-1].kind' "$AJ")"
eq "with nothing running, a stop is refused" "3" "$(rc "$RA" audit stop)"

jq '.rounds += [{n: (.rounds | length + 1), code_tree: "x",
                 findings_list: [{id: "d1", file: "a.go", severity: "high", nature: "runtime"}]}]' "$AJ" > "$AJ.new" \
  && /bin/mv -f "$AJ.new" "$AJ"
: > "$LOG"
(cd "$RA" && exec env PATH="$FAKE2:$PATH" SLOW=4 "$CLERK" audit run --restart --quiet >/dev/null 2>&1) &
BG=$!
landed_fresh
run "$RA" audit decide --finding d1 --plan "a map" --chosen "a slice" >/dev/null
wait "$BG" 2>/dev/null
eq "a decision recorded while a runner drives a round stays in the ledger after the round" "true" \
   "$(jq -r 'any(.plan_decisions[]?; .finding == "d1") | tostring' "$AJ")"
rm -rf "$FAKE2"

# --------------------------------------------------------------------------------
printf '\nclerk watch — the same log drawn as groups and rows, not as a scroll\n'

# A round half done, from the writer that a runner uses, so a half-finished round can be
# rendered without waiting for one.
WLOG=$(cd "$(mktemp -d)" && pwd -P)/progress.log
python3 - "$LIB" "$WLOG" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from clerk.procedures.render import Out
o = Out("quiet", log_path=sys.argv[2])
o.step("scope · round 2 · 1 agent, one at a time")
o.started("scope")
o.result("12 file(s), Go", row="scope", ok=True, seconds=8, cost_usd=0.31)
o.step("review · round 2 · 3 agents, concurrently  (1 held back)")
for row in ("semantic:Go", "tests:Go", "guidelines:Go"):
    o.started(row)
o.event({"kind": "tool", "name": "Read", "input": {"file_path": "internal/inbox/service.go"}}, "semantic:Go")
o.result("pass", row="guidelines:Go", ok=True, seconds=64, cost_usd=0.28)
o.event({"kind": "tool", "name": "Bash", "input": {"command": "task test:unit"}}, "tests:Go")
PY
W=$(run "$R" watch "$WLOG" --json)
# Rows keep the order they were first seen in, so a lens that finished early does not
# jump to the top and move the ones still running out from under the eye.
eq "a finished agent and the ones still out are told apart, in the order they started" \
   "semantic:Go=run|tests:Go=run|guidelines:Go=ok" \
   "$(printf '%s' "$W" | jq -r '[.groups[1].rows[] | .name + "=" + .state] | join("|")')"
eq "the row that is still out says what it is touching" "true" \
   "$(printf '%s' "$W" | jq -r '[.groups[1].rows[] | select(.name=="tests:Go") | .doing] | first | contains("task test:unit")')"
eq "a round still in flight is not reported finished" "false" \
   "$(printf '%s' "$W" | jq -r '.finished | tostring')"
eq "every phase is a group, in the order it ran" "scope|review" \
   "$(printf '%s' "$W" | jq -r '[.groups[] | .title | split(" ")[0]] | join("|")')"
printf '{"kind":"summary","ran":true}\n' >> "${WLOG%.log}.jsonl"
eq "the closing summary marks it finished" "true" \
   "$(run "$R" watch "$WLOG" --json | jq -r '.finished | tostring')"
eq "--once renders and exits rather than following" "0" \
   "$(run "$R" watch "$WLOG" --once >/dev/null 2>&1; printf '%s' $?)"
eq "with no log and no run, it says so rather than hanging" "3" \
   "$(cd "$(mktemp -d)" && git init -q . && "$CLERK" watch >/dev/null 2>&1; printf '%s' $?)"
rm -rf "$(dirname "$WLOG")"

# The log above is hand-written, so it says nothing about whether what a runner actually
# writes is what watch actually reads. This drives the writer and reads the result, so the
# two cannot drift apart with the suite still green.
PLOG=$(cd "$(mktemp -d)" && pwd -P)/progress.log
python3 - "$LIB" "$PLOG" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from clerk.procedures.render import Out
o = Out("quiet", log_path=sys.argv[2])
o.step("review · round 2 · 2 agents, concurrently")
o.started("semantic:Go")
o.started("tests:Go")
o.event({"kind": "tool", "name": "Bash", "input": {"command": "task test:unit"}}, "tests:Go")
o.result("pass", row="semantic:Go", ok=True, seconds=64, cost_usd=0.004)
PY
W=$(run "$R" watch "$PLOG" --json)
eq "what a runner writes is what watch reads" "semantic:Go=ok|tests:Go=run" \
   "$(printf '%s' "$W" | jq -r '[.groups[0].rows[] | .name + "=" + .state] | join("|")')"
eq "and the row still out says what it is touching" "true" \
   "$(printf '%s' "$W" | jq -r '[.groups[0].rows[] | select(.name=="tests:Go") | .doing] | first | contains("task test:unit")')"
# The cost is carried as a number, so a turn under a cent is not rounded out of the total
# on its way through a rendered line.
eq "a sub-cent cost survives to the reader" "0.004" \
   "$(printf '%s' "$W" | jq -r '[.groups[0].rows[] | select(.name=="semantic:Go") | .cost] | first | tostring')"
eq "and the drawn log still reads as it did" "1" \
   "$(grep -c '^  ✓ semantic:Go' "$PLOG" | tr -d ' ')"
rm -rf "$(dirname "$PLOG")"

unset CLERK_AUDIT_PROMPTS

# --------------------------------------------------------------------------------
printf '\naudit schema — a kind that the tests lens names is a kind that the schema takes\n'

# A headless lens answers against schemas.json, so the schema refuses a finding whose
# kind the prompt names and the enum leaves out.
lens_kinds() {
  python3 - "$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-config/.config/ai/method/audit-implement" <<'PY'
import json, pathlib, re, sys
d = pathlib.Path(sys.argv[1])
named = set(re.findall(r'"([a-z]+-test)"', (d / "prompts" / "lens-tests.md").read_text()))
def enum(node):
    if isinstance(node, dict):
        if "quality_kind" in node:
            return set(node["quality_kind"].get("enum") or [])
        return set().union(*(enum(v) for v in node.values()))
    if isinstance(node, list):
        return set().union(*(enum(v) for v in node))
    return set()
taken = enum(json.loads((d / "schemas.json").read_text()))
print(f"{'slow-test' in named}|{' '.join(sorted(named - taken))}")
PY
}
eq "the tests lens names slow-test, and the schema takes every test kind that the lens names" \
   "True|" "$(lens_kinds)"

# --------------------------------------------------------------------------------
rm -rf "$R" "$RI" "$RP" "$RC" "$RL" "$RQ" "$RN" "$RM" "$RE" "$RJ" "$RG" "$RS" "$GD" "$MD" "$REP" "$RA" "$PR" 2>/dev/null
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
