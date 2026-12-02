import re
from pathlib import Path

from clerk.base.lib import git

RULES = ("comment-plan-position", "test-umbrella", "type-methods-split")


class LintError(Exception):
    pass


# ---------------------------------------------------------------------------
# What to look at
# ---------------------------------------------------------------------------

def diff_range(root, base, staged):
    if staged:
        return ["--cached"]
    if base:
        return [f"{base}...HEAD"]
    for ref in ("origin/HEAD", "origin/main", "origin/master", "main", "master"):
        r = git("merge-base", "HEAD", ref, cwd=root)
        if r.returncode == 0 and r.stdout.strip():
            return [f"{r.stdout.strip()}...HEAD"]
    return ["--cached"]


def normalise(root, p):
    """A path every rule can resolve against root. `./x` and `x` name the same file; an
    absolute path inside the tree is made relative to it, and one outside is left alone —
    `Path(root) / <absolute>` is that absolute path, so it still resolves.

    Spelt out rather than `lstrip("./")`, which strips characters and not a prefix: it eats
    the leading dot of `.github/workflows/ci.yml` and every leading slash of an absolute
    path, leaving a relative path that matches nothing. A rule that silently checks nothing
    is indistinguishable from a rule that found nothing wrong."""
    q = Path(p)
    if q.is_absolute():
        try:
            return str(q.resolve().relative_to(Path(root).resolve()))
        except (ValueError, OSError):
            return str(q)
    s = str(q)
    return s[2:] if s.startswith("./") else s


def changed_files(root, rng):
    r = git("diff", "--name-only", "--diff-filter=ACMR", *rng, cwd=root)
    if r.returncode != 0:
        # Not an empty set. A diff that could not run would otherwise report "clean — 0
        # file(s)" with exit 0, and `clerk finish` would take that as a pass.
        raise LintError(f"git diff {' '.join(rng)} failed: {r.stderr.strip() or 'no reason given'}")
    return [l for l in r.stdout.splitlines() if l]


def added_lines(root, path, rng):
    """(line number in the new file, text) for lines this change introduced. Linting whole
    files instead would report every comment written before the rule existed, which is the
    fastest way to have a check switched off."""
    r = git("diff", "-U0", *rng, "--", path, cwd=root)
    if r.returncode != 0:
        raise LintError(f"git diff {' '.join(rng)} -- {path} failed: {r.stderr.strip() or 'no reason given'}")
    lines, n = [], 0
    for raw in r.stdout.splitlines():
        h = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@", raw)
        if h:
            n = int(h.group(1))
            continue
        if raw.startswith("+++") or raw.startswith("---"):
            continue
        if raw.startswith("+"):
            lines.append((n, raw[1:]))
            n += 1
    return lines


# ---------------------------------------------------------------------------
# comment-plan-position
# ---------------------------------------------------------------------------

LINE_COMMENT = {".go": "//", ".js": "//", ".jsx": "//", ".ts": "//", ".tsx": "//",
                ".java": "//", ".rs": "//", ".c": "//", ".h": "//", ".cpp": "//",
                ".py": "#", ".sh": "#", ".bash": "#", ".zsh": "#", ".rb": "#",
                ".yaml": "#", ".yml": "#", ".ex": "#", ".exs": "#", ".cue": "//"}

STRINGS = re.compile(r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\'|`[^`]*`')

# Standards that read exactly like a ticket id. Without these, every mention of UTF-8 or
# RFC 2616 is reported as a ticket reference.
NOT_A_TICKET = {"UTF", "SHA", "RFC", "ISO", "HTTP", "HTTPS", "MD", "AES", "RSA", "PKCS",
                "IEEE", "ANSI", "ASCII", "UTC", "GMT", "ISBN", "EAN", "SP", "NIST",
                "FIPS", "CVE", "IPV", "TLS", "SSL", "X", "EC", "PBKDF", "HMAC", "BASE"}

PATTERNS = [
    (re.compile(r"\b(?:PR|pr)\s+\d+\b"), "names a pull request"),
    (re.compile(r"\b[Tt]ask\s+\d+\b"), "names a task by its number"),
    (re.compile(r"\b[Ss]tep\s+\d+\b"), "names a step by its number"),
    (re.compile(r"\b[Pp]hase\s+\d+\b"), "names a phase by its number"),
    (re.compile(r"\b[Ww]ave\s+\d+\b"), "names a wave by its number"),
    (re.compile(r"\b(?:deliverable|slice)\s+\d+\b", re.I), "names a deliverable by its position"),
    (re.compile(r"\bdesign\s+(?:note|doc|document)\b", re.I), "cites a design document"),
    (re.compile(r"\bthe\s+new\s+(?:helper|function|func|method|type|struct|interface|field|"
                r"var|variable|param|parameter|arg|argument|file|package|test|case|branch|"
                r"flag|hook|handler|column|table|endpoint|route)\b", re.I),
     "names code as \"the new\" one, which stops being true"),
    (re.compile(r"\b(?:added|removed|renamed|changed|updated)\s+(?:for|the\s+old|in\s+this\s+(?:PR|commit|change))\b", re.I),
     "narrates the change rather than the code"),
]

TICKET = re.compile(r"\b([A-Z][A-Z0-9]{1,9})-(\d+)\b")

HEREDOC_SUFFIXES = {".sh", ".bash", ".zsh"}
# (?<!<) and (?!<): a here-string `<<<word` is not a heredoc and must not open one.
HEREDOC = re.compile(r"(?<!<)<<-?(?!<)\s*(?:'([A-Za-z_][A-Za-z0-9_]*)'"
                     r"|\"([A-Za-z_][A-Za-z0-9_]*)\"|([A-Za-z_][A-Za-z0-9_]*))")


def heredoc_lines(text):
    """Line numbers of heredoc bodies. A `#` there is content the script writes out, not a
    comment — a fixture breakdown with `### Task 1:` headings is the usual case."""
    inside, term, strip_tabs = set(), None, False
    for n, line in enumerate(text.splitlines(), 1):
        if term is not None:
            inside.add(n)
            if (line.lstrip("\t") if strip_tabs else line) == term:
                term = None
            continue
        quoted = [m.span() for m in STRINGS.finditer(line)]
        blanked = STRINGS.sub(lambda m: " " * len(m.group(0)), line)
        comment_at = blanked.find("#")
        for m in HEREDOC.finditer(line):
            if any(a <= m.start() < b for a, b in quoted):
                continue
            if 0 <= comment_at < m.start():
                break
            term = m.group(1) or m.group(2) or m.group(3)
            strip_tabs = m.group(0).startswith("<<-")
            break
    return inside


def new_side_text(root, path, rng):
    """The file as the diff's new side has it: the index under --cached, else HEAD."""
    spec = f":{path}" if rng == ["--cached"] else f"HEAD:{path}"
    r = git("show", spec, cwd=root)
    return r.stdout if r.returncode == 0 else ""


def comment_text(line, marker):
    """The comment part of a line, or None. String literals are stripped first so a URL
    containing // is not read as the start of a comment."""
    stripped = STRINGS.sub(lambda m: " " * len(m.group(0)), line)
    i = stripped.find(marker)
    if i < 0:
        # /* ... */ on one line, the other shape a reviewer would call a comment.
        m = re.search(r"/\*(.*?)\*/", stripped)
        return m.group(1) if m else None
    return line[i + len(marker):]


def check_comments(root, path, rng):
    marker = LINE_COMMENT.get(Path(path).suffix)
    if not marker:
        return []
    out = []
    skip = heredoc_lines(new_side_text(root, path, rng)) if Path(path).suffix in HEREDOC_SUFFIXES else set()
    for n, line in added_lines(root, path, rng):
        if n in skip:
            continue
        text = comment_text(line, marker)
        if not text or not text.strip():
            continue
        for pat, why in PATTERNS:
            m = pat.search(text)
            if m:
                out.append((path, n, "comment-plan-position",
                            f"{why}: \"{m.group(0).strip()}\""))
                break
        else:
            m = TICKET.search(text)
            if m and m.group(1) not in NOT_A_TICKET:
                out.append((path, n, "comment-plan-position",
                            f"cites a ticket id: \"{m.group(0)}\""))
    return out


# ---------------------------------------------------------------------------
# test-umbrella
# ---------------------------------------------------------------------------

GO_TEST = re.compile(r"^func\s+(Test[A-Z]\w*)\s*\(")
CAMEL = re.compile(r"[A-Z][a-z0-9]*")

# Third-person verbs that start a scenario name. Precision matters more than recall here:
# TestUser / TestUserService / TestUserRepo are three types and must not be reported, while
# TestReactorOpensNewCase / TestReactorAttachesToExistingCase are one type's scenarios.
SCENARIO_VERBS = {
    "Opens", "Closes", "Returns", "Creates", "Rejects", "Accepts", "Handles", "Sends",
    "Fails", "Succeeds", "Adds", "Removes", "Updates", "Deletes", "Marks", "Skips",
    "Ignores", "Keeps", "Stops", "Starts", "Emits", "Writes", "Reads", "Parses",
    "Validates", "Attaches", "Detaches", "Sets", "Gets", "Finds", "Lists", "Counts",
    "Applies", "Records", "Reports", "Resolves", "Carries", "Drops", "Allows", "Denies",
    "Refuses", "Raises", "Panics", "Waits", "Retries", "Loads", "Saves", "Stores",
    "Fetches", "Renders", "Formats", "Encodes", "Decodes", "Filters", "Sorts", "Merges",
    "Splits", "Copies", "Moves", "Locks", "Unlocks", "Flushes", "Truncates", "Expires",
}


def check_test_umbrella(root, path):
    if not path.endswith("_test.go"):
        return []
    try:
        text = (Path(root) / path).read_text()
    except OSError:
        return []
    tests = []
    for i, line in enumerate(text.splitlines(), 1):
        m = GO_TEST.match(line)
        if m:
            tests.append((m.group(1), i))
    groups = {}
    for name, ln in tests:
        words = CAMEL.findall(name[len("Test"):])
        if words:
            groups.setdefault(words[0], []).append((name, ln, words))
    out = []
    for head, members in sorted(groups.items()):
        if len(members) < 3:
            continue
        scenarios = [m for m in members if len(m[2]) > 1 and m[2][1] in SCENARIO_VERBS]
        if len(scenarios) < 2:
            continue
        names = ", ".join(m[0] for m in members)
        out.append((path, members[0][1], "test-umbrella",
                    f"{len(members)} top-level tests share Test{head} and read as scenarios "
                    f"({names}) — one Test{head} wrapping them with t.Run is the convention"))
    return out


# ---------------------------------------------------------------------------
# type-methods-split
# ---------------------------------------------------------------------------

# These two see a line, not a declaration, and two idiomatic shapes get past them: a
# grouped `type ( ... )` block, where the names are indented and `type` is on its own
# line, and a generic `type Box[T any]`, where no space follows the name. Both produce a
# FALSE NEGATIVE — the rule reports clean rather than reporting a doubt — so read a clean
# result here as "no split found in the shapes below", not as "no split". Fixing it means
# a go/ast pass, where TypeSpec and FuncDecl.Recv answer both without string handling.
GO_TYPE = re.compile(r"^type\s+(\w+)\s")
GO_METHOD = re.compile(r"^func\s+\(\s*\w*\s*\*?(\w+)")
GENERATED = re.compile(r"^//\s*Code generated .* DO NOT EDIT\.", re.M)
BUILD_TAG = re.compile(r"^//(?:go:build|\s*\+build)", re.M)


def go_package_files(root, path):
    d = (Path(root) / path).parent
    try:
        return sorted(p for p in d.glob("*.go") if not p.name.endswith("_test.go"))
    except OSError:
        return []


def check_type_methods(root, path, seen_pkgs, scope):
    """A method on T living outside T's file. Reported against the file holding the stray
    method, since that is the one to move it out of.

    The whole package has to be read to know where a type is declared, but only splits
    touching a file under review are reported: a package can hold a layout that predates
    this rule, and re-reporting all of it on every unrelated change is how a check gets
    switched off."""
    if not path.endswith(".go") or path.endswith("_test.go"):
        return []
    d = str((Path(root) / path).parent)
    if d in seen_pkgs:
        return []
    seen_pkgs.add(d)

    declared, methods = {}, []
    for f in go_package_files(root, path):
        try:
            text = f.read_text()
        except OSError:
            continue
        # Both exemptions the guideline names: neither can live in the declaring file.
        if GENERATED.search(text) or BUILD_TAG.search(text):
            continue
        for i, line in enumerate(text.splitlines(), 1):
            t = GO_TYPE.match(line)
            if t:
                declared.setdefault(t.group(1), (f.name, i))
                continue
            m = GO_METHOD.match(line)
            if m:
                methods.append((m.group(1), f.name, i))

    # One finding per (stray file, declaring file). Five methods moved out of one type's
    # file is one structural decision and one fix; reporting it five times would bury the
    # rest of the run under a single problem.
    groups = {}
    for recv, fname, ln in methods:
        home = declared.get(recv)
        if home and home[0] != fname:
            g = groups.setdefault((fname, home[0]), {"line": ln, "types": []})
            g["line"] = min(g["line"], ln)
            if recv not in g["types"]:
                g["types"].append(recv)

    out = []
    parent = Path(path).parent
    for (fname, home), g in sorted(groups.items()):
        if str(parent / fname) not in scope and str(parent / home) not in scope:
            continue
        types = ", ".join(g["types"])
        out.append((str(parent / fname), g["line"], "type-methods-split",
                    f"adds methods to {types}, declared in {home} — extract a collaborator "
                    f"with its own name and constructor instead of a second file carrying "
                    f"the same receiver"))
    return out


def files_in(root, base=None, staged=False, paths=()):
    """(the files to lint, the diff range their changed lines come from). Each file is named once:
    overlapping roots on the command line would report every finding in it twice."""
    rng = diff_range(root, base, staged)
    return list(dict.fromkeys(normalise(root, p) for p in (paths or changed_files(root, rng)))), rng


def findings(root, files, rng, rules=RULES):
    """(file, line, rule, message) for each convention that the files break."""
    out, seen_pkgs, scope = [], set(), set(files)
    for f in files:
        if "comment-plan-position" in rules:
            out += check_comments(root, f, rng)
        if "test-umbrella" in rules:
            out += check_test_umbrella(root, f)
        if "type-methods-split" in rules:
            out += check_type_methods(root, f, seen_pkgs, scope)
    return out


def records(found):
    """Findings in the shape `clerk lint --json` prints, ordered by file and line."""
    return [{"file": f, "line": n, "rule": r, "message": m} for f, n, r, m in sorted(found, key=lambda x: (x[0], x[1]))]
