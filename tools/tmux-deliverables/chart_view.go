package main

import (
	"fmt"
	"slices"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

type timesMsg struct{ times map[string]runTimes }

// chartRow is one bar of the chart, or every bar of a folded lane.
type chartRow struct {
	lane int
	bar  int // -1 on the row of a folded lane
}

// chartView draws the chart of the open feature in the terminal: a lane of bars for each
// story, under a line for the default branch that has a dot for each land.
type chartView struct {
	run   runner
	root  string
	limit int

	data       feature
	times      map[string]runTimes
	now        time.Time
	all        chart // with every story
	chart      chart // on the screen
	showMerged bool

	folded        map[string]bool
	rows          []chartRow
	cursor        int
	offset        int
	width, height int
}

// chartFixedLines are the line of the days, the line of the default branch, the line
// over the details, three lines of details, and the keys.
const chartFixedLines = 7

func newChartView(run runner, root string, limit int) chartView {
	return chartView{run: run, root: root, limit: limit, times: map[string]runTimes{}, folded: map[string]bool{},
		width: 120, height: 40}
}

// show draws the chart of `f` at `now`, and reads the times of its runs again.
func (v chartView) show(f feature, now time.Time) (chartView, tea.Cmd) {
	v.data, v.now = f, now
	v.rebuild()
	var ds []*deliverable
	for i := range f.Stories {
		ds = append(ds, f.Stories[i].deliverables...)
	}
	run, root := v.run, v.root
	return v, func() tea.Msg { return timesMsg{run.runTimes(root, ds)} }
}

func (v chartView) Update(msg tea.Msg) (chartView, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		v.width, v.height = msg.Width, msg.Height
		v.scroll()
	case timesMsg:
		v.times = msg.times
		v.rebuild()
	case tea.KeyMsg:
		switch msg.String() {
		case "up", "k":
			v.move(-1)
		case "down", "j":
			v.move(1)
		case "pgup":
			v.move(-v.rowsHeight())
		case "pgdown":
			v.move(v.rowsHeight())
		case "left", "h":
			v.fold(true)
		case "right", "l":
			v.fold(false)
		case "enter":
			if r, ok := v.current(); ok {
				v.fold(!v.isFolded(v.chart.Lanes[r.lane]))
			}
		case "d":
			v.showMerged = !v.showMerged
			v.rebuild()
		}
	}
	return v, nil
}

func (v *chartView) rebuild() {
	keep := v.currentKey()
	v.all = newChart(v.data, v.times, v.now, v.limit)
	v.chart = v.all
	if !v.showMerged {
		v.chart = v.all.withoutMerged()
	}
	v.rows = nil
	for i, l := range v.chart.Lanes {
		if v.isFolded(l) {
			v.rows = append(v.rows, chartRow{lane: i, bar: -1})
			continue
		}
		for j := range l.Bars {
			v.rows = append(v.rows, chartRow{lane: i, bar: j})
		}
	}
	if !v.selectKey(keep) {
		v.cursor = max(0, min(len(v.rows)-1, v.cursor))
	}
	v.scroll()
}

// isFolded is what the person chose, else folded for a merged story with more than one
// deliverable.
func (v chartView) isFolded(l chartLane) bool {
	if folded, ok := v.folded[l.Key]; ok {
		return folded
	}
	return l.State == "merged" && len(l.Bars) > 1
}

func (v *chartView) fold(fold bool) {
	r, ok := v.current()
	if !ok {
		return
	}
	lane := v.chart.Lanes[r.lane]
	v.folded[lane.Key] = fold
	v.rebuild()
	if fold {
		v.selectKey(lane.Key)
	}
}

func (v *chartView) move(by int) {
	v.cursor = max(0, min(len(v.rows)-1, v.cursor+by))
	v.scroll()
}

func (v *chartView) scroll() {
	v.offset = scrolled(v.cursor, v.offset, len(v.rows), v.rowsHeight())
}

func (v chartView) rowsHeight() int { return max(1, v.height-chartFixedLines) }

func (v chartView) current() (chartRow, bool) {
	if v.cursor < 0 || v.cursor >= len(v.rows) {
		return chartRow{}, false
	}
	return v.rows[v.cursor], true
}

func (v chartView) keyOf(r chartRow) string {
	lane := v.chart.Lanes[r.lane]
	if r.bar < 0 {
		return lane.Key
	}
	return lane.Key + " " + lane.Bars[r.bar].Ref
}

func (v chartView) currentKey() string {
	if r, ok := v.current(); ok && r.lane < len(v.chart.Lanes) {
		return v.keyOf(r)
	}
	return ""
}

func (v *chartView) selectKey(key string) bool {
	for i, r := range v.rows {
		if key != "" && v.keyOf(r) == key {
			v.cursor = i
			v.scroll()
			return true
		}
	}
	return false
}

// selectedBar is the bar under the cursor, or nil on the row of a folded lane.
func (v chartView) selectedBar() *chartBar {
	r, ok := v.current()
	if !ok || r.bar < 0 {
		return nil
	}
	return &v.chart.Lanes[r.lane].Bars[r.bar]
}

func (v chartView) View() string {
	if len(v.chart.Lanes) == 0 {
		if v.all.merged() > 0 {
			return dimmed.Render("every story is merged · " + v.mergedKey())
		}
		return dimmed.Render("no stories to draw")
	}
	nameWidth, idWidth := v.labelWidths()
	labels := 2 + nameWidth + idWidth
	plotWidth := max(10, v.width-labels)
	x := v.scale(plotWidth)
	sel := v.selectedBar()

	var b strings.Builder
	b.WriteString(strings.Repeat(" ", labels) + v.dayLine(plotWidth, x).String() + "\n")
	b.WriteString("  " + cell("default branch", nameWidth+idWidth) + v.branchLine(plotWidth, x, sel).String() + "\n")
	h := v.rowsHeight()
	for i := v.offset; i < v.offset+h; i++ {
		if i < len(v.rows) {
			b.WriteString(ansi.Truncate(v.rowText(i, nameWidth, idWidth, plotWidth, x, sel), v.width, "…"))
		}
		b.WriteString("\n")
	}
	legend := "── ● merged · ━▶ in progress · ━◆ awaiting merge · ┄○ planned · ·○ not planned · * critical path "
	b.WriteString(dimmed.Render(ansi.Truncate(legend+strings.Repeat("─", max(0, v.width-ansi.StringWidth(legend))), v.width, "")) + "\n")
	details := v.details()
	for i := 0; i < 3; i++ {
		if i < len(details) {
			b.WriteString(ansi.Truncate(details[i], v.width, "…"))
		}
		b.WriteString("\n")
	}
	keys := "j/k move · ←/→ fold · "
	if merged := v.mergedKey(); merged != "" {
		keys += merged + " · "
	}
	keys += "o open in the browser · t the list · r fetch and reload · b features · q quit"
	b.WriteString(dimmed.Render(ansi.Truncate(keys, v.width, "…")))
	return b.String()
}

// mergedKey says what d does, or nothing when no story is merged.
func (v chartView) mergedKey() string {
	switch n := v.all.merged(); {
	case n == 0:
		return ""
	case v.showMerged:
		return "d hides the merged stories"
	default:
		return "d shows " + count(n, "merged story", "merged stories")
	}
}

func (v chartView) labelWidths() (int, int) {
	nameWidth, idWidth := 8, 16
	for _, l := range v.chart.Lanes {
		nameWidth = max(nameWidth, len(l.Name)+4)
		for _, b := range l.Bars {
			idWidth = max(idWidth, len(b.ID)+2)
		}
	}
	return nameWidth, min(idWidth, 32)
}

// scale is the cell of each column: two cells for each column when they fit, else one,
// else the columns share cells.
func (v chartView) scale(plotWidth int) func(int) int {
	n := max(1, v.chart.Columns)
	switch {
	case n*2 <= plotWidth:
		return func(c int) int { return c * 2 }
	case n <= plotWidth:
		return func(c int) int { return c }
	}
	return func(c int) int { return c * (plotWidth - 1) / max(1, n-1) }
}

// dayLine names the day where a column starts a new day, and marks now.
func (v chartView) dayLine(width int, x func(int) int) plotLine {
	line := newPlotLine(width)
	now := v.chart.nowColumn()
	nowAt := x(now)
	end, last := -1, ""
	for c, t := range v.chart.Times {
		day := t.In(v.now.Location()).Format("2 Jan")
		if day == last {
			continue
		}
		last = day
		if at := x(c); at > end && at+len(day) < nowAt {
			line.text(at, day, inkDim)
			end = at + len(day)
		}
	}
	line.text(nowAt, "now", inkDim)
	return line
}

func (v chartView) branchLine(width int, x func(int) int, sel *chartBar) plotLine {
	line := newPlotLine(width)
	now := v.chart.nowColumn()
	for at := 0; at <= x(v.chart.Columns-1) && at < width; at++ {
		glyph := '─'
		if at > x(now) {
			glyph = '┄'
		}
		line.put(at, glyph, inkDim)
	}
	line.put(x(now), '┃', inkDim)
	for _, l := range v.chart.Lanes {
		for i := range l.Bars {
			b := &l.Bars[i]
			at, glyph, ink := -1, '○', v.inkOf(*b)
			switch b.Kind {
			case barMerged:
				at, glyph = b.To, '●'
			case barInProgress, barAwaitingMerge:
				at = now + 1
			case barPlanned, barNotPlanned:
				at = b.To
			}
			if at < 0 {
				continue
			}
			if sel != nil && b.Ref == sel.Ref {
				ink = inkSelected
			}
			line.put(x(at), glyph, ink)
		}
	}
	return line
}

func (v chartView) rowText(i, nameWidth, idWidth, plotWidth int, x func(int) int, sel *chartBar) string {
	r := v.rows[i]
	lane := v.chart.Lanes[r.lane]
	gutter := "  "
	if i == v.cursor {
		gutter = selected.Render("▌ ")
	}
	name := ""
	if r.bar <= 0 {
		name = lane.Name
		if lane.Critical {
			name += " *"
		}
	}
	line := newPlotLine(plotWidth)
	line.put(x(v.chart.nowColumn()), '│', inkDim)
	label, labelInk := "", inkPlain
	if r.bar < 0 {
		label = count(len(lane.Bars), "deliverable", "deliverables")
		for _, b := range lane.Bars {
			v.drawBody(line, b, x)
		}
		for _, b := range lane.Bars {
			v.drawEnd(line, b, x)
		}
	} else {
		b := lane.Bars[r.bar]
		label = firstOf(b.ID, "not planned")
		if sel != nil && slices.Contains(sel.Waits, b.Ref) {
			labelInk = inkSelected
		}
		v.drawBody(line, b, x)
		v.drawEnd(line, b, x)
		if b.From < 0 {
			line.text(0, v.untimedText(b), inkDim)
		}
	}
	return gutter + bold.Render(cell(name, nameWidth)) + inkStyle[labelInk].Render(cell(label, idWidth)) + line.String()
}

func (v chartView) drawBody(line plotLine, b chartBar, x func(int) int) {
	if b.From < 0 {
		return
	}
	g := barGlyphs[b.Kind]
	from, to, ink := x(b.From), x(b.To), v.inkOf(b)
	for at := from; at < to; at++ {
		line.put(at, g.body, ink)
	}
	if to-from >= 2 {
		line.put(from, g.start, ink)
	}
}

func (v chartView) drawEnd(line plotLine, b chartBar, x func(int) int) {
	if b.From >= 0 {
		line.put(x(b.To), barGlyphs[b.Kind].end, v.inkOf(b))
	}
}

func (v chartView) inkOf(b chartBar) ink {
	switch {
	case b.Kind == barPlanned && b.State == "blocked", b.Kind == barNotPlanned:
		return inkDim
	}
	return barGlyphs[b.Kind].ink
}

func (v chartView) untimedText(b chartBar) string {
	if b.Kind == barDeferred {
		return "deferred"
	}
	return "merged · no record gives a time"
}

func (v chartView) details() []string {
	r, ok := v.current()
	if !ok {
		return nil
	}
	lane := v.chart.Lanes[r.lane]
	if r.bar < 0 {
		return []string{
			bold.Render(lane.Name) + "  " + lane.State + "  " + lane.Title,
			count(len(lane.Bars), "deliverable", "deliverables") + " · → shows each one",
			"waits on: " + firstOf(strings.Join(lane.DependsOn, ", "), "nothing"),
		}
	}
	b := lane.Bars[r.bar]
	var waits []string
	for _, ref := range b.Waits {
		if l, w := v.all.find(ref); w != nil {
			waits = append(waits, strings.TrimSpace(l.Name+" "+w.ID))
		}
	}
	third := "waits on: " + firstOf(strings.Join(waits, ", "), "nothing")
	if b.Evidence != "" {
		third += dimmed.Render(" · " + b.Evidence)
	}
	return []string{
		bold.Render(strings.TrimSpace(lane.Name+" "+b.ID)) + "  " + b.State + "  " + b.Title,
		v.timesText(b),
		third,
	}
}

func (v chartView) timesText(b chartBar) string {
	var parts []string
	add := func(name string, t time.Time) {
		if !t.IsZero() {
			parts = append(parts, name+" "+t.In(v.now.Location()).Format("2 Jan 15:04"))
		}
	}
	add("started", b.Started)
	add("finished", b.Finished)
	switch b.Kind {
	case barMerged:
		add("landed", b.Landed)
		switch {
		case b.From < 0:
			parts = append(parts, "no record gives a time")
		case b.Landed.IsZero():
			parts = append(parts, "no record gives the land, so the bar ends at the end of the run")
		}
		if !b.Started.IsZero() && !b.end().IsZero() {
			parts = append(parts, "took "+v.hoursAndMinutes(b.end().Sub(b.Started)))
		}
	case barInProgress:
		if b.Started.IsZero() {
			parts = append(parts, "no run record yet")
		} else {
			parts = append(parts, "runs for "+v.hoursAndMinutes(v.now.Sub(b.Started)))
		}
	case barAwaitingMerge:
		parts = append(parts, "waits for its merge")
	case barPlanned:
		parts = append(parts, "not started")
	case barNotPlanned:
		parts = append(parts, "no plan yet")
	case barDeferred:
		parts = append(parts, "deferred")
	}
	return strings.Join(parts, " · ")
}

func (v chartView) hoursAndMinutes(d time.Duration) string {
	d = d.Round(time.Minute)
	if h := int(d.Hours()); h > 0 {
		return fmt.Sprintf("%dh%02dm", h, int(d.Minutes())%60)
	}
	return fmt.Sprintf("%dm", int(d.Minutes()))
}

// ink is the style of a cell of the plot.
type ink int

const (
	inkPlain ink = iota
	inkDim
	inkMerged
	inkInProgress
	inkAwaitingMerge
	inkPlanned
	inkSelected
)

var inkStyle = [...]lipgloss.Style{
	inkPlain:         lipgloss.NewStyle(),
	inkDim:           dimmed,
	inkMerged:        lipgloss.NewStyle().Foreground(lipgloss.Color("2")),
	inkInProgress:    lipgloss.NewStyle().Foreground(lipgloss.Color("3")),
	inkAwaitingMerge: lipgloss.NewStyle().Foreground(lipgloss.Color("6")),
	inkPlanned:       lipgloss.NewStyle().Foreground(lipgloss.Color("5")),
	inkSelected:      selected,
}

var barGlyphs = map[barKind]struct {
	start, body, end rune
	ink              ink
}{
	barMerged:        {'╶', '─', '●', inkMerged},
	barInProgress:    {'╶', '━', '▶', inkInProgress},
	barAwaitingMerge: {'╶', '━', '◆', inkAwaitingMerge},
	barPlanned:       {'╶', '┄', '○', inkPlanned},
	barNotPlanned:    {'╶', '·', '○', inkDim},
}

// plotLine is one line of the plot: a rune and an ink for each cell.
type plotLine struct {
	runes []rune
	inks  []ink
}

func newPlotLine(width int) plotLine {
	p := plotLine{runes: make([]rune, width), inks: make([]ink, width)}
	for i := range p.runes {
		p.runes[i] = ' '
	}
	return p
}

func (p plotLine) put(at int, r rune, k ink) {
	if at >= 0 && at < len(p.runes) {
		p.runes[at], p.inks[at] = r, k
	}
}

func (p plotLine) text(at int, s string, k ink) {
	for i, r := range []rune(s) {
		p.put(at+i, r, k)
	}
}

func (p plotLine) String() string {
	var b strings.Builder
	for start := 0; start < len(p.runes); {
		end := start
		for end < len(p.runes) && p.inks[end] == p.inks[start] {
			end++
		}
		b.WriteString(inkStyle[p.inks[start]].Render(string(p.runes[start:end])))
		start = end
	}
	return strings.TrimRight(b.String(), " ")
}
