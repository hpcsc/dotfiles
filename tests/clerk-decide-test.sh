#!/usr/bin/env bash
# Fixture-repo tests for `clerk decide`. No framework: each case works on a decisions.md in a
# throwaway git repo and asserts on the JSON and on the file.
# Run with: tests/clerk-decide-test.sh
set -uo pipefail
BIN="$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-local/bin"
export PATH="$BIN:$PATH"
PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has()  { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "text containing: $2" "$3" ;; esac; }

R=$(cd "$(mktemp -d)" && pwd -P)
git -C "$R" init -q -b main
git -C "$R" -c user.email=t@t -c user.name=T -c commit.gpgsign=false commit -q --allow-empty -m seed
mkdir -p "$R/tasks/pay" "$R/tasks/completed/old"
decide() { (cd "$R" && "$BIN/clerk" decide "$@"); }
FILE="$R/tasks/pay/decisions.md"

printf 'add — an entry with the next number, from JSON on stdin\n'
OUT=$(decide add pay <<'JSON'
{"kind": "plan", "on": "app/US-001", "message": "Two deliverables with `code` in the text.\nA second line.", "decision": "approved", "why": "The checks passed.", "review": true, "note": "The first path that needs no sign-in."}
JSON
)
eq "the first entry of a story makes the file" "1|$FILE" "$(printf '%s' "$OUT" | jq -r '[.added, .file] | map(tostring) | join("|")')"
has "with a heading that holds the kind, the subject and the time" "## 1. plan · app/US-001 · $(date +%Y-%m-%d)" "$(cat "$FILE")"
has "and the text as it was given" 'Message: Two deliverables with `code` in the text.
A second line.
Decision: approved' "$(cat "$FILE")"
printf '{"kind":"ask","on":"form","message":"m","decision":"d","why":"w","review":false}' | decide add tasks/pay >/dev/null 2>&1
eq "the next entry takes the next number, and the folder names the story too" "1,2" "$(decide list pay | jq -r '[.[].n] | join(",")')"
eq "an entry with no reason is refused" "clerk: decide: the entry has no why" \
   "$(printf '{"kind":"ask","on":"form","message":"m","decision":"d","review":false}' | decide add pay 2>&1)"
eq "and so is a line that reads as the start of another decision" 2 \
   "$(printf '{"kind":"ask","on":"form","message":"m\\n## 9. x","decision":"d","why":"w","review":false}' | decide add pay >/dev/null 2>&1; echo $?)"
eq "and so is text that is not JSON" 2 "$(printf 'approved' | decide add pay >/dev/null 2>&1; echo $?)"
eq "and a story that is not there" 2 "$(printf '{}' | decide add nowhere >/dev/null 2>&1; echo $?)"

printf '\nlist — every decision of the repo, also of an archived story\n'
cat > "$R/tasks/completed/old/decisions.md" <<'MD'
# Summary of the unattended run · 2026-12-03 14:21

**Holds:** none.

---

# Decisions: Old

## 1. plan check · old/US-009 · 2026-12-03
Message: m
Decision: kept
Why: w
Review: yes.
- Look at the address.

## Summary of the unattended run · 2026-12-04 09:00
Nothing to decide here.

## Rename of the type
Decision: accepted
Why: w
Review: yes

## 2. tell · form · 2026-12-04 10:00
Message: m
Decision: sent
Why: w
Review: no
MD
eq "each decision names its story" "old pay" "$(decide list | jq -r '[.[].story_slug] | unique | join(" ")')"
eq "a summary is no decision, and a section in another form is one" "1:plan check:old/US-009 3:decision:Rename of the type 4:tell:form" \
   "$(decide list old | jq -r '[.[] | "\(.id):\(.kind):\(.on)"] | join(" ")')"
eq "review says which ones the user has not seen, with what to look at" "true|- Look at the address.|false" \
   "$(decide list old | jq -r '[.[0].review, .[0].note, .[2].review] | map(tostring) | join("|")')"

printf '\nreviewed — a mark in the file, and nothing else changes\n'
BEFORE=$(cat "$R/tasks/completed/old/decisions.md")
decide reviewed old 1 >/dev/null
eq "the decision is reviewed today" "$(date +%Y-%m-%d)" "$(decide list old | jq -r '.[0].reviewed_at')"
eq "the note does not take the mark in" "- Look at the address." "$(decide list old | jq -r '.[0].note')"
eq "one line is new" "1" "$(diff <(printf '%s\n' "$BEFORE") "$R/tasks/completed/old/decisions.md" | grep -c '^[<>]')"
decide reviewed old 1 >/dev/null
eq "a second mark adds no second line" "1" "$(grep -c '^Reviewed:' "$R/tasks/completed/old/decisions.md")"
decide reviewed old 1 --undo >/dev/null
eq "--undo gives the file back as it was" "$BEFORE" "$(cat "$R/tasks/completed/old/decisions.md")"
eq "a summary cannot be marked" 2 "$(decide reviewed old 2 >/dev/null 2>&1; echo $?)"

rm -rf "$R"
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
