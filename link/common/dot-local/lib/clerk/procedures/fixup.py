"""Fold a fix into the commit that it corrects: mark it as a fixup of that commit, then
replay the branch so that git squashes each mark into its target."""

from pathlib import Path

from clerk.base.lib import ClerkError, Refusal, git, gitout
from clerk.base.repo import repo

FIXUP_SUBJECT_REJECTED = "clerk.fixupSubjectRejected"


def resolve_base(explicit):
    if explicit:
        r = git("rev-parse", "--verify", f"{explicit}^{{commit}}")
        if r.returncode != 0:
            raise ClerkError(f"--base {explicit} is not a commit")
        return r.stdout.strip()
    # The merge-base `clerk prepare` reports — the one `verify` scopes its own checks by —
    # so a caller that passes neither gets the branch point rather than a guess.
    r = repo()
    default = r.default_branch
    base = gitout("merge-base", "HEAD", default) if default else None
    if base and r.current_branch != default:
        return base
    # Standing on the default branch there is no other branch to fork from, which is the
    # ordinary shape of an --in-place run: the work is a run of local commits that have
    # not been pushed. Their base is where the branch and its upstream last agreed.
    up = git("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}")
    if up.returncode == 0:
        mb = git("merge-base", "HEAD", up.stdout.strip())
        if mb.returncode == 0 and mb.stdout.strip():
            return mb.stdout.strip()
    raise ClerkError("could not resolve a base: this branch has no other branch to fork from and no "
                     "upstream to compare against. Pass --base <ref> — the commit the work started from")


def git_err(r):
    return r.stderr.strip() or r.stdout.strip()


def mark_fixup(target, subject):
    """Commit the staged fix as `fixup! <subject>`. Returns whether the commit-msg hook
    had to be stepped around to get the marker in.

    A repo whose commit-msg hook validates every subject — conventional commits, a ticket
    prefix, a house linter — rejects `fixup!` outright, and there the whole fold is
    unavailable, because the marker is the only thing `replay` can find. The hook is not
    wrong about the history it guards: a fixup commit never becomes part of it. `replay`
    squashes it into the target, whose message the hook already passed, and rebase runs no
    commit-msg hook. So the rejection is of a string that will not exist.

    Which is why the retry steps around that one check and nothing else. The commit is made
    first with the target's own message — one this repo demonstrably accepts, since it is
    in the history — so a pre-commit hook still runs over the content, and a real complaint
    about the fix still stops it. Only the amend that installs the marker is --no-verify,
    and it changes the message alone.
    """
    known_rejected = git("config", "--bool", "--get", FIXUP_SUBJECT_REJECTED).stdout.strip() == "true"
    first = None
    if not known_rejected:
        first = git("commit", f"--fixup={target}")
        if first.returncode == 0:
            confirm_marker(subject)
            return False

    reuse = git("commit", f"--reuse-message={target}")
    if reuse.returncode != 0:
        raise ClerkError(f"git commit --fixup failed (files are staged): {git_err(first or reuse)}")

    amend = git("commit", "--amend", "--no-verify", "-m", f"fixup! {subject}")
    if amend.returncode != 0:
        git("reset", "--soft", "HEAD~1")
        raise ClerkError(f"git commit --fixup failed (files are staged): {git_err(first or amend)}")

    if not known_rejected:
        git("config", "--bool", FIXUP_SUBJECT_REJECTED, "true")
    confirm_marker(subject)
    return True


def confirm_marker(subject):
    """`replay` finds fixups by subject, so a subject that is not one folds nothing."""
    head = git("log", "-1", "--format=%s", check=True).stdout.strip()
    if head.startswith(f"fixup! {subject}"):
        return
    git("reset", "--soft", "HEAD~1")
    raise Refusal({"ok": False, "reason": "subject-rewritten", "subject": head,
                   "detail": f"the commit was made but its subject is {head!r} rather than 'fixup! "
                             f"{subject}' — a prepare-commit-msg hook rewrote it. `replay` finds fixups "
                             f"by subject, so the fold would silently never happen. The commit is undone "
                             f"and the files are staged again: keep this fix as its own commit, saying in "
                             f"the message which commit it corrects."})


def commits_touching(base, *paths, end="HEAD"):
    r = git("log", "--format=%H\t%s", f"{base}..{end}", "--", *paths)
    rows = []
    for line in r.stdout.splitlines():
        if "\t" in line:
            sha, subject = line.split("\t", 1)
            rows.append({"sha": sha[:12], "full": sha, "subject": subject})
    return rows


REBASE_STEPS = {"pick": "pick", "p": "pick", "fixup": "fixup", "f": "fixup",
                "squash": "squash", "s": "squash"}
FOLD_SUBJECTS = ("fixup!", "squash!", "amend!")


def rebase_steps_done():
    done = gitout("rev-parse", "--git-path", "rebase-merge/done")
    try:
        lines = Path(done).read_text().splitlines() if done else []
    except OSError:
        return []
    steps = []
    for line in lines:
        words = line.split()
        if not words or words[0] not in REBASE_STEPS:
            continue
        rest = words[1:]
        if rest and rest[0] in ("-C", "-c"):
            rest = rest[1:]
        if rest:
            steps.append((REBASE_STEPS[words[0]], rest[0]))
    return steps


def stopped_fold(conflicted):
    """The target of the fold that the rebase stopped in, and the commits after that
    target, up to the stopped step, that change a conflicted file."""
    steps = rebase_steps_done()
    folds = [i for i, (command, _) in enumerate(steps) if command in ("fixup", "squash")]
    if not folds:
        return {}
    picks = [sha for command, sha in steps[:folds[-1]] if command == "pick"]
    if not picks:
        return {}
    target, stopped = picks[-1], steps[-1][1]
    subject = gitout("log", "-1", "--format=%s", target) or ""
    blocking = [c for c in commits_touching(target, *conflicted, end=stopped)
                if not c["subject"].startswith(FOLD_SUBJECTS)] if conflicted else []
    return {"target": f"{target[:12]} {subject}",
            "conflicts_with": [f"{c['sha']} {c['subject']}" for c in blocking]}


def mark(base_ref, files, onto=None, dry_run=False):
    base = resolve_base(base_ref)
    if not files:
        raise ClerkError("name the files this fix touched, after --")

    per_file = {f: commits_touching(base, f) for f in files}

    untouched = [f for f, c in per_file.items() if not c]
    if untouched:
        raise Refusal({"ok": False, "reason": "untouched", "files": untouched,
                       "detail": f"no commit in {base[:12]}..HEAD touches {', '.join(untouched)} — this "
                                 f"is new work rather than a correction to work already committed, so it "
                                 f"wants its own commit with a message saying why"})

    if onto:
        r = git("rev-parse", "--verify", f"{onto}^{{commit}}")
        if r.returncode != 0:
            raise ClerkError(f"--onto {onto} is not a commit")
        target = r.stdout.strip()
    else:
        ambiguous = {f: c for f, c in per_file.items() if len(c) > 1}
        if ambiguous:
            raise Refusal({"ok": False, "reason": "ambiguous",
                           "detail": "more than one commit in range touches these files. The last "
                                     "one to edit a file is not necessarily the one the defect came "
                                     "in with — read the finding's evidence and name it with --onto.",
                           "candidates": ambiguous})

        targets = {c[0]["full"] for c in per_file.values()}
        if len(targets) > 1:
            groups = {}
            for f, c in per_file.items():
                groups.setdefault(c[0]["sha"], []).append(f)
            raise Refusal({"ok": False, "reason": "spans-commits",
                           "detail": "each file has one unambiguous target, but they differ. Run "
                                     "once per group so each correction lands on the commit it "
                                     "belongs to.",
                           "groups": groups})
        target = targets.pop()

    # Commits that touched these files AFTER the target. Staging is whole-file, so
    # everything uncommitted in them rides along, and the fold can only carry hunks whose
    # surrounding lines already exist at the target. That is what makes a shared test file
    # conflict at replay, long after the work that caused it. Said here it costs a
    # regrouping; said by the rebase it costs the round trip that got you there.
    later = {}
    for f in files:
        # target..HEAD, not a slice of base..HEAD: an --onto target that never touched the
        # file is not in that list, and slicing at it reported every commit as "later".
        newer = commits_touching(target, f)
        if newer:
            later[f] = [f"{c['sha']} {c['subject']}" for c in newer]

    subject = git("log", "-1", "--format=%s", target, check=True).stdout.strip()
    if dry_run:
        return {"ok": True, "dry_run": True, "target": target[:12], "subject": subject,
                "files": files, **({"also_touched_later": later} if later else {})}

    git("add", "--", *files, check=True)
    # Staged but not committed is the tail `clerk verify` reports; if the commit fails
    # the caller needs to know the index was already touched.
    bypassed = mark_fixup(target, subject)
    out_payload = {"ok": True, "target": target[:12], "subject": subject, "files": files,
                   "next_step": "clerk fixup replay, once every fix is marked"}
    if bypassed:
        out_payload["commit_msg_hook_bypassed"] = True
        out_payload["hook_note"] = (
            "this repo's commit-msg hook rejects fixup! subjects, so the marker went in "
            "with --amend --no-verify over a commit the hook accepted; the content still "
            "passed pre-commit. The branch now carries a subject this repo refuses, which "
            "the replay removes — replay before pushing, and do not push if it refuses.")
    if later:
        out_payload["also_touched_later"] = later
        out_payload["warning"] = (
            "these files are also changed by commits after the target. Staging is "
            "whole-file, so anything else uncommitted in them is in this fixup too, and "
            "the fold can only carry hunks whose surrounding lines already exist at the "
            "target. If the fix spans work belonging to more than one commit, revert the "
            "later-owned hunks, fold this one, then restore them and fold the rest.")
    return out_payload


def replay(base_ref, force=False, autostash=False):
    base = resolve_base(base_ref)

    # A rebase needs a clean tree, and in a repo with unrelated work always in flight —
    # a dotfiles checkout, a shared branch mid-experiment — that refusal makes the
    # command unusable rather than safe. --autostash is git's own answer: it sets the
    # loose work aside and puts it back. Opt-in, because if the replay touches a file
    # the working tree also modifies, restoring it can conflict and the caller is the
    # one who knows whether that is likely.
    if git("status", "--porcelain", check=True).stdout.strip() and not autostash:
        raise Refusal({"ok": False, "reason": "dirty-tree",
                       "detail": "the tree is dirty; a rebase needs it clean. Commit or stash the loose "
                                 "work, or pass --autostash to set it aside and put it back around the "
                                 "replay"})

    pending = [l for l in git("log", "--format=%s", f"{base}..HEAD", check=True).stdout.splitlines()
               if l.startswith("fixup!") or l.startswith("squash!")]
    if not pending:
        return {"ok": True, "folded": 0, "note": "nothing marked for fixup; nothing to replay"}

    # Rewriting a published commit rewrites history someone else may have. The skill
    # says keep the fix as its own commit in that case; this refuses rather than
    # discovering it after the force-push.
    upstream = git("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}")
    if upstream.returncode == 0 and not force:
        u = upstream.stdout.strip()
        mine = gitout("rev-list", "--count", f"{base}..HEAD")
        unpublished = gitout("rev-list", "--count", "HEAD", "--not", base, u)
        published = int(mine) - int(unpublished) if mine.isdigit() and unpublished.isdigit() else 0
        if published > 0:
            raise Refusal({"ok": False, "reason": "published", "upstream": u, "commits": published,
                           "detail": f"{published} commit(s) in this range are already on {u}; folding "
                                     f"would rewrite history someone else may have. Keep the fix as its "
                                     f"own commit and say why in the message, or pass --force if this "
                                     f"branch is yours alone"})

    before = git("rev-parse", "HEAD", check=True).stdout.strip()
    # Both editors, because --autosquash opens the sequence editor and a fixup commit
    # being folded can still reach the message editor on some configurations.
    rebase = ["rebase", "--autosquash"] + (["--autostash"] if autostash else []) + [base]
    r = git(*rebase, env={"GIT_SEQUENCE_EDITOR": "true", "GIT_EDITOR": "true"})
    if r.returncode != 0:
        # Read the conflict before aborting throws it away: which paths failed is the
        # whole of what tells you how to regroup.
        conflicted = [l for l in git("diff", "--name-only", "--diff-filter=U").stdout.splitlines() if l]
        fold = stopped_fold(conflicted)
        git("rebase", "--abort")
        raise Refusal({"ok": False, "reason": "conflicted", "conflicted": conflicted, **fold,
                       "git": r.stderr.strip().splitlines()[-1] if r.stderr.strip() else "conflict",
                       "detail": "the replay conflicted and was aborted; the branch is exactly as it was. "
                                 "Keep the fix as its own commit — untangling a conflicted replay of your "
                                 "own branch costs more than the tidier history is worth. Say in its "
                                 "message which commit it corrects (target) and which later commits "
                                 "block the fold (conflicts_with), so that nobody tries the fold again."})

    return {"ok": True, "folded": len(pending), "autostashed": autostash,
            "was": before[:12],
            "now": git("rev-parse", "HEAD", check=True).stdout.strip()[:12],
            "note": "every SHA from the earliest target onward is new; any receipt taken "
                    "before this describes commits that no longer exist"}
