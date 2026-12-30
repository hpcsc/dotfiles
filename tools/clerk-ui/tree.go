package main

import (
	"fmt"
	"slices"
	"sort"
	"strings"
)

type level int

const (
	repoLevel level = iota
	featureLevel
	storyLevel
	deliverableLevel
	taskLevel
)

var levelNames = []string{"repo", "feature", "story", "deliverable", "task"}

// item is one place in the hierarchy of the repo. A run that no plan holds is a deliverable
// directly under the repo.
type item struct {
	level    level
	id       string
	parent   *item
	children []*item

	feature *feature
	story   *featureStory
	d       *deliverable
	task    *task
	window  *window // on a window that holds no deliverable

	withoutFeature bool // a story or a run directly under the repo
	run            bool
}

func (it *item) add(child *item, id string) *item {
	child.parent = it
	child.id = it.id + "/" + id
	it.children = append(it.children, child)
	return child
}

func newTree(w work, windows []*window, panes []pane) *item {
	root := &item{level: repoLevel, id: w.Root}
	for i := range w.Features {
		f := &w.Features[i]
		f.readDeliverables(w.Root)
		under := root.add(&item{level: featureLevel, feature: f}, f.Path)
		for j := range f.Stories {
			under.addStory(&f.Stories[j], windows, panes)
		}
	}
	slices.SortStableFunc(root.children, func(a, b *item) int {
		return stageOf(a.feature.State) - stageOf(b.feature.State)
	})
	for _, p := range w.WithoutFeature {
		st := p.asStory(w.Root)
		if p.Planned {
			root.addStory(st, windows, panes).withoutFeature = true
		} else {
			root.addDeliverable(st, st.deliverables[0], windows, panes).asRun()
		}
	}
	for _, win := range windows {
		if win.agent != "" && !win.claimed && win.root == w.Root {
			win.need = windowNeed(win)
			root.add(&item{level: featureLevel, window: win}, "window "+win.target)
		}
	}
	return root
}

func stageOf(state string) int {
	return slices.Index([]string{"in-progress", "awaiting-merge", "ready", "proposed", "merged"}, state)
}

func (it *item) addStory(st *featureStory, windows []*window, panes []pane) *item {
	plans := make([]*plan, len(st.Plans))
	for i, path := range st.Plans {
		plans[i] = &plan{Path: path}
	}
	st.orchestrator = orchestratorOf(plans, windows)
	if st.orchestrator != nil {
		st.orchestrator.claimed = true
	}
	st.colour = colourOf(plans, panes)
	story := it.add(&item{level: storyLevel, feature: it.feature, story: st}, st.Key)
	for _, d := range st.deliverables {
		story.addDeliverable(st, d, windows, panes)
	}
	return story
}

func (it *item) addDeliverable(st *featureStory, d *deliverable, windows []*window, panes []pane) *item {
	d.window = windowOfWorktree(d.Worktree, panes, windows)
	if d.window != nil {
		d.window.claimed = true
	}
	d.need = needOf(d)
	under := it.add(&item{level: deliverableLevel, feature: it.feature, story: st, d: d}, d.PlanPath+" "+d.ID)
	for i := range d.Tasks {
		t := &d.Tasks[i]
		under.add(&item{level: taskLevel, feature: it.feature, story: st, d: d, task: t}, fmt.Sprint(t.N))
	}
	return under
}

func (it *item) asRun() {
	it.withoutFeature, it.run = true, true
	for _, t := range it.children {
		t.run = true
	}
}

// word is what a person calls the item.
func (it *item) word() string {
	switch {
	case it.window != nil:
		return "window"
	case it.run && it.level == deliverableLevel:
		return "run"
	}
	return levelNames[it.level]
}

func (it *item) name() string {
	switch {
	case it.window != nil:
		return it.window.title
	case it.level == featureLevel:
		return it.feature.name()
	case it.level == storyLevel:
		return it.story.ID + " " + withoutMarks(it.story.Title)
	case it.level == deliverableLevel:
		return it.d.ID
	case it.level == taskLevel:
		return fmt.Sprintf("%d %s", it.task.N, withoutMarks(it.task.Title))
	}
	return it.id[strings.LastIndex(it.id, "/")+1:]
}

func (it *item) path() []*item {
	if it.parent == nil {
		return []*item{it}
	}
	return append(it.parent.path(), it)
}

// walk calls `do` for the item and everything under it.
func (it *item) walk(do func(*item)) {
	do(it)
	for _, c := range it.children {
		c.walk(do)
	}
}

func (it *item) deliverables() []*deliverable {
	var ds []*deliverable
	it.walk(func(c *item) {
		if c.level == deliverableLevel {
			ds = append(ds, c.d)
		}
	})
	return ds
}

// stories leaves out the runs that no plan holds.
func (it *item) stories() []*featureStory {
	var sts []*featureStory
	it.walk(func(c *item) {
		if c.level == storyLevel {
			sts = append(sts, c.story)
		}
	})
	return sts
}

// forPerson are the items under this one that wait for a person: an answer, or an action.
func (it *item) forPerson() []*item {
	var found []*item
	it.walk(func(c *item) {
		switch {
		case c.window != nil && c.window.need.rank <= rankAct,
			c.level == deliverableLevel && c.d.need.rank <= rankAct,
			c.level == storyLevel && c.story.orchestrator != nil && orchestratorNeed(c.story.orchestrator).rank <= rankAct:
			found = append(found, c)
		}
	})
	return found
}

func (it *item) hasOpenWork() bool {
	if it.window != nil {
		return true
	}
	return slices.ContainsFunc(it.deliverables(), func(d *deliverable) bool {
		return d.window != nil || !slices.Contains([]string{"merged", "deferred", "stopped"}, d.State)
	})
}

// treeRow is a row of the tree: an item, or a heading over items.
type treeRow struct {
	it      *item
	heading string
	open    bool
}

// treeView is the tree on the screen: which items are open, and the one under the cursor.
type treeView struct {
	root     *item
	underWay bool // only the work under way
	// opened holds what the person opened or folded, and shownTo the level that the tree is
	// open to otherwise. Both views of the tree keep their own.
	opened  [2]map[string]bool
	shownTo [2]level
	filter  string

	rows   []treeRow
	cursor int
	offset int
}

func newTreeView() treeView {
	return treeView{
		opened:  [2]map[string]bool{{}, {}},
		shownTo: [2]level{featureLevel, deliverableLevel},
	}
}

func (v treeView) view() int {
	if v.underWay {
		return 1
	}
	return 0
}

func (v treeView) isOpen(it *item) bool {
	if v.filter != "" && slices.ContainsFunc(it.children, v.matches) {
		return true
	}
	if open, ok := v.opened[v.view()][it.id]; ok {
		return open
	}
	return it.level < v.shownTo[v.view()]
}

func (v treeView) matches(it *item) bool {
	text := it.name()
	if it.d != nil && it.level == deliverableLevel {
		text += " " + it.d.Title
	}
	return strings.Contains(strings.ToLower(text), strings.ToLower(v.filter)) || slices.ContainsFunc(it.children, v.matches)
}

func (v treeView) shows(it *item) bool {
	if v.filter != "" && !v.matches(it) {
		return false
	}
	if !v.underWay || it.level == taskLevel || (it.level == deliverableLevel && !it.run) {
		return true
	}
	return it.hasOpenWork()
}

// setRoot takes a new reading of the repo, and keeps the cursor on the same item.
func (v *treeView) setRoot(root *item) {
	v.root = root
	v.build()
}

func (v *treeView) build() {
	keep := ""
	if it := v.current(); it != nil {
		keep = it.id
	}
	v.rows = nil
	if v.root == nil {
		return
	}
	v.rows = append(v.rows, treeRow{it: v.root, open: true})
	var under func(it *item)
	under = func(it *item) {
		for _, c := range it.children {
			if v.shows(c) {
				open := len(c.children) > 0 && v.isOpen(c)
				v.rows = append(v.rows, treeRow{it: c, open: open})
				if open {
					under(c)
				}
			}
		}
	}
	section := func(heading string, holds func(*item) bool) {
		group := &item{}
		for _, c := range v.root.children {
			if holds(c) && v.shows(c) {
				group.children = append(group.children, c)
			}
		}
		if len(group.children) > 0 && heading != "" {
			v.rows = append(v.rows, treeRow{heading: heading})
		}
		under(group)
	}
	section("", func(c *item) bool { return c.level == featureLevel && c.window == nil })
	section("Without a feature", func(c *item) bool { return c.withoutFeature })
	if v.underWay {
		section("Other windows", func(c *item) bool { return c.window != nil })
	}
	if !v.moveTo(keep) {
		v.cursor = min(v.cursor, len(v.rows)-1)
		if v.rows[v.cursor].it == nil {
			v.cursor--
		}
	}
}

func (v treeView) current() *item {
	if v.cursor < 0 || v.cursor >= len(v.rows) {
		return nil
	}
	return v.rows[v.cursor].it
}

func (v *treeView) moveTo(id string) bool {
	for i, r := range v.rows {
		if r.it != nil && r.it.id == id {
			v.cursor = i
			return true
		}
	}
	return false
}

func (v *treeView) move(by int) {
	step := 1
	if by < 0 {
		step = -1
	}
	for ; by != 0; by -= step {
		next := v.cursor + step
		for next >= 0 && next < len(v.rows) && v.rows[next].it == nil {
			next += step
		}
		if next < 0 || next >= len(v.rows) {
			return
		}
		v.cursor = next
	}
}

func (v *treeView) setOpen(it *item, open bool) {
	v.opened[v.view()][it.id] = open
	v.build()
}

// reveal opens every item above `it`, and puts the cursor on it. An item that is not under
// way changes the tree to all work.
func (v *treeView) reveal(it *item) {
	path := it.path()
	v.filter = ""
	if v.underWay && slices.ContainsFunc(path[1:], func(c *item) bool { return !v.shows(c) }) {
		v.underWay = false
	}
	for _, above := range path[:len(path)-1] {
		v.opened[v.view()][above.id] = true
	}
	v.build()
	v.moveTo(it.id)
}

// showTo opens the full tree to one level.
func (v *treeView) showTo(l level) {
	l = max(featureLevel, min(taskLevel, l))
	v.shownTo[v.view()] = l
	v.opened[v.view()] = map[string]bool{}
	if it := v.current(); it != nil {
		for it.level > l && !it.withoutFeature {
			it = it.parent
		}
		v.build()
		v.moveTo(it.id)
	}
}

func (v *treeView) setUnderWay(only bool) {
	it := v.current()
	v.underWay, v.filter = only, ""
	for only && it != nil && it.parent != nil && !it.hasOpenWork() && it.level != taskLevel {
		it = it.parent
	}
	v.build()
	if it != nil {
		v.reveal(it)
	}
}

var stateMarks = map[string]span{
	"merged":         {"✓", green},
	"awaiting-merge": {"◆", cyan},
	"in-progress":    {"●", yellow},
	"scaffolded":     {"●", yellow},
	"approved":       {"○", purple},
	"planned":        {"○", purple},
	"ready":          {"○", normal},
	"blocked":        {"◌", faint},
	"deferred":       {"·", faint},
	"stopped":        {"✗", faint},
	"proposed":       {"·", dimmed},
	"refused":        {"!", red},
}

func markOf(state string) span {
	if m, ok := stateMarks[state]; ok {
		return span{m.text + " ", m.style}
	}
	return span{"  ", normal}
}

func (v treeView) line(r treeRow, width int) line {
	it := r.it
	if it == nil {
		return line{{r.heading, dimmed.Bold(true)}}
	}
	depth := len(it.path()) - 1
	var l line
	if depth > 0 {
		l = append(l, span{strings.Repeat("│ ", depth-1), faint})
		arrow := "  "
		if len(it.children) > 0 {
			arrow = "▸ "
			if r.open {
				arrow = "▾ "
			}
		}
		l = append(l, span{arrow, faint})
	}
	l = append(l, it.label()...)
	note, done := it.note(r.open), it.progress()
	room := width - 8
	if note.text != "" {
		room -= len([]rune(note.text)) + 1
	}
	left := line{{l.render(max(1, room), false), normal}}
	if v.current() == it {
		left = line{{l.render(max(1, room), true), normal}}
	}
	if note.text != "" {
		left = append(left, span{" ", normal}, note)
	}
	return append(left, span{rightCell(done, 8), dimmed})
}

// label is the name of the item in the colour of its level.
func (it *item) label() line {
	switch {
	case it.window != nil:
		return line{{it.window.title + "  ", normal}, {it.window.target, dimmed}}
	case it.level == repoLevel:
		return line{{it.name(), bold}}
	case it.level == featureLevel:
		return line{markOf(it.feature.State), {it.name(), purple.Bold(true)}}
	case it.level == storyLevel:
		id := span{it.story.ID, cyan.Bold(true)}
		if it.story.colour != "" {
			id = span{" " + it.story.ID + " ", onBlock(it.story.colour)}
		}
		return line{markOf(it.story.State), id, {" " + withoutMarks(it.story.Title), normal}}
	case it.level == taskLevel:
		mark := span{"○ ", dimmed}
		if it.task.Done {
			mark = span{"✓ ", green}
		}
		return line{mark, {it.name(), dimmed}}
	}
	l := line{markOf(it.d.State), {it.d.ID, normal}}
	if it.run {
		l = append(l, span{"  run", faint})
	}
	return l
}

func (it *item) progress() string {
	merged := func(sts []*featureStory) string {
		n := 0
		for _, st := range sts {
			if st.State == "merged" {
				n++
			}
		}
		return fmt.Sprintf("%d/%d", n, len(sts))
	}
	switch {
	case it.window != nil:
		return ""
	case it.level <= featureLevel:
		return merged(it.stories())
	case it.level == storyLevel:
		if len(it.children) == 0 {
			return "-"
		}
		n := 0
		for _, d := range it.deliverables() {
			if d.State == "merged" {
				n++
			}
		}
		return fmt.Sprintf("%d/%d", n, len(it.children))
	case it.level == deliverableLevel:
		if it.d.Total == 0 {
			return "-"
		}
		return fmt.Sprintf("%d/%d", it.d.Done, it.d.Total)
	}
	return ""
}

// note says what the item needs, in a few words. A folded item counts what waits under it.
func (it *item) note(open bool) span {
	switch {
	case it.window != nil:
		return it.window.need.short()
	case it.level == deliverableLevel:
		if it.d.Total == 0 && it.d.need.rank <= rankBusy {
			return span{"no tasks yet", needStyles[it.d.need.rank]}
		}
		return it.d.need.short()
	case it.level == storyLevel && it.story.orchestrator != nil:
		if n := orchestratorNeed(it.story.orchestrator); n.rank <= rankBusy {
			return span{strings.Replace(n.short().text, "working", "orchestrator", 1), needStyles[n.rank]}
		}
	}
	if n := len(it.forPerson()); n > 0 && !open {
		return span{fmt.Sprintf("%d for you", n), pink.Bold(true)}
	}
	return span{}
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
