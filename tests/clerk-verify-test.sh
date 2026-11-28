#!/usr/bin/env bash
# Fixture-repo tests for the slow-suite warnings of `clerk verify`, and the durations that
# `clerk receipt` records for them. No framework: each case builds a throwaway git repo,
# records a receipt from a fixed output, and asserts on the JSON.
# Run with: tests/clerk-verify-test.sh

set -uo pipefail

CLERK="$(cd "$(dirname "$0")/.." && pwd)/link/common/dot-local/bin/clerk"
export PATH="$(dirname "$CLERK"):$PATH"
export CLERK_MUTANTS_BIN=/nonexistent/mutants
PASS=0
FAIL=0
REPOS=()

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
  printf 'seed\n' > "$d/README.md"
  git -C "$d" add -A && git -C "$d" commit -qm "Seed"
  printf '%s' "$d"
}

run() { (cd "$1" && shift && "$CLERK" "$@"); }

# A passing receipt for the output in $3, from a file outside the repo so the tree stays clean.
receipt() {
  local d=$1 cmd=$2 f
  f=$(mktemp); printf '%s\nclerk_exit=0\n' "$3" > "$f"
  run "$d" receipt --command "$cmd" --passed --output-file "$f" >/dev/null; local rc=$?
  rm -f "$f"; return $rc
}
recorded() { jq -r "$2" "$(git -C "$1" rev-parse --absolute-git-dir)/clerk/receipt.json"; }
slow() { run "$1" verify | jq -r "[.findings[] | select(.check == \"$2\")] | $3"; }

GO_V='=== RUN   TestPoller
=== RUN   TestPoller/second_pass
=== RUN   TestPoller/first_pass
--- PASS: TestPoller (16.02s)
    --- PASS: TestPoller/second_pass (16.01s)
    --- PASS: TestPoller/first_pass (0.00s)
=== RUN   TestFast
--- PASS: TestFast (0.00s)
PASS
ok  	example.com/app/poll	16.270s
=== RUN   TestB
--- PASS: TestB (0.00s)
PASS
ok  	example.com/app/store	0.082s'

GOTESTSUM='✓  internal/cli/text (cached) (coverage: 100.0% of statements)
✓  internal/schedule (126ms) (coverage: 100.0% of statements)
✓  internal/server (2m48.894s) (coverage: 99.3% of statements)

DONE 1845 tests in 171.367s'

# --------------------------------------------------------------------------------
printf '\nreceipt — the durations of the suite\n'

R=$(new_repo); REPOS+=("$R")
receipt "$R" "go test ./..." "$(printf 'ok  \tt/a\t1.500s\tcoverage: 80.0%% of statements\nok  \tt/b\t(cached)\nok  \tt/c\t0.200s')"
eq "a receipt records the time of each package that go test prints, and leaves out a cached one" \
   '{"t/a":1.5,"t/c":0.2}' "$(recorded "$R" '.durations.packages | tojson')"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "task test" "$GOTESTSUM"
eq "a receipt reads the package times that gotestsum prints, in the unit that it prints" \
   '{"internal/schedule":0.126,"internal/server":168.894}' "$(recorded "$R" '.durations.packages | tojson')"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "go test -v ./..." "$GO_V"
eq "a receipt records the time of each test that go test -v prints, with the package above which it ran" \
   "example.com/app/poll|TestPoller/second_pass|16.01" \
   "$(recorded "$R" '.durations.tests[] | select(.test == "TestPoller/second_pass") | [.package, .test, .seconds] | join("|")')"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "go test -json ./..." '{"Action":"output","Package":"x/a","Output":"ok  \tx/a\t(cached)\n"}
{"Action":"pass","Package":"x/a","Elapsed":0}
{"Action":"pass","Package":"x/b","Test":"TestWait/retry","Elapsed":7.5}
{"Action":"pass","Package":"x/b","Elapsed":7.61}'
eq "a receipt reads the times that go test -json prints, and leaves out a cached package" \
   '{"x/b":7.61}|x/b|TestWait/retry|7.5' \
   "$(recorded "$R" '[(.durations.packages | tojson), (.durations.tests[0] | .package, .test, .seconds)] | join("|")')"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "task test" 'PASS internal/server.TestPoller/second_pass (16.01s)
PASS internal/server.TestPoller (16.02s)
PASS internal/server'
eq "a receipt reads the test times that gotestsum --format testname prints" \
   "internal/server|TestPoller/second_pass|16.01" \
   "$(recorded "$R" '.durations.tests[] | select(.test == "TestPoller/second_pass") | [.package, .test, .seconds] | join("|")')"

# The receipt keeps 4000 bytes of output, and `go test -v` prints most tests far above them.
R=$(new_repo); REPOS+=("$R")
receipt "$R" "go test -v ./..." "$(printf -- '--- PASS: TestEarly (9.25s)\n'; for i in $(seq 1 300); do printf -- '--- PASS: TestFast%s (0.00s)\n' "$i"; done; printf 'ok  \tt/a\t9.300s')"
eq "a receipt reads the times from the whole output, not only from the tail that it keeps" \
   "TestEarly|9.25" "$(recorded "$R" '.durations.tests[0] | [.test, .seconds] | join("|")')"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "task test" "$(printf 'ok  \tt/a\t20.500s')"
receipt "$R" "task test" "$(printf 'ok  \tt/a\t45.500s')"
eq "a receipt keeps the package times of the receipt that it replaces" \
   '{"t/a":20.5}' "$(recorded "$R" '.earlier_receipt.packages | tojson')"
receipt "$R" "go test ./t/..." "$(printf 'ok  \tt/a\t1.000s')"
eq "but not from a receipt of another command" "null" "$(recorded "$R" '.earlier_receipt')"

# --------------------------------------------------------------------------------
printf '\nverify — a slow suite warns and does not block\n'

R=$(new_repo); REPOS+=("$R")
receipt "$R" "go test -v ./..." "$GO_V"
V=$(run "$R" verify); RC=$?
eq "a test over 5s is a slow-test warning that names the subtest, not its parent, with its package and its time" \
   "1|warn|TestPoller/second_pass|example.com/app/poll|16.01" \
   "$(printf '%s' "$V" | jq -r '[.findings[] | select(.check == "slow-test")] | [(length|tostring), .[0].severity, .[0].test, .[0].package, (.[0].seconds|tostring)] | join("|")')"
case "$(printf '%s' "$V" | jq -r '.findings[] | select(.check == "slow-test") | .detail')" in
  *"TestPoller/second_pass in example.com/app/poll took 16.0s"*"real clock"*) ok "and its detail says which test, how long, and the likely cause" ;;
  *) bad "and its detail says which test, how long, and the likely cause" "TestPoller/second_pass ... took 16.0s ... real clock" "$(printf '%s' "$V" | jq -r '.findings[] | select(.check == "slow-test") | .detail')" ;;
esac
eq "and verify stays clean and exits 0" "true|0" "$(printf '%s' "$V" | jq -r '.clean')|$RC"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "task test" "$GOTESTSUM"
eq "a package over 60s is a slow-package warning with its time" "1|internal/server|168.894" \
   "$(slow "$R" slow-package '[(length|tostring), .[0].package, (.[0].seconds|tostring)] | join("|")')"
case "$(slow "$R" slow-package '.[0].detail')" in
  *"took 168.9s, more than the limit of 60s"*"no time for each test"*) ok "and it says how to get the time of each test when the output has none" ;;
  *) bad "and it says how to get the time of each test when the output has none" "took 168.9s ... no time for each test" "$(slow "$R" slow-package '.[0].detail')" ;;
esac

R=$(new_repo); REPOS+=("$R")
receipt "$R" "task test" "$(printf 'ok  \tt/a\t20.500s\nok  \tt/b\t2.500s')"
FIRST=$(git -C "$R" rev-parse --short=8 HEAD)
receipt "$R" "task test" "$(printf 'ok  \tt/a\t45.500s\nok  \tt/b\t8.500s')"
eq "a package that took more than 50% and 10s longer than in the receipt before it warns, and one that grew less than 10s does not" \
   "1|t/a|45.5|20.5" "$(slow "$R" slow-package '[(length|tostring), .[0].package, (.[0].seconds|tostring), (.[0].earlier_seconds|tostring)] | join("|")')"
case "$(slow "$R" slow-package '.[0].detail')" in
  *"against 20.5s in the receipt before it, at $FIRST"*) ok "and its detail names the time and the commit of the receipt before it" ;;
  *) bad "and its detail names the time and the commit of the receipt before it" "against 20.5s ... at $FIRST" "$(slow "$R" slow-package '.[0].detail')" ;;
esac

R=$(new_repo); REPOS+=("$R")
mkdir -p "$R/tasks"
printf '{"suite_limits": {"test_seconds": 20, "package_seconds": 0}}\n' > "$R/tasks/clerk.json"
git -C "$R" add tasks/clerk.json && git -C "$R" commit -qm "Set the suite limits"
receipt "$R" "go test -v ./..." "$(printf -- '--- PASS: TestWait (16.00s)\nok  \tt/a\t90.000s')"
eq "suite_limits in tasks/clerk.json raises the limit of a test, and 0 turns off the limit of a package" \
   "0" "$(run "$R" verify | jq -r '[.findings[] | select(.check == "slow-test" or .check == "slow-package")] | length')"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "go test -v ./..." "$(printf -- '--- PASS: TestQuick (0.40s)\nok  \tt/a\t0.500s')"
eq "a fast suite gives no slow warning and no hint about times" "0|0" \
   "$(run "$R" verify | jq -r '[([.findings[] | select(.check | startswith("slow"))] | length), ([.hints[] | select(test("time"))] | length)] | map(tostring) | join("|")')"

# A receipt that an older clerk wrote has no durations, but its tail has the package lines.
R=$(new_repo); REPOS+=("$R")
receipt "$R" "task test" "$GOTESTSUM"
F="$(git -C "$R" rev-parse --absolute-git-dir)/clerk/receipt.json"
jq -c 'del(.durations, .earlier_receipt)' "$F" > "$F.new" && /bin/mv -f "$F.new" "$F"
eq "a receipt with no durations is read from its output tail" "internal/server" \
   "$(slow "$R" slow-package '.[0].package')"

R=$(new_repo); REPOS+=("$R")
receipt "$R" "task test" "$GOTESTSUM"
printf 'more\n' >> "$R/README.md"; git -C "$R" commit -qam "Change the code after the suite ran"
eq "a stale receipt blocks, and gives no slow warning from a tree that is gone" "block|0" \
   "$(run "$R" verify | jq -r '[(.findings[] | select(.check == "unproven-suite") | .severity), ([.findings[] | select(.check | startswith("slow"))] | length | tostring)] | join("|")')"

# --------------------------------------------------------------------------------
rm -rf "${REPOS[@]}" 2>/dev/null
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
