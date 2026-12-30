package main

import (
	"fmt"
	"slices"
	"strings"
	"time"
)

// timelinePage draws when the work under the item ran and landed: the lands of each day for
// the repo, a lane for each story or deliverable, and the steps of one run.
func (u ui) timelinePage(it *item, width int) page {
	switch {
	case it.level == repoLevel || it.window != nil:
		return u.daysPage(it, width)
	case it.level >= deliverableLevel:
		return u.stepsPage(it, width)
	}
	return u.lanesPage(it, width)
}

func (u ui) lanesPage(it *item, width int) page {
	f := feature{}
	if it.level == featureLevel {
		f = *it.feature
	} else {
		f.Stories = []featureStory{*it.story}
	}
	all := newChart(f, u.times, u.now(), u.limit)
	c := all
	p := page{title: "When each story ran and landed", empty: "Nothing to draw here."}
	if it.level == storyLevel {
		p.title = "When each deliverable of " + it.story.ID + " ran and landed"
	} else if merged := all.merged(); merged > 0 && merged < len(all.Lanes) {
		p.note = "d hides the merged stories"
		if !u.showMerged {
			c, p.note = all.withoutMerged(), "d shows "+count(merged, "merged story", "merged stories")
		}
	}
	label := min(34, width*2/5)
	plotWidth := max(10, width-label)
	x := columnCells(c, plotWidth)
	p.head = []line{
		append(line{{strings.Repeat(" ", label), normal}}, u.dayLine(c, plotWidth, x).line()...),
		append(line{{cell("default branch", label), dimmed}}, branchLine(c, plotWidth, x).line()...),
	}
	details := map[string][]line{}
	addRow := func(name line, bars []chartBar, to *item, detail []line) {
		plot := newPlotLine(plotWidth)
		plot.put(x(c.nowColumn()), '│', inkDim)
		timed := false
		for _, b := range bars {
			timed = timed || b.From >= 0
			drawBody(plot, b, x)
		}
		for _, b := range bars {
			drawEnd(plot, b, x)
		}
		if !timed {
			plot.text(0, untimedText(bars[0]), inkDim)
		}
		details[to.id] = detail
		p.rows = append(p.rows, pageRow{id: to.id, to: to, text: append(line{{name.render(label-1, false) + " ", normal}}, plot.line()...)})
	}
	for _, l := range c.Lanes {
		if it.level == storyLevel {
			for _, b := range l.Bars {
				for _, child := range it.children {
					if child.d.ID == b.ID {
						addRow(line{{b.ID, bold}}, []chartBar{b}, child, u.barDetail(b))
					}
				}
			}
			continue
		}
		for _, child := range it.children {
			if child.story.Key == l.Key {
				addRow(line{{l.Name + "  ", bold}, {withoutMarks(l.Title), dimmed}}, l.Bars, child, u.laneDetail(l))
			}
		}
	}
	p.foot = func(row *pageRow) []line {
		legend := line{{"─● merged  ", green}, {"━▶ in progress  ", yellow}, {"━◆ awaiting merge  ", cyan}, {"┄○ planned", pink}}
		if row == nil {
			return []line{legend,
				{{"Left to right: each start and each land, in the order of time.", dimmed}},
				{{"A long line is not a long run. Planned work comes after now.", dimmed}}}
		}
		return append(details[row.id], legend)
	}
	return p
}

// columnCells is the cell of each column: the same number of cells for each when they fit,
// else the columns share cells.
func columnCells(c chart, width int) func(int) int {
	n := max(1, c.Columns)
	if each := min(8, width/n); each > 0 {
		return func(column int) int { return column * each }
	}
	return func(column int) int { return column * (width - 1) / max(1, n-1) }
}

func (u ui) dayLine(c chart, width int, x func(int) int) plotLine {
	l := newPlotLine(width)
	now := x(c.nowColumn())
	end, last := -1, ""
	for i, t := range c.Times {
		day := t.In(u.now().Location()).Format("2 Jan")
		if day == last {
			continue
		}
		last = day
		if at := x(i); at > end && at+len(day) < now {
			l.text(at, day, inkDim)
			end = at + len(day)
		}
	}
	l.text(now, "now", inkPlain)
	return l
}

func branchLine(c chart, width int, x func(int) int) plotLine {
	l := newPlotLine(width)
	now := x(c.nowColumn())
	for at := 0; at <= x(c.Columns-1) && at < width; at++ {
		glyph := '─'
		if at > now {
			glyph = '┄'
		}
		l.put(at, glyph, inkDim)
	}
	l.put(now, '┃', inkDim)
	for _, lane := range c.Lanes {
		for _, b := range lane.Bars {
			if b.Kind == barMerged && b.To >= 0 {
				l.put(x(b.To), '●', inkMerged)
			}
		}
	}
	return l
}

func inkOf(b chartBar) ink {
	if b.Kind == barPlanned && b.State == "blocked" {
		return inkDim
	}
	return barGlyphs[b.Kind].ink
}

func drawBody(l plotLine, b chartBar, x func(int) int) {
	if b.From < 0 {
		return
	}
	for at := x(b.From); at < x(b.To); at++ {
		l.put(at, barGlyphs[b.Kind].body, inkOf(b))
	}
}

func drawEnd(l plotLine, b chartBar, x func(int) int) {
	if b.From >= 0 {
		l.put(x(b.To), barGlyphs[b.Kind].end, inkOf(b))
	}
}

func untimedText(b chartBar) string {
	if b.Kind == barDeferred {
		return "deferred"
	}
	return "merged · no record gives a time"
}

func (u ui) laneDetail(l chartLane) []line {
	var ran time.Duration
	for _, b := range l.Bars {
		if !b.Started.IsZero() && !b.Finished.IsZero() {
			ran += b.Finished.Sub(b.Started)
		}
	}
	text := count(len(l.Bars), "deliverable", "deliverables")
	if l.Bars[0].Kind == barNotPlanned {
		text = "no plan yet"
	}
	if ran > 0 {
		text += " · " + hoursAndMinutes(ran) + " of runs"
	}
	return []line{
		append(line{{l.Name + "  ", bold}}, styled(l.Title, normal)...),
		{{text, normal}, {" · waits on " + firstOf(strings.Join(l.DependsOn, ", "), "nothing"), dimmed}},
	}
}

func (u ui) barDetail(b chartBar) []line {
	var parts []string
	add := func(word string, t time.Time) {
		if !t.IsZero() {
			parts = append(parts, word+" "+t.In(u.now().Location()).Format("2 Jan 15:04"))
		}
	}
	add("started", b.Started)
	add("finished", b.Finished)
	add("landed", b.Landed)
	if len(parts) == 0 {
		parts = []string{"no record gives a time"}
	}
	return []line{append(line{{b.ID + "  ", bold}}, styled(b.Title, normal)...), {{strings.Join(parts, " · "), normal}}}
}

func (u ui) daysPage(it *item, width int) page {
	p := page{title: "Deliverables that landed each day, by feature", empty: "No record gives a land here."}
	type lands struct {
		to    *item
		name  string
		at    map[string]int
		total int
	}
	var rows []*lands
	first, last, most := time.Time{}, time.Time{}, 0
	dayOf := func(t time.Time) time.Time {
		y, m, d := t.In(u.now().Location()).Date()
		return time.Date(y, m, d, 0, 0, 0, 0, u.now().Location())
	}
	for _, c := range it.children {
		row := &lands{to: c, name: c.name(), at: map[string]int{}}
		for _, d := range c.deliverables() {
			t := u.times[d.runName()]
			landed := t.Landed
			if landed.IsZero() {
				landed = t.Finished
			}
			if d.State != "merged" || landed.IsZero() {
				continue
			}
			day := dayOf(landed)
			row.at[day.Format(time.DateOnly)]++
			row.total++
			most = max(most, row.at[day.Format(time.DateOnly)])
			if first.IsZero() || day.Before(first) {
				first = day
			}
			if day.After(last) {
				last = day
			}
		}
		if row.total > 0 {
			rows = append(rows, row)
		}
	}
	if len(rows) == 0 {
		return p
	}
	slices.SortStableFunc(rows, func(a, b *lands) int { return b.total - a.total })
	label := min(40, width*2/5)
	var days []time.Time
	for d := first; !d.After(last); d = d.AddDate(0, 0, 1) {
		days = append(days, d)
	}
	plotWidth := max(10, width-label-7)
	if fit := plotWidth; len(days) > fit {
		days = days[len(days)-fit:]
	}
	each := max(1, min(3, plotWidth/len(days)))
	names, end := newPlotLine(plotWidth), -1
	for i, d := range days {
		if at := i * each; at > end && at+6 <= plotWidth {
			names.text(at, d.Format("2 Jan"), inkDim)
			end = at + 7
		}
	}
	p.head = []line{append(append(line{{strings.Repeat(" ", label), normal}}, names.line()...), span{rightCell("lands", 7), dimmed})}
	blocks := []rune("▁▂▃▄▅▆▇█")
	for _, row := range rows {
		plot := newPlotLine(plotWidth)
		for i, d := range days {
			n := row.at[d.Format(time.DateOnly)]
			if n == 0 {
				plot.put(i*each, '·', inkDim)
				continue
			}
			for k := 0; k < max(1, each-1); k++ {
				plot.put(i*each+k, blocks[(n*len(blocks)-1)/most], inkMerged)
			}
		}
		l := append(line{{cell(row.name, label-1) + " ", normal}}, plot.line()...)
		p.rows = append(p.rows, pageRow{id: row.to.id, to: row.to, text: append(l, span{rightCell(fmt.Sprint(row.total), 7), normal})})
	}
	p.foot = func(*pageRow) []line {
		return []line{{{"A taller block is more lands in one day.", dimmed}}, {{"The tallest block here is " + count(most, "land", "lands") + ".", dimmed}}}
	}
	return p
}

func (u ui) stepsPage(it *item, width int) page {
	p := page{title: "Where the time of the run went: " + it.d.ID, empty: "No record gives the steps of this run."}
	r := u.runs[it.d.runName()]
	if r == nil || r.Seconds == 0 {
		return p
	}
	label := min(40, width*2/5)
	plotWidth := max(10, width-label-8)
	x := func(seconds int) int { return seconds * (plotWidth - 1) / r.Seconds }
	marks, every := newPlotLine(plotWidth), 60
	for _, step := range []int{300, 600, 1200, 1800, 3600, 7200, 14400, 28800, 86400} {
		if r.Seconds/every > 6 {
			every = step
		}
	}
	for t := 0; t <= r.Seconds; t += every {
		if text := hoursAndMinutes(time.Duration(t) * time.Second); x(t)+len(text) <= plotWidth {
			marks.text(x(t), text, inkDim)
		}
	}
	p.head = []line{append(append(line{{strings.Repeat(" ", label), normal}}, marks.line()...), span{rightCell("took", 8), dimmed})}
	parent := it
	if it.level == taskLevel {
		parent = it.parent
	}
	addRow := func(id string, name line, from, seconds int, glyph rune, k ink, to *item) {
		plot := newPlotLine(plotWidth)
		for at := x(from); at < max(x(from)+1, x(from+seconds)); at++ {
			plot.put(at, glyph, k)
		}
		l := append(line{{name.render(label-1, false) + " ", normal}}, plot.line()...)
		took := hoursAndMinutes(time.Duration(seconds) * time.Second)
		p.rows = append(p.rows, pageRow{id: id, to: to, text: append(l, span{rightCell(took, 8), normal})})
	}
	for _, s := range r.Steps {
		if s.Seconds == nil || s.Start.IsZero() {
			continue
		}
		from := int(s.Start.Sub(r.StartedAt).Seconds())
		addRow("step "+s.Step, line{{s.Step, bold}}, from, *s.Seconds, '━', inkAwaitingMerge, nil)
		if s.Step != "build" {
			continue
		}
		for _, c := range parent.children {
			if seconds, ok := r.secondsOfTask(c.task.N); ok {
				k := inkAwaitingMerge
				if c == it {
					k = inkSelected
				}
				addRow(c.id, line{{"  " + c.name(), dimmed}}, from, seconds, '─', k, c)
				from += seconds
			}
		}
	}
	p.foot = func(*pageRow) []line {
		lines := []line{{{"The tasks are inside the build step.", dimmed}}}
		var rounds []string
		for i, a := range r.Audit.Rounds {
			rounds = append(rounds, fmt.Sprintf("round %d: %s, %s, $%.2f", i+1, hoursAndMinutes(time.Duration(a.Seconds)*time.Second), count(a.Findings, "finding", "findings"), a.Cost))
		}
		if len(rounds) > 0 {
			lines = append(lines, line{{"audit  ", dimmed}, {strings.Join(rounds, " · "), normal}})
		}
		return lines
	}
	return p
}
