package main

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/cursor"
	"github.com/charmbracelet/bubbles/textinput"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/x/ansi"
)

const (
	windowsEvery = 3 * time.Second
	workEvery    = time.Minute
)

type tab int

const (
	overviewTab tab = iota
	timelineTab
	statsTab
	decisionsTab
	tabCount
)

var tabNames = [tabCount]string{"Overview", "Timeline", "Stats", "Decisions"}

// question waits for y before it runs a change.
type question struct {
	text string
	yes  tea.Cmd
}

type workMsg struct {
	w   work
	err error
}

type recordsMsg struct {
	runs  map[string]*runRecord
	times map[string]runTimes
	err   error
}

type decisionsMsg struct {
	decisions []decision
	err       error
}

type windowsMsg struct {
	panes  []pane
	rootOf map[string]string
	agents []agent
}

type tickMsg struct{}

type paneMsg struct{ id, text string }

// doneMsg reports an action. `quit` closes the popup, after a switch to a window.
type doneMsg struct {
	text   string
	quit   bool
	reload bool
}

// place is where `q` goes back to.
type place struct {
	id  string
	tab tab
}

// ui is the screen: the tree of the repo on the left, and on the right a panel with a page
// about the item under the cursor.
type ui struct {
	run    runner
	client string
	root   string
	limit  int // the runs at the same time that the chart plans with
	tick   func() tea.Cmd
	now    func() time.Time

	work      work
	read      bool // the work is read at least once
	panes     []pane
	rootOf    map[string]string
	agents    []agent
	runs      map[string]*runRecord
	times     map[string]runTimes
	decisions []decision

	tree       treeView
	tab        tab
	inPanel    bool
	back       []place
	wide       bool // the panel has the full width
	showMerged bool // on the timeline of a feature
	sortedBy   int  // the column of the statistics, in sortKeys
	rowAt      map[string]string
	panelTop   int
	detailTop  int

	width, height int
	filter        textinput.Model
	filtering     bool
	ask           *question
	help          bool
	message       string
	loading       bool
	loadedAt      time.Time
	paneShown     paneMsg
}

func newUI(run runner, client, root string, limit int, underWay bool) ui {
	filter := textinput.New()
	filter.Prompt = "/ "
	filter.Cursor.SetMode(cursor.CursorStatic)
	u := ui{
		run: run, client: client, root: root, limit: limit,
		tick:    func() tea.Cmd { return tea.Tick(windowsEvery, func(time.Time) tea.Msg { return tickMsg{} }) },
		now:     time.Now,
		tree:    newTreeView(),
		rowAt:   map[string]string{},
		filter:  filter,
		loading: true,
		width:   140,
		height:  40,
	}
	u.tree.underWay = underWay
	return u
}

func (u ui) Init() tea.Cmd { return tea.Batch(u.readWindows(), u.readWork(false), u.tick()) }

func (u ui) readWork(fetch bool) tea.Cmd {
	run, root := u.run, u.root
	return func() tea.Msg {
		w, err := run.work(root, fetch)
		return workMsg{w, err}
	}
}

func (u ui) readRecords() tea.Cmd {
	run, root := u.run, u.root
	ds := u.tree.root.deliverables()
	return func() tea.Msg {
		found, err := run.runs(root)
		runs := map[string]*runRecord{}
		for i := range found {
			runs[found[i].Run] = &found[i]
		}
		return recordsMsg{runs, run.runTimes(root, ds), err}
	}
}

func (u ui) readDecisions() tea.Cmd {
	run, root := u.run, u.root
	return func() tea.Msg {
		found, err := run.decisions(root)
		return decisionsMsg{found, err}
	}
}

func (u ui) readWindows() tea.Cmd {
	run := u.run
	return func() tea.Msg {
		panes, rootOf, agents := run.windows()
		return windowsMsg{panes, rootOf, agents}
	}
}

func (u ui) readPane() tea.Cmd {
	win := u.windowShown()
	if win == nil || win.pane == "" {
		return nil
	}
	run, id := u.run, win.pane
	return func() tea.Msg { return paneMsg{id, run.capture(id, 60)} }
}

func (u ui) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		u.width, u.height = msg.Width, msg.Height
	case workMsg:
		u.loading, u.loadedAt = false, u.now()
		if msg.err != nil {
			u.message = "clerk tree: " + msg.err.Error()
			return u, nil
		}
		u.work = msg.w
		u.rebuild()
		if !u.read && u.tree.underWay && !u.tree.root.hasOpenWork() {
			u.tree.setUnderWay(false)
		}
		if !u.read && len(u.tree.root.children) == 1 {
			u.tree.shownTo[0] = storyLevel
			u.tree.build()
		}
		u.read = true
		return u, tea.Batch(u.readRecords(), u.readDecisions(), u.readPane())
	case recordsMsg:
		if msg.err != nil {
			u.message = "clerk runs: " + msg.err.Error()
		}
		u.runs, u.times = msg.runs, msg.times
	case decisionsMsg:
		if msg.err != nil {
			u.message = "clerk decide list: " + msg.err.Error()
		}
		u.decisions = msg.decisions
	case reviewedMsg:
		if msg.err != nil {
			u.message = "not marked: " + msg.err.Error()
		}
		return u, u.readDecisions()
	case windowsMsg:
		u.panes, u.rootOf, u.agents = msg.panes, msg.rootOf, msg.agents
		if u.read {
			u.rebuild()
		}
		return u, u.readPane()
	case paneMsg:
		u.paneShown = msg
	case tickMsg:
		cmds := []tea.Cmd{u.tick(), u.readWindows()}
		if !u.loading && u.now().Sub(u.loadedAt) >= workEvery {
			u.loading = true
			cmds = append(cmds, u.readWork(false))
		}
		return u, tea.Batch(cmds...)
	case doneMsg:
		if msg.quit {
			return u, tea.Quit
		}
		u.message = msg.text
		if msg.reload {
			u.loading = true
			return u, tea.Batch(u.readWork(false), u.readWindows())
		}
	case tea.KeyMsg:
		return u.key(msg)
	}
	return u, nil
}

func (u *ui) rebuild() {
	u.tree.setRoot(newTree(u.work, windowsOf(u.panes, u.agents, u.rootOf), u.panes))
}

// windowShown is the window of the item under the cursor: its own, or the orchestrator of
// the story.
func (u ui) windowShown() *window {
	it := u.tree.current()
	switch {
	case it == nil:
		return nil
	case it.window != nil:
		return it.window
	case it.level == deliverableLevel:
		return it.d.window
	case it.level == storyLevel:
		return it.story.orchestrator
	}
	return nil
}

// layout is the size of the tree and of the panel. A narrow screen puts one over the other.
type layout struct {
	treeWidth, treeHeight, panelWidth, panelHeight int
	stacked                                        bool
}

func (u ui) layout() layout {
	height := max(8, u.height-3)
	switch {
	case u.wide:
		return layout{panelWidth: u.width, panelHeight: height}
	case u.width < 100:
		tree := height / 2
		return layout{treeWidth: u.width, treeHeight: tree, panelWidth: u.width, panelHeight: height - tree, stacked: true}
	}
	tree := max(48, min(90, u.width*47/100))
	return layout{treeWidth: tree, treeHeight: height, panelWidth: u.width - tree, panelHeight: height}
}

func (u ui) page() page {
	it := u.tree.current()
	if it == nil {
		return page{}
	}
	width := u.layout().panelWidth - 4
	switch u.tab {
	case timelineTab:
		return u.timelinePage(it, width)
	case statsTab:
		return u.statsPage(it, width)
	case decisionsTab:
		return u.decisionsPage(it, width)
	}
	return overviewPage(it, u.runs, width, u.now())
}

func (u ui) pageKey() string {
	if it := u.tree.current(); it != nil {
		return fmt.Sprintf("%d %s", u.tab, it.id)
	}
	return ""
}

func (u ui) rowUnderCursor(p page) *pageRow {
	if i := p.rowOf(u.rowAt[u.pageKey()]); (u.inPanel || p.detail != nil) && i >= 0 {
		return &p.rows[i]
	}
	return nil
}

func (u ui) key(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	name := msg.String()
	switch {
	case name == "ctrl+c":
		return u, tea.Quit
	case u.ask != nil:
		yes := u.ask.yes
		u.ask = nil
		if name == "y" {
			return u, yes
		}
		u.message = "nothing changed"
		return u, nil
	case u.help:
		u.help = false
		return u, nil
	case u.filtering:
		return u.filterKey(msg)
	case u.tree.root == nil:
		if name == "q" || name == "esc" {
			return u, tea.Quit
		}
		return u, nil
	}
	u.message = ""
	before := u.tree.current()
	next, cmd := u.command(name)
	if next.tree.current() != before {
		next.panelTop, next.detailTop = 0, 0
		return next, tea.Batch(cmd, next.readPane())
	}
	return next, cmd
}

func (u ui) filterKey(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	var cmd tea.Cmd
	switch msg.String() {
	case "enter":
		u.filtering = false
		u.filter.Blur()
		return u, u.readPane()
	case "esc":
		u.clearFilter()
		return u, nil
	}
	u.filter, cmd = u.filter.Update(msg)
	u.tree.filter = u.filter.Value()
	u.tree.build()
	return u, cmd
}

func (u *ui) clearFilter() {
	u.filtering = false
	u.filter.Blur()
	u.filter.SetValue("")
	if it := u.tree.current(); it != nil {
		u.tree.reveal(it)
	}
}

func (u ui) command(name string) (ui, tea.Cmd) {
	it := u.tree.current()
	switch name {
	case "1", "2", "3", "4":
		if t := tab(name[0] - '1'); t < tabCount {
			u.tab, u.panelTop, u.detailTop = t, 0, 0
		}
	case "j", "down":
		u.move(1)
	case "k", "up":
		u.move(-1)
	case "pgdown":
		u.move(15)
	case "pgup":
		u.move(-15)
	case "g", "home":
		u.move(-1 << 20)
	case "G", "end":
		u.move(1 << 20)
	case "J", "K":
		by := 3
		if name == "K" {
			by = -3
		}
		if u.tab == decisionsTab {
			u.detailTop = max(0, u.detailTop+by)
		} else {
			u.panelTop = max(0, u.panelTop+by)
		}
	case "v":
		return u.review(it)
	case "enter":
		return u.goIn(it)
	case "q", "esc":
		return u.goBack()
	case "tab":
		u.inPanel, u.back = !u.inPanel, nil
	case "l", "right":
		switch {
		case u.inPanel:
			return u.goIn(it)
		case len(it.children) > 0 && it.level > repoLevel && !u.tree.isOpen(it):
			u.tree.setOpen(it, true)
		default:
			u.tree.move(1)
		}
	case "h", "left":
		switch {
		case u.inPanel:
			return u.goBack()
		case it.level > repoLevel && len(it.children) > 0 && u.tree.isOpen(it) && u.tree.filter == "":
			u.tree.setOpen(it, false)
		case it.parent != nil:
			u.tree.moveTo(it.parent.id)
		default:
			u.message = "this is the top: q closes the tool"
		}
	case " ":
		if !u.inPanel && len(it.children) > 0 && it.level > repoLevel {
			u.tree.setOpen(it, !u.tree.isOpen(it))
		}
	case "-":
		u.tree.showTo(u.tree.shownTo[u.tree.view()] - 1)
	case "+", "=":
		u.tree.showTo(u.tree.shownTo[u.tree.view()] + 1)
	case "u":
		u.filter.SetValue("")
		u.tree.setUnderWay(!u.tree.underWay)
		u.inPanel, u.back = false, nil
	case "z":
		u.wide = !u.wide
		u.inPanel = u.wide || u.inPanel
	case "/":
		u.inPanel, u.wide, u.filtering = false, false, true
		return u, u.filter.Focus()
	case "?":
		u.help = true
	case "d":
		if u.tab == timelineTab {
			u.showMerged = !u.showMerged
		}
	case "<", ">":
		if u.tab == statsTab {
			step := 1
			if name == "<" {
				step = len(sortKeys) - 1
			}
			u.sortedBy = (u.sortedBy + step) % len(sortKeys)
		}
	case "r":
		u.loading = true
		return u, tea.Batch(u.readWork(true), u.readWindows())
	default:
		return u.act(name, it)
	}
	return u, nil
}

func (u *ui) move(by int) {
	if !u.inPanel {
		u.tree.move(by)
		return
	}
	p := u.page()
	at := p.rowOf(u.rowAt[u.pageKey()])
	if at < 0 {
		u.panelTop = max(0, u.panelTop+by)
		return
	}
	step := 1
	if by < 0 {
		step = -1
	}
	for next := at + step; by != 0 && next >= 0 && next < len(p.rows); next += step {
		if p.rows[next].id != "" {
			at = next
			by -= step
		}
	}
	u.rowAt[u.pageKey()] = p.rows[at].id
	u.detailTop = 0
	u.panelTop = scrolled(at, u.panelTop, len(p.rows), u.pageHeight(p), 2)
}

// goIn goes from the tree into the panel, and in the panel into the row under the cursor.
func (u ui) goIn(it *item) (ui, tea.Cmd) {
	if !u.inPanel {
		if it.window != nil {
			return u, switchTo(u.run, u.client, it.window.target)
		}
		u.inPanel, u.back, u.panelTop = true, nil, 0
		return u, nil
	}
	row := u.rowUnderCursor(u.page())
	if row == nil || row.to == nil || row.to == it {
		return u, nil
	}
	u.back = append(slices.Clone(u.back), place{it.id, u.tab})
	u.tree.reveal(row.to)
	u.filter.SetValue("")
	return u, nil
}

// goBack leaves one place: the item that `enter` went into, then the panel, then the tool.
func (u ui) goBack() (ui, tea.Cmd) {
	switch {
	case u.inPanel && len(u.back) > 0:
		last := u.back[len(u.back)-1]
		u.back = u.back[:len(u.back)-1]
		u.tab = last.tab
		u.tree.root.walk(func(c *item) {
			if c.id == last.id {
				u.tree.reveal(c)
			}
		})
	case u.inPanel:
		u.inPanel, u.wide = false, false
	case u.tree.filter != "":
		u.clearFilter()
	default:
		return u, tea.Quit
	}
	return u, nil
}

func (u ui) pageHeight(p page) int {
	height := u.layout().panelHeight - 3 - len(p.head)
	if p.foot != nil && len(p.rows) > 0 {
		height -= footHeight
	}
	if p.detail != nil && len(p.rows) > 0 {
		height -= detailHeight(u.layout().panelHeight)
	}
	if u.showsPane() {
		height -= paneHeight(u.layout().panelHeight)
	}
	return max(1, height)
}

const footHeight = 6

func paneHeight(panel int) int { return max(6, panel*2/5) }

func detailHeight(panel int) int { return max(6, panel*3/5) }

func (u ui) showsPane() bool { return u.tab == overviewTab && u.windowShown() != nil }

func (u ui) View() string {
	var b strings.Builder
	b.WriteString(u.pathLine() + "\n")
	l := u.layout()
	var body []string
	switch {
	case u.tree.root == nil:
		body = box("", "", []string{" " + dimmed.Render(cell(firstOf(u.message, "reading the work of the repo…"), max(1, u.width-3)))}, u.width, l.panelHeight+l.treeHeight, faint)
	case u.wide:
		body = u.panelLines(l)
	case l.stacked:
		body = append(u.treeLines(l), u.panelLines(l)...)
	default:
		tree, panel := u.treeLines(l), u.panelLines(l)
		for i := range tree {
			body = append(body, tree[i]+panel[i])
		}
	}
	if u.help {
		body = overlay(body, helpBox(min(66, u.width)), u.width)
	}
	b.WriteString(strings.Join(body, "\n") + "\n")
	b.WriteString(u.messageLine() + "\n" + u.keysLine())
	return b.String()
}

func (u ui) pathLine() string {
	var l line
	if it := u.tree.current(); it != nil {
		path := it.path()
		room := max(12, (u.width-20)/len(path)-10)
		for i, c := range path {
			name, style := c.name(), dimmed
			if c.level == storyLevel && i < len(path)-1 {
				name = c.story.ID
			}
			if i == len(path)-1 {
				style = bold
			} else {
				name = ansi.Truncate(name, room, "…")
			}
			if i > 0 {
				l = append(l, span{" › " + c.word() + " ", faint})
			}
			l = append(l, span{name, style})
		}
	}
	if u.loading && u.read {
		l = append(l, span{"  reading…", faint})
	}
	return " " + l.render(max(1, u.width-1), false)
}

func (u ui) treeLines(l layout) []string {
	border := faint
	if !u.inPanel {
		border = purple
	}
	inner := l.treeWidth - 2
	names := []string{"Under way", "All work"}
	title := names[1-u.tree.view()]
	other := names[u.tree.view()]
	if n := len(u.tree.root.forPerson()); n > 0 {
		title += fmt.Sprintf(" · %d for you", n)
	}
	levels := line{{" ", normal}}
	it := u.tree.current()
	for i, name := range levelNames[1:] {
		at, style := level(i+1), dimmed
		switch {
		case it != nil && it.level == at && it.word() == name:
			style = pink.Bold(true)
		case at > u.tree.shownTo[u.tree.view()]:
			style = faint
		}
		if i > 0 {
			levels = append(levels, span{" › ", faint})
		}
		levels = append(levels, span{name, style})
	}
	height := l.treeHeight - 3
	offset := scrolled(u.tree.cursor, u.tree.offset, len(u.tree.rows), height, 5)
	body := []string{levels.render(inner, false)}
	for i := offset; i < min(len(u.tree.rows), offset+height); i++ {
		r := u.tree.rows[i]
		here := i == u.tree.cursor
		mark := span{"  ", normal}
		if here {
			mark = span{"▌ ", faint}
			if !u.inPanel {
				mark.style = pink
			}
		}
		content := u.tree.line(r, inner-3).render(inner-3, here)
		body = append(body, line{mark}.render(2, here)+content+line{}.render(1, here))
	}
	if len(u.tree.rows) == 1 {
		hint := "No work here yet."
		if u.tree.underWay {
			hint = "Nothing is under way in this repo. u shows all work."
		}
		if u.tree.filter != "" {
			hint = "Nothing here matches " + u.tree.filter + "."
		}
		body = append(body, line{}.render(inner, false), line{{"  " + hint, dimmed}}.render(inner, false))
	}
	return box(title, "u "+strings.ToLower(other), body, l.treeWidth, l.treeHeight, border)
}

func (u ui) panelLines(l layout) []string {
	tabs := line{{" ", normal}}
	for i, name := range tabNames {
		style := dimmed
		if tab(i) == u.tab {
			style = chosen
		}
		tabs = append(tabs, span{fmt.Sprintf(" %d %s ", i+1, name), style})
		if tab(i) == decisionsTab {
			if n := toReview(u.decisionsOf(u.tree.current())); n > 0 {
				tabs = append(tabs, span{fmt.Sprintf(" %d", n), orange.Bold(true)})
			}
		}
		tabs = append(tabs, span{" ", normal})
	}
	lines := []string{tabs.render(l.panelWidth, false)}
	p := u.page()
	height := l.panelHeight - 1
	var under []string
	if u.showsPane() {
		h := paneHeight(l.panelHeight)
		height -= h
		under = u.paneBox(l.panelWidth, h)
	}
	if p.foot != nil && len(p.rows) > 0 {
		height -= footHeight
		var body []string
		for _, one := range p.foot(u.rowUnderCursor(p)) {
			body = append(body, " "+one.render(l.panelWidth-4, false)+" ")
		}
		under = box("", "", body, l.panelWidth, footHeight, faint)
	}
	if p.detail != nil && len(p.rows) > 0 {
		h := detailHeight(l.panelHeight)
		height -= h
		under = u.detailBox(p, l.panelWidth, h)
	}
	lines = append(lines, u.pageBox(p, l.panelWidth, height)...)
	return append(lines, under...)
}

func (u ui) pageBox(p page, width, height int) []string {
	border := faint
	if u.inPanel {
		border = purple
	}
	inner := width - 2
	var body []string
	for _, l := range p.head {
		body = append(body, " "+l.render(inner-2, false)+" ")
	}
	if len(p.rows) == 0 {
		for _, l := range wrap(line{{p.empty, dimmed}}, inner-2) {
			body = append(body, " "+l.render(inner-2, false)+" ")
		}
	}
	room := max(1, height-2-len(p.head))
	at := -1
	if u.inPanel || p.detail != nil {
		at = p.rowOf(u.rowAt[u.pageKey()])
	}
	top := max(0, min(u.panelTop, len(p.rows)-room))
	note := p.note
	if len(p.rows) > room {
		note = strings.TrimPrefix(note+" · ", " · ") + fmt.Sprintf("%d of %d", min(len(p.rows), top+room), len(p.rows))
	}
	for i := top; i < min(len(p.rows), top+room); i++ {
		gutter := span{" ", normal}
		if i == at {
			gutter = span{"▌", pink}
		}
		body = append(body, line{gutter}.render(1, i == at)+p.rows[i].text.render(inner-2, i == at)+line{}.render(1, i == at))
	}
	return box(p.title, note, body, width, height, border)
}

func (u ui) detailBox(p page, width, height int) []string {
	title, text := p.detail(u.rowUnderCursor(p))
	top := max(0, min(u.detailTop, len(text)-(height-2)))
	note := ""
	if len(text) > height-2 {
		note = "J K scroll"
	}
	var body []string
	for _, l := range text[top:min(len(text), top+height-2)] {
		body = append(body, " "+l.render(width-4, false)+" ")
	}
	return box(title, note, body, width, height, faint)
}

func (u ui) paneBox(width, height int) []string {
	win := u.windowShown()
	border := faint
	if win.agent == "waiting" {
		border = pink
	}
	var body []string
	if u.paneShown.id == win.pane {
		lines := strings.Split(lastLines(u.paneShown.text, height-2), "\n")
		for _, text := range lines {
			text = ansi.Truncate(text, width-4, "")
			body = append(body, " "+text+"\x1b[0m"+strings.Repeat(" ", max(0, width-3-ansi.StringWidth(text))))
		}
	}
	return box("tmux window "+win.target, "w goes there", body, width, height, border)
}

func (u ui) messageLine() string {
	width := max(1, u.width)
	switch {
	case u.ask != nil:
		return ansi.Truncate(asking.Render(" "+u.ask.text+" [y/N] "), width, "…")
	case u.filtering:
		return " " + u.filter.View()
	case u.tree.filter != "":
		return line{{" / " + u.tree.filter, normal}, {"  q clears the filter", faint}}.render(width, false)
	}
	return line{{" " + u.message, yellow}}.render(width, false)
}

func (u ui) keysLine() string {
	keys := [][2]string{{"j k", "move"}, {"l h", "open, fold"}, {"enter", "go in"}, {"- +", "all levels"}, {"u", "all work"},
		{"n", "next step"}, {"s", "start"}, {"w", "window"}, {"1-" + fmt.Sprint(int(tabCount)), "tabs"}, {"q", "close"}, {"?", "help"}}
	if !u.tree.underWay {
		keys[4][1] = "under way"
	}
	if u.inPanel {
		to := "back to the tree"
		if len(u.back) > 0 {
			to = "back"
		}
		keys = [][2]string{{"j k", "move"}, {"enter", "go in"}, {"q", to}, {"1-" + fmt.Sprint(int(tabCount)), "tabs"}, {"z", "full width"}, {"J K", "scroll"}, {"?", "help"}}
		switch u.tab {
		case statsTab:
			keys = slices.Insert(keys, 3, [2]string{"< >", "sort"})
		case decisionsTab:
			keys = slices.Insert(keys, 3, [2]string{"v", "reviewed"})
		}
	}
	l := line{{" ", normal}}
	for _, k := range keys {
		next := line{{k[0], bold}, {" " + k[1] + "  ", faint}}
		if l.width()+next.width() > u.width {
			break
		}
		l = append(l, next...)
	}
	return l.render(max(1, u.width), false)
}

var helpText = [][2]string{
	{"The tree", ""},
	{"j k", "down and up"},
	{"l h", "open the item, or fold it and go to its parent"},
	{"enter", "go into the right panel"},
	{"- +", "show one level less or more, everywhere"},
	{"u", "the work under way, or all work"},
	{"/", "filter the tree"},
	{"", ""},
	{"The right panel", ""},
	{"1 to 4", "overview, timeline, stats and decisions"},
	{"enter", "go into the row under the cursor"},
	{"q", "go back one step, then to the tree, then close"},
	{"z", "give the panel the full width"},
	{"J K", "scroll the text"},
	{"d", "the merged stories on the timeline"},
	{"< >", "sort the statistics"},
	{"v", "mark a decision as reviewed, or take the mark away"},
	{"", ""},
	{"Act on the item under the cursor", ""},
	{"n", "next step: write stories, plan, or start"},
	{"s S", "start a run; S starts it with gears"},
	{"w", "go to its window, or open one"},
	{"x", "close the window of merged work"},
	{"o", "open the PR"},
	{"a", "archive the story"},
	{"c", "open the chart page in the browser"},
	{"r", "fetch and read everything again"},
}

func helpBox(width int) []string {
	var body []string
	for _, h := range helpText {
		l := line{{" " + cell(h[0], 9), bold}, {h[1], dimmed}}
		if h[1] == "" {
			l = line{{" " + h[0], purple.Bold(true)}}
		}
		body = append(body, l.render(width-2, false))
	}
	return box("Keys", "any key closes", body, width, len(body)+2, cyan)
}

// overlay puts the lines of `top` in the middle of the screen.
func overlay(screen, top []string, width int) []string {
	if len(top) > len(screen) {
		top = top[:len(screen)]
	}
	at, left := (len(screen)-len(top))/2, max(0, (width-ansi.StringWidth(top[0]))/2)
	for i, l := range top {
		under := screen[at+i]
		right := left + ansi.StringWidth(l)
		screen[at+i] = ansi.Truncate(under, left, "") + "\x1b[0m" + l + ansi.TruncateLeft(under, right, "")
	}
	return screen
}
