"""The learnings file: its entries, how one is added, found and dropped.

The file is append-only markdown. Each entry is a `## <title>` heading and a fixed set of
`- Field: value` lines under it, so an entry runs from its heading to the next one.
"""

import re
import textwrap
from datetime import datetime, timezone
from pathlib import Path

from clerk.base.lib import ClerkError, Refusal, git, gitout
from clerk.base.repo import Repo
from clerk.domain.situation import prepare

TYPES = ["convention", "recurring-finding", "constraint", "pattern"]
FIELDS = ("type", "title", "learning", "apply_when")

SUBJECT_WIDTH = 50
BODY_WIDTH = 72

HEADER = "# Implementation learnings\n"

TITLE = re.compile(r"^## +(.*?)\s*$")
FIELD = re.compile(r"^- ([A-Za-z ]+): (.*)$", re.M)


def resolve_path(explicit):
    if explicit:
        return Path(explicit).expanduser()
    p = prepare().get("learnings_path")
    if not p:
        raise ClerkError("clerk prepare resolved no learnings_path; pass --path")
    return Path(p)


def in_repo_history(path):
    """Whether git would ever track this file: inside the repo, and not ignored."""
    root = Repo().repo_root
    if not root:
        return False
    # `git check-ignore` answers "not ignored" also for a path outside the repo.
    try:
        path.resolve().relative_to(Path(root).resolve())
    except ValueError:
        return False
    return git("check-ignore", "-q", str(path), cwd=root).returncode != 0


def commit_message(slug, file, added, replaced):
    """One entry keeps the subject it always had. Several get a subject that names the run,
    and a body that lists the new entries apart from the changed ones."""
    if len(added) + len(replaced) == 1:
        return f'Record the learning "{(added + replaced)[0]}"'
    subject = next((s for s in (f"Add learnings from the {slug} run", f"Add learnings from {slug}")
                    if len(s) <= SUBJECT_WIDTH), "Add learnings from one run")
    wrap = textwrap.TextWrapper(BODY_WIDTH, break_long_words=False, break_on_hyphens=False)
    lines = [subject, ""] + wrap.wrap(
        f"The run {slug} found {len(added) + len(replaced)} things that can go wrong again. "
        f"The next run reads {file} when it plans and builds, so each thing now has an entry.")
    item = textwrap.TextWrapper(BODY_WIDTH, initial_indent="- ", subsequent_indent="  ",
                                break_long_words=False, break_on_hyphens=False)
    for heading, titles in (("New entries:", added), ("Entries that get a new case:", replaced)):
        if titles:
            lines += ["", heading, ""] + [line for t in titles for line in item.wrap(t)]
    return "\n".join(lines)


def commit_learnings(path, added, replaced, run):
    """(commit, why not). A run that integrated has landed on the default branch, where
    nobody reviews a branch for it, and the next land needs a clean checkout: so what one
    call wrote is committed there, as one commit of that one file. Any other learning stays
    uncommitted, because a commit changes what every run of the team reads, and that is the
    decision of the caller. (None, None) says that nothing was tried."""
    if run is None or not run.integrated:
        return None, None
    if not in_repo_history(path):
        return None, "git does not keep the learnings file"
    repo = Repo(path.parent)
    root, held, default = repo.work_tree, repo.current_branch, repo.default_branch
    if held in ("", "HEAD") or held != default:
        return None, f"the checkout of the learnings file is on {'a detached HEAD' if held in ('', 'HEAD') else held}, not {default}"
    message = commit_message(run.slug, path.resolve().relative_to(Path(root).resolve()), added, replaced)
    for args in (("add", "--", str(path)), ("commit", "-q", "-m", message, "--", str(path))):
        r = git(*args, cwd=root)
        if r.returncode != 0:
            return None, (r.stderr or r.stdout).strip() or f"git {args[0]} failed"
    return gitout("rev-parse", "--short", "HEAD", cwd=root), None


def check(path, to_write):
    """Refuse the whole call before anything is written: an entry that a later run cannot
    act on, a title named twice, or a recorded title that the entry does not replace."""
    if not to_write:
        raise ClerkError("no entry to write")
    for n, e in enumerate(to_write, 1):
        missing = [f for f in FIELDS if not e.get(f)]
        if missing:
            raise ClerkError(f"entry {n} misses {', '.join(missing)} — every field of the block is required, "
                             f"because an entry without one is the entry a later run cannot act on")
        if e["type"] not in TYPES:
            raise ClerkError(f"entry {n} has the type {e['type']!r}; the types are {', '.join(TYPES)}")
    titles = [e["title"] for e in to_write]
    twice = sorted({t for t in titles if titles.count(t) > 1})
    if twice:
        raise ClerkError(f"the entries name {', '.join(repr(t) for t in twice)} more than once")
    present = set(existing_titles(path))
    taken = [e["title"] for e in to_write if e["title"] in present and not e.get("replace")]
    if taken:
        raise Refusal({"ok": False, "reason": "duplicate-title", "recorded": taken,
                       "detail": "already recorded. Dedup on substance is yours to judge — read it with "
                                 "`clerk learn index`, then either fold your wording into it with replace "
                                 "or give this one its own title"})


def record(situation, path, to_write, feature=""):
    """Write each entry of one call, and commit them all as one commit when the run landed
    on the default branch."""
    check(path, to_write)
    added, replaced = [], []
    for e in to_write:
        if add(path, e["type"], e["title"], e["learning"], e["apply_when"], str(e.get("task") or ""),
               feature, bool(e.get("replace"))):
            replaced.append(e["title"])
        else:
            added.append(e["title"])
    committed, not_committed = commit_learnings(path, added, replaced, situation.run)
    tracked = in_repo_history(path)
    return {"ok": True, "path": str(path), "written": [e["title"] for e in to_write],
            "replaced": replaced, "entries": len(existing_titles(path)),
            "in_tree": tracked, "committed": committed,
            **({"not_committed": not_committed} if not_committed else {}),
            "note": (f"the run landed on the default branch, so what this call wrote is committed there "
                     f"as {committed}, one commit with the other commits of the run" if committed else
                     "this file is in the repo and not ignored, so committing it is what makes "
                     "teammates inherit the learning — and leaving it uncommitted leaves the "
                     "tree dirty for the next run" if tracked else
                     "git will not keep this file — it is ignored, or outside the repo — so "
                     "nothing here dirties the tree and nothing here reaches a teammate")}


def existing_titles(path):
    if not path.is_file():
        return []
    return [m.group(1) for line in path.read_text().splitlines() if (m := TITLE.match(line))]


def entries(path):
    """Each recorded entry as (title, field dict, raw block)."""
    if not path.is_file():
        return []
    lines = path.read_text().splitlines(keepends=True)
    starts = [i for i, l in enumerate(lines) if TITLE.match(l)]
    out = []
    for n, i in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else len(lines)
        block = "".join(lines[i:end])
        fields = {m.group(1).strip().lower().replace(" ", "_"): m.group(2).strip()
                  for m in FIELD.finditer(block)}
        out.append((TITLE.match(lines[i]).group(1), fields, block.rstrip("\n")))
    return out


def index(path):
    """Each entry's title, type and apply-when: what picking needs, without the bodies."""
    return [{"title": ttl, "type": f.get("type"), "apply_when": f.get("apply_when"),
             "recorded": f.get("recorded"), "observed": f.get("observed")}
            for ttl, f, _ in entries(path)]


def matching(rows, terms):
    """The rows whose title or apply-when names one of `terms`, those naming more first.

    The index grows with the file — 119 and 247 entries in the two repos measured, 31 and
    56 KB — and a run reads it into a context every later turn pays for again. A term
    matches at the start of a word, so `jira` finds `Jira` and `jira-link` and not the
    middle of `casejira`: a package name is how an apply-when names its area."""
    pats = [re.compile(r"(?<![A-Za-z0-9])" + re.escape(t), re.I) for t in terms]
    scored = []
    for i, r in enumerate(rows):
        text = f"{r.get('title') or ''} {r.get('apply_when') or ''}"
        n = sum(1 for p in pats if p.search(text))
        if n:
            scored.append((-n, i, r))
    return [r for _, _, r in sorted(scored, key=lambda s: s[:2])]


def show(path, titles):
    """(the blocks of the titles found, the titles not found)."""
    by_title = {ttl: block for ttl, _, block in entries(path)}
    return {t: by_title[t] for t in titles if t in by_title}, [t for t in titles if t not in by_title]


def cut(path, title):
    """Remove one entry, returning its block or None."""
    lines = path.read_text().splitlines(keepends=True)
    starts = [i for i, l in enumerate(lines) if (m := TITLE.match(l)) and m.group(1) == title]
    if not starts:
        return None
    start = starts[0]
    end = next((i for i in range(start + 1, len(lines)) if TITLE.match(lines[i])), len(lines))
    block = "".join(lines[start:end])
    path.write_text("".join(lines[:start]) + "".join(lines[end:]))
    return block.rstrip("\n")


def drop(path, title):
    """Remove the entry of `title`, and return its block."""
    if not path.is_file():
        raise ClerkError(f"no learnings file at {path}", 1)
    block = cut(path, title)
    if block is None:
        raise Refusal({"ok": False, "reason": "no-such-title", "title": title,
                       "detail": "nothing recorded under that title; read `clerk learn index` for what is there"})
    return block


def add(path, kind, title, learning, apply_when, task="", feature="", replace=False):
    """Append the entry, or rewrite the one of the same title with `replace`. Returns whether
    it replaced one. `check` refuses a recorded title that the entry does not replace."""
    titles = existing_titles(path)

    # The dash joins two parts, so it only belongs when there are two. A run that names
    # its feature and not a task is ordinary — the learning came from the whole of it
    # rather than one step — and it was rendering as "Observed: — US-014", which reads
    # like the task number went missing.
    observed = " — ".join(x for x in [f"task {task}" if task else "", feature] if x) or "this run"

    block = (f"\n## {title}\n"
             f"- Type: {kind}\n"
             f"- Recorded: {datetime.now(timezone.utc).strftime('%Y-%m-%d')}\n"
             f"- Observed: {observed}\n"
             f"- Learning: {learning}\n"
             f"- Apply when: {apply_when}\n")

    path.parent.mkdir(parents=True, exist_ok=True)
    if replace and title in titles:
        lines = path.read_text().splitlines(keepends=True)
        starts = [i for i, l in enumerate(lines) if (m := TITLE.match(l)) and m.group(1) == title]
        start = starts[0]
        end = next((i for i in range(start + 1, len(lines)) if TITLE.match(lines[i])), len(lines))
        path.write_text("".join(lines[:start]) + block.lstrip("\n") + "".join(lines[end:]))
        return True
    if not path.is_file():
        path.write_text(HEADER)
    with path.open("a") as fh:
        fh.write(block)
    return False
