package main

import (
	"cmp"
	"fmt"
	"slices"
	"time"
)

// totals are the runs under one item, added up.
type totals struct {
	runs, rounds, findings int
	withTokens, output     int
	time                   time.Duration
	each                   []time.Duration
	cost                   float64
	steps                  map[string]time.Duration
	severities             map[string]int
}

func totalsOf(it *item, runs map[string]*runRecord) totals {
	t := totals{steps: map[string]time.Duration{}, severities: map[string]int{}}
	for _, d := range it.deliverables() {
		r := runs[d.runName()]
		if r == nil || r.FinishedAt.IsZero() {
			continue
		}
		took := time.Duration(r.Seconds) * time.Second
		t.runs++
		t.time += took
		t.each = append(t.each, took)
		t.rounds += len(r.Audit.Rounds)
		t.findings += r.Audit.Findings
		t.cost += r.Audit.Cost
		if r.Tokens != nil {
			t.withTokens++
			t.output += r.Tokens.Output
		}
		for _, s := range r.Steps {
			if s.Seconds != nil {
				t.steps[s.Step] += time.Duration(*s.Seconds) * time.Second
			}
		}
		for severity, n := range r.Audit.Severities {
			t.severities[severity] += n
		}
	}
	return t
}

func (t totals) median() time.Duration {
	if len(t.each) == 0 {
		return 0
	}
	sorted := slices.Sorted(slices.Values(t.each))
	middle := len(sorted) / 2
	if len(sorted)%2 == 0 {
		return (sorted[middle-1] + sorted[middle]) / 2
	}
	return sorted[middle]
}

// sortKeys are the columns that the table of the statistics can sort by.
var sortKeys = []struct {
	name  string
	value func(totals) float64
	text  func(totals) string
}{
	{"time", func(t totals) float64 { return t.time.Seconds() }, func(t totals) string { return hoursAndMinutes(t.time) }},
	{"median", func(t totals) float64 { return t.median().Seconds() }, func(t totals) string { return hoursAndMinutes(t.median()) }},
	{"tokens", func(t totals) float64 { return float64(t.output) }, func(t totals) string {
		if t.withTokens == 0 {
			return "-"
		}
		return shortCount(t.output)
	}},
	{"cost", func(t totals) float64 { return t.cost }, func(t totals) string { return fmt.Sprintf("$%.2f", t.cost) }},
	{"findings", func(t totals) float64 { return float64(t.findings) }, func(t totals) string { return fmt.Sprint(t.findings) }},
}

func (u ui) statsPage(it *item, width int) page {
	if it.level == taskLevel {
		it = it.parent
	}
	t := totalsOf(it, u.runs)
	p := page{title: "Totals of the finished runs", empty: "No record gives a finished run here."}
	if t.runs == 0 {
		return p
	}
	w := &writer{width: width}
	writeFigures(w, t)
	w.heading("Time by step")
	writeSteps(w, t)
	if len(t.severities) > 0 {
		w.heading("Findings by severity")
		most := 0
		for _, n := range t.severities {
			most = max(most, n)
		}
		for _, severity := range []string{"critical", "high", "medium", "low", "none"} {
			if n := t.severities[severity]; n > 0 {
				w.line(barRow(severity, float64(n)/float64(most), fmt.Sprint(n), "", width))
			}
		}
	}
	if it.level < deliverableLevel {
		u.writeTable(w, it)
	} else {
		writeTaskTimes(w, it, u.runs[it.d.runName()])
	}
	p.rows = w.rows
	return p
}

func writeFigures(w *writer, t totals) {
	tokens, runs := "-", fmt.Sprintf("%d of %d runs", t.withTokens, t.runs)
	if t.withTokens > 0 {
		tokens = shortCount(t.output)
	}
	figures := [][3]string{
		{fmt.Sprint(t.runs), "runs", ""},
		{hoursAndMinutes(t.median()), "median run", hoursAndMinutes(t.time) + " in all"},
		{tokens, "output tokens", runs},
		{fmt.Sprintf("$%.2f", t.cost), "audit cost", count(t.rounds, "round", "rounds")},
		{fmt.Sprint(t.findings), "findings", fmt.Sprintf("%.1f a run", float64(t.findings)/float64(t.runs))},
	}
	each := w.width / len(figures)
	var value, name, more line
	for _, f := range figures {
		value = append(value, span{cell(f[0], each), bold})
		name = append(name, span{cell(f[1], each), dimmed})
		more = append(more, span{cell(f[2], each), faint})
	}
	w.line(value)
	w.line(name)
	w.line(more)
}

func barRow(name string, share float64, value, more string, width int) line {
	const nameWidth, valueWidth, moreWidth = 15, 8, 6
	l := line{{cell(name, nameWidth), normal}}
	l = append(l, bar(share, max(4, width-nameWidth-valueWidth-moreWidth), purple)...)
	return append(l, span{rightCell(value, valueWidth), normal}, span{rightCell(more, moreWidth), dimmed})
}

func writeSteps(w *writer, t totals) {
	var all, most time.Duration
	for _, d := range t.steps {
		all += d
		most = max(most, d)
	}
	for _, step := range []string{"ground", "decompose", "build", "suite", "audit", "match-request", "verify-run", "land", "learn"} {
		d := t.steps[step]
		w.line(barRow(step, d.Seconds()/max(1, most.Seconds()), hoursAndMinutes(d), fmt.Sprintf("%.0f%%", 100*d.Seconds()/max(1, all.Seconds())), w.width))
	}
}

// writeTable has a row for each item under `it` that has a finished run, the largest first.
func (u ui) writeTable(w *writer, it *item) {
	key := sortKeys[u.sortedBy]
	type row struct {
		it *item
		t  totals
	}
	var rows []row
	for _, c := range it.children {
		if t := totalsOf(c, u.runs); t.runs > 0 {
			rows = append(rows, row{c, t})
		}
	}
	slices.SortStableFunc(rows, func(a, b row) int { return cmp.Compare(key.value(b.t), key.value(a.t)) })
	const columnWidth = 9
	nameWidth := max(12, w.width-5-columnWidth*len(sortKeys))
	w.heading("By " + rows[0].it.word())
	head := line{{cell("", nameWidth) + rightCell("runs", 5), faint}}
	for i, k := range sortKeys {
		if i == u.sortedBy {
			head = append(head, span{rightCell("▾"+k.name, columnWidth), bold})
		} else {
			head = append(head, span{rightCell(k.name, columnWidth), faint})
		}
	}
	w.line(head)
	for _, r := range rows {
		l := line{{cell(r.it.name(), nameWidth-1) + " ", normal}, {rightCell(fmt.Sprint(r.t.runs), 5), dimmed}}
		for i, k := range sortKeys {
			style := dimmed
			if i == u.sortedBy {
				style = bold
			}
			l = append(l, span{rightCell(k.text(r.t), columnWidth), style})
		}
		w.item(r.it, l)
	}
}

func writeTaskTimes(w *writer, it *item, r *runRecord) {
	most := 1
	for _, c := range it.children {
		seconds, _ := r.secondsOfTask(c.task.N)
		most = max(most, seconds)
	}
	w.heading("By task")
	for _, c := range it.children {
		seconds, ok := r.secondsOfTask(c.task.N)
		if !ok {
			continue
		}
		nameWidth := w.width / 2
		l := line{{cell(c.name(), nameWidth-1) + " ", normal}}
		l = append(l, bar(float64(seconds)/float64(most), max(4, w.width-nameWidth-8), purple)...)
		w.item(c, append(l, span{rightCell(hoursAndMinutes(time.Duration(seconds)*time.Second), 8), normal}))
	}
}
