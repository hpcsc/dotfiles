import json
import re
import shutil
import subprocess
from pathlib import Path

from clerk.adapters import design_reader
from clerk.adapters.design_reader import qualified
from clerk.base.lib import gitout
from clerk.base.repo import ledger_read


PLANNED_KEYS = ("design", "reason", "types", "functions", "words", "dependencies")
TYPE_KEYS = ("name", "package", "change", "does", "owns", "fields", "methods")


def string_list(v):
    return isinstance(v, list) and all(isinstance(x, str) for x in v)


def validate_planned(data):
    """What is wrong with a planned design, as sentences. An unknown key is an error: a
    misspelt `type:` would otherwise plan nothing and say nothing."""
    if not isinstance(data, dict):
        return ["the planned design must be a mapping with a `design` key"]
    errors = [f"unknown key `{k}` — the keys are {', '.join(PLANNED_KEYS)}" for k in data if k not in PLANNED_KEYS]
    if data.get("design") not in ("planned", "none"):
        errors.append("`design` must be `planned` or `none`")
    if data.get("design") == "none" and not str(data.get("reason") or "").strip():
        errors.append("`design: none` needs a `reason`: why the story needs no design")
    types = data.get("types") or []
    if not isinstance(types, list):
        errors.append("`types` must be a list")
        types = []
    for i, ty in enumerate(types, 1):
        if not isinstance(ty, dict) or not isinstance(ty.get("name"), str) or not ty.get("name"):
            errors.append(f"type {i} needs a `name`")
            continue
        errors += [f"type `{ty['name']}`: unknown key `{k}`" for k in ty if k not in TYPE_KEYS]
        if ty.get("change") not in ("new", "changed"):
            errors.append(f"type `{ty['name']}`: `change` must be `new` or `changed`")
        for k in ("owns", "fields", "methods"):
            if k in ty and not string_list(ty[k]):
                errors.append(f"type `{ty['name']}`: `{k}` must be a list of names")
    for k in ("functions", "dependencies"):
        if k in data and not string_list(data[k]):
            errors.append(f"`{k}` must be a list of strings")
    words = data.get("words") or []
    if not isinstance(words, list) or not all(isinstance(w, dict) and w.get("concept") and w.get("word") for w in words):
        errors.append("each entry in `words` needs a `concept` and a `word`")
    return errors


def normalise_planned(data):
    types = [{"name": ty["name"], "package": str(ty.get("package") or "").strip("/"), "change": ty["change"],
              "does": ty.get("does") or "", "owns": ty.get("owns") or [], "fields": ty.get("fields") or [],
              "methods": ty.get("methods") or []} for ty in data.get("types") or []]
    words = [{"concept": w["concept"], "word": w["word"], "not": w.get("not") or []} for w in data.get("words") or []]
    return {"design": data["design"], "reason": data.get("reason") or "", "types": types,
            "functions": data.get("functions") or [], "words": words,
            "dependencies": data.get("dependencies") or []}


def load_planned(path):
    """(planned design, errors). The file is YAML, read with yq the way plan.yaml is."""
    if not Path(path).is_file():
        return None, [f"no planned design at {path}"]
    if not shutil.which("yq"):
        return None, ["yq is not installed, and the planned design is YAML"]
    r = subprocess.run(["yq", "-o=json", "-I=0", ".", str(path)], capture_output=True, text=True)
    if r.returncode != 0:
        return None, [f"{path} is not valid YAML: {r.stderr.strip()}"]
    try:
        data = json.loads(r.stdout or "null")
    except json.JSONDecodeError as e:
        return None, [f"{path} did not read as YAML: {e}"]
    errors = validate_planned(data)
    return (None if errors else normalise_planned(data)), errors


def planned_dirs(planned, cwd):
    """The package directories the planned design names that exist in the working tree."""
    return sorted({ty["package"] for ty in planned["types"]
                   if ty["package"] and (Path(cwd) / ty["package"]).is_dir()})


def in_package(where, pkg_dir, pkg_name, name):
    # An Elixir module name is unique in its project, so its directory does not decide.
    return not where or qualified(name) or where in (pkg_dir, pkg_name) or pkg_dir.endswith("/" + where)


def is_planned(planned, pkg_dir, pkg_name, name):
    return any(ty["name"] == name and in_package(ty["package"], pkg_dir, pkg_name, name) for ty in planned["types"])


def planned_exports(planned):
    """Every name the planned design writes down: those are public on purpose, also when
    nothing in this repository uses them yet. Lower case too, for Elixir's functions."""
    text = " ".join([ty["name"] for ty in planned["types"]]
                    + [n for ty in planned["types"] for n in ty["fields"] + ty["methods"]]
                    + planned["functions"])
    return set(re.findall(r"[A-Za-z_]\w*[?!]?", text))


def note_covers(note, name, pkg_dir, pkg_name, owner=None):
    names = {name, f"{pkg_name}.{name}", f"{pkg_dir}.{name}"}
    if owner:
        names |= {f"{owner}.{name}", f"{pkg_name}.{owner}.{name}"}
    return note.get("name") in names


def unplanned_types(planned, design, notes):
    """The new types the planned design does not name and no design change explains."""
    out = []
    for p in design.get("packages") or []:
        for ty in p["types"]:
            if ty["status"] != "new" or is_planned(planned, p["dir"], p["name"], ty["name"]):
                continue
            if any(note_covers(n, ty["name"], p["dir"], p["name"]) for n in notes):
                continue
            out.append({"package": p["dir"], "package_name": p["name"], "name": ty["name"], "file": ty["file"]})
    return out


def absent_types(planned, design, notes):
    """The new types the planned design names that the code read here does not declare,
    and no design change explains."""
    declared = {(p["dir"], p["name"], name) for p in design.get("packages") or [] for name in p["declared"]}
    out = []
    for ty in planned["types"]:
        if ty["change"] != "new":
            continue
        where = ty["package"]
        if any(n == ty["name"] and in_package(where, d, pn, n) for d, pn, n in declared):
            continue
        if any(n.get("name") in (ty["name"], f"{where}.{ty['name']}") for n in notes):
            continue
        out.append(ty)
    return out


def unused_exports(planned, design, notes):
    """The new exported names that nothing outside their package uses, that no struct tag
    or interface accounts for, that the planned design does not name, and that no design
    change explains."""
    planned_names = planned_exports(planned)
    out = []
    for e in design.get("exported") or []:
        if e.get("used_by") or e.get("exempt") or e["name"] in planned_names:
            continue
        if any(note_covers(n, e["name"], e["package"], e["package_name"], e["owner"]) for n in notes):
            continue
        out.append(e)
    return out


def finding(rule, file, name, message):
    return {"rule": rule, "file": file, "name": name, "message": message}


def design_findings(planned, design, notes, last):
    """The design changes that have no reason. A new type is judged at every task. A
    planned type that was never built, and an export nothing uses, are judged at the last
    task only, because until then a later task can still add the type or the caller."""
    out = []
    for u in unplanned_types(planned, design, notes):
        out.append(finding("design-unplanned-type", f"{u['package']}/{u['file']}", u["name"],
                           f"type `{u['name']}` in {u['package']} is not in the planned design — record why "
                           f"with `clerk design note {u['name']} \"<reason>\"`, or change the code"))
    if last:
        for ty in absent_types(planned, design, notes):
            out.append(finding("design-absent-type", ty["package"], ty["name"],
                               f"the planned design names a new type `{ty['name']}` that the code does not "
                               f"declare — build it, or record why with `clerk design note {ty['name']} \"<reason>\"`"))
        for e in unused_exports(planned, design, notes):
            what = f"{e['kind']} `{e['name']}`" + (f" of `{e['owner']}`" if e["owner"] else "")
            if e.get("language") == "elixir":
                message = (f"{what} is public, and no file but {e['file']} names it — make it private "
                           f"with defp, or record why with `clerk design note {e['owner']}.{e['name']} \"<reason>\"`")
            else:
                message = (f"{what} is exported, and nothing outside {e['package']} uses it — make it "
                           f"unexported, or record why with `clerk design note {e['name']} \"<reason>\"`")
            out.append(finding("unused-export", e["package"], e["name"], message))
    return out


def finish_findings(r, side, n):
    """(findings, why the design was not judged) for `clerk finish n` in checkout `r`."""
    ld = r.ledger_dir
    if not ld or Path(ld).name != r.current_branch:
        return [], "no run is open on this branch"
    planned_design = PlannedDesign(ld)
    planned = planned_design.planned
    if not planned:
        return [], "no planned design is bound to the run"
    tasks = json.loads(Path(side).read_text()).get("tasks") or []
    still_open = [t for t in tasks if t.get("done") is not True]
    last = len(still_open) == 1 and still_open[0].get("n") == n
    base = design_reader.run_base(ld, r.work_tree) or gitout("merge-base", "HEAD", r.default_branch or "HEAD", cwd=r.work_tree)
    extra = planned_dirs(planned, r.work_tree) if last else ()
    design = design_reader.built(r.work_tree, base, None, with_uses=last, extra_dirs=extra)
    if design.get("not_checked"):
        return [], design["not_checked"]
    return planned_design.findings(design, last), None


class PlannedDesign:
    def __init__(self, run_dir):
        self.dir = Path(run_dir)
        self.state = ledger_read(self.dir / "design.json", {}) or {}

    @property
    def planned(self):
        return self.state.get("planned")

    @property
    def notes(self):
        return self.state.get("notes") or []

    @property
    def words(self):
        return self.state.get("words")

    def save(self):
        tmp = self.dir / "design.json.tmp"
        tmp.write_text(json.dumps(self.state, indent=2) + "\n")
        tmp.replace(self.dir / "design.json")

    def bind(self, planned, planned_file, at):
        self.state.update({"planned": planned, "planned_file": planned_file, "bound_at": at})
        self.state.setdefault("notes", [])

    def bind_none(self):
        self.state["planned"] = None

    def note(self, name, reason, task, affects, at):
        notes = self.state.setdefault("notes", [])
        note = {"id": f"D{len(notes) + 1}", "name": name, "reason": reason, "task": task,
                "affects": affects, "at": at, "check": None}
        notes.append(note)
        return note

    def find_note(self, note_id):
        return next((n for n in self.notes if n["id"] == note_id), None)

    def confirm(self, note_id, fixed, code_tree, at):
        note = self.find_note(note_id)
        if note is not None:
            note["check"] = {"at": at, "fixed": fixed, "code_tree": code_tree}
        return note

    def record_words(self, table):
        self.state["words"] = table

    def unconfirmed(self, done_tasks):
        """The first design change whose task is done and that no design check has judged."""
        return next((n for n in self.notes
                     if n.get("check") is None and (n.get("task") is None or n["task"] in done_tasks)), None)

    def findings(self, design, last):
        return design_findings(self.planned, design, self.notes, last)

    def compare(self, design):
        """(unplanned types, absent types) of a built design, for the drawing of the changes."""
        planned = self.planned
        if not planned or planned["design"] not in ("planned", "none") or design.get("not_checked"):
            return [], []
        return unplanned_types(planned, design, []), absent_types(planned, design, [])
