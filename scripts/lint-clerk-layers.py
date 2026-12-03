#!/usr/bin/env python3
"""Check that the Python clerk keeps its layers.

Each file of clerk sits in one layer, from the top down:

    entry        bin/clerk, the dispatcher
    commands     bin/clerk-<name>: the arguments and the replies of one command
    procedures   lib/clerk/procedures/: the work of the commands, and the step table
    domain       lib/clerk/domain/: a record, and the rules over it
    adapters     lib/clerk/adapters/: the code reader, the mutants tool, the harness
    base         lib/clerk/base/: git, replies, arguments, settings, and the claim value

The folder of a module is its layer. A file can use the files of its own layer and of the
layers below it, and never a file of a layer above. The rules:

    layer       every module of the package is in the folder of a layer
    import-up   no import, also not inside a function, names a file of a higher layer
    cycle       the top-level imports of the modules have no cycle
    exit        a module does not end the process (die, emit, sys.exit, os._exit, exit),
                except in ALLOWED_EXITS and under `if __name__ == "__main__":`
    git         only clerk.base.lib runs git; the others call its git, gitout or git_ok
    process     no file starts a clerk command as a process, except in ALLOWED_PROCESS
    main        the dispatcher and each command define main(argv) and end in
                call_main(main)
    command-import  a command imports nothing from the domain or the adapters, except
                the names in COMMAND_IMPORTS: a procedure does the work
    command-write   a command writes no ledger itself: it calls no save(), and no
                method of a run that writes (RUN_WRITES)
    repo-fact   only clerk.base.repo asks git for a fact of a checkout that a member of
                Repo gives (REPO_FACTS); the others read that member
    adapter-ledger  an adapter reads no ledger: no reader of clerk.base.repo, no member
                of Repo that finds a run, and no run.json (LEDGER_NAMES)

Usage: scripts/lint-clerk-layers.py [<dot-local dir>], the folder that holds bin/ and lib/
"""

import ast
import sys
from pathlib import Path

ENTRY, COMMANDS, PROCEDURES, DOMAIN, ADAPTERS, BASE = range(6)
NAMES = ["entry", "commands", "procedures", "domain", "adapters", "base"]
FOLDERS = {"procedures": PROCEDURES, "domain": DOMAIN, "adapters": ADAPTERS, "base": BASE}

# The functions of a module that can end the process, and why.
ALLOWED_EXITS = {
    "clerk.base.lib": {"die", "emit", "call_main", "Parser.error", "usage_if_asked", "take_verb"},  # how a command ends
    "clerk.procedures.render": {"Out.final"},  # the summary that a round's process ends on
    "clerk.procedures.audit_runner": {"drive.on_signal", "relay.leave", "_detach"},  # the runner's own process
}

# The functions that start a clerk command as a process, and why.
ALLOWED_PROCESS = {
    "clerk": {"main", "run_logged"},  # the dispatcher finds and runs each command
    "clerk.procedures.steps": {"command_usage"},  # reads the usage of a command from its --help
}

# The names that a command can import from the domain or the adapters, and why.
COMMAND_IMPORTS = {
    "clerk.domain.situation": {"Situation", "prepare"},  # what one call sees, and the facts `clerk prepare` prints
}

RUN_WRITES = {"mark", "record_claim", "put", "write", "append"}

# Each run of git arguments that asks for a fact of a checkout, and the member of Repo that
# gives it. A call matches when its constant arguments hold the run in order, side by side.
REPO_FACTS = [
    (("--show-toplevel",), "Repo.work_tree"),
    (("--git-common-dir",), "Repo.common_dir"),
    (("--absolute-git-dir",), "Repo.git_dir"),
    (("--show-current",), "Repo.current_branch"),
    (("--abbrev-ref", "HEAD"), "Repo.current_branch"),
    (("--git-path",), "a member of Repo"),
    (("merge-base", "HEAD"), "Repo.merge_base or Repo.merge_base_with"),
]

GIT_CALLS = {"git", "gitout", "git_ok"}

# The readers of the ledger in clerk.base.repo, and the members of Repo that find a run.
LEDGER_NAMES = {"ledger_dir", "ledger_read", "ledger_log", "run_section", "runs_dir", "open_runs",
                "named_ledger", "request_from_ledger", "ledger_breakdown"}

EXITS = {"die", "emit", "sys.exit", "os._exit", "exit"}


def files_in(root):
    bin_dir, lib = root / "bin", root / "lib"
    out = [bin_dir / "clerk"] if (bin_dir / "clerk").is_file() else []
    out += sorted(p for p in bin_dir.glob("clerk-*") if p.is_file())
    out += sorted(p for p in (lib / "clerk").rglob("*.py") if p.name != "__init__.py")
    return out


def name_of(path, root):
    """The name a file is imported by: a module as its dotted name, the dispatcher and
    each command as its file name."""
    if path.suffix != ".py":
        return path.name
    return ".".join(path.relative_to(root / "lib").with_suffix("").parts)


def layer_of(name):
    if name == "clerk":
        return ENTRY
    if name.startswith("clerk-"):
        return COMMANDS
    parts = name.split(".")
    if len(parts) == 3 and parts[0] == "clerk" and parts[1] in FOLDERS:
        return FOLDERS[parts[1]]
    return None


def targets_of(node):
    """The clerk modules that an import names: `from clerk.domain import ledger` names the
    module clerk.domain.ledger."""
    if isinstance(node, ast.Import):
        out = [a.name for a in node.names]
    elif isinstance(node, ast.ImportFrom) and node.module:
        if node.module == "clerk" or (node.module.startswith("clerk.") and node.module.count(".") == 1):
            out = [f"{node.module}.{a.name}" for a in node.names]
        else:
            out = [node.module]
    else:
        return []
    return [t for t in out if t.startswith("clerk.")]


def call_name(call):
    f = call.func
    if isinstance(f, ast.Name):
        return f.id
    if isinstance(f, ast.Attribute) and isinstance(f.value, ast.Name):
        return f"{f.value.id}.{f.attr}"
    return None


def repo_fact(call):
    """(the arguments, the member of Repo) when a call of git asks for a fact that Repo
    gives, else None."""
    if call_name(call) not in GIT_CALLS:
        return None
    args = tuple(a.value if isinstance(a, ast.Constant) and isinstance(a.value, str) else None
                 for a in call.args)
    for run, member in REPO_FACTS:
        if any(args[i:i + len(run)] == run for i in range(len(args))):
            return " ".join(run), member
    return None


def ledger_read(node):
    """The text of a node when it reads the ledger: an import of a reader, a member of
    Repo that finds a run, or the name of the file of a run. None for any other node."""
    if isinstance(node, ast.ImportFrom) and node.module == "clerk.base.repo":
        names = [a.name for a in node.names if a.name in LEDGER_NAMES]
        return f"the import of {', '.join(names)}" if names else None
    if isinstance(node, ast.Attribute) and node.attr in LEDGER_NAMES:
        return ast.unparse(node)
    if isinstance(node, ast.Constant) and isinstance(node.value, str) and node.value.endswith("run.json"):
        return repr(node.value)
    return None


def ledger_write(call):
    """The text of the call when it writes a ledger: a save(), or a method of a run that
    writes. None for any other call."""
    f = call.func
    if not isinstance(f, ast.Attribute):
        return None
    owner = f.value.attr if isinstance(f.value, ast.Attribute) else getattr(f.value, "id", None)
    if f.attr == "save" or (f.attr in RUN_WRITES and owner == "run"):
        return ast.unparse(f)
    return None


def walk(tree):
    """(node, the qualified name of the function around it, whether it is under
    `if __name__ == "__main__":`) for every node."""
    def main_guard(node):
        t = node.test
        return (isinstance(node, ast.If) and isinstance(t, ast.Compare) and isinstance(t.left, ast.Name)
                and t.left.id == "__name__")

    def visit(node, scope, guarded):
        for child in ast.iter_child_nodes(node):
            inner = scope + [child.name] if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) \
                else scope
            yield child, ".".join(inner), guarded
            yield from visit(child, inner, guarded or (isinstance(child, ast.If) and main_guard(child)))
    yield from visit(tree, [], False)


def command_imports(node, rel, name):
    """The findings of one import in a command: each name from the domain or the adapters
    that COMMAND_IMPORTS does not allow."""
    out = []
    for target in targets_of(node):
        to = layer_of(target)
        if to not in (DOMAIN, ADAPTERS):
            continue
        if isinstance(node, ast.ImportFrom) and node.module == target:
            what = [f"{a.name} from {target}" for a in node.names if a.name not in COMMAND_IMPORTS.get(target, ())]
        else:
            what = [f"the module {target}"]
        out += [f"{rel}:{node.lineno}: command-import: {name} imports {w} ({NAMES[to]}); "
                f"call a procedure that does the work" for w in what]
    return out


def check(root):
    findings = []
    files = files_in(root)
    top_imports = {}
    for path in files:
        name, rel = name_of(path, root), str(path.relative_to(root))
        layer = layer_of(name)
        if layer is None:
            findings.append(f"{rel}:1: layer: {name} is in no layer; put it in lib/clerk/<"
                            f"{'|'.join(FOLDERS)}>/")
            continue
        tree = ast.parse(path.read_text(), filename=rel)
        top_imports[name] = set()
        for node, scope, guarded in walk(tree):
            targets = targets_of(node)
            if layer == COMMANDS and targets:
                findings += command_imports(node, rel, name)
            for target in targets:
                if node in tree.body and layer > COMMANDS:
                    top_imports[name].add(target)
                to = layer_of(target)
                if to is not None and to < layer:
                    findings.append(f"{rel}:{node.lineno}: import-up: {name} ({NAMES[layer]}) imports {target} "
                                    f"({NAMES[to]}), a layer above it")
            read = ledger_read(node) if layer == ADAPTERS else None
            if read:
                findings.append(f"{rel}:{node.lineno}: adapter-ledger: {name} reads the ledger with {read}; "
                                f"a rule over the records of a run belongs in the domain")
            if not isinstance(node, ast.Call):
                if isinstance(node, ast.List) and node.elts and isinstance(node.elts[0], ast.Constant) \
                        and node.elts[0].value == "git" and name != "clerk.base.lib":
                    findings.append(f"{rel}:{node.lineno}: git: runs git directly; call git, gitout or git_ok of clerk.base.lib")
                continue
            called = call_name(node)
            fact = repo_fact(node) if name != "clerk.base.repo" else None
            if fact:
                findings.append(f"{rel}:{node.lineno}: repo-fact: {scope or 'the module'} asks git for "
                                f"{fact[0]}; read {fact[1]}")
            written = ledger_write(node) if layer == COMMANDS else None
            if written:
                findings.append(f"{rel}:{node.lineno}: command-write: {scope or name} writes the ledger with "
                                f"{written}; move the write into a procedure")
            if layer > COMMANDS and called in EXITS and not guarded \
                    and scope not in ALLOWED_EXITS.get(name, ()):
                findings.append(f"{rel}:{node.lineno}: exit: {scope or 'the module'} calls {called}; "
                                f"raise ClerkError or Refusal, and let call_main end the command")
            starts = called == "plugin_bin" or any(
                isinstance(a, ast.List) and a.elts and (
                    (isinstance(a.elts[0], ast.Call) and call_name(a.elts[0]) == "str" and a.elts[0].args
                     and isinstance(a.elts[0].args[0], ast.Name) and a.elts[0].args[0].id == "CLERK")
                    or (isinstance(a.elts[0], ast.Name) and a.elts[0].id == "CLERK")
                    or (isinstance(a.elts[0], ast.Constant) and str(a.elts[0].value).startswith("clerk")))
                for a in node.args)
            if starts and scope.split(".")[0] not in ALLOWED_PROCESS.get(name, ()):
                findings.append(f"{rel}:{node.lineno}: process: {scope or 'the module'} starts a clerk command as a "
                                f"process; import the module that holds its work")
        if layer <= COMMANDS:
            mains = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "main"]
            if not mains or [a.arg for a in mains[0].args.args] != ["argv"]:
                findings.append(f"{rel}:1: main: {name} defines no main(argv)")
            guard = [n for n in tree.body if isinstance(n, ast.If) and "__name__" in ast.dump(n.test)]
            if not guard or not any(isinstance(c, ast.Call) and call_name(c) == "call_main"
                                    and [getattr(a, "id", None) for a in c.args] == ["main"]
                                    for c in ast.walk(guard[0])):
                findings.append(f"{rel}:1: main: {name} does not end in call_main(main)")

    seen, cycles = set(), set()

    def visit(node, path):
        for nxt in sorted(top_imports.get(node, ())):
            if nxt in path:
                cycle = path[path.index(nxt):]
                cycles.add(" -> ".join(cycle + [nxt]))
            elif (node, nxt) not in seen:
                seen.add((node, nxt))
                visit(nxt, path + [nxt])
    for start in sorted(top_imports):
        visit(start, [start])
    findings += [f"{c.split(' -> ')[0]}:1: cycle: {c}" for c in sorted(cycles)]
    return files, findings


def main(argv):
    root = Path(argv[0]) if argv else Path(__file__).resolve().parent.parent / "link" / "common" / "dot-local"
    files, findings = check(root)
    for f in findings:
        print(f)
    if findings:
        print(f"clerk layers: {len(findings)} finding(s) in {len(files)} files", file=sys.stderr)
        return 1
    print(f"clerk layers: {len(files)} files clean")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
