package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

// plannedJSON is one deliverable as `clerk feature` prints it: what `clerk story` says of it,
// with its plan and story slug.
func plannedJSON(slug, id, state string, done, total int, more ...any) json.RawMessage {
	d := deliverableJSON(id, state, done, total, append([]any{"plan", "/repos/a/tasks/" + slug + "/plan.yaml", "story_slug", slug}, more...)...)
	raw, err := json.Marshal(d)
	if err != nil {
		panic(err)
	}
	return raw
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
					plannedJSON("age-3-under-way", "building", "in-progress", 1, 3, "worktree", "/repos/a/.worktrees/building"),
					plannedJSON("age-3-under-way", "next", "ready", 0, 2),
				}},
			{ID: "US-004", Key: "sign-in/US-004", StoriesFile: file, Title: "Wait for me", Ticket: "AGE-4", State: "blocked",
				Step: 2, Critical: true, DependsOn: []string{"sign-in/US-001"}, BlockedBy: []string{"sign-in/US-001"},
				Evidence: "sign-in/US-001 not merged"},
		},
	}
}

// chartDetails are the three lines under the legend of the chart.
func chartDetails(s *screen) []string {
	lines := s.lines()
	for i, l := range lines {
		if strings.HasPrefix(l, "── ● merged") && i+3 < len(lines) {
			var details []string
			for _, d := range lines[i+1 : i+4] {
				details = append(details, strings.TrimRight(d, " "))
			}
			return details
		}
	}
	return nil
}

func plannerOn(t *testing.T, p feature, panes []pane, agents ...agent) (*screen, *fakeRunner) {
	t.Helper()
	f := newFake(nil, panes, agents...)
	f.featureList = []feature{{Path: p.Path, Title: p.Title, State: p.State}}
	f.opened = p
	return startApp(t, f, "/repos/a", plannerID), f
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

func TestPlannerView(t *testing.T) {
	t.Run("features", func(t *testing.T) {
		t.Run("with one feature, its stories open at once", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)

			require.True(t, strings.HasPrefix(s.header(), "deliver · Sign in"), s.header())
			require.Contains(t, f.calls, "feature docs/proposals/sign-in.md in /repos/a")
		})

		t.Run("r reads the open feature again after a fetch", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)

			s.press("r")

			require.Equal(t, []string{
				"feature docs/proposals/sign-in.md in /repos/a",
				"feature docs/proposals/sign-in.md in /repos/a after a fetch",
			}, featureCalls(f))
		})

		t.Run("with two, the planner lists them, and enter opens the one under the cursor", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = twoFeatures()
			f.opened = signIn()
			s := startApp(t, f, "/repos/a", plannerID)

			s.press("down", "enter")

			require.Equal(t, []string{"feature user-stories/b.md in /repos/a"}, featureCalls(f))
			require.True(t, strings.HasPrefix(s.header(), "deliver · Second"), s.header())
		})

		t.Run("a feature row shows its state and the counts of its stories and its goals", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = twoFeatures()
			s := startApp(t, f, "/repos/a", plannerID)

			require.Equal(t, []string{
				"ready          stories 0/2    goals 1/3   First  docs/proposals/a.md",
				"merged         stories 1/1    no goals    Second  user-stories/b.md",
			}, s.rows())
		})

		t.Run("the preview of a feature gives its state and its evidence before its file", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = twoFeatures()
			f.files["/repos/a/docs/proposals/a.md"] = "# First\n\n- **G1:** One"
			s := startApp(t, f, "/repos/a", plannerID)

			require.Equal(t, "First  ready\n0/2 stories merged; 1/3 goals done; G3 has no story\n\n# First\n\n- **G1:** One", s.preview())
		})

		t.Run("p starts /deliver-feature on the feature in a window of its own, and goes there", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = twoFeatures()
			s := startApp(t, f, "/repos/a", plannerID)

			s.press("p")

			require.Equal(t, []string{
				"claude window deliver-a in /repos/a: /deliver-feature /repos/a/docs/proposals/a.md",
				"switch /dev/ttys004 to Work:deliver-a",
			}, f.actions())
			require.True(t, s.quit)
		})

		t.Run("p on a proposed feature starts /write-user-story on its proposal, because it has no stories yet", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = append([]feature{{Path: "docs/proposals/new.md", Title: "New", State: "proposed", GoalsTotal: 2}}, twoFeatures()...)
			s := startApp(t, f, "/repos/a", plannerID)

			s.press("p")

			require.Equal(t, []string{
				"claude window stories-new in /repos/a: /write-user-story /repos/a/docs/proposals/new.md",
				"switch /dev/ttys004 to Work:stories-new",
			}, f.actions())
		})

		t.Run("the key help names the skill that p starts for the feature under the cursor", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = append([]feature{{Path: "docs/proposals/new.md", Title: "New", State: "proposed"}}, twoFeatures()...)
			s := startApp(t, f, "/repos/a", plannerID)

			first := s.lines()[len(s.lines())-1]
			s.press("down")

			require.Contains(t, first, "p /write-user-story in a window")
			require.Contains(t, s.lines()[len(s.lines())-1], "p /deliver-feature in a window")
		})

		t.Run("a proposed feature opens on a screen that says how to write its stories", func(t *testing.T) {
			s, _ := plannerOn(t, feature{Path: "docs/proposals/new.md", Title: "New", State: "proposed"}, nil)

			require.Equal(t, []string{"no stories yet · p starts /write-user-story in a window"}, s.rows())
			require.Empty(t, s.selected(), "the hint is not a row, so the cursor does not mark it")
		})

		t.Run("p on the stories of a feature starts what p starts on the list", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)

			s.press("p")

			require.Equal(t, []string{
				"claude window deliver-sign-in in /repos/a: /deliver-feature /repos/a/docs/proposals/sign-in.md",
				"switch /dev/ttys004 to Work:deliver-sign-in",
			}, f.actions())
		})

		t.Run("b on the stories goes back to the list", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = twoFeatures()
			s := startApp(t, f, "/repos/a", plannerID)
			s.press("enter")

			s.press("b")

			require.Len(t, s.rows(), 2)
			require.True(t, strings.HasSuffix(s.rows()[0], "First  docs/proposals/a.md"), s.rows()[0])
		})

		t.Run("with no feature, the planner says what it looked for", func(t *testing.T) {
			s := startApp(t, newFake(nil, nil), "/repos/a", plannerID)

			require.True(t, strings.HasSuffix(s.header(), "no feature: no proposal with **G1:** goal lines, and no stories file"), s.header())
		})
	})

	t.Run("stories", func(t *testing.T) {
		t.Run("a story row shows its state, ID, ticket, the stories it unblocks, its title and what blocks it", func(t *testing.T) {
			s, _ := plannerOn(t, signIn(), nil)

			require.Contains(t, s.rows(), "blocked        US-004  AGE-4     ↑0   Wait for me  [blocked by US-001]")
		})

		t.Run("with two stories files, a story shows its key, because two stories can have one ID", func(t *testing.T) {
			p := signIn()
			p.StoriesFiles = append(p.StoriesFiles, "user-stories/sign-in-later.md")
			s, _ := plannerOn(t, p, nil)

			require.Contains(t, s.rows(), "blocked        sign-in/US-004  AGE-4     ↑0   Wait for me  [blocked by sign-in/US-001]")
		})

		t.Run("a story under way shows its deliverables under it, with what each needs", func(t *testing.T) {
			s, _ := plannerOn(t, signIn(), nil)

			require.Equal(t, []string{"US-001", "US-002", "US-003", "building", "next", "US-004"}, plannedNames(s.rows()))
			require.True(t, strings.HasSuffix(s.rows()[3], "the run stopped at 1/3"), s.rows()[3])
		})

		t.Run("a deliverable in a window shows the window and its agent", func(t *testing.T) {
			s, _ := plannerOn(t, signIn(), []pane{inWorktree("W:5", "%5", "/repos/a", "building")}, agent{Pane: "%5", Status: "working"})

			require.Equal(t, strings.Join(strings.Fields("● in-progress building 1/3 W:5 🤖 working"), " "),
				strings.Join(strings.Fields(s.rows()[3]), " "))
		})

		t.Run("the ID of a story sits on a block of the colour that the driver gave the windows of the story, and no other ID does", func(t *testing.T) {
			inTrueColour(t)
			window := pane{window: "W:4", name: "age-2-gate", id: "%4", path: "/repos/a",
				storyPlan: "/repos/a/tasks/age-2-planned/plan.yaml", storyColour: "#50fa7b"}

			s, _ := plannerOn(t, signIn(), []pane{window})

			require.Equal(t, []bool{true, false}, []bool{
				strings.Contains(s.lineWithColours("US-002"), "48;2;80;250;123"),
				strings.Contains(s.lineWithColours("US-003"), "48;2;"),
			})
		})

		t.Run("a block keeps the columns after the ID in line with the rows that have none", func(t *testing.T) {
			inTrueColour(t)
			window := pane{window: "W:4", name: "age-2-gate", id: "%4", path: "/repos/a",
				storyPlan: "/repos/a/tasks/age-2-planned/plan.yaml", storyColour: "#50fa7b"}

			s, _ := plannerOn(t, signIn(), []pane{window})

			column := func(ticket string) int {
				for _, r := range s.rows() {
					if i := strings.Index(r, ticket); i >= 0 {
						return i
					}
				}
				return -1
			}
			require.Equal(t, column("AGE-3"), column("AGE-2"))
		})

		t.Run("the header names the feature and the runs under way against the limit", func(t *testing.T) {
			s, _ := plannerOn(t, signIn(), nil)

			require.Equal(t, "deliver · Sign in · runs 1 (limit 2)", s.header())
		})
	})

	t.Run("orchestrators", func(t *testing.T) {
		gate := pane{window: "W:4", name: "repo", id: "%4", path: "/repos/a", orchestrates: []string{"/repos/a/tasks/age-2-planned/plan.yaml"}}

		t.Run("a story row names the window of its orchestrator", func(t *testing.T) {
			s, _ := plannerOn(t, signIn(), []pane{gate}, agent{Pane: "%4", Status: "waiting"})

			require.True(t, strings.HasSuffix(s.rows()[1], "Approve me  · W:4 💬 answer the orchestrator"), s.rows()[1])
		})

		t.Run("enter on a story with an orchestrator goes there", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), []pane{gate}, agent{Pane: "%4", Status: "waiting"})
			s.to("US-002")

			s.press("enter")

			require.Equal(t, []string{"switch /dev/ttys004 to W:4"}, f.actions())
		})

		t.Run("n on a planned story goes to its orchestrator, and opens no window for the gate", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), []pane{gate}, agent{Pane: "%4", Status: "waiting"})
			s.to("US-002")

			s.press("n")

			require.Equal(t, []string{"switch /dev/ttys004 to W:4"}, f.actions())
		})
	})

	t.Run("previewing", func(t *testing.T) {
		t.Run("a story shows what it waits on and what waits on it, with their states", func(t *testing.T) {
			s, _ := plannerOn(t, signIn(), nil)

			preview := s.preview()

			require.Contains(t, preview, "US-001  AGE-1  ready  step 1  critical path")
			require.Contains(t, preview, "waited on by:  US-004 blocked")
			require.Contains(t, preview, "unblocks:      2 stories in all")
			require.Contains(t, preview, "goals:         G1")
			require.Contains(t, preview, "stories file:  user-stories/sign-in.md")
		})

		t.Run("a story lists its deliverables by wave, with what each depends on and stacks on", func(t *testing.T) {
			p := signIn()
			p.Stories[2].Deliverables = []json.RawMessage{
				plannedJSON("age-3-under-way", "building", "in-progress", 1, 3, "base", "main"),
				plannedJSON("age-3-under-way", "next", "ready", 0, 2, "wave", 2, "base", "building", "depends_on", []string{"building"}),
			}
			s, _ := plannerOn(t, p, nil)
			s.to("US-003")

			require.Contains(t, s.preview(), strings.Join([]string{
				"deliverables:",
				"  wave 1  ● building  in-progress",
				"  wave 2  ○ next      ready           <- building  on building",
			}, "\n"))
		})
	})

	t.Run("chart", func(t *testing.T) {
		t.Run("t draws a lane for each story under the default branch, and t again shows the story", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)
			f.times = map[string]runTimes{"br-building": {Started: time.Date(2026, 10, 20, 8, 0, 0, 0, time.UTC)}}

			s.press("t")
			chart := s.rows()
			s.press("t")

			require.Equal(t, []string{
				"now",
				"default branch            ──┃┄○┄○",
				"US-001 *  not planned       ╶·○",
				"US-002    not planned       ╶·○",
				"US-003    building        ╶━▶",
				"next              ╶┄○",
				"US-004 *  not planned       │ ╶·○",
			}, chart)
			require.True(t, strings.HasPrefix(s.preview(), "US-001  AGE-1  ready"), s.preview())
		})

		t.Run("the bar under the cursor shows when its run started", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)
			f.times = map[string]runTimes{"br-building": {Started: time.Date(2026, 10, 20, 8, 0, 0, 0, time.UTC)}}

			s.press("t", "j", "j")

			require.Equal(t, []string{
				"US-003 building  in-progress",
				"started 20 Oct 08:00 · runs for 1h00m",
				"waits on: nothing",
			}, chartDetails(s))
		})

		t.Run("the bar under the cursor shows the bars that it waits on", func(t *testing.T) {
			s, _ := plannerOn(t, signIn(), nil)

			s.press("t", "j", "j", "j", "j")

			require.Equal(t, []string{
				"US-004  blocked  Wait for me",
				"no plan yet",
				"waits on: US-001 · sign-in/US-001 not merged",
			}, chartDetails(s))
		})

		t.Run("a merged story is one row with each land, and → shows each deliverable", func(t *testing.T) {
			p := feature{Path: "docs/proposals/sign-in.md", Title: "Sign in", State: "merged",
				StoriesFiles: []string{"user-stories/sign-in.md"},
				Stories: []featureStory{{ID: "US-001", Key: "sign-in/US-001", Title: "Done", State: "merged", Step: 1,
					Deliverables: []json.RawMessage{
						plannedJSON("age-1-done", "first", "merged", 2, 2),
						plannedJSON("age-1-done", "second", "merged", 3, 3),
					}}}}
			s, f := plannerOn(t, p, nil)
			f.times = map[string]runTimes{
				"br-first":  {Started: time.Date(2026, 10, 20, 6, 0, 0, 0, time.UTC), Landed: time.Date(2026, 10, 20, 7, 0, 0, 0, time.UTC)},
				"br-second": {Started: time.Date(2026, 10, 20, 7, 0, 0, 0, time.UTC), Landed: time.Date(2026, 10, 20, 8, 0, 0, 0, time.UTC)},
			}

			s.press("t", "d")
			folded := s.rows()[2:]
			s.press("l")

			require.Equal(t, []string{"US-001    2 deliverables  ╶─●─● │"}, folded)
			require.Equal(t, []string{
				"US-001    first           ╶─●   │",
				"second            ╶─● │",
			}, s.rows()[2:])
		})

		t.Run("the merged stories are hidden at first, with the columns that only they use, and d shows them", func(t *testing.T) {
			p := feature{Path: "docs/proposals/sign-in.md", Title: "Sign in", State: "in-progress",
				StoriesFiles: []string{"user-stories/sign-in.md"},
				Stories: []featureStory{
					{ID: "US-001", Key: "sign-in/US-001", Title: "Done", State: "merged", Step: 1,
						Deliverables: []json.RawMessage{
							plannedJSON("age-1-done", "first", "merged", 2, 2),
							plannedJSON("age-1-done", "second", "merged", 3, 3),
						}},
					{ID: "US-002", Key: "sign-in/US-002", Title: "Under way", State: "in-progress", Step: 1,
						Deliverables: []json.RawMessage{plannedJSON("age-2-under-way", "building", "in-progress", 1, 3)}},
				}}
			s, f := plannerOn(t, p, nil)
			f.times = map[string]runTimes{
				"br-first":    {Started: time.Date(2026, 10, 20, 6, 0, 0, 0, time.UTC), Landed: time.Date(2026, 10, 20, 7, 0, 0, 0, time.UTC)},
				"br-second":   {Started: time.Date(2026, 10, 20, 7, 0, 0, 0, time.UTC), Landed: time.Date(2026, 10, 20, 8, 0, 0, 0, time.UTC)},
				"br-building": {Started: time.Date(2026, 10, 20, 8, 0, 0, 0, time.UTC)},
			}

			s.press("t")
			hidden := s.rows()
			s.press("d")

			require.Equal(t, []string{
				"now",
				"default branch            ──┃┄○",
				"US-002    building        ╶━▶",
			}, hidden)
			require.Equal(t, []string{
				"now",
				"default branch            ──●─●─┃┄○",
				"US-001    2 deliverables  ╶─●─● │",
				"US-002    building            ╶━▶",
			}, s.rows())
		})

		t.Run("o opens the chart page of the feature in the browser", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)

			s.press("o")

			require.Equal(t, []string{"chart docs/proposals/sign-in.md in /repos/a"}, f.actions())
			require.Contains(t, s.header(), "opened http://127.0.0.1:7468/?feature=docs/proposals/sign-in.md")
		})
	})

	t.Run("the next step", func(t *testing.T) {
		t.Run("a ready story gets a window that plans it from its section of the stories file", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)

			s.press("n")

			require.Equal(t, []string{
				"claude window age-1-plan in /repos/a: /deliver-story AGE-1: deliver story US-001 of /repos/a/user-stories/sign-in.md. Read its section, from its ### heading to the next heading, as the story.",
				"switch /dev/ttys004 to Work:age-1-plan",
			}, f.actions())
			require.True(t, s.quit)
		})

		t.Run("a ready story with no ticket gets a window that plans it by its key", func(t *testing.T) {
			p := signIn()
			p.Stories[0].Ticket = ""
			s, f := plannerOn(t, p, nil)

			s.press("n")

			require.Equal(t, []string{
				"claude window sign-in-us-001-plan in /repos/a: /deliver-story story_id: sign-in/US-001: deliver story US-001 of /repos/a/user-stories/sign-in.md. Read its section, from its ### heading to the next heading, as the story.",
				"switch /dev/ttys004 to Work:sign-in-us-001-plan",
			}, f.actions())
		})

		t.Run("a planned story gets a window that takes its plan through the gate", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)
			s.to("US-002")

			s.press("n")

			require.Equal(t, []string{
				"claude window age-2-gate in /repos/a: /deliver-story /repos/a/tasks/age-2-planned/plan.yaml",
				"switch /dev/ttys004 to Work:age-2-gate",
			}, f.actions())
		})

		t.Run("a story under way starts its ready deliverables only, in the background, and reads the stories again", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)
			s.to("US-003")

			s.press("n")

			require.Equal(t, []string{"start next in /repos/a gears=false"}, f.actions())
			require.Len(t, featureCalls(f), 2)
			require.True(t, strings.HasSuffix(s.header(), "started next"), s.header())
		})

		t.Run("a blocked story has no next step, and says so", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)
			s.to("US-004")

			s.press("n")

			require.Empty(t, f.actions())
			require.True(t, strings.HasSuffix(s.header(), "US-004 is blocked: no next step here"), s.header())
		})
	})

	t.Run("starting a deliverable", func(t *testing.T) {
		t.Run("s starts the deliverable in the background", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)
			s.to("next")

			s.press("s")

			require.Equal(t, []string{"start next in /repos/a gears=false"}, f.actions())
		})

		t.Run("g starts it with gears", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), nil)
			s.to("next")

			s.press("g")

			require.Equal(t, []string{"start next in /repos/a gears=true"}, f.actions())
		})

		t.Run("enter on a deliverable with a window goes to that window", func(t *testing.T) {
			s, f := plannerOn(t, signIn(), []pane{inWorktree("W:5", "%5", "/repos/a", "building")}, agent{Pane: "%5", Status: "working"})
			s.to("building")

			s.press("enter")

			require.Equal(t, []string{"switch /dev/ttys004 to W:5"}, f.actions())
			require.True(t, s.quit)
		})
	})
}

func featureCalls(f *fakeRunner) []string {
	var calls []string
	for _, c := range f.calls {
		if strings.HasPrefix(c, "feature ") {
			calls = append(calls, c)
		}
	}
	return calls
}

// plannedNames are the IDs of the stories and the deliverables, in the order shown.
func plannedNames(rows []string) []string {
	out := make([]string, 0, len(rows))
	for _, r := range rows {
		f := strings.Fields(r)
		switch {
		case len(f) >= 3 && strings.ContainsAny(f[0], "●○◌✓"):
			out = append(out, f[2])
		case len(f) >= 2:
			out = append(out, f[1])
		}
	}
	return out
}
