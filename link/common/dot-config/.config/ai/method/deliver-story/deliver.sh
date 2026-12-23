#!/usr/bin/env bash
# deliver-story — the automated form of workmux-new-form, driven by a plan.yaml.
#
# Reads a decompose-to-deliverables delivery plan and, for every deliverable that is ready,
# creates a git worktree + tmux session via `workmux` and launches
# `implement` inside it against that deliverable's task file. Independent deliverables
# fire in parallel (own worktree each); dependent deliverables wait for their
# prerequisites to merge (base: master) or stack on the prerequisite's branch
# (base: <deliverable-id>). Watch progress with `workmux dashboard`.
#
# Usage:
#   deliver.sh [PLAN] [--wave N] [--only id[,id...]] [--wave-size N] [--gears] [--unattended]
#              [--delivery team|trunk] [--mode session|window] [--orchestrator NAME]
#              [--dry-run]
#   deliver.sh [PLAN] --mark
#   deliver.sh [PLAN] --close [--only id[,id...]] [--dry-run]
#
#   PLAN          path to plan.yaml (auto-discovered under tasks/ if a single one exists)
#   --wave N      only fire deliverables in wave N (default: every ready deliverable)
#   --only ids    comma-separated deliverable ids to restrict to
#   --wave-size N launch at most N deliverables this pass; the rest stay pending for the
#                 next run. Default: no cap, which is every ready deliverable at once.
#                 The scarce resource is not review time but how much a reader can hold
#                 at once, and the DAG knows nothing about that.
#   --gears       hold back deliverables the plan marked blast_radius: high rather than
#                 firing them into a pane nobody is watching. Off by default: every
#                 deliverable launches as it always has, with its assessment printed.
#   --unattended  for a run that no person watches: launch every deliverable whatever its
#                 blast_radius (--gears has no effect), turn off each pause of implement,
#                 and start each agent with unattended.yaml, in auto mode, so that no
#                 permission prompt stops it.
#   --delivery    team (the default): each deliverable stays on its branch for a pull
#                 request. trunk: each run lands on the local default branch when it ends,
#                 and nothing is pushed. Resolved as implement resolves its flags: this
#                 option, then "delivery" in tasks/clerk.json, then tasks/.environment.
#                 Each deliverable runs in a worktree of its own. With trunk, a repo that
#                 sets in_place runs each one in the main checkout, one at a time. The
#                 driver passes implement the flags of the mode.
#   --mode        workmux target mode (default: window, falls back to session
#                 when not running inside tmux)
#   --orchestrator NAME
#                 the name that other sessions use to message this session. Each launch
#                 prompt carries it, so a deliverable can report to the orchestrator.
#   --dry-run     print the workmux commands and status changes without running them
#   --mark        only mark this tmux pane as the orchestrator of the plan, and exit.
#                 Every run that is not a dry run marks it too. tmux-deliverables reads
#                 the mark to show the orchestrator of each story. A window that
#                 orchestrates one plan is named <prefix>-orchestrator. The prefix is
#                 the ticket, else the story ID in story_id, else the story slug.
#   --close       only close the window of each merged deliverable whose agent is done,
#                 and exit. With --only, close the windows of those deliverables alone,
#                 and say why one stays open. The orchestrator runs it after the check of
#                 a land passes. A run without --close closes the same windows before it
#                 launches.
#
# The plan's certainty and blast_radius are reported on every launch line regardless of
# --gears. The flag decides whether the driver acts on them, never whether they are
# visible — a wave whose riskiest deliverable is only identifiable by reading plan.yaml
# is one where nobody will identify it.
#
# Ready = status pending AND either (base is the default branch and every
# depends_on deliverable is merged) OR (base is a sibling deliverable whose run finished:
# `clerk story` reads its task record as archived, or reports it merged). With trunk
# delivery, every base counts as the default branch, because a finished run deletes its branch.
# A ready deliverable is launched and its status set to running. Before launching,
# running/in-review deliverables that `clerk story` reports as merged are advanced to
# merged, so the next wave unlocks, and the window of each merged deliverable is closed.
#
# Each deliverable gets a single agent pane. The shared workmux config asks for an
# agent pane plus a shell pane below it; the extra pane is collapsed here rather
# than in that config, which every other workmux entry point still relies on.
set -euo pipefail

die() { printf 'deliver-story: %s\n' "$1" >&2; exit 1; }
say() { printf 'deliver-story: %s\n' "$1"; }

MODE=window
WAVE=""
ONLY=""
WAVE_SIZE=""
GEARS=0
DRY=0
MARK=0
CLOSE=0
ORCHESTRATOR=""
UNATTENDED=0
PLAN=""
DELIVERY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --delivery)  DELIVERY="${2:?--delivery takes team or trunk}"; shift 2 ;;
    --delivery=*) DELIVERY="${1#--delivery=}"; shift ;;
    --in-place|--worktree|--integrate|--no-integrate)
      die "$1 is a flag of implement; the driver takes --delivery team|trunk, and reads in_place from the repo settings" ;;
    --wave)      WAVE="$2"; shift 2 ;;
    --only)      ONLY="$2"; shift 2 ;;
    --wave-size) WAVE_SIZE="$2"; shift 2 ;;
    --gears)     GEARS=1; shift ;;
    --no-gears)  GEARS=0; shift ;;
    --unattended) UNATTENDED=1; shift ;;
    --mode)      MODE="$2"; shift 2 ;;
    --orchestrator) ORCHESTRATOR="$2"; shift 2 ;;
    --dry-run)   DRY=1; shift ;;
    --mark)      MARK=1; shift ;;
    --close)     CLOSE=1; shift ;;
    -h|--help)   sed -n '2,59p' "$0"; exit 0 ;;
    --*)         die "unknown option: $1" ;;
    *)           PLAN="$1"; shift ;;
  esac
done

if [ "$UNATTENDED" -eq 1 ]; then
  # A held deliverable waits for a person to run it, and an unattended run has none.
  GEARS=0
fi

# Which harness is running this driver decides the agent command and its auto-mode flag.
# opencode exports these markers; claude exports neither, so claude is the default.
case "${AI_AGENT:-}:${OPENCODE:-}" in
  opencode:*|*:1|opencode:1) HARNESS=opencode ;;
  *)                          HARNESS=claude ;;
esac
case "$HARNESS" in
  opencode) AGENT_NAME=opencode; AGENT_BIN=opencode; AGENT_CMD="opencode";        AGENT_CMD_AUTO="opencode --auto";         AGENT_AUTO_ARGS="--auto" ;;
  *)        AGENT_NAME=claude;   AGENT_BIN=claude;   AGENT_CMD="claude";          AGENT_CMD_AUTO="claude --permission-mode auto"; AGENT_AUTO_ARGS="--permission-mode auto" ;;
esac
# The worktree-path launch hands the agent to workmux as a name (`--agent`), and workmux
# resolves a built-in name to its executable with no flags. An unattended run needs the
# auto-mode flag on the command, so the driver generates a per-run config whose `panes`
# command is the binary plus that flag — the one workmux mechanism that carries inline flags
# through to the launched process. Resolve the absolute binary when this harness is present;
# fall back to the bare name otherwise, so a dry run does not demand the other harness.
AGENT_BIN_ABS="$(command -v "$AGENT_BIN" 2>/dev/null || true)"
[ -n "$AGENT_BIN_ABS" ] || AGENT_BIN_ABS="$AGENT_BIN"

# An unattended run launches each worktree agent with the auto-mode flag on its command.
# workmux resolves a `--agent` name to a bare executable, and its `agents:` map is
# global-only, so neither carries a flag. A `panes:` override in a config is the one
# mechanism that carries the command and its flags through verbatim to the launched
# process. Generate that config per run into the driver's own directory.
if [ "$UNATTENDED" -eq 1 ]; then
  AUTO_CONFIG="$(cd "$(dirname "$0")" && pwd)/unattended-auto.yaml"
  {
    printf 'panes:\n'
    printf '  - command: %s %s\n' "$AGENT_BIN_ABS" "$AGENT_AUTO_ARGS"
    printf '    focus: true\n'
  } > "$AUTO_CONFIG"
fi

case "$WAVE_SIZE" in
  ''|*[!0-9]*) [ -z "$WAVE_SIZE" ] || die "--wave-size takes a number, got '$WAVE_SIZE'" ;;
  0) die "--wave-size 0 would launch nothing; omit it for no cap" ;;
esac

command -v workmux >/dev/null 2>&1 || die "workmux not found on PATH"
command -v yq      >/dev/null 2>&1 || die "yq not found on PATH"
command -v git     >/dev/null 2>&1 || die "git not found on PATH"

# Window mode puts each deliverable in a window of the session this runs from, so it
# needs a session to attach to. Resolve it from tmux rather than passing
# --parent-session, which workmux lowercases (a capitalised "Work" would spawn a
# detached "work" holder session).
PARENT=""
if [ "$MODE" = "window" ]; then
  PARENT=$(tmux display-message -p '#{session_name}' 2>/dev/null || true)
  if [ -z "$PARENT" ]; then
    say "not inside tmux — falling back to --mode session"
    MODE=session
  fi
fi

# Locate the plan: explicit arg, else the single tasks/**/plan.yaml under cwd.
if [ -z "$PLAN" ]; then
  count=0; found=""
  while IFS= read -r f; do found="$f"; count=$((count + 1)); done \
    < <(find tasks -name plan.yaml 2>/dev/null)
  [ "$count" -eq 1 ] || die "specify the plan.yaml path (found $count under tasks/)"
  PLAN="$found"
fi
[ -f "$PLAN" ] || die "plan not found: $PLAN"
PLAN_ABS="$(cd "$(dirname "$PLAN")" && pwd -P)/$(basename "$PLAN")"

# @orchestrates holds the absolute paths of the plans that this pane drives, separated by
# colons. A list, because /deliver-feature drives several stories from one session.
mark_orchestrator() {
  [ -n "${TMUX_PANE:-}" ] || return 0
  local have
  have=$(tmux show-options -pqv -t "$TMUX_PANE" @orchestrates 2>/dev/null || true)
  case ":$have:" in *":$PLAN_ABS:"*) return 0 ;; esac
  tmux set-option -p -t "$TMUX_PANE" @orchestrates "${have:+$have:}$PLAN_ABS" 2>/dev/null || true
}

# Cyan, orange, pink, green and yellow of the Dracula theme. Its red looks like a failure,
# and its purple is hard to tell from its pink.
STORY_COLOURS="#8be9fd #ffb86c #ff79c6 #50fa7b #f1fa8c"

story_colour() {
  local windows c
  windows=$(tmux list-windows -a -F '#{@story}|#{@story_colour}' 2>/dev/null || true)
  c=$(printf '%s\n' "$windows" | awk -F'|' -v s="$PLAN_ABS" '$1 == s && $2 != "" {print $2; exit}')
  if [ -z "$c" ]; then
    for c in $STORY_COLOURS; do
      printf '%s\n' "$windows" | awk -F'|' -v c="$c" '$2 == c {used = 1} END {exit used}' && break
    done
  fi
  printf '%s' "$c"
}

colour_window() {  # target
  local colour
  colour=$(story_colour)
  tmux set-option -w -t "$1" @story "$PLAN_ABS" 2>/dev/null &&
    tmux set-option -w -t "$1" @story_colour "$colour" 2>/dev/null || true
}

uncolour_window() {  # target
  tmux set-option -wu -t "$1" @story 2>/dev/null || true
  tmux set-option -wu -t "$1" @story_colour 2>/dev/null || true
}

prefix_of() {
  yq -r '[.ticket, (.story_id // "" | sub(".*/"; "")), .story_slug] | map(select(. != null and . != "")) | (.[0] // "") | downcase' "$1" 2>/dev/null
}

# A window that orchestrates one plan takes the name <prefix>-orchestrator, beside the
# windows of its deliverables. workmux finds the window of a worktree by its name, so a
# window in a worktree keeps its name.
name_orchestrator_window() {
  [ -n "${TMUX_PANE:-}" ] || return 0
  [ "$(git rev-parse --absolute-git-dir 2>/dev/null)" = "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ] || return 0
  local plans prefix
  plans=$(tmux show-options -pqv -t "$TMUX_PANE" @orchestrates 2>/dev/null || true)
  case "$plans" in
    "") ;;
    *:*)
      # Several stories now, so the name of one is wrong for the window.
      case "$(tmux display-message -p -t "$TMUX_PANE" '#{window_name}' 2>/dev/null)" in
        *-orchestrator)
          tmux set-option -w -t "$TMUX_PANE" automatic-rename on 2>/dev/null || true
          uncolour_window "$TMUX_PANE" ;;
      esac ;;
    *)
      prefix=$(prefix_of "$plans")
      [ -z "$prefix" ] || tmux rename-window -t "$TMUX_PANE" "$prefix-orchestrator" 2>/dev/null || true
      colour_window "$TMUX_PANE" ;;
  esac
}

if [ "$MARK" -eq 1 ]; then
  mark_orchestrator
  name_orchestrator_window
  exit 0
fi
if [ "$DRY" -eq 0 ]; then
  mark_orchestrator
  name_orchestrator_window
fi

MAIN_ROOT=$(git rev-parse --show-toplevel) || die "not in a git repo"
STORY_SLUG=$(yq -r '.story_slug // ""' "$PLAN")
[ -n "$STORY_SLUG" ] || die "plan has no story_slug: $PLAN"
PREFIX=$(prefix_of "$PLAN")

# Default branch: origin/HEAD, then a local main/master.
DEFAULT=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || true)
[ -n "$DEFAULT" ] || DEFAULT=$(git branch --list main master | head -1 | tr -d ' *')
[ -n "$DEFAULT" ] || DEFAULT=master
git fetch --quiet origin "$DEFAULT" 2>/dev/null || true

PREPARE=""
if command -v clerk >/dev/null 2>&1; then
  PREPARE=$(clerk prepare --request "${DELIVERY:+--delivery $DELIVERY}" 2>/dev/null) || PREPARE=""
fi
prepared() { jq -r "$1 | select(. != null) | tostring" <<<"$PREPARE" 2>/dev/null || true; }
REQUESTED=$DELIVERY
DELIVERY=$(prepared .delivery)
DELIVERY_SOURCE=$(prepared .delivery_source)
if [ -z "$DELIVERY" ]; then
  [ -z "$REQUESTED" ] || die "--delivery needs clerk prepare to resolve it, and it gave no answer"
  DELIVERY=team
  DELIVERY_SOURCE=default
fi
TRUNK=0
IN_PLACE=0
MAIN_CHECKOUT=$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd -P)
case "$DELIVERY" in
  trunk)
    TRUNK=1
    if [ "$(prepared .flags.in_place)" = true ]; then
      IN_PLACE=1
      say "delivery: trunk from $DELIVERY_SOURCE, with in_place from $(prepared .flag_sources.in_place): each deliverable runs in the main checkout, one at a time, and lands on $DEFAULT when its run ends. Each run gets /implement --in-place --integrate"
    else
      say "delivery: trunk from $DELIVERY_SOURCE: each deliverable runs in a worktree of its own and lands on $DEFAULT when its run ends. Each run gets /implement --in-place --integrate"
      main_branch=$(git -C "$MAIN_CHECKOUT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
      [ "$main_branch" = "$DEFAULT" ] ||
        say "warning: the main checkout is on ${main_branch:-a detached HEAD}, and each run lands on $DEFAULT there — the land step holds each run until the main checkout is back on $DEFAULT"
    fi ;;
  team)
    say "delivery: team from $DELIVERY_SOURCE: each deliverable runs in a worktree of its own and stays on its branch for a pull request. Each run gets /implement --in-place --no-integrate"
    [ "$(prepared .flags.in_place)" != true ] ||
      say "in_place from $(prepared .flag_sources.in_place) changes nothing in team delivery, so each deliverable still runs in a worktree of its own" ;;
  *)
    die "delivery '$DELIVERY' from $DELIVERY_SOURCE is not a mode; the modes are team and trunk" ;;
esac

if [ "$IN_PLACE" -eq 1 ]; then
  [ "$(cd "$MAIN_ROOT" && pwd -P)" = "$MAIN_CHECKOUT" ] ||
    die "with in_place, trunk delivery runs each deliverable in the main checkout; run the driver there, not in a worktree"
  PARENT=${PARENT:-$(tmux display-message -p '#{session_name}' 2>/dev/null || true)}
  [ -n "$PARENT" ] || [ "$DRY" -eq 1 ] || die "with in_place, trunk delivery opens each run in a tmux window; run the driver inside tmux"
fi
if [ "$TRUNK" -eq 1 ]; then
  # A run does not start or land with uncommitted changes, and the orchestrator writes this
  # file in the main checkout, where each run lands.
  if [ "$(prepared .tasks_tracked)" = true ]; then
    exclude="$(git rev-parse --path-format=absolute --git-common-dir)/info/exclude"
    if ! grep -qxF '/tasks/**/decisions.md' "$exclude" 2>/dev/null; then
      if [ "$DRY" -eq 1 ]; then
        say "would add /tasks/**/decisions.md to $exclude"
      else
        mkdir -p "$(dirname "$exclude")"
        printf '/tasks/**/decisions.md\n' >> "$exclude"
        say "exclude: /tasks/**/decisions.md in $exclude, so that decisions.md leaves the checkout clean"
      fi
    fi
  fi
fi

status_of() { yq -r ".deliverables[] | select(.id==\"$1\") | .status" "$PLAN"; }
branch_of() { yq -r ".deliverables[] | select(.id==\"$1\") | .branch" "$PLAN"; }
is_deliverable()  { yq -e ".deliverables[] | select(.id==\"$1\")" "$PLAN" >/dev/null 2>&1; }
# With trunk delivery, the plan can be a tracked file in the main checkout, and a write to it
# stops a run in that checkout and leaves the checkout of each land dirty. `clerk story` gives the
# state without it.
set_status() {
  [ "$TRUNK" -eq 0 ] || return 0
  if [ "$DRY" -eq 1 ]; then say "would set $1 -> $2"; return; fi
  yq -i "(.deliverables[] | select(.id==\"$1\").status) = \"$2\"" "$PLAN"
}

# The plan's `status` is a latch this script sets; it is not evidence. A run started by
# hand, or one whose worktree took a different branch name than the plan chose, leaves
# the latch on `pending` while the work is well under way — and launching then scaffolds
# a second worktree for a deliverable someone is already building. `clerk story` derives
# state from the sidecar, the branch, the worktree list and the PR, so ask it before firing.
CLERK_STATE=""
if command -v clerk >/dev/null 2>&1; then
  CLERK_STATE=$(clerk story "$PLAN" --no-fetch 2>/dev/null |
    jq -r '.[0].deliverables[]? | [.id, .state, (.worktree // .branch_alias // ""), (.evidence // ""), .handle, (.window // ""), (.archived // false | tostring)] | join("|")' 2>/dev/null) || CLERK_STATE=""
fi
clerk_field_of() { printf '%s\n' "$CLERK_STATE" | awk -F'|' -v i="$1" -v f="$2" '$1 == i {print $f; exit}'; }
clerk_state_of()  { clerk_field_of "$1" 2; }
clerk_where_of()  { clerk_field_of "$1" 3; }
clerk_handle_of() { clerk_field_of "$1" 5; }
clerk_archived_of() { clerk_field_of "$1" 7; }

in_only() {
  [ -z "$ONLY" ] && return 0
  local x
  for x in $(printf '%s' "$ONLY" | tr ',' ' '); do
    [ "$x" = "$1" ] && return 0
  done
  return 1
}

closable() {  # id state
  [ "$2" = merged ] && { [ "$CLOSE" -eq 0 ] || in_only "$1"; }
}

# Reconcile: advance running/in-review deliverables whose work is now in the default
# branch to merged, so dependents unlock. `clerk story` answers first, because it also
# reads the PR: a squash of several commits never matches by patch id.
#
# `--is-ancestor` asks whether the branch TIP is in the default branch's history, which
# is false for every rebase- or squash-merged branch: the work landed under new SHAs and
# the branch still points at the originals. A whole wave stays "running" forever and the
# next wave never fires. `git cherry` compares patch ids instead, marking `+` only for
# commits with no counterpart upstream — none of those means everything here has landed,
# however it got there.
while [ "$CLOSE" -eq 0 ] && IFS='|' read -r id branch status; do
  case "$status" in running|in-review) ;; *) continue ;; esac
  if [ "$(clerk_state_of "$id")" = merged ]; then
    say "reconcile: $id merged into $DEFAULT ($(clerk_field_of "$id" 4))"
    set_status "$id" merged
    continue
  fi
  git rev-parse --verify --quiet "$branch" >/dev/null 2>&1 || continue
  # A branch that has committed nothing yet has no patches to be missing, so it would
  # reconcile to merged while the deliverable is still being worked on.
  [ -n "$(git rev-list -n1 "origin/$DEFAULT..$branch" 2>/dev/null)" ] || continue
  if ! git cherry "origin/$DEFAULT" "$branch" 2>/dev/null | grep -q '^+'; then
    say "reconcile: $id merged into $DEFAULT (every commit patch-present)"
    set_status "$id" merged
  fi
done < <(yq -r '.deliverables[] | [.id, .branch, .status] | join("|")' "$PLAN")

if [ "$CLOSE" -eq 1 ]; then
  for id in $(printf '%s' "$ONLY" | tr ',' ' '); do
    state=$(clerk_state_of "$id")
    [ "$state" = merged ] || say "keep: $id is ${state:-unknown to clerk}, not merged"
  done
fi

# `workmux close` keeps the worktree and the branch; only the window goes.
while IFS='|' read -r id state _ _ handle window _; do
  closable "$id" "$state" && [ -n "$window" ] || continue
  busy=$(workmux status --json "$handle" </dev/null 2>/dev/null |
    jq -r '[.[] | select(.status == "working" or .status == "waiting")] | length' 2>/dev/null)
  if [ "$busy" != 0 ]; then
    say "keep: $id is merged, but an agent in $window is busy, or workmux could not say"
  elif [ "$DRY" -eq 1 ]; then
    say "would close $window: $id is merged"
    printf '  workmux close %q\n' "$handle"
  elif workmux close "$handle" </dev/null >/dev/null 2>&1; then
    say "close: $window, because $id is merged"
  else
    say "close: $id is merged, but workmux could not close $window"
  fi
done <<<"$CLERK_STATE"

# A deliverable's base commit: a sibling deliverable id -> that branch's tip (stacked);
# otherwise the default/remote branch tip. With trunk delivery, the local default branch,
# because the runs land there and nothing pushes it.
base_commit() {
  local base="$1"
  if [ "$TRUNK" -eq 1 ]; then
    git rev-parse --verify "refs/heads/$DEFAULT^{commit}"
  elif is_deliverable "$base"; then
    git rev-parse --verify "$(branch_of "$base")^{commit}"
  else
    git rev-parse --verify "origin/$base^{commit}" 2>/dev/null \
      || git rev-parse --verify "$base^{commit}"
  fi
}

# Ready to launch now?
ready() {
  local base="$1" deps="$2"
  if [ "$TRUNK" -eq 0 ] && is_deliverable "$base"; then
    # stacked: the prerequisite's run must have finished. Its first commit is not enough: a
    # branch taken from it leaves out the tasks that it has not built yet, and the audit can
    # still rewrite its commits under the dependent. `clerk land` archives the task record
    # after the audit, at the end of the run, so an archived record is a finished run.
    git rev-parse --verify --quiet "$(branch_of "$base")" >/dev/null 2>&1 || return 1
    [ "$(clerk_archived_of "$base")" = true ] || [ "$(clerk_state_of "$base")" = merged ]
    return
  fi
  # off the default branch: ready once every dependency has merged
  [ -z "$deps" ] && return 0
  local d
  for d in $(printf '%s' "$deps" | tr ',' ' '); do
    [ "$(status_of "$d")" = "merged" ] || [ "$(clerk_state_of "$d")" = merged ] || return 1
  done
  return 0
}

launched=0
waiting=0
chosen=0
deferred=0
held=""
launched_handles=""

# Whether anything is still sitting in that worktree. clerk answers what the WORK looks
# like — commits, ticked tasks, a branch — and cannot answer whether a process is alive,
# which is not a fact about the repository. Without asking, a run that died after three of
# seven tasks looks exactly like one still working through task four, and gets skipped
# forever. A pane's cwd drifts into subdirectories as a run works, so match those too.
agent_running_in() {
  local wt="$1"
  [ -n "$wt" ] || return 1
  tmux list-panes -a -F '#{pane_current_path}' 2>/dev/null |
    awk -v w="$wt" '$0 == w || index($0, w "/") == 1 { found = 1 } END { exit !found }'
}

# A run in the main checkout sits beside the orchestrator, and the land of a run in a
# worktree removes that worktree, so the path of a pane cannot name either run.
run_pane_of() {
  tmux list-panes -a -F '#{pane_id}|#{@deliverable}' 2>/dev/null | awk -F'|' -v h="$1" '$2 == h { print $1; exit }' || true
}
CURRENT_BRANCH=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)

if [ "$TRUNK" -eq 1 ]; then
  while IFS='|' read -r id state _ _ handle _ _; do
    closable "$id" "$state" || continue
    pane=$(run_pane_of "$handle")
    if [ -z "$pane" ]; then
      [ "$CLOSE" -eq 0 ] || say "close: $id has no window open"
      continue
    fi
    if [ "$(tmux show-options -pqv -t "$pane" @workmux_pane_status 2>/dev/null)" != "✅" ]; then
      say "keep: $id is merged, but the agent in window $handle is busy, or tmux could not say"
    elif [ "$DRY" -eq 1 ]; then
      say "would close window $handle: $id is merged"
    elif tmux kill-window -t "$pane" 2>/dev/null; then
      say "close: window $handle, because $id is merged"
    fi
  done <<<"$CLERK_STATE"
fi
[ "$CLOSE" -eq 0 ] || exit 0

while IFS='|' read -r id branch base wave deps tasks status certainty blast; do
  [ "$status" = "pending" ] || continue
  in_only "$id" || continue
  [ -n "$WAVE" ] && [ "$wave" != "$WAVE" ] && continue

  cs=$(clerk_state_of "$id")
  handle=$(clerk_handle_of "$id")
  [ -n "$handle" ] || handle="$PREFIX-$id"
  resume=""
  case "$IN_PLACE:$cs" in
    *:awaiting-merge|*:merged)
      where=$(clerk_where_of "$id")
      say "skip: $id is already $cs${where:+ at $where} — the plan still says pending, clerk is right"
      continue ;;
    1:in-progress|1:scaffolded)
      if [ -n "$(run_pane_of "$handle")" ]; then
        say "skip: $id is being worked on in window $handle"
        continue
      fi
      say "resume: $id stopped partway with nothing running — restarting the run in the main checkout"
      ;;
    0:in-progress)
      where=$(clerk_where_of "$id")
      if [ -z "$where" ]; then
        say "skip: $id has commits but no worktree to resume in — check out its branch yourself"
        continue
      fi
      if agent_running_in "$where"; then
        say "skip: $id is being worked on at $where — the plan still says pending, clerk is right"
        continue
      fi
      # Resuming is safe because the run reads its own sidecar: `clerk status` hands back the
      # first unblocked task that is not already done, so the same prompt continues from
      # where it stopped instead of rebuilding what landed. A tree left dirty mid-task
      # stops it again on arrival, which is the report you want rather than a run that
      # builds on top of someone else's half-finished edit.
      resume="$where"
      say "resume: $id stopped partway at $where with nothing running — restarting the run there"
      ;;
    0:scaffolded)
      # A worktree standing at its base with no commits is a launch that died before doing
      # anything. Its worktree is fine — right branch, right base, clean — so open it and
      # start the run inside it. Creating a second one would strand this one, and skipping
      # it outright leaves a deliverable nothing can ever pick up.
      resume=$(clerk_where_of "$id")
      if agent_running_in "$resume"; then
        say "skip: $id is being worked on at $resume — its run has not committed yet"
        continue
      fi
      say "resume: $id has an empty worktree at $resume — starting the run in it"
      ;;
  esac

  if ! ready "$base" "$deps"; then
    say "waiting: $id (base=$base deps=[${deps}] not satisfied)"
    waiting=$((waiting + 1))
    continue
  fi

  # The plan assessed how sure it is of the method and what being wrong would cost. Both
  # are printed on every launch line below; only --gears makes the driver act on one.
  #
  # High blast radius is held rather than merely flagged because of what a launch is: an
  # unattended run in a background pane, finishing hours later into a pull request. That
  # is the right shape for work whose failure is a bad diff and the wrong one for work
  # whose failure is a permission check that now passes for everyone. Held, not skipped —
  # the deliverable stays pending and the operator runs it in front of themselves.
  if [ "$GEARS" -eq 1 ] && [ "$blast" = "high" ]; then
    say "hold: $id is blast_radius=high — not firing it unattended (--gears). Run it yourself: --only $id --no-gears"
    held="$held $id"
    continue
  fi

  # A cap on how many land in one pass, because the DAG decides what CAN run in parallel
  # and nothing decides how much a person can read. Deferred deliverables stay pending and
  # are picked up by the next run, exactly like ones whose dependencies had not merged.
  if [ -n "$WAVE_SIZE" ] && [ "$chosen" -ge "$WAVE_SIZE" ]; then
    say "defer: $id is ready but the wave is capped at $WAVE_SIZE — re-run to deliver it"
    deferred=$((deferred + 1))
    continue
  fi

  tasks_abs="$MAIN_ROOT/$tasks"
  [ -f "$tasks_abs" ] || die "deliverable $id: task file missing: $tasks_abs"

  if [ "$IN_PLACE" -eq 1 ]; then
    if [ "$chosen" -ge 1 ]; then
      say "defer: $id is ready, but in the main checkout the driver runs one deliverable at a time"
      deferred=$((deferred + 1))
      continue
    fi
    if [ "$CURRENT_BRANCH" != "$DEFAULT" ] && [ "$CURRENT_BRANCH" != "$branch" ]; then
      say "blocked: the main checkout is on ${CURRENT_BRANCH:-a detached HEAD}, not $DEFAULT — the driver starts $id when it is back on $DEFAULT"
      waiting=$((waiting + 1))
      break
    fi
    if [ "$CURRENT_BRANCH" = "$DEFAULT" ] && [ -n "$(git status --porcelain)" ]; then
      say "blocked: the main checkout has uncommitted changes — commit the plan, or put the changes away, then run this again"
      waiting=$((waiting + 1))
      break
    fi
    switch_args=""
    if [ "$CURRENT_BRANCH" = "$DEFAULT" ]; then
      if git rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
        switch_args="$branch"
      else
        switch_args="-c $branch"
      fi
    fi
    flags="--in-place --integrate"
    agent="$AGENT_CMD"
    if [ "$UNATTENDED" -eq 1 ]; then
      flags="$flags --no-gears"
      agent="$AGENT_CMD_AUTO"
    fi
    prompt="/implement $tasks_abs $flags (adopt this task file; land it on $DEFAULT when it is done${ORCHESTRATOR:+; orchestrator: $ORCHESTRATOR})"
    window_command="$agent $(printf '%q' "$prompt")"

    chosen=$((chosen + 1))
    say "launch: $id  branch=$branch  base=$DEFAULT  window=$handle  certainty=$certainty  blast=$blast"
    if [ "$DRY" -eq 1 ]; then
      [ -z "$switch_args" ] || printf '  git switch -q %s\n' "$switch_args"
      printf '  tmux new-window -d -t %q -c %q -n %q %q\n' "$PARENT:" "$MAIN_ROOT" "$handle" "$window_command"
      launched_handles="$launched_handles $handle"
      continue
    fi
    # shellcheck disable=SC2086 # switch_args is "-c <branch>" or "<branch>"
    if [ -n "$switch_args" ] && ! git switch -q $switch_args; then
      say "git switch failed for $id — left pending"
      continue
    fi
    CURRENT_BRANCH=$branch
    if pane=$(tmux new-window -d -t "$PARENT:" -c "$MAIN_ROOT" -n "$handle" -P -F '#{pane_id}' "$window_command" </dev/null); then
      tmux set-option -p -t "$pane" @deliverable "$handle"
      colour_window "$pane"
      launched=$((launched + 1))
      launched_handles="$launched_handles $handle"
    else
      say "tmux new-window failed for $id — the main checkout is on $branch with nothing running; run this again"
    fi
    continue
  fi

  bc=$(base_commit "$base") || die "deliverable $id: cannot resolve base '$base'"
  # --in-place because workmux already made the worktree and started this agent inside it;
  # without it the run would scaffold a second one for work it is already standing in.
  # No --review-plan: a wave fires many of these at once and nobody is reading the panes,
  # so each one builds against the breakdown it was handed rather than holding a plan up.
  # The integrate flag in the prompt, because the run resolves it again and its request comes
  # first. `clerk land` honours what the run resolves, so a request without the flag can
  # land a branch that the driver left for review, or leave one that the driver lands.
  # The orchestrator's name because a session is named after its folder, and the main
  # checkout often holds several sessions: a deliverable that searched for it could pick
  # the wrong one.
  if [ "$TRUNK" -eq 1 ]; then
    flags="--in-place --integrate"
    end="land it on $DEFAULT when it is done"
  else
    flags="--in-place --no-integrate"
    end="leave the branch for review"
  fi
  # Unattended, the gears pause off as a flag: a repo setting can turn it on, and a pause
  # waits for a reader that an unattended run does not have.
  if [ "$UNATTENDED" -eq 1 ]; then
    flags="$flags --no-gears"
  fi
  prompt="/implement $tasks_abs $flags (adopt this task file; $end${ORCHESTRATOR:+; orchestrator: $ORCHESTRATOR})"

  # The agent pane workmux focuses; killing every other pane in that window
  # leaves the deliverable with a single pane. In window mode the deliverable is a window of
  # the session this runs from; in session mode it is its own session.
  if [ "$MODE" = "window" ]; then
    pane_target="$PARENT:$handle.{top-left}"
  else
    pane_target="$handle:.{top-left}"
  fi

  chosen=$((chosen + 1))
  [ "$TRUNK" -eq 0 ] || base=$DEFAULT
  say "launch: $id  branch=$branch  base=$base@${bc%${bc#??????????}}  handle=$handle  certainty=$certainty  blast=$blast"
  # `open` for a worktree that already exists, `add` for one that does not. `add` on an
  # existing worktree would make a second, and `open` on a missing one has nothing to open.
  if [ -n "$resume" ]; then
    set -- open "$(basename -- "$resume")" --prompt "$prompt"
  else
    set -- add "$branch" --name "$handle" --base "$bc" --mode "$MODE" --background --agent "$AGENT_NAME" --prompt "$prompt"
  fi
  if [ "$UNATTENDED" -eq 1 ]; then
    set -- "$@" --config "$AUTO_CONFIG"
  fi

  if [ "$DRY" -eq 1 ]; then
    printf '  workmux'; printf ' %q' "$@"; printf '\n'
    printf '  tmux kill-pane -a -t %q\n' "$pane_target"
    [ "$TRUNK" -eq 0 ] || printf '  tmux set-option -p -t %q @deliverable %q\n' "$pane_target" "$handle"
    set_status "$id" running
    launched_handles="$launched_handles $handle"
  else
    # stdin is the deliverable-list pipe feeding this loop; workmux reads a non-tty stdin as a
    # worktree list and then rejects --name as multi-worktree generation.
    if workmux "$@" </dev/null; then
      tmux kill-pane -a -t "$pane_target" 2>/dev/null || true
      [ "$TRUNK" -eq 0 ] || tmux set-option -p -t "$pane_target" @deliverable "$handle" 2>/dev/null || true
      colour_window "$pane_target"
      set_status "$id" running
      launched=$((launched + 1))
      launched_handles="$launched_handles $handle"
    else
      say "workmux add failed for $id — left pending"
    fi
  fi
done < <(yq -r '.deliverables[] | [.id, .branch, .base, (.wave | tostring), (.depends_on | join(",")), .tasks, .status, (.certainty // "unassessed"), (.blast_radius // "unassessed")] | join("|")' "$PLAN")

if [ "$TRUNK" -eq 1 ]; then
  say "done: $launched launched, $waiting waiting. Each run lands on $DEFAULT when it ends; nothing is pushed"
  if [ "$deferred" -gt 0 ] && [ "$IN_PLACE" -eq 1 ]; then
    say "$deferred deferred, because in the main checkout the driver runs one deliverable at a time — run this again after the run lands"
  elif [ "$deferred" -gt 0 ]; then
    say "$deferred deferred by --wave-size $WAVE_SIZE — run this again after a run lands"
  fi
else
  say "done: $launched launched, $waiting waiting. Watch with: workmux dashboard"
  if [ "$deferred" -gt 0 ]; then
    say "$deferred deferred by --wave-size $WAVE_SIZE — re-run this to deliver them"
  fi
fi
if [ -n "$held" ]; then
  say "held back as blast_radius=high:$held"
  say "  each needs a run you are watching — see the deliver-story skill's by-hand path"
fi

# Run in the background so the dispatcher is woken instead of polling. This is an
# early wake, not a completion signal: workmux reports "done" whenever the agent
# goes idle, which happens between turns, while a workflow of its own runs, and
# after a crash that committed nothing. Verify commits and the task file's
# checkboxes on wake before calling a deliverable deliverable.
if [ -n "$launched_handles" ] && [ "$TRUNK" -eq 1 ]; then
  say "watch window$launched_handles with the loop in the Trunk delivery section of the deliver-story skill"
elif [ -n "$launched_handles" ]; then
  say "wake when a deliverable goes idle (run in the background, then verify):"
  printf '  workmux wait%s --any --status done --timeout 5400\n' "$launched_handles"
fi
