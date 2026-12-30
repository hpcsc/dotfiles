#!/usr/bin/env bash
# Runs the clerk fixture tests and the lints at the same time, then prints each output whole,
# in order. Each file must keep its fixtures in its own temporary folders.

set -u

dir=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d) || exit 2
names=(clerk-test clerk-step-test clerk-design-test clerk-design-elixir-test clerk-feature-test clerk-mutants-test clerk-verify-test clerk-decide-test clerk-layers-test)
pids=()
for name in "${names[@]}"; do
  bash "$dir/$name.sh" > "$out/$name.log" 2>&1 &
  pids+=($!)
done
# A session runs this script before it commits, so the script also runs the lints of
# `task common:test:python`.
scripts="$dir/../scripts"
{ "$scripts/lint-python.sh" && "$scripts/lint-clerk-layers.py" && "$scripts/draw-clerk-layers.py" --check; } \
  > "$out/lints.log" 2>&1 &
lints=$!

failed=0
for i in "${!names[@]}"; do
  wait "${pids[$i]}" || failed=1
  printf '\n== %s\n' "${names[$i]}"
  cat "$out/${names[$i]}.log"
done
wait "$lints" || failed=1
printf '\n== lints\n'
cat "$out/lints.log"
rm -rf "$out"
exit "$failed"
