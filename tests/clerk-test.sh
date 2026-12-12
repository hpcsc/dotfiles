#!/usr/bin/env bash
# Fixture-repo tests for clerk. No framework: each case builds a throwaway git repo,
# runs the command, and asserts on its JSON. Run with: tests/clerk-test.sh
#
# These exist because the two defects clerk replaces were mechanical rules stated
# correctly in prose and simply never enforced. A rule with no test is the same shape.

set -uo pipefail

CLERK="$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-local/bin/clerk"
# The dispatcher takes clerk-<name> from PATH before the copy beside it, so without this a
# checkout other than the stowed one tests the stowed commands.
export PATH="$(dirname "$CLERK"):$PATH"
# `clerk finish` reads the last `clerk mutants` run once mutants is installed, so these cases
# point it at nothing and do not depend on the machine. The mutants cases point it at a stub.
export CLERK_MUTANTS_BIN=/nonexistent/mutants
MODELS="$(cd "$(dirname "$0")/.." && pwd)/scripts/agent-models.py"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

# A repo with a deterministic identity, so commits do not depend on the caller's config.
new_repo() {
  local d
  # pwd -P because macOS symlinks /var -> /private/var: mktemp hands back the symlinked
  # path and git resolves the real one, so every path assertion would differ by prefix.
  d=$(cd "$(mktemp -d)" && pwd -P)
  git -C "$d" init -q -b main
  git -C "$d" config user.email clerk@test
  git -C "$d" config user.name  Clerk
  # The caller's global config may sign commits; a fixture repo has no key and every
  # commit would fail silently into a cascade of unrelated assertion failures.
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

# --------------------------------------------------------------------------------
printf '\nprepare\n'

R=$(new_repo)
printf 'module x\n' > "$R/go.mod"
printf '{}\n' > "$R/package.json"
J=$(run "$R" prepare)
eq "detects every language, not just the first" \
   "Go JavaScript/TypeScript" "$(printf '%s' "$J" | jq -r '.languages | join(" ")')"
eq "falls back to detection when no config exists" \
   "go test ./...|detected: go.mod" \
   "$(printf '%s' "$J" | jq -r '.test_command')|$(printf '%s' "$J" | jq -r '.test_commands._source')"
eq "an untracked marker file leaves the tree dirty" "false" "$(printf '%s' "$J" | jq -r '.clean')"

git -C "$R" add -A && git -C "$R" commit -qm "Add markers"
eq "reports clean once committed" "true" "$(run "$R" prepare | jq -r '.clean')"

mkdir -p "$R/tasks"
cat > "$R/tasks/test-commands.json" <<'EOF'
{"default": "task test:all", "Go": "task test:unit"}
EOF
J=$(run "$R" prepare)
eq "committed config beats detection" "task test:all" "$(printf '%s' "$J" | jq -r '.test_command')"
eq "per-language entries survive"    "task test:unit" "$(printf '%s' "$J" | jq -r '.test_commands.Go')"

cat > "$R/tasks/.environment" <<'EOF'
{"test_command": "cached-and-should-lose", "go_tool_prefix": "mise exec -- "}
EOF
eq "a machine cache never shadows the team's config" \
   "task test:all" "$(run "$R" prepare | jq -r '.test_command')"
eq "but go_tool_prefix is read regardless of which won" \
   "mise exec -- " "$(run "$R" prepare | jq -r '.go_tool_prefix')"

rm "$R/tasks/test-commands.json"
eq "the cache is used when no config exists" \
   "cached-and-should-lose" "$(run "$R" prepare | jq -r '.test_command')"

# The suite and a single task want different commands, as they do in the team's file.
cat > "$R/tasks/.environment" <<'EOF'
{"test_commands": {"default": "mix precommit", "Elixir": "mix test"}, "test_command": "loses-to-the-object"}
EOF
eq "the cache can name a command for each language, in the shape of the team's file" \
   "mix precommit|mix test|tasks/.environment" \
   "$(run "$R" prepare | jq -r '[.test_command, .test_commands.Elixir, .test_commands._source] | join("|")')"

RM=$(new_repo)
printf 'defmodule X.MixProject do end\n' > "$RM/mix.exs"
eq "a Mix project is detected too" "mix test|detected: mix.exs" \
   "$(run "$RM" prepare | jq -r '[.test_command, .test_commands._source] | join("|")')"

RG=$(new_repo)
mkdir -p "$RG/tasks"
eq "a repo that lists no review rules of its own has none" "|none" \
   "$(run "$RG" prepare | jq -r '[(.project_guidelines | join(",")), .project_guidelines_source] | join("|")')"
printf '{"project_guidelines": ["docs/review.md"]}\n' > "$RG/tasks/.environment"
eq "the project's review rules come from the cache when the team names none" \
   "docs/review.md|tasks/.environment" \
   "$(run "$RG" prepare | jq -r '[(.project_guidelines | join(",")), .project_guidelines_source] | join("|")')"
printf '{"project_guidelines": ["docs/checklist.md"]}\n' > "$RG/tasks/clerk.json"
eq "and the team's list beats the cache" "docs/checklist.md|tasks/clerk.json" \
   "$(run "$RG" prepare | jq -r '[(.project_guidelines | join(",")), .project_guidelines_source] | join("|")')"

# --------------------------------------------------------------------------------
printf '\ndangling flags\n'

# `shift 2` with one argument left does nothing and returns 1, and nothing here runs
# under `set -e` — so an unguarded value flag loops forever rather than erroring, and
# the caller sees a timeout with no reason to suspect its own command line.
RD=$(new_repo)
for flag in "prepare --request" "next --tasks-file" "status --tasks-file" \
            "receipt --command" "gate --tasks-file" "land --tasks-file" \
            "verify --tasks-file" "worktree w --base"; do
  # `exec` so the subshell is REPLACED by clerk and $! is clerk's own pid. Backgrounding
  # a subshell that then runs clerk makes $! the subshell, and killing that orphans the
  # spinning child onto pid 1 — where, this being a test for an infinite loop, it sits at
  # 100% of a core until someone notices.
  # shellcheck disable=SC2086
  ( cd "$RD" && exec "$CLERK" $flag ) >/dev/null 2>&1 &
  pid=$!
  waited=0
  while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 30 ]; do
    sleep 0.1; waited=$((waited + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    bad "clerk $flag refuses instead of spinning" "an exit" "still running after 3s"
  else
    wait "$pid"; ok "clerk $flag refuses instead of spinning"
  fi
done

# --------------------------------------------------------------------------------
printf '\nrun flags\n'

RF=$(new_repo)
J=$(run "$RF" prepare)
eq "every flag is off with nothing set" "false false false" \
   "$(printf '%s' "$J" | jq -r '[.flags.in_place, .flags.integrate, .flags.gears] | join(" ")')"
eq "and the source says so" "default" "$(printf '%s' "$J" | jq -r '.flag_sources.integrate')"

mkdir -p "$RF/tasks"
printf '{"integrate": true}\n' > "$RF/tasks/clerk.json"
J=$(run "$RF" prepare)
eq "a tracked config switches one on" "true" "$(printf '%s' "$J" | jq -r '.flags.integrate')"
eq "and is named as the source" "tasks/clerk.json" "$(printf '%s' "$J" | jq -r '.flag_sources.integrate')"

J=$(run "$RF" prepare --request 'add a widget --no-integrate')
eq "the request turns off what the config turned on" \
   "false" "$(printf '%s' "$J" | jq -r '.flags.integrate')"
eq "and takes the credit for it" "request" "$(printf '%s' "$J" | jq -r '.flag_sources.integrate')"

J=$(run "$RF" prepare --request 'add a widget --in-place --gears')
eq "several flags resolve from one request" "true true" \
   "$(printf '%s' "$J" | jq -r '[.flags.in_place, .flags.gears] | join(" ")')"
eq "a flag the request omits still falls through to the config" \
   "tasks/clerk.json" "$(printf '%s' "$J" | jq -r '.flag_sources.integrate')"

# Prose is the bulk of a request. A substring match here would read the sentence as an
# instruction, which is the one way this parse can turn integration on by accident.
J=$(run "$RF" prepare --request 'make the --no-integrate path integrate cleanly with sso')
eq "a flag word in prose is not a flag" "false" "$(printf '%s' "$J" | jq -r '.flags.integrate')"
eq "and neither is one embedded in a longer token" "false" \
   "$(run "$RF" prepare --request 'rename --in-place-editing' | jq -r '.flags.in_place')"

eq "a request saying both reads as off" "false" \
   "$(run "$RF" prepare --request 'x --integrate --no-integrate' | jq -r '.flags.integrate')"
eq "however it is ordered" "false" \
   "$(run "$RF" prepare --request 'x --no-integrate --integrate' | jq -r '.flags.integrate')"

# A description is arbitrary text: a glob in it must never reach the shell as a pattern.
eq "a glob in the description is inert" "true" \
   "$(run "$RF" prepare --request 'touch *.go and ./** --in-place' | jq -r '.flags.in_place')"
eq "and so is an empty request" "false" \
   "$(run "$RF" prepare --request '' | jq -r '.flags.in_place')"

eq "an unknown argument is refused rather than ignored" "2" \
   "$(run "$RF" prepare --nonsense >/dev/null 2>&1; printf '%s' $?)"

# gears is the fourth flag and rides the same ladder. Its default matters more than the
# others': off is not merely the reversible side, it is the behaviour every run had
# before the flag existed, so a repo that sets nothing must be unable to acquire it.
RG=$(new_repo)
eq "gears is off with nothing set" "false" "$(run "$RG" prepare | jq -r '.flags.gears')"
eq "and reports no source for it"  "default" "$(run "$RG" prepare | jq -r '.flag_sources.gears')"
eq "the request turns it on"       "true" \
   "$(run "$RG" prepare --request 'build the thing --gears' | jq -r '.flags.gears')"
eq "and --no-gears turns it off again" "false" \
   "$(run "$RG" prepare --request 'build the thing --no-gears' | jq -r '.flags.gears')"
# "model the gears of a gearbox" is an ordinary request, and reading the bare word as an
# instruction would drive a run differently because of what it was asked to build. The
# source is what proves it: `default` means the request was not what decided this.
eq "the bare word in prose is not the flag" "false|default" \
   "$(run "$RG" prepare --request 'model the gears of a gearbox' \
      | jq -r '[(.flags.gears|tostring), .flag_sources.gears] | join("|")')"
eq "and neither is one inside a longer token" "false|default" \
   "$(run "$RG" prepare --request 'rewrite the --gears-config parser' \
      | jq -r '[(.flags.gears|tostring), .flag_sources.gears] | join("|")')"

mkdir -p "$RG/tasks"; printf '{"gears": true}\n' > "$RG/tasks/clerk.json"
eq "a tracked config switches it on"   "true" "$(run "$RG" prepare | jq -r '.flags.gears')"
eq "and the request still outranks it" "false" \
   "$(run "$RG" prepare --request 'x --no-gears' | jq -r '.flags.gears')"

# --------------------------------------------------------------------------------
printf '\ndelivery mode\n'

RD=$(new_repo)
delivery() { run "$RD" prepare "$@" | jq -r '[.delivery, .delivery_source] | join("|")'; }
eq "with nothing set, the delivery is team" "team|default" "$(delivery)"
eq "the request sets it" "trunk|request" "$(delivery --request 'deliver it --delivery trunk')"
eq "also as one word" "trunk|request" "$(delivery --request 'deliver it --delivery=trunk')"
eq "the word in prose is not the option" "team|default" "$(delivery --request 'fix the delivery of trunk mail')"
mkdir -p "$RD/tasks"
printf 'delivery=trunk\n' > "$RD/tasks/.environment"
eq "tasks/.environment sets it" "trunk|tasks/.environment" "$(delivery)"
printf '{"delivery": "Team"}\n' > "$RD/tasks/clerk.json"
eq "tasks/clerk.json outranks tasks/.environment" "team|tasks/clerk.json" "$(delivery)"
eq "and the request outranks both" "trunk|request" "$(delivery --request 'x --delivery trunk')"
printf '{"delivery": "trnuk"}\n' > "$RD/tasks/clerk.json"
eq "a value that is not a mode comes back as it is, for the driver to refuse" "trnuk|tasks/clerk.json" "$(delivery)"
eq "and it does not stop prepare, which implement also calls" "0" "$(run "$RD" prepare >/dev/null 2>&1; echo $?)"
rm -rf "$RD"

# --------------------------------------------------------------------------------
printf '\nlearnings path\n'

R2=$(new_repo)
eq "beside the breakdowns, in the repo the learnings are about" \
   "$R2/tasks/learnings.md" "$(run "$R2" prepare | jq -r '.learnings_path')"

printf 'tasks/\n' > "$R2/.gitignore"
git -C "$R2" add -A && git -C "$R2" commit -qm "Ignore tasks"
# One location, tracked or not. Keying an out-of-tree store on the repo's path meant a
# rename orphaned it silently: one project had three generations of its own learnings
# sitting under three different keys, and only the newest was being read.
eq "and in the same place when tasks/ is gitignored — the location does not move" \
   "$R2/tasks/learnings.md" "$(run "$R2" prepare | jq -r '.learnings_path')"
eq "and says it resolved the path itself" "resolved" \
   "$(run "$R2" prepare | jq -r '.learnings_path_source')"

# A caller fanning runs over one story gives each its own file; they share a git-common
# dir, so the resolved path would have them all appending to one.
J=$(run "$R2" prepare --request 'build it --learnings-path /tmp/run-3.md')
eq "the request names the learnings file" "/tmp/run-3.md" "$(printf '%s' "$J" | jq -r '.learnings_path')"
eq "and is named as the source" "request" "$(printf '%s' "$J" | jq -r '.learnings_path_source')"
eq "the = spelling works too" "/tmp/run-4.md" \
   "$(run "$R2" prepare --request 'build it --learnings-path=/tmp/run-4.md' | jq -r '.learnings_path')"
eq "a relative path resolves against the repo root, not the cwd" \
   "$R2/notes/run.md" \
   "$(run "$R2" prepare --request '--learnings-path notes/run.md' | jq -r '.learnings_path')"
eq "a dangling --learnings-path falls back rather than eating the next flag" \
   "resolved|true" \
   "$(J=$(run "$R2" prepare --request 'x --learnings-path --in-place'); \
      printf '%s|%s' "$(printf '%s' "$J" | jq -r '.learnings_path_source')" \
                     "$(printf '%s' "$J" | jq -r '.flags.in_place')")"

# --------------------------------------------------------------------------------
printf '\nworktree\n'

R3=$(new_repo)
WT="$R3/../wt-$(basename "$R3")"
git -C "$R3" worktree add -q -b feature "$WT" >/dev/null 2>&1
J=$(run "$WT" prepare)
eq "knows it is in a worktree"                "true"  "$(printf '%s' "$J" | jq -r '.in_worktree')"
eq "resolves the work tree it stands in"      "$(cd "$WT" && pwd -P)" "$(printf '%s' "$J" | jq -r '.build_tree')"
eq "resolves the main repo root separately"   "$(cd "$R3" && pwd -P)" "$(printf '%s' "$J" | jq -r '.repo_root')"
eq "reports the worktree's own branch"        "feature" "$(printf '%s' "$J" | jq -r '.branch')"

# --------------------------------------------------------------------------------
printf '\nisolate — a worktree\n'

RW=$(new_repo)
W=$(run "$RW" isolate add-widget --worktree)
eq "lands under .worktrees, beside the git dir" "$RW/.worktrees/add-widget" \
   "$(printf '%s' "$W" | jq -r '.path')"
eq "on a branch named for the feature" "add-widget" "$(printf '%s' "$W" | jq -r '.branch')"
eq "and says it made it" "true" "$(printf '%s' "$W" | jq -r '.created')"
eq "the checkout is real" "true" \
   "$([ -f "$RW/.worktrees/add-widget/README.md" ] && echo true || echo false)"

# The line the prose existed to defend: .worktrees/ is inside the repo, so without it
# `clean` goes false and the next run stops to ask about a directory clerk made.
eq "the exclude entry is written" "true" "$(printf '%s' "$W" | jq -r '.excluded')"
eq "so the main checkout still reads clean" "true" "$(run "$RW" prepare | jq -r '.clean')"
eq "and it goes in info/exclude, leaving no tracked file dirty" "1" \
   "$(grep -cxF '.worktrees/' "$RW/.git/info/exclude")"

W2=$(run "$RW" isolate add-widget --worktree)
eq "a second call adopts rather than creating another" "true" \
   "$(printf '%s' "$W2" | jq -r '.adopted')"
eq "and points at the one that already exists" "$RW/.worktrees/add-widget" \
   "$(printf '%s' "$W2" | jq -r '.path')"
eq "the repo still has exactly one" "1" \
   "$(git -C "$RW" worktree list | grep -c 'add-widget')"
eq "and the exclude line is not written twice" "1" \
   "$(grep -cxF '.worktrees/' "$RW/.git/info/exclude")"

# A branch whose worktree was removed still carries the run's commits.
git -C "$RW" worktree remove "$RW/.worktrees/add-widget"
W3=$(run "$RW" isolate add-widget --worktree)
eq "an orphaned branch is checked out, not branched over" "false|true" \
   "$(printf '%s|%s' "$(printf '%s' "$W3" | jq -r '.created')" "$(printf '%s' "$W3" | jq -r '.adopted')")"

RW2=$(new_repo)
git -C "$RW2" checkout -q -b other && printf 'x\n' > "$RW2/x.md" \
  && git -C "$RW2" add -A && git -C "$RW2" commit -qm "Other" && git -C "$RW2" checkout -q main
eq "--base branches from the ref it is given" "true" \
   "$(run "$RW2" isolate from-other --worktree --base other >/dev/null; \
      git -C "$RW2/.worktrees/from-other" log --oneline -1 --format=%s | grep -qx Other && echo true || echo false)"

eq "a name git would refuse is refused here, with a name in the message" "2" \
   "$(run "$RW2" isolate 'bad name' --worktree >/dev/null 2>&1; printf '%s' $?)"
eq "and so is no name at all" "2" "$(run "$RW2" isolate --worktree >/dev/null 2>&1; printf '%s' $?)"
eq "a branch checked out in the main tree cannot be worktreed over" "2" \
   "$(run "$RW2" isolate main --worktree >/dev/null 2>&1; printf '%s' $?)"
eq "a project with no mix.exs gets nothing copied into its worktree" "" \
   "$(run "$RW2" isolate plain --worktree | jq -r '.copied | join(",")')"

# A Mix project neither compiles nor runs a test without the deps and the build that git
# ignores, so a new worktree gets a copy of them, and of the ignored .env.
RX=$(new_repo)
printf 'defmodule X.MixProject do\nend\n' > "$RX/mix.exs"
printf '/deps/\n/_build/\n.env\n' > "$RX/.gitignore"
git -C "$RX" add -A && git -C "$RX" commit -qm "Mix project"
mkdir -p "$RX/deps/req" "$RX/_build/test/lib/req"
printf 'dep\n' > "$RX/deps/req/mix.exs"
printf 'beam\n' > "$RX/_build/test/lib/req/req.app"
ln -s ../../../../deps/req "$RX/_build/test/lib/req/priv"
printf 'DB_PORT=5439\n' > "$RX/.env"
XW=$(run "$RX" isolate add-login --worktree)
XP=$(printf '%s' "$XW" | jq -r '.path')
eq "a new worktree of a Mix project gets the ignored deps, build and .env, and says so" "deps,_build,.env|dep|beam|DB_PORT=5439" \
   "$(printf '%s' "$XW" | jq -r '.copied | join(",")')|$(cat "$XP/deps/req/mix.exs")|$(cat "$XP/_build/test/lib/req/req.app")|$(cat "$XP/.env")"
eq "a link inside the build still points inside the new tree" "dep" "$(cat "$XP/_build/test/lib/req/priv/mix.exs")"
eq "and the copy leaves the new tree clean" "" "$(git -C "$XP" status --porcelain)"
printf 'mine\n' > "$XP/.env"
eq "a worktree that has them is left as it is" "|mine" \
   "$(run "$RX" isolate add-login --worktree | jq -r '.copied | join(",")')|$(cat "$XP/.env")"
XH=$(cd "$(mktemp -d)" && pwd -P)/by-hand
git -C "$RX" worktree add -q -b by-hand "$XH"
eq "a run started in a worktree that another tool made copies them too" "deps,_build,.env" \
   "$(cd "$XH" && "$CLERK" step start by-hand --request "x" | jq -r '.copied | join(",")')"
eq "and so does the checkout an audit gives a verifier" "deps,_build,.env" \
   "$(cd "$(dirname "$CLERK")/../lib" && python3 -c 'import os, sys; import clerk.adapters.harness as h
p = h._make_worktree(sys.argv[1])
print(",".join(n for n in ("deps", "_build", ".env") if os.path.exists(os.path.join(p, n))))
h._remove_worktree(sys.argv[1], p)' "$RX")"
rm -rf "$RX" "$(dirname "$XH")"

# --------------------------------------------------------------------------------
printf '\nharness — the timeout ends an agent that keeps its output open\n'

# The agent says one line, then waits with its output open, and so does a tool it started.
HS=$(cd "$(mktemp -d)" && pwd -P)
cat > "$HS/agent" <<'SH'
#!/usr/bin/env bash
printf '{"type":"system","subtype":"init","session_id":"s1"}\n'
sleep 30 &
echo $! > "$(dirname "$0")/tool"
sleep 30
SH
chmod +x "$HS/agent"
HT=$(cd "$(dirname "$CLERK")/../lib" && python3 -c 'import sys, time; import clerk.adapters.harness as h
start = time.monotonic()
text, cost, sid, err = h._run_streamed("claude", [sys.argv[1]], "ask", sys.argv[2], None, 1)
print(f"{err}|{sid}|{time.monotonic() - start < 10}")' "$HS/agent" "$HS")
eq "an agent that keeps its output open ends at the timeout, with the session it started" \
   "the agent did not finish within 1s|s1|True" "$HT"
gone() { for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$1" 2>/dev/null || { echo gone; return; }; sleep 0.2; done; echo alive; }
eq "and the tool it started ends with it" "gone" "$(gone "$(cat "$HS/tool")")"

# --------------------------------------------------------------------------------
printf '\nisolate — in place, a branch\n'

# With in_place on there is no worktree, and the method's "create a feature branch if you
# are on the default branch" reads as optional. Skipped once, it put nine commits and two
# audit rounds straight onto main with nothing reviewable to hand over.
RB=$(new_repo)
B=$(run "$RB" isolate add-widget --in-place)
eq "branches off the default branch" "add-widget|true|true" \
   "$(printf '%s' "$B" | jq -r '[.branch, (.created|tostring), (.switched|tostring)] | join("|")')"
eq "and the work lands there, not on main" "add-widget" \
   "$(git -C "$RB" rev-parse --abbrev-ref HEAD)"

eq "called again it is a no-op, not a second branch" "false|false" \
   "$(run "$RB" isolate add-widget --in-place | jq -r '[(.created|tostring), (.switched|tostring)] | join("|")')"
eq "and says why it did nothing" "1" \
   "$(run "$RB" isolate add-widget --in-place | grep -c 'already off the default branch')"

# A run resumed from the default branch finds its own commits rather than starting over.
git -C "$RB" checkout -q main
eq "an existing branch is switched to, not branched over" "false|true" \
   "$(run "$RB" isolate add-widget --in-place | jq -r '[(.created|tostring), (.switched|tostring)] | join("|")')"
eq "leaving one branch, not two" "1" \
   "$(git -C "$RB" branch --list 'add-widget*' | wc -l | tr -d ' ')"

eq "a name git would refuse is refused here" "2" \
   "$(run "$RB" isolate 'bad name' --in-place >/dev/null 2>&1; printf '%s' $?)"
eq "and so is no name at all" "2" "$(run "$RB" isolate --in-place >/dev/null 2>&1; printf '%s' $?)"

# --------------------------------------------------------------------------------
printf '\ncommit skill\n'

RC=$(new_repo)
eq "falls back to the personal skill" "pcommit" "$(run "$RC" prepare | jq -r '.commit_skill')"

mkdir -p "$RC/.claude/skills/commit"
printf -- '---\nname: commit\n---\n' > "$RC/.claude/skills/commit/SKILL.md"
eq "the project's own skill wins when it defines one" "commit" \
   "$(run "$RC" prepare | jq -r '.commit_skill')"

# A skill is a tracked file on the branch, so it is the worktree's copy the harness
# resolves once a run has entered one.
git -C "$RC" add -A && git -C "$RC" commit -qm "Add commit skill"
CWT="$RC/../wt-c-$(basename "$RC")"
git -C "$RC" worktree add -q -b feat "$CWT" >/dev/null 2>&1
eq "and is found from inside the worktree" "commit" "$(run "$CWT" prepare | jq -r '.commit_skill')"
rm -rf "$CWT/.claude"
eq "a branch without it falls back, whatever the main checkout has" "pcommit" \
   "$(run "$CWT" prepare | jq -r '.commit_skill')"

# --------------------------------------------------------------------------------
printf '\nresume\n'

# The task record carries `done`; a breakdown that has started and not finished is the run
# to adopt rather than decompose over.
seed_breakdown() {
  local repo=$1 slug=$2 d1=$3 d2=$4
  mkdir -p "$repo/tasks"
  printf '### Task 1: One\n### Task 2: Two\n' > "$repo/tasks/$slug.md"
  jq -n --arg s "$slug" --argjson d1 "$d1" --argjson d2 "$d2" \
    '{story: $s, tasks_file: ("tasks/" + $s + ".md"), tasks: [
       {n: 1, title: "One", language: "Go", testable: true, depends_on: [], affected_files: ["a.go"], done: $d1},
       {n: 2, title: "Two", language: "Go", testable: true, depends_on: [1], affected_files: ["b.go"], done: $d2}]}' \
    > "$repo/tasks/$slug.json"
}

RR=$(new_repo)
eq "nothing to resume in a fresh repo" "null" "$(run "$RR" prepare | jq -r '.resume')"

seed_breakdown "$RR" widget false false
eq "an untouched breakdown is not a resume" "null" "$(run "$RR" prepare | jq -r '.resume')"

seed_breakdown "$RR" widget true false
J=$(run "$RR" prepare)
eq "a part-built breakdown is the one to adopt" "$RR/tasks/widget.md" \
   "$(printf '%s' "$J" | jq -r '.resume.breakdown.path')"
eq "with its progress carried through" "1/2" \
   "$(printf '%s' "$J" | jq -r '.resume.breakdown | "\(.done)/\(.total)"')"
eq "and no worktree until one exists" "null" "$(printf '%s' "$J" | jq -r '.resume.worktree')"

# The branch is the breakdown's own slug, because `git worktree add -b` and
# tasks/<story>.md are given the same feature name.
RWT="$RR/../wt-$(basename "$RR")"
git -C "$RR" worktree add -q -b widget "$RWT" >/dev/null 2>&1
J=$(run "$RR" prepare)
eq "the worktree on the breakdown's slug is its home" "$(cd "$RWT" && pwd -P)" \
   "$(printf '%s' "$J" | jq -r '.resume.worktree.path')"
eq "and is paired by branch, not by position" "widget" \
   "$(printf '%s' "$J" | jq -r '.resume.worktree.branch')"

seed_breakdown "$RR" widget true true
eq "a finished breakdown is not resumed" "null" "$(run "$RR" prepare | jq -r '.resume')"

# A repo planned as deliverables has several in flight at once; picking one needs to know
# which run this is, so prepare reports them all and decides nothing.
seed_breakdown "$RR" widget true false
seed_breakdown "$RR" gadget true false
J=$(run "$RR" prepare)
eq "two part-built breakdowns is not a pick" "null" "$(printf '%s' "$J" | jq -r '.resume')"
eq "but both are still listed with their progress" "2" \
   "$(printf '%s' "$J" | jq -r '[.breakdowns[] | select(.started and (.finished | not))] | length')"

# --------------------------------------------------------------------------------
printf '\nstatus and finish\n'

R5=$(new_repo)
mkdir -p "$R5/tasks"
cat > "$R5/tasks/story.md" <<'EOF'
### Task 1: Add the type
### Task 2: Wire the handler
### Task 3: Document it
EOF
cat > "$R5/tasks/story.json" <<'EOF'
{"story":"demo","tasks_file":"tasks/story.md","tasks":[
 {"n":1,"title":"Add the type","language":"Go","testable":true,"depends_on":[],"affected_files":["a.go"]},
 {"n":2,"title":"Wire the handler","language":"Go","testable":true,"depends_on":[1],"affected_files":["b.go"]},
 {"n":3,"title":"Document it","language":"Generic","testable":false,"depends_on":[2],"affected_files":["README.md"]}]}
EOF
printf 'package a\n' > "$R5/a.go"; printf 'package b\n' > "$R5/b.go"
git -C "$R5" add -A && git -C "$R5" commit -qm "Add plan"

J=$(run "$R5" status)
eq "picks the only unblocked task"        "1" "$(printf '%s' "$J" | jq -r '.next.task.n')"
eq "counts the blocked ones separately"   "2" "$(printf '%s' "$J" | jq -r '.next.blocked')"
eq "is not done while tasks remain"       "false" "$(printf '%s' "$J" | jq -r '.next.done')"

printf 'edit\n' >> "$R5/a.go"
eq "still names the next task with work in flight — the step row reports the dirty tree" "1" \
   "$(run "$R5" status | jq -r '.next.task.n')"

C=$(run "$R5" finish 1 -- a.go)
eq "finish stages exactly the named files" "a.go" "$(printf '%s' "$C" | jq -r '.staged | join(",")')"
eq "and marks it done in the task record"        "true" "$(jq -r '.tasks[0].done' "$R5/tasks/story.json")"
eq "and stages the task record with the code"    "2"    "$(git -C "$R5" diff --cached --name-only | wc -l | tr -d ' ')"

run "$R5" finish 1 -- a.go >/dev/null 2>&1
eq "a done task is never redone" "2" "$?"

run "$R5" finish 2 -- does-not-exist.go >/dev/null 2>&1
eq "refuses to stage a path that does not exist" "2" "$?"

run "$R5" finish 2 >/dev/null 2>&1
eq "refuses to run without an explicit file list" "2" "$?"

git -C "$R5" commit -qm "Task 1"
J=$(run "$R5" status)
eq "the dependency unblocks once its task is done" "2" "$(printf '%s' "$J" | jq -r '.next.task.n')"
eq "and blocked drops accordingly"                        "1" "$(printf '%s' "$J" | jq -r '.next.blocked')"

run "$R5" finish 2 -- b.go >/dev/null && git -C "$R5" commit -qm "Task 2"
run "$R5" finish 3 -- README.md >/dev/null && git -C "$R5" commit -qm "Task 3"
J=$(run "$R5" status)
eq "reports done when every task is done" "true" "$(printf '%s' "$J" | jq -r '.next.done')"
eq "and hands back no task"                  "null" "$(printf '%s' "$J" | jq -r '.next.task')"

R6=$(new_repo); mkdir -p "$R6/tasks"; printf -- '- [ ] Task 1: x\n' > "$R6/tasks/s.md"
git -C "$R6" add -A && git -C "$R6" commit -qm "No task record"
run "$R6" status >/dev/null 2>&1
eq "status refuses without a task record rather than parsing prose" "2" "$?"

# --------------------------------------------------------------------------------
printf '\nverify\n'

R7=$(new_repo)
printf 'module x\n' > "$R7/go.mod"; printf 'package x\n' > "$R7/x.go"
git -C "$R7" add -A && git -C "$R7" commit -qm "Seed go"
git -C "$R7" switch -qc feat
printf 'package x\n\nfunc Orphan() {}\n\nfunc Used() {}\n' > "$R7/y.go"
printf 'package x\n\nfunc call() { Used() }\n' > "$R7/z.go"
git -C "$R7" add -A && git -C "$R7" commit -qm "Add symbols"

# A repo with no remote must still resolve a default branch. Getting this wrong made
# base == HEAD, which made every base..HEAD diff empty and every scoped check vacuous.
eq "resolves a default branch without a remote" "main" "$(run "$R7" prepare | jq -r '.default_branch')"
eq "and a base that is not HEAD" "false" \
   "$(run "$R7" prepare | jq -r '.merge_base == null or (.merge_base == "'"$(git -C "$R7" rev-parse HEAD)"'")')"

receipt_ok "$R7" "go test ./..." >/dev/null
V=$(run "$R7" verify)
eq "a fresh passing receipt is not vacuous" "0" \
   "$(printf '%s' "$V" | jq -r '[.findings[] | select(.check=="unproven-suite")] | length')"

printf 'runner: no files changed, skip running tests\n' > "$R7/out.txt"
run "$R7" receipt --command "task test" --passed --output-file "$R7/out.txt" >/dev/null
eq "a green receipt whose output shows nothing ran is vacuous" "block" \
   "$(run "$R7" verify | jq -r '.findings[] | select(.check=="unproven-suite") | .severity')"
rm -f "$R7/out.txt"

printf '====== 10 passed in 1.2s ======\n120 tests, 0 failures\n' > "$R7/out.txt"
run "$R7" receipt --command "task test" --passed --output-file "$R7/out.txt" >/dev/null
eq "a green receipt whose test count ends in 0 is not vacuous" "0" \
   "$(run "$R7" verify | jq -r '[.findings[] | select(.check=="unproven-suite")] | length')"
rm -f "$R7/out.txt"

# A package that built and ran with none of its tests matching — every test in it behind
# a build tag this suite did not ask for. That is a fact about one package, and one of
# them beside a wall of `ok` lines used to block the whole receipt.
printf 'ok  \tt/a\t0.2s\nok  \tt/b\t[no tests to run]\nok  \tt/c\t0.1s\n' > "$R7/out.txt"
run "$R7" receipt --command "go test ./..." --passed --output-file "$R7/out.txt" >/dev/null
eq "a package with no tests to run beside packages that ran is not vacuous" "0" \
   "$(run "$R7" verify | jq -r '[.findings[] | select(.check=="unproven-suite")] | length')"

# ...but a suite where nothing ran at all still is.
printf 'ok  \tt/b\t[no tests to run]\n' > "$R7/out.txt"
run "$R7" receipt --command "go test ./..." --passed --output-file "$R7/out.txt" >/dev/null
eq "and one where no package ran anything still is" "block" \
   "$(run "$R7" verify | jq -r '.findings[] | select(.check=="unproven-suite") | .severity')"

# A count that ends in zero is a count, not a zero: 1170 holds the text `0 passed`.
printf 'ok  \tt/a\t0.2s\n Test Files  25 passed (25)\n      Tests  1170 passed (1170)\n' > "$R7/out.txt"
run "$R7" receipt --command "task test" --passed --output-file "$R7/out.txt" >/dev/null
eq "a suite of 1170 passed tests is not vacuous" "0" \
   "$(run "$R7" verify | jq -r '[.findings[] | select(.check=="unproven-suite")] | length')"

printf '      Tests  0 passed (0)\n' > "$R7/out.txt"
run "$R7" receipt --command "task test" --passed --output-file "$R7/out.txt" >/dev/null
eq "and a suite of 0 passed tests still is" "block" \
   "$(run "$R7" verify | jq -r '.findings[] | select(.check=="unproven-suite") | .severity')"
rm -f "$R7/out.txt"
receipt_ok "$R7" "go test ./..." >/dev/null

printf 'staged\n' > "$R7/tail.go"; git -C "$R7" add "$R7/tail.go"
eq "staged-but-uncommitted work blocks" "block" \
   "$(run "$R7" verify | jq -r '.findings[] | select(.check=="uncommitted-work") | .severity')"

# --------------------------------------------------------------------------------
printf '\nreceipt and gate\n'

R4=$(new_repo)
mkdir -p "$R4/tasks"
cat > "$R4/tasks/story.md" <<'EOF'
### Task 1: Done
### Task 2: Not done
EOF
printf '{"tasks":[{"n":1,"title":"Done","depends_on":[],"done":true},{"n":2,"title":"Not done","depends_on":[],"done":false}]}\n' > "$R4/tasks/story.json"
git -C "$R4" add -A && git -C "$R4" commit -qm "Add tasks"

G=$(run "$R4" land --check); RC=$?
eq "gate refuses while a task is open" "false" "$(printf '%s' "$G" | jq -r '.checks[] | select(.name=="tasks-complete") | .ok')"
eq "gate exits non-zero when not ok"        "1"     "$RC"
eq "no receipt recorded is reported as such" "false" "$(printf '%s' "$G" | jq -r '.checks[] | select(.name=="receipt-fresh") | .ok')"

jq '.tasks |= map(.done = true)' "$R4/tasks/story.json" > "$R4/tasks/t" && mv -f "$R4/tasks/t" "$R4/tasks/story.json"
git -C "$R4" add -A && git -C "$R4" commit -qm "Finish task 2"
eq "gate accepts a fully done breakdown" "true" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="tasks-complete") | .ok')"

receipt_ok "$R4" "task test" >/dev/null
eq "a receipt at HEAD is fresh" "true" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="receipt-fresh") | .ok')"

printf 'a fix applied after the suite ran\n' >> "$R4/README.md"
git -C "$R4" add -A && git -C "$R4" commit -qm "Apply an audit fix"
eq "a receipt from before a later commit is stale" "false" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="receipt-fresh") | .ok')"
case "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="receipt-fresh") | .detail')" in
  *"the tree changed after the suite ran"*) ok "and says why, in the terms that matter" ;;
  *) bad "and says why" "mentions the tree changing" "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="receipt-fresh") | .detail')" ;;
esac

receipt_ok "$R4" "task test" >/dev/null
eq "re-running the suite clears it" "true" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="receipt-fresh") | .ok')"

# The archive lands as a tasks/-only commit after the last green.
printf '\nnotes\n' >> "$R4/tasks/story.md"
git -C "$R4" add -A && git -C "$R4" commit -qm "Note the breakdown"
eq "a commit that touches only the plan files keeps the receipt fresh" "true" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="receipt-fresh") | .ok')"
eq "and verify does not call it vacuous either" "0" \
   "$(run "$R4" verify | jq -r '[.findings[] | select(.check == "unproven-suite")] | length')"
printf 'package p\n' > "$R4/tasks/code.go"
git -C "$R4" add -A && git -C "$R4" commit -qm "Code under a directory called tasks"
eq "code under tasks/ still counts as code" "false" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="receipt-fresh") | .ok')"
receipt_ok "$R4" "task test" >/dev/null
eq "prepare reports the code tree the gate compares by" "40" \
   "$(run "$R4" prepare | jq -r '.code_tree | length')"

# With a run ledger the landing decision is `clerk step`'s: `land` asks it and refuses
# unless the run has reached the land row, so a `land` typed directly cannot walk past
# the audit, the story re-read or the verify step. Three of six measured runs landed
# over a verify block when the gate read only two of the ledger's files on its own.
R4L="$(git -C "$R4" rev-parse --path-format=absolute --git-common-dir)/clerk/runs/$(git -C "$R4" rev-parse --abbrev-ref HEAD)"
mkdir -p "$R4L" && printf '{"slug":"x","request":"x"}\n' > "$R4L/run.json"
L=$(run "$R4" land --audit-accepted); RC=$?
eq "with a run ledger, land defers to clerk step and refuses while the run is elsewhere" "false|ground" \
   "$(printf '%s' "$L" | jq -r '[(.landed|tostring), .step] | join("|")')"
eq "and exits non-zero"                                                                 "1" "$RC"
rm -rf "$R4L"
eq "without a ledger, land --check is the four predicates and nothing else"             "4" \
   "$(run "$R4" land --check | jq -r '.checks | length')"

printf 'loose\n' > "$R4/loose.txt"
eq "an untracked file blocks the gate" "false" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="tree-clean") | .ok')"
rm "$R4/loose.txt"

eq "the audit predicate is never inferred" "false" \
   "$(run "$R4" land --check | jq -r '.checks[] | select(.name=="audit-accepted") | .ok')"

G=$(run "$R4" land --check --audit-accepted); RC=$?
eq "all four pass once the audit is asserted" "true" "$(printf '%s' "$G" | jq -r '.ok')"
eq "and the gate exits zero"                  "0"    "$RC"

# --------------------------------------------------------------------------------
printf '\nreceipt guards\n'

receipt_failed "$R4" "task test" >/dev/null
eq "a failed receipt does not satisfy the gate" "false" \
   "$(run "$R4" land --check --audit-accepted | jq -r '.checks[] | select(.name=="receipt-fresh") | .ok')"

run "$R4" receipt >/dev/null 2>&1
eq "receipt requires --command" "2" "$?"

# The output is the evidence. Without it `--passed` is an assertion with nothing behind
# it, and the vacuity check downstream degrades from a block to a hint — the one shape a
# receipt exists to make impossible.
run "$R4" receipt --command "task test" --passed >/dev/null 2>&1
eq "receipt requires --output-file" "2" "$?"

run "$R4" receipt --command "task test" --passed --output-file "$R4/../nope.log" >/dev/null 2>&1
eq "and refuses a file that is not there" "1" "$?"

EMPTY=$(mktemp)
run "$R4" receipt --command "task test" --passed --output-file "$EMPTY" >/dev/null 2>&1
eq "and refuses an empty one, which is not evidence" "1" "$?"
rm -f "$EMPTY"

# The run's own exit code outranks the caller's claim about it.
MIS=$(mktemp); printf 'FAIL\tt/a\nclerk_exit=1\n' > "$MIS"
run "$R4" receipt --command "task test" --passed --output-file "$MIS" >/dev/null 2>&1
eq "a green claimed over a clerk_exit=1 is refused" "1" "$?"
printf 'ok  \tt/a\t0.1s\nclerk_exit=0\n' > "$MIS"
run "$R4" receipt --command "task test" --failed --output-file "$MIS" >/dev/null 2>&1
eq "and a red claimed over clerk_exit=0 likewise" "1" "$?"
eq "the recorded receipt keeps the exit code it read" "0" \
   "$(run "$R4" receipt --command "task test" --passed --output-file "$MIS" | jq -r '.exit_code')"
rm -f "$MIS"

# An output file older than the commit it claims to describe was written before that tree
# existed, so whatever it proves, it is not this.
OLD=$(mktemp); printf 'ok  \tt/a\t0.1s\n' > "$OLD"; touch -t 200001010000 "$OLD"
run "$R4" receipt --command "task test" --passed --output-file "$OLD" >/dev/null 2>&1
eq "and output written before HEAD is refused as describing an earlier tree" "1" "$?"
rm -f "$OLD"


# --------------------------------------------------------------------------------
printf '\nland\n'

R8=$(new_repo)
mkdir -p "$R8/tasks"
printf -- '### Task 1: Only task\n' > "$R8/tasks/feature.md"
printf '{"tasks":[{"n":1,"title":"Only task","depends_on":[],"done":false}]}\n' > "$R8/tasks/feature.json"
git -C "$R8" add -A && git -C "$R8" commit -qm "Plan"
git -C "$R8" switch -qc feature

L=$(run "$R8" land); RC=$?
eq "land refuses while the gate is shut" "false" "$(printf '%s' "$L" | jq -r '.landed')"
eq "and says which check is why"        "a land check failed" "$(printf '%s' "$L" | jq -r '.reason')"
eq "and exits non-zero"                  "1" "$RC"

run "$R8" finish 1 -- tasks/feature.md >/dev/null 2>&1
R8DIR="$(git -C "$R8" rev-parse --absolute-git-dir)/clerk/tasks"
eq "finish files a task's record under its own breakdown" "1" \
   "$(ls "$R8DIR/feature"/*.json 2>/dev/null | wc -l | tr -d ' ')"
# Keyed on the task number alone these collided across stories and outlived the runs
# that wrote them, so a later verify read the file lists of a breakdown archived weeks
# earlier and warned about task numbers the current one does not have.
mkdir -p "$R8DIR/elsewhere"
printf '{"n":9,"at":"2026-01-01T00:00:00Z","files":["tasks/feature.md"]}' > "$R8DIR/elsewhere/9.json"
eq "and verify reads only the breakdown it was given" "0" \
   "$(run "$R8" verify --tasks-file tasks/feature.md | jq -r '[.findings[] | select(.check=="scattered-task")] | length')"
git -C "$R8" add -A && git -C "$R8" commit -qm "Do task 1"
receipt_ok "$R8" "go test ./..." >/dev/null

L=$(run "$R8" land --audit-accepted)
eq "archives the breakdown onto the feature branch" "tasks/completed/feature.md" \
   "$(printf '%s' "$L" | jq -r '.archived')"
eq "the archive commit is on the branch, not the default one" "feature" \
   "$(git -C "$R8" rev-parse --abbrev-ref HEAD)"
eq "the task record is archived alongside it" "1" \
   "$(ls "$R8"/tasks/completed/feature.json 2>/dev/null | wc -l | tr -d ' ')"
eq "and it does not land without being asked" "false" "$(printf '%s' "$L" | jq -r '.landed')"
eq "but it says how to land it"               "true"  \
   "$(printf '%s' "$L" | jq -r '.to_land | test("merge --ff-only")')"
eq "archiving takes the breakdown's task records with it" "0" \
   "$(ls -d "$R8DIR/feature" 2>/dev/null | wc -l | tr -d ' ')"
eq "and leaves a breakdown still in flight alone" "1" \
   "$(ls "$R8DIR/elsewhere"/*.json 2>/dev/null | wc -l | tr -d ' ')"

# A repo whose tasks/ holds several breakdowns. Every other command refuses that and
# says to name one. land used to archive nothing and still report the landing worked,
# leaving the breakdown behind for the next run to count as in-flight — and the gate does
# not catch it, because once any run has archived something the gate passes on that
# record rather than on a breakdown it resolved itself.
RAMB=$(new_repo)
mkdir -p "$RAMB/tasks"
for story in alpha beta gamma; do
  printf '### Task 1: Do it\n' > "$RAMB/tasks/$story.md"
  printf '{"story":"%s","tasks_file":"tasks/%s.md","tasks":[{"n":1,"title":"Do it","language":"Go","testable":true,"depends_on":[],"affected_files":["a.go"],"done":true}]}\n' \
    "$story" "$story" > "$RAMB/tasks/$story.json"
done
printf 'package a\n' > "$RAMB/a.go"
git -C "$RAMB" add -A && git -C "$RAMB" commit -qm "Three breakdowns"
git -C "$RAMB" checkout -q -b feature
receipt_ok "$RAMB" "go test ./..." >/dev/null
eq "fixture: naming one archives it and records that it did" "tasks/completed/alpha.md" \
   "$(run "$RAMB" land --no-integrate --audit-accepted --tasks-file tasks/alpha.md | jq -r '.archived')"

receipt_ok "$RAMB" "go test ./..." >/dev/null
A=$(run "$RAMB" land --no-integrate --audit-accepted 2>&1); RC=$?
eq "land refuses while tasks/ still holds several" "2" "$RC"
eq "and names them rather than archiving nothing" "1" \
   "$(printf '%s' "$A" | grep -c 'name the one this run is building')"
eq "both breakdowns are still there to be named" "2" \
   "$(ls "$RAMB"/tasks/beta.md "$RAMB"/tasks/gamma.md 2>/dev/null | wc -l | tr -d ' ')"

receipt_ok "$R8" "go test ./..." >/dev/null
L=$(run "$R8" land --integrate --audit-accepted)
eq "lands with --integrate"          "true"    "$(printf '%s' "$L" | jq -r '.landed')"
eq "onto the default branch"         "main"    "$(printf '%s' "$L" | jq -r '.base_branch')"
eq "deletes the feature branch"      "0"       "$(git -C "$R8" branch --list feature | wc -l | tr -d ' ')"
eq "and never pushes"                "false"   "$(printf '%s' "$L" | jq -r '.pushed')"
# deleted_branch is reported from what git actually did, not assumed from having asked.
eq "names the branch it deleted"     "feature" "$(printf '%s' "$L" | jq -r '.deleted_branch')"
eq "with nothing left behind to say" "null"    "$(printf '%s' "$L" | jq -r '.branch_left')"

# A base that moved. --integrate was only ever exercised where the replay is a no-op, so
# the one check that reads HEAD on both sides of the rebase — green-before is not
# green-after — had nothing asserting it fires. It is the check most easily disabled by
# accident, because both reads look like the same read.
RMB=$(new_repo)
mkdir -p "$RMB/tasks"
printf -- '### Task 1: Only task\n' > "$RMB/tasks/story.md"
printf '{"tasks":[{"n":1,"title":"Only task","depends_on":[],"done":false}]}\n' > "$RMB/tasks/story.json"
git -C "$RMB" add -A && git -C "$RMB" commit -qm "Plan"
git -C "$RMB" switch -qc feature
printf 'the feature\n' > "$RMB/feature.txt"
run "$RMB" finish 1 -- feature.txt >/dev/null 2>&1
git -C "$RMB" commit -qm "Add the feature"
# Someone else lands first, so the replay is a real one and HEAD comes out different.
git -C "$RMB" switch -q main
printf 'theirs\n' > "$RMB/other.txt"
git -C "$RMB" add -A && git -C "$RMB" commit -qm "Someone else lands first"
git -C "$RMB" switch -q feature
receipt_ok "$RMB" "go test ./..." >/dev/null
L=$(run "$RMB" land --integrate --audit-accepted); RC=$?
eq "a replay onto a moved base stops the land" "3" "$RC"
eq "and says the rebase is why"                "true" \
   "$(printf '%s' "$L" | jq -r '.rebased')"
eq "reading head on both sides of it, not once" "false" \
   "$(printf '%s' "$L" | jq -r '(.was == .now) | tostring')"
eq "and sends the run back through the suite"  "1" \
   "$(printf '%s' "$L" | grep -c 'clerk receipt')"
eq "because the other land brought code"       "true" \
   "$(printf '%s' "$L" | jq -r '.code_changed')"
eq "with no run ledger, it does not send the caller to clerk step" "false" \
   "$(printf '%s' "$L" | jq -r '.next_step | contains("clerk step")')"
eq "the branch is left rebased, not merged"    "0" \
   "$(git -C "$RMB" rev-list --count feature..main)"

# A base that moved only by files under tasks/: the plan of another story, and the
# learnings of another run. The code tree leaves them out, so the receipt still holds.
RMT=$(new_repo)
mkdir -p "$RMT/tasks"
printf -- '### Task 1: Only task\n' > "$RMT/tasks/story.md"
printf '{"tasks":[{"n":1,"title":"Only task","depends_on":[],"done":false}]}\n' > "$RMT/tasks/story.json"
git -C "$RMT" add -A && git -C "$RMT" commit -qm "Plan"
git -C "$RMT" switch -qc feature
printf 'the feature\n' > "$RMT/feature.txt"
run "$RMT" finish 1 -- feature.txt >/dev/null 2>&1
git -C "$RMT" commit -qm "Add the feature"
git -C "$RMT" switch -q main
mkdir -p "$RMT/tasks/other"
printf 'deliverables: []\n' > "$RMT/tasks/other/plan.yaml"
printf '## A learning\n' > "$RMT/tasks/learnings.md"
git -C "$RMT" add -A && git -C "$RMT" commit -qm "Plan another story, and record a learning"
git -C "$RMT" switch -q feature
receipt_ok "$RMT" "go test ./..." >/dev/null
L=$(run "$RMT" land --integrate --audit-accepted); RC=$?
eq "a replay onto a base that moved only under tasks/ also stops the land" "3|true" \
   "$RC|$(printf '%s' "$L" | jq -r '.rebased')"
eq "and says that the code did not change, and asks for no new suite run" "false|0" \
   "$(printf '%s' "$L" | jq -r '.code_changed')|$(printf '%s' "$L" | grep -c 'clerk receipt')"
eq "the second land lands with the receipt from before the rebase" "true" \
   "$(run "$RMT" land --integrate --audit-accepted | jq -r '.landed')"

# Typing neither --integrate nor --no-integrate is what makes the repo's own decision
# load-bearing, and land is the only caller that resolves a flag with no request to read.
# Reaching for the request argument it does not pass aborted the subshell under `set -u`,
# so land was handed an empty string and read it as an answer — reporting integration off
# with an unnamed source while a tracked clerk.json said to integrate.
RCFG=$(new_repo)
mkdir -p "$RCFG/tasks"
printf '### Task 1: Only task\n' > "$RCFG/tasks/feature.md"
printf '{"tasks":[{"n":1,"title":"Only task","depends_on":[],"done":false}]}\n' > "$RCFG/tasks/feature.json"
printf '{"integrate": true}\n' > "$RCFG/tasks/clerk.json"
printf 'package a\n' > "$RCFG/a.go"
git -C "$RCFG" add -A && git -C "$RCFG" commit -qm "Plan"
git -C "$RCFG" switch -qc feature
run "$RCFG" finish 1 -- a.go >/dev/null 2>&1
git -C "$RCFG" commit -qm "Do task 1" -q
receipt_ok "$RCFG" "go test ./..." >/dev/null
E=$(run "$RCFG" land --audit-accepted 2>"$RCFG.err")
eq "land with nothing typed integrates because the repo says to" "true" \
   "$(printf '%s' "$E" | jq -r '.landed')"
eq "and names the file that decided it" "tasks/clerk.json" \
   "$(printf '%s' "$E" | jq -r '.integrate_source')"
eq "and resolving it says nothing on stderr" "0" "$(wc -l < "$RCFG.err" | tr -d ' ')"

# Landing from inside a worktree fast-forwards the default branch in the main checkout, and
# removes the worktree before it deletes the branch: `git branch -d` refuses a branch that a
# worktree holds.
R23=$(new_repo)
mkdir -p "$R23/tasks"
printf '# S\n\n## Task 1: A\n' > "$R23/tasks/s.md"
printf '{"story":"s","tasks":[{"n":1,"title":"A","depends_on":[],"done":true}]}\n' > "$R23/tasks/s.json"
git -C "$R23" add -A && git -C "$R23" commit -qm "Plan"
WT5="$R23/.wt/feat"
git -C "$R23" worktree add -q -b feat "$WT5" >/dev/null 2>&1
printf 'x\n' > "$WT5/x.txt"; git -C "$WT5" add -A && git -C "$WT5" commit -qm "Work"
receipt_ok "$WT5" "true" >/dev/null
L=$(run "$WT5" land --integrate --audit-accepted)
eq "landing from inside a worktree lands the work in the main checkout" "true|1" \
   "$(printf '%s' "$L" | jq -r '.landed')|$(git -C "$R23" log --oneline main | grep -c 'Work')"
eq "removes the worktree"                    "1" "$(git -C "$R23" worktree list | wc -l | tr -d ' ')"
eq "and deletes the branch it was holding"   "0|feat" \
   "$(git -C "$R23" branch --list feat | wc -l | tr -d ' ')|$(printf '%s' "$L" | jq -r '.deleted_branch')"


# The usage text promises every command takes --tasks-file. land did not, and its gate —
# which resolves the breakdown itself — failed asking to be passed the flag land refused.
# A dead end reached with the work finished and every other predicate green.
R25=$(new_repo)
mkdir -p "$R25/tasks"
printf '# A\n\n## Task 1: A\n' > "$R25/tasks/alpha.md"
printf '{"story":"alpha","tasks":[{"n":1,"title":"A","depends_on":[],"done":true}]}\n' > "$R25/tasks/alpha.json"
printf '# B\n\n## Task 1: B\n' > "$R25/tasks/beta.md"
printf '{"story":"beta","tasks":[{"n":1,"title":"B","depends_on":[],"done":false}]}\n' > "$R25/tasks/beta.json"
git -C "$R25" add -A && git -C "$R25" commit -qm "Two breakdowns"
git -C "$R25" switch -qc feat
printf 'x\n' > "$R25/x.txt"; git -C "$R25" add -A && git -C "$R25" commit -qm "Work"
receipt_ok "$R25" "true" >/dev/null

run "$R25" land --audit-accepted --tasks-file tasks/alpha.md >/dev/null 2>&1
eq "land accepts --tasks-file like every other command" "0" "$?"
L=$(run "$R25" land --audit-accepted --tasks-file tasks/alpha.md)
eq "its gate resolves the breakdown it was named" "true" \
   "$(printf '%s' "$L" | jq -r '[.land_checks.checks[]? | select(.name=="tasks-complete") | .ok] | first // true')"
eq "and it archives that one"      "yes" "$([ -f "$R25/tasks/completed/alpha.md" ] && echo yes || echo no)"
eq "leaving the other where it was" "yes" "$([ -f "$R25/tasks/beta.md" ] && echo yes || echo no)"

# --------------------------------------------------------------------------------
printf '\nthe whole flow inside a worktree\n'

# The skill's primary shape is a worktree, and every task-file command was resolving
# the breakdown against the MAIN repo root — so `git add` rejected it as outside the
# repository and the run died on the first commit.
R13=$(new_repo)
mkdir -p "$R13/tasks"
printf -- '### Task 1: Only task\n' > "$R13/tasks/wt.md"
printf '{"tasks":[{"n":1,"title":"Only task","depends_on":[],"done":false}]}\n' > "$R13/tasks/wt.json"
printf 'package a\n' > "$R13/a.go"
git -C "$R13" add -A && git -C "$R13" commit -qm "Plan"
WT2="$R13/../wtflow-$(basename "$R13")"
git -C "$R13" worktree add -q -b flow "$WT2" >/dev/null 2>&1

eq "prepare finds the breakdown in the worktree" "$(cd "$WT2" && pwd -P)/tasks/wt.md" \
   "$(run "$WT2" prepare | jq -r '.tasks_file')"
eq "status reads the worktree's task record" "1" "$(run "$WT2" status | jq -r '.next.task.n')"

printf 'edit\n' >> "$WT2/a.go"
C=$(run "$WT2" finish 1 -- a.go); RC=$?
eq "complete succeeds inside a worktree" "0" "$RC"
eq "and stages the worktree's task record" "2" "$(git -C "$WT2" diff --cached --name-only | wc -l | tr -d ' ')"
eq "and records its state under the worktree git dir, filed under the breakdown" "1" \
   "$(ls "$(git -C "$WT2" rev-parse --absolute-git-dir)/clerk/tasks/wt"/*.json 2>/dev/null | wc -l | tr -d ' ')"
eq "the main checkout's task record is untouched" "false" \
   "$(jq -r '.tasks[0].done' "$R13/tasks/wt.json")"

git -C "$WT2" commit -qm "Task 1"
receipt_ok "$WT2" "go test ./..." >/dev/null
eq "gate reads the worktree breakdown" "true" \
   "$(run "$WT2" land --check --audit-accepted | jq -r '.checks[] | select(.name=="tasks-complete") | .ok')"

L=$(run "$WT2" land --audit-accepted)
eq "land archives inside the worktree" "tasks/completed/wt.md" "$(printf '%s' "$L" | jq -r '.archived')"
eq "and the archive landed on the worktree branch" "1" \
   "$(git -C "$WT2" log --oneline -1 --name-only | grep -c 'tasks/completed/wt.md' | tr -d ' ')"

receipt_ok "$WT2" "go test ./..." >/dev/null
L=$(run "$WT2" land --integrate --audit-accepted)
eq "integrating from inside a worktree lands in the main checkout, and removes the worktree" "true|1|no" \
   "$(printf '%s' "$L" | jq -r '.landed')|$(git -C "$R13" log --oneline main | grep -c 'Task 1')|$([ -d "$WT2" ] && echo yes || echo no)"


# --------------------------------------------------------------------------------
# --------------------------------------------------------------------------------

# --------------------------------------------------------------------------------
printf '\nprogress lives in one place\n'

R14=$(new_repo); mkdir -p "$R14/tasks"
printf -- '### Task 1: One\n\n**Depends on:** None\n\n### Task 2: Two\n\n**Depends on:** Task 1\n' > "$R14/tasks/one.md"
printf 'package a\n' > "$R14/a.go"
git -C "$R14" add -A && git -C "$R14" commit -qm Plan
jq -n '{tasks: [{n: 1, title: "One", depends_on: [], done: false}, {n: 2, title: "Two", depends_on: [1], done: false}]}' > "$R14/tasks/one.json"
git -C "$R14" add -A && git -C "$R14" commit -qm Sidecar

eq "a breakdown with no checkboxes works end to end" "1" "$(run "$R14" status | jq -r '.next.task.n')"
eq "status counts what is left"                      "0|2" \
   "$(run "$R14" status | jq -r '.done')|$(run "$R14" status | jq -r '.remaining')"

printf 'edit\n' >> "$R14/a.go"
run "$R14" finish 1 -- a.go >/dev/null
eq "finish needs no checkbox to record progress" "true" "$(jq -r '.tasks[0].done' "$R14/tasks/one.json")"
eq "and status follows"                          "1|1" \
   "$(run "$R14" status | jq -r '.done')|$(run "$R14" status | jq -r '.remaining')"
eq "status names what still blocks a task"       "" \
   "$(run "$R14" status | jq -r '.progress[1].blocked_by | join(",")')"

# The markdown is never rewritten now, so a task commit carries only code and task record.
eq "the breakdown itself is not touched" "0" \
   "$(git -C "$R14" diff --cached --name-only | grep -c 'one.md' | tr -d ' ')"

# Formatting must match between the two writers or the first finish reformats the file.
eq "finish does not reformat the task record it read" "2" \
   "$(git -C "$R14" diff --cached -- tasks/one.json | grep -cE '^[-+][^-+]' | tr -d ' ')"



# --------------------------------------------------------------------------------
printf '\nresuming, and the breakdown a run edits\n'

R16=$(new_repo); mkdir -p "$R16/tasks"
printf -- '### Task 1: One\n\n**Acceptance Criteria:**\n- [ ] first\n- [ ] second\n\n**Depends on:** None\n\n### Task 2: Two\n\n**Depends on:** Task 1\n' > "$R16/tasks/r.md"
printf 'package a\n' > "$R16/a.go"
git -C "$R16" add -A && git -C "$R16" commit -qm Plan
jq -n '{tasks: [{n: 1, title: "One", depends_on: [], done: false}, {n: 2, title: "Two", depends_on: [1], done: false}]}' > "$R16/tasks/r.json" && git -C "$R16" add -A && git -C "$R16" commit -qm Sidecar

# A task section's acceptance criteria are ticked by hand as they are verified, so the
# breakdown stays a file the run edits even though progress left it.
printf 'edit\n' >> "$R16/a.go"
sed -i.bak 's/- \[ \] first/- [x] first/' "$R16/tasks/r.md" && rm -f "$R16/tasks/r.md.bak"
F=$(run "$R16" finish 1 -- a.go)
eq "finish stages a breakdown the run modified" "true" "$(printf '%s' "$F" | jq -r '.breakdown_staged')"
eq "so nothing is left dirty behind it"        "0" \
   "$(cd "$R16" && git status --porcelain | grep -c '^ M' | tr -d ' ')"

# An untouched breakdown is not swept into the commit.
git -C "$R16" commit -qm "Task 1"
printf 'more\n' >> "$R16/a.go"
F=$(run "$R16" finish 2 -- a.go)
eq "an untouched breakdown is left alone" "false" "$(printf '%s' "$F" | jq -r '.breakdown_staged')"
git -C "$R16" reset -q --hard HEAD

# prepare gives a resuming run what it needs to avoid starting over.
P=$(run "$R16" prepare)
eq "prepare lists the repo's worktrees"     "main" "$(printf '%s' "$P" | jq -r '.worktrees[0].branch')"
eq "and every breakdown with its progress"  "1|2" \
   "$(printf '%s' "$P" | jq -r '.breakdowns[0].done')|$(printf '%s' "$P" | jq -r '.breakdowns[0].total')"
eq "flagging one that is part-built"        "true|false" \
   "$(printf '%s' "$P" | jq -r '.breakdowns[0].started')|$(printf '%s' "$P" | jq -r '.breakdowns[0].finished')"

WT3="$R16/../wtr-$(basename "$R16")"
git -C "$R16" worktree add -q -b resumed "$WT3" >/dev/null 2>&1
eq "a worktree created for the feature is visible to prepare" "resumed" \
   "$(run "$R16" prepare | jq -r '.worktrees[] | select(.branch == "resumed") | .branch')"
git -C "$R16" worktree remove --force "$WT3" 2>/dev/null


# --------------------------------------------------------------------------------
printf '\nacceptance criteria, reported not gated\n'

R17=$(new_repo); mkdir -p "$R17/tasks"
cat > "$R17/tasks/c.md" <<'EOF'
## Contents
1. Task 1: One
2. Task 2: Two

### Task 1: One

**Acceptance Criteria:**
- [x] first
- [x] second
- [ ] third

**Depends on:** None

### Task 2: Two

**Acceptance Criteria:**
- [ ] alpha

**Depends on:** Task 1
EOF
printf 'package a\n' > "$R17/a.go"
git -C "$R17" add -A && git -C "$R17" commit -qm Plan
jq -n '{tasks: [{n: 1, title: "One", depends_on: [], done: false}, {n: 2, title: "Two", depends_on: [1], done: false}]}' > "$R17/tasks/c.json" && git -C "$R17" add -A && git -C "$R17" commit -qm Sidecar

S=$(run "$R17" status)
eq "counts criteria across the breakdown" "4|2|2" \
   "$(printf '%s' "$S" | jq -r '.criteria.total')|$(printf '%s' "$S" | jq -r '.criteria.ticked')|$(printf '%s' "$S" | jq -r '.criteria.unticked')"
eq "a contents list above the sections is not counted" "3" \
   "$(printf '%s' "$S" | jq -r '.progress[0].criteria.total')"

printf 'edit\n' >> "$R17/a.go"
run "$R17" finish 1 -- a.go >/dev/null
S=$(run "$R17" status)
eq "flags a task marked done with a criterion unwalked" "1" \
   "$(printf '%s' "$S" | jq -r '.done_with_unticked_criteria | join(",")')"

# Information only: it must not shut the gate.
git -C "$R17" commit -qm "Task 1"
printf 'more\n' >> "$R17/a.go"
run "$R17" finish 2 -- a.go >/dev/null && git -C "$R17" commit -qm "Task 2"
receipt_ok "$R17" "go test ./..." >/dev/null
eq "an unticked criterion does not shut the gate" "true" \
   "$(run "$R17" land --check --audit-accepted | jq -r '.ok')"
eq "though status still says so"                  "2" \
   "$(run "$R17" status | jq -r '.criteria.unticked')"


# --------------------------------------------------------------------------------
printf '\ncertainty and blast radius\n'

# Reported whatever the gears flag says. The flag decides whether a run changes how it
# drives; it must never decide whether the assessment can be read — a wave whose riskiest
# task is only findable by opening the task record is one where nobody will find it.
RC1=$(new_repo); mkdir -p "$RC1/tasks"
printf -- '### Task 1: One\n### Task 2: Two\n### Task 3: Three\n' > "$RC1/tasks/story.md"
cat > "$RC1/tasks/story.json" <<'EOF'
{"story":"demo","tasks_file":"tasks/story.md","tasks":[
 {"n":1,"title":"One","certainty":"high","blast_radius":"low","depends_on":[],"done":false},
 {"n":2,"title":"Two","certainty":"low","blast_radius":"high","depends_on":[],"done":false},
 {"n":3,"title":"Three","depends_on":[],"done":false}]}
EOF
git -C "$RC1" add -A && git -C "$RC1" commit -qm Plan

S=$(run "$RC1" status)
eq "status carries each task's assessment through" "high low" \
   "$(printf '%s' "$S" | jq -r '.progress[0] | [.certainty, .blast_radius] | join(" ")')"
eq "and rolls up the ones worth looking at" "2|2" \
   "$(printf '%s' "$S" | jq -r '[(.gears.low_certainty | join(",")), (.gears.high_blast_radius | join(","))] | join("|")')"

# A task planned before the fields existed and one judged routine are different facts, and
# a reader must be able to tell them apart: reporting the first as `low`/`low` would say
# the plan looked and found nothing, which it did not.
eq "an unassessed task is named as unassessed, not as routine" "3" \
   "$(printf '%s' "$S" | jq -r '.gears.unassessed | join(",")')"
eq "and reads as null rather than a value it was never given" "[null,null]" \
   "$(printf '%s' "$S" | jq -c '.progress[2] | [.certainty, .blast_radius]')"

# `next` hands the run the whole task object, so the two travel to the point of use with
# no second lookup — and a breakdown predating the fields still resolves rather than erroring.
eq "status hands the assessment to the run with the task" "1 high low" \
   "$(run "$RC1" status | jq -r '.next.task | [(.n|tostring), .certainty, .blast_radius] | join(" ")')"

RC2=$(new_repo); mkdir -p "$RC2/tasks"
printf -- '### Task 1: Legacy\n' > "$RC2/tasks/old.md"
printf '{"tasks":[{"n":1,"title":"Legacy","depends_on":[],"done":false}]}\n' > "$RC2/tasks/old.json"
git -C "$RC2" add -A && git -C "$RC2" commit -qm Plan
eq "a breakdown with no assessments still reports progress" "1" \
   "$(run "$RC2" status | jq -r '.total')"
eq "listing every task as unassessed" "1" \
   "$(run "$RC2" status | jq -r '.gears.unassessed | join(",")')"

# --------------------------------------------------------------------------------
printf '\nstatus --all\n'

R18=$(new_repo); mkdir -p "$R18/tasks/completed" "$R18/tasks/big-story/slice-one"
printf -- '### Task 1: One\n\n**Depends on:** None\n\n### Task 2: Two\n\n**Depends on:** Task 1\n' > "$R18/tasks/live.md"
printf -- '### Task 1: Old\n\n**Depends on:** None\n' > "$R18/tasks/completed/past.md"
git -C "$R18" add -A && git -C "$R18" commit -qm Plan
jq -n '{tasks: [{n: 1, title: "One", depends_on: [], done: false}, {n: 2, title: "Two", depends_on: [1], done: false}]}' > "$R18/tasks/live.json"
jq -n '{tasks: [{n: 1, title: "Old", depends_on: [], done: false}]}' > "$R18/tasks/completed/past.json"
# decompose-to-prs puts one breakdown per slice under tasks/<story>/<slice>/tasks.md.
printf -- '### Task 1: Sliced\n\n**Depends on:** None\n' > "$R18/tasks/big-story/slice-one/tasks.md"
jq -n '{tasks: [{n: 1, title: "Sliced", depends_on: [], done: false}]}' > "$R18/tasks/big-story/slice-one/tasks.json"

A=$(run "$R18" status --all)
eq "walks every breakdown, in flight and archived" "3" "$(printf '%s' "$A" | jq -r '.breakdowns | length')"
eq "marking which are archived"                    "1" \
   "$(printf '%s' "$A" | jq -r '[.breakdowns[] | select(.archived)] | length')"
eq "and carries each task through"                 "4" \
   "$(printf '%s' "$A" | jq -r '[.breakdowns[].progress[]] | length')"
eq "with the task record it read"                      "true" \
   "$(printf '%s' "$A" | jq -r '.breakdowns[0].task_record | endswith(".json")')"

# Paths must be work-tree relative. A consumer walking tasks/ has relative paths, and an
# absolute one silently fails to join — which reads as "this breakdown has no progress"
# rather than as an error, so the reporter falls back to whatever stale checklist is left.
eq "reports paths relative to the work tree" "tasks/live.md" \
   "$(printf '%s' "$A" | jq -r '[.breakdowns[].tasks_file | select(endswith("/live.md"))] | first')"
eq "and a slice nested under a story"        "tasks/big-story/slice-one/tasks.md" \
   "$(printf '%s' "$A" | jq -r '[.breakdowns[] | select(.tasks_file | contains("slice"))] | first | .tasks_file')"
eq "including archived ones"                 "tasks/completed/past.md" \
   "$(printf '%s' "$A" | jq -r '[.breakdowns[] | select(.archived) | .tasks_file] | first')"

# The shape the progress reporter consumes.
eq "flattens to one row per task" "4" \
   "$(printf '%s' "$A" | jq -r '.breakdowns[] | .tasks_file as $f | .progress[] | [$f, (.n|tostring)] | @tsv' | wc -l | tr -d ' ')"

# --------------------------------------------------------------------------------
printf '\na repo that keeps tasks/ out of history\n'

# The regime that sent a run into the main checkout: a fresh worktree only ever
# materialises tracked files, so an excluded breakdown is not in it, and resolving the
# breakdown against the work tree left the worktree the one place the run could not see
# its own plan. Every command has to find it at the main root instead.
R19=$(new_repo)
printf 'tasks\n' > "$R19/.gitignore"
git -C "$R19" add -A && git -C "$R19" commit -qm "Exclude tasks"
mkdir -p "$R19/tasks"
cat > "$R19/tasks/story.md" <<'EOF'
# Story

## Task 1: Add the type
**Depends on:** None
EOF
cat > "$R19/tasks/story.json" <<'EOF'
{"story":"story","tasks":[
 {"n":1,"title":"Add the type","language":"Go","testable":true,"depends_on":[],"affected_files":["a.go"]},
 {"n":2,"title":"Use it","language":"Go","testable":true,"depends_on":[1],"affected_files":["b.go"]}]}
EOF
printf 'package a\n' > "$R19/a.go"; printf 'package b\n' > "$R19/b.go"
git -C "$R19" add -A && git -C "$R19" commit -qm "Add code"

J=$(run "$R19" prepare)
eq "prepare says the breakdown is not tracked" "false" "$(printf '%s' "$J" | jq -r '.tasks_tracked')"
eq "and homes it at the main repo root"        "$R19" "$(printf '%s' "$J" | jq -r '.tasks_home')"
eq "and still finds it"                        "$R19/tasks/story.md" "$(printf '%s' "$J" | jq -r '.tasks_file')"

WT2="$R19/.wt/feature"
git -C "$R19" worktree add -q -b feature "$WT2" >/dev/null 2>&1
eq "a worktree does not contain the excluded breakdown" "" "$(ls "$WT2/tasks" 2>/dev/null)"
J=$(run "$WT2" prepare)
eq "yet prepare inside it resolves the breakdown anyway" "$R19/tasks/story.md" \
   "$(printf '%s' "$J" | jq -r '.tasks_file')"
eq "reporting the work tree it is standing in"          "$WT2" "$(printf '%s' "$J" | jq -r '.build_tree')"
eq "status picks up where the plan says"                "1"    "$(run "$WT2" status | jq -r '.next.task.n')"

printf 'package a2\n' > "$WT2/a.go"
C=$(run "$WT2" finish 1 -- a.go)
eq "finish reports the breakdown as untracked" "false" "$(printf '%s' "$C" | jq -r '.breakdown_tracked')"
eq "still marks the task done"                 "true"  "$(jq -r '.tasks[0].done' "$R19/tasks/story.json")"
eq "and stages only the code, never the task record" "a.go" \
   "$(git -C "$WT2" diff --cached --name-only | tr '\n' ',' | sed 's/,$//')"

git -C "$WT2" commit -qm "Task 1" >/dev/null
printf 'package b2\n' > "$WT2/b.go"
run "$WT2" finish 2 -- b.go >/dev/null 2>&1
eq "a second task in the worktree also succeeds" "0" "$?"
git -C "$WT2" commit -qm "Task 2" >/dev/null
eq "status reads progress from the excluded task record" "2|2" \
   "$(run "$WT2" status | jq -r '[.total, .done] | join("|")')"

receipt_ok "$WT2" "true" >/dev/null
L=$(run "$WT2" land --audit-accepted)
eq "land archives the breakdown by moving it, not committing it" \
   "$R19/tasks/completed/story.md" "$(printf '%s' "$L" | jq -r '.archived')"
eq "the archived breakdown is where it was moved to" "yes" \
   "$([ -f "$R19/tasks/completed/story.md" ] && echo yes || echo no)"
eq "its task record moved with it"                       "yes" \
   "$([ -f "$R19/tasks/completed/story.json" ] && echo yes || echo no)"
eq "and no archive commit was made"                  "Task 2" \
   "$(git -C "$WT2" log -1 --format=%s)"

# The tracked regime must keep staging the task record with the code — the guard against a
# progress record landing in a different commit from the work it stands for.
R20=$(new_repo)
mkdir -p "$R20/tasks"
printf '# Story\n\n## Task 1: Add it\n**Depends on:** None\n' > "$R20/tasks/story.md"
printf '{"story":"story","tasks":[{"n":1,"title":"Add it","language":"Go","testable":true,"depends_on":[],"affected_files":["a.go"]}]}\n' > "$R20/tasks/story.json"
printf 'package a\n' > "$R20/a.go"
git -C "$R20" add -A && git -C "$R20" commit -qm "Add plan"
printf 'package a2\n' > "$R20/a.go"
C=$(run "$R20" finish 1 -- a.go)
eq "a tracked breakdown is still reported as tracked" "true" "$(printf '%s' "$C" | jq -r '.breakdown_tracked')"
eq "and its task record still lands with the code"        "a.go,tasks/story.json" \
   "$(git -C "$R20" diff --cached --name-only | sort | tr '\n' ',' | sed 's/,$//')"

# A local default branch left unpulled sits behind the remote, and every branch cut from
# the remote measures as that many commits ahead of it. Counted against the wrong ref, a
# worktree nobody has built anything in reports as work under way and can never be resumed.
R24=$(new_repo)
ORIGIN=$(cd "$(mktemp -d)" && pwd -P)
git init -q --bare "$ORIGIN"
git -C "$R24" remote add origin "$ORIGIN"
mkdir -p "$R24/tasks/s/one"
printf '# D\n' > "$R24/tasks/s/one/tasks.md"
printf '{"story":"one","tasks":[{"n":1,"title":"A","depends_on":[],"done":false}]}\n' > "$R24/tasks/s/one/tasks.json"
cat > "$R24/tasks/s/plan.yaml" <<'EOF'
story: "S"
story_slug: s
deliverables:
  - id: one
    branch: s-one
    base: main
    wave: 1
    depends_on: []
    tasks: tasks/s/one/tasks.md
    status: pending
EOF
git -C "$R24" add -A && git -C "$R24" commit -qm "Plan"
printf 'moved on\n' > "$R24/moved.txt"
git -C "$R24" add -A && git -C "$R24" commit -qm "Work others pushed"
git -C "$R24" push -q origin main
git -C "$R24" reset -q --hard HEAD~1          # local main now trails origin/main
git -C "$R24" worktree add -q -b s-one "$R24/.wt/one" origin/main >/dev/null 2>&1
eq "fixture: the branch is ahead of the stale local default" "1" \
   "$(git -C "$R24" rev-list --count main..s-one)"
eq "but a worktree cut from the remote default is scaffolded, not in-progress" "scaffolded" \
   "$(run "$R24" story | jq -r '.[0].deliverables[0].state')"
eq "and carries no phantom commits of its own" "0" \
   "$(run "$R24" story | jq -r '.[0].deliverables[0].ahead')"
git -C "$R24" worktree remove --force "$R24/.wt/one" 2>/dev/null
rm -rf "$ORIGIN"

# --------------------------------------------------------------------------------
printf '\nnested breakdowns and the paths that reach them\n'

# decompose-to-deliverables writes tasks/<story>/<deliverable>/tasks.md. A flat glob over
# tasks/*.md sees none of them, which reads as "no breakdown" and sends a run off to
# decompose a story that was already decomposed.
R21=$(new_repo)
printf 'tasks\n' > "$R21/.gitignore"
git -C "$R21" add -A && git -C "$R21" commit -qm "Exclude tasks"
mkdir -p "$R21/tasks/the-story/first-deliverable"
printf '# D\n\n## Task 1: A\n**Depends on:** None\n' > "$R21/tasks/the-story/first-deliverable/tasks.md"
printf '{"story":"first","tasks":[{"n":1,"title":"A","language":"Go","testable":true,"depends_on":[],"affected_files":["a.go"]}]}\n' > "$R21/tasks/the-story/first-deliverable/tasks.json"
printf 'package a\n' > "$R21/a.go"
git -C "$R21" add -A && git -C "$R21" commit -qm "Add code"

eq "a breakdown nested under a story is found without being named" \
   "$R21/tasks/the-story/first-deliverable/tasks.md" "$(run "$R21" prepare | jq -r '.tasks_file')"
eq "and status resolves from it"   "1" "$(run "$R21" status | jq -r '.next.task.n')"
eq "prepare lists it as a breakdown" "1" "$(run "$R21" prepare | jq -r '.breakdowns | length')"

# Archiving must not make the repo look ambiguous. Archived breakdowns are still .md
# files under tasks/, so a recursive walk that counted them would refuse to resolve
# anything the moment a run had ever landed.
mkdir -p "$R21/tasks/completed"
printf '# Old\n' > "$R21/tasks/completed/older-story.md"
printf '{"story":"older","tasks":[{"n":1,"title":"X","depends_on":[],"done":true}]}\n' > "$R21/tasks/completed/older-story.json"
eq "an archived breakdown does not make the live one ambiguous" \
   "$R21/tasks/the-story/first-deliverable/tasks.md" "$(run "$R21" prepare | jq -r '.tasks_file')"
eq "though status --all still walks it" "2" \
   "$(run "$R21" status --all | jq -r '.breakdowns | length')"

# The path a person writes is relative to how the repo reads on disk. Inside a worktree
# that is not where an excluded breakdown lives, so the natural path missed and the error
# said the file did not exist — true of the path, false of the file.
WT3="$R21/.wt/feature"
git -C "$R21" worktree add -q -b feature "$WT3" >/dev/null 2>&1
eq "a relative --tasks-file resolves from inside a worktree" "1" \
   "$(run "$WT3" status --tasks-file tasks/the-story/first-deliverable/tasks.md | jq -r '.next.task.n')"
eq "an absolute one keeps working" "1" \
   "$(run "$WT3" status --tasks-file "$R21/tasks/the-story/first-deliverable/tasks.md" | jq -r '.next.task.n')"
eq "and no --tasks-file at all works too" "1" "$(run "$WT3" status | jq -r '.next.task.n')"

# --------------------------------------------------------------------------------
printf '\nstory — deliverable state derived, never read from the plan, except a deferral\n'

R22=$(new_repo)
mk_deliverable() {  # repo id total done
  local r=$1 id=$2 total=$3 done=$4 i body=
  mkdir -p "$r/tasks/story-a/$id"
  printf '# %s\n' "$id" > "$r/tasks/story-a/$id/tasks.md"
  i=1
  while [ "$i" -le "$total" ]; do
    body="$body{\"n\":$i,\"title\":\"t$i\",\"depends_on\":[],\"done\":$([ "$i" -le "$done" ] && echo true || echo false)},"
    i=$((i + 1))
  done
  printf '{"story":"%s","tasks":[%s]}\n' "$id" "${body%,}" > "$r/tasks/story-a/$id/tasks.json"
}
# plan_row <id> <wave> <deps> <status> [base]  — base defaults to the default branch
plan_row() { printf '  - id: %s\n    branch: br-%s\n    base: %s\n    wave: %s\n    depends_on: [%s]\n    tasks: tasks/story-a/%s/tasks.md\n    status: %s\n' "$1" "$1" "${5:-main}" "$2" "$3" "$1" "$4"; }

mkdir -p "$R22/tasks/story-a"
{ printf 'story: "A story"\nstory_slug: story-a\ndeliverables:\n'
  plan_row rebased   1 ''        merged
  plan_row gone      1 ''        pending
  plan_row building  1 ''        pending
  plan_row waiting   2 'rebased,building' pending
  plan_row unblocked 2 'rebased,gone'     pending
  plan_row finished  1 ''        pending
  plan_row stacked   2 'building'  pending   building
} > "$R22/tasks/story-a/plan.yaml"
mk_deliverable "$R22" rebased   3 3
mk_deliverable "$R22" gone      2 2
mk_deliverable "$R22" building  3 1
mk_deliverable "$R22" waiting   2 0
mk_deliverable "$R22" unblocked 2 0
mk_deliverable "$R22" finished  2 2
mk_deliverable "$R22" stacked   2 0
git -C "$R22" add -A && git -C "$R22" commit -qm "Plan the story"

# rebased: its patch is in main under a different sha — the shape --is-ancestor gets wrong
git -C "$R22" checkout -q -b br-rebased
printf 'one\n' > "$R22/r.txt"; git -C "$R22" add -A; git -C "$R22" commit -qm "Rebased work"
git -C "$R22" checkout -q main
# The same diff under a different commit message: a different SHA carrying an identical
# patch, which is what a rebase- or squash-merge leaves behind. Cherry-picking would not
# do it — same tree, parent, author and second produces a byte-identical commit object.
printf 'one\n' > "$R22/r.txt"; git -C "$R22" add -A; git -C "$R22" commit -qm "Rebased work, as it landed"
eq "fixture: the merged branch really does have a distinct sha" "1" \
   "$(git -C "$R22" rev-list --count main..br-rebased)"
# building: real commits, not in main
git -C "$R22" checkout -q -b br-building
printf 'two\n' > "$R22/b.txt"; git -C "$R22" add -A; git -C "$R22" commit -qm "Half done"
# finished: every task done but nothing merged
git -C "$R22" checkout -q main && git -C "$R22" checkout -q -b br-finished
printf 'three\n' > "$R22/f.txt"; git -C "$R22" add -A; git -C "$R22" commit -qm "All done"
git -C "$R22" checkout -q main
# gone: branch br-gone never created, task record says 2/2

S=$(run "$R22" story)
st() { printf '%s' "$S" | jq -r --arg i "$1" '.[0].deliverables[] | select(.id == $i) | .state'; }
eq "a rebase-merged branch reads as merged, not as unmerged work" "merged"         "$(st rebased)"
eq "a branch deleted after merging is settled by its task record"     "merged"         "$(st gone)"
eq "part-done work in flight is in-progress"                      "in-progress"    "$(st building)"
eq "all tasks done but nothing landed is awaiting-merge"          "awaiting-merge" "$(st finished)"
eq "a deliverable whose dependency is still building is blocked"  "blocked"        "$(st waiting)"
eq "and one whose dependencies all landed is ready"               "ready"          "$(st unblocked)"
eq "blocked names only the dependency that is not landed" "building" \
   "$(printf '%s' "$S" | jq -r '.[0].deliverables[] | select(.id=="waiting") | .blocked_by | join(",")')"
eq "merged says how it was established" "every commit on the branch is patch-present in the default branch" \
   "$(printf '%s' "$S" | jq -r '.[0].deliverables[] | select(.id=="rebased") | .evidence')"
eq "the plan's own status field is not copied into the output" "0" \
   "$(printf '%s' "$S" | jq -r '[.[0].deliverables[] | select(has("status"))] | length')"

# A deliverable with no depends_on used to lose its base: tab is IFS whitespace, so a
# run of them collapsed and every later field shifted left by one.
eq "a deliverable with no dependencies still carries its base" "main" \
   "$(printf '%s' "$S" | jq -r '.[0].deliverables[] | select(.id=="rebased") | .base')"
eq "and the base resolves to a commit a worktree can branch from" "$(git -C "$R22" rev-parse main)" \
   "$(printf '%s' "$S" | jq -r '.[0].deliverables[] | select(.id=="rebased") | .base_commit')"
eq "a stacked base resolves to its sibling's branch tip" "$(git -C "$R22" rev-parse br-building)" \
   "$(run "$R22" story tasks/story-a/plan.yaml | jq -r '.[0].deliverables[] | select(.id=="stacked") | .base_commit')"

# The drift that makes a driver scaffold a second worktree for work already under way.
git -C "$R22" branch waiting-something-else main
eq "a branch that is not the planned name is called out" "waiting-something-else" \
   "$(run "$R22" story | jq -r '.[0].deliverables[] | select(.id=="waiting") | .branch_alias')"

# A worktree exists but nothing is committed in it yet. Branch and task record both say
# untouched; only the worktree says a run already has this deliverable.
WT4="$R22/.wt/unblocked"
eq "before it is scaffolded, it reads as ready" "ready" "$(st unblocked)"
git -C "$R22" worktree add -q -b br-unblocked "$WT4" >/dev/null 2>&1
S=$(run "$R22" story)   # st() reads this snapshot; the worktree is new since the last one
eq "a worktree with nothing in it reads as scaffolded, not in-progress" "scaffolded" "$(st unblocked)"
eq "and names the worktree that claimed it" "$WT4" \
   "$(run "$R22" story | jq -r '.[0].deliverables[] | select(.id=="unblocked") | .worktree')"

mkdir -p "$R22/tasks/completed/older-story"
printf 'story: "Older"\nstory_slug: older\ndeliverables: []\n' > "$R22/tasks/completed/older-story/plan.yaml"
eq "with no plan named, archived plans are left out" "1" "$(run "$R22" story | jq -r 'length')"
eq "and naming one directly still works" "story-a" \
   "$(run "$R22" story tasks/story-a/plan.yaml | jq -r '.[0].story_slug')"

# A tracker id the caller gave decompose-to-deliverables survives as a field, not only as
# a slug prefix -- a prefix cannot be told apart from a title that happens to start with one.
eq "a plan with no ticket reports none" "null" "$(run "$R22" story | jq -r '.[0].ticket')"
printf 'ticket: "AGE-713"\n' >> "$R22/tasks/story-a/plan.yaml"
eq "and one that records a ticket carries it through" "AGE-713" \
   "$(run "$R22" story | jq -r '.[0].ticket')"
eq "a plan that nobody approved reports no approval" "null" "$(run "$R22" story | jq -r '.[0].approved')"
printf 'approved: 2026-10-08\n' >> "$R22/tasks/story-a/plan.yaml"
eq "and an approved plan carries the date of the approval" "2026-10-08" \
   "$(run "$R22" story | jq -r '.[0].approved')"
eq "--table renders a row per deliverable" "7" \
   "$(run "$R22" story --table | grep -cE '^  (merged|ready|blocked|scaffolded|in-progress|awaiting-merge)')"

printf '\nstory — a deferral is a decision, so the plan states it\n'

RDF=$(new_repo)
mkdir -p "$RDF/tasks/story-a"
{ printf 'story: "A story"\nstory_slug: story-a\ndeliverables:\n'
  plan_row paused        1 ''       deferred
  plan_row paused-later  2 'paused' deferred
  plan_row paused-landed 1 ''       deferred
  plan_row after-paused  2 'paused' pending
} > "$RDF/tasks/story-a/plan.yaml"
mk_deliverable "$RDF" paused        2 2
mk_deliverable "$RDF" paused-later  2 0
mk_deliverable "$RDF" paused-landed 2 2
mk_deliverable "$RDF" after-paused  2 0
git -C "$RDF" add -A && git -C "$RDF" commit -qm "Plan the story"
git -C "$RDF" checkout -q -b br-paused
printf 'paused\n' > "$RDF/p.txt"; git -C "$RDF" add -A; git -C "$RDF" commit -qm "All of paused"
git -C "$RDF" checkout -q main
# paused-landed: branch never created, task record says 2/2, which reads as merged

SD=$(run "$RDF" story)
sd() { printf '%s' "$SD" | jq -r --arg i "$1" '.[0].deliverables[] | select(.id == $i) | .state'; }
eq "a deferred deliverable whose work waits unmerged is deferred, not awaiting-merge" "deferred" "$(sd paused)"
eq "a deferred deliverable whose dependency is not merged is deferred, not blocked"  "deferred" "$(sd paused-later)"
eq "and it still names the dependency that is not merged" "paused" \
   "$(printf '%s' "$SD" | jq -r '.[0].deliverables[] | select(.id=="paused-later") | .blocked_by | join(",")')"
eq "a deferred deliverable whose work landed is merged"   "merged"  "$(sd paused-landed)"
eq "a deliverable that waits on a deferred one is blocked" "blocked" "$(sd after-paused)"
eq "--table shows each deferred row as deferred" "2" "$(run "$RDF" story --table | grep -cE '^  deferred ')"

R37=$(new_repo); mkdir -p "$R37/tasks/pair/one" "$R37/tasks/pair/two"
printf '{"tasks":[{"n":1,"title":"a","depends_on":[],"done":true}]}\n' > "$R37/tasks/pair/one/tasks.json"
printf '{"tasks":[{"n":1,"title":"b","depends_on":[],"done":false}]}\n' > "$R37/tasks/pair/two/tasks.json"
{ printf 'story: Pair\nstory_slug: pair\ndeliverables:\n'
  printf '  - id: both\n    branch: br-both\n    base: main\n    wave: 1\n    depends_on: []\n'
  printf '    tasks:\n      - tasks/pair/one/tasks.md\n      - tasks/pair/two/tasks.md\n'
} > "$R37/tasks/pair/plan.yaml"
eq "a deliverable with two task files counts the tasks of both" "1/2|tasks/pair/one/tasks.md" \
   "$(run "$R37" story | jq -r '.[0].deliverables[0] | "\(.done)/\(.total)|\(.tasks_file | sub(".*/tasks/pair/"; "tasks/pair/"))"')"

# --------------------------------------------------------------------------------
printf '\nstory — the fetch before it compares\n'

R39=$(new_repo); ORIGIN39=$(mktemp -d); git init -q --bare -b main "$ORIGIN39"
mkdir -p "$R39/tasks/f"; printf 'story: F\nstory_slug: f\ndeliverables: []\n' > "$R39/tasks/f/plan.yaml"
git -C "$R39" add -A && git -C "$R39" commit -qm "Plan"
git -C "$R39" remote add origin "$ORIGIN39"; git -C "$R39" push -q origin main
OTHER=$(mktemp -d); git clone -q "$ORIGIN39" "$OTHER/c"
git -C "$OTHER/c" -c user.email=o@test -c user.name=O -c commit.gpgsign=false commit -q --allow-empty -m "Pushed elsewhere"
git -C "$OTHER/c" push -q origin main
BEFORE=$(git -C "$R39" rev-parse origin/main)
run "$R39" story --no-fetch >/dev/null
eq "--no-fetch leaves origin as it was last fetched" "$BEFORE" "$(git -C "$R39" rev-parse origin/main)"
run "$R39" story >/dev/null
eq "and without it, the story fetches the default branch first" "$(git -C "$OTHER/c" rev-parse HEAD)" \
   "$(git -C "$R39" rev-parse origin/main)"
rm -rf "$ORIGIN39" "$OTHER"

# --------------------------------------------------------------------------------
printf '\nstory — the PR, the window and the handle of each deliverable\n'

STORY_STUBS=$(mktemp -d)
cat > "$STORY_STUBS/gh" <<'EOF'
#!/usr/bin/env bash
[ -z "${GH_CALLS:-}" ] || printf '%s\n' "$*" >> "$GH_CALLS"
[ -z "${GH_ERR:-}" ] || { printf '%s\n' "$GH_ERR" >&2; exit 1; }
printf '%s' "${GH_OUT:-}"
EOF
cat > "$STORY_STUBS/tmux" <<'EOF'
#!/usr/bin/env bash
printf '%b' "${PANES:-}"
EOF
chmod +x "$STORY_STUBS/gh" "$STORY_STUBS/tmux"
stubbed() { PATH="$STORY_STUBS:$PATH" run "$@"; }

R38=$(new_repo); mkdir -p "$R38/tasks/sq/one"
printf '# one\n' > "$R38/tasks/sq/one/tasks.md"
printf '{"tasks":[{"n":1,"title":"a","depends_on":[],"done":true},{"n":2,"title":"b","depends_on":[],"done":true}]}\n' \
  > "$R38/tasks/sq/one/tasks.json"
printf 'story: Squash\nstory_slug: sq-a-long-title\nticket: "AGE-9"\ndeliverables:\n  - id: one\n    branch: sq-one\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/sq/one/tasks.md\n' \
  > "$R38/tasks/sq/plan.yaml"
git -C "$R38" add -A && git -C "$R38" commit -qm "Plan"
git -C "$R38" checkout -q -b sq-one
printf 'a\n' > "$R38/a.txt"; git -C "$R38" add -A; git -C "$R38" commit -qm "A"
printf 'b\n' > "$R38/b.txt"; git -C "$R38" add -A; git -C "$R38" commit -qm "B"
git -C "$R38" checkout -q main
# What a squash merge leaves on main: both files in one commit, whose patch id matches neither.
printf 'a\n' > "$R38/a.txt"; printf 'b\n' > "$R38/b.txt"
git -C "$R38" add -A; git -C "$R38" commit -qm "Squash (#7)"
git -C "$R38" remote add origin git@github.com:example/repo.git
TIP=$(git -C "$R38" rev-parse sq-one)
pr_json() {  # state draft head review checks
  jq -cn --arg s "$1" --argjson d "$2" --arg h "$3" --arg r "$4" --arg c "$5" \
    '{data: {repository: {b0: {nodes: [{number: 7, state: $s, isDraft: $d, headRefOid: $h,
       reviewDecision: (if $r == "" then null else $r end), url: "https://github.com/example/repo/pull/7",
       commits: {nodes: [{commit: {statusCheckRollup: (if $c == "" then null else {state: $c} end)}}]}}]}}}}'
}
NO_PR='{"data":{"repository":{"b0":{"nodes":[]}}}}'
one() { printf '%s' "$1" | jq -r ".[0].deliverables[0].$2"; }

eq "fixture: git cherry cannot see a squash of two commits" "2" "$(git -C "$R38" cherry main sq-one | grep -c '^+')"
S=$(GH_OUT=$NO_PR stubbed "$R38" story --no-fetch)
eq "with no PR on GitHub, a finished branch is awaiting-merge" "awaiting-merge" "$(one "$S" state)"
eq "and has no PR" "null" "$(one "$S" pr)"
S=$(GH_OUT=$(pr_json MERGED false "$TIP" APPROVED SUCCESS) stubbed "$R38" story --no-fetch)
eq "a squash-merged PR at the tip of the branch makes it merged" "merged" "$(one "$S" state)"
eq "and says so" "PR #7 is merged on GitHub" "$(one "$S" evidence)"
S=$(GH_OUT=$(pr_json MERGED false "$(git -C "$R38" rev-parse sq-one~1)" APPROVED SUCCESS) stubbed "$R38" story --no-fetch)
eq "a merged PR behind the tip of the branch leaves the later commit unmerged" "awaiting-merge" "$(one "$S" state)"
S=$(GH_OUT=$(pr_json MERGED false 0123456789abcdef0123456789abcdef01234567 APPROVED SUCCESS) stubbed "$R38" story --no-fetch)
eq "a merged PR whose head this clone never fetched makes it merged" "merged" "$(one "$S" state)"
S=$(GH_OUT=$(pr_json OPEN true "$TIP" CHANGES_REQUESTED FAILURE) stubbed "$R38" story --no-fetch)
eq "an open PR reports its number, state, review and checks" "7 open true changes-requested fail" \
   "$(printf '%s' "$S" | jq -r '.[0].deliverables[0].pr | "\(.number) \(.state) \(.draft) \(.review) \(.checks)"')"
eq "and --table names the most pressing of them" "#7 failing" \
   "$(GH_OUT=$(pr_json OPEN true "$TIP" CHANGES_REQUESTED FAILURE) stubbed "$R38" story --no-fetch --table |
      awk '/ one$/ {print $4, $5}')"
S=$(GH_ERR="HTTP 502: Bad Gateway" stubbed "$R38" story --no-fetch)
eq "when gh cannot answer, the story says why" "HTTP 502: Bad Gateway" "$(printf '%s' "$S" | jq -r '.[0].pr_error')"
eq "and --table marks the PR as unknown, not as missing" "?" \
   "$(GH_ERR="HTTP 502: Bad Gateway" stubbed "$R38" story --no-fetch --table | awk '/ one$/ {print $4}')"
GH_CALLS="$STORY_STUBS/calls" stubbed "$R22" story >/dev/null
eq "a repo with no GitHub origin never asks gh" "no" "$([ -s "$STORY_STUBS/calls" ] && echo yes || echo no)"

eq "a deliverable with no worktree gets a handle after the ticket, not the long slug" "age-9-one" \
   "$(one "$(GH_OUT=$NO_PR stubbed "$R38" story --no-fetch)" handle)"
yq -i 'del(.ticket) | .story_id = "gh-pipeline/US-005"' "$R38/tasks/sq/plan.yaml"
eq "with no ticket, the handle takes the story ID, not the long slug" "us-005-one" \
   "$(one "$(GH_OUT=$NO_PR stubbed "$R38" story --no-fetch)" handle)"
yq -i 'del(.story_id)' "$R38/tasks/sq/plan.yaml"
eq "with no ticket and no story ID, the handle takes the story slug" "sq-a-long-title-one" \
   "$(one "$(GH_OUT=$NO_PR stubbed "$R38" story --no-fetch)" handle)"
git -C "$R38" checkout -q -- tasks/sq/plan.yaml
WT38="$R38/.worktrees/a-handle-made-elsewhere"
git -C "$R38" worktree add -q "$WT38" sq-one >/dev/null 2>&1
eq "one with a worktree keeps the name of that worktree" "a-handle-made-elsewhere" \
   "$(one "$(GH_OUT=$NO_PR stubbed "$R38" story --no-fetch)" handle)"
eq "the window is the one with a pane inside the worktree" "Work:4" \
   "$(one "$(PANES="Work:1\t$R38\nWork:4\t$WT38/lib\n" GH_OUT=$NO_PR stubbed "$R38" story --no-fetch)" window)"
eq "and a pane in the main checkout is not a pane in a worktree under it" "null" \
   "$(one "$(PANES="Work:1\t$R38\n" GH_OUT=$NO_PR stubbed "$R38" story --no-fetch)" window)"
git -C "$R38" worktree remove --force "$WT38" 2>/dev/null

rm -rf "$STORY_STUBS"

# --------------------------------------------------------------------------------
printf '\nstory --breakdowns — a breakdown that no plan holds, as a story of one deliverable\n'

# mk_breakdown <repo> <path under tasks/, without .md> <title> <total> <done>
mk_breakdown() {
  local r=$1 rel=$2 i body=
  mkdir -p "$(dirname "$r/tasks/$rel")"
  printf '# %s\n\n## Contents\n' "$3" > "$r/tasks/$rel.md"
  i=1
  while [ "$i" -le "$4" ]; do
    body="$body{\"n\":$i,\"title\":\"t$i\",\"depends_on\":[],\"done\":$([ "$i" -le "$5" ] && echo true || echo false)},"
    i=$((i + 1))
  done
  printf '{"tasks":[%s]}\n' "${body%,}" > "$r/tasks/$rel.json"
}

R44=$(new_repo)
mk_breakdown "$R44" faster-search "Search answers in a second" 3 1
eq "without --breakdowns, a repo with only a breakdown has no story" "2" \
   "$(run "$R44" story --no-fetch >/dev/null 2>&1; echo $?)"
S44=$(run "$R44" story --no-fetch --breakdowns)
eq "with it, the breakdown is a story of one deliverable, named by its file" \
   "faster-search|Search answers in a second|faster-search|1/3|in-progress" \
   "$(printf '%s' "$S44" | jq -r '.[0] | "\(.story_slug)|\(.story)|\(.deliverables[0].id)|\(.deliverables[0].done)/\(.deliverables[0].total)|\(.deliverables[0].state)"')"
eq "with no run, its branch and its handle are its slug" "faster-search|faster-search" \
   "$(printf '%s' "$S44" | jq -r '.[0].deliverables[0] | "\(.branch)|\(.handle)"')"

mk_breakdown "$R44" age-12-reply/tasks "Reply in the thread" 2 0
RUNS44="$(git -C "$R44" rev-parse --path-format=absolute --git-common-dir)/clerk/runs"
mkdir -p "$RUNS44/age-12-reply-in-thread"
printf '{"slug":"age-12-reply-in-thread","breakdown":{"tasks_file":"%s"}}\n' "$R44/tasks/age-12-reply/tasks.md" \
  > "$RUNS44/age-12-reply-in-thread/run.json"
git -C "$R44" branch age-12-reply-in-thread
S44=$(run "$R44" story --no-fetch --breakdowns)
eq "a breakdown in a folder of its own is named by the folder" "age-12-reply,faster-search" \
   "$(printf '%s' "$S44" | jq -r '[.[].story_slug] | sort | join(",")')"
eq "and its branch is the one of the run that bound it" "age-12-reply-in-thread" \
   "$(printf '%s' "$S44" | jq -r '.[] | select(.story_slug == "age-12-reply") | .deliverables[0].branch')"

printf '# A note for the next session\n' > "$R44/tasks/handoff.md"
eq "a markdown file with no task record beside it is not a breakdown" "age-12-reply,faster-search" \
   "$(run "$R44" story --no-fetch --breakdowns | jq -r '[.[].story_slug] | sort | join(",")')"
eq "naming a breakdown lists it alone" "faster-search" \
   "$(run "$R44" story tasks/faster-search.md --no-fetch | jq -r '[.[].story_slug] | join(",")')"
eq "the breakdowns of a plan stay deliverables of that plan" "story-a" \
   "$(run "$R22" story --no-fetch --breakdowns | jq -r '[.[].story_slug] | join(",")')"

# --------------------------------------------------------------------------------
printf '\nstory --archived — the plans and breakdowns under tasks/completed/, and the story_id of each\n'

R45=$(new_repo)
eq "--archived in a repo with nothing under tasks/ exits 0" "0" \
   "$(run "$R45" story --no-fetch --breakdowns --archived >/dev/null 2>&1; echo $?)"
eq "and answers an empty list" "[]" "$(run "$R45" story --no-fetch --breakdowns --archived | jq -c .)"

# record <file> <story_id> <total> <done>
record() {
  local i=1 body=
  while [ "$i" -le "$3" ]; do
    body="$body{\"n\":$i,\"title\":\"t$i\",\"depends_on\":[],\"done\":$([ "$i" -le "$4" ] && echo true || echo false)},"
    i=$((i + 1))
  done
  printf '{"story":"x","story_id":"%s","tasks":[%s]}\n' "$2" "${body%,}" > "$1"
}
mkdir -p "$R45/tasks/live/a" "$R45/tasks/completed/old/b"
printf 'story: Live\nstory_slug: live\nstory_id: stories/US-001\ndeliverables:\n  - id: a\n    branch: live-a\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/live/a/tasks.md\n' \
  > "$R45/tasks/live/plan.yaml"
printf '# a\n' > "$R45/tasks/live/a/tasks.md"; record "$R45/tasks/live/a/tasks.json" "" 1 0
printf 'story: Old\nstory_slug: old\nstory_id: stories/US-002\ndeliverables:\n  - id: b\n    branch: old-b\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/old/b/tasks.md\n' \
  > "$R45/tasks/completed/old/plan.yaml"
printf '# b\n' > "$R45/tasks/completed/old/b/tasks.md"; record "$R45/tasks/completed/old/b/tasks.json" "" 1 1
printf '# Quick fix\n' > "$R45/tasks/completed/quick-fix.md"; record "$R45/tasks/completed/quick-fix.json" stories/US-003 2 2
printf '# Faster\n' > "$R45/tasks/faster.md"
printf '{"story_id":"stories/US-004","tasks":[%s,%s]}\n' \
  '{"n":1,"title":"t1","depends_on":[],"done":true,"affected_files":["b.go","a.go"]}' \
  '{"n":2,"title":"t2","depends_on":[],"done":false,"affected_files":["a.go"]}' > "$R45/tasks/faster.json"
git -C "$R45" add -A && git -C "$R45" commit -qm "Plan and archive"

eq "a plan names the story_id of its story, and clerk story reports it" "stories/US-001" \
   "$(run "$R45" story --no-fetch | jq -r '.[0].story_id')"
eq "a breakdown that no plan holds takes the story_id from its task record" "stories/US-004" \
   "$(run "$R45" story --no-fetch --breakdowns | jq -r '.[] | select(.story_slug == "faster") | .story_id')"
eq "without --archived, nothing under tasks/completed/ is listed" "faster,live" \
   "$(run "$R45" story --no-fetch --breakdowns | jq -r '[.[].story_slug] | sort | join(",")')"
eq "--archived adds the archived plans" "live,old" \
   "$(run "$R45" story --no-fetch --archived | jq -r '[.[].story_slug] | sort | join(",")')"
A45=$(run "$R45" story --no-fetch --breakdowns --archived)
eq "and with --breakdowns, the archived breakdowns too" "faster,live,old,quick-fix" \
   "$(printf '%s' "$A45" | jq -r '[.[].story_slug] | sort | join(",")')"
eq "an archived breakdown is named by its file, and reads merged and archived" "quick-fix|stories/US-003|merged|true" \
   "$(printf '%s' "$A45" | jq -r '.[] | select(.story_slug == "quick-fix") | "\(.deliverables[0].id)|\(.story_id)|\(.deliverables[0].state)|\(.deliverables[0].archived)"')"
eq "an archived plan reads merged and archived" "stories/US-002|merged|true" \
   "$(printf '%s' "$A45" | jq -r '.[] | select(.story_slug == "old") | "\(.story_id)|\(.deliverables[0].state)|\(.deliverables[0].archived)"')"
eq "a live breakdown is not archived" "false" \
   "$(printf '%s' "$A45" | jq -r '.[] | select(.story_slug == "faster") | .deliverables[0].archived')"
eq "each deliverable names the files that its tasks change, once each" "a.go,b.go" \
   "$(printf '%s' "$A45" | jq -r '.[] | select(.story_slug == "faster") | .deliverables[0].affected_files | join(",")')"

R45L=$(new_repo)
mkdir -p "$R45L/tasks/landing/a" "$R45L/tasks/completed/landing/b"
printf 'story: Landing\nstory_slug: landing\ndeliverables:\n  - id: a\n    branch: landing-a\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/landing/a/tasks.md\n  - id: b\n    branch: landing-b\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/landing/b/tasks.md\n' \
  > "$R45L/tasks/landing/plan.yaml"
printf '# a\n' > "$R45L/tasks/landing/a/tasks.md"; record "$R45L/tasks/landing/a/tasks.json" "" 1 0
printf '# b\n' > "$R45L/tasks/completed/landing/b/tasks.md"; record "$R45L/tasks/completed/landing/b/tasks.json" "" 1 1
git -C "$R45L" add -A && git -C "$R45L" commit -qm "Plan, with one deliverable landed"
eq "the breakdown of a landed deliverable, which clerk land moves to the archive, stays a deliverable of its plan" "landing:a,b" \
   "$(run "$R45L" story --no-fetch --breakdowns --archived | jq -r '[.[] | "\(.story_slug):\([.deliverables[].id] | join(","))"] | join(" ")')"
rm -rf "$R45L"

# --------------------------------------------------------------------------------
printf '\nstory archive — the folder of a story, moved to tasks/completed/\n'

# arc_repo <tasks tracked: yes|no>: a story whose one deliverable merged and left no branch,
# and a second story beside it, so that the default plan is never the only one.
arc_repo() {
  local r
  r=$(new_repo)
  [ "$1" = yes ] || printf 'tasks/\n' >> "$r/.git/info/exclude"
  mkdir -p "$r/tasks/done-story/one" "$r/tasks/other/two"
  printf '# one\n' > "$r/tasks/done-story/one/tasks.md"
  printf '{"tasks":[{"n":1,"title":"t","depends_on":[],"done":true}]}\n' > "$r/tasks/done-story/one/tasks.json"
  printf 'story: Done\nstory_slug: done-story\ndeliverables:\n  - id: one\n    branch: done-story-one\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/done-story/one/tasks.md\n' \
    > "$r/tasks/done-story/plan.yaml"
  printf 'story: Other\nstory_slug: other\ndeliverables:\n  - id: two\n    branch: other-two\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/other/two/tasks.md\n' \
    > "$r/tasks/other/plan.yaml"
  if [ "$1" = yes ]; then git -C "$r" add tasks && git -C "$r" commit -qm "Plan two stories"; fi
  printf '%s' "$r"
}
files_in() { (cd "$1" && find . -type f | sed 's|^\./||' | sort | paste -sd'|' -); }

R40=$(arc_repo no)
eq "with two live plans and none named, it asks which" "2" "$(run "$R40" story archive --no-fetch >/dev/null 2>&1; echo $?)"
eq "a story with a deliverable not merged is refused" "2" \
   "$(run "$R40" story archive tasks/other/plan.yaml --no-fetch >/dev/null 2>&1; echo $?)"
eq "naming the deliverable and its state" "1" \
   "$(run "$R40" story archive tasks/other/plan.yaml --no-fetch 2>&1 | grep -c 'two is ready')"
J=$(run "$R40" story archive tasks/done-story/plan.yaml --no-fetch)
eq "a merged story moves to the same path under tasks/completed/" "$R40/tasks/completed/done-story" \
   "$(printf '%s' "$J" | jq -r '.archived')"
eq "with its plan, its breakdowns and their task records" "one/tasks.json|one/tasks.md|plan.yaml" \
   "$(files_in "$R40/tasks/completed/done-story")"
eq "and its folder leaves tasks/" "gone" "$([ -e "$R40/tasks/done-story" ] && echo there || echo gone)"
eq "so clerk story no longer lists it" "other" "$(run "$R40" story --no-fetch | jq -r '[.[].story_slug] | join(",")')"
J=$(run "$R40" story archive tasks/other/plan.yaml --force --no-fetch)
eq "--force archives a story with work not merged, and names that work" "two" \
   "$(printf '%s' "$J" | jq -r '.not_merged | join(",")')"

R41=$(arc_repo no)
mkdir -p "$R41/tasks/completed/done-story/one"
mv "$R41/tasks/done-story/one/tasks.md" "$R41/tasks/completed/done-story/one/tasks.md"
run "$R41" story archive tasks/done-story/plan.yaml --no-fetch >/dev/null
eq "a breakdown that clerk land archived already joins the same folder" "one/tasks.json|one/tasks.md|plan.yaml" \
   "$(files_in "$R41/tasks/completed/done-story")"

R42=$(arc_repo no)
mkdir -p "$R42/tasks/completed/done-story"
printf 'story: An older one\n' > "$R42/tasks/completed/done-story/plan.yaml"
eq "a file already in the archive stops it" "2" \
   "$(run "$R42" story archive tasks/done-story/plan.yaml --no-fetch >/dev/null 2>&1; echo $?)"
eq "and nothing moves" "one/tasks.json|one/tasks.md|plan.yaml" "$(files_in "$R42/tasks/done-story")"

R43=$(arc_repo yes)
printf 'other work\n' > "$R43/staged.txt"; git -C "$R43" add staged.txt
run "$R43" story archive tasks/done-story/plan.yaml --no-fetch >/dev/null
eq "when git tracks tasks/, the move is one commit" "Archive story: done-story" "$(git -C "$R43" log -1 --format=%s)"
eq "of the files of the story alone" \
   "R tasks/completed/done-story/one/tasks.json|R tasks/completed/done-story/one/tasks.md|R tasks/completed/done-story/plan.yaml" \
   "$(git -C "$R43" show -M --name-status --format= HEAD | awk '{print substr($1, 1, 1), $3}' | sort | paste -sd'|' -)"
eq "and other staged work stays staged" "A  staged.txt" "$(git -C "$R43" status --porcelain -- staged.txt)"

mkdir -p "$R40/tasks/completed/older"
printf 'story: Old\nstory_slug: old\ndeliverables: []\n' > "$R40/tasks/completed/older/plan.yaml"
eq "a plan in the archive is not archived again" "2" \
   "$(run "$R40" story archive tasks/completed/older/plan.yaml --no-fetch >/dev/null 2>&1; echo $?)"

R45=$(new_repo); printf 'tasks/\n' >> "$R45/.git/info/exclude"
mk_breakdown "$R45" done-search "Search" 1 1
printf 'design\n' > "$R45/tasks/done-search.design.yaml"
mk_breakdown "$R45" done-search-more "More search" 1 0
J=$(run "$R45" story archive tasks/done-search.md --no-fetch)
eq "a breakdown at the top of tasks/ moves with the files that share its name" \
   "done-search.design.yaml|done-search.json|done-search.md" "$(files_in "$R45/tasks/completed")"
eq "and says where the breakdown went" "$R45/tasks/completed/done-search.md" "$(printf '%s' "$J" | jq -r '.archived')"
eq "a breakdown whose name only starts the same stays" "done-search-more.json|done-search-more.md" \
   "$(cd "$R45/tasks" && find . -maxdepth 1 -type f | sed 's|^\./||' | sort | paste -sd'|' -)"
eq "a breakdown with work not merged is refused" "2" \
   "$(run "$R45" story archive tasks/done-search-more.md --no-fetch >/dev/null 2>&1; echo $?)"

mk_breakdown "$R45" age-7-sign-in/tasks "Sign in" 1 1
printf 'notes\n' > "$R45/tasks/age-7-sign-in/notes.md"
run "$R45" story archive tasks/age-7-sign-in/tasks.md --no-fetch >/dev/null
eq "a breakdown in a folder of its own moves with its folder" "notes.md|tasks.json|tasks.md" \
   "$(files_in "$R45/tasks/completed/age-7-sign-in")"
eq "and the folder leaves tasks/" "gone" "$([ -e "$R45/tasks/age-7-sign-in" ] && echo there || echo gone)"

mk_breakdown "$R45" pair/one "One" 1 1
mk_breakdown "$R45" pair/two "Two" 1 1
eq "a breakdown that shares its folder with another is refused" "2" \
   "$(run "$R45" story archive tasks/pair/one.md --no-fetch >/dev/null 2>&1; echo $?)"
eq "and nothing moves" "one.json|one.md|two.json|two.md" "$(files_in "$R45/tasks/pair")"

R46=$(arc_repo no)
mk_breakdown "$R46" done-story/one/tasks "one" 1 1
eq "a breakdown that a plan holds is archived with its plan, not alone" "2" \
   "$(run "$R46" story archive tasks/done-story/one/tasks.md --no-fetch >/dev/null 2>&1; echo $?)"

R47=$(new_repo)
mk_breakdown "$R47" shipped "Shipped" 1 1
git -C "$R47" add tasks && git -C "$R47" commit -qm "Decompose"
run "$R47" story archive tasks/shipped.md --no-fetch >/dev/null
eq "when git tracks tasks/, the breakdown moves in one commit" "R tasks/completed/shipped.json|R tasks/completed/shipped.md" \
   "$(git -C "$R47" show -M --name-status --format= HEAD | awk '{print substr($1, 1, 1), $3}' | sort | paste -sd'|' -)"

# --------------------------------------------------------------------------------
printf '\nstack — PR bases derived from the plan DAG\n'

# The fixture has no origin, so no `gh` call is made and every openable deliverable
# reads as "create". What is under test is the ordering and the base each PR targets,
# which is decided before any network call.
SK=$(run "$R22" story stack --json)
sk() { printf '%s' "$SK" | jq -r --arg i "$1" --arg f "$2" '.[0].deliverables[] | select(.id == $i) | .[$f]'; }

eq "a deliverable based on the default branch targets it"  "main"        "$(sk building base)"
eq "a stacked deliverable targets its prerequisite branch" "br-building" "$(sk stacked base)"
eq "a merged deliverable is skipped"                       "skip"        "$(sk rebased action)"
eq "with the reason given"                          "already merged"     "$(sk rebased skip)"
eq "a deliverable whose branch was deleted after merging is skipped too" "already merged" \
   "$(sk gone skip)"
eq "a deliverable with no branch is skipped"        "no branch yet"      "$(sk stacked skip)"
eq "a branch carrying no commits is skipped" "branch carries no commits" "$(sk unblocked skip)"
# The head is the branch on disk, not the one the plan wished for: a PR opened against
# the planned name would 404, and the work sitting on the real branch never gets reviewed.
eq "a branch that drifted from its planned name is still the PR head" "waiting-something-else" \
   "$(sk waiting branch)"
eq "a finished but unlanded deliverable is opened"         "create"      "$(sk finished action)"

eq "the stack is emitted bottom-first, so a base exists before the PR that targets it" \
   "true" "$(printf '%s' "$SK" | jq -r '[.[0].deliverables[] | .id] | index("building") < index("stacked")')"

eq "creating without an origin refuses rather than opening half a stack" "2" \
   "$(run "$R22" story stack create >/dev/null 2>&1; echo $?)"

# The retarget that makes a stack survive its own merges. Two real branches: `high` sits
# on `low`, and once `low` lands, a PR still pointing at br-low diffs against code that
# is already in main. Its own fixture because R22's deliverables are shaped for state
# derivation — the one branch stacked there is deliberately never created.
R27=$(new_repo); mkdir -p "$R27/tasks/stack-s/low" "$R27/tasks/stack-s/high"
for d in low high; do
  printf '# %s\n' "$d" > "$R27/tasks/stack-s/$d/tasks.md"
  printf '{"story":"%s","tasks":[{"n":1,"title":"t","depends_on":[],"done":true}]}\n' "$d" \
    > "$R27/tasks/stack-s/$d/tasks.json"
done
{ printf 'story: Stacked\nstory_slug: stack-s\ndeliverables:\n'
  printf '  - id: low\n    branch: br-low\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/stack-s/low/tasks.md\n'
  printf '  - id: high\n    branch: br-high\n    base: low\n    wave: 2\n    depends_on: [low]\n    tasks: tasks/stack-s/high/tasks.md\n'
} > "$R27/tasks/stack-s/plan.yaml"
git -C "$R27" add -A && git -C "$R27" commit -qm "Plan a stack"
git -C "$R27" checkout -q -b br-low
printf 'low\n' > "$R27/low.txt"; git -C "$R27" add -A; git -C "$R27" commit -qm "Low"
git -C "$R27" checkout -q -b br-high
printf 'high\n' > "$R27/high.txt"; git -C "$R27" add -A; git -C "$R27" commit -qm "High"
git -C "$R27" checkout -q main

eq "a stacked PR targets its prerequisite while that is unlanded" "br-low" \
   "$(run "$R27" story stack --json | jq -r '.[0].deliverables[] | select(.id == "high") | .base')"
eq "and is opened rather than skipped" "create" \
   "$(run "$R27" story stack --json | jq -r '.[0].deliverables[] | select(.id == "high") | .action')"

git -C "$R27" merge -q --no-ff -m "Land low" br-low
eq "once the prerequisite lands the stack retargets to the mainline" "main" \
   "$(run "$R27" story stack --json | jq -r '.[0].deliverables[] | select(.id == "high") | .base')"
eq "and says why it moved" "low has merged" \
   "$(run "$R27" story stack --json | jq -r '.[0].deliverables[] | select(.id == "high") | .base_note')"
eq "the landed prerequisite drops out of the stack" "already merged" \
   "$(run "$R27" story stack --json | jq -r '.[0].deliverables[] | select(.id == "low") | .skip')"

R26=$(new_repo); mkdir -p "$R26/tasks/one" "$R26/tasks/two"
printf 'story: One\nstory_slug: one\ndeliverables:\n  - id: a\n    branch: br-a\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/one/a.md\n' > "$R26/tasks/one/plan.yaml"
printf 'story: Two\nstory_slug: two\ndeliverables:\n  - id: b\n    branch: br-b\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/two/b.md\n' > "$R26/tasks/two/plan.yaml"
git -C "$R26" remote add origin git@github.com:example/repo.git
eq "two plans is fine to look at" "2" "$(run "$R26" story stack --json | jq 'length')"
eq "and refused for --create, which would open another story's PRs" "2" \
   "$(run "$R26" story stack create >/dev/null 2>&1; echo $?)"
eq "a plan path names the one story to stack" "1" \
   "$(run "$R26" story stack tasks/one/plan.yaml --json | jq 'length')"
R26N=$(new_repo); mkdir -p "$R26N/tasks/one"; cp "$R26/tasks/one/plan.yaml" "$R26N/tasks/one/plan.yaml"
eq "and --create asks for what the verb create asks for: here it stops at the missing origin" "1" \
   "$(run "$R26N" story stack --create 2>&1 | grep -c 'no `origin` remote')"

# --------------------------------------------------------------------------------
printf '\nguidelines — required reading, loaded not looked up\n'

# A fixture set, not the real one: these assertions are about how a file is cut up, and
# pinning them to the live guidelines would make every edit to those files a test
# failure. The headings deliberately disagree with each other across languages, which is
# what concepts exist to absorb.
GD=$(cd "$(mktemp -d)" && pwd -P)
mkdir -p "$GD/testing" "$GD/go" "$GD/javascript" "$GD/elixir" "$GD/cue"
cat > "$GD/testing/caller-patterns.md" <<'EOF'
# Caller Patterns

## How to Identify the Caller
<!-- concept: identify-caller -->
> Use when: deciding what to assert on
identify-body

## 1. UI (User -> Page)
<!-- concept: caller-ui -->
ui-body

## 5. Exported API (Other Code -> This Interface)
<!-- concept: caller-exported -->
exported-body

## Quick Reference
<!-- concept: caller-quick-reference -->
quickref-body
EOF
printf '# Comment Usage\ncomments-body\n' > "$GD/comments.md"
printf '# Naming\nwording-body\n' > "$GD/naming.md"
# Go spells three of these differently from every other language. Under the old
# name-matching that took a per-language spelling list; the marker makes it a lookup.
cat > "$GD/go/testing-patterns.md" <<'EOF'
# Go Testing

## What to Test
<!-- concept: what-to-test -->
> Use when: deciding whether something is worth testing
what-body

## What is a Unit of Behavior?
<!-- concept: unit-of-behavior -->
unit-body

## Assertion Strictness: Match to What You're Testing
<!-- concept: assertions -->
assert-body

## Independent Verification
<!-- concept: independent-verification -->
indep-body

## Unrelated Section
<!-- concept: test-helpers -->
noise-body
EOF
printf '# Go Naming\nnaming-body\n' > "$GD/go/naming-patterns.md"
printf '# Go Architecture\narch-body\n' > "$GD/go/architecture-principles.md"
printf '# Go Workflow\nworkflow-body\n' > "$GD/go/development-workflow.md"
printf '# Go Concurrency\nconcurrency-body\n' > "$GD/go/concurrency-patterns.md"
cat > "$GD/javascript/testing-patterns.md" <<'EOF'
# JS Testing

## What to Test
<!-- concept: what-to-test -->
js-what-body

## Unit of Behavior
<!-- concept: unit-of-behavior -->
js-unit-body

## Assertion Patterns
<!-- concept: assertions -->
js-assert-body
EOF
printf '# JS Naming\njs-naming-body\n' > "$GD/javascript/naming-patterns.md"
printf '# JS DOM\ndom-body\n' > "$GD/javascript/dom-patterns.md"
# Declares no `assertions` at all, and its naming guideline is missing outright.
cat > "$GD/elixir/testing-patterns.md" <<'EOF'
# Elixir Testing

## What to Test
<!-- concept: what-to-test -->
ex-what-body

## Unit of Behavior
<!-- concept: unit-of-behavior -->
ex-unit-body
EOF
printf '# CUE Testing\n\n## Critical Rule\ncue-test-body\n' > "$GD/cue/testing-patterns.md"
printf '# Shared\n\n## Coupling-Based Assertion Levels\n<!-- concept: coupling-levels -->\ncoupling-body\n\n## Other\n<!-- concept: summary -->\nother-body\n' > "$GD/testing/patterns.md"

gl() { "$CLERK" guidelines --guidelines-dir "$GD" "$@"; }

# The heading says one thing in each language; the concept says the same thing in all.
eq "one concept resolves across differing headings" "assert-body|js-assert-body" \
   "$(printf '%s|%s' "$(gl --language Go --concept assertions | grep -o 'assert-body')" \
      "$(gl --language JavaScript/TypeScript --concept assertions | grep -o 'js-assert-body')")"
eq "a heading Go qualifies at length still resolves" "1" \
   "$(gl --language Go --concept assertions | grep -c "§ Assertion Strictness: Match")"

G=$(gl --language Go --concept what-to-test --concept unit-of-behavior)
eq "only the concepts asked for are emitted" "2" \
   "$(printf '%s' "$G" | grep -cE 'what-body|unit-body')"
eq "and nothing else from the same file" "0" \
   "$(printf '%s' "$G" | grep -cE 'assert-body|indep-body|noise-body')"
eq "short files in the bundle still come whole" "3" \
   "$(printf '%s' "$G" | grep -cE 'naming-body|arch-body|workflow-body')"

# A call that names nothing gets what a run must have loaded, and the index of the rest.
B=$(gl --language Go)
eq "a bundle with no concept named emits what a run must have, and nothing else" "5|0" \
   "$(printf '%s' "$B" | grep -cE 'identify-body|quickref-body|what-body|unit-body|assert-body')|$(printf '%s' "$B" | grep -cE 'ui-body|indep-body|noise-body')"
eq "and says that the caller section comes with --caller" "1" \
   "$(printf '%s' "$B" | grep -c 'No --caller given')"
eq "a language with no guideline set still gets the caller's sections" "2|0" \
   "$(R=$(gl --language Rust); printf '%s|%s' "$(printf '%s' "$R" | grep -cE 'identify-body|quickref-body')" "$(printf '%s' "$R" | grep -c 'what-to-test')")"
eq "but does emit an index per sliced file, saying what to ask for" "2" \
   "$(printf '%s' "$B" | grep -c 'every section it has')"
eq "listing every section, including ones no role reads" "1" \
   "$(printf '%s' "$B" | grep -c '^| Unrelated Section |')"
eq "carrying each section's own Use when line" "1" \
   "$(printf '%s' "$B" | grep -c '| What to Test | deciding whether something is worth testing |')"

# The shared guideline backs up whatever a language does not carry, without shadowing
# what it does: a concept comes from the first file in the plan that declares it, and
# language bundles are planned ahead of --file extras for exactly that reason.
BK=$(gl --language Go --file testing/patterns.md --concept assertions --concept coupling-levels)
eq "a language's own treatment of a concept wins" "1" \
   "$(printf '%s' "$BK" | grep -c 'go/testing-patterns.md § Assertion Strictness')"
eq "and the shared guideline is not asked twice for it" "0" \
   "$(printf '%s' "$BK" | grep -c 'testing/patterns.md § Assertion')"
eq "while a concept the language lacks comes from the shared one" "1" \
   "$(printf '%s' "$BK" | grep -c 'testing/patterns.md § Coupling-Based')"

# Which caller a component has is a per-task judgment, so it stays a flag.
eq "--caller is sugar for the caller concept" "1|0" \
   "$(C=$(gl --language Go --caller ui); printf '%s|%s' "$(printf '%s' "$C" | grep -c 'ui-body')" \
      "$(printf '%s' "$C" | grep -c 'exported-body')")"
eq "and the concept can be named directly instead" "1" \
   "$(gl --language Go --concept caller-exported | grep -c 'exported-body')"

# A concept absent from one file but present in another is not a miss.
M=$(gl --language Go --concept assertions --concept identify-caller)
eq "a concept is taken from whichever file declares it" "2" \
   "$(printf '%s' "$M" | grep -cE 'assert-body|identify-body')"
eq "and caller-patterns is not faulted for lacking assertions" "0" \
   "$(printf '%s' "$M" | grep -c 'Not loaded')"

# A concept nothing in the plan declares is the real miss.
eq "a concept no loaded guideline declares is reported" "1" \
   "$(gl --language Elixir --concept assertions | grep -c 'assertions.*no guideline in this set declares it')"
eq "while the concepts that did resolve still arrive" "2" \
   "$(gl --language Elixir --concept what-to-test --concept unit-of-behavior | grep -cE 'ex-what-body|ex-unit-body')"
eq "a renamed concept is reported, not silently dropped" "1" \
   "$(gl --language Go --concept no-such-concept | grep -c 'no-such-concept')"
eq "a language with no guideline set says so" "1" \
   "$(gl --language Rust | grep -c 'Rust.*no guideline set')"
eq "a file the set does not have says so too" "1" \
   "$(gl --language Elixir | grep -c 'elixir/naming-patterns.md.*does not exist')"
eq "nothing missing means no such section" "0" \
   "$(printf '%s' "$G" | grep -c '## Not loaded')"

# Asking twice for one section, once by concept and once by heading, still emits it once:
# saying the same thing twice costs context and reads as two different rules.
eq "a section reached both ways is emitted once" "1" \
   "$(gl --language Go --concept assertions \
        --section "go/testing-patterns.md:Assertion Strictness" | grep -c 'assert-body')"

# --section stays as the way to reach a section that declares no concept.
eq "a --section heading that matches nothing is reported" "1" \
   "$(gl --language Go --section 'go/testing-patterns.md:Renamed Away' \
      | grep -c 'go/testing-patterns.md:Renamed Away')"
eq "--section reaches an unmarked heading" "1" \
   "$(gl --only --file cue/testing-patterns.md --section 'cue/testing-patterns.md:Critical Rule' | grep -c 'cue-test-body')"
eq "and a spec with no heading is refused" "2" \
   "$(gl --language Go --section 'go/testing-patterns.md' >/dev/null 2>&1; printf '%s' $?)"

# Files outside every bundle, and the precise mode reviewers need.
F=$(gl --language Go --file go/concurrency-patterns.md)
eq "--file adds a guideline no bundle contains" "1" "$(printf '%s' "$F" | grep -c 'concurrency-body')"
O=$(gl --only --file go/concurrency-patterns.md)
eq "--only emits what was named" "1" "$(printf '%s' "$O" | grep -c 'concurrency-body')"
eq "and nothing that was not" "0" \
   "$(printf '%s' "$O" | grep -cE 'naming-body|comments-body|identify-body')"
eq "--only with nothing named is refused" "2" "$(gl --only >/dev/null 2>&1; printf '%s' $?)"
eq "--only still honours a caller pattern" "1|0" \
   "$(C=$(gl --only --caller ui); printf '%s|%s' "$(printf '%s' "$C" | grep -c 'ui-body')" \
      "$(printf '%s' "$C" | grep -c 'comments-body')")"

# A guideline outside every bundle is cut only when something is asked of it.
eq "a file named by --file arrives whole" "1" \
   "$(gl --only --file cue/testing-patterns.md | grep -c 'cue-test-body')"
eq "and one declaring concepts is cut to what was asked" "1|0" \
   "$(P=$(gl --only --file testing/patterns.md --concept coupling-levels); \
      printf '%s|%s' "$(printf '%s' "$P" | grep -c 'coupling-body')" \
      "$(printf '%s' "$P" | grep -c 'other-body')")"

eq "the DOM guideline is opt-in" "0" "$(gl --language JavaScript/TypeScript | grep -c 'dom-body')"
eq "and arrives when asked for" "1" "$(gl --language JavaScript/TypeScript --dom | grep -c 'dom-body')"

eq "--list names the plan without emitting bodies" "whole|0" \
   "$(L=$(gl --language Go --list); printf '%s|%s' \
      "$(printf '%s' "$L" | jq -r '.files[] | select(.file == "comments.md") | .read')" \
      "$(printf '%s' "$L" | grep -c 'comments-body')")"
eq "a missing guidelines directory is refused" "2" \
   "$("$CLERK" guidelines --guidelines-dir "$GD/nope" --language Go >/dev/null 2>&1; printf '%s' $?)"

# A repo's own review rules follow the bundle, whole. The list is data in the repo, so a
# path that leaves it is reported and never read.
RP=$(new_repo)
OUTSIDE=$(cd "$(mktemp -d)" && pwd -P)
printf 'secret-body\n' > "$OUTSIDE/secret.md"
mkdir -p "$RP/tasks" "$RP/docs"
printf '# Review\nproject-rule-body\n' > "$RP/docs/review.md"
printf '{"project_guidelines": ["docs/review.md", "docs/gone.md", "../%s/secret.md"]}\n' \
  "$(basename "$OUTSIDE")" > "$RP/tasks/clerk.json"
PG=$(cd "$RP" && gl --language Go)
eq "the project's own rules follow the bundle, whole" "1|1" \
   "$(printf '%s|%s' "$(printf '%s' "$PG" | grep -c 'project-rule-body')" \
      "$(printf '%s' "$PG" | grep -c 'docs/review.md — this project')")"
eq "a listed file that the repo does not have is reported" "1" \
   "$(printf '%s' "$PG" | grep -c 'docs/gone.md.*not in the repository')"
eq "and a path outside the repo is reported and never read" "1|0" \
   "$(printf '%s|%s' "$(printf '%s' "$PG" | grep -c 'secret.md.*outside the repository')" \
      "$(printf '%s' "$PG" | grep -c 'secret-body')")"
eq "--only leaves them out" "0" \
   "$(cd "$RP" && gl --only --file go/concurrency-patterns.md | grep -c 'project-rule-body')"
eq "--list names each one with where the list came from" "tasks/clerk.json" \
   "$(cd "$RP" && gl --language Go --list | jq -r '.files[] | select(.file == "docs/review.md") | .source')"
rm -rf "$OUTSIDE"

# A `## ` inside a fenced block is example content, not a section boundary. The regex
# cannot tell, so it truncates the real section there; ast-grep parses the markdown.
GF=$(cd "$(mktemp -d)" && pwd -P)
mkdir -p "$GF/go" "$GF/testing"
{ printf '# Go Testing\n\n## What to Test\n<!-- concept: what-to-test -->\nwhat-body-before\n\n'
  printf '```\n## Fenced Not A Section\nfenced-body\n```\n\n'
  printf 'what-body-after\n\n## Unit of Behavior\n<!-- concept: unit-of-behavior -->\nunit-body\n'
} > "$GF/go/testing-patterns.md"
printf '# Comments\ncomments-body\n' > "$GF/comments.md"
printf '# Caller\n\n## How to Identify the Caller\n<!-- concept: identify-caller -->\nid\n' > "$GF/testing/caller-patterns.md"
for f in naming-patterns architecture-principles development-workflow; do
  printf '# %s\nbody\n' "$f" > "$GF/go/$f.md"
done
FENCE=$("$CLERK" guidelines --guidelines-dir "$GF" --language Go --concept what-to-test)
eq "a fenced heading does not become a section" "0" \
   "$(printf '%s' "$FENCE" | grep -c 'Fenced Not A Section -->')"
eq "and the real section is not truncated at it" "1" \
   "$(printf '%s' "$FENCE" | grep -c 'what-body-after')"
eq "the fenced example still travels inside its section" "1" \
   "$(printf '%s' "$FENCE" | grep -c 'fenced-body')"

# Without ast-grep the regex is what is left. Worse, but it must still work.
NOAG=$(PATH=/usr/bin:/bin "$(dirname "$CLERK")/clerk-guidelines" \
        --guidelines-dir "$GF" --language Go --concept what-to-test 2>&1)
eq "it falls back rather than failing when ast-grep is absent" "1" \
   "$(printf '%s' "$NOAG" | grep -c 'what-body-before')"
eq "and without it the section is cut short at the fence" "0" \
   "$(printf '%s' "$NOAG" | grep -c 'what-body-after')"

# --------------------------------------------------------------------------------
printf '\nfixup — folding a fix into the commit that caused it\n'

# Three task commits on a branch, the shape Phase 3 finds: one file per task, plus a
# catalog every task edits — the case where the newest commit is the wrong answer.
RX=$(new_repo)
git -C "$RX" checkout -q -b feature
for t in 1 2 3; do
  printf 'task %s\n' "$t" > "$RX/task$t.go"
  printf 'entry %s\n' "$t" >> "$RX/catalog.txt"
  git -C "$RX" add -A && git -C "$RX" commit -qm "Add task $t"
done
BASE=$(git -C "$RX" rev-parse main)

printf 'task 2 fixed\n' > "$RX/task2.go"
F=$(run "$RX" fixup mark --base "$BASE" --dry-run -- task2.go)
eq "one commit in range means nothing to weigh" "Add task 2" "$(printf '%s' "$F" | jq -r '.subject')"
eq "and --dry-run leaves the tree alone" "1" \
   "$(git -C "$RX" status --porcelain | grep -c 'task2.go')"

F=$(run "$RX" fixup mark --base "$BASE" -- task2.go)
eq "the fix is marked for that commit" "true" "$(printf '%s' "$F" | jq -r '.ok')"
eq "as a fixup, not a fresh commit" "1" \
   "$(git -C "$RX" log --format=%s -1 | grep -c '^fixup! Add task 2')"

# The whole reason this refuses rather than taking the newest.
printf 'entry 4\n' >> "$RX/catalog.txt"
X=$(run "$RX" fixup mark --base "$BASE" -- catalog.txt)
eq "a file several tasks touched is refused, not guessed at" "ambiguous" \
   "$(printf '%s' "$X" | jq -r '.reason')"
eq "and every candidate is named, newest first" "Add task 3|Add task 1" \
   "$(printf '%s' "$X" | jq -r '[.candidates["catalog.txt"][0].subject, .candidates["catalog.txt"][-1].subject] | join("|")')"
eq "refusing exits 3, not 0" "3" \
   "$(run "$RX" fixup mark --base "$BASE" -- catalog.txt >/dev/null 2>&1; printf '%s' $?)"
eq "nothing was staged by the refusal" "0" \
   "$(git -C "$RX" diff --cached --name-only | grep -c 'catalog.txt')"

# The judgment escape hatch: the caller read the evidence and names the commit.
T1=$(git -C "$RX" log --format=%H --grep='Add task 1' -1)
eq "--onto takes the caller's answer" "Add task 1" \
   "$(run "$RX" fixup mark --base "$BASE" --onto "$T1" -- catalog.txt | jq -r '.subject')"

# Staging is whole-file, so a fix in a file that later commits also touched carries
# whatever else is uncommitted there, and can only fold hunks whose surrounding lines
# already exist at the target. Saying so when the fixup is made costs a regrouping;
# leaving it to the rebase costs the round trip that got you there.
W=$(run "$RX" fixup mark --base "$BASE" --onto "$T1" --dry-run -- catalog.txt)
eq "a file later commits also touched is flagged" "1" \
   "$(printf '%s' "$W" | jq -r '.also_touched_later["catalog.txt"] | length >= 1' | grep -c true)"
eq "naming the commits that came after the target" "1" \
   "$(printf '%s' "$W" | jq -r '.also_touched_later["catalog.txt"] | join(" ")' | grep -c 'Add task 3')"
eq "and a file only its own commit touched is not" "null" \
   "$(run "$RX" fixup mark --base "$BASE" --dry-run -- task2.go | jq -r '.also_touched_later')"


# Replaying that one would conflict: it appends to a file every later task also appends
# to. Aborting and keeping the separate commit is the documented answer, and the branch
# has to come back untouched.
BEFORE=$(git -C "$RX" rev-parse HEAD)
eq "a conflicted replay exits 3" "3" \
   "$(run "$RX" fixup replay --base "$BASE"  >/dev/null 2>&1; printf '%s' $?)"
eq "and leaves the branch exactly as it was" "$BEFORE" "$(git -C "$RX" rev-parse HEAD)"
eq "and names where it conflicted, which is how to regroup" "conflicted|catalog.txt" \
   "$(run "$RX" fixup replay --base "$BASE"  2>/dev/null | jq -r '[.reason, (.conflicted | join(","))] | join("|")')"
C=$(run "$RX" fixup replay --base "$BASE" 2>/dev/null)
eq "and names the commit that the fold was for" "Add task 1" \
   "$(printf '%s' "$C" | jq -r '.target | sub("^[0-9a-f]+ "; "")')"
eq "and the later commits that change the conflicted file, which block the fold" "Add task 3|Add task 2" \
   "$(printf '%s' "$C" | jq -r '[.conflicts_with[] | sub("^[0-9a-f]+ "; "")] | join("|")')"
eq "with no rebase left half-done" "false" \
   "$([ -d "$RX/.git/rebase-merge" ] || [ -d "$RX/.git/rebase-apply" ] && echo true || echo false)"
git -C "$RX" reset -q --hard HEAD~1

# Files whose targets differ decompose into one fixup each, which is worth saying.
git -C "$RX" reset -q --hard HEAD
printf 'task 1 edit\n' > "$RX/task1.go"; printf 'task 3 edit\n' > "$RX/task3.go"
S=$(run "$RX" fixup mark --base "$BASE" -- task1.go task3.go)
eq "a fix spanning two task commits says so" "spans-commits" "$(printf '%s' "$S" | jq -r '.reason')"
eq "and groups the files by the commit each belongs to" "2" \
   "$(printf '%s' "$S" | jq -r '.groups | length')"

git -C "$RX" reset -q --hard HEAD
printf 'brand new\n' > "$RX/newfile.go"
eq "a file no commit in range touches is new work, not a correction" "3" \
   "$(run "$RX" fixup mark --base "$BASE" -- newfile.go >/dev/null 2>&1; printf '%s' $?)"
rm "$RX/newfile.go"

# The replay.
R=$(run "$RX" fixup replay --base "$BASE" )
eq "the marked fixup is folded" "1" "$(printf '%s' "$R" | jq -r '.folded')"
eq "leaving one commit per task" "3" \
   "$(git -C "$RX" rev-list --count "$BASE"..HEAD)"
eq "and no fixup! subject behind" "0" \
   "$(git -C "$RX" log --format=%s "$BASE"..HEAD | grep -c '^fixup!')"
eq "the fix is in the task commit it belonged to" "task 2 fixed" \
   "$(git -C "$RX" show "$(git -C "$RX" log --format=%H --grep='Add task 2' -1)":task2.go)"

eq "replaying with nothing marked is a no-op, not an error" "0" \
   "$(run "$RX" fixup replay --base "$BASE"  | jq -r '.folded')"

printf 'loose\n' > "$RX/task1.go"
eq "a dirty tree is refused before any rebase starts" "3" \
   "$(run "$RX" fixup replay --base "$BASE"  >/dev/null 2>&1; printf '%s' $?)"
eq "and the refusal names the way through" "1" \
   "$(run "$RX" fixup replay --base "$BASE"  2>&1 | grep -c -- '--autostash')"

# A repo with unrelated work always in flight would otherwise never be able to replay.
printf 'task 2 more\n' > "$RX/task2.go"
run "$RX" fixup mark --base "$BASE" -- task2.go >/dev/null
A=$(run "$RX" fixup replay --base "$BASE"  --autostash)
eq "--autostash replays around the loose work" "1|true" \
   "$(printf '%s|%s' "$(printf '%s' "$A" | jq -r '.folded')" "$(printf '%s' "$A" | jq -r '.autostashed')")"
eq "and the loose work is still there afterwards" "loose" "$(cat "$RX/task1.go")"
eq "with no fixup! left in history" "0" \
   "$(git -C "$RX" log --format=%s "$BASE"..HEAD | grep -c '^fixup!')"
git -C "$RX" checkout -q -- task1.go

# An --in-place run commits to the default branch, where there is no other branch to
# fork from. The base is then where the branch and its upstream last agreed.
RUP=$(cd "$(mktemp -d)" && pwd -P)
git init -q --bare -b main "$RUP/remote.git"
git clone -q "$RUP/remote.git" "$RUP/work" 2>/dev/null
# A clone of an empty remote names its first branch after init.defaultBranch, which is
# `master` on a machine with no global config. The push below needs `main`.
git -C "$RUP/work" symbolic-ref HEAD refs/heads/main
git -C "$RUP/work" config user.email clerk@test
git -C "$RUP/work" config user.name Clerk
git -C "$RUP/work" config commit.gpgsign false
printf 'seed\n' > "$RUP/work/R.md"
git -C "$RUP/work" add -A && git -C "$RUP/work" commit -qm Seed
git -C "$RUP/work" push -q -u origin main 2>/dev/null
printf 'one\n' > "$RUP/work/a.txt"; git -C "$RUP/work" add -A; git -C "$RUP/work" commit -qm "Work one"
printf 'two\n' > "$RUP/work/b.txt"; git -C "$RUP/work" add -A; git -C "$RUP/work" commit -qm "Work two"
printf 'one fixed\n' > "$RUP/work/a.txt"
eq "on the default branch the base comes from the upstream" "Work one" \
   "$(run "$RUP/work" fixup mark -- a.txt | jq -r '.subject')"
eq "and the replay folds against it" "1" \
   "$(run "$RUP/work" fixup replay --force | jq -r '.folded')"
eq "leaving the two commits it started with" "2" \
   "$(git -C "$RUP/work" rev-list --count origin/main..HEAD)"

# Rewriting what someone else may already have is the one case to keep separate.
RM=$(cd "$(mktemp -d)" && pwd -P)
git -C "$RM" init -q --bare
git -C "$RX" remote add origin "$RM"
git -C "$RX" push -q -u origin feature
printf 'task 3 fixed\n' > "$RX/task3.go"
run "$RX" fixup mark --base "$BASE" -- task3.go >/dev/null 2>&1
P=$(run "$RX" fixup replay --base "$BASE"  2>&1)
eq "a published range refuses the replay" "3" \
   "$(run "$RX" fixup replay --base "$BASE"  >/dev/null 2>&1; printf '%s' $?)"
eq "and says how much of it is already out there" "1" \
   "$(printf '%s' "$P" | grep -c 'already on origin/feature')"
eq "--force is the caller asserting the branch is theirs alone" "1" \
   "$(run "$RX" fixup replay --base "$BASE"  --force | jq -r '.folded')"

# A branch that tracks the default branch: the commits that land there after the branch
# point are not this branch's, so they do not make its range published.
RT=$(cd "$(mktemp -d)" && pwd -P)
git init -q --bare -b main "$RT/remote.git"
for c in work other; do
  git clone -q "$RT/remote.git" "$RT/$c" 2>/dev/null
  git -C "$RT/$c" symbolic-ref HEAD refs/heads/main
  git -C "$RT/$c" config user.email clerk@test
  git -C "$RT/$c" config user.name Clerk
  git -C "$RT/$c" config commit.gpgsign false
done
printf 'seed\n' > "$RT/work/R.md"
git -C "$RT/work" add -A && git -C "$RT/work" commit -qm Seed
git -C "$RT/work" push -q -u origin main 2>/dev/null
git -C "$RT/work" checkout -q -b feature --track origin/main
printf 'one\n' > "$RT/work/a.txt"; git -C "$RT/work" add -A; git -C "$RT/work" commit -qm "Work one"
git -C "$RT/other" pull -q origin main 2>/dev/null
printf 'theirs\n' > "$RT/other/c.txt"; git -C "$RT/other" add -A; git -C "$RT/other" commit -qm "Their work"
git -C "$RT/other" push -q origin main 2>/dev/null
git -C "$RT/work" fetch -q
printf 'one fixed\n' > "$RT/work/a.txt"
run "$RT/work" fixup mark -- a.txt >/dev/null
eq "a branch that tracks the default branch replays when the upstream holds none of its commits" "1" \
   "$(run "$RT/work" fixup replay | jq -r '.folded')"

# A repo whose commit-msg hook validates every subject rejects `fixup!` outright, which
# costs the fold entirely: the marker is the only thing --replay can find. The hook is
# not wrong about the history it guards — the fixup never joins it, because the replay
# squashes it into a message the hook already passed.
RH=$(new_repo)
git -C "$RH" checkout -q -b feature
printf 'one\n' > "$RH/a.txt"
git -C "$RH" add -A && git -C "$RH" commit -qm "Add a"
HB=$(git -C "$RH" rev-parse main)
cat > "$RH/.git/hooks/commit-msg" <<'EOF'
#!/bin/sh
head -1 "$1" | grep -q '^fixup!' && { echo "fixup! subjects are not allowed" >&2; exit 1; }
exit 0
EOF
chmod +x "$RH/.git/hooks/commit-msg"

printf 'one fixed\n' > "$RH/a.txt"
H=$(run "$RH" fixup mark --base "$HB" -- a.txt)
eq "a hook that refuses fixup! subjects does not cost the fold" "true" \
   "$(printf '%s' "$H" | jq -r '.ok')"
eq "and the caller is told which check was stepped around" "true" \
   "$(printf '%s' "$H" | jq -r '.commit_msg_hook_bypassed')"
eq "the marker is there for the replay to find" "1" \
   "$(git -C "$RH" log --format=%s -1 | grep -c '^fixup! Add a')"
eq "and it folds like any other" "1" \
   "$(run "$RH" fixup replay --base "$HB"  | jq -r '.folded')"
eq "leaving the fix in the commit it belonged to" "one fixed" \
   "$(git -C "$RH" show HEAD:a.txt)"

RUNS=$(mktemp)
cat > "$RH/.git/hooks/pre-commit" <<EOF
#!/bin/sh
echo run >> "$RUNS"
exit 0
EOF
chmod +x "$RH/.git/hooks/pre-commit"
printf 'one fixed again\n' > "$RH/a.txt"
H=$(run "$RH" fixup mark --base "$HB" -- a.txt)
eq "a later mark in that repo runs the pre-commit hook once, not twice" "1" \
   "$(wc -l < "$RUNS" | tr -d ' ')"
eq "and still steps around the commit-msg hook" "true|1" \
   "$(printf '%s' "$H" | jq -r '.commit_msg_hook_bypassed')|$(git -C "$RH" log --format=%s -1 | grep -c '^fixup! Add a')"
run "$RH" fixup replay --base "$HB" >/dev/null
rm "$RH/.git/hooks/pre-commit" "$RUNS"

# Only the message check is stepped around. A pre-commit hook objecting to the content
# is a real objection, and the fix must not go in behind it.
cat > "$RH/.git/hooks/pre-commit" <<'EOF'
#!/bin/sh
echo "content rejected" >&2
exit 1
EOF
chmod +x "$RH/.git/hooks/pre-commit"
printf 'one fixed twice\n' > "$RH/a.txt"
eq "a pre-commit hook's objection still stops the fixup" "2" \
   "$(run "$RH" fixup mark --base "$HB" -- a.txt >/dev/null 2>&1; printf '%s' $?)"
eq "and its complaint is what comes back" "1" \
   "$(run "$RH" fixup mark --base "$HB" -- a.txt 2>&1 | grep -c 'content rejected')"
eq "with no commit made" "1" "$(git -C "$RH" rev-list --count "$HB"..HEAD)"
rm "$RH/.git/hooks/pre-commit"

# --replay finds fixups by subject, so a hook that rewrites the subject leaves a fold
# that silently never happens. Undone and said out loud beats marked and inert.
cat > "$RH/.git/hooks/prepare-commit-msg" <<'EOF'
#!/bin/sh
printf 'AGE-747 %s' "$(cat "$1")" > "$1.t" && mv "$1.t" "$1"
EOF
chmod +x "$RH/.git/hooks/prepare-commit-msg"
eq "a hook that rewrites the subject is caught, not marked and left inert" "3" \
   "$(run "$RH" fixup mark --base "$HB" -- a.txt >/dev/null 2>&1; printf '%s' $?)"
eq "naming the subject that came out instead" "subject-rewritten|AGE-747 fixup! Add a" \
   "$(run "$RH" fixup mark --base "$HB" -- a.txt 2>/dev/null | jq -r '[.reason, .subject] | join("|")')"
eq "the commit it made is undone" "1" "$(git -C "$RH" rev-list --count "$HB"..HEAD)"
eq "and the fix left staged, where the caller can still commit it" "1" \
   "$(git -C "$RH" diff --cached --name-only | grep -c 'a.txt')"

# --------------------------------------------------------------------------------
printf '\nlearn — what the next run reads\n'

RL=$(new_repo)
L=$(run "$RL" learn add --type convention --title "Handlers own their decoding" \
      --learning "Every inbound handler decodes its own payload." \
      --apply-when "Adding a handler that takes a request body." --task 3 --feature "sso")
eq "written to the path clerk resolves" "$RL/tasks/learnings.md" "$(printf '%s' "$L" | jq -r '.path')"
eq "and counted" "1" "$(printf '%s' "$L" | jq -r '.entries')"
eq "outside a run that landed on the default branch, it stays uncommitted for the caller to decide" "null|?? tasks/" \
   "$(printf '%s' "$L" | jq -r '.committed')|$(git -C "$RL" status --porcelain)"
eq "the block carries every field" "4" \
   "$(grep -cE '^- (Type|Observed|Learning|Apply when):' "$RL/tasks/learnings.md")"
eq "the heading is the title" "## Handlers own their decoding" \
   "$(grep -m1 '^## ' "$RL/tasks/learnings.md")"
eq "task and feature land in one Observed line" "- Observed: task 3 — sso" \
   "$(grep -m1 '^- Observed:' "$RL/tasks/learnings.md")"
eq "a file created here gets a heading, not a bare block" "1" \
   "$(head -1 "$RL/tasks/learnings.md" | grep -c '^# ')"

run "$RL" learn add --type pattern --title "Second thing" --learning "superseded wording" --apply-when "y" >/dev/null
eq "a second entry appends rather than replacing" "2" \
   "$(grep -c '^## ' "$RL/tasks/learnings.md")"

# The path hangs off the repo root, and Phase 3 runs from a worktree that is not it.
LWT="$RL/../wt-l-$(basename "$RL")"
git -C "$RL" add -A && git -C "$RL" commit -qm "Learnings"
git -C "$RL" worktree add -q -b learner "$LWT" >/dev/null 2>&1
eq "resolved from the repo root even when called from a worktree" "$RL/tasks/learnings.md" \
   "$(run "$LWT" learn add --type constraint --title "From the worktree" --learning "x" \
        --apply-when "y" | jq -r '.path')"
eq "so the entry lands in the file the next run reads" "3" \
   "$(grep -c '^## ' "$RL/tasks/learnings.md")"

# Fanned-out runs share a git-common-dir, so each is given its own file.
eq "--path overrides for a run that was given one" "$RL/other.md" \
   "$(run "$RL" learn add --path "$RL/other.md" --type pattern --title "Elsewhere" \
        --learning "x" --apply-when "y" | jq -r '.path')"
eq "and the default file is untouched by it" "3" "$(grep -c '^## ' "$RL/tasks/learnings.md")"

# Substance is the caller's to judge; an exact title collision is not.
eq "a repeated title is refused rather than doubled" "3" \
   "$(run "$RL" learn add --type pattern --title "Second thing" --learning "z" \
        --apply-when "w" >/dev/null 2>&1; printf '%s' $?)"
eq "--list is how substance gets judged before writing" "3" \
   "$(run "$RL" learn list | jq -r '.titles | length')"
R=$(run "$RL" learn add --replace --type pattern --title "Second thing" \
      --learning "folded wording" --apply-when "y")
eq "--replace rewrites in place" "Second thing|3" \
   "$(printf '%s|%s' "$(printf '%s' "$R" | jq -r '.replaced | join(",")')" "$(grep -c '^## ' "$RL/tasks/learnings.md")")"
eq "and the new wording is what is there" "1" \
   "$(grep -c 'folded wording' "$RL/tasks/learnings.md")"
eq "with the old wording gone" "0" "$(grep -c 'superseded wording' "$RL/tasks/learnings.md")"

# A run writes all its learnings in one call, because a run that landed gets one commit for each call.
LE=$(mktemp)
cat > "$LE" <<'EOF'
[{"type": "pattern", "title": "Batch one", "learning": "x", "apply_when": "y", "task": 2},
 {"type": "constraint", "title": "Batch two", "learning": "x", "apply_when": "y"},
 {"type": "constraint", "title": "From the worktree", "learning": "batch wording", "apply_when": "y", "replace": true}]
EOF
LBR=$(run "$RL" learn add --entries "$LE" --feature sso)
eq "--entries writes each entry of the file, and replaces the one that says replace" \
   "5|Batch one,Batch two,From the worktree|From the worktree|1" \
   "$(grep -c '^## ' "$RL/tasks/learnings.md")|$(printf '%s' "$LBR" | jq -r '.written | join(",")')|$(printf '%s' "$LBR" | jq -r '.replaced | join(",")')|$(grep -c 'batch wording' "$RL/tasks/learnings.md")"
eq "each entry carries its own task, and the feature of the call" "- Observed: task 2 — sso" \
   "$(grep -A3 '^## Batch one' "$RL/tasks/learnings.md" | grep '^- Observed:')"

# One bad entry refuses the whole call before the first entry is written.
refused() { run "$RL" learn add --entries "$LE" "$@" >/dev/null 2>&1; printf '%s|%s' $? "$(cksum < "$RL/tasks/learnings.md")"; }
SUM=$(cksum < "$RL/tasks/learnings.md")
printf '[{"type": "pattern", "title": "Batch three", "learning": "x", "apply_when": "y"},
 {"type": "pattern", "title": "Batch one", "learning": "x", "apply_when": "y"}]' > "$LE"
eq "a recorded title without replace refuses the call, and nothing is written" "3|$SUM" "$(refused)"
eq "and the refusal names that title" "Batch one" \
   "$(run "$RL" learn add --entries "$LE" 2>/dev/null | jq -r '.recorded | join(",")')"
printf '[{"type": "pattern", "title": "No body", "apply_when": "y"}]' > "$LE"
eq "an entry without a field refuses the call" "2|$SUM" "$(refused)"
printf '[{"type": "invention", "title": "Odd", "learning": "x", "apply_when": "y"}]' > "$LE"
eq "and so does a type outside the four" "2|$SUM" "$(refused)"
printf '[{"type": "pattern", "title": "Twice", "learning": "x", "apply_when": "y"},
 {"type": "pattern", "title": "Twice", "learning": "z", "apply_when": "y"}]' > "$LE"
eq "and a title that the file names twice" "2|$SUM" "$(refused)"
printf '{"type": "pattern", "title": "Alone", "learning": "x", "apply_when": "y"}' > "$LE"
eq "and a file that is not a list" "2|$SUM" "$(refused)"
printf '[]' > "$LE"
eq "and a list with no entry" "2|$SUM" "$(refused)"
printf '[{"type": "pattern", "title": "Flagged", "learning": "x", "apply_when": "y"}]' > "$LE"
eq "and a field flag beside --entries, because each entry holds its own fields" "2|$SUM" "$(refused --title "Flagged")"
rm -f "$LE"

# The file is read whole by the run that plans the next story, and it only ever grew: one
# repo's had 225 entries and 40,000 words. The index is what picking needs and a third of
# the bytes; the bodies come one at a time.
IDX=$(run "$RL" learn index)
eq "--index gives every entry its picking key, and no body" "true|true|false" \
   "$(printf '%s' "$IDX" | jq -r '[(.index | length) == (.entries),
                                   (.index[0] | has("apply_when")),
                                   (.index[0] | has("learning"))] | map(tostring) | join("|")')"
eq "and it carries none of the bodies, which is where the bytes are" "0" \
   "$(printf '%s' "$IDX" | grep -c 'folded wording')"
eq "--show returns the body of the one worth reading" "true|folded wording" \
   "$(run "$RL" learn show "Second thing" | jq -r '[(.ok|tostring), (.entries["Second thing"] | test("folded wording") | tostring | sub("true";"folded wording"))] | join("|")')"
eq "a title nothing recorded is named rather than silently empty" "3" \
   "$(run "$RL" learn show "No such entry" >/dev/null 2>&1; printf '%s' $?)"

# The index still grows with the file, and a run reads it into a context every later turn
# pays for. A run picks by what its story names, so it asks for that.
run "$RL" learn add --type constraint --title "Casejira writes its links" --learning "x" \
    --apply-when "touching collect/modules/casejira or its Jira ticket links" >/dev/null
run "$RL" learn add --type pattern --title "Viewer tests pin their pool" --learning "x" \
    --apply-when "adding a test under internal/viewer" >/dev/null
eq "--match keeps the entries whose title or apply-when names a term, the most terms first" "Casejira writes its links|1|2" \
   "$(run "$RL" learn index --match "casejira, jira" | jq -r '[.index[0].title, (.matched|tostring), (.match|length|tostring)] | join("|")')"
eq "a term matches at the start of a word, not inside one" "0" \
   "$(run "$RL" learn index --match "ira" | jq -r '.matched')"
T=$(run "$RL" learn index --text --match "viewer")
eq "--text is one line per entry, then what the filter left out" "- [pattern] Viewer tests pin their pool :: adding a test under internal/viewer|true" \
   "$(printf '%s\n' "$T" | head -1)|$(printf '%s\n' "$T" | tail -1 | grep -q 'without --match' && echo true || echo false)"
run "$RL" learn drop "Casejira writes its links" >/dev/null
run "$RL" learn drop "Viewer tests pin their pool" >/dev/null

# Nothing could retire an entry, so a learning written against code since rewritten stayed
# true-sounding forever and every later run in the repo read it as fact.
BEFORE=$(grep -c '^## ' "$RL/tasks/learnings.md")
eq "--drop retires an entry" "Second thing" "$(run "$RL" learn drop "Second thing" | jq -r '.dropped')"
eq "and it is gone from the file" "true" \
   "$([ "$(grep -c '^## ' "$RL/tasks/learnings.md")" -eq "$((BEFORE - 1))" ] && echo true || echo false)"
eq "with its body gone too, not just its heading" "0" "$(grep -c 'folded wording' "$RL/tasks/learnings.md")"
eq "dropping what is not there is refused rather than reported as done" "3" \
   "$(run "$RL" learn drop "Never recorded" >/dev/null 2>&1; printf '%s' $?)"
eq "an entry records the date it was written, so age is answerable" "true" \
   "$(run "$RL" learn add --type pattern --title "Dated" --learning "x" --apply-when "y" >/dev/null; \
      run "$RL" learn index | jq -r '[.index[] | select(.title == "Dated") | .recorded != null] | first')"

eq "an entry missing a field is refused, since it is the one nobody can act on" "2" \
   "$(run "$RL" learn add --type pattern --title "Partial" --learning "x" >/dev/null 2>&1; printf '%s' $?)"
eq "and so is a type outside the four" "2" \
   "$(run "$RL" learn add --type invention --title "P" --learning "x" --apply-when "y" >/dev/null 2>&1; printf '%s' $?)"

eq "a tracked file says committing is what shares it" "true" \
   "$(run "$RL" learn add --type pattern --title "Tracked check" --learning "x" \
        --apply-when "y" | jq -r '.in_tree')"

RL2=$(new_repo)
printf 'tasks/\n' > "$RL2/.gitignore" && git -C "$RL2" add -A && git -C "$RL2" commit -qm "Ignore"
# A run that names its feature and not a task is ordinary — the learning came from the
# whole of it. The dash joins two parts, so it has to disappear when there is one.
eq "a feature without a task number carries no dangling dash" "- Observed: US-014 formatting" \
   "$(run "$RL" learn add --type constraint --title "Feature only" --learning "x" --apply-when "y" \
        --feature "US-014 formatting" >/dev/null; \
      grep -A3 '^## Feature only' "$RL/tasks/learnings.md" | grep '^- Observed:')"
eq "a task without a feature still reads as one" "- Observed: task 4" \
   "$(run "$RL" learn add --type constraint --title "Task only" --learning "x" --apply-when "y" \
        --task 4 >/dev/null; \
      grep -A3 '^## Task only' "$RL/tasks/learnings.md" | grep '^- Observed:')"
eq "and both are joined by it" "- Observed: task 5 — US-015 wiring" \
   "$(run "$RL" learn add --type constraint --title "Both" --learning "x" --apply-when "y" \
        --task 5 --feature "US-015 wiring" >/dev/null; \
      grep -A3 '^## Both' "$RL/tasks/learnings.md" | grep '^- Observed:')"

eq "a file git will not keep says nothing here dirties the tree" "false" \
   "$(run "$RL2" learn add --type pattern --title "Outside" --learning "x" \
        --apply-when "y" | jq -r '.in_tree')"

# --------------------------------------------------------------------------------
printf '\nmodels — the registry, and both trees stamped from it\n'

# A fixture registry and two trees, because the real ones change whenever an agent is
# added and these assertions are about the mechanism, not the roster.
MD=$(cd "$(mktemp -d)" && pwd -P)
mkdir -p "$MD/claude" "$MD/opencode"
cat > "$MD/registry.json" <<'REGEOF'
{
  "defaults": { "claude": "opus", "opencode": "vendor/big-model" },
  "agents": {
    "writer":  { "step": "Cycle · write it" },
    "checker": { "step": "Review · check it", "claude": "sonnet", "why": "a narrow check" }
  }
}
REGEOF
printf -- '---\nname: writer\ntools: Read\n---\n\nbody\n'  > "$MD/claude/writer.md"
printf -- '---\nname: checker\nmodel: haiku\n---\n\nbody\n' > "$MD/claude/checker.md"
printf -- '---\ndescription: w\nmode: all\n---\n\nbody\n'   > "$MD/opencode/writer.md"
printf -- '---\ndescription: c\nmode: all\n---\n\nbody\n'   > "$MD/opencode/checker.md"
M() { "$MODELS" --registry "$MD/registry.json" --claude-dir "$MD/claude" --opencode-dir "$MD/opencode" "$@"; }

eq "a tree that disagrees with the registry is stale" "1" \
   "$(M --check >/dev/null 2>&1; printf '%s' $?)"
M apply >/dev/null
eq "applying settles it" "0" "$(M --check >/dev/null 2>&1; printf '%s' $?)"

# The two harnesses spell a model differently, which is the whole reason for the registry.
eq "each tree gets its own spelling" "opus|vendor/big-model" \
   "$(printf '%s|%s' "$(grep '^model:' "$MD/claude/writer.md" | sed 's/model: //')" \
      "$(grep '^model:' "$MD/opencode/writer.md" | sed 's/model: //')")"
eq "an agent's own entry beats the default" "sonnet" \
   "$(grep '^model:' "$MD/claude/checker.md" | sed 's/model: //')"
eq "and the entry overrides what the file already said" "0" \
   "$(grep -c 'haiku' "$MD/claude/checker.md")"
eq "the rest of the frontmatter is left alone" "1|1" \
   "$(printf '%s|%s' "$(grep -c '^tools: Read' "$MD/claude/writer.md")" \
      "$(grep -c '^mode: all' "$MD/opencode/writer.md")")"

eq "listing names the step each agent serves" "1" "$(M | grep -c 'Review · check it')"
eq "and marks which model came from a default" "1" "$(M | grep -c 'opus ·')"
eq "one agent shows the reason for its tier" "1" "$(M checker | grep -c 'a narrow check')"
eq "an agent outside the registry is refused" "2" \
   "$(M nosuch >/dev/null 2>&1; printf '%s' $?)"

# `set` is the point of the command: one edit reaches the registry and both trees.
M set writer --claude haiku --why "trivial" >/dev/null
eq "set rewrites the registry" "haiku" \
   "$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['agents']['writer']['claude'])" "$MD/registry.json")"
eq "and restamps the tree in the same step" "haiku" \
   "$(grep '^model:' "$MD/claude/writer.md" | sed 's/model: //')"
eq "leaving the other tree on its own default" "vendor/big-model" \
   "$(grep '^model:' "$MD/opencode/writer.md" | sed 's/model: //')"
eq "and nothing stale afterwards" "0" "$(M --check >/dev/null 2>&1; printf '%s' $?)"

# An agent file nothing registers runs on whatever the harness defaults to, unrecorded.
printf -- '---\nname: stray\n---\nbody\n' > "$MD/claude/stray.md"
eq "an unregistered agent is reported" "1" \
   "$(M --check 2>&1 | grep -c 'stray.md (no registry entry)')"

printf '\nlint — the conventions a regex settles\n'

R28=$(new_repo)
# A comment that was already there before the rule existed. Linting whole files would
# report it forever, which is how a check gets switched off.
printf 'package p\n\n// Task 9 predates this rule\nfunc Old() {}\n' > "$R28/old.go"
git -C "$R28" add -A && git -C "$R28" commit -qm "Baseline"

cat > "$R28/new.go" <<'EOF'
package p

// Task 3 wires the reactor
func A() {}

// PR 5 wiring
func B() {}

// see APP-1234
func C() {}

// the new helper for parsing
func D() {}

// decode as UTF-8 before comparing, since the store round-trips through latin-1
func E() {}

// Reordered before the walk: a translation-nested event is written above its sibling.
func F() {}
EOF
printf 'package p\n\nvar u = "https://example.com//x"\n' > "$R28/url.go"
printf '\nfunc Touched() {}\n' >> "$R28/old.go"
git -C "$R28" add -A
L=$(run "$R28" lint --staged --rule comment-plan-position --json)
lc() { printf '%s' "$L" | jq -r --arg f "$1" '[.[] | select(.file == $f)] | length'; }
eq "a comment naming a task by number is reported"      "4" "$(lc new.go)"
eq "and says which phrase tripped it" "names a task by its number: \"Task 3\"" \
   "$(printf '%s' "$L" | jq -r '.[0].message')"
eq "a standard that looks like a ticket id is not a ticket" "0" \
   "$(printf '%s' "$L" | jq -r '[.[] | select(.message | test("UTF"))] | length')"
eq "// inside a string literal is not a comment"        "0" "$(lc url.go)"
eq "a comment written before the rule is left alone"    "0" "$(lc old.go)"
eq "findings exit non-zero so this can gate"            "1" \
   "$(run "$R28" lint --staged --rule comment-plan-position >/dev/null 2>&1; echo $?)"

R29=$(new_repo)
mkdir -p "$R29/pkg"
cat > "$R29/pkg/reactor_test.go" <<'EOF'
package pkg

func TestReactorOpensNewCase(t *testing.T) {}
func TestReactorAttachesToExistingCase(t *testing.T) {}
func TestReactorReturnsNoCase(t *testing.T) {}
EOF
# Three types, not three scenarios. The rule is one umbrella per type, so this is right.
cat > "$R29/pkg/user_test.go" <<'EOF'
package pkg

func TestUser(t *testing.T) {}
func TestUserService(t *testing.T) {}
func TestUserRepo(t *testing.T) {}
EOF
cat > "$R29/pkg/two_test.go" <<'EOF'
package pkg

func TestQueueAcceptsItem(t *testing.T) {}
func TestQueueRejectsItem(t *testing.T) {}
EOF
git -C "$R29" add -A && git -C "$R29" commit -qm "Tests"
T=$(run "$R29" lint --rule test-umbrella --json pkg/reactor_test.go pkg/user_test.go pkg/two_test.go)
eq "sibling scenario tests are reported once for the group" "1" "$(printf '%s' "$T" | jq 'length')"
eq "and it is the scenario-named file"      "pkg/reactor_test.go" "$(printf '%s' "$T" | jq -r '.[0].file')"
eq "tests named after distinct types are left alone" "0" \
   "$(printf '%s' "$T" | jq -r '[.[] | select(.file == "pkg/user_test.go")] | length')"
eq "two siblings are not yet a pattern" "0" \
   "$(printf '%s' "$T" | jq -r '[.[] | select(.file == "pkg/two_test.go")] | length')"

R30=$(new_repo)
mkdir -p "$R30/svc"
printf 'package svc\n\ntype Sender struct{}\n\nfunc (s *Sender) Send() {}\n' > "$R30/svc/sender.go"
printf 'package svc\n\nfunc (s *Sender) Retry() {}\n' > "$R30/svc/retry.go"
printf '// Code generated by mockgen. DO NOT EDIT.\n\npackage svc\n\nfunc (s *Sender) Mocked() {}\n' > "$R30/svc/mock.go"
printf '//go:build linux\n\npackage svc\n\nfunc (s *Sender) OnLinux() {}\n' > "$R30/svc/linux.go"
git -C "$R30" add -A && git -C "$R30" commit -qm "Service"
M=$(run "$R30" lint --rule type-methods-split --json svc/sender.go)
eq "a method living apart from its type is reported"  "1" "$(printf '%s' "$M" | jq 'length')"
eq "against the file holding the stray method" "svc/retry.go" "$(printf '%s' "$M" | jq -r '.[0].file')"
eq "and names where the type is declared" "true" \
   "$(printf '%s' "$M" | jq -r '.[0].message | test("declared in sender.go")')"
eq "generated code is exempt, as it cannot live in the declaring file" "0" \
   "$(printf '%s' "$M" | jq -r '[.[] | select(.file | test("mock"))] | length')"
eq "and so is a build-tagged variant" "0" \
   "$(printf '%s' "$M" | jq -r '[.[] | select(.file | test("linux"))] | length')"
eq "a package is walked once however many of its files changed" "1" \
   "$(run "$R30" lint --rule type-methods-split --json svc/sender.go svc/retry.go | jq 'length')"
eq "the same file passed twice is not reported twice" "1" \
   "$(run "$R30" lint --rule type-methods-split --json svc/sender.go ./svc/sender.go | jq 'length')"
# A package can hold a layout older than this rule. Editing something unrelated in it must
# not reprint that layout, or the check becomes noise and gets switched off.
printf 'package svc\n\nfunc Unrelated() {}\n' > "$R30/svc/other.go"
eq "a split in an untouched pair of files is left alone" "0" \
   "$(run "$R30" lint --rule type-methods-split --json svc/other.go | jq 'length')"

eq "an unknown rule is refused rather than silently skipped" "2" \
   "$(run "$R30" lint --rule nonsense >/dev/null 2>&1; echo $?)"

# --------------------------------------------------------------------------------
printf '\nlint — a plan assessment with nothing behind it\n'

# The only rule here that reads the plan rather than the diff. `certainty` decides how hard
# a run drives itself and is assessed by the party that gains from calling everything
# routine, so what makes it worth anything is that high and medium must name a precedent.
R31=$(new_repo); mkdir -p "$R31/tasks" "$R31/internal/events"
printf 'package events\n' > "$R31/internal/events/order.go"
L() { run "$R31" lint --rule certainty-unevidenced --json tasks/story.json; }

cat > "$R31/tasks/story.json" <<'EOF'
{"story":"demo","tasks":[
 {"n":1,"title":"Repeat it","certainty":"high","patterns_to_follow":["internal/events/order.go:40-70"],"depends_on":[]},
 {"n":2,"title":"Vary it","certainty":"medium","patterns_to_follow":["internal/events/order.go"],"depends_on":[]},
 {"n":3,"title":"Invent it","certainty":"low","patterns_to_follow":[],"depends_on":[]}]}
EOF
eq "a named precedent that resolves passes" "0" "$(L | jq 'length')"

cat > "$R31/tasks/story.json" <<'EOF'
{"story":"demo","tasks":[
 {"n":1,"title":"Claim it","certainty":"high","patterns_to_follow":[],"depends_on":[]},
 {"n":2,"title":"Claim it too","certainty":"medium","depends_on":[]},
 {"n":3,"title":"Decide it","certainty":"low","patterns_to_follow":[],"depends_on":[]}]}
EOF
eq "high and medium with no precedent are both reported" "1,2" \
   "$(L | jq -r '[.[] | .message | capture("task (?<n>[0-9]+)").n] | join(",")')"
eq "and low with none is left alone, which is what low means" "0" \
   "$(L | jq '[.[] | select(.message | contains("task 3"))] | length')"
eq "a missing field is not a failed assessment" "0" \
   "$(printf '{"tasks":[{"n":1,"title":"Legacy","depends_on":[]}]}\n' > "$R31/tasks/story.json"; L | jq 'length')"

# The failure the rule exists for. Producing *a* string is free; producing one naming a
# file that is really there is not, and an invented precedent is how high spreads.
cat > "$R31/tasks/story.json" <<'EOF'
{"story":"demo","tasks":[
 {"n":1,"title":"Cite a ghost","certainty":"high","patterns_to_follow":["internal/events/nope.go:10-20"],"depends_on":[]}]}
EOF
eq "a precedent citing a file that is not there is reported" "1" "$(L | jq 'length')"
eq "and the message names the path, not the line range" "true" \
   "$(L | jq -r '.[0].message | contains("internal/events/nope.go does not exist")')"

# A task may legitimately follow a pattern an earlier task in the same breakdown creates,
# which cannot exist on disk when the plan is written.
cat > "$R31/tasks/story.json" <<'EOF'
{"story":"demo","tasks":[
 {"n":1,"title":"Establish it","certainty":"low","patterns_to_follow":[],"depends_on":[]},
 {"n":2,"title":"Follow it","certainty":"high","patterns_to_follow":["task:1"],"depends_on":[1]},
 {"n":3,"title":"Follow a ghost","certainty":"high","patterns_to_follow":["task:9"],"depends_on":[]}]}
EOF
eq "a forward reference to a sibling task is allowed" "0" \
   "$(L | jq '[.[] | select(.message | contains("task 2"))] | length')"
eq "but not to a task the breakdown does not have" "1" \
   "$(L | jq '[.[] | select(.message | contains("task 3"))] | length')"

# The rule is keyed on shape, not on living under tasks/: a repo may keep breakdowns
# elsewhere, and a check that silently passes on a path it did not recognise is worse
# than one that is off.
printf '{"name":"x","version":"1.0.0"}\n' > "$R31/package.json"
eq "a json file that is not a task record is passed over" "0" \
   "$(run "$R31" lint --rule certainty-unevidenced --json package.json | jq 'length')"
eq "and so is one that is not json at all" "0" \
   "$(run "$R31" lint --rule certainty-unevidenced --json internal/events/order.go | jq 'length')"

# deliver-story hands runs an absolute path into the main checkout, because a worktree does
# not contain a gitignored tasks/ tree. Stripping leading characters rather than a prefix
# turned that into a relative path matching nothing — a rule reporting clean on a file it
# never opened, which is the one failure a linter must not have.
cat > "$R31/tasks/story.json" <<'EOF'
{"story":"demo","tasks":[
 {"n":1,"title":"Claim it","certainty":"high","patterns_to_follow":[],"depends_on":[]}]}
EOF
eq "an absolute path is linted, not silently skipped" "1" \
   "$(run "$R31" lint --rule certainty-unevidenced --json "$R31/tasks/story.json" | jq 'length')"
eq "and so is one written ./relative" "1" \
   "$(run "$R31" lint --rule certainty-unevidenced --json ./tasks/story.json | jq 'length')"

# --------------------------------------------------------------------------------
printf '\nfinish — the staged set is linted before the task is marked done\n'

R32=$(new_repo)
seed_breakdown "$R32" story false false
git -C "$R32" add -A && git -C "$R32" commit -qm "Breakdown"
printf 'package p\n\n// see APP-1234\nfunc A() {}\n' > "$R32/a.go"
F=$(run "$R32" finish 1 -- a.go); FRC=$?
eq "a finding refuses the finish with exit 1" "1" "$FRC"
eq "and reports it as a lint finding on the task" "1|false|1" \
   "$(printf '%s' "$F" | jq -r '[(.task|tostring), (.done|tostring), (.lint_findings|length|tostring)] | join("|")')"
eq "the task is not marked done" "false" "$(jq -r '.tasks[0].done' "$R32/tasks/story.json")"
eq "the paths stay staged for the fix" "a.go" "$(git -C "$R32" diff --cached --name-only)"
printf 'package p\n\nfunc A() {}\n' > "$R32/a.go"
F=$(run "$R32" finish 1 -- a.go)
eq "fixed, the same finish marks it done and says the lint was clean" "true|clean" \
   "$(printf '%s' "$F" | jq -r '[(.done|tostring), .lint] | join("|")')"
eq "and the task record agrees" "true" "$(jq -r '.tasks[0].done' "$R32/tasks/story.json")"

# One task in flight: a finish whose commit never happened leaves its paths staged, and
# the next finish must not sweep them into its own commit.
printf 'package p\n\nfunc B() {}\n' > "$R32/b.go"
G=$(run "$R32" finish 2 -- b.go); GRC=$?
eq "finishing another task while the last one's files are still staged is refused" "3" "$GRC"
eq "and it names the task that holds them" "another-task-still-staged|true" \
   "$(printf '%s' "$G" | jq -r '[.reason, (.detail | contains("a.go (task 1)") | tostring)] | join("|")')"
eq "task 2 is not marked done" "false" "$(jq -r '.tasks[1].done' "$R32/tasks/story.json")"
git -C "$R32" commit -qm "Task 1"
eq "committed, the next task finishes" "true" "$(run "$R32" finish 2 -- b.go | jq -r '.done')"

# --------------------------------------------------------------------------------
printf '\nverify — the checks that cannot see far enough say so\n'

# Two tasks working the same file in turn is the breakdown doing its job, and counting
# every commit that touches a shared file called that a split: one measured run warned
# on four of five tasks, every one of them incremental work on one file. Only a file the
# task alone touched can answer the question.
R34=$(new_repo)
mkdir -p "$R34/tasks"
printf -- '### Task 1: One\n### Task 2: Two\n' > "$R34/tasks/story.md"
printf '{"tasks":[{"n":1,"title":"One","depends_on":[],"done":false},{"n":2,"title":"Two","depends_on":[],"done":false}]}\n' > "$R34/tasks/story.json"
git -C "$R34" add -A && git -C "$R34" commit -qm "Plan"
git -C "$R34" switch -qc story
printf 'package a\n\nfunc One() {}\n' > "$R34/shared.go"
printf 'package a\n\nfunc helperOne() {}\n' > "$R34/only1.go"
run "$R34" finish 1 --tasks-file tasks/story.md -- shared.go only1.go >/dev/null 2>&1
git -C "$R34" add -A && git -C "$R34" commit -qm "Task 1"
printf 'package a\n\nfunc One() {}\nfunc Two() { One() }\n' > "$R34/shared.go"
printf 'package a\n\nfunc helperTwo() {}\n' > "$R34/only2.go"
run "$R34" finish 2 --tasks-file tasks/story.md -- shared.go only2.go >/dev/null 2>&1
git -C "$R34" add -A && git -C "$R34" commit -qm "Task 2"

eq "a file two tasks both recorded is not a split boundary" "0" \
   "$(run "$R34" verify --tasks-file tasks/story.md | jq -r '[.findings[] | select(.check=="scattered-task")] | length')"

# A task whose every file is shared cannot be judged at all, and saying so is the point:
# silence there reads exactly like a task that stayed inside one commit.
R35=$(new_repo)
mkdir -p "$R35/tasks"
printf -- '### Task 1: One\n### Task 2: Two\n' > "$R35/tasks/story.md"
printf '{"tasks":[{"n":1,"title":"One","depends_on":[],"done":false},{"n":2,"title":"Two","depends_on":[],"done":false}]}\n' > "$R35/tasks/story.json"
git -C "$R35" add -A && git -C "$R35" commit -qm "Plan"
git -C "$R35" switch -qc story
printf 'package a\n\nfunc One() {}\n' > "$R35/shared.go"
run "$R35" finish 1 --tasks-file tasks/story.md -- shared.go >/dev/null 2>&1
git -C "$R35" add -A && git -C "$R35" commit -qm "Task 1"
printf 'package a\n\nfunc One() {}\nfunc Two() { One() }\n' > "$R35/shared.go"
run "$R35" finish 2 --tasks-file tasks/story.md -- shared.go >/dev/null 2>&1
git -C "$R35" add -A && git -C "$R35" commit -qm "Task 2"
eq "a task with no file of its own is reported as unjudgeable, not as clean" "2" \
   "$(run "$R35" verify --tasks-file tasks/story.md | jq -r '[.not_checked[] | select(test("scattered-task — every file task"))] | length')"

# `clerk receipt` refuses to record one without its output, so a tail-less receipt can now
# only arrive from an older clerk or a hand-written file — written directly here, because
# the branch still has to hold. The check could not run, and the fix is the flag. Nothing
# there for a reader to judge, so it must not hold the verify-run row.
R36C=$(new_repo)
git -C "$R36C" switch -qc feature
printf 'package p\n' > "$R36C/a.go"
git -C "$R36C" add -A && git -C "$R36C" commit -qm "One commit"
receipt_ok "$R36C" "go test ./..." >/dev/null
python3 - "$R36C" <<'EOF'
import json, pathlib, subprocess, sys
d = pathlib.Path(sys.argv[1], ".git", "clerk", "receipt.json")
r = json.loads(d.read_text())
r["output_tail"] = ""          # the shape an older clerk left behind
d.write_text(json.dumps(r) + "\n")
EOF
H=$(run "$R36C" verify)
eq "a receipt with no output tail is a hint, not residue" "1|0" \
   "$(printf '%s' "$H" | jq -r '[([.hints[]? | select(test("no output tail"))] | length), ([.not_checked[]? | select(test("no output tail"))] | length)] | map(tostring) | join("|")')"

# --------------------------------------------------------------------------------
printf '\nbreakdown resolution from the ledger\n'

# A repo that keeps several stories under tasks/ makes every command given no
# --tasks-file ambiguous. Measured over ten runs, a third of `clerk verify` calls
# arrived without it and silently skipped scattered-task — the one check verify alone
# can do. The ledger has known which breakdown the run is building since `--done decompose`.
R33=$(new_repo)
mkdir -p "$R33/tasks"
for s in alpha beta; do
  printf -- '### Task 1: Only task\n' > "$R33/tasks/$s.md"
  printf '{"tasks":[{"n":1,"title":"Only task","depends_on":[],"done":false}]}\n' > "$R33/tasks/$s.json"
done
git -C "$R33" add -A && git -C "$R33" commit -qm "Plan two stories"
git -C "$R33" switch -qc alpha

run "$R33" status >/dev/null 2>&1; RC=$?
eq "several breakdowns and no ledger: status still cannot resolve one" "2" "$RC"
eq "and verify hints at the breakdown it could not identify" "1" \
   "$(run "$R33" verify | jq -r '[.hints[]? | select(test("no single breakdown"))] | length')"
eq "which is a missing flag, not judgment, so it never reaches the judgment" "0" \
   "$(run "$R33" verify | jq -r '[.not_checked[]? | select(test("no single breakdown"))] | length')"

R33RUNS="$(git -C "$R33" rev-parse --path-format=absolute --git-common-dir)/clerk/runs/alpha"
R33META='{"slug":"alpha","request":"x","started_at":"2026-01-01T00:00:00Z","finished":false}'
mkdir -p "$R33RUNS"
printf '%s\n' "$R33META" | jq --arg t "$R33/tasks/alpha.md" --arg s "$R33/tasks/alpha.json" \
   '.breakdown = {tasks_file: $t, task_record: $s}' > "$R33RUNS/run.json"

eq "with the run's ledger, the bound breakdown resolves it" "alpha.md" \
   "$(run "$R33" status | jq -r '.tasks_file | split("/") | last')"
eq "and verify runs scattered-task instead of hinting" "0" \
   "$(run "$R33" verify | jq -r '[.hints[]? | select(test("no single breakdown"))] | length')"
eq "an explicit --tasks-file still outranks the ledger" "beta.md" \
   "$(run "$R33" status --tasks-file tasks/beta.md | jq -r '.tasks_file | split("/") | last')"

printf '%s\n' "$R33META" | jq --arg t "$R33/tasks/alpha.md" --arg s "$R33/tasks/alpha.json" \
   '.breakdown = {tasks_file: $t, task_record: $s}' > "$R33RUNS/run.json"

# An archived run's bound path no longer exists, so the ledger must not answer with it
# and shadow the completed/ lookup its caller does.
mkdir -p "$R33/tasks/completed" && git -C "$R33" mv tasks/alpha.md tasks/completed/alpha.md
git -C "$R33" mv tasks/alpha.json tasks/completed/alpha.json
git -C "$R33" commit -qm "Archive alpha"
eq "an archived breakdown falls through rather than resolving to a path that is gone" "beta.md" \
   "$(run "$R33" status | jq -r '.tasks_file | split("/") | last')"

# --------------------------------------------------------------------------------
printf '\nland — each deliverable of a story keeps its own archive\n'

# Every deliverable's breakdown is tasks/<story>/<deliverable>/tasks.md. Archived by the file
# name alone, the second to land overwrote the first, and the story lost the progress and
# the Story Reference of both.
RD=$(new_repo)
printf 'tasks/\n' >> "$RD/.git/info/exclude"
mkdir -p "$RD/tasks/pair"
{ printf 'story: Pair\nstory_slug: pair\ndeliverables:\n'
  for d in alpha beta; do
    printf '  - id: %s\n    branch: %s\n    base: main\n    wave: 1\n    depends_on: []\n    tasks: tasks/pair/%s/tasks.md\n    status: pending\n' "$d" "$d" "$d"
  done
} > "$RD/tasks/pair/plan.yaml"
for d in alpha beta; do
  mkdir -p "$RD/tasks/pair/$d"
  printf '# %s\n\n## Story Reference\n\nThe %s part.\n\n## Tasks\n\n### Task 1: One\n- [x] a\n' "$d" "$d" > "$RD/tasks/pair/$d/tasks.md"
  printf '{"story":"%s","tasks":[{"n":1,"title":"One","depends_on":[],"done":true}]}\n' "$d" > "$RD/tasks/pair/$d/tasks.json"
done
eq "before the land, the story reads no deliverable as archived" "false,false" \
   "$(run "$RD" story tasks/pair/plan.yaml | jq -r '[.[0].deliverables[].archived | tostring] | join(",")')"
for d in alpha beta; do
  git -C "$RD" checkout -q -b "$d" main
  printf '%s\n' "$d" > "$RD/$d.txt"; git -C "$RD" add "$d.txt"; git -C "$RD" commit -qm "$d"
  receipt_ok "$RD" >/dev/null
  run "$RD" land --audit-accepted --no-integrate --tasks-file "tasks/pair/$d/tasks.md" >/dev/null
done
eq "two deliverables of one story land side by side, each with its own task record" "# alpha|# beta|alpha|beta" \
   "$(head -1 "$RD/tasks/completed/pair/alpha/tasks.md")|$(head -1 "$RD/tasks/completed/pair/beta/tasks.md")|$(jq -r .story "$RD/tasks/completed/pair/alpha/tasks.json")|$(jq -r .story "$RD/tasks/completed/pair/beta/tasks.json")"
eq "and the story still reads the progress of each from its archive" "awaiting-merge:1/1,awaiting-merge:1/1" \
   "$(run "$RD" story tasks/pair/plan.yaml | jq -r '[.[0].deliverables[] | "\(.state):\(.done)/\(.total)"] | join(",")')"
eq "and reads each as archived" "true,true" \
   "$(run "$RD" story tasks/pair/plan.yaml | jq -r '[.[0].deliverables[].archived | tostring] | join(",")')"
eq "and the pull request text of each from its own breakdown" "The alpha part." \
   "$(cd "$(dirname "$CLERK")/../lib" && python3 -c 'import sys; from clerk.procedures import stack; print(stack.pr_body(sys.argv[1]))' "$RD/tasks/pair/alpha/tasks.md" | tail -1)"
rm -rf "$RD"

# --------------------------------------------------------------------------------
printf '\nmutants — the changed lines that no test catches\n'

# A stub stands in for `mutants`. Files beside it give what it prints for `run --help`, the
# report it writes, its stdout, its stderr and its exit code, and it keeps the arguments it
# was given.
MS=$(cd "$(mktemp -d)" && pwd -P)
cat > "$MS/mutants" <<'EOF'
#!/usr/bin/env bash
dir=$(dirname "$0")
if [ "$1" = run ] && [ "$2" = --help ]; then cat "$dir/help"; exit 0; fi
if [ "$1" = rerun ] && [ "$2" = --help ]; then cat "$dir/rerun-help" 2>/dev/null; exit 0; fi
printf '%s\n' "$@" > "$dir/argv"
printf 'GOFLAGS=%s DYNAMO_URL=%s\n' "${GOFLAGS-}" "${DYNAMO_URL-}" > "$dir/env"
out=""; prev=""
for a in "$@"; do [ "$prev" = --json ] && out=$a; prev=$a; done
[ -n "$out" ] && [ -f "$dir/report" ] && cp "$dir/report" "$out"
[ -f "$dir/stdout" ] && cat "$dir/stdout"
[ -f "$dir/stderr" ] && cat "$dir/stderr" >&2
exit "$(cat "$dir/exit")"
EOF
chmod +x "$MS/mutants"
printf '  --caller-gaps\n  --proposals string\n  --proposals-anywhere\n' > "$MS/help"
cat > "$MS/survivors.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:F:BRANCH_IF#1","file":"a.go","line":3,"status":"LIVED","operator":"BRANCH_IF","original":"{ return 1 }","replacement":"{}"},
 {"id":"a.go:F:RETURN_EMPTY#1","file":"a.go","line":4,"status":"KILLED","operator":"RETURN_EMPTY","original":"1","replacement":"0","detail":"--- FAIL: TestF (0.00s)","testFile":"a_test.go","internalTest":true},
 {"id":"cmd/x/main.go:main:STATEMENT_REMOVE#1","file":"cmd/x/main.go","line":5,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"run()","replacement":"","detail":"package cmd/x has no test files"},
 {"id":"cmd/x/main.go:main:STATEMENT_REMOVE#2","file":"cmd/x/main.go","line":6,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"stop()","replacement":"","detail":"package cmd/x has no test files"},
 {"id":"svc/a.py:f:STATEMENT_REMOVE#1","file":"svc/a.py","line":2,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"run()","replacement":"","detail":"the Python project in svc has no tests"},
 {"id":"svc/a.py:f:STATEMENT_REMOVE#2","file":"svc/a.py","line":3,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"stop()","replacement":"","detail":"the Python project in svc has no tests"},
 {"id":"a.go:F:STATEMENT_REMOVE#1","file":"a.go","line":8,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"log()","replacement":""},
 {"id":"a.go:F:ERROR_REMOVE#1","file":"a.go","line":4,"status":"NOT COVERED","operator":"ERROR_REMOVE","original":"err","replacement":"nil","inside":"a.go:F:BRANCH_IF#1"},
 {"id":"a.go:F:PROPOSED#123456","file":"a.go","line":7,"status":"KILLED","operator":"PROPOSED","original":"x","replacement":"y","bug":"a bug","refs":["f1","f2"]}],
 "callerGaps":[{"file":"lib/l.go","function":"L","lines":[10,11],"callers":["app"]}],
 "proposals":{"accepted":2,"rejected":[{"file":"a.go","old":"q","new":"r","bug":"b","ref":"f3","reason":"old not found"}]}}
EOF
printf '{"base":"abc","mutants":[],"callerGaps":[]}\n' > "$MS/empty.json"
cat > "$MS/kills.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:F:EXPRESSION_REMOVE#1","file":"a.go","line":4,"status":"KILLED","operator":"EXPRESSION_REMOVE","original":"a && b","replacement":"true && b"},
 {"id":"a.go:F:CONDITIONALS_NEGATION#1","file":"a.go","line":4,"status":"KILLED","operator":"CONDITIONALS_NEGATION","original":"a == b","replacement":"a != b"},
 {"id":"a.go:F:EXPRESSION_REMOVE#2","file":"a.go","line":4,"status":"KILLED","operator":"EXPRESSION_REMOVE","original":"a && b","replacement":"a && true"},
 {"id":"a.go:F:BRANCH_IF#1","file":"a.go","line":3,"status":"KILLED","operator":"BRANCH_IF","original":"{ f() }","replacement":"{}"}],
 "callerGaps":[]}
EOF
stub() {  # <exit code> [report file] [stderr text] [stdout text]
  printf '%s' "$1" > "$MS/exit"
  rm -f "$MS/report" "$MS/stdout" "$MS/stderr" "$MS/argv"
  [ -n "${2:-}" ] && cp "$2" "$MS/report"
  [ -n "${3:-}" ] && printf '%s\n' "$3" > "$MS/stderr"
  [ -n "${4:-}" ] && printf '%s\n' "$4" > "$MS/stdout"
  return 0
}
RM=$(new_repo)
printf 'package a\n' > "$RM/a.go"
mut() { (cd "$RM" && CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants "$@"); }
mutrc() { mut "$@" >/dev/null 2>&1; printf '%s' $?; }
argv_has() { grep -qxF -- "$1" "$MS/argv" && echo true || echo false; }

NI=$(cd "$RM" && CLERK_MUTANTS_BIN="$MS/none" "$CLERK" mutants --json)
eq "with no mutants to run, it exits 2 and says how to install it" "false|true" \
   "$(printf '%s' "$NI" | jq -r '[(.ran|tostring), (.reason|contains("mise install")|tostring)] | join("|")')"
eq "and the exit is 2" "2" "$(cd "$RM" && CLERK_MUTANTS_BIN="$MS/none" "$CLERK" mutants >/dev/null 2>&1; printf '%s' $?)"
printf '  --caller-gaps\n  --proposals string\n' > "$MS/help"
eq "a mutants without a flag clerk passes is refused, and the flag is named" "2|true" \
   "$(stub 0 "$MS/empty.json"; printf '%s|' "$(mutrc)"; mut --json | jq -r '.reason | contains("--proposals-anywhere") | tostring')"
printf '  --caller-gaps\n  --proposals string\n  --proposals-anywhere\n' > "$MS/help"

stub 10 "$MS/survivors.json"
J=$(mut --json)
eq "survivors exit 10" "10" "$(stub 10 "$MS/survivors.json"; mutrc)"
eq "only the rows no test caught are kept, with the operator as their type" "2|BRANCH_IF|LIVED|NOT COVERED" \
   "$(printf '%s' "$J" | jq -r '[(.mutants|length|tostring), .mutants[0].type, .mutants[0].status, .mutants[1].status] | join("|")')"
eq "a mutant that no test runs inside another row is counted on that row, not shown as its own" "1|null" \
   "$(printf '%s' "$J" | jq -r '[(.mutants[0].uncovered_inside|tostring), (.mutants[1].uncovered_inside|tostring)] | join("|")')"
eq "the mutants that no test runs for one reason are one row, in Go and in Python" "package cmd/x has no test files=2,the Python project in svc has no tests=2" \
   "$(printf '%s' "$J" | jq -r '.no_tests | map("\(.detail)=\(.mutants)") | join(",")')"
eq "caller gaps keep their lines and callers" "lib/l.go|10,11|app" \
   "$(printf '%s' "$J" | jq -r '.caller_gaps[0] | [.file, (.lines|map(tostring)|join(",")), .callers[0]] | join("|")')"
eq "each ref gets the verdict of its mutant, and a rejected proposal says so" "KILLED|KILLED|REJECTED|old not found" \
   "$(printf '%s' "$J" | jq -r '[.by_ref.f1.status, .by_ref.f2.status, .by_ref.f3.status, .by_ref.f3.detail] | join("|")')"
eq "a rejected proposal is a row whose key is its bug, and each proposal that ran is named by its bug" "b|a.go|old not found|a bug" \
   "$(printf '%s' "$J" | jq -r '[.rejected[0].key, .rejected[0].file, .rejected[0].reason, (.proposed|join(","))] | join("|")')"
eq "each killed mutant is kept with the test that killed it and whether that test is internal, a proposed one too" \
   "a.go:4 RETURN_EMPTY=--- FAIL: TestF (0.00s) a_test.go true,a.go:7 PROPOSED= null false" \
   "$(printf '%s' "$J" | jq -r '.kills | map("\(.file):\(.line) \(.type)=\(.test) \(.test_file) \(.internal_test)") | join(",")')"
OUT=$(stub 10 "$MS/survivors.json" "" "$(printf 'LIVED:\n  a.go:3 BRANCH_IF\nmutants: 9, killed: 2, lived: 1 (base abc)')"; mut 2>/dev/null)
eq "echoed, the lines where a test killed a mutant come before the counts, which stay last" \
   "LIVED:|  a.go:3 BRANCH_IF|KILLED:|  a.go:4 RETURN_EMPTY|  a.go:7 PROPOSED|mutants: 9, killed: 2, lived: 1 (base abc)" \
   "$(printf '%s\n' "$OUT" | paste -sd'|' -)"
OUT=$(stub 0 "$MS/kills.json" "" "mutants: 4, killed: 4 (base abc)"; mut 2>/dev/null)
eq "each line is listed once, by line, with the operators that a test caught in the order mutants gave them" \
   "KILLED:|  a.go:3 BRANCH_IF|  a.go:4 EXPRESSION_REMOVE (2), CONDITIONALS_NEGATION|mutants: 4, killed: 4 (base abc)" \
   "$(printf '%s\n' "$OUT" | paste -sd'|' -)"

stub 0 "$MS/empty.json"; mut >/dev/null 2>&1
eq "the open task by default: the work tree against HEAD, with caller gaps and a limit, and the workers of the mutants settings" "true|true|true|false" \
   "$(printf '%s|%s|%s|%s' "$(argv_has HEAD)" "$(argv_has --caller-gaps)" "$(argv_has 600s)" "$(argv_has --workers)")"
eq "nothing to report exits 0" "0" "$(stub 0 "$MS/empty.json"; mutrc)"
stub 0 "$MS/empty.json"; printf '{}\n' > "$RM/p.jsonl"
mut --base main --operators none --proposals p.jsonl --proposals-anywhere >/dev/null 2>&1
eq "a base, the operators and the proposals pass through, the file as an absolute path" "true|true|true|true" \
   "$(printf '%s|%s|%s|%s' "$(argv_has main)" "$(argv_has --operators=none)" "$(argv_has "$RM/p.jsonl")" "$(argv_has --proposals-anywhere)")"
eq "--proposals-anywhere alone is a usage error" "2" "$(stub 0; mutrc --proposals-anywhere)"

RV=$(new_repo)
printf 'package a\n' > "$RV/a.go"
mkdir -p "$RV/tasks"
mutv() { (cd "$RV" && env -u GOFLAGS -u DYNAMO_URL CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants "$@"); }
printf '{"mutants_env": {"GOFLAGS": "-tags=integration"}}\n' > "$RV/tasks/clerk.json"
eq "the tests that mutants runs get the variables of mutants_env in tasks/clerk.json" \
   "GOFLAGS=-tags=integration DYNAMO_URL=" "$(stub 0 "$MS/empty.json"; mutv >/dev/null 2>&1; cat "$MS/env")"
printf 'mutants_env={"GOFLAGS": "-tags=local", "DYNAMO_URL": "http://localhost:8001"}\n' > "$RV/tasks/.environment"
eq "tasks/clerk.json wins a variable that tasks/.environment also sets, and tasks/.environment gives the others" \
   "GOFLAGS=-tags=integration DYNAMO_URL=http://localhost:8001" "$(stub 0 "$MS/empty.json"; mutv >/dev/null 2>&1; cat "$MS/env")"
eq "a variable that the caller sets wins over both files" \
   "GOFLAGS=-tags=mine DYNAMO_URL=http://localhost:8001" \
   "$(stub 0 "$MS/empty.json"; (cd "$RV" && env -u DYNAMO_URL GOFLAGS=-tags=mine CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants >/dev/null 2>&1); cat "$MS/env")"
eq "a rerun of one mutant gets the same variables" \
   "GOFLAGS=-tags=integration DYNAMO_URL=http://localhost:8001" "$(stub 10; mutv --id a.go:F:BRANCH_IF#1 >/dev/null 2>&1; cat "$MS/env")"
eq "prepare reports the variables that mutants runs with" '{"DYNAMO_URL":"http://localhost:8001","GOFLAGS":"-tags=integration"}' \
   "$(run "$RV" prepare | jq -cS '.mutants_env')"

RN=$(new_repo)
mutn() { (cd "$RN" && CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants "$@"); }
eq "with no changed source file against the base, it runs no mutant, exits 3, and says to pass a base" "3|false|true" \
   "$(stub 0 "$MS/empty.json"; mutn >/dev/null 2>&1; printf '%s|' $?; [ -f "$MS/argv" ] && printf 'true|' || printf 'false|'; printf '%s' "$(mutn)" | grep -qF 'pass --base <the commit before it>' && echo true || echo false)"
eq "and --json gives it as a run that did not run" "false|true" \
   "$(stub 0 "$MS/empty.json"; mutn --json | jq -r '[(.ran|tostring), (.reason|contains("no Go, Python or Elixir file outside the tests changes against HEAD")|tostring)] | join("|")')"
printf '{}\n' > "$RN/p.jsonl"
eq "a run of proposals on such a tree still runs, because a proposal can name a line that is already in a commit" "0|true" \
   "$(stub 0 "$MS/empty.json"; mutn --operators none --proposals p.jsonl --proposals-anywhere >/dev/null 2>&1; printf '%s|' $?; [ -f "$MS/argv" ] && echo true || echo false)"
rm -rf "$RN"

eq "a run stopped at its limit exits 124 and keeps what got a verdict" "124|true|false" \
   "$(stub 124 "$MS/survivors.json"; printf '%s|' "$(mutrc)"; stub 124 "$MS/survivors.json"; mut --json | jq -r '[(.ran|tostring), (.complete|tostring)] | join("|")')"
eq "a run stopped by a signal is a run that did not finish" "124" "$(stub 130 "$MS/survivors.json"; mutrc)"
eq "a run that fails says why, from the last line mutants wrote" "2|false|false|go: cannot find main module" \
   "$(stub 2 "" "go: cannot find main module"; printf '%s|' "$(mutrc)"; stub 2 "" "go: cannot find main module"; mut --json | jq -r '[(.ran|tostring), (.tests_fail|tostring), .reason] | join("|")')"
RED=$(printf 'Running the tests one time with the real code\nthe tests of ./... fail with the real code, so no mutant can get a verdict:\nFAIL\tsvc\t0.1s')
eq "tests that fail with the real code exit 1, and the reason is the line that says so, not the test output after it" \
   "1|false|true|the tests of ./... fail with the real code, so no mutant can get a verdict" \
   "$(stub 2 "" "$RED"; printf '%s|' "$(mutrc)"; stub 2 "" "$RED"; mut --json | jq -r '[(.ran|tostring), (.tests_fail|tostring), .reason] | join("|")')"
OUT=$(stub 2 "" "$RED" "the rows"; mut 2>&1)
eq "echoed, what mutants writes passes through, and the reason with what to do is the last line" \
   "true|true|clerk: mutants: the tests of ./... fail with the real code, so no mutant can get a verdict: make the tests pass, then run clerk mutants again" \
   "$(printf '%s' "$OUT" | grep -qF 'FAIL	svc' && echo true || echo false)|$(printf '%s' "$OUT" | grep -qx 'the rows' && echo true || echo false)|$(printf '%s' "$OUT" | tail -1)"
eq "--id reruns one mutant and passes its verdict on" "10|true|true" \
   "$(stub 10; printf '%s|' "$(mutrc --id 'a.go:F:BRANCH_IF#1')"; printf '%s|%s' "$(argv_has rerun)" "$(argv_has 'a.go:F:BRANCH_IF#1')")"
eq "a mutants whose rerun has no --base gets none" "false" "$(stub 0; mutrc --id 'a.go:F:BRANCH_IF#1' >/dev/null; argv_has --base)"
eq "a mutants whose rerun has no --json gets none" "false" "$(stub 0; mutrc --id 'a.go:F:BRANCH_IF#1' >/dev/null; argv_has --json)"
printf '  --base string\n' > "$MS/rerun-help"
eq "a mutants whose rerun has --base gets the base of the run, HEAD unless given" "true|true|true" \
   "$(stub 0; mutrc --id 'a.go:F:BRANCH_IF#1' >/dev/null; printf '%s|%s|' "$(argv_has --base)" "$(argv_has HEAD)"; stub 0; mutrc --base main --id 'a.go:F:BRANCH_IF#1' >/dev/null; argv_has main)"
rm -f "$MS/rerun-help"

# --since-last-run makes mutants only in the files whose content changed after the last run
# of every operator, and keeps the rows of the other files.
RS=$(new_repo)
mkdir -p "$RS/tasks"
printf '### Task 1: One\n' > "$RS/tasks/story.md"
printf '{"story":"story","tasks_file":"tasks/story.md","tasks":[{"n":1,"title":"One","language":"Go","depends_on":[],"affected_files":["s1.go"]}]}\n' > "$RS/tasks/story.json"
git -C "$RS" add -A && git -C "$RS" commit -qm "Plan"
run "$RS" step start story --request "a story" >/dev/null 2>&1
LS="$RS/.git/clerk/runs/story"
muts() { (cd "$RS" && CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants "$@"); }
printf 'package s\n\nfunc S1() {}\n' > "$RS/s1.go"
printf 'package s\n\nfunc S2() {}\n' > "$RS/s2.go"
cat > "$MS/since-full.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"s1.go:S1:BRANCH_IF#1","file":"s1.go","line":3,"status":"LIVED","operator":"BRANCH_IF","original":"{ a() }","replacement":"{}"},
 {"id":"s2.go:S2:BRANCH_IF#1","file":"s2.go","line":3,"status":"LIVED","operator":"BRANCH_IF","original":"{ b() }","replacement":"{}"},
 {"id":"s1.go:S1:STATEMENT_REMOVE#1","file":"s1.go","line":4,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"a()","replacement":"","detail":"package s has no test files"},
 {"id":"s2.go:S2:STATEMENT_REMOVE#1","file":"s2.go","line":4,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"b()","replacement":"","detail":"package s has no test files"},
 {"id":"s2.go:S2:STATEMENT_REMOVE#2","file":"s2.go","line":5,"status":"NOT COVERED","operator":"STATEMENT_REMOVE","original":"c()","replacement":"","detail":"package s has no test files"}],
 "callerGaps":[{"file":"s1.go","function":"S1","lines":[6],"callers":["app"]},{"file":"s2.go","function":"S2","lines":[6],"callers":["app"]}]}
EOF
printf '{"base":"abc","mutants":[{"id":"s1.go:S1:BRANCH_IF#1","file":"s1.go","line":3,"status":"KILLED","operator":"BRANCH_IF","original":"{ a() }","replacement":"{}"}],"callerGaps":[]}\n' > "$MS/since-s1.json"
eq "--since-last-run with no kept run reads every changed file, and says why" "true|false" \
   "$(stub 10 "$MS/since-full.json"; printf '%s' "$(muts --since-last-run 2>&1 >/dev/null)" | grep -qF 'no run of every operator is kept, so this run reads every changed file' && echo true || echo false)|$(argv_has --only)"
printf '  --caller-gaps\n  --proposals string\n  --proposals-anywhere\n  --only strings\n' > "$MS/help"
printf '// later\n' >> "$RS/s1.go"
stub 10 "$MS/since-s1.json"; muts --since-last-run >/dev/null 2>&1
eq "after a run, it makes mutants only in the file that changed, and keeps the rows, the count with no tests and the caller gaps of the other file" \
   "true|true|false|s2.go:S2:BRANCH_IF#1|2 s2.go|s2.go|true" \
   "$(argv_has --only)|$(argv_has s1.go)|$(argv_has s2.go)|$(jq -r --arg hash "$(git -C "$RS" hash-object s1.go)" '[([.rows[].id] | join(",")), (.no_tests | map("\(.mutants) \(.files | join(","))") | join(",")), ([.caller_gaps[].file] | join(",")), (.files["s1.go"] == $hash | tostring)] | join("|")' "$LS/mutants.json")"
eq "with no file changed after the last run, it makes no mutant, exits 3, and says that the rows stand" "3|false|true" \
   "$(stub 0 "$MS/empty.json"; muts --since-last-run >/dev/null 2>&1; printf '%s|' $?; [ -f "$MS/argv" ] && printf 'true|' || printf 'false|'; printf '%s' "$(muts --since-last-run)" | grep -qF 'changed after the last clerk mutants run, so its rows stand' && echo true || echo false)"
eq "it runs every operator, so it takes no --operators" "2" "$(stub 0; muts --since-last-run --operators none >/dev/null 2>&1; printf '%s' $?)"
printf '  --caller-gaps\n  --proposals string\n  --proposals-anywhere\n' > "$MS/help"
printf '// later\n' >> "$RS/s2.go"
stub 10 "$MS/since-full.json"; muts --since-last-run >/dev/null 2>&1
eq "a mutants with no --only reads every changed file, and that run replaces the kept one" "false|s1.go:S1:BRANCH_IF#1,s2.go:S2:BRANCH_IF#1" \
   "$(argv_has --only)|$(jq -r '[.rows[].id] | join(",")' "$LS/mutants.json")"
eq "a kept run against another base cannot stand in, so it reads every changed file" "true|false" \
   "$(stub 0 "$MS/empty.json"; printf '%s' "$(muts --since-last-run --base main 2>&1 >/dev/null)" | grep -qF 'the kept run compared with HEAD, not with main' && echo true || echo false)|$(argv_has --only)"
rm -rf "$RS"

# The open run keeps the last run, and `clerk finish` reads it.
RF=$(new_repo)
mkdir -p "$RF/tasks"
printf '### Task 1: One\n### Task 2: Two\n### Task 3: Three\n### Task 4: Four\n### Task 5: Five\n### Task 6: Six\n### Task 7: Seven\n### Task 8: Eight\n' > "$RF/tasks/story.md"
cat > "$RF/tasks/story.json" <<'EOF'
{"story":"story","tasks_file":"tasks/story.md","tasks":[
 {"n":1,"title":"One","language":"Go","depends_on":[],"affected_files":["a.go"]},
 {"n":2,"title":"Two","language":"Go","depends_on":[1],"affected_files":["b.go"]},
 {"n":3,"title":"Three","language":"Go","depends_on":[2],"affected_files":["c.go"]},
 {"n":4,"title":"Four","language":"Generic","depends_on":[3],"affected_files":["README.md"]},
 {"n":5,"title":"Five","language":"Elixir","depends_on":[4],"affected_files":["lib/a.ex"]},
 {"n":6,"title":"Six","language":"Go","depends_on":[5],"affected_files":["e.go"]},
 {"n":7,"title":"Seven","language":"Go","depends_on":[6],"affected_files":["g.go"]},
 {"n":8,"title":"Eight","language":"Go","depends_on":[7],"affected_files":["h.go"]}]}
EOF
git -C "$RF" add -A && git -C "$RF" commit -qm "Plan"
run "$RF" step start story --request "a story" >/dev/null 2>&1
LF="$RF/.git/clerk/runs/story"
cat > "$MS/task1.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:F:BRANCH_IF#1","file":"a.go","line":3,"status":"LIVED","operator":"BRANCH_IF","original":"{ return 1 }","replacement":"{}"},
 {"id":"a.go:F:ERROR_REMOVE#1","file":"a.go","line":4,"status":"NOT COVERED","operator":"ERROR_REMOVE","original":"err","replacement":"nil","inside":"a.go:F:BRANCH_IF#1"},
 {"id":"a.go:F:RETURN_EMPTY#1","file":"a.go","line":4,"status":"KILLED","operator":"RETURN_EMPTY","original":"1","replacement":"0"},
 {"id":"lib/l.go:L:BRANCH_IF#1","file":"lib/l.go","line":2,"status":"LIVED","operator":"BRANCH_IF","original":"{ x() }","replacement":"{}"}],
 "callerGaps":[{"file":"a.go","function":"(*T).F","lines":[5,6],"callers":["app"]}]}
EOF
cat > "$MS/proposed.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:F:PROPOSED#77","file":"a.go","line":3,"status":"LIVED","operator":"PROPOSED","original":"x","replacement":"y","bug":"the gate lets every sender through"}],
 "proposals":{"accepted":1,"rejected":[]}}
EOF
cat > "$MS/rejected.json" <<'EOF'
{"base":"abc","mutants":[],
 "proposals":{"accepted":0,"rejected":[{"file":"gone.go","old":"x","new":"y","bug":"the gate lets a stranger through","reason":"the file does not exist"}]}}
EOF
cat > "$MS/accepted.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:F:PROPOSED#88","file":"a.go","line":3,"status":"KILLED","operator":"PROPOSED","original":"x","replacement":"y","bug":"the gate lets a stranger through"}],
 "proposals":{"accepted":1,"rejected":[]}}
EOF
mutf() { (cd "$RF" && CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants "$@"); }
finf() { (cd "$RF" && CLERK_MUTANTS_BIN="${BINF:-$MS/mutants}" "$CLERK" finish "$@"); }
printf 'package a\n\nfunc F() int { return 1 }\n' > "$RF/a.go"

F=$(finf 1 -- a.go); FRC=$?
eq "a Go file that no clerk mutants run read refuses the task, and says to run it" "1|a.go|NOT READ BY A RUN|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '[.mutants_findings[0].file, .mutants_findings[0].status, (.next_step|contains("run clerk mutants")|tostring)] | join("|")')"
stub 10 "$MS/task1.json"; mutf >/dev/null 2>&1
eq "a run is kept in the open run, with the content of each changed source file it read" "2|1|true" \
   "$(jq -r '[(.rows|length|tostring), (.rows[0].uncovered_inside|tostring), (.files["a.go"]|length == 40|tostring)] | join("|")' "$LF/mutants.json")"
printf '// later\n' >> "$RF/a.go"
eq "a file changed after the run refuses the task" "1|CHANGED AFTER THE LAST RUN" \
   "$(finf 1 -- a.go >/dev/null 2>&1; printf '%s|' $?; finf 1 -- a.go | jq -r '.mutants_findings[0].status')"
stub 10 "$MS/task1.json"; mutf >/dev/null 2>&1
F=$(finf 1 -- a.go); FRC=$?
eq "a row left in the task's files refuses the task, by its key: a mutant id, or <file>:<function> of a caller gap" \
   "1|a.go:F:BRANCH_IF#1,a.go:(*T).F|LIVED,CALLER GAP" \
   "$FRC|$(printf '%s' "$F" | jq -r '[([.mutants_findings[].key] | join(",")), ([.mutants_findings[].status] | join(","))] | join("|")')"
eq "and names both ways out" "true|true" \
   "$(printf '%s' "$F" | jq -r '[(.next_step|contains("clerk mutants --id")|tostring), (.next_step|contains("clerk mutants accept")|tostring)] | join("|")')"
stub 10 "$MS/proposed.json"; mutf --operators none --proposals tasks/story.md >/dev/null 2>&1
eq "a run of some operators adds its rows to the kept run, and does not count as a read" "3|true" \
   "$(jq -r '[(.rows|length|tostring), (.files["a.go"]|length == 40|tostring)] | join("|")' "$LF/mutants.json")"
eq "so a proposal that lives refuses the task too" "a.go:F:BRANCH_IF#1,a.go:F:PROPOSED#77,a.go:(*T).F" \
   "$(finf 1 -- a.go | jq -r '[.mutants_findings[].key] | join(",")')"
stub 10 "$MS/rejected.json"; mutf --operators none --proposals tasks/story.md >/dev/null 2>&1
F=$(finf 1 -- a.go); FRC=$?
eq "a rejected proposal refuses the task by its bug, also when its file is not a file of the task" \
   "1|the gate lets a stranger through|REJECTED|the file does not exist|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '(.mutants_findings | last | [.key, .status, .row]) + [(.next_step|contains("--proposals-anywhere")|tostring)] | join("|")')"
stub 10 "$MS/task1.json"; mutf >/dev/null 2>&1
eq "a run without the file of proposals keeps the proposal that lives and the rejected one" \
   "a.go:F:BRANCH_IF#1,a.go:F:PROPOSED#77,a.go:(*T).F,the gate lets a stranger through" \
   "$(finf 1 -- a.go | jq -r '[.mutants_findings[].key] | join(",")')"
stub 0 "$MS/accepted.json"; mutf --operators none --proposals tasks/story.md >/dev/null 2>&1
eq "a run that accepts the proposal closes its rejection" "a.go:F:BRANCH_IF#1,a.go:F:PROPOSED#77,a.go:(*T).F" \
   "$(finf 1 -- a.go | jq -r '[.mutants_findings[].key] | join(",")')"
eq "accept refuses a key the last run does not have" "2" "$(mutf accept 'a.go:F:NOPE#1' 'a reason' >/dev/null 2>&1; printf '%s' $?)"
eq "accept refuses an empty reason" "2" "$(mutf accept 'a.go:F:BRANCH_IF#1' ' ' >/dev/null 2>&1; printf '%s' $?)"
stub 0; mutf --id 'a.go:F:BRANCH_IF#1' >/dev/null 2>&1
eq "an --id that kills its mutant closes the row" "a.go:F:PROPOSED#77,a.go:(*T).F" \
   "$(finf 1 -- a.go | jq -r '[.mutants_findings[].key] | join(",")')"
A=$(mutf accept 'a.go:(*T).F' 'the error branch only logs')
eq "accept records the reason with the open task" "a.go:(*T).F|1" "$(printf '%s' "$A" | jq -r '[.accepted, (.task|tostring)] | join("|")')"
mutf accept 'a.go:F:PROPOSED#77' 'a test cannot reach the gate yet' >/dev/null
F=$(finf 1 -- a.go); FRC=$?
eq "with each row killed or accepted, the task finishes, and a row in another file does not hold it" "0|true|clean" \
   "$FRC|$(printf '%s' "$F" | jq -r '[(.done|tostring), .mutants] | join("|")')"
eq "the history of the open run holds each row of the task that closed, how it closed, and the task" \
   "the gate lets a stranger through=killed,a.go:F:BRANCH_IF#1=killed,a.go:(*T).F=accepted,a.go:F:PROPOSED#77=accepted|1" \
   "$(jq -rs '[(map("\(.key)=\(.how)") | join(",")), (map(.task) | unique | map(tostring) | join(","))] | join("|")' "$LF/mutants-closures.jsonl")"
git -C "$RF" commit -qm "Task 1"
printf 'package b\n' > "$RF/b.go"
F=$(BINF="$MS/none" finf 2 -- b.go); FRC=$?
eq "when mutants is not installed, the task finishes and says so" "0|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '.mutants | contains("mutants is not installed") | tostring')"
git -C "$RF" commit -qm "Task 2"
printf 'package c\n' > "$RF/c.go"
stub 2 "" "$RED"; mutf >/dev/null 2>&1
F=$(finf 3 -- c.go); FRC=$?
eq "when the tests of the last run fail with the real code, the task is refused, and says what to do" \
   "1|TESTS FAIL|c.go|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '[.mutants_findings[0].status, .mutants_findings[0].file, (.next_step|contains("make them pass")|tostring)] | join("|")')"
stub 2 "" "go: cannot find main module"; mutf >/dev/null 2>&1
F=$(finf 3 -- c.go); FRC=$?
eq "when the last run did not run for another reason, the task finishes and says so" "0|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '.mutants | contains("the last clerk mutants did not run") | tostring')"
git -C "$RF" commit -qm "Task 3"
printf 'more\n' >> "$RF/README.md"
F=$(finf 4 -- README.md); FRC=$?
eq "a task with no Go, Python or Elixir source is not checked" "0|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '.mutants | startswith("not checked") | tostring')"
git -C "$RF" commit -qm "Task 4"
eq "after a commit, a run against HEAD runs no mutant, and names the commit that the changes of the run start at" "3|true" \
   "$(stub 0 "$MS/empty.json"; mutf >/dev/null 2>&1; printf '%s|' $?; printf '%s' "$(mutf)" | grep -qF "the changes of this run start at $(jq -r '.start_commit[:10]' "$LF/run.json")" && echo true || echo false)"
# The session stood on another branch when the run started, and the branch of the run was cut
# from the default branch, so the start of the run is not in the history of its branch.
RO=$(new_repo)
git -C "$RO" switch -qc elsewhere && printf 'other\n' > "$RO/other.txt" && git -C "$RO" add -A && git -C "$RO" commit -qm "Other work"
run "$RO" step start ro --request "a story" >/dev/null 2>&1
git -C "$RO" switch -q main && git -C "$RO" switch -qc ro
printf 'package r\n' > "$RO/r.go" && git -C "$RO" add -A && git -C "$RO" commit -qm "The work of the run"
eq "a run whose start is not in the history of its branch names the merge base as the start of its changes" "true" \
   "$(printf '%s' "$(cd "$RO" && CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants 2>&1)" | grep -qF "the changes of this run start at $(git -C "$RO" merge-base HEAD main | cut -c1-10)" && echo true || echo false)"
rm -rf "$RO"
printf 'package d\n' > "$RF/d.go"; stub 0 "$MS/empty.json"; mutf >/dev/null 2>&1; rm "$RF/d.go"
mkdir -p "$RF/lib" "$RF/test/support"
printf 'defmodule A do\n  def f, do: 1\nend\n' > "$RF/lib/a.ex"
printf 'defmodule A.Stub do\nend\n' > "$RF/test/support/stub.ex"
F=$(finf 5 -- lib/a.ex test/support/stub.ex); FRC=$?
eq "an Elixir file that no clerk mutants run read refuses the task, as a Go file does, and test support code does not" \
   "1|lib/a.ex|NOT READ BY A RUN|1" \
   "$FRC|$(printf '%s' "$F" | jq -r '[.mutants_findings[0].file, .mutants_findings[0].status, (.mutants_findings | length | tostring)] | join("|")')"
stub 0 "$MS/empty.json"; mutf >/dev/null 2>&1
F=$(finf 5 -- lib/a.ex test/support/stub.ex); FRC=$?
eq "after a run reads it, the task finishes" "0|true|clean" \
   "$FRC|$(printf '%s' "$F" | jq -r '[(.done|tostring), .mutants] | join("|")')"
git -C "$RF" commit -qm "Task 5"

printf 'package e\n\nfunc E() int { return 1 }\n' > "$RF/e.go"
cat > "$MS/noverdict.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"e.go:E:RETURN_EMPTY#1","file":"e.go","line":3,"status":"UNSTABLE","operator":"RETURN_EMPTY","original":"1","replacement":"0","detail":"--- FAIL: TestE"},
 {"id":"e.go:E:BRANCH_IF#1","file":"e.go","line":3,"status":"INFRA ERROR","operator":"BRANCH_IF","original":"{ return 1 }","replacement":"{}","detail":"signal: killed"},
 {"id":"e.go:E:STATEMENT_REMOVE#1","file":"e.go","line":3,"status":"TIMED OUT","operator":"STATEMENT_REMOVE","original":"return 1","replacement":""},
 {"id":"e.go:E:CONDITIONALS_NEGATION#1","file":"e.go","line":3,"status":"KILLED","operator":"CONDITIONALS_NEGATION","original":"a == b","replacement":"a != b"}],
 "callerGaps":[]}
EOF
stub 1 "$MS/noverdict.json" "2 mutants have no verdict: run each one again with mutants rerun"
MRC=$(mutf >/dev/null 2>&1; printf '%s' $?)
F=$(finf 6 -- e.go); FRC=$?
eq "a mutants exit 1 with a report gives rows to close, and the task is refused by each mutant with no verdict" \
   "10|1|e.go:E:RETURN_EMPTY#1,e.go:E:BRANCH_IF#1,e.go:E:STATEMENT_REMOVE#1|UNSTABLE,INFRA ERROR,TIMED OUT" \
   "$MRC|$FRC|$(printf '%s' "$F" | jq -r '[([.mutants_findings[].key] | join(",")), ([.mutants_findings[].status] | join(","))] | join("|")')"
stub 0; mutf --id 'e.go:E:RETURN_EMPTY#1' >/dev/null 2>&1
mutf accept 'e.go:E:BRANCH_IF#1' 'the rerun killed it with TestE; the first run ran out of memory' >/dev/null
mutf accept 'e.go:E:STATEMENT_REMOVE#1' 'without the return the loop never ends, so the test runs past its limit' >/dev/null
F=$(finf 6 -- e.go); FRC=$?
eq "an --id kill or an accept closes a row with no verdict, as it closes a survivor" "0|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '.done | tostring')"
git -C "$RF" commit -qm "Task 6"

printf 'package g\n\nfunc G() int { return 1 }\n' > "$RF/g.go"
stub 124 "$MS/empty.json"; mutf >/dev/null 2>&1
F=$(finf 7 -- g.go); FRC=$?
INCOMPLETE=$(printf '%s' "$F" | jq -r '.mutants_findings[0].key')
eq "a run that stopped at its time limit refuses the task by one key, because its rows miss the mutants with no verdict" \
   "1|INCOMPLETE|true|1" \
   "$FRC|$(printf '%s' "$F" | jq -r '[.mutants_findings[0].status, (.mutants_findings[0].key | startswith("incomplete run ") | tostring), (.mutants_findings | length | tostring)] | join("|")')"
mutf accept "$INCOMPLETE" 'the machine is at load 200' >/dev/null
sleep 1; stub 124 "$MS/empty.json"; mutf >/dev/null 2>&1
F=$(finf 7 -- g.go); FRC=$?
LATER=$(printf '%s' "$F" | jq -r '.mutants_findings[0].key')
eq "a later run that stops at its limit gets a key of its own, so the earlier accept does not cover it" "1|true" \
   "$FRC|$([ "$LATER" != "$INCOMPLETE" ] && echo true || echo false)"
mutf accept "$LATER" 'the rerun of g.go alone killed every mutant' >/dev/null
eq "an accept of that key with a reason lets the task finish" "0" "$(finf 7 -- g.go >/dev/null 2>&1; printf '%s' $?)"
git -C "$RF" commit -qm "Task 7"

printf 'package h\n\n// see APP-1234\nfunc H() int { return 1 }\n' > "$RF/h.go"
printf '{"base":"abc","mutants":[{"id":"h.go:H:RETURN_EMPTY#1","file":"h.go","line":4,"status":"LIVED","operator":"RETURN_EMPTY","original":"1","replacement":"0"}],"callerGaps":[]}\n' > "$MS/h.json"
stub 10 "$MS/h.json"; mutf >/dev/null 2>&1
F=$(finf 8 -- h.go); FRC=$?
eq "a finish that two gates refuse reports both in one reply, with the next step of each" "1|1|h.go:H:RETURN_EMPTY#1|true|true" \
   "$FRC|$(printf '%s' "$F" | jq -r '[(.lint_findings | length | tostring), .mutants_findings[0].key, (.next_step | contains("fix each finding") | tostring), (.next_step | contains("clerk mutants --id") | tostring)] | join("|")')"

# Each row that closes goes into the history of the open run, so that a later count can tell a test from an
# accept and from a change of the code.
RH=$(new_repo)
mkdir -p "$RH/tasks"
printf '### Task 1: One\n' > "$RH/tasks/story.md"
printf '{"story":"story","tasks_file":"tasks/story.md","tasks":[{"n":1,"title":"One","language":"Go","depends_on":[],"affected_files":["a.go","b.go"]}]}\n' > "$RH/tasks/story.json"
git -C "$RH" add -A && git -C "$RH" commit -qm "Plan"
run "$RH" step start story --request "a story" >/dev/null 2>&1
LH="$RH/.git/clerk/runs/story"
muth() { (cd "$RH" && CLERK_MUTANTS_BIN="$MS/mutants" "$CLERK" mutants "$@"); }
history() { jq -rs "$1" "$LH/mutants-closures.jsonl"; }
printf 'package a\n\nfunc A() int { return 1 }\n' > "$RH/a.go"
printf 'package a\n\nfunc B() int { return 2 }\n' > "$RH/b.go"
cat > "$MS/open.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:A:RETURN_EMPTY#1","file":"a.go","line":3,"status":"LIVED","operator":"RETURN_EMPTY","original":"1","replacement":"0"},
 {"id":"a.go:A:BRANCH_IF#1","file":"a.go","line":3,"status":"LIVED","operator":"BRANCH_IF","original":"{ return 1 }","replacement":"{}"},
 {"id":"b.go:B:RETURN_EMPTY#1","file":"b.go","line":3,"status":"LIVED","operator":"RETURN_EMPTY","original":"2","replacement":"0"}],
 "callerGaps":[]}
EOF
cat > "$MS/rerun.json" <<'EOF'
{"mutants":[{"id":"a.go:A:BRANCH_IF#1","file":"a.go","line":3,"status":"KILLED","operator":"BRANCH_IF","original":"{ return 1 }","replacement":"{}","detail":"--- FAIL: TestA (0.00s)","testFile":"a_test.go"}]}
EOF
cat > "$MS/closed.json" <<'EOF'
{"base":"abc","mutants":[
 {"id":"a.go:A:RETURN_EMPTY#1","file":"a.go","line":3,"status":"KILLED","operator":"RETURN_EMPTY","original":"1","replacement":"0","detail":"--- FAIL: TestA (0.00s)","testFile":"a_test.go","internalTest":true}],
 "callerGaps":[]}
EOF
stub 10 "$MS/open.json"; muth >/dev/null 2>&1
printf '  --base string\n  --json string\n' > "$MS/rerun-help"
stub 0 "$MS/rerun.json"; muth --id 'a.go:A:BRANCH_IF#1' >/dev/null 2>&1
rm -f "$MS/rerun-help"
eq "an --id kill goes into the history with the test file from the JSON report of the rerun" \
   "true|a.go:A:BRANCH_IF#1|killed|LIVED|a_test.go|false|1" \
   "$(argv_has --json)|$(history '.[0] | [.key, .how, .status, .test_file, (.internal_test|tostring), (.task|tostring)] | join("|")')"
printf '// later\n' >> "$RH/b.go"
stub 0 "$MS/closed.json"; muth >/dev/null 2>&1
eq "a full run puts each kill into the history with its test, and each row that it no longer lists as gone, with whether its file changed" \
   "a.go:A:RETURN_EMPTY#1=killed:a_test.go:true,b.go:B:RETURN_EMPTY#1=gone:true" \
   "$(history '.[1:] | map(if .how == "killed" then "\(.key)=killed:\(.test_file):\(.internal_test)" else "\(.key)=\(.how):\(.source_changed)" end) | join(",")')"
stub 10 "$MS/open.json"; muth >/dev/null 2>&1
COUNT=$(history 'length')
stub 124 "$MS/empty.json"; muth >/dev/null 2>&1
eq "a run that stops at its limit puts no row of the run before it into the history as gone" "$COUNT" "$(history 'length')"
rm -rf "$MS" "$RM" "$RF" "$RH"

# --------------------------------------------------------------------------------
git -C "$R22" worktree remove --force "$WT4" 2>/dev/null
git -C "$R21" worktree remove --force "$WT3" 2>/dev/null
git -C "$R19" worktree remove --force "$WT2" 2>/dev/null
rm -rf "$R" "$R2" "$R3" "$R4" "$R5" "$R6" "$R7" "$R8" "$R13" "$R14" "$R16" "$R17" "$R18" "$R19" "$R20" "$R21" "$R22" "$R23" "$R24" "$R25" "$R26" "$R26N" "$R27" "$R28" "$R29" "$R30" "$R31" "$R32" "$R33" "$R34" "$R35" "$R36C" "$R37" "$R45" "$WT" 2>/dev/null
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
