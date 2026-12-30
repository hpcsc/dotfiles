package main

import (
	"fmt"
	"strings"
	"time"
)

// page is what the right panel shows of one item: rows under a head that stays, and a
// foot that says more about the row under the cursor.
type page struct {
	title string
	note  string
	head  []line
	rows  []pageRow
	empty string // in place of the rows, when there are none
	foot  func(*pageRow) []line
	// detail is the text of the row under the cursor, in a box of its own under the rows.
	detail func(*pageRow) (title string, text []line)
}

// pageRow is a line of a page. The cursor stops only at a row with an id.
type pageRow struct {
	text line
	id   string
	to   *item // where enter goes
}

func (p page) firstRow() int {
	for i, r := range p.rows {
		if r.id != "" {
			return i
		}
	}
	return -1
}

func (p page) rowOf(id string) int {
	for i, r := range p.rows {
		if id != "" && r.id == id {
			return i
		}
	}
	return p.firstRow()
}

// writer fills a page from the top.
type writer struct {
	width int
	rows  []pageRow
}

func (w *writer) line(l line) { w.rows = append(w.rows, pageRow{text: l}) }

func (w *writer) gap() {
	if n := len(w.rows); n > 0 && len(w.rows[n-1].text) > 0 {
		w.line(nil)
	}
}

func (w *writer) heading(text string) {
	w.gap()
	w.line(line{{text, purple.Bold(true)}})
}

func (w *writer) text(l line) {
	for _, one := range wrap(l, w.width) {
		w.line(one)
	}
}

const fieldWidth = 11

func (w *writer) field(name string, value line) {
	for i, one := range wrap(value, w.width-fieldWidth) {
		if i > 0 {
			name = ""
		}
		w.line(append(line{{cell(name, fieldWidth), dimmed}}, one...))
	}
}

func (w *writer) item(it *item, l line) {
	w.rows = append(w.rows, pageRow{text: l, id: fmt.Sprintf("%d %s", len(w.rows), it.id), to: it})
}

func overviewPage(it *item, runs map[string]*runRecord, width int, now time.Time) page {
	w := &writer{width: width}
	word := it.word()
	p := page{title: strings.ToUpper(word[:1]) + word[1:]}
	switch it.level {
	case repoLevel:
		overviewOfRepo(w, it)
	case featureLevel:
		overviewOfFeature(w, it)
	case storyLevel:
		overviewOfStory(w, it)
	case deliverableLevel:
		overviewOfDeliverable(w, it, runs[it.d.runName()], now)
	case taskLevel:
		overviewOfTask(w, it, runs[it.d.runName()])
	}
	p.rows = w.rows
	return p
}

func plain(text string) line { return line{{text, normal}} }

func overviewOfRepo(w *writer, it *item) {
	w.line(line{{it.name(), bold}})
	w.gap()
	w.field("path", line{{it.id, cyan}})
	writeCounts(w, it)
	writeNeeds(w, it)
	var features, others []*item
	for _, c := range it.children {
		switch {
		case c.window != nil:
		case c.withoutFeature:
			others = append(others, c)
		default:
			features = append(features, c)
		}
	}
	writeItems(w, "Features", features)
	writeItems(w, "Without a feature", others)
}

func writeItems(w *writer, heading string, items []*item) {
	if len(items) == 0 {
		return
	}
	w.heading(heading)
	for _, c := range items {
		w.item(c, append(line{{cell(c.progress(), 8), dimmed}}, c.label()...))
	}
}

func writeCounts(w *writer, it *item) {
	stories, states := it.stories(), map[string]int{}
	for _, st := range stories {
		states[st.State]++
	}
	var parts []string
	for _, state := range sortedKeys(states) {
		parts = append(parts, fmt.Sprintf("%d %s", states[state], state))
	}
	w.field("stories", plain(fmt.Sprintf("%d: %s", len(stories), firstOf(strings.Join(parts, ", "), "none yet"))))
	tasks, runs := 0, 0
	it.walk(func(c *item) {
		if c.level == taskLevel && !c.run {
			tasks++
		}
		if c.level == deliverableLevel && c.run {
			runs++
		}
	})
	w.field("inside", plain(count(len(it.deliverables())-runs, "deliverable", "deliverables")+", "+count(tasks, "task", "tasks")))
	if runs > 0 {
		w.field("runs", plain(fmt.Sprintf("%d without a feature", runs)))
	}
}

func writeNeeds(w *writer, it *item) {
	waiting := it.forPerson()
	if len(waiting) == 0 {
		return
	}
	w.heading(fmt.Sprintf("For you now: %d", len(waiting)))
	for _, c := range waiting {
		n, name := need{}, c.name()
		switch {
		case c.window != nil:
			n = c.window.need
		case c.level == storyLevel:
			n, name = orchestratorNeed(c.story.orchestrator), c.story.ID
		default:
			n = c.d.need
			if !c.run {
				name = c.story.ID + " " + c.d.ID
			}
		}
		w.item(c, line{{name + "  ", normal}, {n.text, needStyles[n.rank]}})
	}
}

func overviewOfFeature(w *writer, it *item) {
	if it.window != nil {
		w.line(line{{it.window.title, bold}})
		w.gap()
		w.field("window", plain(it.window.target))
		w.field("needs", line{{it.window.need.text, needStyles[it.window.need.rank]}})
		return
	}
	f := it.feature
	w.text(line{{withoutMarks(f.Title), bold}})
	w.gap()
	w.field("state", line{markOf(f.State), {f.State, normal}})
	w.field("evidence", styled(f.Evidence, dimmed))
	w.field("file", line{{f.Path, cyan}})
	if len(f.Stories) == 0 {
		w.heading("Next")
		w.text(line{{"No story yet. ", dimmed}, {"n", bold}, {" writes the stories of this proposal.", dimmed}})
	} else {
		writeCounts(w, it)
	}
	writeNeeds(w, it)
	if len(f.Goals) > 0 {
		w.heading("Goals")
	}
	for _, g := range f.Goals {
		mark := markOf(g.State)
		for i, one := range wrap(append(line{{g.ID + " ", dimmed}}, styled(g.Text, normal)...), w.width-2) {
			if i > 0 {
				mark = span{"  ", normal}
			}
			w.line(append(line{mark}, one...))
		}
	}
}

func overviewOfStory(w *writer, it *item) {
	st := it.story
	w.text(append(line{{st.ID + ": ", bold}}, styled(st.Title, bold)...))
	w.gap()
	w.field("state", line{markOf(st.State), {st.State, normal}})
	w.field("evidence", styled(st.Evidence, dimmed))
	if it.withoutFeature {
		w.field("feature", line{{"none", dimmed}})
	} else {
		w.field("ticket", plain(firstOf(st.Ticket, "none")))
		w.field("waits on", plain(firstOf(strings.Join(it.feature.storyNames(st.DependsOn), ", "), "nothing")))
		w.field("unblocks", plain(count(st.Unblocks, "story", "stories")))
	}
	if st.orchestrator != nil {
		n := orchestratorNeed(st.orchestrator)
		w.field("window", line{{st.orchestrator.target + "  ", normal}, {n.text, needStyles[n.rank]}})
	}
	if len(st.Goals) > 0 {
		w.heading("Goals")
		for _, id := range st.Goals {
			for _, g := range it.feature.Goals {
				if g.ID == id {
					w.field(id, styled(g.Text, normal))
				}
			}
		}
	}
	w.heading("Deliverables")
	if len(it.children) == 0 {
		w.text(line{{"No plan names this story. ", dimmed}, {"n", bold}, {" plans it.", dimmed}})
	}
	last := 0
	for _, c := range it.children {
		wave := ""
		if c.d.Wave != last {
			wave, last = fmt.Sprintf("wave %d", c.d.Wave), c.d.Wave
		}
		l := line{{cell(wave, 8), faint}, markOf(c.d.State), {c.d.ID, normal}}
		if len(c.d.DependsOn) > 0 {
			l = append(l, span{"  <- " + strings.Join(c.d.DependsOn, ", "), faint})
		}
		if c.d.stacksOn != "" {
			l = append(l, span{"  on " + c.d.stacksOn, faint})
		}
		w.item(c, l)
	}
}

func overviewOfDeliverable(w *writer, it *item, r *runRecord, now time.Time) {
	d := it.d
	w.text(styled(d.Title, bold))
	w.gap()
	if it.run {
		if it.story.request != "" && it.story.request != d.Title {
			w.field("request", styled(it.story.request, dimmed))
		}
		w.field("feature", line{{"none: no plan holds this run", dimmed}})
	}
	state := line{markOf(d.State), {d.State, normal}}
	if d.need.rank < rankDone {
		state = append(state, span{"  " + d.need.text, needStyles[d.need.rank]})
	}
	w.field("state", state)
	w.field("branch", plain(firstOf(d.Alias, d.Branch)))
	if !it.run {
		w.field("waits on", plain(firstOf(strings.Join(d.DependsOn, ", "), "nothing")))
	}
	if d.window != nil {
		w.field("window", plain(d.window.target))
	}
	if d.PR != nil {
		w.field("PR", plain(fmt.Sprintf("#%d %s", d.PR.Number, d.PR.State)))
	}
	writeRun(w, r, now)
	if d.Evidence != "" {
		w.field("evidence", styled(d.Evidence, dimmed))
	}
	if len(it.children) == 0 {
		w.heading("No tasks yet")
		w.text(line{{"They show here when the run cuts its work into tasks.", dimmed}})
		return
	}
	w.heading(fmt.Sprintf("Tasks %d/%d", d.Done, d.Total))
	for _, c := range it.children {
		w.item(c, c.label())
	}
}

func writeRun(w *writer, r *runRecord, now time.Time) {
	if r == nil {
		w.field("run", line{{"no record", faint}})
		return
	}
	w.field("started", plain(r.StartedAt.In(now.Location()).Format("2 Jan 15:04")))
	if r.FinishedAt.IsZero() {
		w.field("runs for", plain(hoursAndMinutes(now.Sub(r.StartedAt))))
	} else {
		w.field("ran", plain(hoursAndMinutes(r.FinishedAt.Sub(r.StartedAt))))
	}
	if n := len(r.Audit.Rounds); n > 0 {
		w.field("audit", plain(fmt.Sprintf("%s, %s, $%.2f", count(n, "round", "rounds"), count(r.Audit.Findings, "finding", "findings"), r.Audit.Cost)))
	}
	if r.Tokens != nil {
		w.field("tokens", plain(fmt.Sprintf("%s output in %s", shortCount(r.Tokens.Output), count(r.Tokens.Turns, "turn", "turns"))))
	}
}

func overviewOfTask(w *writer, it *item, r *runRecord) {
	t := it.task
	w.text(append(line{{fmt.Sprintf("Task %d: ", t.N), bold}}, styled(t.Title, bold)...))
	w.gap()
	state := line{{"○ open", normal}}
	if t.Done {
		state = line{{"✓ ", green}, {"done", normal}}
	}
	w.field("state", state)
	warn := func(value, bad string) line {
		if value == bad {
			return line{{value, orange}}
		}
		return plain(firstOf(value, "-"))
	}
	w.field("certainty", warn(t.Certainty, "low"))
	w.field("blast", warn(t.BlastRadius, "high"))
	waits := make([]string, len(t.DependsOn))
	for i, n := range t.DependsOn {
		waits[i] = fmt.Sprintf("task %d", n)
	}
	w.field("waits on", plain(firstOf(strings.Join(waits, ", "), "nothing")))
	if r != nil {
		if seconds, ok := r.secondsOfTask(t.N); ok {
			w.field("took", plain(hoursAndMinutes(time.Duration(seconds)*time.Second)))
		}
	}
	writeList := func(heading string, values []string, style line) {
		if len(values) > 0 {
			w.heading(heading)
		}
		for _, v := range values {
			w.text(line{{v, style[0].style}})
		}
	}
	writeList("Files that the plan names", t.Files, line{{"", cyan}})
	writeList("Patterns to follow", t.Patterns, line{{"", dimmed}})
}

func hoursAndMinutes(d time.Duration) string {
	if d < 90*time.Second {
		return fmt.Sprintf("%ds", int(d.Seconds()))
	}
	d = d.Round(time.Minute)
	if h := int(d.Hours()); h > 0 {
		return fmt.Sprintf("%dh%02dm", h, int(d.Minutes())%60)
	}
	return fmt.Sprintf("%dm", int(d.Minutes()))
}

func shortCount(n int) string {
	switch {
	case n >= 1_000_000:
		return fmt.Sprintf("%.1fM", float64(n)/1_000_000)
	case n >= 1_000:
		return fmt.Sprintf("%dk", n/1_000)
	}
	return fmt.Sprint(n)
}
