package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"unicode"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

// What a deliverable or a window needs, the most urgent first.
const (
	rankAnswer  = iota // an agent waits for an answer
	rankAct            // a person must act: a stopped run, a PR to open, fix or merge
	rankClose          // a merged deliverable whose window is still open
	rankBusy           // an agent or a reviewer works on it
	rankIdle           // nothing runs and nothing blocks it
	rankBlocked        // it waits on another deliverable
	rankDone           // merged, with no window
)

type pane struct {
	window string // session:index
	name   string // the name of the window
	id     string
	path   string
	// orchestrates are the plans that the session in this pane drives, from the mark that
	// the deliver-story driver puts on its pane.
	orchestrates []string
	storyPlan    string
	storyColour  string
}

type agent struct {
	Pane   string
	Status string // working, waiting or done
	Title  string
}

type pullRequest struct {
	Number int    `json:"number"`
	State  string `json:"state"`
	Draft  bool   `json:"draft"`
	Review string `json:"review"`
	Checks string `json:"checks"`
	URL    string `json:"url"`
}

// plan is a story, or a run that no plan holds, as `clerk tree` prints it.
type plan struct {
	Path         string            `json:"plan"`
	Story        string            `json:"story"`
	Slug         string            `json:"story_slug"`
	Ticket       string            `json:"ticket"`
	StoryID      string            `json:"story_id"`
	PRError      string            `json:"pr_error"`
	Planned      bool              `json:"planned"` // false for a run
	State        string            `json:"state"`
	Evidence     string            `json:"evidence"`
	Request      string            `json:"request"`
	Deliverables []json.RawMessage `json:"deliverables"`
	root         string
}

type need struct {
	rank int
	text string
}

type deliverable struct {
	ID        string       `json:"id"`
	Title     string       `json:"title"`
	State     string       `json:"state"`
	Wave      int          `json:"wave"`
	Done      int          `json:"done"`
	Total     int          `json:"total"`
	Branch    string       `json:"branch"`
	Alias     string       `json:"branch_alias"`
	Worktree  string       `json:"worktree"`
	Handle    string       `json:"handle"`
	TasksFile string       `json:"tasks_file"`
	BlockedBy []string     `json:"blocked_by"`
	Evidence  string       `json:"evidence"`
	PR        *pullRequest `json:"pr"`
	PlanPath  string       `json:"plan"`
	StorySlug string       `json:"story_slug"`
	DependsOn []string     `json:"depends_on"`
	Base      string       `json:"base"`
	Tasks     []task       `json:"tasks"`

	raw      json.RawMessage // what deliverable-open reads
	plan     *plan
	window   *window
	need     need
	stacksOn string // the sibling whose branch this branch starts from, when the base names one
}

// runName is the name of the run that built the deliverable: its branch.
func (d *deliverable) runName() string { return firstOf(d.Alias, d.Branch) }

type window struct {
	target       string
	title        string
	root         string
	agent        string // waiting, working, done, or "" when no agent is in it
	pane         string // the pane to preview
	orchestrates []string
	claimed      bool
	need         need
}

func windowsOf(panes []pane, agents []agent, rootOf map[string]string) []*window {
	agentOf := map[string]agent{}
	for _, a := range agents {
		agentOf[a.Pane] = a
	}
	var targets []string
	panesOf := map[string][]pane{}
	for _, p := range panes {
		if _, ok := panesOf[p.window]; !ok {
			targets = append(targets, p.window)
		}
		panesOf[p.window] = append(panesOf[p.window], p)
	}

	windows := make([]*window, 0, len(targets))
	for _, target := range targets {
		w := &window{target: target, title: panesOf[target][0].name, pane: panesOf[target][0].id}
		var found []agent
		for _, p := range panesOf[target] {
			if w.root == "" {
				w.root = rootOf[p.path]
			}
			w.orchestrates = append(w.orchestrates, p.orchestrates...)
			if a, ok := agentOf[p.id]; ok {
				found = append(found, a)
			}
		}
		w.agent = stateOf(found)
		if waiting := firstWith(found, "waiting"); waiting != nil {
			w.pane = waiting.Pane
		} else if len(found) > 0 {
			w.pane = found[0].Pane
		}
		for _, a := range found {
			if t := withoutStatusMark(a.Title); t != "" {
				w.title = t
				break
			}
		}
		windows = append(windows, w)
	}
	return windows
}

// stateOf is the state of the agent that most needs a look: one that waits, then one that
// works.
func stateOf(agents []agent) string {
	switch {
	case firstWith(agents, "waiting") != nil:
		return "waiting"
	case firstWith(agents, "working") != nil:
		return "working"
	case len(agents) > 0:
		return "done"
	}
	return ""
}

func firstWith(agents []agent, status string) *agent {
	for i := range agents {
		if agents[i].Status == status {
			return &agents[i]
		}
	}
	return nil
}

// windowOfWorktree is the first window with a pane inside the worktree. A pane's path
// drifts into subfolders as a run works, so a path under the worktree counts too.
func windowOfWorktree(worktree string, panes []pane, windows []*window) *window {
	if worktree == "" {
		return nil
	}
	for _, p := range panes {
		if p.path == worktree || strings.HasPrefix(p.path, worktree+"/") {
			for _, w := range windows {
				if w.target == p.window {
					return w
				}
			}
		}
	}
	return nil
}

// markStacks notes each deliverable whose base is a sibling: its branch starts from that
// sibling's branch, and its PR targets it.
func markStacks(siblings []*deliverable) {
	for _, d := range siblings {
		for _, s := range siblings {
			if s != d && s.plan == d.plan && s.ID == d.Base {
				d.stacksOn = s.ID
			}
		}
	}
}

func needOf(d *deliverable) need {
	agent := ""
	if d.window != nil {
		agent = d.window.agent
	}
	switch {
	case agent == "waiting":
		return need{rankAnswer, "answer the agent"}
	case agent == "working":
		return need{rankBusy, "working"}
	case d.State == "merged" && d.window != nil:
		return need{rankClose, "merged: close the window"}
	case d.State == "merged":
		return need{rankDone, "done"}
	case d.State == "in-progress" && d.Total == 0:
		return need{rankAct, "the run stopped before it had tasks"}
	case d.State == "in-progress" || d.State == "scaffolded":
		return need{rankAct, fmt.Sprintf("the run stopped at %d/%d", d.Done, d.Total)}
	case d.State == "awaiting-merge":
		return prNeed(d.PR, d.plan.PRError)
	case d.State == "blocked":
		return need{rankBlocked, "waits on " + strings.Join(d.BlockedBy, ", ")}
	case d.State == "ready":
		return need{rankIdle, "start it"}
	}
	return need{rankDone, d.State}
}

var needStyles = map[int]lipgloss.Style{
	rankAnswer:  pink.Bold(true),
	rankAct:     red,
	rankClose:   green,
	rankBusy:    cyan,
	rankIdle:    dimmed,
	rankBlocked: faint,
	rankDone:    faint,
}

// short is the need in the few cells that a row of the tree has.
func (n need) short() span {
	text := n.text
	switch n.rank {
	case rankAnswer:
		text = "? answer"
	case rankAct:
		if _, after, ok := strings.Cut(text, ": "); ok {
			text = after
		}
		text = "! " + ansi.Truncate(strings.TrimPrefix(text, "the run "), 22, "…")
	case rankClose:
		text = "✓ close window"
	case rankBusy:
		text = "● " + strings.TrimPrefix(text, "the orchestrator works")
		if text == "● " {
			text = "● working"
		}
	case rankBlocked:
		text = "waits"
	case rankDone:
		if text == "done" || text == "merged" {
			text = ""
		}
	}
	return span{text, needStyles[n.rank]}
}

// onBlock is the dark text of the Dracula theme on the colour of a story, which is light.
func onBlock(colour string) lipgloss.Style {
	return coloured("#282a36").Background(lipgloss.Color(colour)).Bold(true)
}

func prNeed(pr *pullRequest, prError string) need {
	if pr == nil && prError != "" {
		return need{rankAct, "PR unknown: " + prError}
	}
	if pr == nil {
		return need{rankAct, "open a PR"}
	}
	n := fmt.Sprintf("PR #%d", pr.Number)
	switch {
	case pr.State == "merged":
		return need{rankAct, n + " merged, commits after it"}
	case pr.State == "closed":
		return need{rankAct, n + " is closed, not merged"}
	case pr.Checks == "fail":
		return need{rankAct, n + ": checks fail"}
	case pr.Review == "changes-requested":
		return need{rankAct, n + ": changes requested"}
	case pr.Draft:
		return need{rankAct, n + " is a draft: mark it ready"}
	case pr.Review == "approved":
		return need{rankAct, n + " is approved: merge it"}
	}
	return need{rankBusy, n + " is in review"}
}

func windowNeed(w *window) need {
	switch {
	case w.agent == "waiting":
		return need{rankAnswer, "answer the agent"}
	case w.agent == "working":
		return need{rankBusy, "working"}
	case len(w.orchestrates) > 0:
		return need{rankClose, "done: close the window"}
	}
	return need{rankIdle, "idle"}
}

func orchestratorNeed(w *window) need {
	switch w.agent {
	case "waiting":
		return need{rankAnswer, "answer the orchestrator"}
	case "working":
		return need{rankBusy, "the orchestrator works"}
	}
	return need{rankIdle, "the orchestrator is idle"}
}

// orchestratorOf is the first window whose mark names one of the plans.
func orchestratorOf(plans []*plan, windows []*window) *window {
	for _, w := range windows {
		for _, marked := range w.orchestrates {
			for _, p := range plans {
				if p.Path == marked {
					return w
				}
			}
		}
	}
	return nil
}

func labelOf(p *plan) string {
	return firstOf(p.Ticket, p.StoryID[strings.LastIndex(p.StoryID, "/")+1:], p.Slug)
}

func colourOf(plans []*plan, panes []pane) string {
	for _, p := range panes {
		for _, pl := range plans {
			if p.storyColour != "" && p.storyPlan == pl.Path {
				return p.storyColour
			}
		}
	}
	return ""
}

// withoutStatusMark drops the mark that Claude Code puts before its title: ✳ when idle,
// and a spinner frame when it works.
func withoutStatusMark(title string) string {
	trimmed := strings.TrimLeftFunc(title, func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) })
	return strings.TrimSpace(trimmed)
}

func firstOf(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
