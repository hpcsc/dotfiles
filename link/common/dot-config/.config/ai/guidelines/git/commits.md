# Commits

A branch is a list of logical changes. It is not a record of the order in which you did the work. A
reviewer reads one commit at a time, and a later reader reverts or cherry-picks one commit at a time.
Each commit must make sense alone.

## 1. One logical change in each commit

- A commit does one thing. The build and the tests pass at that commit.
- Put unrelated changes in separate commits, also when one review found all of them.
- When a change adds a capability and connects it to production, put the connection in the last
  commit. Then one revert takes the capability out of production.
- Stage each file by its path. Do not use `git add -A` or `git add .`: they also add files that
  are not part of the change.

## 2. A fix goes into the commit that added the code

When you fix code that an earlier commit on the branch added, fold the fix into that commit. Do not
add a fix commit on top.

This applies to every kind of fix: a review finding, a lint or test failure, a rename, a comment
that you remove, a test that you fold into another test.

- Bad: `Address review feedback`, on top of the three commits that it corrects.
- Good: each correction is part of the commit that it corrects. A reader sees the code and its fix
  in one commit.

Three cases need more than one step:

- When a fix changes code from two commits, split the fix. Each part goes into the commit that
  added that code.
- When a fold gives a conflict, stop the fold (`git rebase --abort`). Keep the fix as its own
  commit, and say in the message what it fixes.
- Code that no commit on the branch added is new work. It gets its own commit.

Before you open a pull request, read the history of the branch. Squash the commits that are one
logical change, for example a commit and the follow-up that completes it.

## 3. A pushed branch

Fold fixes into a branch that you pushed before, in the same way. A fold changes the commits, so
the branch then needs a force push.

- Ask the user before each force push. Say which commits changed, and why.
- Push with `git push --force-with-lease`, not `--force`. `--force-with-lease` refuses when someone
  else pushed to the branch after you.
- Do not rewrite a commit that is already on the remote default branch. A fix for that code is a
  new commit.

## 4. How to fold

| The fix corrects | Do this |
| --- | --- |
| The last commit | Stage the fix. Then `git commit --amend --no-edit` |
| An earlier commit | `git commit --fixup=<sha>`. Then `GIT_SEQUENCE_EDITOR=true git rebase --autosquash <base>` |

`<base>` is the commit that the branch starts from, for example `origin/master`.
`GIT_SEQUENCE_EDITOR=true` accepts the plan that git writes, so the rebase does not wait for an
editor. `--autosquash` without `-i` needs git 2.44 or later.

`clerk fixup` does the same work, and finds the target commit from the files that the fix changed:

```
clerk fixup mark --base <base> -- <the files that the fix changed>
clerk fixup replay --base <base>
```

It also folds in a repository whose commit-msg hook refuses `fixup!` subjects. On a pushed branch,
`replay` refuses until you add `--force`. That flag changes only the local branch. The push after it
is a force push, so ask the user first (section 3).

## 5. The message

The message says what the commit changes and why. It does not say who asked for the change or which
review found the problem: a later reader does not have that context.

### The subject

- Start with a verb in the imperative mood: `Add`, `Fix`, `Remove`. Do not start with `Added`, `Adds`,
  or a noun phrase such as `The retries`.
- Write 50 characters or fewer. A prefix such as `fix(payments): ` does not count.
- Start with a capital letter. After a prefix, start with a lower-case letter.
- Do not end the subject with a period.

- Bad: `The payment retries now wait longer`
- Good: `Wait longer before each payment retry`
- Good, with a prefix: `fix(payments): wait longer before each retry`

### The body

Put a blank line between the subject and the body. Wrap the body at 72 characters. Leave out the body
when the subject says enough.

"What the commit changes" is what the code does differently, as a user or a reviewer sees it. It is not
a list of each change in the diff. Do not list the types, functions, fields or files that changed, or
what each one got: the diff shows that. Name code only when the reader needs the name to follow the
what or the why.

- Bad: `RetryPolicy gets a Backoff field. Client.Send reads it and calls time.Sleep before each retry.`
- Good: `The first retry now waits 5 seconds, and each later retry waits twice as long as the one before.`

A sentence that says why the code does something unexpected is part of the why, and stays:
`the action is start_search, not search, because search collides with the [keys.search] table`.

A complete message:

```
Wait longer before each payment retry

The service retried a failed payment immediately. The payment provider
then limited the rate of our requests. The first retry now waits 5
seconds, and each later retry waits twice as long as the one before.
```

### The words

Follow `writing/asd-ste100.md`. Do not mention AI, Claude or generated content. Do not add a
`Co-Authored-By` line for an AI tool, or a `Generated with` line.

## 6. When the repository has its own rules

The rules of a repository are the rules that its instructions file (`CLAUDE.md`, `AGENTS.md`), the
docs that this file links to, and its `commit-msg` hook state.

- A rule that the `commit-msg` hook checks always applies. The hook refuses a commit that breaks it.
- A rule that adds a part to the message always applies. Examples are a `type(scope): ` prefix, a list
  of allowed types, an issue footer and a trailer.
- When a rule of the repository and a rule in section 5 ask for different things, the value of
  `git config --get ai.commitRules` decides which rule wins.

| `ai.commitRules` | The rule that wins |
| --- | --- |
| No value, or `guideline` | The rule in section 5 |
| `repository` | The rule of the repository |

The form of the earlier subjects in `git log` is a rule of the repository only when the value is
`repository`. With any other value, do not copy the form of the history.

To let the repository win in one clone, run `git config ai.commitRules repository` in that clone. To
change the default for all repositories, use `git config --global`.
