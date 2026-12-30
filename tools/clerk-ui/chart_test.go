package main

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func at(hour, minute int) time.Time { return time.Date(2026, 11, 25, hour, minute, 0, 0, time.UTC) }

// storyIn is a story of a feature with one stories file, with its deliverables read.
func storyIn(id string, step int, dependsOn []string, ds ...*deliverable) featureStory {
	return featureStory{ID: id, Key: "s/" + id, Title: "Story " + id, State: "in-progress", Step: step,
		DependsOn: dependsOn, deliverables: ds}
}

func deliverableIn(id, state string, dependsOn ...string) *deliverable {
	return &deliverable{ID: id, State: state, Branch: "br-" + id, DependsOn: dependsOn, PlanPath: "/repos/a/tasks/s/plan.yaml"}
}

func featureOf(stories ...featureStory) feature {
	return feature{Path: "docs/f.md", Title: "F", StoriesFiles: []string{"s.md"}, Stories: stories}
}

// placements are the bars of a chart, one line each: its story, its deliverable, its kind,
// its columns, and the bars that it waits on.
func placements(c chart) []string {
	var lines []string
	for _, l := range c.Lanes {
		for _, b := range l.Bars {
			line := fmt.Sprintf("%s %s %s %d..%d", l.Name, firstOf(b.ID, "-"), b.Kind, b.From, b.To)
			if len(b.Waits) > 0 {
				line += " after " + strings.Join(b.Waits, ", ")
			}
			lines = append(lines, line)
		}
	}
	return lines
}

type columnsAndBars struct {
	times   []time.Time
	columns int
	bars    []string
}

func columnsAndBarsOf(c chart) columnsAndBars {
	return columnsAndBars{times: c.Times, columns: c.Columns, bars: placements(c)}
}

func TestChart(t *testing.T) {
	t.Run("columns", func(t *testing.T) {
		t.Run("each start and each land before now is a column, in the order of time", func(t *testing.T) {
			f := featureOf(storyIn("US-001", 1, nil,
				deliverableIn("build", "merged"), deliverableIn("wire", "merged", "build")))
			times := map[string]runTimes{
				"br-build": {Started: at(9, 0), Finished: at(9, 50), Landed: at(10, 0)},
				"br-wire":  {Started: at(10, 30), Finished: at(10, 55), Landed: at(11, 0)},
			}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, columnsAndBars{
				times:   []time.Time{at(9, 0), at(10, 0), at(10, 30), at(11, 0)},
				columns: 5,
				bars:    []string{"US-001 build merged 0..1", "US-001 wire merged 2..3 after s/US-001 build"},
			}, columnsAndBarsOf(c))
		})

		t.Run("a start at the time of another land shares its column", func(t *testing.T) {
			f := featureOf(storyIn("US-001", 1, nil,
				deliverableIn("build", "merged"), deliverableIn("wire", "merged")))
			times := map[string]runTimes{
				"br-build": {Started: at(9, 0), Landed: at(10, 0)},
				"br-wire":  {Started: at(10, 0), Landed: at(11, 0)},
			}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, []string{"US-001 build merged 0..1", "US-001 wire merged 1..2"}, placements(c))
		})

		t.Run("a run in progress goes from its start to now", func(t *testing.T) {
			f := featureOf(storyIn("US-001", 1, nil, deliverableIn("build", "in-progress")))
			times := map[string]runTimes{"br-build": {Started: at(9, 0)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, columnsAndBars{
				times:   []time.Time{at(9, 0)},
				columns: 3,
				bars:    []string{"US-001 build in-progress 0..1"},
			}, columnsAndBarsOf(c))
		})

		t.Run("a merged deliverable that no record lands ends where its run finished", func(t *testing.T) {
			f := featureOf(storyIn("US-001", 1, nil, deliverableIn("build", "merged")))
			times := map[string]runTimes{"br-build": {Started: at(9, 0), Finished: at(9, 40)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, columnsAndBars{
				times:   []time.Time{at(9, 0), at(9, 40)},
				columns: 3,
				bars:    []string{"US-001 build merged 0..1"},
			}, columnsAndBarsOf(c))
		})

		t.Run("a merged deliverable that no record times has no column", func(t *testing.T) {
			f := featureOf(storyIn("US-001", 1, nil, deliverableIn("build", "merged")))

			c := newChart(f, map[string]runTimes{}, at(12, 0), 2)

			require.Equal(t, columnsAndBars{
				times:   []time.Time{},
				columns: 1,
				bars:    []string{"US-001 build merged -1..-1"},
			}, columnsAndBarsOf(c))
		})

		t.Run("a run of the branch alias gives the times of the deliverable", func(t *testing.T) {
			d := deliverableIn("build", "in-progress")
			d.Alias = "feat/build"
			f := featureOf(storyIn("US-001", 1, nil, d))
			times := map[string]runTimes{"feat/build": {Started: at(9, 0)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, []string{"US-001 build in-progress 0..1"}, placements(c))
		})
	})

	t.Run("planned bars", func(t *testing.T) {
		t.Run("a planned deliverable with nothing open to wait on starts at now", func(t *testing.T) {
			f := featureOf(storyIn("US-001", 1, nil,
				deliverableIn("build", "merged"), deliverableIn("wire", "ready", "build")))
			times := map[string]runTimes{"br-build": {Started: at(9, 0), Landed: at(10, 0)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, columnsAndBars{
				times:   []time.Time{at(9, 0), at(10, 0)},
				columns: 4,
				bars:    []string{"US-001 build merged 0..1", "US-001 wire planned 2..3 after s/US-001 build"},
			}, columnsAndBarsOf(c))
		})

		t.Run("a deliverable starts after the deliverables of its story that it depends on", func(t *testing.T) {
			f := featureOf(storyIn("US-001", 1, nil,
				deliverableIn("build", "in-progress"),
				deliverableIn("wire", "blocked", "build"),
				deliverableIn("ship", "blocked", "wire")))
			times := map[string]runTimes{"br-build": {Started: at(9, 0)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, []string{
				"US-001 build in-progress 0..1",
				"US-001 wire planned 2..3 after s/US-001 build",
				"US-001 ship planned 3..4 after s/US-001 wire",
			}, placements(c))
		})

		t.Run("a deliverable with no dependency in its story starts after the last bar of each story that its story depends on", func(t *testing.T) {
			f := featureOf(
				storyIn("US-001", 1, nil, deliverableIn("build", "merged"), deliverableIn("wire", "ready")),
				storyIn("US-002", 2, []string{"s/US-001"}, deliverableIn("report", "blocked")),
			)
			times := map[string]runTimes{"br-build": {Started: at(9, 0), Landed: at(10, 0)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, []string{
				"US-001 build merged 0..1",
				"US-001 wire planned 2..3",
				"US-002 report planned 3..4 after s/US-001 wire",
			}, placements(c))
		})

		t.Run("a story with no plan is one bar, after the stories that it depends on", func(t *testing.T) {
			f := featureOf(
				storyIn("US-001", 1, nil, deliverableIn("build", "merged")),
				storyIn("US-002", 2, []string{"s/US-001"}),
			)
			times := map[string]runTimes{"br-build": {Started: at(9, 0), Landed: at(10, 0)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, []string{
				"US-001 build merged 0..1",
				"US-002 - not-planned 2..3 after s/US-001 build",
			}, placements(c))
		})
	})

	t.Run("without merged", func(t *testing.T) {
		t.Run("drops the merged stories and the columns that only their bars use", func(t *testing.T) {
			done := storyIn("US-001", 1, nil, deliverableIn("build", "merged"))
			done.State = "merged"
			f := featureOf(done,
				storyIn("US-002", 2, []string{"s/US-001"}, deliverableIn("report", "in-progress"), deliverableIn("ship", "blocked", "report")))
			times := map[string]runTimes{
				"br-build":  {Started: at(9, 0), Landed: at(10, 0)},
				"br-report": {Started: at(10, 30)},
			}

			c := newChart(f, times, at(12, 0), 2).withoutMerged()

			require.Equal(t, columnsAndBars{
				times:   []time.Time{at(10, 30)},
				columns: 4,
				bars:    []string{"US-002 report in-progress 0..1 after s/US-001 build", "US-002 ship planned 2..3 after s/US-002 report"},
			}, columnsAndBarsOf(c))
		})
	})

	t.Run("lanes", func(t *testing.T) {
		t.Run("the stories go in the order of their steps", func(t *testing.T) {
			f := featureOf(
				storyIn("US-002", 2, []string{"s/US-001"}),
				storyIn("US-001", 1, nil),
			)

			c := newChart(f, map[string]runTimes{}, at(12, 0), 2)

			require.Equal(t, []string{
				"US-001 - not-planned 0..1",
				"US-002 - not-planned 1..2 after s/US-001",
			}, placements(c))
		})

		t.Run("a breakdown in tasks/completed/ that a plan of the story also names is drawn once", func(t *testing.T) {
			archived := deliverableIn("build", "merged")
			archived.PlanPath = "/repos/a/tasks/completed/s/build/tasks.md"
			f := featureOf(storyIn("US-001", 1, nil, deliverableIn("build", "merged"), archived))
			times := map[string]runTimes{"br-build": {Started: at(9, 0), Landed: at(10, 0)}}

			c := newChart(f, times, at(12, 0), 2)

			require.Equal(t, []string{"US-001 build merged 0..1"}, placements(c))
		})
	})
}
