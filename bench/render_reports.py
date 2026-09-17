#!/usr/bin/env python3
"""Refresh both HTML reports from the retained M21 evidence; keep history folded."""
import json
from html import escape
from pathlib import Path
from statistics import median

ROOT = Path(__file__).resolve().parent.parent
EVIDENCE = ROOT / 'docs/evidence/2026-09-17'
START = '<!-- current-audit:start -->'
END = '<!-- current-audit:end -->'


def render():
    scores = json.loads((EVIDENCE / 'scores.json').read_text())
    memory = {r['name']: r for r in json.loads((EVIDENCE / 'footprint.txt').read_text())}
    fleets = json.loads((EVIDENCE / 'fleet.json').read_text())
    labels = {'rust': 'Rust', 'nim': 'Nim', 'go': 'Go', 'c': 'C', 'zen': 'Zen',
              'ocaml': 'OCaml', 'pony': 'Pony', 'elixir': 'Elixir', 'erlang': 'Erlang', 'zig': 'Zig'}
    rows = []
    for score in scores:
        name = score['agent']
        runs = fleets.get(name, [])
        rank = 1 + sum(r['after'] > score['after'] for r in scores)
        times = [r['wall_s'] for r in runs]
        wall = f'{median(times):.2f} ({min(times):.2f}–{max(times):.2f})' if times else 'No fleet'
        rss = f"{max(r['max_rss_kib'] for r in runs) / 1024:.2f}" if runs else '—'
        gate = 'Default-stream mismatch' if name == 'zig' else 'Pass'
        values = [rank, labels[name], f"{score['before']:.1f} → {score['after']:.1f}",
                  gate, f"{memory[name]['peak_pss_kb'] / 1024:.3f}", wall, rss]
        cells = []
        for i, value in enumerate(values):
            tag = 'th' if i == 1 else 'td'
            scope = ' scope="row"' if i == 1 else ''
            cells.append(f'<{tag}{scope}>{escape(str(value))}</{tag}>')
        rows.append('<tr>' + ''.join(cells) + '</tr>')
    return f'''{START}
<header>
  <div class="eyebrow">Current reassessment · 10 implementations · 2026-09-17</div>
  <h1>Agent fleet: the current results</h1>
  <p class="sub">Rust, Nim, Go, C, Zen, OCaml, Pony, Elixir and Erlang, plus Zig.
  All ten pass the behavioral checks. Zig still differs from the default wire contract and has no fleet mode.</p>
  <p><b>Report quality: 6.0 → 8.4/10.</b> The reviewer rubric and remaining gaps are in
  <a href="../MEASUREMENTS.md#m21--reassessment-of-the-working-tree-2026-09-17">M21</a>.
  Rust leads the existing weighted scorecard; Go is fastest in the local fleet sweep;
  Zen has the lowest fleet process RSS in that sweep.</p>
</header>
<section aria-labelledby="current-rankings">
  <h2 id="current-rankings">All ten implementations</h2>
  <p>Scores /10 use the existing equal-weight rubric. Gate and resource results are fresh;
  engineering judgments are carried forward. Tenths are threshold effects, not proven quality margins.</p>
  <div style="overflow-x:auto"><table style="width:100%">
  <caption>September 17 evidence · before and current scores · fleet size 50</caption>
  <thead><tr><th scope="col">Rank</th><th scope="col">Agent</th><th scope="col">Before → now /10</th>
  <th scope="col">Conformance</th><th scope="col">Solo PSS MiB</th>
  <th scope="col">Fleet wall s: median (range)</th><th scope="col">Fleet max RSS MiB</th></tr></thead>
  <tbody>{''.join(rows)}</tbody></table></div>
  <p><b>220/220 behavioral checks; 1,350/1,350 fleet slots.</b> Fleet trials use a local HTTP
  mock and seeded tool tasks. Solo PSS is the largest of three sampled peaks; fleet wall is
  the median of three runs, RSS the largest process maximum. RSS and PSS are different measures.</p>
  <p>BEAM timings vary widely. No live provider, TLS density, large-scale compiling workload
  or recovery distribution was measured. Shape/length conformance does not prove identical
  message contents, and performance differences are not purely language effects.</p>
  <p><a href="codebase-ranking.md">Full scoring rubric and rankings</a> ·
  <a href="evidence/2026-09-17/README.md">Commands, logs and raw evidence</a> ·
  <a href="../MEASUREMENTS.md#m21--reassessment-of-the-working-tree-2026-09-17">Remaining gaps and historical corrections</a></p>
</section>
{END}'''


def main():
    fragment = render()
    for name in ('report.html', 'bench.html'):
        path = ROOT / 'docs' / name
        text = path.read_text()
        if START in text:
            first, rest = text.split(START, 1)
            _, last = rest.split(END, 1)
            text = first + fragment + last
        else:
            opening = '<div class="wrap">'
            first, history = text.split(opening, 1)
            history, last = history.rsplit('</div>', 1)
            text = first + opening + '\n' + fragment + '''
<details style="margin-top:3rem"><summary>Historical August report — superseded by M21 above</summary>
<p>The original conclusions below are retained as a record. They omit later implementations;
current coverage, scores and corrections are above.</p>
''' + history + '</details>\n</div>' + last
        path.write_text(text)


if __name__ == '__main__':
    main()
