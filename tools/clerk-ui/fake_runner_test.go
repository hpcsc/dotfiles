package main

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
)

// fakeRunner answers with fixed work and windows, and records each action.
type fakeRunner struct {
	tree     work
	records  []runRecord
	panes    []pane
	rootOf   map[string]string
	agents   []agent
	captured map[string]string // pane -> its text
	openText string
	openErr  error
	fails    error // what closeWindow and archive return
	calls    []string

	featureList []feature
	opened      feature
	times       map[string]runTimes
	recorded    []decision
}

func (f *fakeRunner) work(root string, fetch bool) (work, error) {
	f.calls = append(f.calls, fmt.Sprintf("work of %s fetch=%t", root, fetch))
	return f.tree, nil
}

func (f *fakeRunner) runs(string) ([]runRecord, error) { return f.records, nil }

func (f *fakeRunner) decisions(string) ([]decision, error) { return slices.Clone(f.recorded), nil }

func (f *fakeRunner) markReviewed(root, folder string, id int, undo bool) error {
	f.record(fmt.Sprintf("reviewed %s %d in %s undo=%t", folder, id, root, undo))
	for i := range f.recorded {
		if d := &f.recorded[i]; d.ID == id && filepath.Dir(d.File) == folder {
			d.ReviewedAt = "2026-10-20"
			if undo {
				d.ReviewedAt = ""
			}
		}
	}
	return f.fails
}

func (f *fakeRunner) windows() ([]pane, map[string]string, []agent) {
	f.calls = append(f.calls, "windows")
	return f.panes, f.rootOf, f.agents
}

func (f *fakeRunner) capture(pane string, _ int) string { return f.captured[pane] }
func (f *fakeRunner) openURL(url string) error          { f.record("open " + url); return nil }
func (f *fakeRunner) closeWindow(root, handle string) error {
	f.record("close " + handle + " in " + root)
	return f.fails
}
func (f *fakeRunner) switchTo(client, target string) error {
	f.record("switch " + client + " to " + target)
	return nil
}
func (f *fakeRunner) record(call string) { f.calls = append(f.calls, call) }

func (f *fakeRunner) open(client string, d *deliverable) (string, error) {
	f.record(fmt.Sprintf("deliverable-open %s %s in %s", client, d.ID, d.plan.root))
	return f.openText, f.openErr
}

func (f *fakeRunner) archive(root, planPath string, force bool) error {
	f.record(fmt.Sprintf("archive %s in %s force=%t", planPath, root, force))
	return f.fails
}

func (f *fakeRunner) features(string) ([]feature, error) { return f.featureList, nil }

func (f *fakeRunner) feature(root, path string) (feature, error) {
	f.calls = append(f.calls, "feature "+path+" in "+root)
	return f.opened, nil
}

func (f *fakeRunner) claudeWindow(client, root, name, prompt string) (string, error) {
	f.record(fmt.Sprintf("claude window %s in %s: %s", name, root, prompt))
	return "Work:" + name, nil
}

func (f *fakeRunner) runTimes(root string, ds []*deliverable) map[string]runTimes {
	f.calls = append(f.calls, "times in "+root)
	return f.times
}

func (f *fakeRunner) openChart(root, path string) (string, error) {
	f.record("chart " + path + " in " + root)
	return "http://127.0.0.1:7468/?feature=" + path, nil
}

func (f *fakeRunner) start(d *deliverable, gears bool) (string, error) {
	f.record(fmt.Sprintf("start %s in %s gears=%t", d.ID, d.plan.root, gears))
	return "started " + d.ID, nil
}

// actions are the calls that change something, without the reads.
func (f *fakeRunner) actions() []string {
	var acts []string
	for _, c := range f.calls {
		if c != "windows" && !strings.HasPrefix(c, "work ") && !strings.HasPrefix(c, "feature ") && !strings.HasPrefix(c, "times ") {
			acts = append(acts, c)
		}
	}
	return acts
}

func deliverableJSON(id, state string, done, total int, more ...any) map[string]any {
	d := map[string]any{
		"id": id, "state": state, "done": done, "total": total, "wave": 1, "handle": "h-" + id,
		"branch": "br-" + id, "tasks_file": "/tasks/" + id + ".md", "blocked_by": []string{},
	}
	for i := 0; i+1 < len(more); i += 2 {
		d[more[i].(string)] = more[i+1]
	}
	return d
}

func prJSON(number int, state string, draft bool, review, checks string) map[string]any {
	return map[string]any{"number": number, "state": state, "draft": draft, "review": review, "checks": checks,
		"url": fmt.Sprintf("https://example.test/pull/%d", number)}
}

// planIn is a story that no feature holds, as `clerk tree` gives it.
func planIn(ticket, slug, state string, deliverables ...map[string]any) *plan {
	p := &plan{Path: "/repos/a/tasks/" + slug + "/plan.yaml", Story: "The story " + slug, Slug: slug, Ticket: ticket, State: state, Planned: true}
	for _, d := range deliverables {
		p.Deliverables = append(p.Deliverables, rawOf(d))
	}
	return p
}

func runIn(name, state, request string, tasks ...task) *plan {
	done := 0
	for _, t := range tasks {
		if t.Done {
			done++
		}
	}
	return &plan{Path: "/repos/a/.worktrees/" + name + "/tasks/" + name + ".md", Story: "The run " + name, Slug: name, State: state, Request: request,
		Deliverables: []json.RawMessage{rawOf(deliverableJSON(name, state, done, len(tasks), "branch", name, "tasks", tasks, "title", "The run "+name))}}
}

func rawOf(v any) json.RawMessage {
	raw, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return raw
}

// inWorktree is a pane in the worktree that clerk reports for a deliverable.
func inWorktree(window, id, deliverable string) pane {
	return pane{window: window, name: deliverable, id: id, path: worktreeOf(deliverable)}
}

func worktreeOf(deliverable string) string { return "/repos/a/.worktrees/" + deliverable }

func newFake(w work, panes []pane, agents ...agent) *fakeRunner {
	w.Root = "/repos/a"
	rootOf := map[string]string{}
	for _, p := range panes {
		if repo, _, _ := strings.Cut(strings.TrimPrefix(p.path, "/repos/"), "/"); strings.HasPrefix(p.path, "/repos/") {
			rootOf[p.path] = "/repos/" + repo
		}
	}
	return &fakeRunner{tree: w, panes: panes, rootOf: rootOf, agents: agents, captured: map[string]string{}}
}

// plannedJSON is one deliverable as `clerk feature` prints it: what `clerk story` says of it,
// with its plan and story slug.
func plannedJSON(slug, id, state string, done, total int, more ...any) json.RawMessage {
	return rawOf(deliverableJSON(id, state, done, total, append([]any{"plan", "/repos/a/tasks/" + slug + "/plan.yaml", "story_slug", slug}, more...)...))
}

// signIn is a feature of four stories, one in each state that has a next step, and one
// that is blocked.
func signIn() feature {
	const file = "user-stories/sign-in.md"
	return feature{
		Path: "docs/proposals/sign-in.md", Title: "Sign in", State: "in-progress", StoriesFiles: []string{file},
		Running: []string{"age-3-under-way/building"},
		Stories: []featureStory{
			{ID: "US-001", Key: "sign-in/US-001", StoriesFile: file, Title: "Plan me", Ticket: "AGE-1", State: "ready",
				Step: 1, Critical: true, Unblocks: 2, Goals: []string{"G1"},
				Dependents: []string{"sign-in/US-004"}, Evidence: "no plan names AGE-1"},
			{ID: "US-002", Key: "sign-in/US-002", StoriesFile: file, Title: "Approve me", Ticket: "AGE-2", State: "planned", Step: 1,
				Plans: []string{"/repos/a/tasks/age-2-planned/plan.yaml"}, Evidence: "no approved: line"},
			{ID: "US-003", Key: "sign-in/US-003", StoriesFile: file, Title: "Under way", Ticket: "AGE-3", State: "in-progress", Step: 1,
				Plans: []string{"/repos/a/tasks/age-3-under-way/plan.yaml"}, Evidence: "1 in-progress, 1 ready",
				Deliverables: []json.RawMessage{
					plannedJSON("age-3-under-way", "building", "in-progress", 1, 3, "worktree", "/repos/a/.worktrees/building",
						"tasks", []task{{N: 1, Title: "Draw the form", Done: true, Certainty: "high"}, {N: 2, Title: "Check the password", Certainty: "low", Files: []string{"auth.go"}}, {N: 3, Title: "Say what is wrong"}}),
					plannedJSON("age-3-under-way", "next", "ready", 0, 2),
				}},
			{ID: "US-004", Key: "sign-in/US-004", StoriesFile: file, Title: "Wait for me", Ticket: "AGE-4", State: "blocked",
				Step: 2, Critical: true, DependsOn: []string{"sign-in/US-001"}, BlockedBy: []string{"sign-in/US-001"},
				Evidence: "sign-in/US-001 not merged"},
		},
	}
}

// twoFeatures are a proposal with goals and a stories file that names no proposal.
func twoFeatures() []feature {
	return []feature{
		{Path: "docs/proposals/a.md", Title: "First", State: "ready", StoriesTotal: 2, GoalsTotal: 3, GoalsDone: 1,
			Evidence: "0/2 stories merged; 1/3 goals done; G3 has no story"},
		{Path: "user-stories/b.md", Title: "Second", State: "merged", StoriesTotal: 1, StoriesMerged: 1,
			Evidence: "1/1 stories merged"},
	}
}
