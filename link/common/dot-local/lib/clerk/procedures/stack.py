"""clerk story stack — open a story's deliverables as stacked draft PRs, in dependency order.

`plan.yaml` already says which deliverable branches off which: `base: <sibling-id>` is a
stacked PR whose base is that sibling's branch, and `base: <default-branch>` targets the
mainline. That is the whole stack, already decided at decomposition time and never acted
on — the branches land and someone opens the PRs by hand, in an order they have to
re-derive.

A stack is worth the trouble because it is what makes a large story reviewable: each PR
carries one deliverable's diff against its predecessor rather than against the mainline,
so a reviewer reads the change and not the sum of everything under it. It also makes a
revert surgical — the risky deliverable sits alone at the bottom of the stack.

Opening PRs is outward-facing and visible to a team, so it never happens by default. With
no flag this prints the stack it would open; `--create` is the explicit go-ahead.

Reached as `clerk story stack`: clerk-story reads its arguments and prints its reply, and this
module plans the stack and opens the PRs.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

from clerk.base.lib import ClerkError, git, git_ok, gitout
from clerk.base.repo import find_archived
from clerk.procedures.story import stories


def gh(*args, cwd=None):
    try:
        p = subprocess.run(["gh", *args], capture_output=True, text=True, cwd=cwd, check=False)
    except OSError as e:
        return 1, "", str(e)
    return p.returncode, p.stdout.strip(), p.stderr.strip()


def stories_for(plan_arg):
    """What `clerk story` derives, so what stack stacks is exactly what story reports."""
    return stories(plan_arg, warn=False)


def order(deliverables):
    """Dependency order, so a PR is never opened before the branch it targets exists on
    the remote. Ties break on wave then id, which keeps the printed stack stable between
    runs. A cycle cannot be ordered; plan.yaml is validated acyclic, so treat one as a
    corrupt plan rather than silently emitting a partial stack."""
    by_id = {d["id"]: d for d in deliverables}
    done, out = set(), []
    remaining = sorted(deliverables, key=lambda d: (d.get("wave", 1), d["id"]))
    while remaining:
        ready = [d for d in remaining if all(x in done or x not in by_id for x in d["depends_on"])]
        if not ready:
            raise ClerkError("dependency cycle among " + ", ".join(d["id"] for d in remaining))
        for d in ready:
            out.append(d)
            done.add(d["id"])
        remaining = [d for d in remaining if d["id"] not in done]
    return out


def pr_base(d, by_id, default_branch):
    """A stacked deliverable targets its prerequisite's branch — but only while that
    prerequisite is still unmerged. Once it lands, its branch is the mainline plus
    nothing, and a PR still pointing at it shows an empty or misleading diff. That is
    the retarget every stack needs and nobody remembers to do."""
    base = d.get("base") or ""
    prereq = by_id.get(base)
    if prereq is None:
        return default_branch, None
    if prereq.get("merged"):
        return default_branch, f"{base} has merged"
    if not prereq.get("branch_exists"):
        return default_branch, f"{base} has no branch yet"
    return prereq.get("branch_alias") or prereq["branch"], None


SECTIONS = ("Story Reference", "Boundaries")


def pr_body(tasks_file):
    """The breakdown's Story Reference and Boundaries are written to describe the
    deliverable standalone, which is exactly what a PR description has to do. Taking them
    verbatim beats generating prose about a diff, and it puts the out-of-scope list in
    front of the reviewer rather than leaving it in a file they will not open."""
    if not tasks_file:
        return None
    # `clerk land` moves a landed deliverable's breakdown into tasks/completed/.
    if not Path(tasks_file).is_file():
        tasks_file = find_archived(tasks_file) or tasks_file
    try:
        text = Path(tasks_file).read_text()
    except OSError:
        return None
    found, current = {}, None
    for line in text.splitlines():
        m = re.match(r"^##\s+(.*?)\s*$", line)
        if m:
            current = m.group(1) if m.group(1) in SECTIONS else None
            continue
        if current:
            found.setdefault(current, []).append(line)
    parts = []
    for name in SECTIONS:
        body = "\n".join(found.get(name, [])).strip()
        if body:
            parts.append(body if name == "Story Reference" else f"## {name}\n\n{body}")
    return "\n\n".join(parts) or None


def design_section(repo_root, base, branch):
    """The design of the deliverable's own commits, with the design changes its run
    recorded, so a reviewer sees the types and names before the diff. None when the
    deliverable changes no type or function in Go or Elixir, or the design could not be read."""
    from clerk.adapters import design_reader
    from clerk.domain.planned_design import PlannedDesign
    start = gitout("merge-base", base, branch, cwd=repo_root)
    if not start:
        return None
    try:
        design = design_reader.built(repo_root, start, branch)
    except RuntimeError:
        return None
    if design.get("not_checked") or not design["packages"]:
        return None
    common = gitout("rev-parse", "--path-format=absolute", "--git-common-dir", cwd=repo_root)
    notes = PlannedDesign(Path(common) / "clerk" / "runs" / branch).notes if common else None
    sections = [("Design changes", design_reader.changes_table(notes))] if notes else []
    return design_reader.render_built(design, title="Design", sections=sections, level=2)


def pr_description(row, repo_root):
    parts = [p for p in (pr_body(row["tasks_file"]), design_section(repo_root, row["base"], row["branch"])) if p]
    return "\n\n".join(parts)


def has_origin(repo_root):
    return git_ok("remote", "get-url", "origin", cwd=repo_root)


def existing_pr(branch, cwd):
    """(the open PR for `branch` or None, the error when gh could not say). A gh failure
    must not read as "no PR": every row would then be marked for creation — on top of a
    PR that exists, or while gh is not even signed in."""
    code, out, err = gh(
        "pr", "list", "--head", branch, "--state", "open",
        "--json", "number,baseRefName,url,isDraft", cwd=cwd,
    )
    if code != 0:
        return None, err or f"gh exited {code}"
    try:
        rows = json.loads(out or "[]")
    except json.JSONDecodeError:
        return None, "gh pr list did not return JSON"
    return (rows[0] if rows else None), None


def plan_stack(story):
    by_id = {d["id"]: d for d in story["deliverables"]}
    default_branch = story["default_branch"]
    rows = []
    for d in order(story["deliverables"]):
        branch = d.get("branch_alias") or d["branch"]
        base, note = pr_base(d, by_id, default_branch)
        if d.get("merged"):
            skip = "already merged"
        elif not d.get("branch_exists"):
            skip = "no branch yet"
        elif d.get("ahead", 0) == 0:
            skip = "branch carries no commits"
        else:
            skip = None
        rows.append({
            "id": d["id"], "title": d.get("title") or d["id"], "branch": branch,
            "base": base, "base_note": note, "state": d.get("state"),
            "tasks_file": d.get("tasks_file") or "", "skip": skip,
            "done": d.get("done", 0), "total": d.get("total", 0),
        })
    return rows


def annotate(rows, repo_root, origin):
    for r in rows:
        if r["skip"]:
            r["action"] = "skip"
            continue
        # Without an origin there is no PR to find, and asking `gh` anyway costs a
        # subprocess per deliverable to be told the same thing.
        pr, err = existing_pr(r["branch"], repo_root) if origin else (None, None)
        if err:
            r["action"] = "unknown"
            r["error"] = err
        elif pr is None:
            r["action"] = "create"
        elif pr["baseRefName"] != r["base"]:
            r["action"] = "retarget"
            r["pr"] = pr["number"]
            r["url"] = pr["url"]
            r["from_base"] = pr["baseRefName"]
        else:
            r["action"] = "current"
            r["pr"] = pr["number"]
            r["url"] = pr["url"]
    return rows


def apply(rows, repo_root):
    for r in rows:
        if r["action"] == "unknown":
            print(f"  gh could not list PRs for {r['branch']}: {r['error']}", file=sys.stderr)
            r["action"] = "failed"
        elif r["action"] == "create":
            push = git("push", "-u", "origin", r["branch"], cwd=repo_root)
            if push.returncode != 0:
                print(f"  push failed for {r['branch']}: {push.stderr.strip()}", file=sys.stderr)
                r["action"] = "failed"
                continue
            body = pr_description(r, repo_root)
            code, out, err = gh("pr", "create", "--draft", "--base", r["base"],
                                "--head", r["branch"], "--title", r["title"], "--body", body,
                                cwd=repo_root)
            if code != 0:
                print(f"  gh pr create failed for {r['branch']}: {err}", file=sys.stderr)
                r["action"] = "failed"
                continue
            r["url"] = out.splitlines()[-1] if out else ""
            print(f"  opened  {r['id']:<28} {r['url']}")
        elif r["action"] == "retarget":
            code, _, err = gh("pr", "edit", str(r["pr"]), "--base", r["base"], cwd=repo_root)
            if code != 0:
                print(f"  gh pr edit failed for #{r['pr']}: {err}", file=sys.stderr)
                r["action"] = "failed"
                continue
            print(f"  retargeted #{r['pr']} {r['from_base']} -> {r['base']}")
    return rows
