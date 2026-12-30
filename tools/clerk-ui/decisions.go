package main

import (
	"cmp"
	"fmt"
	"path/filepath"
	"slices"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

// decision is one entry of the decisions.md of a story, as `clerk decide list` prints it.
type decision struct {
	ID         int    `json:"id"`
	Kind       string `json:"kind"`
	On         string `json:"on"`
	At         string `json:"at"`
	Message    string `json:"message"`
	Decision   string `json:"decision"`
	Why        string `json:"why"`
	Note       string `json:"note"`
	Review     bool   `json:"review"` // the agent decided without the user
	ReviewedAt string `json:"reviewed_at"`
	StorySlug  string `json:"story_slug"`
	File       string `json:"file"`
}

func (d *decision) toReview() bool { return d.Review && d.ReviewedAt == "" }

func (d *decision) mark() span {
	switch {
	case d.toReview():
		return span{"● ", orange}
	case d.ReviewedAt != "":
		return span{"✓ ", green}
	}
	return span{"· ", faint}
}

type reviewedMsg struct{ err error }

// decisionsOf are the decisions of the stories under the item, and on a deliverable the ones
// that name it. Those to review come first, and then the newest.
func (u ui) decisionsOf(it *item) []*decision {
	slugs := map[string]*item{}
	it.walk(func(c *item) {
		if c.d != nil {
			slugs[filepath.Base(filepath.Dir(c.d.PlanPath))] = c
		}
	})
	var found []*decision
	for i := range u.decisions {
		d := &u.decisions[i]
		if slugs[d.StorySlug] == nil {
			continue
		}
		if it.d != nil && !strings.Contains(d.On+" "+d.Message, it.d.ID) {
			continue
		}
		found = append(found, d)
	}
	slices.SortStableFunc(found, func(a, b *decision) int {
		if a.toReview() != b.toReview() {
			if a.toReview() {
				return -1
			}
			return 1
		}
		return cmp.Compare(b.At, a.At)
	})
	return found
}

func toReview(ds []*decision) int {
	n := 0
	for _, d := range ds {
		if d.toReview() {
			n++
		}
	}
	return n
}

func (d *decision) rowID() string { return fmt.Sprintf("%s %d", d.File, d.ID) }

func (u ui) decisionsPage(it *item, width int) page {
	ds := u.decisionsOf(it)
	p := page{title: "Decisions", empty: "No decision is recorded here."}
	if n := toReview(ds); n > 0 {
		p.note = fmt.Sprintf("%d to review", n)
	}
	byRow := map[string]*decision{}
	for _, d := range ds {
		byRow[d.rowID()] = d
		_, at, _ := strings.Cut(d.At, "-")
		p.rows = append(p.rows, pageRow{id: d.rowID(), text: append(
			line{d.mark(), {cell(at, 12), dimmed}, {cell(d.Kind, 9), purple}, {cell(filepath.Base(d.On), min(24, width/4)) + " ", dimmed}},
			styled(firstLine(firstOf(d.Decision, d.Message)), normal)...)})
	}
	p.detail = func(row *pageRow) (string, []line) {
		if row == nil {
			return "Decision", nil
		}
		d := byRow[row.id]
		return "Decision", d.text(width)
	}
	return p
}

func firstLine(text string) string {
	first, _, _ := strings.Cut(text, "\n")
	return first
}

func (d *decision) text(width int) []line {
	w := &writer{width: width}
	w.text(line{{d.Kind + " · " + d.On, bold}})
	w.text(line{{firstOf(d.At, "no date") + " · " + d.StorySlug, dimmed}})
	switch {
	case d.toReview():
		w.line(line{{"● to review", orange.Bold(true)}, {"  v marks it as reviewed", faint}})
	case d.ReviewedAt != "":
		w.line(line{{"✓ reviewed on " + d.ReviewedAt, green}, {"  v takes the mark away", faint}})
	default:
		w.line(line{{"· the user made this decision", dimmed}})
	}
	for _, part := range []struct {
		heading, text string
	}{{"Decision", d.Decision}, {"What to look at", d.Note}, {"Reason", d.Why}, {"Message", d.Message}} {
		if part.text == "" {
			continue
		}
		w.heading(part.heading)
		for _, paragraph := range strings.Split(part.text, "\n") {
			w.text(styled(paragraph, normal))
		}
	}
	lines := make([]line, len(w.rows))
	for i, r := range w.rows {
		lines[i] = r.text
	}
	return lines
}

// review marks the decision under the cursor as reviewed, or takes the mark away.
func (u ui) review(it *item) (ui, tea.Cmd) {
	p := u.page()
	i := p.rowOf(u.rowAt[u.pageKey()])
	if u.tab != decisionsTab || i < 0 {
		u.message = "v marks a decision as reviewed: 4 shows the decisions"
		return u, nil
	}
	for _, d := range u.decisionsOf(it) {
		if d.rowID() != p.rows[i].id {
			continue
		}
		if !d.Review {
			u.message = "you made this decision: it needs no review"
			return u, nil
		}
		next := i
		if d.toReview() && i+1 < len(p.rows) {
			next = i + 1
		}
		u.rowAt[u.pageKey()] = p.rows[next].id
		run, root, story, id, undo := u.run, u.root, filepath.Dir(d.File), d.ID, !d.toReview()
		return u, func() tea.Msg { return reviewedMsg{run.markReviewed(root, story, id, undo)} }
	}
	return u, nil
}
