"""The guidelines that a run reads: which files a language needs, and the sections of a
file by the concept that each one declares. The command clerk-guidelines says why.
"""

import json
import re
import subprocess
from dataclasses import dataclass
from pathlib import Path

from clerk.base.lib import ClerkError
from clerk.base.repo import repo

DEFAULT_ROOT = Path.home() / ".config" / "ai" / "guidelines"

HEADING = re.compile(r"^## +(.*?)\s*$")
USE_WHEN = re.compile(r"^> *Use when: *(.*?)\s*$", re.I)
CONCEPT_MARKER = re.compile(r"^<!--\s*concept:\s*([a-z0-9-]+)\s*-->")

# The caller patterns, as concepts. `--caller ui` is sugar for `--concept caller-ui`,
# kept because which caller a component has is a per-task judgment rather than a fixed
# part of any role's reading.
CALLERS = {c: f"caller-{c}" for c in ("ui", "inbound", "outbound", "async", "exported")}

# What a run in each language must have loaded, in the order it reads best. A language
# with no entry here is named in `unknown_languages` rather than quietly given nothing,
# because a bundle that is absent reads the same as a language that needs no guidelines.
LANGUAGE_FILES = {
    "Go": ["go/testing-patterns.md", "go/naming-patterns.md",
           "go/architecture-principles.md", "go/development-workflow.md"],
    "JavaScript/TypeScript": ["javascript/testing-patterns.md", "javascript/naming-patterns.md",
                              "javascript/architecture-principles.md",
                              "javascript/development-workflow.md"],
    "Elixir": ["elixir/testing-patterns.md", "elixir/naming-patterns.md",
               "elixir/architecture-principles.md", "elixir/project-structure.md",
               "elixir/development-workflow.md", "elixir/phoenix-patterns.md",
               "elixir/ecto-oban-patterns.md"],
}

# Asked for by flag, because whether a task touches the DOM or shared state is the
# caller's judgment and not a property of the repo.
OPTIONAL_FILES = {
    "dom": "javascript/dom-patterns.md",
    "state": "javascript/state-management.md",
}

ALWAYS = ["testing/caller-patterns.md", "comments.md", "naming.md"]

# What a run must have loaded when it names no concept and no caller: how to find its caller
# pattern and the quick reference, and from its language's testing guideline what to test,
# the unit of behaviour and the assertions. Naming a concept asks for that instead.
DEFAULT_CALLER_CONCEPTS = ["identify-caller", "caller-quick-reference"]
DEFAULT_TESTING_CONCEPTS = ["what-to-test", "unit-of-behavior", "assertions"]

# The guidelines that declare concepts, and so are read in parts. Everything else is
# short enough that slicing would cost a heading map to save nothing, and arrives whole.
# Membership is explicit rather than inferred from the filename: `cue/testing-patterns.md`
# matches the same suffix, declares no concepts, and is meant to arrive whole.
SLICED = {"testing/caller-patterns.md", "testing/patterns.md",
          "go/testing-patterns.md", "javascript/testing-patterns.md",
          "elixir/testing-patterns.md"}


# tree-sitter's markdown grammar, via ast-grep. `atx_h2_marker` matches only a genuine
# `##` — a line inside a fenced block is example content, and the grammar knows the
# difference where a regex cannot. Two guidelines contain exactly that: a fenced review
# template in domain-modeling.md and one in event-driven-patterns.md, each of which the
# regex reads as a section boundary and splits on.
AST_GREP_RULE = "id: h2\nlanguage: md\nrule: {kind: atx_h2_marker}"


def h2_lines_for(paths):
    """{path: [line index, ...]} for real `## ` headings, or None if ast-grep cannot say.

    One call for the whole plan rather than one per file. None means fall back — the
    regex is worse but it is what a machine without ast-grep has.
    """
    if not paths:
        return {}
    try:
        r = subprocess.run(["ast-grep", "scan", "--json=compact", "--inline-rules",
                            AST_GREP_RULE, *paths], capture_output=True, text=True)
    except OSError:
        return None
    if r.returncode != 0 or not r.stdout.strip():
        return None
    try:
        found = {}
        for m in json.loads(r.stdout):
            found.setdefault(m["file"], []).append(m["range"]["start"]["line"])
    except (ValueError, KeyError, TypeError):
        return None
    return {f: sorted(v) for f, v in found.items()}


def headings(lines, h2=None):
    """Every `## ` heading as (name, start_index, end_index), bounds over `lines`.

    `h2` is the line list ast-grep resolved. Falling back when it is empty but the file
    plainly has headings is deliberate: a parse that returns nothing for a file full of
    `##` has gone wrong, and emitting a guideline with no sections at all is the failure
    that is hardest to notice downstream.
    """
    marks = [(m.group(1), i) for i, line in enumerate(lines) if (m := HEADING.match(line))]
    if h2 is not None and (h2 or not marks):
        keep = set(h2)
        marks = [(n, i) for n, i in marks if i in keep]
    out = []
    for pos, (name, start) in enumerate(marks):
        end = marks[pos + 1][1] if pos + 1 < len(marks) else len(lines)
        out.append((name, start, end))
    return out


def concepts_in(sections, lines):
    """{concept: (heading, start, end)} — what this guideline declares it carries.

    The marker is the contract and the heading above it is prose, so rewording,
    requalifying or renumbering a heading moves nothing a consumer depends on.
    """
    found = {}
    for name, start, end in sections:
        for line in lines[start + 1:min(start + 4, end)]:
            if (m := CONCEPT_MARKER.match(line.strip())):
                found[m.group(1)] = (name, start, end)
                break
    return found


def find_heading(sections, spelling):
    """--section FILE:HEADING, for a section that declares no concept."""
    for name, start, end in sections:
        if name.lower().startswith(spelling.lower()):
            return name, start, end
    return None


def section_index(sections, lines):
    """The section list, computed from the headings rather than read from the file.

    A stored index is a second copy of the headings kept in step by hand, and it went
    stale in the one way nothing notices: it was addressed by a literal line range, so a
    range that no longer covered the table dropped rows with nothing to say they were
    missing. Deriving it means there is no copy to drift.

    Each section may carry a `> Use when:` line of its own, which travels with the
    section through any edit that moves or renames it.
    """
    rows = []
    for name, start, end in sections:
        note = ""
        for line in lines[start + 1:min(start + 4, end)]:
            if (m := USE_WHEN.match(line.strip())):
                note = m.group(1)
                break
        rows.append((name, note))
    if not rows:
        return None
    if any(n for _, n in rows):
        body = "".join(f"| {name} | {note} |\n" for name, note in rows)
        return "| Section | Use when |\n|---|---|\n" + body
    return "".join(f"- {name}\n" for name, _ in rows)


def emit_whole(path, lines, out):
    out.append(f"\n<!-- {path} — whole file -->\n")
    out.append("".join(lines))


def emit_sections(path, lines, wanted, out, resolved, literals=(), h2=None):
    """Emit the sections this file declares for `wanted`, plus any `literals` by heading.

    A concept this file does not carry is not an error — `assertions` lives in the
    testing guidelines and not in caller-patterns, and both are in the same plan. What
    counts as missing is a concept no file in the plan carried at all, which the caller
    settles after every file has been read.
    """
    sections = headings(lines, h2)
    index = section_index(sections, lines)
    if index:
        out.append(f"\n<!-- {path} — every section it has; ask for one with --concept -->\n")
        out.append(index)
    available = concepts_in(sections, lines)
    seen = set()
    for concept in wanted:
        if concept not in available or concept in resolved:
            continue
        name, start, end = available[concept]
        if name in seen:
            continue
        seen.add(name)
        resolved.add(concept)
        out.append(f"\n<!-- {path} § {name}  (concept: {concept}) -->\n")
        out.append("".join(lines[start:end]).rstrip() + "\n")
    for spelling in literals:
        hit = find_heading(sections, spelling)
        if not hit:
            continue
        name, start, end = hit
        if name in seen:
            continue
        seen.add(name)
        resolved.add(f"{path}:{spelling}")
        out.append(f"\n<!-- {path} § {name} -->\n")
        out.append("".join(lines[start:end]).rstrip() + "\n")


def detect_languages(cwd):
    """The same resolver `clerk prepare` reports from, so this agrees with what the rest
    of the run was told. Called here rather than through the command, which resolves
    every other fact a run reads to hand back this one."""
    from clerk.base.settings import detect_languages as detect
    root = repo(cwd).repo_root
    if not root:
        raise ClerkError("not a git repository — pass --language explicitly to skip detection")
    return detect(root)


def project_guidelines(cwd):
    from clerk.base.settings import resolve_project_guidelines
    root = repo(cwd).repo_root
    if not root:
        return None, [], "none"
    paths, source = resolve_project_guidelines(root)
    return Path(root).resolve(), paths, source


@dataclass
class Reading:
    """What required_reading found: the guideline text, and what it could not load."""
    root: Path
    languages: list
    unknown: list
    asked: list
    defaults: bool
    wanted: dict
    resolved: set
    absent: list
    listing: list
    text: str
    project_read: list
    project_absent: list
    project_outside: list
    project_source: str


def required_reading(guidelines_dir=None, languages=(), caller=None, concepts=(), files=(), sections=(),
                     optional=(), only=False, list_only=False):
    """The guideline text that a run must read, and what could not be loaded. `optional`
    names the OPTIONAL_FILES that were asked for. With `list_only`, only the listing is
    filled in."""
    root = Path(guidelines_dir) if guidelines_dir else DEFAULT_ROOT
    if not root.is_dir():
        raise ClerkError(f"no guidelines directory at {root}")

    # --only is the reviewer's mode: name what you want and get that. Detection is
    # skipped too, because a concurrency reviewer in a Go repo wants the concurrency
    # guideline, not everything Go — and being handed the bundle anyway is how a precise
    # request turns back into reading whatever was going.
    if only and not (files or sections or caller):
        raise ClerkError("--only needs at least one --file, --section or --caller to emit")
    languages = [] if only else (list(languages) or detect_languages(Path.cwd()))

    # Ordered, deduped: caller patterns and comments first because they apply whatever
    # the language is, and they are the two an audit most often finds broken.
    # Files that arrived as part of a set get that set's treatment. A file reached ONLY
    # by --section was asked for one section by name, and giving it the bundle's four
    # instead answers a precise request with whatever was going.
    plan = []
    if not only:
        plan.extend(ALWAYS)
    elif caller:
        plan.append("testing/caller-patterns.md")
    for lang in languages:
        for f in LANGUAGE_FILES.get(lang, []):
            if f not in plan:
                plan.append(f)
    # After the language bundle, not before: a concept is taken from the first file in
    # the plan that declares it, so `--file testing/patterns.md` backs up whatever the
    # language guideline does not carry rather than shadowing what it does.
    for f in files:
        if f not in plan:
            plan.append(f)
    for flag, f in OPTIONAL_FILES.items():
        if flag in optional:
            if f not in plan:
                plan.append(f)

    # Split on the FIRST colon only: headings contain them ("Assertion Strictness:
    # Match to What You're Testing"), filenames do not.
    wanted = {}
    for spec in sections:
        rel, sep, heading = spec.partition(":")
        if not sep or not heading.strip():
            raise ClerkError(f"--section {spec!r} needs the form FILE:HEADING")
        wanted.setdefault(rel, []).append(heading.strip())
    for rel in wanted:
        if rel not in plan:
            plan.append(rel)

    unknown = [l for l in languages if l not in LANGUAGE_FILES]

    # Resolve every heading in the plan in one ast-grep call, before reading anything.
    # --list names files and never slices one, so it has no headings to resolve.
    present = [str(root / rel) for rel in plan if (root / rel).is_file()]
    h2_map = None if list_only else h2_lines_for(present)

    # What was asked for, by concept. --caller is the one bit of sugar: which caller a
    # component has is a per-task judgment, not a fixed part of any role's reading.
    asked = list(dict.fromkeys(list(concepts) + ([CALLERS[caller]] if caller else [])))
    defaults = not asked and not only
    if defaults:
        asked = DEFAULT_CALLER_CONCEPTS + (DEFAULT_TESTING_CONCEPTS if any(
            lang in LANGUAGE_FILES for lang in languages) else [])

    out, resolved, absent = [], set(), []
    listing = []
    for rel in plan:
        path = root / rel
        if not path.is_file():
            absent.append(rel)
            continue
        lines = path.read_text().splitlines(keepends=True)

        literals = wanted.get(rel, [])
        # A file is read in parts when something was asked of it by name; otherwise it
        # arrives whole. Sliced files are all long, and a caller that named no concept
        # still gets their index, which says what there is to ask for.
        sliced = rel in SLICED or bool(literals)

        listing.append({"file": rel, "lines": len(lines),
                        "read": "in parts" if sliced else "whole"})
        if list_only:
            continue
        if sliced:
            emit_sections(rel, lines, asked, out, resolved, literals,
                          None if h2_map is None else h2_map.get(str(path), []))
        else:
            emit_whole(rel, lines, out)

    # The project's own review rules, whole, after the guidelines they add to. A path that
    # leaves the repository is never read: the list is data in the repo, not an instruction.
    project_root, project, project_source = (
        (None, [], "none") if only else project_guidelines(Path.cwd()))
    project_read, project_absent, project_outside = [], [], []
    for rel in project:
        path = (project_root / rel).resolve()
        if not path.is_relative_to(project_root):
            project_outside.append(rel)
            continue
        if not path.is_file():
            project_absent.append(rel)
            continue
        lines = path.read_text(errors="replace").splitlines(keepends=True)
        project_read.append(rel)
        listing.append({"file": rel, "lines": len(lines), "read": "whole", "source": project_source})
        if not list_only:
            out.append(f"\n<!-- {rel} — this project's own rules (project_guidelines in "
                       f"{project_source}), whole file -->\n")
            out.append("".join(lines))

    return Reading(root, languages, unknown, asked, defaults, wanted, resolved, absent, listing,
                   "".join(out), project_read, project_absent, project_outside, project_source)
