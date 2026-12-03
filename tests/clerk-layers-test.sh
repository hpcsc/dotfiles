#!/usr/bin/env bash
# Tests for scripts/lint-clerk-layers.py. Each case copies the clerk files, puts one
# violation of one rule in the copy, and checks that the lint names that rule.
# Run with: tests/clerk-layers-test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DL="$ROOT/link/common/dot-local"
LINT="$ROOT/scripts/lint-clerk-layers.py"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

TMP=$(mktemp -d)
copy() {  # a fresh copy of the clerk files, in bin/ and lib/; prints its folder
  local d
  d=$(mktemp -d "$TMP/dot-local.XXXX")
  mkdir -p "$d/bin" "$d/lib"
  /bin/cp -R "$DL"/bin/clerk "$DL"/bin/clerk-* "$d/bin/"
  /bin/cp -R "$DL"/lib/clerk "$d/lib/"
  printf '%s' "$d"
}
rules() {  # the rules that the lint names for a folder, sorted and unique
  python3 "$LINT" "$1" 2>/dev/null | sed -n 's/^[^:]*:[0-9]*: \([a-z-]*\):.*/\1/p' | sort -u | paste -sd, -
}
append() { printf '%s\n' "$2" >> "$1"; }

printf '\nclerk layers — the lint names each crossing of a layer\n'

D=$(copy)
eq "the clerk files as they are pass" "0" "$(python3 "$LINT" "$D" >/dev/null 2>&1; echo $?)"

D=$(copy); append "$D/lib/clerk/new.py" 'X = 1'
eq "a module outside the folder of a layer is named" "layer" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/base/repo.py" $'\n\ndef later():\n    import clerk.procedures.steps\n    return clerk'
eq "an import of a higher layer is named, also inside a function" "import-up" "$(rules "$D")"

D=$(copy); printf 'import clerk.base.repo\n' | cat - "$D/lib/clerk/base/lib.py" > "$D/lib.tmp" && mv -f "$D/lib.tmp" "$D/lib/clerk/base/lib.py"
eq "a cycle of top-level imports in one layer is named" "cycle" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/procedures/tasks.py" $'\n\ndef stop():\n    die("no")'
eq "a module that ends the process is named" "exit" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/procedures/tasks.py" $'\n\ndef dirty():\n    return subprocess.run(["git", "status"])'
eq "a module that runs git itself is named" "git" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/procedures/tasks.py" $'\n\ndef other():\n    return subprocess.run([str(CLERK), "status"])'
eq "a module that starts a clerk command is named" "process" "$(rules "$D")"

D=$(copy); sed -i.bak 's/^    call_main(main)$/    main(sys.argv[1:])/' "$D/bin/clerk-status"
eq "a command that does not end in call_main(main) is named" "main" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/procedures/audit_runner.py" $'\n\ndef quit_now():\n    os._exit(1)'
eq "an exit outside the functions that are allowed one is named, also in their file" "exit" "$(rules "$D")"

D=$(copy); append "$D/bin/clerk-status" $'\n\ndef later():\n    from clerk.domain.planned_design import PlannedDesign\n    return PlannedDesign'
eq "a command that imports a domain type is named" "command-import" "$(rules "$D")"

D=$(copy); append "$D/bin/clerk-status" $'\n\ndef later():\n    from clerk.adapters import design_reader\n    return design_reader'
eq "a command that imports an adapter is named" "command-import" "$(rules "$D")"

D=$(copy); append "$D/bin/clerk-step" $'\n\ndef later(situation):\n    situation.run.mark("ground", {})'
eq "a command that writes a run is named" "command-write" "$(rules "$D")"

D=$(copy); append "$D/bin/clerk-design" $'\n\ndef later(planned_design):\n    planned_design.save()'
eq "a command that saves a record is named" "command-write" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/procedures/tasks.py" $'\n\ndef top():\n    return gitout("rev-parse", "--show-toplevel")'
eq "a module that asks git for a fact of a checkout that Repo gives is named" "repo-fact" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/procedures/tasks.py" $'\n\ndef fork():\n    return gitout("merge-base", "HEAD", "main")'
eq "a module that asks git for a merge base of HEAD is named" "repo-fact" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/procedures/tasks.py" $'\n\ndef under(sha):\n    return git_ok("merge-base", "--is-ancestor", sha, "HEAD")'
eq "a question to git that no member of Repo answers is not named" "" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/adapters/mutants.py" $'\n\ndef started(run_dir):\n    from clerk.base.repo import ledger_read\n    return ledger_read(run_dir)'
eq "an adapter that imports a reader of the ledger is named" "adapter-ledger" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/adapters/mutants.py" $'\n\ndef started(repo):\n    return repo.ledger_dir'
eq "an adapter that asks Repo for the ledger is named" "adapter-ledger" "$(rules "$D")"

D=$(copy); append "$D/lib/clerk/adapters/harness.py" $'\n\ndef record(folder):\n    return folder / "run.json"'
eq "an adapter that opens the file of a run is named" "adapter-ledger" "$(rules "$D")"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
