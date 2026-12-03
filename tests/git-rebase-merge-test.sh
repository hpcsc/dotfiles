#!/usr/bin/env bash
set -uo pipefail

BIN="$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-local/bin"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
export PATH="$BIN:$PATH"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

commit()   { printf '%s\n' "$2" >> "$1/$3" && git -C "$1" add "$3" && git -C "$1" commit -qm "$2"; }
branches() { git -C "$1" branch --format='%(refname:short)' | paste -sd' ' -; }
run()      { (cd "$1" && git rebase-merge) >/dev/null 2>&1; echo $?; }

printf '\ngit rebase-merge\n'

eq "-h prints the usage" "usage: git rebase-merge" "$(git rebase-merge -h | head -1)"

git init -q --bare -b main "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/one" 2>/dev/null
commit "$WORK/one" base a.txt
git -C "$WORK/one" push -q origin main
git -C "$WORK/one" remote set-head origin -a >/dev/null

git -C "$WORK/one" switch -qc feature
commit "$WORK/one" "feature work" f.txt
git -C "$WORK/one" switch -q main
commit "$WORK/one" "main work" m.txt
git -C "$WORK/one" switch -q feature
eq "a branch is rebased, merged and deleted" "0" "$(run "$WORK/one")"
eq "the default branch is checked out after the merge" "main" "$(git -C "$WORK/one" branch --show-current)"
eq "the history of the default branch is linear" "feature work|main work|base" "$(git -C "$WORK/one" log --format=%s | paste -sd'|' -)"
eq "only the default branch is left" "main" "$(branches "$WORK/one")"

git -C "$WORK/one" switch -qc pushed
commit "$WORK/one" "pushed work" p.txt
git -C "$WORK/one" push -q -u origin pushed 2>/dev/null
git -C "$WORK/one" switch -q main
commit "$WORK/one" "more main work" n.txt
git -C "$WORK/one" switch -q pushed
eq "a branch that was pushed before the rebase is deleted too" "0|main" "$(run "$WORK/one")|$(branches "$WORK/one")"

eq "it refuses to run on the default branch" "1" "$(run "$WORK/one")"

git init -q -b main "$WORK/two"
commit "$WORK/two" base a.txt
git -C "$WORK/two" switch -qc topic
commit "$WORK/two" "topic work" t.txt
eq "without origin/HEAD it uses main" "0|main" "$(run "$WORK/two")|$(branches "$WORK/two")"

git init -q -b master "$WORK/three"
commit "$WORK/three" base a.txt
git -C "$WORK/three" switch -qc topic
commit "$WORK/three" "topic work" t.txt
eq "without origin/HEAD or main it uses master" "0|master" "$(run "$WORK/three")|$(branches "$WORK/three")"

git init -q -b main "$WORK/four"
commit "$WORK/four" base a.txt
git -C "$WORK/four" switch -qc topic
commit "$WORK/four" "topic edit" a.txt
git -C "$WORK/four" switch -q main
commit "$WORK/four" "main edit" a.txt
main_before=$(git -C "$WORK/four" rev-parse main)
git -C "$WORK/four" switch -q topic
eq "a conflict stops before the merge" "1" "$(run "$WORK/four")"
eq "the default branch does not move after a conflict" "$main_before" "$(git -C "$WORK/four" rev-parse main)"
eq "the branch stays after a conflict" "yes" "$(git -C "$WORK/four" show-ref --verify --quiet refs/heads/topic && echo yes || echo no)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
