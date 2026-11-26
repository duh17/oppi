---
name: oppi-views
description: "Use when writing charts for Oppi: a ```vega-lite block in a reply, a tool result, or a *.view.md file. Checks each block against the Vega-Lite subset the app draws natively."
---

# Oppi views

Oppi draws a ` ```vega-lite ` block in Markdown as a native chart: still in chat and the reader, full screen on tap. The block is one Vega-Lite spec (JSON). A spec outside the native subset shows a "Can't draw natively" card with its reason and spec; data over the device's budget shows "Too large to draw here".

## Check before you send

```sh
bun scripts/check-view.ts <file.view.md>                 # data paths relative to the file
bun scripts/check-view.ts - --root <workspace> < reply.md  # chat Markdown: paths from the workspace root
```

It reads the same subset table as the app (`protocol/vega-lite-subset.json` in the Oppi repo) and exits 1 when a block is not `ok`. Fix every `✗` (broken for every renderer) and `⊘` (the app shows its card instead of the chart).

## What draws natively

- One chart per block: a single view or a `layer`; `resolve` for independent scales. No `concat`, `facet`, or `repeat`: write more blocks.
- Marks `bar line area point circle rule rect text`. Scales `linear log sqrt time utc band point ordinal threshold`.
- A second category inside each bar slot: `xOffset` (or `yOffset`) beside `x` (or `y`), usually sharing its field with `color`. That draws grouped bars, as in a month-by-month comparison.
- Transforms `filter calculate aggregate window fold timeUnit`; encoding `aggregate` and `timeUnit`.
- Data: `"data": {"url": "laps.csv"}` (CSV, TSV, or JSON rows; a local path, never a URL) or inline `values` (200 rows at most). A file over 5 MB (CSV) or 2 MB (JSON), or over 100,000 rows, is not drawn: reduce it first.
- Selection params are read as an empty selection for now (`condition {param}` takes its `empty` branch). Tooltips and `href` are not drawn yet.
- Oppi applies its own theme: leave colours out unless they carry meaning (zones, budgets).

## Rules the checker enforces

- **Each block stands alone.** A block that reads a param defines it too.
- **A selection param sits on one layer**, never on a layer parent (Vega-Lite copies it into every layer: `Duplicate signal name`).
- **Lower-is-better bars need a baseline.** Use a reversed `domain` plus `y2: {"datum": <slow end>}`, not `scale.reverse` alone.
- **Personal thresholds are data.** A zone chart takes its boundaries from the person's data: `"scale": {"type": "threshold", "domain": [140, 150, 160, 171], "range": [five colours]}`.
