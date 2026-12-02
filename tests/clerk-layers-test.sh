#!/usr/bin/env bash
# Tests for scripts/lint-clerk-layers.py. Each case copies the clerk files, puts one
# violation of one rule in the copy, and checks that the lint names that rule.
# Run with: tests/clerk-layers-test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/link/common/dot-local/bin"
LINT="$ROOT/scripts/lint-clerk-layers.py"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

TMP=$(mktemp -d)
copy() {  # a fresh copy of the clerk files; prints its folder
  local d
  d=$(mktemp -d "$TMP/bin.XXXX")
  /bin/cp -R "$BIN"/clerk "$BIN"/clerk-* "$BIN"/clerk_*.py "$d"/
  printf '%s' "$d"
}
rules() {  # the rules that the lint names for a folder, sorted and unique
  python3 "$LINT" "$1" 2>/dev/null | sed -n 's/^[^:]*:[0-9]*: \([a-z-]*\):.*/\1/p' | sort -u | paste -sd, -
}
append() { printf '%s\n' "$2" >> "$1"; }

printf '\nclerk layers — the lint names each crossing of a layer\n'

D=$(copy)
eq "the clerk files as they are pass" "0" "$(python3 "$LINT" "$D" >/dev/null 2>&1; echo $?)"

D=$(copy); append "$D/clerk_new.py" 'X = 1'
eq "a module with no layer is named" "layer" "$(rules "$D")"

D=$(copy); append "$D/clerk_repo.py" $'\n\ndef later():\n    import clerk_steps\n    return clerk_steps'
eq "an import of a higher layer is named, also inside a function" "import-up" "$(rules "$D")"

D=$(copy); printf 'import clerk_repo\n' | cat - "$D/clerk_claim.py" > "$D/claim.tmp" && mv -f "$D/claim.tmp" "$D/clerk_claim.py"
eq "a cycle of top-level imports in one layer is named" "cycle" "$(rules "$D")"

D=$(copy); append "$D/clerk_tasks.py" $'\n\ndef stop():\n    die("no")'
eq "a module that ends the process is named" "exit" "$(rules "$D")"

D=$(copy); append "$D/clerk_tasks.py" $'\n\ndef dirty():\n    return subprocess.run(["git", "status"])'
eq "a module that runs git itself is named" "git" "$(rules "$D")"

D=$(copy); append "$D/clerk_tasks.py" $'\n\ndef other():\n    return subprocess.run([str(CLERK), "status"])'
eq "a module that starts a clerk command is named" "process" "$(rules "$D")"

D=$(copy); sed -i.bak 's/^    call_main(main)$/    main(sys.argv[1:])/' "$D/clerk-status"
eq "a command that does not end in call_main(main) is named" "main" "$(rules "$D")"

D=$(copy); append "$D/clerk_audit_runner.py" $'\n\ndef quit_now():\n    os._exit(1)'
eq "an exit outside the functions that are allowed one is named, also in their file" "exit" "$(rules "$D")"

D=$(copy); append "$D/clerk-status" $'\n\ndef later():\n    from clerk_planned_design import PlannedDesign\n    return PlannedDesign'
eq "a command that imports a domain type is named" "command-import" "$(rules "$D")"

D=$(copy); append "$D/clerk-status" $'\n\ndef later():\n    import clerk_design\n    return clerk_design'
eq "a command that imports an adapter is named" "command-import" "$(rules "$D")"

D=$(copy); append "$D/clerk-step" $'\n\ndef later(ctx):\n    ctx.run.mark("ground", {})'
eq "a command that writes a run is named" "command-write" "$(rules "$D")"

D=$(copy); append "$D/clerk-design" $'\n\ndef later(planned_design):\n    planned_design.save()'
eq "a command that saves a record is named" "command-write" "$(rules "$D")"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
