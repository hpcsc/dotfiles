#!/usr/bin/env bash
# Tests for the mark that the deliver-story driver puts on the tmux pane that orchestrates a
# plan, for the prompt that it launches a deliverable with, for when a stacked deliverable
# is ready, and for the two delivery modes. tmux, workmux and clerk are stubs on PATH; the tmux stub keeps
# the pane option in a file, so no tmux server is needed, and the clerk stub prints the story
# and the prepared facts from files. Run with:
# tests/deliver-story-test.sh
set -uo pipefail

# The driver detects the harness from AI_AGENT/OPENCODE and defaults to claude. Unset
# them here so the suite tests the claude path deterministically, not the session that
# happens to run it.
unset AI_AGENT OPENCODE 2>/dev/null || true

DRIVER="$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-config/.config/ai/method/deliver-story/deliver.sh"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

STUBS=$(mktemp -d)
cat > "$STUBS/tmux" <<'EOF'
#!/usr/bin/env bash
case "$1:$*" in
  show-options:*@workmux_pane_status*) cat "$STUBS/pane_status" 2>/dev/null ;;
  show-options:*)  cat "$STUBS/option" 2>/dev/null ;;
  set-option:*@deliverable*) echo "tmux $*" >> "$STUBS/log" ;;
  set-option:*@story*) echo "tmux $*" >> "$STUBS/log" ;;
  list-windows:*)  cat "$STUBS/windows" 2>/dev/null ;;
  set-option:*)    if [ "$2" = -w ]; then echo "tmux $*" >> "$STUBS/log"; else printf '%s' "${@: -1}" > "$STUBS/option"; fi ;;
  rename-window:*) printf '%s' "${@: -1}" > "$STUBS/name" ;;
  display-message:*) case "$*" in *window_name*) cat "$STUBS/name" 2>/dev/null ;; *) echo Work ;; esac ;;
  list-panes:*)    cat "$STUBS/panes" 2>/dev/null ;;
  new-window:*)    echo "tmux $*" >> "$STUBS/log"; echo %99 ;;
  kill-window:*)   echo "tmux $*" >> "$STUBS/log" ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "[]"\n' > "$STUBS/workmux"
cat > "$STUBS/clerk" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  prepare) printf '%s\n' "$*" >> "$STUBS/prepare_args"; cat "$STUBS/prepare.json" 2>/dev/null || echo "{}" ;;
  *)       cat "$STUBS/story.json" 2>/dev/null || echo "[]" ;;
esac
EOF
chmod +x "$STUBS/tmux" "$STUBS/workmux" "$STUBS/clerk"
export STUBS

repo() {
  local d
  d=$(cd "$(mktemp -d)" && pwd -P)
  git -C "$d" init -q -b main
  git -C "$d" -c user.email=t@t -c user.name=T -c commit.gpgsign=false commit -q --allow-empty -m seed
  mkdir -p "$d/tasks/$1"
  printf 'story: S\nstory_slug: %s\ndeliverables: []\n' "$1" > "$d/tasks/$1/plan.yaml"
  printf '%s' "$d"
}
drive() { (cd "$1" && shift && PATH="$STUBS:$PATH" bash "$DRIVER" "$@" >/dev/null 2>&1); }
mark() { cat "$STUBS/option" 2>/dev/null; }

printf '\ndeliver-story driver — the orchestrator mark\n'

R=$(repo age-1-one)
rm -f "$STUBS/option"
TMUX_PANE=%7 drive "$R" tasks/age-1-one/plan.yaml --mark
eq "--mark puts the absolute path of the plan on the pane" "$R/tasks/age-1-one/plan.yaml" "$(mark)"
TMUX_PANE=%7 drive "$R" tasks/age-1-one/plan.yaml --mark
eq "a second mark of the same plan changes nothing" "$R/tasks/age-1-one/plan.yaml" "$(mark)"
mkdir -p "$R/tasks/age-2-two"
printf 'story: S\nstory_slug: age-2-two\ndeliverables: []\n' > "$R/tasks/age-2-two/plan.yaml"
TMUX_PANE=%7 drive "$R" tasks/age-2-two/plan.yaml --mark
eq "the plan of another story joins the list, after a colon" \
   "$R/tasks/age-1-one/plan.yaml:$R/tasks/age-2-two/plan.yaml" "$(mark)"

rm -f "$STUBS/option"
(unset TMUX_PANE; drive "$R" tasks/age-1-one/plan.yaml --mark)
eq "outside tmux, --mark marks nothing" "" "$(mark)"
eq "and still succeeds" "0" "$(unset TMUX_PANE; drive "$R" tasks/age-1-one/plan.yaml --mark; echo $?)"

rm -f "$STUBS/option"
TMUX_PANE=%7 drive "$R" tasks/age-1-one/plan.yaml --dry-run
eq "a dry run marks nothing" "" "$(mark)"
TMUX_PANE=%7 drive "$R" tasks/age-1-one/plan.yaml
eq "a run marks the pane that runs it" "$R/tasks/age-1-one/plan.yaml" "$(mark)"

printf '\ndeliver-story driver — the name of the orchestrator window\n'

fresh() { rm -f "$STUBS/option" "$STUBS/log"; printf 'customer-portal' > "$STUBS/name"; }
R2=$(repo age-5-five)
printf 'story: S\nstory_slug: age-5-five\nticket: "AGE-5"\ndeliverables: []\n' > "$R2/tasks/age-5-five/plan.yaml"
fresh
TMUX_PANE=%7 drive "$R2" tasks/age-5-five/plan.yaml --mark
eq "a pane that orchestrates one plan names its window after the ticket" "age-5-orchestrator" "$(cat "$STUBS/name")"
fresh
TMUX_PANE=%7 drive "$R" tasks/age-1-one/plan.yaml --mark
eq "with no ticket, the window takes the story slug" "age-1-one-orchestrator" "$(cat "$STUBS/name")"
TMUX_PANE=%7 drive "$R" tasks/age-2-two/plan.yaml --mark
eq "a second plan gives the window back its automatic name" 1 "$(grep -c -x 'tmux set-option -w -t %7 automatic-rename on' "$STUBS/log")"
eq "and takes the colour of the story off the window" 1 "$(grep -c -x 'tmux set-option -wu -t %7 @story_colour' "$STUBS/log")"
fresh
R3=$(repo see-the-waits-of-a-commit)
printf 'story: S\nstory_slug: see-the-waits-of-a-commit\nstory_id: "gh-pipeline/US-005"\ndeliverables: []\n' > "$R3/tasks/see-the-waits-of-a-commit/plan.yaml"
TMUX_PANE=%7 drive "$R3" tasks/see-the-waits-of-a-commit/plan.yaml --mark
eq "with no ticket, the window takes the story ID before the story slug" "us-005-orchestrator" "$(cat "$STUBS/name")"
fresh
TMUX_PANE=%7 drive "$R2" tasks/age-5-five/plan.yaml --dry-run
eq "a dry run renames nothing" "customer-portal" "$(cat "$STUBS/name")"

fresh
git -C "$R2" worktree add -q -b wt "$R2/.worktrees/wt" 2>/dev/null
mkdir -p "$R2/.worktrees/wt/tasks/age-5-five"
cp "$R2/tasks/age-5-five/plan.yaml" "$R2/.worktrees/wt/tasks/age-5-five/plan.yaml"
TMUX_PANE=%7 drive "$R2/.worktrees/wt" tasks/age-5-five/plan.yaml --mark
eq "a window in a worktree keeps its name" "customer-portal" "$(cat "$STUBS/name")"
eq "and its pane still gets the mark" "$R2/.worktrees/wt/tasks/age-5-five/plan.yaml" "$(mark)"

printf '\ndeliver-story driver — the colour of a story\n'

PLAN3="$R3/tasks/see-the-waits-of-a-commit/plan.yaml"
colour_of_mark() { fresh; TMUX_PANE=%7 drive "$R3" tasks/see-the-waits-of-a-commit/plan.yaml --mark; sed -n 's/^tmux set-option -w -t %7 @story_colour //p' "$STUBS/log"; }
rm -f "$STUBS/windows"
eq "the window of the orchestrator takes the first colour when no window has one" "#8be9fd" "$(colour_of_mark)"
eq "and names its story by the path of the plan" 1 "$(grep -c -x -F "tmux set-option -w -t %7 @story $PLAN3" "$STUBS/log")"
printf '/elsewhere/plan.yaml|#8be9fd\n|\n' > "$STUBS/windows"
eq "a story takes a colour that no other story has" "#ffb86c" "$(colour_of_mark)"
printf '/elsewhere/plan.yaml|#8be9fd\n%s|#ff79c6\n' "$PLAN3" > "$STUBS/windows"
eq "a window of the same story gives its colour" "#ff79c6" "$(colour_of_mark)"
printf '/a|#8be9fd\n/b|#ffb86c\n/c|#ff79c6\n/d|#50fa7b\n/e|#f1fa8c\n' > "$STUBS/windows"
eq "when every colour is in use, a story takes the last one" "#f1fa8c" "$(colour_of_mark)"
rm -f "$STUBS/windows"

printf '\ndeliver-story driver — the launch prompt\n'

R3=$(repo age-9-nine)
mkdir -p "$R3/tasks/age-9-nine/one"
printf '# One\n' > "$R3/tasks/age-9-nine/one/tasks.md"
cat > "$R3/tasks/age-9-nine/plan.yaml" <<'EOF'
story: S
story_slug: age-9-nine
deliverables:
  - id: one
    branch: age-9-one
    base: main
    wave: 1
    depends_on: []
    tasks: tasks/age-9-nine/one/tasks.md
    status: pending
EOF
launch() { (cd "$R3" && PATH="$STUBS:$PATH" bash "$DRIVER" tasks/age-9-nine/plan.yaml --dry-run "$@" 2>/dev/null) | grep -e '--prompt'; }
eq "the launch prompt names the orchestrator" 1 "$(launch --orchestrator customer-portal-cd | grep -c -F 'orchestrator:\ customer-portal-cd')"
eq "with no name given, the launch prompt ends after its own note" 1 "$(launch | grep -c -F 'for\ review\)')"

printf '\ndeliver-story driver — a stacked deliverable waits for a finished prerequisite\n'

R4=$(repo age-8-eight)
for d in first stacked risky; do
  mkdir -p "$R4/tasks/age-8-eight/$d"
  printf '# %s\n' "$d" > "$R4/tasks/age-8-eight/$d/tasks.md"
done
cat > "$R4/tasks/age-8-eight/plan.yaml" <<'EOF'
story: S
story_slug: age-8-eight
deliverables:
  - id: first
    branch: age-8-first
    base: main
    wave: 1
    depends_on: []
    tasks: tasks/age-8-eight/first/tasks.md
    status: running
  - id: stacked
    branch: age-8-stacked
    base: first
    wave: 2
    depends_on: [first]
    tasks: tasks/age-8-eight/stacked/tasks.md
    status: pending
  - id: risky
    branch: age-8-risky
    base: main
    wave: 1
    depends_on: []
    tasks: tasks/age-8-eight/risky/tasks.md
    status: pending
    blast_radius: high
EOF
git -C "$R4" checkout -q -b age-8-first
git -C "$R4" -c user.email=t@t -c user.name=T -c commit.gpgsign=false commit -q --allow-empty -m "task 1"
git -C "$R4" checkout -q main
first_is() {  # state archived
  printf '[{"deliverables":[{"id":"first","state":"%s","archived":%s,"handle":"age-8-first"}]}]' "$1" "$2" > "$STUBS/story.json"
}
pass() { (cd "$R4" && PATH="$STUBS:$PATH" bash "$DRIVER" tasks/age-8-eight/plan.yaml --dry-run "$@" 2>/dev/null); }

first_is in-progress false
eq "a prerequisite with a commit but an unfinished run holds its dependent" 1 "$(pass | grep -c '^deliver-story: waiting: stacked')"
first_is awaiting-merge false
eq "so does a prerequisite with every task done, while its audit can still rewrite it" 1 "$(pass | grep -c '^deliver-story: waiting: stacked')"
first_is awaiting-merge true
eq "a prerequisite whose run archived its task record lets its dependent launch" 1 "$(pass | grep -c '^deliver-story: launch: stacked')"
first_is merged false
eq "and so does a merged prerequisite" 1 "$(pass | grep -c '^deliver-story: launch: stacked')"

printf '\ndeliver-story driver — an unattended run\n'

first_is in-progress false
eq "--gears holds a deliverable with a high blast radius" 1 "$(pass --gears | grep -c '^deliver-story: hold: risky')"
eq "--unattended launches it, with or without --gears" "1 1" \
   "$(pass --unattended | grep -c '^deliver-story: launch: risky') $(pass --unattended --gears | grep -c '^deliver-story: launch: risky')"
eq "--unattended turns off the gears pause of implement in the launch prompt" 1 \
   "$(pass --unattended | grep -e 'add age-8-risky' | grep -c -F -- '--no-integrate\ --no-gears\ ')"
eq "and starts the agent with the generated unattended config" 1 \
   "$(pass --unattended | grep -e 'add age-8-risky' | grep -c -e '--config [^ ]*/deliver-story/unattended-auto.yaml$')"
eq "without --unattended, the launch ends with the prompt" 1 "$(pass | grep -e 'add age-8-risky' | grep -c -F 'for\ review\)')"

printf '\ndeliver-story driver — trunk delivery in a repo that sets in_place\n'

prepared() {  # delivery in_place tasks_tracked
  printf '{"delivery":"%s","delivery_source":"request","flags":{"in_place":%s},"flag_sources":{"in_place":"tasks/clerk.json"},"tasks_tracked":%s}' \
    "$1" "$2" "${3:-false}" > "$STUBS/prepare.json"
}
story_is() {  # one|two state, each as id:state
  local rows="" d
  for d in "$@"; do
    rows="${rows:+$rows,}{\"id\":\"${d%%:*}\",\"state\":\"${d#*:}\",\"handle\":\"age-7-${d%%:*}\"}"
  done
  printf '[{"deliverables":[%s]}]' "$rows" > "$STUBS/story.json"
}
R5=$(repo age-7-seven)
printf 'tasks/\n' >> "$R5/.git/info/exclude"
for d in one two; do
  mkdir -p "$R5/tasks/age-7-seven/$d"
  printf '# %s\n' "$d" > "$R5/tasks/age-7-seven/$d/tasks.md"
done
cat > "$R5/tasks/age-7-seven/plan.yaml" <<'EOF'
story: S
story_slug: age-7-seven
deliverables:
  - id: one
    branch: age-7-one
    base: main
    wave: 1
    depends_on: []
    tasks: tasks/age-7-seven/one/tasks.md
    status: pending
  - id: two
    branch: age-7-two
    base: one
    wave: 2
    depends_on: [one]
    tasks: tasks/age-7-seven/two/tasks.md
    status: pending
EOF
trunk() { (cd "${IN:-$R5}" && PATH="$STUBS:$PATH" bash "$DRIVER" tasks/age-7-seven/plan.yaml "$@" 2>&1); }

prepared trunk true
story_is one:ready two:blocked
eq "trunk delivery with in_place names the mode, its source, and the source of in_place" 1 \
   "$(trunk --dry-run | grep -c '^deliver-story: delivery: trunk from request, with in_place from tasks/clerk.json: each deliverable runs in the main checkout, one at a time')"
eq "a trunk launch opens a tmux window in the main checkout and makes no worktree" "1 0" \
   "$(trunk --dry-run | grep -c -e "^  tmux new-window -d -t Work: -c $R5 -n age-7-one ") $(trunk --dry-run | grep -c -e 'workmux add')"
eq "the run lands on the default branch: its prompt carries --in-place --integrate" 1 \
   "$(trunk --dry-run | grep -e 'new-window' | grep -c -e 'in-place.*integrate.*land.*it.*on.*main')"
eq "a new deliverable gets its branch from the default branch" 1 "$(trunk --dry-run | grep -c -x '  git switch -q -c age-7-one')"
printf '[{"deliverables":[{"id":"one","state":"ready"},{"id":"two","state":"blocked"}]}]' > "$STUBS/story.json"
yq -i '.story_id = "gh-pipeline/US-005"' "$R5/tasks/age-7-seven/plan.yaml"
eq "when clerk gives no handle, the window takes the story ID as the prefix" 1 \
   "$(trunk --dry-run | grep -c -e "^  tmux new-window -d -t Work: -c $R5 -n us-005-one ")"
yq -i 'del(.story_id)' "$R5/tasks/age-7-seven/plan.yaml"
story_is one:ready two:blocked
yq -i '(.deliverables[] | select(.id == "one").status) = "running"' "$R5/tasks/age-7-seven/plan.yaml"
story_is one:merged two:ready
prepared team false
eq "team mode writes a merge into the plan" 1 "$(trunk --dry-run | grep -c '^deliver-story: would set one -> merged')"
prepared trunk true
eq "trunk delivery writes no status into the plan" 0 "$(trunk --dry-run | grep -c 'would set')"
yq -i '(.deliverables[] | select(.id == "one").status) = "pending"' "$R5/tasks/age-7-seven/plan.yaml"
story_is one:ready two:blocked

prepared team true
eq "in team delivery, in_place changes nothing, and the driver says so" "1 1" \
   "$(trunk --dry-run | grep -c '^deliver-story: in_place from tasks/clerk.json changes nothing in team delivery') $(trunk --dry-run | grep -c -e 'workmux add age-7-one')"
eq "team delivery names the mode and the flags that each run gets" 1 \
   "$(trunk --dry-run | grep -c '^deliver-story: delivery: team from request: .* Each run gets /implement --in-place --no-integrate$')"

prepared trunk true
story_is one:merged two:ready
eq "a prerequisite that clerk reports merged lets its dependent start, with no status in the plan" 1 \
   "$(trunk --dry-run | grep -c '^deliver-story: launch: two')"
eq "and a base that names a sibling counts as the default branch, because the land deletes that branch" 1 \
   "$(trunk --dry-run | grep -c -x '  git switch -q -c age-7-two')"

sed -i.bak 's/base: one/base: main/; s/depends_on: \[one\]/depends_on: []/' "$R5/tasks/age-7-seven/plan.yaml"
story_is one:ready two:ready
eq "two ready deliverables: in the main checkout, the driver starts one and defers the other" "1 1" \
   "$(trunk --dry-run | grep -c '^deliver-story: launch: ') $(trunk --dry-run | grep -c '^deliver-story: defer: two')"

git -C "$R5" checkout -q -b someone-else
eq "a main checkout on another branch blocks the launch" "1 0" \
   "$(trunk --dry-run | grep -c '^deliver-story: blocked: the main checkout is on someone-else') $(trunk --dry-run | grep -c '^deliver-story: launch:')"
git -C "$R5" checkout -q main
touch "$R5/loose.txt"
eq "uncommitted changes in the main checkout block the launch" "1 0" \
   "$(trunk --dry-run | grep -c '^deliver-story: blocked: the main checkout has uncommitted changes') $(trunk --dry-run | grep -c '^deliver-story: launch:')"
rm -f "$R5/loose.txt"

story_is one:in-progress two:ready
printf '%%5|age-7-one\n' > "$STUBS/panes"
eq "a run with its window open is skipped" 1 "$(trunk --dry-run --only one | grep -c '^deliver-story: skip: one is being worked on in window age-7-one')"
rm -f "$STUBS/panes"
git -C "$R5" checkout -q -b age-7-one
touch "$R5/half-done.txt"
eq "a run with no window starts again in the main checkout, on its own branch, uncommitted changes and all" "1 1 0" \
   "$(trunk --dry-run --only one | grep -c '^deliver-story: resume: one') $(trunk --dry-run --only one | grep -c '^deliver-story: launch: one') $(trunk --dry-run --only one | grep -c 'git switch')"
rm -f "$R5/half-done.txt"
git -C "$R5" checkout -q main

story_is one:merged two:ready
printf '%%5|age-7-one\n' > "$STUBS/panes"
printf '🤖' > "$STUBS/pane_status"
eq "the window of a merged deliverable stays open while its agent works" 1 "$(trunk --dry-run | grep -c '^deliver-story: keep: one is merged')"
printf '✅' > "$STUBS/pane_status"
eq "and closes when its agent is done" 1 "$(trunk --dry-run | grep -c '^deliver-story: would close window age-7-one')"
rm -f "$STUBS/panes" "$STUBS/pane_status"

story_is one:ready two:ready
rm -f "$STUBS/log"
trunk --only one >/dev/null
eq "a launch switches the main checkout to the branch of the deliverable" "age-7-one" "$(git -C "$R5" symbolic-ref --short HEAD)"
eq "opens the window of the run in the main checkout" 1 "$(grep -c -e "^tmux new-window -d -t Work: -c $R5 -n age-7-one -P -F #{pane_id} claude " "$STUBS/log")"
eq "and marks its pane with the handle of the deliverable" 1 "$(grep -c -x 'tmux set-option -p -t %99 @deliverable age-7-one' "$STUBS/log")"
eq "and gives its window the colour of the story" 1 "$(grep -c -x 'tmux set-option -w -t %99 @story_colour #8be9fd' "$STUBS/log")"
git -C "$R5" checkout -q main

prepared trunk true true
story_is one:ready two:ready
trunk --only one >/dev/null
git -C "$R5" checkout -q main
eq "with a tracked tasks/, decisions.md is excluded from git in this clone" 1 "$(grep -c -x '/tasks/\*\*/decisions.md' "$R5/.git/info/exclude")"
trunk --only one >/dev/null
git -C "$R5" checkout -q main
eq "and only once" 1 "$(grep -c -x '/tasks/\*\*/decisions.md' "$R5/.git/info/exclude")"

prepared trunk true
git -C "$R5" worktree add -q -b elsewhere "$R5/.worktrees/elsewhere" 2>/dev/null
mkdir -p "$R5/.worktrees/elsewhere/tasks"
cp -R "$R5/tasks/age-7-seven" "$R5/.worktrees/elsewhere/tasks/"
eq "with in_place, trunk delivery refuses to run from a worktree" 1 \
   "$(IN="$R5/.worktrees/elsewhere" trunk --dry-run | grep -c 'trunk delivery runs each deliverable in the main checkout')"

printf '\ndeliver-story driver — trunk delivery: runs in worktrees that land\n'

R6=$(repo age-7-seven)
printf 'tasks/\n' >> "$R6/.git/info/exclude"
for d in one two three; do
  mkdir -p "$R6/tasks/age-7-seven/$d"
  printf '# %s\n' "$d" > "$R6/tasks/age-7-seven/$d/tasks.md"
done
cat > "$R6/tasks/age-7-seven/plan.yaml" <<'EOF'
story: S
story_slug: age-7-seven
deliverables:
  - id: one
    branch: age-7-one
    base: main
    wave: 1
    depends_on: []
    tasks: tasks/age-7-seven/one/tasks.md
    status: pending
  - id: two
    branch: age-7-two
    base: one
    wave: 2
    depends_on: [one]
    tasks: tasks/age-7-seven/two/tasks.md
    status: pending
  - id: three
    branch: age-7-three
    base: main
    wave: 1
    depends_on: []
    tasks: tasks/age-7-seven/three/tasks.md
    status: pending
EOF
git -C "$R6" update-ref refs/remotes/origin/main "$(git -C "$R6" rev-parse main)"
git -C "$R6" -c user.email=t@t -c user.name=T -c commit.gpgsign=false commit -q --allow-empty -m "A run lands"
LOCAL=$(git -C "$R6" rev-parse main)
land() { (cd "$R6" && PATH="$STUBS:$PATH" bash "$DRIVER" tasks/age-7-seven/plan.yaml "$@" 2>&1); }
add_line() { land --dry-run | grep -e "workmux add age-7-$1 "; }

prepared trunk false
story_is one:ready two:blocked three:ready
eq "trunk delivery says that each deliverable runs in a worktree and lands" 1 \
   "$(land --dry-run | grep -c '^deliver-story: delivery: trunk from request: each deliverable runs in a worktree of its own and lands on main when its run ends')"
eq "each ready deliverable gets a worktree, and none opens in the main checkout" "2 0" \
   "$(land --dry-run | grep -c -e '^  workmux add ') $(land --dry-run | grep -c -e 'new-window')"
eq "the prompt carries --in-place --integrate, and says to land on the default branch" 1 \
   "$(add_line one | grep -c -F -- '--in-place\ --integrate\ \(adopt\ this\ task\ file\;\ land\ it\ on\ main\ when\ it\ is\ done')"
eq "a worktree starts from the local default branch, because nothing pushes the runs that landed" 1 \
   "$(add_line one | grep -c -e "--base $LOCAL ")"
eq "the driver writes no status into the plan" 0 "$(land --dry-run | grep -c 'would set')"
eq "and marks the pane of each run with the handle of its deliverable" 1 \
   "$(land --dry-run | grep -c -x -F '  tmux set-option -p -t Work:age-7-one.\{top-left\} @deliverable age-7-one')"
rm -f "$STUBS/log"
land --only one >/dev/null
eq "a window that workmux opens takes the colour of the story" 1 \
   "$(grep -c -x -F 'tmux set-option -w -t Work:age-7-one.{top-left} @story_colour #8be9fd' "$STUBS/log")"

story_is one:in-progress two:blocked three:ready
eq "a dependent waits until its prerequisite lands" 1 "$(land --dry-run | grep -c '^deliver-story: waiting: two')"
story_is one:merged two:ready three:ready
eq "after the land, the dependent starts from the default branch, not from the branch of its base" "1 1" \
   "$(land --dry-run | grep -c '^deliver-story: launch: two  branch=age-7-two  base=main@') $(add_line two | grep -c -e "--base $LOCAL ")"

printf '%%5|age-7-one\n' > "$STUBS/panes"
printf '✅' > "$STUBS/pane_status"
eq "the window of a landed deliverable closes when its agent is done, found by its pane option" 1 \
   "$(land --dry-run | grep -c '^deliver-story: would close window age-7-one')"
rm -f "$STUBS/panes" "$STUBS/pane_status"

printf '%%5|age-7-one\n%%6|age-7-three\n' > "$STUBS/panes"
printf '✅' > "$STUBS/pane_status"
story_is one:merged two:ready three:merged
eq "--close closes the window of each landed deliverable whose agent is done, and launches nothing" "2 0" \
   "$(land --dry-run --close | grep -c '^deliver-story: would close window ') $(land --dry-run --close | grep -c '^deliver-story: launch:')"
eq "with --only, --close keeps the windows of the other deliverables open" "1 0" \
   "$(land --dry-run --close --only three | grep -c '^deliver-story: would close window age-7-three') $(land --dry-run --close --only three | grep -c 'would close window age-7-one')"
eq "a run with --only still closes the window of each landed deliverable of the plan" 2 \
   "$(land --dry-run --only two | grep -c '^deliver-story: would close window ')"
rm -f "$STUBS/log"
land --close --only three >/dev/null
eq "--close kills the window of the run" 1 "$(grep -c -x 'tmux kill-window -t %6' "$STUBS/log")"
story_is one:merged two:in-progress three:merged
eq "--close names a deliverable that is not merged, and keeps its window" 1 \
   "$(land --dry-run --close --only two | grep -c '^deliver-story: keep: two is in-progress, not merged')"
rm -f "$STUBS/panes"
eq "--close says when a landed deliverable has no window open" 1 \
   "$(land --dry-run --close --only one | grep -c '^deliver-story: close: one has no window open')"
rm -f "$STUBS/pane_status"

prepared team false
printf '[{"deliverables":[{"id":"one","state":"merged","handle":"age-7-one","window":"age-7-one"},{"id":"three","state":"merged","handle":"age-7-three","window":"age-7-three"}]}]' > "$STUBS/story.json"
eq "in team mode, --close with --only closes the window of that merged deliverable alone" "1 0" \
   "$(land --dry-run --close --only one | grep -c '^deliver-story: would close age-7-one: one is merged') $(land --dry-run --close --only one | grep -c 'would close age-7-three')"
prepared trunk false

printf '[{"deliverables":[{"id":"three","state":"scaffolded","worktree":"/work/age-7-three","handle":"age-7-three"}]}]' > "$STUBS/story.json"
printf '/work/age-7-three\n' > "$STUBS/panes"
eq "an empty worktree with an agent in it is skipped, so the run does not get a second agent" 1 \
   "$(land --dry-run --only three | grep -c '^deliver-story: skip: three is being worked on at /work/age-7-three')"
rm -f "$STUBS/panes"
eq "and with no agent in it, the run starts again there" 1 \
   "$(land --dry-run --only three | grep -c '^deliver-story: resume: three has an empty worktree')"

story_is one:ready two:blocked three:ready
git -C "$R6" checkout -q -b someone-else
eq "a main checkout on another branch gives a warning, and the runs still start" "1 2" \
   "$(land --dry-run | grep -c '^deliver-story: warning: the main checkout is on someone-else') $(land --dry-run | grep -c '^deliver-story: launch: ')"
git -C "$R6" checkout -q main

rm -f "$STUBS/log"
prepared trunk false true
land --only one >/dev/null
eq "a launch marks the pane of the run" 1 "$(grep -c -x 'tmux set-option -p -t Work:age-7-one.{top-left} @deliverable age-7-one' "$STUBS/log")"
eq "with a tracked tasks/, decisions.md is excluded from git in this clone" 1 "$(grep -c -x '/tasks/\*\*/decisions.md' "$R6/.git/info/exclude")"

printf '\ndeliver-story driver — the delivery mode\n'

prepared trunk false
rm -f "$STUBS/prepare_args"
land --dry-run --delivery trunk >/dev/null
eq "--delivery reaches clerk prepare, which resolves it with the repo settings" 1 \
   "$(grep -c -x -e 'prepare --request --delivery trunk' "$STUBS/prepare_args")"
eq "a flag of implement is refused, and the message names --delivery" "1 1" \
   "$(land --dry-run --integrate | grep -c 'is a flag of implement; the driver takes --delivery team|trunk') $(land --dry-run --in-place | grep -c 'is a flag of implement')"
printf '{"delivery":"trnuk","delivery_source":"tasks/clerk.json","flags":{"in_place":false},"flag_sources":{}}' > "$STUBS/prepare.json"
eq "a value that is not a mode is refused, with the place that set it" "1 0" \
   "$(land --dry-run | grep -c "delivery 'trnuk' from tasks/clerk.json is not a mode") $(land --dry-run | grep -c '^deliver-story: launch:')"

rm -rf "$STUBS"
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
