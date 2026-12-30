package main

import "github.com/charmbracelet/lipgloss"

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
	inkPlain:         normal,
	inkDim:           faint,
	inkMerged:        green,
	inkInProgress:    yellow,
	inkAwaitingMerge: cyan,
	inkPlanned:       pink,
	inkSelected:      pink.Bold(true),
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

func (p plotLine) line() line {
	var l line
	for start := 0; start < len(p.runes); {
		end := start
		for end < len(p.runes) && p.inks[end] == p.inks[start] {
			end++
		}
		l = append(l, span{string(p.runes[start:end]), inkStyle[p.inks[start]]})
		start = end
	}
	return l
}
