## After it returns

1. **Read `coverage_gaps` first.** An audit's blind spots are more actionable than its hits: they tell you what you still have to check yourself.
2. **Work `findings` in order.** Each carries evidence. A `confirmed` runtime finding has a command and output you can re-run; a `confirmed` quality finding has a rule and a line.
3. **Skim `refuted`.** A wrongly-refuted finding is the failure mode of this shape. If one looks right to you, it probably is — the verifier is instructed to default to refuting when uncertain.
4. **Fix directly.** Do not delegate the fixes; you have the context and they are usually small. To confirm they landed, run another round with `--recheck` naming every finding, `decision: fixed` or `decision: declined` with your reason (a declined one is settled and any re-raise is dropped), and clerk finds the paths that your fixes touched since the last round: the panel keeps every lens that owns one of them, names the rest in `lenses_not_run`, and each lens reviews only the fixes. Narrow harder with `--lens` only when every fix was a quality fix, which cannot break what another lens owns.
5. **Run the final pass after the last round.** `clerk audit run --final`, with the same `--brief` and `--request`, runs the guidelines and design lenses once. Fix what you agree with and fold it. No round follows: the suite and `clerk mutants` check the fixes.
6. **Persist what generalises.** A finding that names a repeatable mistake belongs in the repo's learnings file (`tasks/learnings.md`) so the next run — of anything — inherits it.
