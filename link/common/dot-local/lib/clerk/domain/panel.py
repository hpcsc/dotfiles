"""The panel of an audit round: which lenses review a diff, and which refuters each finding
gets. A lens is one agent over one angle of one language. The procedures give each lens and
each refuter its prompt."""

import re

from clerk.adapters.mutants import MUTATED_FILE_RE, TEST_PATH_RE
from clerk.domain.audit import Finding

CALLER_PATTERNS = "~/.config/ai/guidelines/testing/caller-patterns.md"

LANG = {
    "Go": {
        "semantic": "go-semantic-reviewer", "guidelines": "go-guidelines-reviewer",
        "concurrency": "go-concurrency-reviewer", "performance": "go-performance-reviewer",
        "tests": "go-test-reviewer",
        "reading": [CALLER_PATTERNS, "~/.config/ai/guidelines/go/testing-patterns.md"],
    },
    "JavaScript/TypeScript": {
        "semantic": "js-semantic-reviewer", "guidelines": "js-guidelines-reviewer",
        "concurrency": "js-concurrency-reviewer", "performance": "js-performance-reviewer",
        "tests": "js-test-reviewer",
        "reading": [CALLER_PATTERNS, "~/.config/ai/guidelines/javascript/testing-patterns.md"],
    },
    "Elixir": {
        "semantic": "elixir-semantic-reviewer", "guidelines": "elixir-guidelines-reviewer",
        "concurrency": "elixir-concurrency-reviewer", "performance": "elixir-performance-reviewer",
        "tests": "test-reviewer",
        "reading": [CALLER_PATTERNS, "~/.config/ai/guidelines/elixir/testing-patterns.md"],
    },
    "Generic": {
        "semantic": "semantic-reviewer", "guidelines": None,
        "concurrency": "concurrency-reviewer", "performance": "performance-reviewer",
        "tests": "test-reviewer",
        "reading": [CALLER_PATTERNS],
    },
}

# One reviewer for every language: what it judges is a path from an input to a harm, which
# no language's conventions decide.
SECURITY_AGENT = "security-reviewer"

LANG_ALIASES = {
    "go": "Go", "golang": "Go",
    "js": "JavaScript/TypeScript", "ts": "JavaScript/TypeScript",
    "javascript": "JavaScript/TypeScript", "typescript": "JavaScript/TypeScript",
    "javascript/typescript": "JavaScript/TypeScript",
    "elixir": "Elixir", "ex": "Elixir",
}

# A language panel costs two or three agents whatever it owns, while what it is worth
# scales with what it owns. The primary language is never folded, however little it has:
# the two high-severity defects in the measured corpus both came out of a two-file diff.
MIN_REMIT = 3

TEST_FILE_RE = re.compile(r"(^|[/_.-])(test|tests|spec|_test\.|\.test\.|\.spec\.)", re.I)

# A refuter's cost is mostly the files it reads into a cold context, and a quality claim
# settled by reading needs no checkout of its own, so claims like that share one reader.
# Measured over three runs, 31 of 88 refuters were one each for such a claim.
QUALITY_BATCH = 8


def canonical_lang(l):
    if l and l in LANG:
        return l
    return LANG_ALIASES.get(str(l or "").strip().lower(), "Generic")


def mutated_files(scope):
    return [f for f in scope.get("files") or [] if MUTATED_FILE_RE.search(f) and not TEST_PATH_RE.search(f)]


def mutant_rows(scope):
    return bool(scope.get("mutants_ran") and (scope.get("mutants") or scope.get("mutants_no_tests")
                                              or scope.get("caller_gaps")))


def remit_for(scope, lang):
    """The changed files written in `lang`, or None when the scope pass filed none under
    it — in which case the lens reviews the whole change set and cannot be excluded on
    ownership it was never given."""
    files = scope.get("files") or []
    owned = []
    for entry in scope.get("by_language") or []:
        if canonical_lang(entry.get("language")) != lang:
            continue
        for f in entry.get("files") or []:
            if f in files and f not in owned:
                owned.append(f)
    return owned or None


def unowned_files(scope):
    """The changed files that no language owns: documentation, CI and release
    configuration, build recipes, fixtures."""
    owned = {f for e in (scope.get("by_language") or []) for f in (e.get("files") or [])}
    return [f for f in (scope.get("files") or []) if f not in owned]


def listed(path, paths):
    """Paths arrive from `clerk fixup mark` repo-relative and from the scope pass however it
    resolved them. Compare by suffix so one form does not silently match nothing."""
    return any(path == p or path.endswith("/" + p) or p.endswith("/" + path) for p in paths)


def _panels(ls):
    return [l for l in ls if re.match(r"^(?:semantic|tests):", l["key"])]


def _narrow(lenses, not_run, scope, lenses_override, fixed_files):
    """Explicit narrowing first, then fix-scoped. Both refuse to narrow to nothing: the
    panel is recomputed from THIS scope, so a lens named here can legitimately be absent
    now, and narrowing to nothing would return a clean audit nobody performed."""
    if lenses_override:
        want = {k.strip() for key in lenses_override for k in str(key).split("+") if k.strip()}
        narrowed = [l for l in lenses if l["key"] in want]
        if narrowed:
            for l in lenses:
                if l not in narrowed:
                    not_run.append(f"{l['key']} — held back: this is a narrowed re-audit of "
                                   f"{', '.join(n['key'] for n in narrowed)}")
            return narrowed, not_run
        return lenses, not_run

    if not fixed_files:
        return lenses, not_run

    # A regression a fix introduces is in the file the fix touched, so the lens owning
    # that file is the one that can see it. Measured over four runs and 47 later-round
    # findings, every one landed in a file some fix had touched.
    def lang_touched(lang):
        remit = remit_for(scope, lang)
        if remit is not None and lang == canonical_lang((scope.get("languages") or ["Generic"])[0]):
            remit = remit + unowned_files(scope)
        return remit is None or any(listed(f, fixed_files) for f in remit)

    def keep(l):
        m = re.match(r"^(?:semantic|tests):(.+)$", l["key"])
        # concurrency, performance and security read the whole diff rather than one
        # language's remit, and are one agent each against a language panel's three.
        return lang_touched(m.group(1)) if m else True

    narrowed = [l for l in lenses if keep(l)]
    # Counted over the language panels alone: the specialists survive every narrowing by
    # construction, so a run whose fixes touched only a file no language owns would
    # otherwise drop every panel and return a near-empty audit that reads like a real one.
    if _panels(narrowed) and len(narrowed) < len(lenses):
        for l in lenses:
            if l not in narrowed:
                not_run.append(f"{l['key']} — held back: nothing this round's fixes touched "
                               f"is owned by it (fixes touched {len(fixed_files)} file(s))")
        return narrowed, not_run
    return lenses, not_run


def refuters_for(finding, depth):
    """How many independent refuters a claim gets. `deep` puts three on anything that
    would matter and takes the majority."""
    return 3 if depth == "deep" and Finding(finding).serious else 1


def needs_tree(finding):
    """Whether a refuter has to mutate a checkout to settle the claim. Runtime claims
    are proved by execution; a quality claim about a test is proved by breaking what the
    test names; every other quality claim cites a rule and a line."""
    return Finding(finding).runtime or bool(
        TEST_PATH_RE.search(str(finding.get("file") or "")))


def batchable(finding, depth):
    """A quality claim not about a test, which one refuter settles by citing a rule and a
    line, without a change to the tree."""
    return (finding.get("nature") == "quality" and not needs_tree(finding)
            and refuters_for(finding, depth) == 1)


def quality_batches(findings, size=QUALITY_BATCH):
    """Claims on one file stay together, because the file is what a reader pays to take in,
    and no batch holds more than `size`."""
    by_file = {}
    for f in findings:
        by_file.setdefault(str(f.get("file") or ""), []).append(f)
    batches, cur = [], []
    for group in by_file.values():
        for i in range(0, len(group), size):
            chunk = group[i:i + size]
            if cur and len(cur) + len(chunk) > size:
                batches.append(cur)
                cur = []
            cur += chunk
    if cur:
        batches.append(cur)
    return batches


class Panel:
    """The lenses and the refuters that one scope needs."""

    def __init__(self, scope):
        self.scope = scope

    def _languages(self):
        """(primary, earned, not_run): the first language of the scope, each language that
        earns a panel with its remit, and why each other language earns none."""
        scope = self.scope
        languages = [canonical_lang(l) for l in (scope.get("languages") or ["Generic"])]
        primary = languages[0] if languages else "Generic"
        earned, not_run = [], []
        for lang in languages:
            remit = remit_for(scope, lang)
            if lang != primary and remit is not None and len(remit) < MIN_REMIT:
                # Named, not silently dropped. These files still travel to every other lens
                # as context, so something wrong in one can still come back in a `note` — but
                # nothing reviewed them for their own sake.
                not_run.append(
                    f"every lens ({lang}) — {lang} owns {len(remit)} changed file(s) here "
                    f"({', '.join(remit)}), too few to earn a panel of its own; read them yourself")
                continue
            earned.append((lang, remit))
        return primary, earned, not_run

    def lenses(self, fixed_files=None, lenses_override=None):
        """(lenses, not_run): one spec for each lens that a round of this diff needs, with
        the kind of prompt that it gets, and why each lens that the diff does not need is
        left out. The guidelines and design lenses are not in a round: see `final_lenses`."""
        scope = self.scope
        primary, earned, not_run = self._languages()
        signals = scope.get("signals") or {}

        # A file no language owns is still where a criterion can land: two rounds passed over
        # a README that documented a step that nothing ran, and a deletion of the section left
        # the suite green. The semantic lens of the first language owns those files, because
        # it also holds the criteria.
        unowned = unowned_files(scope)
        lenses = []
        for lang, remit in earned:
            cfg = LANG[lang]
            first = lang == primary
            # One lens holds every criterion of the breakdown, so that two lenses do not each
            # raise a criterion that the other language delivers.
            lenses.append({"key": f"semantic:{lang}", "agent": cfg["semantic"],
                           "kind": "semantic", "lang": lang,
                           "remit": remit + unowned if first and remit is not None else remit,
                           "unowned": unowned if first else [],
                           "precedents": True, "criteria": first, "isolation": "worktree"})
            owns_test = remit is None or any(TEST_FILE_RE.search(f) for f in remit)
            owns_rows = mutant_rows(scope) and (remit is None or any(f in remit for f in mutated_files(scope)))
            if (signals.get("tests_changed") and owns_test) or owns_rows:
                lenses.append({"key": f"tests:{lang}", "agent": cfg["tests"],
                               "kind": "tests", "lang": lang, "remit": remit,
                               "precedents": True})
            elif signals.get("tests_changed"):
                not_run.append(f"test integrity ({lang}) — tests changed in this diff, "
                               f"but none of them is written in {lang}")

        if signals.get("concurrency"):
            lenses.append({"key": "concurrency", "agent": LANG[primary]["concurrency"],
                           "kind": "specialist", "name": "concurrency", "precedents": True, "isolation": "worktree"})
        else:
            not_run.append("concurrency — the diff does not add or change concurrent code")
        if signals.get("performance"):
            lenses.append({"key": "performance", "agent": LANG[primary]["performance"],
                           "kind": "specialist", "name": "performance", "precedents": True, "isolation": "worktree"})
        else:
            not_run.append("performance — the diff has no I/O, query, unbounded loop or "
                           "hot-path allocation to measure")
        if signals.get("security"):
            lenses.append({"key": "security", "agent": SECURITY_AGENT,
                           "kind": "specialist", "name": "security", "precedents": True, "isolation": "worktree"})
        else:
            not_run.append("security — the diff does not touch sign-in, sessions, credentials, "
                           "permissions, signing, personal data or input from outside")
        if not signals.get("tests_changed") and not any(l["key"].startswith("tests:") for l in lenses):
            not_run.append("test integrity — no test file changed")

        lenses, not_run = _narrow(lenses, not_run, scope, lenses_override, fixed_files)
        return lenses, not_run

    def final_lenses(self):
        """(lenses, not_run) for the final pass: the guidelines lens of each language and the
        design lens, once, after the last round. Their findings are names and structure, and
        a rename touches many lines that a later round would review again."""
        primary, earned, not_run = self._languages()
        signals = self.scope.get("signals") or {}
        lenses = []
        for lang, remit in earned:
            agent = LANG[lang]["guidelines"]
            if agent:
                lenses.append({"key": f"guidelines:{lang}", "agent": agent,
                               "kind": "guidelines", "lang": lang, "remit": remit})
            else:
                not_run.append(f"guidelines ({lang}) — no conventions reviewer exists for {lang}, "
                               f"so its files got no conventions pass")
        if signals.get("design"):
            lenses.append({"key": "design", "agent": LANG["Generic"]["semantic"], "kind": "design", "lang": primary})
        else:
            not_run.append(f"design — {signals.get('design_reason') or 'the change adds or changes no type, function or exported name'}")
        return lenses, not_run

    @property
    def needs_final(self):
        """Whether the final pass has a lens to run. The design lens judges only Go and
        Elixir, and both have a guidelines lens, so the guidelines lenses decide."""
        _, earned, _ = self._languages()
        return any(LANG[lang]["guidelines"] for lang, _ in earned)

    def refuters(self, findings, depth):
        """The refuter jobs for the findings, without their prompts: one or three for each
        finding, and one shared reader for each batch of quality claims settled by reading."""
        shared = [f for f in findings if batchable(f, depth)]
        if len(shared) < 2:
            shared = []
        shared_ids = {f["id"] for f in shared}
        jobs = []
        for f in findings:
            if f["id"] in shared_ids:
                continue
            n = refuters_for(f, depth)
            for i in range(n):
                jobs.append({"id": f["id"] if n == 1 else f"{f['id']}#{i + 1}", "finding_id": f["id"], "agent": None,
                             "isolation": "worktree" if needs_tree(f) else "none", "schema": "VERDICT_SCHEMA",
                             "finding": f, "index": i, "of": n})
        for k, batch in enumerate(quality_batches(shared), 1):
            jobs.append({"id": f"quality-batch-{k}", "finding_ids": [f["id"] for f in batch], "agent": None,
                         "isolation": "none", "schema": "VERDICTS_SCHEMA", "batch": batch})
        return jobs
