#!/usr/bin/env python3
"""Draw the layers of the Python clerk as an SVG, from the files themselves.

One row for each layer, from the dispatcher at the top to the base at the bottom, and one
chip for each file in it. A domain chip names the classes of its module. The bar under a
chip shows the size of the file against the largest one. docs/clerk-structure.md shows
the result, so run this after a module is added, moved or renamed; --check fails while the
drawing is out of date.

Usage: scripts/draw-clerk-layers.py [--check]
"""

import ast
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DOT_LOCAL = ROOT / "link" / "common" / "dot-local"
OUT = ROOT / "docs" / "clerk-layers.svg"

# name, folder, what it holds, row fill, row and bar colour
LAYERS = [
    ("Entry", "bin/clerk", "runs each command, logs the evidence", "#F5EFE6", "#B89B72"),
    ("Commands", "bin/clerk-<name>", "the arguments and the reply", "#F5EFE6", "#B89B72"),
    ("Procedures", "lib/clerk/procedures/", "the I/O and the order of the work", "#E8F0EC", "#6F9585"),
    ("Domain", "lib/clerk/domain/", "each record of a run, with its rules", "#D8E6E0", "#2F5D50"),
    ("Adapters", "lib/clerk/adapters/", "the tools outside clerk", "#E6ECF2", "#7E95AC"),
    ("Base", "lib/clerk/base/", "git, arguments, replies, settings", "#EEF0EC", "#9AA39D"),
]

WIDTH = 980
LABEL_W = 210
PAD = 14
GAP = 8
CHIP_H, CLASS_CHIP_H = 30, 44
MONO = "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace"
SANS = "system-ui, -apple-system, Segoe UI, Helvetica, Arial, sans-serif"
CHAR_12, CHAR_11 = 7.3, 6.7  # monospace advance at 12px and 11px


def esc(text):
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def files():
    """(name, lines, classes) for each file of each layer, in the order of LAYERS."""
    bin_dir, lib = DOT_LOCAL / "bin", DOT_LOCAL / "lib" / "clerk"

    def entry(path, name):
        src = path.read_text()
        classes = [n.name for n in ast.parse(src).body if isinstance(n, ast.ClassDef)
                   and not n.name.startswith("_") and not n.name.endswith("Error")] if path.suffix == ".py" else []
        # The class that the module is named after first: it is the one a reader looks for.
        classes.sort(key=lambda c: c.lower() != name.replace("_", ""))
        return name, len(src.splitlines()), classes

    rows = [[entry(bin_dir / "clerk", "clerk")],
            [entry(p, p.name.removeprefix("clerk-")) for p in sorted(bin_dir.glob("clerk-*")) if p.is_file()]]
    for folder in ("procedures", "domain", "adapters", "base"):
        rows.append([entry(p, p.stem) for p in sorted((lib / folder).glob("*.py")) if p.name != "__init__.py"])
    return rows


def chip_width(name, classes):
    text = max(len(name) * CHAR_12, len(", ".join(classes)) * CHAR_11 if classes else 0)
    return int(text) + 2 * 10


def place(items, show_classes):
    """(x, y, width, height, item) for each chip, wrapped to the width of the row."""
    x0, x_max = LABEL_W + PAD, WIDTH - PAD - 10
    x, y, out = x0, 0, []
    height = CLASS_CHIP_H if show_classes else CHIP_H
    for item in items:
        w = chip_width(item[0], item[2] if show_classes else [])
        if x + w > x_max and x > x0:
            x, y = x0, y + height + GAP
        out.append((x, y, w, height, item))
        x += w + GAP
    return out, y + height


def draw():
    rows = files()
    largest = max(lines for row in rows for _, lines, _ in row)
    parts, y = [], 64
    for (name, folder, holds, fill, accent), items in zip(LAYERS, rows):
        show_classes = name == "Domain"
        chips, chips_h = place(items, show_classes)
        row_h = max(chips_h, 52) + 2 * PAD
        parts.append(f'<rect x="10" y="{y}" width="{WIDTH - 20}" height="{row_h}" rx="10" fill="{fill}" '
                     f'stroke="{accent}" stroke-width="{1.6 if show_classes else 1}"/>')
        parts.append(f'<text x="26" y="{y + PAD + 16}" font-family="{SANS}" font-size="15" font-weight="700" '
                     f'fill="#1B1F1D">{esc(name)}</text>')
        parts.append(f'<text x="26" y="{y + PAD + 34}" font-family="{MONO}" font-size="11" fill="#4A524D">'
                     f'{esc(folder)}</text>')
        parts.append(f'<text x="26" y="{y + PAD + 50}" font-family="{SANS}" font-size="11" fill="#5C645F">'
                     f'{esc(holds)}</text>')
        for x, cy, w, h, (label, lines, classes) in chips:
            top = y + PAD + cy
            parts.append(f'<rect x="{x}" y="{top}" width="{w}" height="{h}" rx="6" fill="#FFFFFF" stroke="{accent}" '
                         f'stroke-opacity="0.55"/>')
            parts.append(f'<text x="{x + 10}" y="{top + 19}" font-family="{MONO}" font-size="12" '
                         f'font-weight="600" fill="#1B1F1D">{esc(label)}</text>')
            if show_classes and classes:
                parts.append(f'<text x="{x + 10}" y="{top + 34}" font-family="{MONO}" font-size="11" '
                             f'fill="#2F5D50">{esc(", ".join(classes))}</text>')
            bar = max(2, round((w - 12) * lines / largest))
            parts.append(f'<rect x="{x + 6}" y="{top + h - 5}" width="{bar}" height="2.5" rx="1.2" '
                         f'fill="{accent}" opacity="0.8"><title>{lines} lines</title></rect>')
        y += row_h
        if name != "Base":
            mid = LABEL_W // 2 + 10
            parts.append(f'<path d="M{mid} {y + 2} v8" stroke="#5C645F" stroke-width="1.6"/>')
            parts.append(f'<path d="M{mid - 6} {y + 10} h12 l-6 9 z" fill="#5C645F"/>')
            y += 22
    height = y + 34
    head = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{WIDTH}" height="{height}" '
            f'viewBox="0 0 {WIDTH} {height}" role="img" aria-label="The layers of clerk, from the dispatcher to the base">\n'
            f'<rect width="{WIDTH}" height="{height}" rx="12" fill="#FAFAF7"/>\n'
            f'<text x="26" y="38" font-family="{SANS}" font-size="19" font-weight="700" fill="#1B1F1D">'
            f'The layers of clerk</text>\n'
            f'<text x="{WIDTH - 26}" y="38" text-anchor="end" font-family="{SANS}" font-size="12" fill="#5C645F">'
            f'Every import points down a layer · the bar under a file is its size</text>\n')
    foot = (f'<text x="26" y="{height - 14}" font-family="{SANS}" font-size="11" fill="#5C645F">'
            f'Drawn from the files by scripts/draw-clerk-layers.py</text>\n</svg>\n')
    return head + "\n".join(parts) + "\n" + foot


def main(argv):
    svg = draw()
    if argv[:1] == ["--check"]:
        if not OUT.is_file() or OUT.read_text() != svg:
            print(f"{OUT.relative_to(ROOT)} is out of date: run scripts/draw-clerk-layers.py", file=sys.stderr)
            return 1
        print(f"{OUT.relative_to(ROOT)} is current")
        return 0
    OUT.write_text(svg)
    print(f"wrote {OUT.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
