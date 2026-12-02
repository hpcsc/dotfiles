"""The settings of a repository and of a run: the languages, the test commands, the
machine-local environment, and the run flags, each resolved from the request, then
tasks/clerk.json, then tasks/.environment, then a default."""

import json
import re
from pathlib import Path

FLAG_KEYS = ("in_place", "integrate", "review_breakdown", "gears", "proposals")
# The spelling a request uses for each flag. Kept beside the resolver because the two
# must agree: a token this does not list is a flag the caller can type and watch be
# ignored, which is worse than one that is not offered at all.
FLAG_WORDS = {"in_place": ("--in-place", "--worktree"), "integrate": ("--integrate", "--no-integrate"),
              "review_breakdown": ("--review-breakdown", "--no-review-breakdown"),
              "gears": ("--gears", "--no-gears"), "proposals": ("--proposals", "--no-proposals")}


# --------------------------------------------------------------------------------
# Languages, test commands, the machine-local environment
# --------------------------------------------------------------------------------

def detect_languages(root):
    """Every match, not just the first: a repo with go.mod and package.json is both."""
    r = Path(root)
    out = []
    if (r / "go.mod").is_file():
        out.append("Go")
    if (r / "package.json").is_file():
        out.append("JavaScript/TypeScript")
    if (r / "mix.exs").is_file():
        out.append("Elixir")
    if (r / "Gemfile").is_file() or any(r.glob("*.gemspec")):
        out.append("Ruby")
    if any((r / f).is_file() for f in ("pyproject.toml", "setup.py", "requirements.txt")):
        out.append("Python")
    if (r / "Cargo.toml").is_file():
        out.append("Rust")
    if any(r.glob("*.tf")):
        out.append("HCL")
    return out


def env_get(path, key):
    """A value from tasks/.environment — JSON as the opencode sibling writes it, or
    key=value so a hand-written one works. `has` rather than a default, so a stored false
    can turn a setting off. None when absent or empty."""
    p = Path(path)
    if not p.is_file():
        return None
    try:
        text = p.read_text()
    except OSError:
        return None
    if text.lstrip().startswith("{"):
        try:
            data = json.loads(text)
        except json.JSONDecodeError:
            return None
        if not isinstance(data, dict) or key not in data:
            return None
        v = data[key]
        v = v if isinstance(v, str) else json.dumps(v)
        return v or None
    for line in text.splitlines():
        if line.startswith(f"{key}="):
            v = line[len(key) + 1:]
            if v.startswith('"'):
                v = v[1:]
            if v.endswith('"'):
                v = v[:-1]
            return v or None
    return None


def json_file(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, json.JSONDecodeError):
        return None


def resolve_test_commands(root):
    """A team decision beats a machine cache beats a guess."""
    r = Path(root)
    cfg = json_file(r / "tasks" / "test-commands.json")
    if cfg is not None:
        return cfg
    machine = _variables(env_get(r / "tasks" / ".environment", "test_commands"))
    if machine:
        return {**machine, "_source": "tasks/.environment"}
    cmd = env_get(r / "tasks" / ".environment", "test_command")
    if cmd:
        return {"default": cmd, "_source": "tasks/.environment"}
    if (r / "Taskfile.yml").is_file() or (r / "Taskfile.yaml").is_file():
        return {"default": "task test", "_source": "detected: Taskfile"}
    mk = r / "Makefile"
    if mk.is_file() and re.search(r"(?m)^test:", mk.read_text(errors="replace")):
        return {"default": "make test", "_source": "detected: Makefile"}
    pkg = json_file(r / "package.json")
    if isinstance(pkg, dict) and (pkg.get("scripts") or {}).get("test"):
        return {"default": "npm test", "_source": "detected: package.json"}
    if (r / "go.mod").is_file():
        return {"default": "go test ./...", "_source": "detected: go.mod"}
    if (r / "mix.exs").is_file():
        return {"default": "mix test", "_source": "detected: mix.exs"}
    return {"_source": "undetected"}


def resolve_project_guidelines(root):
    """(paths, source). The team's list beats the machine's, as the test commands do."""
    r = Path(root)
    cfg = json_file(r / "tasks" / "clerk.json")
    if isinstance(cfg, dict) and "project_guidelines" in cfg:
        return _paths(cfg["project_guidelines"]), "tasks/clerk.json"
    raw = env_get(r / "tasks" / ".environment", "project_guidelines")
    if raw:
        try:
            return _paths(json.loads(raw)), "tasks/.environment"
        except json.JSONDecodeError:
            return [], "tasks/.environment"
    return [], "none"


def _paths(raw):
    if not isinstance(raw, list):
        return []
    return [p.strip() for p in raw if isinstance(p, str) and p.strip()]


def resolve_go_prefix(root):
    """Whether THIS machine runs Go through mise. Gitignored for that reason, decided
    once, never double-wrapped."""
    r = Path(root)
    p = env_get(r / "tasks" / ".environment", "go_tool_prefix")
    if p:
        return p
    if not (r / "go.mod").is_file():
        return ""
    for name in ("mise.toml", ".mise.toml", "mise.local.toml", ".mise.local.toml"):
        f = r / name
        if f.is_file() and re.search(r"(?m)^\s*go\s*=", f.read_text(errors="replace")):
            return "mise exec -- "
    return ""


def resolve_mutants_env(root):
    r = Path(root)
    cfg = json_file(r / "tasks" / "clerk.json")
    team = _variables(cfg.get("mutants_env") if isinstance(cfg, dict) else None)
    machine = _variables(env_get(r / "tasks" / ".environment", "mutants_env"))
    return {**machine, **team}


SUITE_LIMITS = {"test_seconds": 5, "package_seconds": 60,
                "package_growth_percent": 50, "package_growth_seconds": 10}


def resolve_suite_limits(root):
    cfg = json_file(Path(root) / "tasks" / "clerk.json") if root else None
    team = cfg.get("suite_limits") if isinstance(cfg, dict) else None
    limits = dict(SUITE_LIMITS)
    for key in limits:
        v = team.get(key) if isinstance(team, dict) else None
        if isinstance(v, (int, float)) and not isinstance(v, bool) and v >= 0:
            limits[key] = v
    return limits


def _variables(raw):
    if isinstance(raw, str):
        try:
            raw = json.loads(raw)
        except json.JSONDecodeError:
            return {}
    if not isinstance(raw, dict):
        return {}
    return {str(k): v for k, v in raw.items() if isinstance(v, str)}


def resolve_learnings_path(root):
    """Beside the breakdowns, in the repo the learnings are about. `root` is the main
    checkout even when the caller stands in a worktree, and an ignored tasks/ is never
    checked out into one, so every worktree of a repo reads and writes the one file."""
    return f"{root}/tasks/learnings.md"


def request_tokens(request):
    return (request or "").split()


def request_learnings_path(request, root):
    """`--learnings-path <p>` or `--learnings-path=<p>` in the request, for a caller with a
    reason to keep one run's learnings out of the repo's file. Relative resolves against
    the repo root, not the cwd."""
    toks = request_tokens(request)
    p = None
    for i, t in enumerate(toks):
        if t.startswith("--learnings-path=") and len(t) > len("--learnings-path="):
            p = t[len("--learnings-path="):]
            break
        if t == "--learnings-path":
            if i + 1 < len(toks) and not toks[i + 1].startswith("--"):
                p = toks[i + 1]
            break
    if not p:
        return None
    return p if p.startswith("/") else f"{root}/{p}"


# --------------------------------------------------------------------------------
# Run flags: request, then tasks/clerk.json, then tasks/.environment, then off
# --------------------------------------------------------------------------------

def truthy(v):
    """Anything unrecognised reads as false: a typo in a config file must never be what
    turns integration on."""
    return str(v).strip().lower() in ("true", "1", "yes", "on")


def request_flag(request, on, off):
    """True, False, or None when the request says nothing. Whole tokens only, and off
    wins a request that says both, since off is what a run does with nothing set."""
    toks = request_tokens(request)
    if off in toks:
        return False
    if on in toks:
        return True
    return None


def resolve_flag(root, key, request=""):
    """(value, source). The source is reported, not decoration."""
    on, off = FLAG_WORDS[key]
    if request:
        v = request_flag(request, on, off)
        if v is not None:
            return v, "request"
    cfg = json_file(Path(root) / "tasks" / "clerk.json")
    if isinstance(cfg, dict) and key in cfg:
        raw = cfg[key]
        raw = raw if isinstance(raw, str) else json.dumps(raw)
        if raw:
            return truthy(raw), "tasks/clerk.json"
    v = env_get(Path(root) / "tasks" / ".environment", key)
    if v:
        return truthy(v), "tasks/.environment"
    return False, "default"


def resolve_flags(root, request=""):
    flags, sources = {}, {}
    for key in FLAG_KEYS:
        flags[key], sources[key] = resolve_flag(root, key, request)
    return {"flags": flags, "flag_sources": sources}


def resolve_delivery(root, request=""):
    """(mode, source) for the delivery skills, on the same ladder as the flags. A value that
    is not a mode comes back as it is, so that the driver refuses it and names its source,
    and an implement run, which does not read it, still starts."""
    toks = request_tokens(request)
    for i, t in enumerate(toks):
        if t.startswith("--delivery=") and len(t) > len("--delivery="):
            return t[len("--delivery="):].lower(), "request"
        if t == "--delivery" and i + 1 < len(toks):
            return toks[i + 1].lower(), "request"
    cfg = json_file(Path(root) / "tasks" / "clerk.json")
    if isinstance(cfg, dict) and isinstance(cfg.get("delivery"), str) and cfg["delivery"].strip():
        return cfg["delivery"].strip().lower(), "tasks/clerk.json"
    v = env_get(Path(root) / "tasks" / ".environment", "delivery")
    if v:
        return v.strip().lower(), "tasks/.environment"
    return "team", "default"
