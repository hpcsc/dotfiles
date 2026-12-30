package main

import (
	"fmt"
	"path/filepath"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

// act does what the key asks for on the item under the cursor of the tree.
func (u ui) act(name string, it *item) (ui, tea.Cmd) {
	switch name {
	case "n":
		return u.nextStep(it)
	case "s", "S":
		return u.startRuns(it, name == "S")
	case "w":
		return u.goToWindow(it)
	case "x":
		return u.askClose(it)
	case "p":
		return u.openPR(it)
	case "a":
		return u.askArchive(it)
	case "c":
		return u, u.openChart(it)
	}
	return u, nil
}

// nextStep is what the state of the item calls for: the stories of a proposal, the plan of
// a story, its gate, or the start of what is ready.
func (u ui) nextStep(it *item) (ui, tea.Cmd) {
	switch {
	case it.d != nil:
		return u.startRuns(it, false)
	case it.level == featureLevel && it.window == nil:
		return u.takeForward(it.feature)
	case it.level != storyLevel:
		u.message = "n works on a feature, a story or a deliverable"
		return u, nil
	}
	st := it.story
	slug := strings.ToLower(firstOf(st.Ticket, strings.ReplaceAll(st.Key, "/", "-")))
	switch st.State {
	case "ready":
		named := firstOf(st.Ticket, "story_id: "+st.Key)
		return u, u.claude(slug+"-plan", fmt.Sprintf(
			"/deliver-story %s: deliver story %s of %s. Read its section, from its ### heading to the next heading, as the story.",
			named, st.ID, filepath.Join(u.root, st.StoriesFile)))
	case "planned":
		if st.orchestrator != nil {
			return u, switchTo(u.run, u.client, st.orchestrator.target)
		}
		if len(st.Plans) > 0 {
			return u, u.claude(slug+"-gate", "/deliver-story "+st.Plans[0])
		}
	case "approved", "in-progress":
		return u.startRuns(it, false)
	}
	u.message = fmt.Sprintf("%s is %s: no next step here", st.ID, st.State)
	return u, nil
}

func (u ui) takeForward(f *feature) (ui, tea.Cmd) {
	if f.State == "merged" {
		u.message = "every story of this feature is merged"
		return u, nil
	}
	stem := strings.TrimSuffix(filepath.Base(f.Path), ".md")
	name, skill := "deliver-"+stem, "/deliver-feature"
	if f.State == "proposed" {
		name, skill = "stories-"+stem, "/write-user-story"
	}
	return u, u.claude(name, skill+" "+filepath.Join(u.root, f.Path))
}

// claude opens a window with Claude on a prompt, goes to it, and closes the popup.
func (u ui) claude(name, prompt string) tea.Cmd {
	run, client, root := u.run, u.client, u.root
	return func() tea.Msg {
		target, err := run.claudeWindow(client, root, name, prompt)
		if err != nil {
			return doneMsg{text: "could not open " + name + ": " + err.Error()}
		}
		return switchTo(run, client, target)()
	}
}

func switchTo(run runner, client, target string) tea.Cmd {
	return func() tea.Msg {
		if err := run.switchTo(client, target); err != nil {
			return doneMsg{text: "could not go to " + target + ": " + err.Error()}
		}
		return doneMsg{quit: true}
	}
}

// startRuns starts the deliverable, or every ready deliverable of the story.
func (u ui) startRuns(it *item, gears bool) (ui, tea.Cmd) {
	var ready []*deliverable
	switch {
	case it.d != nil && it.d.window != nil:
		u.message = it.d.ID + " has a window already: w goes to " + it.d.window.target
		return u, nil
	case it.d != nil:
		ready = append(ready, it.d)
	case it.level == storyLevel:
		for _, d := range it.deliverables() {
			if d.State == "ready" {
				ready = append(ready, d)
			}
		}
		if len(ready) == 0 {
			u.message = it.story.ID + " has no ready deliverable"
			return u, nil
		}
	default:
		u.message = "s works on a story or a deliverable"
		return u, nil
	}
	run := u.run
	return u, func() tea.Msg {
		var said []string
		for _, d := range ready {
			text, err := run.start(d, gears)
			if err != nil {
				text = err.Error()
			}
			said = append(said, text)
		}
		return doneMsg{text: strings.Join(said, "; "), reload: true}
	}
}

// goToWindow goes to the window of the item. Work under way that has none gets one through
// deliverable-open.
func (u ui) goToWindow(it *item) (ui, tea.Cmd) {
	win := u.windowShown()
	if win == nil && it.task != nil {
		win = it.d.window
	}
	if win != nil {
		return u, switchTo(u.run, u.client, win.target)
	}
	if it.d == nil {
		u.message = "no window here"
		return u, nil
	}
	if it.d.State == "ready" {
		u.message = it.d.ID + " has no window: s starts it"
		return u, nil
	}
	run, client, d := u.run, u.client, it.d
	return u, func() tea.Msg {
		text, err := run.open(client, d)
		if err != nil {
			return doneMsg{text: err.Error()}
		}
		return doneMsg{text: text, quit: true}
	}
}

func (u ui) openPR(it *item) (ui, tea.Cmd) {
	if it.d == nil || it.d.PR == nil || it.d.PR.URL == "" {
		u.message = "no PR to open"
		return u, nil
	}
	run, url := u.run, it.d.PR.URL
	return u, func() tea.Msg {
		if err := run.openURL(url); err != nil {
			return doneMsg{text: "could not open " + url + ": " + err.Error()}
		}
		return doneMsg{text: "opened " + url}
	}
}

func (u ui) askClose(it *item) (ui, tea.Cmd) {
	switch {
	case it.d == nil:
		u.message = "x closes the window of a merged deliverable"
		return u, nil
	case it.d.window == nil:
		u.message = it.d.ID + " has no window"
		return u, nil
	case it.d.State != "merged":
		u.message = it.d.ID + " is not merged"
		return u, nil
	case it.d.window.agent == "working" || it.d.window.agent == "waiting":
		u.message = fmt.Sprintf("the agent in %s is %s: it keeps its window", it.d.window.target, it.d.window.agent)
		return u, nil
	}
	run, d := u.run, it.d
	u.ask = &question{
		text: fmt.Sprintf("Close %s, the window of %s? The worktree and the branch stay.", d.window.target, d.ID),
		yes: func() tea.Msg {
			if err := run.closeWindow(d.plan.root, d.Handle); err != nil {
				return doneMsg{text: "could not close " + d.window.target + ": " + err.Error()}
			}
			return doneMsg{text: "closed " + d.window.target, reload: true}
		},
	}
	return u, nil
}

func (u ui) askArchive(it *item) (ui, tea.Cmd) {
	if it.story == nil || it.run || len(it.story.Plans) == 0 {
		u.message = "a archives a story that has a plan"
		return u, nil
	}
	st := it.story
	var open []string
	for _, d := range st.deliverables {
		if d.State != "merged" {
			open = append(open, d.ID+" ("+d.State+")")
		}
	}
	text := fmt.Sprintf("Archive %s? Its files move to tasks/completed/.", st.ID)
	if len(open) > 0 {
		text = fmt.Sprintf("Archive %s? %s not merged: %s. Its files move to tasks/completed/ all the same.",
			st.ID, count(len(open), "deliverable is", "deliverables are"), strings.Join(open, ", "))
	}
	run, root, force, plans := u.run, u.root, len(open) > 0, st.Plans
	u.ask = &question{
		text: text,
		yes: func() tea.Msg {
			for _, path := range plans {
				if err := run.archive(root, path, force); err != nil {
					return doneMsg{text: "could not archive " + st.ID + ": " + err.Error(), reload: true}
				}
			}
			return doneMsg{text: "archived " + st.ID, reload: true}
		},
	}
	return u, nil
}

func (u ui) openChart(it *item) tea.Cmd {
	run, root, path := u.run, u.root, ""
	if it.feature != nil {
		path = it.feature.Path
	}
	return func() tea.Msg {
		page, err := run.openChart(root, path)
		if err != nil {
			return doneMsg{text: "the chart page did not open: " + err.Error()}
		}
		return doneMsg{text: "opened " + page}
	}
}
