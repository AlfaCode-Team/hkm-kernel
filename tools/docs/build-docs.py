#!/usr/bin/env python3
"""Generate hkm-cli-usage.tex from hkm-cli-usage.md (the single source of truth).

A focused Markdown→LaTeX converter for the controlled subset this doc uses:
ATX headings (#, ##, ###), fenced code blocks, blockquotes, pipe tables,
ordered/unordered lists, **bold**, `inline code`, horizontal rules, and the
leading title block.
Run by `zig build docs`, which then compiles the .tex with pdflatex.

The output is deliberately pure ASCII. pdflatex with the default Computer
Modern fonts has no glyph for an em dash typed literally, for `→`, or for the
box-drawing characters in this document's layout trees and captured `hkm`
output, and it stops with "Unicode character not set up for use with LaTeX"
rather than skipping them. Every such character is therefore translated here —
to a LaTeX command in prose, and to a single-width ASCII stand-in inside a
listing, where no command would expand. `main` refuses to write a .tex that
still holds a character outside ASCII, so a newly introduced glyph fails this
step with a message naming it instead of failing pdflatex ten lines deep.
"""

from __future__ import annotations
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
MD = HERE / "hkm-cli-usage.md"
TEX = HERE / "hkm-cli-usage.tex"

PREAMBLE = r"""% AUTO-GENERATED from hkm-cli-usage.md by build-docs.py -- DO NOT EDIT.
% Regenerate with:  zig build docs   (or: python3 docs/build-docs.py)
\documentclass[11pt,a4paper]{article}

\usepackage[margin=2.2cm]{geometry}
\usepackage{xcolor}
\usepackage{listings}
\usepackage{titlesec}
\usepackage{enumitem}
\usepackage{fancyhdr}
\usepackage{parskip}
\usepackage{tcolorbox}
\usepackage{longtable}
\usepackage[colorlinks=true,linkcolor=accent,urlcolor=accent]{hyperref}

\definecolor{accent}{HTML}{2D7D46}
\definecolor{ink}{HTML}{1A1A1A}
\definecolor{muted}{HTML}{6B6B6B}
\definecolor{codebg}{HTML}{F4F6F4}
\definecolor{rule}{HTML}{D8DED8}

\lstdefinestyle{sh}{
  basicstyle=\ttfamily\small,
  backgroundcolor=\color{codebg},
  frame=single, framerule=0pt, rulecolor=\color{rule},
  xleftmargin=10pt, xrightmargin=10pt, framexleftmargin=8pt,
  aboveskip=10pt, belowskip=10pt,
  columns=fullflexible, keepspaces=true, showstringspaces=false,
  breaklines=true,
  postbreak=\mbox{\textcolor{muted}{$\hookrightarrow$}\space},
}
\lstset{style=sh}

\titleformat{\section}{\Large\bfseries\color{accent}}{\thesection}{0.6em}{}
\titleformat{\subsection}{\large\bfseries\color{ink}}{\thesubsection}{0.6em}{}
\titleformat{\subsubsection}{\normalsize\bfseries\color{ink}}{}{0em}{}
\titlespacing*{\section}{0pt}{16pt}{6pt}

\pagestyle{fancy}\fancyhf{}
\renewcommand{\headrulewidth}{0.3pt}
\renewcommand{\footrulewidth}{0.3pt}
\lhead{\small\textcolor{muted}{hkm --- CLI Usage}}
\rhead{\small\textcolor{muted}{PhpServicePlatform}}
\cfoot{\small\textcolor{muted}{\thepage}}

\newtcolorbox{note}{colback=codebg,colframe=rule,boxrule=0.4pt,arc=2pt,
  left=8pt,right=8pt,top=6pt,bottom=6pt}

\begin{document}
"""

TITLEPAGE = r"""
\begin{titlepage}
\centering
\vspace*{3cm}
{\Huge\bfseries\color{accent} hkm}\\[4pt]
{\Large\bfseries The PhpServicePlatform launcher}\\[6pt]
{\large\color{muted} Command-line usage reference}\\[2cm]
\begin{tcolorbox}[colback=codebg,colframe=rule,width=0.8\textwidth,arc=3pt]
\centering\small
Scaffold projects, run them locally, and manage plugins --- kernel and project
--- including asset publishing and database migrations.
\end{tcolorbox}
\vfill
{\small\color{muted} AlfacodeTeam PhpServicePlatform Framework}\\
{\small\color{muted} Generated \today}
\end{titlepage}

\tableofcontents
\newpage
"""

POSTAMBLE = "\n\\end{document}\n"


# Characters this document uses in PROSE that Computer Modern cannot set, and
# the LaTeX that renders them. Applied by esc(), so they reach \section titles,
# table cells and paragraphs alike.
PROSE_UNICODE = {
    "\u2014": "---",            # em dash
    "\u2026": r"\ldots{}",      # horizontal ellipsis
    "\u2192": r"$\rightarrow$",  # rightwards arrow
    "\u00b7": r"\textperiodcentered{}",
}

# The same problem inside a listing, where LaTeX commands do not expand: these
# are the glyphs of the layout trees and of captured `hkm` output (the launcher
# prints U+25A0 for an error, U+25B2 for a warning, U+2713 for success and
# U+2514 to close a block). Each stand-in is ONE character wide wherever a
# one-character source glyph allows it, so the columns of an aligned block stay
# aligned in the PDF.
CODE_UNICODE = {
    "\u2500": "-",   "\u2502": "|",   "\u250c": "+",   "\u2510": "+",
    "\u2514": "`",   "\u2518": "+",   "\u251c": "+",   "\u2524": "+",
    "\u252c": "+",   "\u2534": "+",   "\u253c": "+",
    "\u2550": "=",   "\u2551": "|",
    "\u25a0": "x",   "\u25b2": "!",   "\u2713": "v",   "\u2717": "x",
    "\u2014": "-",   "\u2026": "...", "\u2192": "->",  "\u00b7": ".",
}


# Characters cmr cannot set but cmtt can; see esc().
TEXT_ONLY = {
    "<": r"\textless{}",
    ">": r"\textgreater{}",
    "|": r"\textbar{}",
}


def translate_code(line: str) -> str:
    """Replace every non-ASCII glyph in a listing with its ASCII stand-in."""
    return "".join(CODE_UNICODE.get(ch, ch) for ch in line)


def esc(text: str, in_code: bool = False) -> str:
    """Escape LaTeX specials in prose.

    `in_code` marks text already bound for \\texttt, where cmtt has real
    glyphs for < > and |. Outside it the roman font does not: OT1 puts an
    inverted exclamation mark at 60, an inverted question mark at 62 and an em
    dash at 124, so a bare `PHP<8` in a sentence sets as "PHP!8". Those three
    go through \\textless / \\textgreater / \\textbar in prose, and are left
    alone inside a code span so the glyph matches the rest of the span.
    """
    out = []
    for ch in text:
        if ch == "\\":
            out.append(r"\textbackslash{}")
        elif ch in "&%$#_{}":
            out.append("\\" + ch)
        elif ch == "~":
            out.append(r"\textasciitilde{}")
        elif ch == "^":
            out.append(r"\textasciicircum{}")
        elif ch in PROSE_UNICODE:
            out.append(PROSE_UNICODE[ch])
        elif not in_code and ch in TEXT_ONLY:
            out.append(TEXT_ONLY[ch])
        else:
            out.append(ch)
    return "".join(out)


def inline(text: str) -> str:
    """Convert `code`, **bold** and *emphasis*, escaping the rest. Code spans
    are escaped and wrapped in \\texttt so backslashes/underscores render
    literally. `**` is matched before `*` so bold wins over emphasis."""
    parts = re.split(r"(`[^`]*`|\*\*[^*]+\*\*|\*[^*]+\*)", text)
    out = []
    for p in parts:
        if len(p) >= 2 and p[0] == "`" and p[-1] == "`":
            out.append(r"\texttt{" + esc(p[1:-1], in_code=True) + "}")
        elif p.startswith("**") and p.endswith("**"):
            out.append(r"\textbf{" + inline(p[2:-2]) + "}")
        elif p.startswith("*") and p.endswith("*") and len(p) > 2:
            out.append(r"\emph{" + inline(p[1:-1]) + "}")
        else:
            out.append(esc(p))
    return "".join(out)


DELIM_ROW = re.compile(r"^\s*\|[\s:|-]+\|\s*$")


def split_row(line: str) -> list[str]:
    """Split one pipe-table row into cells.

    A pipe inside a code span is content, not a separator --- this document
    documents flags like `--platform=systemd|launchd` --- so the scan tracks
    backticks, and a backslash-escaped pipe is content too.
    """
    cells: list[str] = []
    cur: list[str] = []
    in_code = False
    k = 0
    while k < len(line):
        ch = line[k]
        if ch == "\\" and k + 1 < len(line) and line[k + 1] == "|":
            cur.append("|")
            k += 2
            continue
        if ch == "`":
            in_code = not in_code
        if ch == "|" and not in_code:
            cells.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
        k += 1
    cells.append("".join(cur))
    # A row is written with an opening and a closing pipe, which leaves an
    # empty cell at each end; drop those, not the empty cells in between.
    if cells and cells[0].strip() == "":
        cells.pop(0)
    if cells and cells[-1].strip() == "":
        cells.pop()
    return [c.strip() for c in cells]


def render_table(header: list[str], rows: list[list[str]]) -> list[str]:
    """A pipe table as a longtable with a repeating header.

    longtable, not tabular, because several of these tables are taller than a
    page and tabular would push the whole box past the bottom margin. Column
    widths are fixed fractions rather than tabularx's X, which keeps the
    package list to what every TeX distribution ships.
    """
    ncols = max(len(header), max((len(r) for r in rows), default=0))
    frac = (0.96 - 0.03 * (ncols - 1)) / ncols
    spec = "@{}" + ("p{%.3f\\linewidth}" % frac) * ncols + "@{}"

    def row(cells: list[str], bold: bool = False) -> str:
        padded = (cells + [""] * ncols)[:ncols]
        done = [inline(c) for c in padded]
        if bold:
            done = [("\\textbf{" + c + "}" if c else c) for c in done]
        return " & ".join(done) + " \\\\"

    out = ["\\begin{longtable}{" + spec + "}", "\\hline"]
    out.append(row(header, bold=True))
    out.append("\\hline")
    out.append("\\endhead")
    for r in rows:
        out.append(row(r))
    out.append("\\hline")
    out.append("\\end{longtable}")
    return out


def convert(md: str) -> str:
    lines = md.splitlines()
    body: list[str] = []
    i = 0
    n = len(lines)
    # Skip the leading H1 + its intro paragraph (rendered by the title page).
    # We start emitting once we hit the first '## ' / '# ' after the title.
    started = False

    list_stack: list[str] = []  # 'itemize' | 'enumerate'

    def close_lists():
        while list_stack:
            body.append("\\end{" + list_stack.pop() + "}")

    while i < n:
        line = lines[i]

        # fenced code block
        m = re.match(r"^```", line)
        if m:
            close_lists()
            i += 1
            code: list[str] = []
            while i < n and not lines[i].startswith("```"):
                code.append(lines[i])
                i += 1
            i += 1  # skip closing fence
            body.append("\\begin{lstlisting}")
            body.extend(translate_code(c) for c in code)
            body.append("\\end{lstlisting}")
            continue

        # headings
        h = re.match(r"^(#{1,3})\s+(.*)$", line)
        if h:
            close_lists()
            level, txt = len(h.group(1)), h.group(2).strip()
            if level == 1:
                # first H1 is the doc title -> skip (title page handles it)
                i += 1
                continue
            started = True
            cmd = {2: "section", 3: "subsection"}.get(level, "subsubsection")
            # demote: md ## -> section, ### -> subsection
            cmd = "section" if level == 2 else "subsection"
            body.append(f"\\{cmd}{{{inline(txt)}}}")
            i += 1
            continue

        if not started:
            i += 1
            continue

        # horizontal rule -> ignore (sections separate themselves)
        if re.match(r"^---+\s*$", line):
            close_lists()
            i += 1
            continue

        # pipe table: a header row, the |---|---| delimiter, then body rows
        if (
            line.lstrip().startswith("|")
            and i + 1 < n
            and DELIM_ROW.match(lines[i + 1])
        ):
            close_lists()
            header = split_row(line)
            i += 2
            rows: list[list[str]] = []
            while i < n and lines[i].lstrip().startswith("|"):
                rows.append(split_row(lines[i]))
                i += 1
            body.extend(render_table(header, rows))
            body.append("")
            continue

        # blockquote (possibly multi-line) -> note box
        if line.startswith(">"):
            close_lists()
            quote: list[str] = []
            while i < n and lines[i].startswith(">"):
                quote.append(lines[i].lstrip(">").strip())
                i += 1
            text = " ".join(q for q in quote if q)
            body.append("\\begin{note}")
            body.append(inline(text))
            body.append("\\end{note}")
            continue

        # unordered list
        ul = re.match(r"^[-*]\s+(.*)$", line)
        if ul:
            if not list_stack or list_stack[-1] != "itemize":
                close_lists()
                body.append("\\begin{itemize}[leftmargin=1.4em,itemsep=2pt]")
                list_stack.append("itemize")
            body.append("\\item " + inline(ul.group(1)))
            i += 1
            continue

        # ordered list
        ol = re.match(r"^\d+\.\s+(.*)$", line)
        if ol:
            if not list_stack or list_stack[-1] != "enumerate":
                close_lists()
                body.append("\\begin{enumerate}[leftmargin=1.6em,itemsep=2pt]")
                list_stack.append("enumerate")
            body.append("\\item " + inline(ol.group(1)))
            i += 1
            continue

        # blank line
        if line.strip() == "":
            close_lists()
            body.append("")
            i += 1
            continue

        # paragraph (gather until blank / structural line)
        para: list[str] = [line]
        i += 1
        while i < n and lines[i].strip() != "" and not re.match(
            r"^(#{1,3}\s|```|>|[-*]\s|\d+\.\s|\||---+\s*$)", lines[i]
        ):
            para.append(lines[i])
            i += 1
        close_lists()
        body.append(inline(" ".join(para)))
        body.append("")

    close_lists()
    return PREAMBLE + TITLEPAGE + "\n".join(body) + POSTAMBLE


def main() -> int:
    if not MD.exists():
        print(f"error: {MD} not found", file=sys.stderr)
        return 1
    tex = convert(MD.read_text())

    # Fail here, naming the character, rather than leaving pdflatex to stop on
    # "Unicode character ... not set up for use with LaTeX" with a line number
    # in a generated file nobody reads. Anything new goes in PROSE_UNICODE or
    # CODE_UNICODE above.
    stray = sorted({ch for ch in tex if ord(ch) > 127})
    if stray:
        where = ", ".join(f"{ch!r} (U+{ord(ch):04X})" for ch in stray)
        print(
            f"error: {MD.name} uses {len(stray)} character(s) with no ASCII "
            f"translation: {where}\n"
            f"       add them to PROSE_UNICODE or CODE_UNICODE in {Path(__file__).name}",
            file=sys.stderr,
        )
        return 1

    TEX.write_text(tex, encoding="utf-8")
    print(f"generated {TEX.name} from {MD.name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
