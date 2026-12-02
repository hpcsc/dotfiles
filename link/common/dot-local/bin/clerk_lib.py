"""What every clerk-* plugin does the same way: say who failed, answer in JSON, ask git
and clerk, find a breakdown the way the core does.

Imported by path, not installed: each plugin adds its own directory to sys.path before
`import clerk_lib`, and Path(__file__).resolve() follows the ~/.local/bin symlink back to
this directory, so the import works stowed or not. A plugin is still one executable;
what it stopped being is the only copy of these.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
CLERK = HERE / "clerk"
VERSION = "0.5.0"

# `clerk-lint` → "lint"; clerk-audit, a symlink to clerk-step, answers as "audit". The
# prefix is the core's own: `clerk: <cmd>: <msg>`.
NAME = Path(sys.argv[0]).name
if NAME.startswith("clerk-"):
    NAME = NAME[len("clerk-"):]


def die(msg, code=2):
    print(f"clerk: {NAME}: {msg}", file=sys.stderr)
    sys.exit(code)


def emit(obj, code=0):
    print(json.dumps(obj, indent=2))
    sys.exit(code)


class ClerkError(Exception):
    """The command cannot go on. call_main() prints the message as die() does."""

    def __init__(self, message, code=2):
        super().__init__(message)
        self.code = code


class Refusal(Exception):
    """The command refuses, with a reply that says why. call_main() prints the reply as
    emit() does."""

    def __init__(self, reply, code=3):
        super().__init__(reply.get("reason"))
        self.reply = reply
        self.code = code


def call_main(main):
    """Run a command. main gets the arguments and returns the exit code. A ClerkError or a
    Refusal from any code under it ends the command here, so a module never ends the
    process itself."""
    try:
        code = main(sys.argv[1:])
    except ClerkError as e:
        die(str(e), e.code)
    except Refusal as e:
        emit(e.reply, e.code)
    sys.exit(code)


class Parser(argparse.ArgumentParser):
    """argparse, speaking as `clerk <name>`. Its own errors go through die(), so an
    unknown flag is refused the way every other plugin error is: on stderr, exit 2,
    naming the command rather than the file.

    Three rules differ from argparse's defaults, so that every command reads its
    arguments the same way: a flag is never matched by a prefix of its name, the value of
    a flag can start with `-` (a request can), and an argument can come after a flag."""

    def __init__(self, **kw):
        kw.setdefault("prog", f"clerk {NAME}")
        kw.setdefault("add_help", False)
        kw.setdefault("allow_abbrev", False)
        super().__init__(**kw)
        self.add_argument("-h", "--help", action="store_true")

    def parse_args(self, args=None, namespace=None):
        takes_value = {s for a in self._actions if a.option_strings and a.nargs is None for s in a.option_strings}
        args = list(sys.argv[1:] if args is None else args)
        joined, i = [], 0
        while i < len(args):
            if args[i] in takes_value and i + 1 < len(args) and args[i + 1].startswith("-"):
                joined.append(f"{args[i]}={args[i + 1]}")
                i += 2
            else:
                joined.append(args[i])
                i += 1
        return self.parse_intermixed_args(joined, namespace)

    def error(self, message):
        die(message)


def usage_if_asked(argv, doc, usage=None):
    """Print what the command is and how it is called, then exit, for `-h`/`--help` before
    any parse. `clerk land` had none: a run asked for it, got `unknown argument`, and spent
    two more round trips reading the dispatcher's list instead. The usage is the indented
    block of the module docstring unless one is passed."""
    if not any(a in ("-h", "--help") for a in argv):
        return
    lines = (doc or "").strip().splitlines()
    print(lines[0] if lines else f"clerk {NAME}")
    block = usage or "\n".join(x for x in lines[1:] if x.startswith("    ")).strip("\n")
    if block:
        print("\nUSAGE\n" + block)
    sys.exit(0)


def git(*args, cwd=None, env=None, input=None, timeout=None, check=False, text=True):
    """The CompletedProcess, for callers that read the exit code and the output both.
    `env` adds to the environment, and `input` goes to stdin. With `text=False`, stdin
    and stdout are bytes, for content that is not UTF-8. With `check`, a failure ends
    the command with git's error."""
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, input=input, text=text,
                       timeout=timeout, env={**os.environ, **env} if env else None)
    if check and r.returncode != 0:
        raise ClerkError(f"git {' '.join(args)}: {r.stderr.strip()}")
    return r


def gitout(*args, **options):
    """stdout stripped, or None when git said no."""
    r = git(*args, **options)
    return r.stdout.strip() if r.returncode == 0 else None


def git_ok(*args, **options):
    return git(*args, **options).returncode == 0


# The files that git ignores and that the tests of a project need, by the file that marks
# the project. A new worktree has none of them, and a Mix project neither compiles nor runs
# a test without its deps.
UNTRACKED_BUILD_FILES = {"mix.exs": ("deps", "_build", ".env")}


def copy_untracked_build_files(src, dst):
    """Copy into the worktree `dst` each ignored file of `src` that its project needs and
    that `dst` does not have. The paths copied."""
    copied = []
    if Path(src).resolve() == Path(dst).resolve():
        return copied
    for marker, names in UNTRACKED_BUILD_FILES.items():
        if not (Path(src) / marker).is_file():
            continue
        for name in names:
            source, target = Path(src) / name, Path(dst) / name
            if not source.exists() or target.exists() or not git_ok("check-ignore", "-q", name, cwd=src):
                continue
            if clone(source, target):
                copied.append(name)
    return copied


def clone(source, target):
    """A copy-on-write copy where the file system makes one, so the hundreds of megabytes
    of a Mix project's deps and build cost seconds and no space; a plain copy elsewhere. It
    keeps the file times, because Mix compiles again a dependency whose files look newer."""
    # /bin/cp by path: the BSD cp takes -c, and a GNU cp earlier on PATH does not.
    command = ["/bin/cp", "-a", "-c"] if sys.platform == "darwin" else ["cp", "-a", "--reflink=auto"]
    for argv in (command, [command[0], "-a"]):
        if subprocess.run([*argv, str(source), str(target)], capture_output=True).returncode == 0:
            return True
        # A copy that stopped half way is a folder, and cp copies into a folder, not over it.
        if target.is_dir() and not target.is_symlink():
            shutil.rmtree(target, ignore_errors=True)
        elif target.exists() or target.is_symlink():
            target.unlink()
    return False


def plugin_bin(name):
    """The executable behind `clerk <name>`: clerk-<name> on PATH, else beside this file.
    One resolution for every caller, so a plugin not yet linked into ~/.local/bin is
    found the same way by every command that needs it."""
    import shutil
    found = shutil.which(f"clerk-{name}")
    if found:
        return found
    cand = HERE / f"clerk-{name}"
    return str(cand) if cand.is_file() and cand.stat().st_mode & 0o111 else None





def worktree_for(branch, worktrees):
    """The path of the worktree holding `branch`, from prepare's `worktrees` list."""
    for wt in worktrees or []:
        if wt.get("branch") == branch:
            return wt.get("path")
    return None


def take_verb(argv, verbs, spec=None):
    """(verb, argv-without-it). An operation is a verb, the way `clerk audit round` and
    `clerk step done` spell theirs; flags are for what modifies one. The verb may sit
    either side of a modifier, because which order a caller has to remember is one more
    rule than a command needs — so a token is only the verb when it is not the value of a
    flag that takes one. Returns (None, argv) when no verb is present, and dies naming
    them when the leading token is a word that is not one."""
    takes_value = {k for k, v in (spec or {}).items() if v in ("value", "list")}
    for i, a in enumerate(argv):
        if a in verbs and not (i and argv[i - 1] in takes_value):
            return a, list(argv[:i]) + list(argv[i + 1:])
    for i, a in enumerate(argv):
        if not a.startswith("-") and not (i and argv[i - 1] in takes_value):
            die(f"unknown verb '{a}' — expected one of {', '.join(verbs)}")
    return None, list(argv)


def parse(argv, spec):
    """Tiny flag parser: spec maps --flag to 'bool' | 'value' | 'list'. Returns the
    options and the positional rest; an unknown --flag dies as `clerk <name>`."""
    opts = {k: ([] if t == "list" else (False if t == "bool" else None)) for k, t in spec.items()}
    rest = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a.startswith("--") and "=" in a and a.split("=", 1)[0] in spec and spec[a.split("=", 1)[0]] != "bool":
            # --flag=value, the spelling every other clerk command takes as well.
            a, v = a.split("=", 1)
            argv = argv[:i] + [a, v] + argv[i + 1:]
        if a in spec:
            t = spec[a]
            if t == "bool":
                opts[a] = True
                i += 1
            else:
                if i + 1 >= len(argv):
                    die(f"{a} needs a value")
                if t == "list":
                    opts[a].append(argv[i + 1])
                else:
                    opts[a] = argv[i + 1]
                i += 2
        elif a.startswith("--") and a not in spec:
            die(f"unknown argument '{a}'")
        else:
            rest.append(a)
            i += 1
    return opts, rest
