package main

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
	"github.com/stretchr/testify/require"
)

// screen drives the program the way Bubble Tea does: a key goes to Update, and each command
// that Update returns runs, and its message goes back to Update.
type screen struct {
	t    *testing.T
	u    ui
	now  time.Time
	quit bool
}

func openOn(t *testing.T, f *fakeRunner, underWay bool) *screen {
	t.Helper()
	s := &screen{t: t, now: time.Date(2026, 10, 20, 9, 0, 0, 0, time.UTC)}
	s.u = newUI(f, "/dev/ttys004", "/repos/a", 2, underWay)
	s.u.tick = func() tea.Cmd { return nil }
	s.u.now = func() time.Time { return s.now }
	s.send(tea.WindowSizeMsg{Width: 200, Height: 60})
	s.run(s.u.Init())
	return s
}

func (s *screen) send(msg tea.Msg) {
	next, cmd := s.u.Update(msg)
	s.u = next.(ui)
	s.run(cmd)
}

func (s *screen) run(cmd tea.Cmd) {
	if cmd == nil {
		return
	}
	switch msg := cmd().(type) {
	case nil:
	case tea.BatchMsg:
		for _, c := range msg {
			s.run(c)
		}
	case tea.QuitMsg:
		s.quit = true
	default:
		s.send(msg)
	}
}

func (s *screen) press(keys ...string) {
	named := map[string]tea.KeyType{"enter": tea.KeyEnter, "esc": tea.KeyEsc, "tab": tea.KeyTab, "left": tea.KeyLeft, "right": tea.KeyRight}
	for _, k := range keys {
		if kind, ok := named[k]; ok {
			s.send(tea.KeyMsg{Type: kind})
		} else {
			s.send(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(k)})
		}
	}
}

func (s *screen) write(text string) {
	for _, r := range text {
		s.press(string(r))
	}
}

func (s *screen) lines() []string { return strings.Split(ansi.Strip(s.u.View()), "\n") }

// tree is the rows of the tree, without the border, the cursor and the space at both ends.
func (s *screen) tree() []string {
	width := s.u.layout().treeWidth
	var rows []string
	for _, l := range s.lines()[3:] {
		if !strings.HasPrefix(l, "│") {
			break
		}
		text := string([]rune(l)[1 : width-1])
		if text = strings.TrimSpace(strings.TrimPrefix(text, "▌")); text != "" {
			rows = append(rows, strings.Join(strings.Fields(strings.NewReplacer("│", "", "▸", "", "▾", "").Replace(text)), " "))
		}
	}
	return rows
}

// panel is the text of the right panel, without its borders.
func (s *screen) panel() []string {
	l := s.u.layout()
	var rows []string
	for _, one := range s.lines()[1 : l.panelHeight+1] {
		text := []rune(one)[l.treeWidth:]
		rows = append(rows, strings.TrimRight(strings.Trim(string(text), "│"), " "))
	}
	return rows
}

func (s *screen) panelHas(texts ...string) {
	s.t.Helper()
	all := strings.Join(s.panel(), "\n")
	for _, text := range texts {
		require.Contains(s.t, all, text)
	}
}

func (s *screen) message() string { l := s.lines(); return strings.TrimSpace(l[len(l)-2]) }
func (s *screen) path() string    { return strings.TrimSpace(s.lines()[0]) }

// to opens the tree to every task, and puts the cursor on the item with that name.
func (s *screen) to(name string) {
	s.t.Helper()
	found := false
	s.u.tree.root.walk(func(it *item) {
		if !found && strings.Contains(it.name(), name) {
			found = true
			s.u.tree.reveal(it)
		}
	})
	require.True(s.t, found, "no item is named %q", name)
}

func (s *screen) coloured(text string) string {
	s.t.Helper()
	for _, l := range strings.Split(s.u.View(), "\n") {
		if strings.Contains(ansi.Strip(l), text) {
			return l
		}
	}
	s.t.Fatalf("no line contains %q", text)
	return ""
}

func inTrueColour(t *testing.T) {
	t.Helper()
	before := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.TrueColor)
	t.Cleanup(func() { lipgloss.SetColorProfile(before) })
}

func signInWork() work { return work{Features: []feature{signIn()}} }

func only(p *plan) work { return work{WithoutFeature: []*plan{p}} }

func TestUI(t *testing.T) {
	t.Run("the tree", func(t *testing.T) {
		t.Run("under way shows the stories with open work, with their deliverables, and no other story", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			require.Equal(t, []string{"a 0/4", "● Sign in 0/4", "● US-003 Under way 0/2", "● building ! stopped at 1/3 1/3", "○ next start it 0/2"}, s.tree())
		})

		t.Run("all work of a repo with one feature opens to its stories", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), false)

			require.Equal(t, []string{"a 0/4", "● Sign in 0/4", "○ US-001 Plan me -", "○ US-002 Approve me -", "● US-003 Under way 1 for you 0/2", "◌ US-004 Wait for me -"}, s.tree())
		})

		t.Run("a repo with nothing under way opens on all work", func(t *testing.T) {
			w := signInWork()
			w.Features[0].Stories = w.Features[0].Stories[:1]

			s := openOn(t, newFake(w, nil), true)

			require.Contains(t, s.lines()[1], "All work")
			require.Contains(t, s.tree(), "○ US-001 Plan me -")
		})

		t.Run("the features under way come before the proposed and the merged ones", func(t *testing.T) {
			w := work{Features: []feature{{Path: "a.md", Title: "Old", State: "merged"}, {Path: "b.md", Title: "Proposal: New", State: "proposed"}, {Path: "c.md", Title: "Now", State: "in-progress"}}}

			s := openOn(t, newFake(w, nil), false)

			require.Equal(t, []string{"a 0/0", "● Now 0/0", "· New 0/0", "✓ Old 0/0"}, s.tree())
		})

		t.Run("o opens a deliverable to its tasks", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)
			s.to("building")

			s.press("o", "j")

			require.Contains(t, s.tree(), "✓ 1 Draw the form")
			require.Equal(t, "a › feature Sign in › story US-003 › deliverable building › task 1 Draw the form", s.path())
		})

		t.Run("o folds an open item, and h goes to the item above", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)
			s.to("US-003")

			s.press("o")
			require.NotContains(t, strings.Join(s.tree(), "\n"), "building")
			require.Contains(t, s.path(), "story US-003")
			s.press("h")

			require.Equal(t, "a › feature Sign in", s.path())
		})

		t.Run("o on a task folds its deliverable", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)
			s.to("Draw the form")

			s.press("o")

			require.Contains(t, s.path(), "deliverable building")
			require.NotContains(t, strings.Join(s.tree(), "\n"), "Draw the form")
		})

		t.Run("h on the repo stays in the tool", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			s.press("h")

			require.False(t, s.quit)
			require.Equal(t, "nothing is above the repo: q closes the tool", s.message())
		})

		t.Run("+ and - open and fold the full tree by one level", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			s.press("+")
			opened := s.tree()
			s.press("-", "-")

			require.Contains(t, opened, "○ 2 Check the password")
			require.Equal(t, []string{"a 0/4", "● Sign in 0/4", "● US-003 Under way 1 for you 0/2"}, s.tree())
		})

		t.Run("u changes between the work under way and all work, on the same item", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)
			s.to("next")

			s.press("u")

			require.Contains(t, s.lines()[1], "All work")
			require.Contains(t, s.path(), "deliverable next")
		})

		t.Run("u on an item that is not under way goes to the item above it that is", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), false)
			s.to("US-001")

			s.press("u")

			require.Equal(t, "a › feature Sign in", s.path())
		})

		t.Run("the filter shows each match with the items above it, and esc clears it", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), false)

			s.press("/")
			s.write("password")
			s.press("enter")
			matches := s.tree()
			s.press("esc")

			require.Equal(t, []string{"a 0/4", "● Sign in 0/4", "● US-003 Under way 0/2", "● building ! stopped at 1/3 1/3", "○ 2 Check the password"}, matches)
			require.Greater(t, len(s.tree()), 5)
			require.False(t, s.quit)
		})

		t.Run("the cursor stays on its item when the windows and the work are read again", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			s := openOn(t, f, true)
			s.to("next")
			f.tree.Features[0].Stories = append([]featureStory{{ID: "US-000", Key: "sign-in/US-000", State: "in-progress",
				Deliverables: signIn().Stories[2].Deliverables}}, f.tree.Features[0].Stories...)

			s.now = s.now.Add(2 * time.Minute)
			s.send(tickMsg{})

			require.Contains(t, s.path(), "story US-003 › deliverable next")
			require.Contains(t, strings.Join(s.tree(), "\n"), "US-000")
		})
	})

	t.Run("work without a feature", func(t *testing.T) {
		tasks := []task{{N: 1, Title: "Find the date", Done: true}, {N: 2, Title: "Change it"}}

		t.Run("a story with no feature is under the features, with its deliverables", func(t *testing.T) {
			w := signInWork()
			w.WithoutFeature = []*plan{planIn("FIR-7", "dial", "awaiting-merge", deliverableJSON("start", "awaiting-merge", 4, 4))}

			s := openOn(t, newFake(w, nil), true)

			require.Equal(t, []string{"Without a feature", "◆ FIR-7 The story dial 0/1", "◆ start ! open a PR 4/4"}, s.tree()[5:])
			s.to("start")
			require.Equal(t, "a › story FIR-7 › deliverable start", s.path())
		})

		t.Run("a run with no plan is one row, with its tasks directly under it", func(t *testing.T) {
			s := openOn(t, newFake(only(runIn("fix-date", "in-progress", "the date is wrong", tasks...)), nil), true)
			s.to("fix-date")

			s.press("o")

			require.Equal(t, []string{"a 0/0", "Without a feature", "● fix-date run ! stopped at 1/2 1/2", "✓ 1 Find the date", "○ 2 Change it"}, s.tree())
			require.Equal(t, "a › run fix-date", s.path())
			s.panelHas("request    the date is wrong", "none: no plan holds this run")
		})

		t.Run("a run that did not decompose says that it has no tasks yet", func(t *testing.T) {
			run := runIn("new-run", "in-progress", "say why")
			f := newFake(only(run), []pane{inWorktree("W:4", "%4", "new-run")}, agent{Pane: "%4", Status: "working"})
			run.Deliverables[0] = rawOf(deliverableJSON("new-run", "in-progress", 0, 0, "worktree", worktreeOf("new-run")))

			s := openOn(t, f, true)

			require.Contains(t, s.tree(), "● new-run run no tasks yet -")
		})

		t.Run("a stopped run needs no person, and shows only in all work", func(t *testing.T) {
			w := signInWork()
			w.WithoutFeature = []*plan{runIn("lost", "stopped", "given up")}
			s := openOn(t, newFake(w, nil), true)
			require.NotContains(t, strings.Join(s.tree(), "\n"), "lost")

			s.press("u")

			require.Contains(t, s.tree(), "✗ lost run stopped -")
			require.Len(t, s.u.tree.root.forPerson(), 1)
		})
	})

	t.Run("what a deliverable needs", func(t *testing.T) {
		pr := func(state string, draft bool, review, checks string) []any {
			return []any{"pr", prJSON(12, state, draft, review, checks)}
		}
		for _, c := range []struct {
			name, state, agent string
			more               []any
			need               string
		}{
			{"an agent that waits needs an answer", "in-progress", "waiting", nil, "answer the agent"},
			{"an agent that works needs nothing", "in-progress", "working", nil, "working"},
			{"a run with no agent stopped", "in-progress", "", nil, "the run stopped at 1/3"},
			{"a merged one with a window can close it", "merged", "done", nil, "merged: close the window"},
			{"one with no PR needs one", "awaiting-merge", "", nil, "open a PR"},
			{"a PR whose checks fail", "awaiting-merge", "", pr("open", false, "", "fail"), "PR #12: checks fail"},
			{"a PR with requested changes", "awaiting-merge", "", pr("open", false, "changes-requested", ""), "PR #12: changes requested"},
			{"a draft", "awaiting-merge", "", pr("open", true, "", ""), "PR #12 is a draft: mark it ready"},
			{"an approved PR", "awaiting-merge", "", pr("open", false, "approved", ""), "PR #12 is approved: merge it"},
			{"a PR in review", "awaiting-merge", "", pr("open", false, "", ""), "PR #12 is in review"},
			{"a closed PR", "awaiting-merge", "", pr("closed", false, "", ""), "PR #12 is closed, not merged"},
			{"a merged PR with work after it", "awaiting-merge", "", pr("merged", false, "", ""), "PR #12 merged, commits after it"},
			{"a blocked one waits", "blocked", "", []any{"blocked_by", []string{"first"}}, "waits on first"},
			{"a ready one can start", "ready", "", nil, "start it"},
		} {
			t.Run(c.name, func(t *testing.T) {
				var panes []pane
				var agents []agent
				more := append([]any{"worktree", worktreeOf("one")}, c.more...)
				if c.agent != "" {
					panes, agents = []pane{inWorktree("W:3", "%3", "one")}, []agent{{Pane: "%3", Status: c.agent}}
				}
				s := openOn(t, newFake(only(planIn("AGE-1", "s", "in-progress", deliverableJSON("one", c.state, 1, 3, more...))), panes, agents...), false)

				s.to("one")

				s.panelHas(c.need)
			})
		}

		t.Run("the overview of the repo lists what waits for a person, and enter goes to it", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			s.panelHas("For you now: 1", "US-003 building  the run stopped at 1/3")
			s.press("enter", "enter")

			require.Contains(t, s.path(), "deliverable building")
		})
	})

	t.Run("windows", func(t *testing.T) {
		t.Run("a pane deeper in the worktree still holds the deliverable, and another name that starts the same does not", func(t *testing.T) {
			deep, other := inWorktree("W:3", "%3", "building"), inWorktree("W:4", "%4", "building-2")
			deep.path += "/internal/auth"

			s := openOn(t, newFake(signInWork(), []pane{other, deep}, agent{Pane: "%3", Status: "working"}), true)
			s.to("building")

			s.panelHas("window     W:3")
		})

		t.Run("the overview shows the end of the pane of the agent", func(t *testing.T) {
			f := newFake(signInWork(), []pane{inWorktree("W:3", "%3", "building")}, agent{Pane: "%3", Status: "waiting"})
			f.captured["%3"] = "Which one do you want?"
			s := openOn(t, f, true)

			s.press("j", "j", "j")

			s.panelHas("tmux window W:3", "Which one do you want?")
		})

		t.Run("the story takes the colour that the driver gave its windows", func(t *testing.T) {
			inTrueColour(t)
			p := inWorktree("W:3", "%3", "building")
			p.storyPlan, p.storyColour = "/repos/a/tasks/age-3-under-way/plan.yaml", "#ff79c6"

			s := openOn(t, newFake(signInWork(), []pane{p}), true)

			require.Contains(t, s.coloured("US-003 "), "48;2;255;121;198")
		})

		t.Run("the orchestrator of a story shows on its row, and w goes to it", func(t *testing.T) {
			p := pane{window: "W:2", name: "main", id: "%2", path: "/repos/a", orchestrates: []string{"/repos/a/tasks/age-3-under-way/plan.yaml"}}
			f := newFake(signInWork(), []pane{p}, agent{Pane: "%2", Status: "waiting"})
			s := openOn(t, f, true)
			s.to("US-003")

			require.Contains(t, s.tree(), "● US-003 Under way ? answer 0/2")
			s.press("w")

			require.Equal(t, []string{"switch /dev/ttys004 to W:2"}, f.actions())
			require.True(t, s.quit)
		})

		t.Run("the windows of this repo with an agent and no work come last, and those of other repos are left out", func(t *testing.T) {
			panes := []pane{{window: "W:8", name: "notes", id: "%8", path: "/repos/a"}, {window: "X:1", name: "far", id: "%9", path: "/repos/b"}}

			s := openOn(t, newFake(signInWork(), panes, agent{Pane: "%8", Status: "waiting", Title: "✳ Write notes"}, agent{Pane: "%9", Status: "waiting"}), true)

			rows := s.tree()
			require.Equal(t, []string{"Other windows", "Write notes W:8 ? answer"}, rows[len(rows)-2:])
		})
	})

	t.Run("going in and back", func(t *testing.T) {
		t.Run("l goes into the panel, then into the row, and h goes back one place each time", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)
			s.to("US-003")

			s.press("l")
			require.True(t, s.u.inPanel)
			s.press("j", "l")
			require.Contains(t, s.path(), "deliverable next")
			require.True(t, s.u.inPanel)

			s.press("h")
			require.True(t, strings.HasSuffix(s.path(), "story US-003 Under way"))
			require.True(t, s.u.inPanel)
			s.press("h")
			require.False(t, s.u.inPanel)
			require.Contains(t, s.path(), "story US-003")
		})

		t.Run("h goes back to the tab that l left", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)
			s.to("US-003")
			s.press("2", "l", "l")
			require.Contains(t, s.path(), "deliverable building")

			s.press("1", "h")

			require.Equal(t, timelineTab, s.u.tab)
			require.Contains(t, s.path(), "story US-003")
		})

		t.Run("] and [ go through the tabs, from the last to the first too, and stay on the item", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)
			s.to("US-003")
			var shown []tab

			for _, k := range []string{"]", "]", "]", "]", "["} {
				s.press(k)
				shown = append(shown, s.u.tab)
			}

			require.Equal(t, []tab{timelineTab, statsTab, decisionsTab, overviewTab, decisionsTab}, shown)
			require.Contains(t, s.path(), "story US-003")
		})

		for _, keys := range [][]string{{"right", "left"}, {"enter", "esc"}} {
			t.Run(fmt.Sprintf("%s and %s do the same as l and h", keys[0], keys[1]), func(t *testing.T) {
				s := openOn(t, newFake(signInWork(), nil), true)

				s.press(keys[0])
				require.True(t, s.u.inPanel)
				s.press(keys[1])

				require.False(t, s.u.inPanel)
				require.False(t, s.quit)
			})
		}

		t.Run("q quits from the tree, and from a row deep in the panel", func(t *testing.T) {
			inTree, inPanel := openOn(t, newFake(signInWork(), nil), true), openOn(t, newFake(signInWork(), nil), true)

			inTree.press("q")
			inPanel.press("l", "l", "q")

			require.True(t, inTree.quit)
			require.True(t, inPanel.quit)
		})

		t.Run("z gives the panel the full width, and h gives it back", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			s.press("z")
			require.Zero(t, s.u.layout().treeWidth)
			s.press("h")

			require.NotZero(t, s.u.layout().treeWidth)
		})

		t.Run("a page longer than the panel scrolls with the cursor", func(t *testing.T) {
			var tasks []task
			for i := range 80 {
				tasks = append(tasks, task{N: i + 1, Title: fmt.Sprintf("Do part %d", i+1)})
			}
			s := openOn(t, newFake(only(runIn("long", "in-progress", "", tasks...)), nil), true)
			s.to("long")

			s.press("enter", "G")

			s.panelHas("▌○ 80 Do part 80")
		})
	})

	t.Run("the overview", func(t *testing.T) {
		t.Run("a feature shows its goals with their states, and its counts", func(t *testing.T) {
			w := signInWork()
			w.Features[0].Goals = []goal{{ID: "G1", Text: "Sign in with `one` key", State: "merged"}}
			s := openOn(t, newFake(w, nil), false)

			s.press("j")

			s.panelHas("4: 1 blocked, 1 in-progress, 1 planned, 1 ready", "✓ G1 Sign in with one key", "docs/proposals/sign-in.md")
		})

		t.Run("a story shows what it waits on, and its deliverables by wave", func(t *testing.T) {
			w := signInWork()
			w.Features[0].Stories[2].DependsOn = []string{"sign-in/US-001"}
			w.Features[0].Stories[2].Deliverables = append(w.Features[0].Stories[2].Deliverables,
				plannedJSON("age-3-under-way", "last", "blocked", 0, 1, "wave", 2, "depends_on", []string{"next"}, "base", "next", "blocked_by", []string{"next"}))
			s := openOn(t, newFake(w, nil), true)

			s.to("US-003")

			s.panelHas("waits on   US-001", "wave 1  ● building", "wave 2  ◌ last  <- next  on next")
		})

		t.Run("a deliverable shows its run, with its audit and its tokens", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			r := runRecord{Run: "br-building", StartedAt: time.Date(2026, 10, 20, 7, 0, 0, 0, time.UTC), FinishedAt: time.Date(2026, 10, 20, 8, 5, 0, 0, time.UTC)}
			r.Audit.Rounds = append(r.Audit.Rounds, struct {
				Seconds  int     `json:"seconds"`
				Findings int     `json:"findings"`
				Cost     float64 `json:"cost_usd"`
			}{60, 3, 9.5})
			r.Audit.Findings, r.Audit.Cost = 3, 9.5
			r.Tokens = &struct {
				Output int `json:"output"`
				Turns  int `json:"turns"`
			}{199_201, 187}
			f.records = []runRecord{r}
			s := openOn(t, f, true)

			s.to("building")

			s.panelHas("ran        1h05m", "1 round, 3 findings, $9.50", "199k output in 187 turns")
		})

		t.Run("a task shows how sure its plan is, and its files", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			s.to("Check the password")

			s.panelHas("Task 2: Check the password", "certainty  low", "auth.go")
		})
	})

	t.Run("the timeline", func(t *testing.T) {
		at := func(hour, minute int) time.Time { return time.Date(2026, 10, 20, hour, minute, 0, 0, time.UTC) }

		t.Run("a feature has a row for each story, and hides the merged ones until d", func(t *testing.T) {
			w := signInWork()
			w.Features[0].Stories[1].State = "merged"
			w.Features[0].Stories[1].Deliverables = append(w.Features[0].Stories[1].Deliverables, plannedJSON("age-2-planned", "done", "merged", 1, 1))
			f := newFake(w, nil)
			f.times = map[string]runTimes{"br-done": {Started: at(6, 0), Landed: at(7, 0)}, "br-building": {Started: at(8, 0)}}
			s := openOn(t, f, false)
			s.to("Sign in")

			s.press("2")
			hidden := strings.Join(s.panel(), "\n")
			s.press("d")

			require.Contains(t, hidden, "d shows 1 merged story")
			require.NotContains(t, hidden, "Approve me")
			s.panelHas("When each story ran and landed", "US-002  Approve me", "●")
		})

		t.Run("a deliverable shows each step of its run, with the tasks inside the build", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			minutes := func(n int) *int { n *= 60; return &n }
			f.records = []runRecord{{Run: "br-building", StartedAt: at(7, 0), Seconds: 3600,
				Steps: []runStep{{"ground", at(7, 0), minutes(2)}, {"build", at(7, 2), minutes(38)}, {"audit", at(7, 40), minutes(20)}, {"land", time.Time{}, nil}},
				Tasks: []runTask{{"1", minutes(30)}, {"2", minutes(8)}}}}
			s := openOn(t, f, true)
			s.to("building")

			s.press("2")

			s.panelHas("Where the time of the run went: building", "20m", "1 Draw the form", "30m")
			require.NotContains(t, strings.Join(s.panel(), "\n"), "land ")
		})

		t.Run("the repo shows how many deliverables landed each day, and only those that landed", func(t *testing.T) {
			f := newFake(only(planIn("AGE-9", "s", "merged", deliverableJSON("one", "merged", 1, 1), deliverableJSON("two", "merged", 1, 1), deliverableJSON("three", "ready", 0, 1))), nil)
			f.times = map[string]runTimes{"br-one": {Landed: at(7, 0)}, "br-two": {Finished: at(8, 0)}}
			s := openOn(t, f, false)

			s.press("2")

			s.panelHas("20 Oct", "AGE-9 The story s", "█", "The tallest block here is 2 lands.")
		})
	})

	t.Run("the statistics", func(t *testing.T) {
		seconds := func(n int) *int { return &n }
		record := func(run string, minutes, findings int, cost float64, output int) runRecord {
			r := runRecord{Run: run, StartedAt: time.Date(2026, 10, 1, 8, 0, 0, 0, time.UTC), FinishedAt: time.Date(2026, 10, 1, 9, 0, 0, 0, time.UTC), Seconds: minutes * 60,
				Steps: []runStep{{"build", time.Time{}, seconds(minutes * 45)}, {"audit", time.Time{}, seconds(minutes * 15)}}, Tasks: []runTask{{"1", seconds(600)}}}
			r.Audit.Findings, r.Audit.Cost, r.Audit.Severities = findings, cost, map[string]int{"low": findings}
			if output > 0 {
				r.Tokens = &struct {
					Output int `json:"output"`
					Turns  int `json:"turns"`
				}{output, 1}
			}
			return r
		}
		twoStories := func() *fakeRunner {
			w := signInWork()
			w.Features[0].Stories[1].Deliverables = append(w.Features[0].Stories[1].Deliverables, plannedJSON("age-2-planned", "done", "merged", 1, 1))
			f := newFake(w, nil)
			f.records = []runRecord{record("br-building", 60, 4, 10, 200_000), record("br-next", 20, 1, 2.5, 0), record("br-done", 120, 0, 40, 0), record("br-elsewhere", 999, 99, 999, 9)}
			return f
		}

		t.Run("add up the runs under the item, and say how many have tokens", func(t *testing.T) {
			s := openOn(t, twoStories(), false)
			s.to("US-003")

			s.press("3")

			s.panelHas("40m", "1h20m in all", "200k", "1 of 2 runs", "$12.50", "2.5 a run", "75%", "25%")
		})

		t.Run("have a row for each item under this one, and > sorts them by the next column", func(t *testing.T) {
			s := openOn(t, twoStories(), false)
			s.to("Sign in")
			s.press("3")
			order := func() []string {
				var ids []string
				for _, l := range s.panel() {
					if f := strings.Fields(l); len(f) > 0 && strings.HasPrefix(f[0], "US-") {
						ids = append(ids, f[0])
					}
				}
				return ids
			}

			byTime := order()
			s.press("<")

			require.Equal(t, []string{"US-002", "US-003"}, byTime)
			require.Equal(t, []string{"US-003", "US-002"}, order())
			s.panelHas("▾findings")
		})

		t.Run("enter on a row goes into that item, with its own statistics", func(t *testing.T) {
			s := openOn(t, twoStories(), false)
			s.to("Sign in")

			s.press("3", "enter", "enter")

			require.Contains(t, s.path(), "story US-002")
			s.panelHas("$40.00", "By deliverable")
		})

		t.Run("of a deliverable show the time of each task", func(t *testing.T) {
			s := openOn(t, twoStories(), true)
			s.to("building")

			s.press("3")

			s.panelHas("By task", "1 Draw the form", "10m")
		})

		t.Run("say when no run finished", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			s.press("3")

			s.panelHas("No record gives a finished run here.")
		})
	})

	t.Run("the decisions", func(t *testing.T) {
		recorded := func() *fakeRunner {
			f := newFake(signInWork(), nil)
			f.tree.Features[0].Stories[1].Deliverables = append(f.tree.Features[0].Stories[1].Deliverables, plannedJSON("age-2-planned", "done", "merged", 1, 1))
			entry := func(id int, slug, on, at string, review bool) decision {
				return decision{ID: id, Kind: "ask", On: on, At: at, Decision: "take option " + fmt.Sprint(id), Why: "It is safer.", Note: "Look at `auth.go`.", Review: review,
					StorySlug: slug, File: "/repos/a/tasks/" + slug + "/decisions.md"}
			}
			f.recorded = []decision{entry(1, "age-3-under-way", "building", "2026-10-18 09:00", true), entry(2, "age-3-under-way", "next", "2026-10-19 09:00", true),
				entry(3, "age-3-under-way", "building", "2026-10-20 09:00", false), entry(1, "age-2-planned", "done", "2026-10-17", true), entry(1, "elsewhere", "x", "2026-10-20", true)}
			return f
		}
		listed := func(s *screen) []string {
			var found []string
			for _, l := range s.panel() {
				if i := strings.Index(l, "take option"); i >= 0 && strings.Contains(l, "ask") {
					found = append(found, strings.Join(strings.Fields(strings.TrimPrefix(l, "▌")), " "))
				}
			}
			return found
		}

		t.Run("to review come first, then the newest, and only those of the stories under the item", func(t *testing.T) {
			s := openOn(t, recorded(), false)
			s.to("Sign in")

			s.press("4")

			require.Equal(t, []string{"● 10-19 09:00 ask next take option 2", "● 10-18 09:00 ask building take option 1", "● 10-17 ask done take option 1", "· 10-20 09:00 ask building take option 3"}, listed(s))
			s.panelHas("3 to review", "What to look at", "Look at auth.go.", "It is safer.")
		})

		t.Run("of a deliverable are the ones that name it", func(t *testing.T) {
			s := openOn(t, recorded(), true)
			s.to("building")

			s.press("4")

			require.Len(t, listed(s), 2)
		})

		t.Run("v marks one as reviewed and goes to the next, and the count goes down", func(t *testing.T) {
			f := recorded()
			s := openOn(t, f, true)
			s.to("US-003")
			s.press("4")

			s.press("v")

			require.Equal(t, []string{"reviewed /repos/a/tasks/age-3-under-way 2 in /repos/a undo=false"}, f.actions())
			s.panelHas("1 to review", "✓ 10-19 09:00", "ask · building")
		})

		t.Run("v on a reviewed one takes the mark away", func(t *testing.T) {
			f := recorded()
			f.recorded[1].ReviewedAt = "2026-10-19"
			s := openOn(t, f, true)
			s.to("next")

			s.press("4", "v")

			require.Equal(t, []string{"reviewed /repos/a/tasks/age-3-under-way 2 in /repos/a undo=true"}, f.actions())
		})

		t.Run("v on a decision of the user changes nothing", func(t *testing.T) {
			f := recorded()
			f.recorded = f.recorded[2:3]
			s := openOn(t, f, true)
			s.to("US-003")

			s.press("4", "v")

			require.Empty(t, f.actions())
			require.Equal(t, "you made this decision: it needs no review", s.message())
		})

		t.Run("when clerk cannot mark it, the screen says why", func(t *testing.T) {
			f := recorded()
			f.fails = errors.New("no decision 2")
			s := openOn(t, f, true)
			s.to("US-003")

			s.press("4", "v")

			require.Equal(t, "not marked: no decision 2", s.message())
		})
	})

	t.Run("the next step", func(t *testing.T) {
		for _, c := range []struct{ name, on, action string }{
			{"a ready story gets a window that plans it from its section of the stories file", "US-001",
				"claude window age-1-plan in /repos/a: /deliver-story AGE-1: deliver story US-001 of /repos/a/user-stories/sign-in.md. Read its section, from its ### heading to the next heading, as the story."},
			{"a planned story gets a window that takes its plan through the gate", "US-002",
				"claude window age-2-gate in /repos/a: /deliver-story /repos/a/tasks/age-2-planned/plan.yaml"},
			{"a feature gets a window that delivers it", "Sign in", "claude window deliver-sign-in in /repos/a: /deliver-feature /repos/a/docs/proposals/sign-in.md"},
		} {
			t.Run(c.name, func(t *testing.T) {
				f := newFake(signInWork(), nil)
				s := openOn(t, f, false)
				s.to(c.on)

				s.press("n")

				require.Equal(t, c.action, f.actions()[0])
				require.True(t, s.quit)
			})
		}

		t.Run("a ready story with no ticket is planned by its key", func(t *testing.T) {
			w := signInWork()
			w.Features[0].Stories[0].Ticket = ""
			f := newFake(w, nil)
			s := openOn(t, f, false)
			s.to("US-001")

			s.press("n")

			require.Contains(t, f.actions()[0], "claude window sign-in-us-001-plan in /repos/a: /deliver-story story_id: sign-in/US-001: ")
		})

		t.Run("a proposed feature gets a window that writes its stories", func(t *testing.T) {
			f := newFake(work{Features: []feature{{Path: "docs/proposals/pay.md", Title: "Pay", State: "proposed"}}}, nil)
			s := openOn(t, f, false)

			s.press("j", "n")

			require.Equal(t, "claude window stories-pay in /repos/a: /write-user-story /repos/a/docs/proposals/pay.md", f.actions()[0])
		})

		t.Run("a story under way starts its ready deliverables only, and the work is read again", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			s := openOn(t, f, true)
			s.to("US-003")

			s.press("n")

			require.Equal(t, []string{"start next in /repos/a gears=false"}, f.actions())
			require.Equal(t, "started next", s.message())
			require.Equal(t, 2, strings.Count(strings.Join(f.calls, "\n"), "work of /repos/a fetch=false"))
		})

		t.Run("a blocked story has none, and says so", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			s := openOn(t, f, false)
			s.to("US-004")

			s.press("n")

			require.Empty(t, f.actions())
			require.Equal(t, "US-004 is blocked: no next step here", s.message())
		})
	})

	t.Run("acting on a deliverable", func(t *testing.T) {
		merged := func(agents ...agent) *fakeRunner {
			return newFake(only(planIn("AGE-1", "s", "in-progress", deliverableJSON("one", "merged", 1, 1, "worktree", worktreeOf("one")), deliverableJSON("two", "ready", 0, 1))),
				[]pane{inWorktree("W:3", "%3", "one")}, agents...)
		}

		t.Run("S starts it with gears", func(t *testing.T) {
			f := merged()
			s := openOn(t, f, true)
			s.to("two")

			s.press("S")

			require.Equal(t, []string{"start two in /repos/a gears=true"}, f.actions())
		})

		t.Run("w goes to its window and closes the popup", func(t *testing.T) {
			f := merged()
			s := openOn(t, f, true)
			s.to("one")

			s.press("w")

			require.Equal(t, []string{"switch /dev/ttys004 to W:3"}, f.actions())
			require.True(t, s.quit)
		})

		t.Run("w opens a window for a run that stopped, and stays with the reason when it cannot", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			f.openErr = errors.New("the worktree is gone")
			s := openOn(t, f, true)
			s.to("building")

			s.press("w")

			require.Equal(t, []string{"deliverable-open /dev/ttys004 building in /repos/a"}, f.actions())
			require.Equal(t, "the worktree is gone", s.message())
			require.False(t, s.quit)
		})

		t.Run("x closes the window of a merged one, after a question", func(t *testing.T) {
			f := merged()
			s := openOn(t, f, true)
			s.to("one")

			s.press("x")
			require.Contains(t, s.message(), "Close W:3, the window of one?")
			s.press("n")
			require.Empty(t, f.actions())
			s.press("x", "y")

			require.Equal(t, []string{"close h-one in /repos/a"}, f.actions())
		})

		t.Run("x keeps the window of an agent that works", func(t *testing.T) {
			f := merged(agent{Pane: "%3", Status: "working"})
			s := openOn(t, f, true)
			s.to("one")

			s.press("x")

			require.Equal(t, "the agent in W:3 is working: it keeps its window", s.message())
		})

		t.Run("p opens its PR, and says when it has none", func(t *testing.T) {
			f := newFake(only(planIn("AGE-1", "s", "awaiting-merge", deliverableJSON("one", "awaiting-merge", 1, 1, "pr", prJSON(12, "open", false, "", "")))), nil)
			s := openOn(t, f, true)

			s.press("p")
			require.Equal(t, "no PR to open", s.message())
			s.to("one")
			s.press("p")

			require.Equal(t, []string{"open https://example.test/pull/12"}, f.actions())
		})
	})

	t.Run("archiving a story", func(t *testing.T) {
		t.Run("a names what is not merged, and y archives it all the same", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			s := openOn(t, f, true)
			s.to("US-003")

			s.press("a")
			require.Contains(t, s.message(), "Archive US-003? 2 deliverables are not merged: building (in-progress), next (ready).")
			s.press("y")

			require.Equal(t, []string{"archive /repos/a/tasks/age-3-under-way/plan.yaml in /repos/a force=true"}, f.actions())
		})

		t.Run("when clerk refuses, the screen says why", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			f.fails = errors.New("not archived")
			s := openOn(t, f, true)
			s.to("US-003")

			s.press("a", "y")

			require.Equal(t, "could not archive US-003: not archived", s.message())
		})

		t.Run("a run has no plan to archive", func(t *testing.T) {
			f := newFake(only(runIn("fix", "in-progress", "")), nil)
			s := openOn(t, f, true)
			s.to("fix")

			s.press("a")

			require.Equal(t, "a archives a story that has a plan", s.message())
		})
	})

	t.Run("the screen", func(t *testing.T) {
		for _, size := range [][2]int{{200, 60}, {140, 40}, {90, 40}, {60, 20}} {
			t.Run(fmt.Sprintf("fills %d by %d cells, and no line is wider", size[0], size[1]), func(t *testing.T) {
				f := newFake(signInWork(), []pane{inWorktree("W:3", "%3", "building")}, agent{Pane: "%3", Status: "waiting"})
				f.captured["%3"] = strings.Repeat("a long line of the agent ", 20)
				s := openOn(t, f, true)
				s.send(tea.WindowSizeMsg{Width: size[0], Height: size[1]})

				for _, keys := range [][]string{{}, {"j", "j", "j"}, {"2"}, {"3"}, {"4"}, {"enter"}, {"?"}} {
					s.press(keys...)
					require.Len(t, s.lines(), size[1])
					for _, l := range s.lines() {
						require.LessOrEqual(t, ansi.StringWidth(l), size[0], l)
					}
				}
			})
		}

		t.Run("? shows the keys, and any key closes them", func(t *testing.T) {
			s := openOn(t, newFake(signInWork(), nil), true)

			s.press("?")
			shown := strings.Join(s.lines(), "\n")
			s.press("j")

			require.Contains(t, shown, "any key closes")
			require.NotContains(t, strings.Join(s.lines(), "\n"), "any key closes")
		})

		t.Run("r reads the work again after a fetch", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			s := openOn(t, f, true)

			s.press("r")

			require.Contains(t, f.calls, "work of /repos/a fetch=true")
		})

		t.Run("c opens the chart page of the feature", func(t *testing.T) {
			f := newFake(signInWork(), nil)
			s := openOn(t, f, true)
			s.to("US-003")

			s.press("c")

			require.Equal(t, []string{"chart docs/proposals/sign-in.md in /repos/a"}, f.actions())
		})
	})
}
