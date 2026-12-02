#!/usr/bin/env python3
"""Check that the Python clerk keeps its layers.

Each file of clerk sits in one layer, from the top down:

    entry        clerk, the dispatcher
    commands     clerk-<name>: the arguments and the replies of one command
    procedures   the work of the commands, and the step table
    domain       a record, and the rules over it
    adapters     the code reader, the mutants tool, the harness
    base         git, replies, arguments, settings, and the claim value

A file can use the files of its own layer and of the layers below it, and never a file
of a layer above. The rules:

    layer       every clerk file has a layer in LAYERS
    import-up   no import, also not inside a function, names a file of a higher layer
    cycle       the top-level imports of the modules have no cycle
    exit        a module does not end the process (die, emit, sys.exit, os._exit, exit),
                except in ALLOWED_EXITS and under `if __name__ == "__main__":`
    git         only clerk_lib runs git; the others call its git, gitout or git_ok
    process     no file starts a clerk command as a process, except in ALLOWED_PROCESS
    main        the dispatcher and each command define main(argv) and end in
                call_main(main)
    command-import  a command imports nothing from the domain or the adapters, except
                the names in COMMAND_IMPORTS: a procedure does the work
    command-write   a command writes no ledger itself: it calls no save(), and no
                method of a run that writes (RUN_WRITES)

Usage: scripts/lint-clerk-layers.py [<bin dir>]
"""

import ast
import sys
from pathlib import Path

ENTRY, COMMANDS, PROCEDURES, DOMAIN, ADAPTERS, BASE = range(6)
NAMES = ["entry", "commands", "procedures", "domain", "adapters", "base"]

# Every module, by layer. A new module fails `layer` until it is placed here.
LAYERS = {
    "clerk_steps": PROCEDURES, "clerk_run": PROCEDURES, "clerk_land": PROCEDURES, "clerk_tasks": PROCEDURES,
    "clerk_verify": PROCEDURES, "clerk_lint": PROCEDURES, "clerk_learn": PROCEDURES,
    "clerk_fixup": PROCEDURES, "clerk_guidelines": PROCEDURES, "clerk_story": PROCEDURES,
    "clerk_stack": PROCEDURES, "clerk_feature": PROCEDURES, "clerk_design_changes": PROCEDURES,
    "clerk_mutation": PROCEDURES, "clerk_audit_round": PROCEDURES, "clerk_audit_runner": PROCEDURES,
    "clerk_audit_panel": PROCEDURES, "clerk_stats": PROCEDURES, "clerk_progress": PROCEDURES,
    "clerk_method": PROCEDURES, "clerk_render": PROCEDURES, "clerk_durations": PROCEDURES,
    "clerk_ledger": DOMAIN, "clerk_audit": DOMAIN, "clerk_survivors": DOMAIN,
    "clerk_planned_design": DOMAIN, "clerk_evidence": DOMAIN,
    "clerk_design": ADAPTERS, "clerk_mutants": ADAPTERS, "clerk_harness": ADAPTERS,
    "clerk_repo": BASE, "clerk_lib": BASE, "clerk_claim": BASE, "clerk_settings": BASE,
}

# The functions of a module that can end the process, and why.
ALLOWED_EXITS = {
    "clerk_lib": {"die", "emit", "call_main", "Parser.error", "usage_if_asked", "take_verb"},  # how a command ends
    "clerk_render": {"Out.final"},  # the summary that a round's process ends on
    "clerk_audit_runner": {"drive.on_signal", "relay.leave", "_detach"},  # the runner's own process
}

# The functions that start a clerk command as a process, and why.
ALLOWED_PROCESS = {
    "clerk": {"main", "run_logged"},  # the dispatcher finds and runs each command
    "clerk_steps": {"command_usage"},  # reads the usage of a command from its --help
}

# The names that a command can import from the domain or the adapters, and why.
COMMAND_IMPORTS = {
    "clerk_ledger": {"build_ctx", "CALLERS"},  # the context of a call, and the values of --caller
}

RUN_WRITES = {"mark", "record_claim", "put", "write", "append"}

EXITS = {"die", "emit", "sys.exit", "os._exit", "exit"}


def files_in(bin_dir):
    out = [bin_dir / "clerk"] if (bin_dir / "clerk").is_file() else []
    out += sorted(p for p in bin_dir.glob("clerk-*") if p.is_file())
    out += sorted(bin_dir.glob("clerk_*.py"))
    return out


def name_of(path):
    return path.name.removesuffix(".py")


def layer_of(name):
    if name == "clerk":
        return ENTRY
    if name.startswith("clerk-"):
        return COMMANDS
    return LAYERS.get(name)


def call_name(call):
    f = call.func
    if isinstance(f, ast.Name):
        return f.id
    if isinstance(f, ast.Attribute) and isinstance(f.value, ast.Name):
        return f"{f.value.id}.{f.attr}"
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


def check(bin_dir):
    findings = []
    files = files_in(bin_dir)
    top_imports = {}
    for path in files:
        name, rel = name_of(path), path.name
        layer = layer_of(name)
        if layer is None:
            findings.append(f"{rel}:1: layer: {name} has no layer; add it to LAYERS in {Path(__file__).name}")
            continue
        tree = ast.parse(path.read_text(), filename=rel)
        top_imports[name] = set()
        for node, scope, guarded in walk(tree):
            targets = []
            if isinstance(node, ast.Import):
                targets = [a.name for a in node.names]
            elif isinstance(node, ast.ImportFrom) and node.module:
                targets = [node.module]
            if layer == COMMANDS and targets and layer_of(targets[0]) in (DOMAIN, ADAPTERS):
                module = targets[0]
                what = [f"{a.name} from {module}" for a in node.names if a.name not in COMMAND_IMPORTS.get(module, ())] \
                    if isinstance(node, ast.ImportFrom) else [f"the module {module}"]
                for w in what:
                    findings.append(f"{rel}:{node.lineno}: command-import: {name} imports {w} "
                                    f"({NAMES[layer_of(module)]}); call a procedure that does the work")
            for target in (t for t in targets if t.startswith("clerk_")):
                if node in tree.body and layer > COMMANDS:
                    top_imports[name].add(target)
                to = layer_of(target)
                if to is not None and to < layer:
                    findings.append(f"{rel}:{node.lineno}: import-up: {name} ({NAMES[layer]}) imports {target} "
                                    f"({NAMES[to]}), a layer above it")
            if not isinstance(node, ast.Call):
                if isinstance(node, ast.List) and node.elts and isinstance(node.elts[0], ast.Constant) \
                        and node.elts[0].value == "git" and name != "clerk_lib":
                    findings.append(f"{rel}:{node.lineno}: git: runs git directly; call git, gitout or git_ok of clerk_lib")
                continue
            called = call_name(node)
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
    findings += [f"{c.split(' -> ')[0]}.py:1: cycle: {c}" for c in sorted(cycles)]
    return files, findings


def main(argv):
    root = Path(__file__).resolve().parent.parent
    bin_dir = Path(argv[0]) if argv else root / "link" / "common" / "dot-local" / "bin"
    files, findings = check(bin_dir)
    for f in findings:
        print(f)
    if findings:
        print(f"clerk layers: {len(findings)} finding(s) in {len(files)} files", file=sys.stderr)
        return 1
    print(f"clerk layers: {len(files)} files clean")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
