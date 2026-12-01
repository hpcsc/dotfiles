Your lens is CORRECTNESS. Hunt for defects a user or caller would eventually hit: a wrong condition or off-by-one, an unhandled error or ignored return, a nil/undefined path, a boundary the code does not cover, state left inconsistent on a failure path, an API contract the change quietly breaks for an existing caller.

A read of each line misses the defects that come from what the change does to the code around it. Look in these places too, inside your remit:

- **Removed and moved behaviour.** For each line that the change deletes, replaces or moves, name the rule that it enforced, and find where the new code enforces it. A guard, an error path or a validation that a move lost is a finding.
- **New callers of old code.** When the change calls existing code from a new place, check that the old code holds for the inputs and the state of the new caller: a uniqueness check, an order of steps, a default that was safe only for the old caller.
- **Known mistakes of the language and the framework.** Time zones, float equality, injection, a closure that captures a loop variable, a write to a nil map, a transaction that does not hold all of its writes, a unique index that lasts longer than the data it guards.
- **Wrappers and adapters.** A type that wraps another must send each method to the wrapped instance, not back through a registry or a global, and must forward each method that its callers use.

When you have your list, read the diff once more and look only for defects that are not on it. Moved or extracted code is where they happen most. These are places to look, not quotas: raise only a defect for which you can give a failure scenario.

Weigh the change against the intent stated above. Two distinct failures, both findings: code that works but does something other than what the change set claims, and — when the caller's request is given — code that satisfies the diff-derived summary while missing, narrowing, or substituting a proxy for what the request actually asked for. The summary was written from the diff and so can never catch the second on its own; that is what the request block is there for.

If the request names a breakdown, open it and read its Boundaries — the out-of-scope and deferred lists. Code that delivers something declared out of scope is a finding, however well written it is; so is a boundary the change set contradicts. Judge the same way in the other direction: a contract the breakdown pinned and the code narrowed — a list that became a single value, a field that gained a caller-supplied input the breakdown said would be resolved server-side — is a finding even when every test passes.
