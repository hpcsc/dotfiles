"""The decisions of a repository: every tasks/<story>/decisions.md, read, added to, and marked
as reviewed."""

import fcntl
import json
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path

from clerk.base.lib import ClerkError
from clerk.base.repo import archive_path, repo
from clerk.domain.decisions import Decisions

FILE = "decisions.md"


def tasks_dir():
    r = repo()
    home = r.tasks_home or r.repo_root
    if not home:
        raise ClerkError("not a git repository")
    return Path(home) / "tasks"


def folder_of(story):
    """The folder of a story, from its slug, its folder or its plan, live or archived."""
    tasks = tasks_dir()
    given = Path(story)
    if given.is_file():
        given = given.parent
    live = given.resolve() if given.is_dir() else tasks / story
    found = next((p for p in (live, archive_path(live)) if p.is_dir()), None)
    if found is None or tasks.resolve() not in found.resolve().parents:
        raise ClerkError(f"no story at {tasks / story}")
    return found


@contextmanager
def changing(folder):
    """The decisions of a story, written back at the end. The orchestrator adds to the file
    while a person marks one as reviewed, so each change holds the lock."""
    lock = Path(repo().common_dir) / "clerk" / "decisions.lock"
    lock.parent.mkdir(parents=True, exist_ok=True)
    path = folder / FILE
    with open(lock, "a") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        decisions = Decisions(path.read_text() if path.is_file() else f"# Decisions: {folder.name}\n")
        yield decisions
        new = path.with_name(f"{FILE}.tmp")
        new.write_text(decisions.text())
        new.replace(path)


def add_decision(story, entry_text):
    try:
        entry = json.loads(entry_text)
    except json.JSONDecodeError as e:
        raise ClerkError(f"the entry is not valid JSON: {e}")
    if not isinstance(entry, dict):
        raise ClerkError("the entry is one JSON object")
    folder = folder_of(story)
    with changing(folder) as decisions:
        n = decisions.add(entry, datetime.now().strftime("%Y-%m-%d %H:%M"))
    return {"added": n, "file": str(folder / FILE)}


def mark_reviewed(story, entry_id, undo):
    folder = folder_of(story)
    with changing(folder) as decisions:
        decisions.mark_reviewed(entry_id, None if undo else datetime.now().strftime("%Y-%m-%d"))
    return {"id": entry_id, "reviewed": not undo, "file": str(folder / FILE)}


def every_decision(story=None):
    paths = [folder_of(story) / FILE] if story else sorted(tasks_dir().rglob(FILE))
    return [{"story_slug": p.parent.name, "file": str(p), **e}
            for p in paths if p.is_file() for e in Decisions(p.read_text()).entries()]
