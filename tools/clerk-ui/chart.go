package main

import (
	"slices"
	"sort"
	"strings"
	"time"
)

// barKind is how the chart draws a bar.
type barKind string

const (
	barMerged        barKind = "merged"
	barInProgress    barKind = "in-progress"
	barAwaitingMerge barKind = "awaiting-merge"
	barPlanned       barKind = "planned"
	barNotPlanned    barKind = "not-planned"
	barDeferred      barKind = "deferred"
)

// runTimes are when the run of a deliverable started and finished, and when the
// deliverable landed on the default branch. A zero time is one that no record gives.
type runTimes struct {
	Started  time.Time
	Finished time.Time
	Landed   time.Time
}

// chartBar is a deliverable, or a story with no plan, from its start to its land. From
// and To are columns of the chart, and both are -1 when no record gives a time.
type chartBar struct {
	Ref      string    `json:"ref"`
	ID       string    `json:"id"`
	Title    string    `json:"title"`
	State    string    `json:"state"`
	Kind     barKind   `json:"kind"`
	From     int       `json:"from"`
	To       int       `json:"to"`
	Waits    []string  `json:"waits"`
	Started  time.Time `json:"started,omitzero"`
	Finished time.Time `json:"finished,omitzero"`
	Landed   time.Time `json:"landed,omitzero"`
	Evidence string    `json:"evidence"`

	dependsOn []string // the IDs of the deliverables of its own story
}

func newChartBar(storyKey string, d *deliverable, t runTimes, now time.Time) chartBar {
	b := chartBar{
		Ref: storyKey + " " + d.ID, ID: d.ID, Title: d.Title, State: d.State, From: -1, To: -1, Waits: []string{},
		Started: notAfter(t.Started, now), Finished: notAfter(t.Finished, now), Landed: notAfter(t.Landed, now),
		Evidence: d.Evidence, dependsOn: d.DependsOn,
	}
	switch {
	case d.State == "merged":
		b.Kind = barMerged
	case d.State == "deferred":
		b.Kind = barDeferred
	case d.State == "awaiting-merge":
		b.Kind = barAwaitingMerge
	case d.State == "in-progress", d.State == "scaffolded" && !t.Started.IsZero():
		b.Kind = barInProgress
	default:
		b.Kind = barPlanned
	}
	return b
}

// end is the time at the end of a merged bar: its land, else the end of its run.
func (b chartBar) end() time.Time {
	if b.Landed.IsZero() {
		return b.Finished
	}
	return b.Landed
}

func (b chartBar) isPlanned() bool { return b.Kind == barPlanned || b.Kind == barNotPlanned }

// chartLane is one story, with a bar for each of its deliverables.
type chartLane struct {
	Key       string     `json:"key"`
	Name      string     `json:"name"`
	Title     string     `json:"title"`
	State     string     `json:"state"`
	Step      int        `json:"step"`
	Critical  bool       `json:"critical"`
	DependsOn []string   `json:"depends_on"`
	Bars      []chartBar `json:"bars"`

	dependsOnKeys []string
}

func (l *chartLane) bar(id string) *chartBar {
	for i := range l.Bars {
		if l.Bars[i].ID == id {
			return &l.Bars[i]
		}
	}
	return nil
}

// chart is a feature as one lane for each story, in the order of the steps. Each start
// and each land before now has a column, in the order of time. Now has the next column,
// and the planned bars take the columns after it, each after the bars that it waits on.
type chart struct {
	Feature string      `json:"feature"`
	Title   string      `json:"title"`
	State   string      `json:"state"`
	Now     time.Time   `json:"now"`
	Limit   int         `json:"limit"`
	Running int         `json:"running"`
	Times   []time.Time `json:"times"`
	Columns int         `json:"columns"`
	Lanes   []chartLane `json:"lanes"`
}

// newChart reads the deliverables that readDeliverables put on the stories of `f`, and
// the times of their runs by branch.
func newChart(f feature, times map[string]runTimes, now time.Time, limit int) chart {
	c := chart{Feature: f.Path, Title: f.Title, State: f.State, Now: now, Limit: limit, Running: len(f.Running),
		Times: []time.Time{}, Lanes: []chartLane{}}
	stories := make([]*featureStory, len(f.Stories))
	for i := range f.Stories {
		stories[i] = &f.Stories[i]
	}
	sort.SliceStable(stories, func(i, j int) bool { return stories[i].Step < stories[j].Step })
	for _, st := range stories {
		lane := chartLane{Key: st.Key, Name: f.storyName(st.Key), Title: st.Title, State: st.State, Step: st.Step,
			Critical: st.Critical, DependsOn: []string{}, dependsOnKeys: st.DependsOn}
		for _, key := range st.DependsOn {
			lane.DependsOn = append(lane.DependsOn, f.storyName(key))
		}
		for _, d := range c.withoutArchivedCopies(st.deliverables) {
			lane.Bars = append(lane.Bars, newChartBar(st.Key, d, times[firstOf(d.Alias, d.Branch)], now))
		}
		if len(lane.Bars) == 0 {
			lane.Bars = []chartBar{{Ref: st.Key, Title: st.Title, State: st.State, Kind: barNotPlanned,
				From: -1, To: -1, Waits: []string{}, Evidence: st.Evidence}}
		}
		c.Lanes = append(c.Lanes, lane)
	}
	c.placeRecorded()
	c.placePlanned()
	for i := range c.Lanes {
		bars := c.Lanes[i].Bars
		sort.SliceStable(bars, func(a, b int) bool { return bars[a].From < bars[b].From })
	}
	return c
}

func (c chart) nowColumn() int { return len(c.Times) }

// withoutMerged is the chart without the lanes of the merged stories, and without the
// columns that only their bars used.
func (c chart) withoutMerged() chart {
	now := c.nowColumn()
	shown := c
	shown.Lanes, shown.Times = []chartLane{}, []time.Time{}
	used := map[int]bool{}
	for _, l := range c.Lanes {
		if l.State == "merged" {
			continue
		}
		shown.Lanes = append(shown.Lanes, l)
		for _, b := range l.Bars {
			used[b.From], used[b.To] = true, true
		}
	}
	index := map[int]int{}
	for col := 0; col < now; col++ {
		if used[col] {
			index[col] = len(shown.Times)
			shown.Times = append(shown.Times, c.Times[col])
		}
	}
	dropped := now - len(shown.Times)
	column := func(col int) int {
		switch {
		case col < 0:
			return col
		case col < now:
			return index[col]
		}
		return col - dropped
	}
	for i := range shown.Lanes {
		bars := slices.Clone(shown.Lanes[i].Bars)
		for j := range bars {
			bars[j].From, bars[j].To = column(bars[j].From), column(bars[j].To)
		}
		shown.Lanes[i].Bars = bars
	}
	shown.Columns = c.Columns - dropped
	return shown
}

// merged counts the lanes of the merged stories.
func (c chart) merged() int {
	n := 0
	for _, l := range c.Lanes {
		if l.State == "merged" {
			n++
		}
	}
	return n
}

func (c chart) find(ref string) (*chartLane, *chartBar) {
	for i := range c.Lanes {
		for j := range c.Lanes[i].Bars {
			if c.Lanes[i].Bars[j].Ref == ref {
				return &c.Lanes[i], &c.Lanes[i].Bars[j]
			}
		}
	}
	return nil, nil
}

// withoutArchivedCopies drops a breakdown in tasks/completed/ that a plan of the same
// story also names: `clerk feature` gives a landed deliverable once for its plan and once for
// its archived breakdown.
func (c chart) withoutArchivedCopies(ds []*deliverable) []*deliverable {
	planned := map[string]bool{}
	for _, d := range ds {
		if !strings.HasSuffix(d.PlanPath, ".md") {
			planned[d.ID] = true
		}
	}
	var kept []*deliverable
	for _, d := range ds {
		if strings.HasSuffix(d.PlanPath, ".md") && planned[d.ID] {
			continue
		}
		kept = append(kept, d)
	}
	return kept
}

// placeRecorded gives a column to each time that a record gives, and places the bars
// that started.
func (c *chart) placeRecorded() {
	var times []time.Time
	c.eachBar(func(_ *chartLane, b *chartBar) {
		switch b.Kind {
		case barMerged:
			if end := b.end(); !end.IsZero() {
				times = append(times, end)
				if !b.Started.IsZero() && !b.Started.After(end) {
					times = append(times, b.Started)
				}
			}
		case barInProgress, barAwaitingMerge:
			if !b.Started.IsZero() {
				times = append(times, b.Started)
			}
		}
	})
	sort.Slice(times, func(i, j int) bool { return times[i].Before(times[j]) })
	for _, t := range times {
		if n := len(c.Times); n == 0 || !c.Times[n-1].Equal(t) {
			c.Times = append(c.Times, t)
		}
	}
	column := func(t time.Time) int {
		return sort.Search(len(c.Times), func(i int) bool { return !c.Times[i].Before(t) })
	}
	now := c.nowColumn()
	c.eachBar(func(_ *chartLane, b *chartBar) {
		switch b.Kind {
		case barMerged:
			if end := b.end(); !end.IsZero() {
				b.From, b.To = column(end), column(end)
				if !b.Started.IsZero() && !b.Started.After(end) {
					b.From = column(b.Started)
				}
			}
		case barInProgress, barAwaitingMerge:
			b.From, b.To = now, now
			if !b.Started.IsZero() {
				b.From = column(b.Started)
			}
		}
	})
}

// placePlanned gives each bar the bars that it waits on, and places each planned bar after
// them. A deliverable waits on the deliverables of its story that it depends on. One with
// none waits on the last bar of each story that its story depends on.
func (c *chart) placePlanned() {
	lanes := map[string]*chartLane{}
	for i := range c.Lanes {
		lanes[c.Lanes[i].Key] = &c.Lanes[i]
	}
	now := c.nowColumn()
	endOf := func(b *chartBar) int {
		switch b.Kind {
		case barInProgress, barAwaitingMerge:
			return now + 1
		case barDeferred:
			return -1
		}
		return b.To
	}
	started := map[*chartBar]bool{}
	var place func(l *chartLane, b *chartBar)
	last := func(l *chartLane) *chartBar {
		var found *chartBar
		for i := range l.Bars {
			b := &l.Bars[i]
			if b.Kind == barDeferred {
				continue
			}
			place(l, b)
			if found == nil || endOf(b) > endOf(found) {
				found = b
			}
		}
		return found
	}
	place = func(l *chartLane, b *chartBar) {
		if started[b] {
			return
		}
		started[b] = true
		var waits []*chartBar
		if len(b.dependsOn) > 0 {
			for _, id := range b.dependsOn {
				if sibling := l.bar(id); sibling != nil {
					place(l, sibling)
					waits = append(waits, sibling)
				}
			}
		} else {
			for _, key := range l.dependsOnKeys {
				if other := lanes[key]; other != nil {
					if w := last(other); w != nil {
						waits = append(waits, w)
					}
				}
			}
		}
		for _, w := range waits {
			b.Waits = append(b.Waits, w.Ref)
		}
		if b.isPlanned() {
			b.From = now
			for _, w := range waits {
				b.From = max(b.From, endOf(w))
			}
			b.To = b.From + 1
		}
	}
	c.eachBar(place)

	c.Columns = now + 1
	c.eachBar(func(_ *chartLane, b *chartBar) {
		c.Columns = max(c.Columns, endOf(b)+1)
	})
}

func (c *chart) eachBar(do func(l *chartLane, b *chartBar)) {
	for i := range c.Lanes {
		for j := range c.Lanes[i].Bars {
			do(&c.Lanes[i], &c.Lanes[i].Bars[j])
		}
	}
}

func notAfter(t, now time.Time) time.Time {
	if t.After(now) {
		return now
	}
	return t
}
