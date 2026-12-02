"""The design changes of a run: the base that its code is read from, the built design drawn
against the planned design that the run bound, the notes and the words table that the run
records, the prompt of a design check, and the corrections made after the run finished."""

from pathlib import Path

from clerk.domain.ledger import Run
from clerk.adapters import design_reader
from clerk.base.lib import ClerkError, Refusal, git_ok, gitout
from clerk.domain.planned_design import load_planned, planned_dirs
from clerk.base.repo import ledger_read, now
from clerk.procedures.tasks import open_task


def run_dir(r):
    """The open run's ledger, when this checkout is on the run's branch."""
    ld = r.ledger_dir
    return ld if ld and Path(ld).name == r.current_branch else None


def default_base(r):
    ld = run_dir(r)
    if ld:
        start = design_reader.run_base(ld, r.work_tree)
        if start:
            return start
    if not r.default_branch:
        raise ClerkError("no default branch to compare with — pass --base <ref>")
    base = gitout("merge-base", "HEAD", r.default_branch, cwd=r.work_tree)
    if not base:
        raise ClerkError(f"no merge-base between HEAD and {r.default_branch} — pass --base <ref>")
    return base


def built(r, base=None, head=None, **options):
    """The built design of the code between base and head. The base is the run's base by
    default, and the uses are read for the working tree only, unless options say otherwise.
    A reader that fails ends the command with exit 1."""
    try:
        return design_reader.built(r.work_tree, base or default_base(r), head,
                                  **{"with_uses": head is None, **options})
    except RuntimeError as e:
        raise ClerkError(str(e), 1)


def built_view(r, base=None, head=None):
    title = f"Built design: {head or r.current_branch or 'working tree'}"
    return design_reader.render_built(built(r, base, head), title=title)


def note_design_change(r, name, reason, affects):
    """Record a design change against the open run, with the task in flight."""
    ld = run_dir(r)
    if not ld:
        raise ClerkError("no run is open on this branch — a design change is recorded against a run")
    planned_design = Run(ld).planned_design
    note = planned_design.note(name, reason, open_task(r), affects, now())
    planned_design.save()
    return {"recorded": note["id"], "note": note}


def record_words(r, text):
    ld = run_dir(r)
    if not ld:
        raise ClerkError("no run is open on this branch — the words table belongs to a run's design view")
    planned_design = Run(ld).planned_design
    planned_design.record_words(text.strip() + "\n")
    planned_design.save()
    return {"recorded": "words", "lines": len(text.strip().splitlines())}


def planned_view(r, path=None):
    """The view of the planned design in the file at path, else of the one that the run bound."""
    if path:
        planned, errors = load_planned(path)
        if errors:
            raise Refusal({"read": False, "errors": errors}, 1)
        title = f"Planned design: {Path(path).name}"
    else:
        ld = run_dir(r)
        planned = Run(ld).planned_design.planned if ld else None
        if not planned:
            raise ClerkError("no planned design is bound to a run here — name the file: "
                             "clerk design show --planned <design.yaml>")
        title = f"Planned design: {Path(ld).name}"
    return design_reader.render_planned(planned, title=title)


def changes_view(r):
    """The view of the code against the planned design that the run bound, with each design
    change and its reason."""
    ld = run_dir(r)
    if not ld:
        raise ClerkError("no run is open on this branch — --changes compares the code with the planned design "
                         "a run bound")
    planned_design = Run(ld).planned_design
    planned = planned_design.planned
    base = default_base(r)
    extra = planned_dirs(planned, r.work_tree) if planned else ()
    design = built(r, base, None, with_uses=True, extra_dirs=extra)
    unplanned, absent = planned_design.compare(design)
    view = design_reader.render_changes(design, unplanned, absent, planned_design.notes, planned_design.words,
                                       title=f"Design changes: {Path(ld).name}")
    if not planned:
        view += "\nThe run bound no planned design, so nothing above is compared with one.\n"
    return view


def design_check_prompt(r, change_id):
    """The prompt for the design check of one design change of the run."""
    ld = run_dir(r)
    if not ld:
        raise ClerkError("no run is open on this branch")
    change = Run(ld).planned_design.find_note(change_id)
    if change is None:
        raise ClerkError(f"no design change {change_id} in this run", 1)
    import clerk.procedures.audit_panel as panel
    from clerk.base.settings import detect_languages
    prompts = panel.load_prompts()
    if "lens-design" not in prompts:
        raise ClerkError(f"no lens-design prompt under {panel.prompts_dir()} — set CLERK_AUDIT_PROMPTS or "
                         f"CLERK_METHOD_DIR", 1)
    langs = [panel.canonical_lang(l) for l in detect_languages(r.work_tree)]
    lang = next((l for l in langs if l in panel.NAMING_PATTERNS), "Generic")
    return panel.design_check_prompt(prompts, change, r.head_sha, lang)


def corrections(r, slug=None, head=None):
    """What changed after a finished run handed its branch over: the commits, the files and
    their design, with the planned design and the design changes that the run recorded."""
    if slug:
        ld = str(r.runs_dir / slug) if r.runs_dir else None
        if not ld or not (Path(ld) / "run.json").is_file():
            raise ClerkError(f"no run '{slug}'")
    else:
        ld = r.ledger_dir
        if not ld:
            raise ClerkError("no run belongs to this branch — name it with --run <slug>")
    slug = Path(ld).name
    finished = (ledger_read(Path(ld) / "run.json", {}) or {}).get("finished_commit")
    if not finished:
        raise ClerkError(f"run '{slug}' has no finished commit: it has not finished, or it finished before clerk "
                         f"recorded one", 1)
    head = head or (slug if git_ok("show-ref", "--verify", "--quiet", f"refs/heads/{slug}", cwd=r.work_tree)
                    else "HEAD")
    head_sha = gitout("rev-parse", head, cwd=r.work_tree)
    if not head_sha:
        raise ClerkError(f"'{head}' does not resolve")
    design = built(r, finished, head_sha)
    design.pop("names", None)
    planned_design = Run(ld).planned_design
    return {"run": slug, "finished_commit": finished, "head": head, "head_commit": head_sha,
            "commits": (gitout("log", "--format=%h %s", f"{finished}..{head_sha}", cwd=r.work_tree) or "").splitlines(),
            "files": (gitout("diff", "--name-only", finished, head_sha, cwd=r.work_tree) or "").splitlines(),
            "design": design, "planned": planned_design.planned, "notes": planned_design.notes}
