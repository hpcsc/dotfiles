package main

import (
	"regexp"
	"strconv"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

func coloured(colour string) lipgloss.Style {
	return lipgloss.NewStyle().Foreground(lipgloss.Color(colour))
}

var (
	normal  = lipgloss.NewStyle()
	bold    = normal.Bold(true)
	dimmed  = coloured("246")
	faint   = coloured("240")
	pink    = coloured("212")
	red     = coloured("1")
	green   = coloured("2")
	yellow  = coloured("3")
	purple  = coloured("4")
	cyan    = coloured("6")
	orange  = coloured("215")
	asking  = coloured("0").Background(lipgloss.Color("212")).Bold(true)
	chosen  = coloured("0").Background(lipgloss.Color("4")).Bold(true)
	rowMark = lipgloss.Color("237")
)

// span is text in one style, and line is spans side by side. A line takes the background of
// the cursor as a whole, which text with its styles already in it cannot.
type span struct {
	text  string
	style lipgloss.Style
}

type line []span

func (l line) width() int {
	n := 0
	for _, s := range l {
		n += ansi.StringWidth(s.text)
	}
	return n
}

// render cuts or pads the line to `width` cells.
func (l line) render(width int, underCursor bool) string {
	cut := l.width() > width
	left := width
	var b strings.Builder
	write := func(text string, style lipgloss.Style) {
		if underCursor {
			style = style.Background(rowMark)
		}
		b.WriteString(style.Render(text))
		left -= ansi.StringWidth(text)
	}
	for _, s := range l {
		if left <= 0 {
			break
		}
		text := s.text
		if cut && ansi.StringWidth(text) >= left {
			text = ansi.Truncate(text+"  ", left, "…")
		}
		if text != "" {
			write(text, s.style)
		}
	}
	if left > 0 {
		write(strings.Repeat(" ", left), normal)
	}
	return b.String()
}

var inCode = regexp.MustCompile("`[^`]+`")

// styled reads the `code` of Markdown text.
func styled(text string, style lipgloss.Style) line {
	text = strings.ReplaceAll(text, "**", "")
	var l line
	at := 0
	for _, m := range inCode.FindAllStringIndex(text, -1) {
		l = append(l, span{text[at:m[0]], style}, span{text[m[0]+1 : m[1]-1], cyan})
		at = m[1]
	}
	return append(l, span{text[at:], style})
}

func withoutMarks(text string) string {
	return strings.NewReplacer("`", "", "**", "").Replace(text)
}

func wrap(l line, width int) []line {
	width = max(1, width)
	lines, used := []line{{}}, 0
	add := func(text string, style lipgloss.Style) {
		last := len(lines) - 1
		lines[last] = append(lines[last], span{text, style})
		used += ansi.StringWidth(text)
	}
	for _, s := range l {
		for i, word := range strings.Split(strings.ReplaceAll(s.text, "\n", " "), " ") {
			if i > 0 && used > 0 && used < width {
				add(" ", s.style)
			}
			if word == "" {
				continue
			}
			if used > 0 && used+ansi.StringWidth(word) > width {
				lines, used = append(lines, line{}), 0
			}
			for ansi.StringWidth(word) > width {
				head := ansi.Truncate(word, width, "")
				add(head, s.style)
				word = word[len(head):]
				lines, used = append(lines, line{}), 0
			}
			add(word, s.style)
		}
	}
	return lines
}

// cell cuts or pads text to `width` cells.
func cell(text string, width int) string {
	text = ansi.Truncate(text, width, "…")
	return text + strings.Repeat(" ", max(0, width-ansi.StringWidth(text)))
}

func rightCell(text string, width int) string {
	return strings.Repeat(" ", max(0, width-ansi.StringWidth(text))) + text
}

func bar(share float64, width int, style lipgloss.Style) line {
	full := 0
	if share > 0 {
		full = min(width, max(1, int(share*float64(width)+0.5)))
	}
	return line{{strings.Repeat("━", full), style}, {strings.Repeat("─", width-full), faint}}
}

// box draws a border around lines that are width-2 cells wide.
func box(title, note string, body []string, width, height int, border lipgloss.Style) []string {
	title = ansi.Truncate(title, max(0, width-6), "…")
	if note != "" && ansi.StringWidth(title)+ansi.StringWidth(note)+8 > width {
		note = ""
	}
	top := border.Render("╭")
	fill := width - 2
	if title != "" {
		top += " " + bold.Render(title) + " "
		fill -= ansi.StringWidth(title) + 2
	}
	end := ""
	if note != "" {
		end = " " + dimmed.Render(note) + " "
		fill -= ansi.StringWidth(note) + 2
	}
	top += border.Render(strings.Repeat("─", max(0, fill))) + end + border.Render("╮")
	out := []string{top}
	for i := 0; i < height-2; i++ {
		text := strings.Repeat(" ", max(0, width-2))
		if i < len(body) {
			text = body[i]
		}
		out = append(out, border.Render("│")+text+border.Render("│"))
	}
	return append(out, border.Render("╰"+strings.Repeat("─", max(0, width-2))+"╯"))
}

// scrolled is the offset that keeps the cursor in sight, `margin` rows from the edges.
func scrolled(cursor, offset, rows, height, margin int) int {
	margin = min(margin, max(0, (height-1)/2))
	if cursor < offset+margin {
		offset = cursor - margin
	}
	if cursor >= offset+height-margin {
		offset = cursor - height + 1 + margin
	}
	return max(0, min(offset, rows-height))
}

func count(n int, one, many string) string {
	if n == 1 {
		return "1 " + one
	}
	return strconv.Itoa(n) + " " + many
}
