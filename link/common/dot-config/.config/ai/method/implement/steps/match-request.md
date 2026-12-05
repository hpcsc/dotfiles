## Match the branch against the request

The audit already weighed the code against the request. Its semantic lens read the request and each acceptance criterion of the breakdown beside the code, and raised each criterion that the code does not meet, meets only in part, or meets through a proxy. This step reads what no audit round could see: the fixes made after the last round, and the breakdown itself against the request. It also proves that a test holds the request. Over 113 measured runs, this step put a question to the orchestrator in 9 runs: an audit fix that narrowed the story, a word of the plan that the story does not have, a criterion that the platform does not allow.

This costs a read, not an agent, because you are already here. Re-read the request **verbatim, from `request` in the step reply** — not your memory of it, and not the brief you wrote from it — then read `git log --oneline` and the diff of the fixes since the last round, and answer three questions:

- Did a fix that you made after the last audit round narrow what the request asks for? A fix of a finding can bound a list, drop a case, or turn a rule into a default, and the last round reviewed the code before that fix.
- Where does the breakdown say less than the request? A criterion that the request stated as a category — "any construct", "each format", "all four patterns" — can become a list in the breakdown, and a criterion can measure a **proxy** for what was asked. Check a list against the source that defines the set, not against the request's examples. The lens judged the code against the criteria, so a criterion that is narrower than the request passes there.
- Which test fails when the headline of the request breaks? Break it in the code — the same injection the build step asks for, against the finished branch — run the test, see it fail, and restore the code. A criterion can be fully delivered and completely unguarded at once: the feature works when you run it, the suite is green, and nothing would notice if it stopped working.

Quote the request's own words for anything you raise; if you cannot point at the phrase, you are inventing a requirement. Put mismatches to the user as questions and let them decide — you wrote this code, which makes you the worst-placed reader of your own interpretation of the request — and **stop there**, before recording anything. Finding nothing is the common result; say so in a line.

Then write the design view for the reader of the branch, while you are still on it: `clerk design show --changes --out <a file outside the repository>`. It draws the code against the planned design, with each design change and its reason. Keep the path for the final message.

Record it once the reading is done and anything it raised is settled, with the test that failed when you broke the headline: `clerk step done match-request --guarded-by "<the test>"`. When the request states no behaviour that a test can hold — a version bump, a config value, a document — say why instead: `--no-guard "<why>"`. Clerk refuses the step with neither. Clerk holds no state for a mismatch, because the only party who could record one is the party it would constrain; what stops the run is you stopping.

Do this **before** integrating, on the runs where you integrate at all: a mismatch found after the fast-forward is a mismatch found too late.
