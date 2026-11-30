# Viewers and the editor

Oppi opens files and tool output in native viewers: Markdown, code, diffs, terminal output, HTML, Org, tables, math, diagrams, maps, charts, PDFs, images, audio, video, 3D models, and EPUB books. Text files can be edited in place. Inline images, audio, and video in a reply are covered in [Attachments](extensions/attachments.md).

## File links

A reply links to files with wiki links or Markdown links. Tap one to open the file; Back returns to the chat.

| Link | Opens |
|---|---|
| `[[path/to/file]]`, `[[path\|label]]` | A workspace file. Without an extension: the file of that name, then its `.md` note, then a folder. |
| `[[Sources/App.swift#L12-L18]]` | The file with those lines highlighted |
| `[label](notes.md#setup)` | A Markdown or Org file at that heading |
| `[[~/notes/todo.md]]`, `[[/tmp/debug.log]]`, `file://` | A file on the server's host |
| `![[image.png]]`, `![alt](clip.mp4)`, `![[laps.csv]]` | An inline [embed](extensions/attachments.md#markdown-embeds): an image, audio, video, 3D model, table, or map in place |
| `![Simulator](stream:sim)`, `![[stream:sim]]` | A [live stream](live-streams.md#watch) of the server in place; `[Simulator](stream:sim)` links to it |

- Relative paths resolve from the workspace root, or from the Markdown file that holds the link when it starts with `./` or `../`. A note outside every workspace, such as a file on the server's host, has no root: its relative paths, embeds included, resolve from its own folder, so `![[data/laps.csv]]` beside `data/` shows that file. A chart's `data.url` always reads from the file that holds it, so write a file beside a note as `./data/x.csv` for an embed and a chart alike; `~/…` names a file elsewhere.
- When several files match, Oppi shows a chooser. A worktree that lacks the file tries the main checkout.
- A file type without a viewer, such as a `.zip` or `.docx`, opens as a card with **Share**, **Save to Files**, and **Quick Look**.

To teach an agent these links, turn on the [Mobile Output Guide](agents.md#what-an-agent-sees).

### Who can read what

Reading a file is an owner action: pairing is the gate, not a path allowlist.

- On a **host workspace**, links and file reads open any path the server process can read, including `.env` files and keys.
- A **sandbox workspace** stays inside its mount.
- File search and `@` suggestions leave out Git-ignored files, but links and folder browsing still open them. Search is not an access control.
- An image or PDF export of a note leaves credential files out, even through a symlink: a chart, table, or map that reads one shows **Credential file not included** in the exported page. Credentials are the ones listed under [Home files](#home-files), plus Oppi's own keys, tokens, and backups and Pi's `models.json` and `mcp.json`. Inside a workspace checkout, `secrets.*`, `*tokens.json`, and `credentials` files are ordinary repository files.

### Size limits

| Content | Limit |
|---|---|
| Images, PDFs, 3D models | 50 MB |
| Text the viewer reads whole | 100 MB |
| Markdown, Org, HTML, CSV, and maps over 1 MB; code over 5 MB | Opens as plain text, with **Format Anyway** or **Highlight Anyway** |
| Audio and video | Streamed, no cap |
| **Share**, **Save to Files**, **Quick Look** | Download the file, no cap |

## Reading

**Viewing Options** in a viewer's bar sets **Text Size** (85% to 135%), **Spacing** for Markdown, and **Wrap Text** for code and terminal output. Each kind of content keeps its own options, on this device. **Reset View** restores the defaults.

The bar also holds **Edit**, **Find**, **Outline**, **Copy**, **Share**, the source toggle (Reader / Source, Preview / Source, Rendered / Source), and **Previous File** and **Next File**. **Settings → Editor → Reader Bar** chooses the buttons and their order. Touch and hold **Share** to choose PDF, image, or the source file.

- **Outline** lists a Markdown or Org file's headings.
- **Find** (⌘F) searches the file's text and code blocks, not its tables, diagrams, or math.

### Tables

- Columns follow the delimiter row's colons (`:---`, `:---:`, `---:`). A column of only numbers is right-aligned.
- Tap a column header to sort by it: largest first for a column of numbers or dates, A→Z for text, then the other way, then the table's own order. The sorted header shows ▲ or ▼. Numbers sort by value (`1,702 ms`, `99.95%`), dates and times chronologically, and empty cells come last, either way. Markdown and Org tables sort this way here, as do CSV and TSV tables: a ` ```csv ` or ` ```tsv ` block, an [embedded](extensions/attachments.md#markdown-embeds) `![[laps.csv]]`, a query result, and a `.csv` file's viewer.
- A table wider than the screen wraps its longer columns when that stays readable, and otherwise scrolls sideways.
- In chat, a table over 20 rows shows its first 20 and a **Show N more rows** bar. A sort covers every row, and the bar opens them sorted.
- Touch and hold a table for **View Full Screen**, **Copy as Markdown**, and **Copy as TSV**. Copy and View Full Screen take the order on screen; a sort never changes the file or the message.

### Math

Markdown draws TeX math: inline `$…$` and `\(…\)`, and blocks between `$$` or `\[ … \]` lines.

- A `$` opens math only when a non-space follows it, so `$5 and $10` stays text. `\$` is always a dollar sign.
- Supported environments: `aligned`, `align`, `split`, `gather`, `cases`, `equation`, and the matrices.
- TeX that Oppi cannot draw shows as written.

### HTML in Markdown

Markdown draws these tags with the app's own styles: `<b>`, `<strong>`, `<i>`, `<em>`, `<u>`, `<ins>`, `<s>`, `<del>`, `<strike>`, `<code>`, `<kbd>`, `<mark>`, `<sub>`, `<sup>`, `<a href>`, `<br>`, and `<hr>`. Comments are hidden. Nothing runs or loads. Any other tag, a tag without its closing tag, and every attribute except `href` show as text or are ignored.

### Org files

The reader shows an Org file as a formatted document: headings with bullets, TODO states, priorities, tags, and Scheduled, Deadline, and Closed dates. An open deadline turns red once it has passed.

- Tap a heading to fold or unfold what is under it. Folding never changes the file.
- `[[file:…]]` links open relative to the document. A file link without a description, such as `[[file:laps.csv]]`, shows an image, audio, video, 3D model, table, or map file in place, as `![[laps.csv]]` does in Markdown; with a description it is a link. `[[*Heading]]`, `[[#custom-id]]`, and `[[id:…]]` scroll to a heading of the same file.

### Tasks

When a Markdown or Org file can be saved, its tasks work in place: tap a checkbox to check it, tap an Org heading's state to choose another (a done state adds a `CLOSED:` stamp), and tap a Scheduled or Deadline date to change it. Each tap saves at once.

### 3D models

The 3D viewer opens the formats iOS reads natively: USD (`.usdz`, `.usd`, `.usda`, `.usdc`) and Reality files (`.reality`) through RealityKit, and STL, OBJ, PLY, and Alembic (`.abc`) through Model I/O. glTF, FBX, 3MF, and other formats open as a file card.

- Every model opens centred and sized to fit the view, whatever its units. Drag to orbit, pinch to zoom, and drag with two fingers to pan. In a chat, tap **Interact** first so the chat keeps scrolling.
- A line at the top shows the model's size and triangle count, such as `79.7 × 48 × 57.3 assumed mm · 15,744 triangles`. STL, OBJ, PLY, and Alembic have no unit, so their numbers are read as millimetres, the STL convention; USD sizes are real.
- STL, OBJ, PLY, and Alembic draw in a neutral color: their materials and textures, and an OBJ's separate `.mtl` file, are not loaded. A `.usda` or `.usd` that references other files shows only what is in the file itself.
- A PLY point cloud (points without faces) draws each point as a small dot and counts points instead of triangles.
- A model's own animation, in USD or an Alembic transform, plays and loops by itself, with a pause button at the top. It stops while the model is scrolled away or the app is in the background.

### Books

An `.epub` file up to 100 MB opens as a book. Tap the middle of a page for **Table of Contents** and **Aa** (text size, theme, typeface, **Pages** or **Scrolling**). Oppi keeps your place on this device. Fixed-layout and DRM-protected books do not open.

## Diagrams, maps, and charts

- **Mermaid:** fenced `mermaid` blocks and `.mmd` files render flowchart, sequence, class, state, ER, gantt, pie, mindmap, timeline, xyChart, journey, quadrantChart, gitGraph, sankey, and kanban diagrams. Pie, xyChart, and quadrantChart draw as charts, so they read like the Vega-Lite charts below. In chat and notes a diagram stands at its full height with its text at reading size; one wider than the column scrolls sideways. Tap it to open it full screen, where it fits the width and zooms.
- **Maps:** `.geojson` and `.topojson` files and fenced `geojson` and `topojson` blocks open as a map, with **Source** for the JSON. `![[route.geojson]]` shows a map file in place. Features draw in their [simplestyle](https://github.com/mapbox/simplestyle-spec) properties (`stroke`, `fill`, `marker-color`, `marker-symbol`, `title`).
- **Vega-Lite:** a fenced `vega-lite` block draws a native chart. Its data is `data.url`, a CSV, TSV, or JSON file relative to the document, or inline `data.values`; a spec that names its data instead shows **Can't draw this chart**. Oppi draws the everyday charts itself: bars, lines, areas, points, pies, histograms, small multiples (`facet`, `repeat`), side-by-side views (`concat`), trend lines (`regression`, `loess`), error bars and bands, and stacked shares. Anything else Vega-Lite can describe (box plots, density curves, nested views, and the rest) draws through the official Vega engine built into the app, in the same colours and fonts, with a touch readout and legend chips. It runs on the device with no network access. A spec Vega-Lite rejects shows **Can't draw this chart** with the reason, data from the internet shows **Can't draw here**, and data over the device's budget shows **Too large to draw here**. **Send to agent** stages the reason as a comment for your next message.
  - Touch and hold a chart, then drag, to read values. On a chart of several series the readout shows the x value and every series shown there, each in its colour; otherwise it shows the spec's `tooltip` fields, or x and y. A histogram reads out its bin, such as "40–50 km: 7". In small multiples the readout stays in the panel under your finger. A tick marks each value you cross. Tap a pie's slice for its value and share. Tap a bar or point to highlight it. Tap a chart with nothing to highlight to open it full screen, where one finger scrubs (or brushes an `interval` selection) and two fingers pan and zoom.
  - A colour legend's chips toggle series: tap one to hide or show its series, and touch and hold one to show only it (again to show all). A hidden series keeps its chip, dimmed, and the axes keep their range. A spec that binds a point selection to its legend (`"bind": "legend"`) selects the series instead; `"legend": null` draws no legend.
  - Blocks in one message or document link automatically through shared column names. Scrubbing a chart moves the cursor of every chart with a column named like its x axis, marks the nearest table row, and puts a dot on the map's nearest point or route vertex (per-vertex values go in `properties.coordinateProperties`). Tapping a bar, point, slice, table row or map feature highlights its category (a lap, a sport) everywhere and dims the rest; tap it again, or tap empty space, to clear. Numbers and dates match the nearest value, text matches exactly. `![[laps.csv]]` shows a CSV or TSV file as a grid, and a ` ```csv ` block draws as one when it shares a column with a chart. Name a column the same in every block when it means the same thing, and differently when it doesn't. A chart's own selection params stay inside it. Charts the Vega engine draws don't link. `href` links in a spec are not interactive.
  - A note or long message shows its text at once, each chart and table holding its place, and reads their data ahead; while that takes a moment, one line counts them ("Drawing charts · 12 of 34").
  - In a Markdown or Org note a chart stands at its own height, up to about two screens. In chat a taller chart is cut off at a fade with **Open full screen**; its text is never shrunk to fit. A category keeps one colour in every chart of a message or note, from a palette of 14. A ` ```csv ` grid stands as tall as its rows, up to about 16, and lines numbers up on their decimal point. A swipe up or down on it moves the page, never the grid, which scrolls only sideways; a longer table has **All N rows**, which opens it full screen.
  - Each time a chart is shown it checks whether its data files changed and draws new rows if they did. A deleted file shows the missing-file card; one that cannot be reached keeps the chart already drawn.
- **Side by side:** in Markdown, a `::: {layout-ncol=2}` line, then blocks, then a `:::` line ([Pandoc's fenced div](https://pandoc.org/MANUAL.html#divs-and-spans) with [Quarto's](https://quarto.org/docs/authoring/figures.html#complex-layouts) `layout-ncol`) puts each block in one of two equal columns, row by row. A heading joins the block after it, and a `:::` div inside is one cell. Where a column would be narrower than 280 points, as on an iPhone, the blocks stack. Any other `:::` div shows its blocks plainly, without the `:::` lines. Org files have no layout.
- **Live data:** a chart's `data.url`, or an embedded table or map, can name a data source on your server instead of a file: `datasource:metrics/series.csv?range=7d` ([Data sources](extensions/data-sources.md); `oppi datasource list` names them with their params and columns). Tap **Load live data** to read a document's data sources; nothing is read before that. A Markdown note or file can declare `controls` in its YAML front matter (a range, a period, a picker), drawn as a bar over the page: changing one asks every data source again and redraws in place. In a note the blocks ask again while they are on screen, as their data ages; in a chat reply a block keeps what it first read unless it is marked live (`"usermeta": {"live": true}` in a chart's spec, `::: {.live}` around an embedded table or map). `::: {.stats}` around a table shows its rows as headline stats, and a chart can lead with one of those rows as its title (`usermeta.headline`). A data source that refuses, or one the server does not have, shows its reason in the block's place.
- **HTML:** an HTML file previews in a restricted web view with no app privileges.

**Comment on what you see.** In a full-screen Mermaid diagram or HTML preview, the pencil starts Visual Markup. **Pick Object** (flowchart and sequence diagrams) or **Pick Element** (HTML) selects a node, message, or element, and **Comment** stages a comment that names it for the agent. **Browse** leaves pick mode.

## Edit files

A text file opens in the reader, and **Edit** lets you type. Markdown, Org, code, JSON, and plain text up to 1 MiB are editable. Binaries and files that are symlinks stay read-only. A file opened from a chat edits in that session's worktree, and the editor shows which checkout it writes to.

The editor has syntax color, line numbers, Find and Replace (⌘F), and a key bar with Tab, arrows, Undo, Redo, and symbols. **Settings → Editor** sets indentation, wrapping, bracket closing, the key bar (**Customize Keys**), and **Keybindings** (Vim).

| Keys | Action |
|---|---|
| ⌘S | Save |
| ⌘L | Go to line |
| ⌘/ | Toggle comment |
| ⌘] and ⌘[ | Indent and outdent |
| ⌥⌘[ and ⌥⌘] | Move lines |
| ⌘D, ⇧⌘K | Duplicate line, delete line |
| ⌘B, ⌘I | Bold and italic in Markdown |

**Saving.** With **Auto-Save** off (the default), a file is written when you tap **Done** and confirm, or press ⌘S. With it on, the app saves one second after you stop typing. Either way, an on-device draft holds your edits until the server confirms the save. Bytes save as typed: line endings, Unicode form, and the trailing newline are not changed.

**Conflicts.** If the file changed on the server since you opened it, saving stops and your edits stay. **Review Changes** compares the two, **Use Disk Version** discards your edits, and **Replace Disk Version** writes your draft.

### What you can edit

A file edits the same way however you reached it: a link, a tool row, or the file browser. The server finds the real file and its owner:

1. Pi's own `SYSTEM.md`.
2. A Skill you own. Skills from a package are read-only.
3. The workspace checkout or worktree that contains the file.
4. Any other file in the server account's home folder ([Home files](#home-files)).

A file outside all four is read-only. A link followed from a sandbox session edits only files in that sandbox. An Agent's or a schedule's prompt opens in the same editor from its page.

### Home files

A text file in the server account's home folder, outside every workspace, is editable too. These limits stop a tapped link from opening a secret, or a file that runs code the next time something starts, for editing. Never editable:

- **Credentials:** folders such as `.ssh`, `.aws`, `.gnupg`, and `.kube`, and names such as `.env*` (not `.env.example`, `.env.sample`, or `.env.template`), `.netrc`, `.npmrc`, `auth.json`, `*.pem`, and `*.key` in any folder, and `secrets.*`, `*tokens.json`, and `credentials` files.
- **Oppi and Pi:** the server's data directory and `~/.pi`.
- **Files that run code:** shell startup files, programs on the `PATH` and their toolchains (`.local/bin`, `.cargo`, `node_modules`, `.venv`), tool settings that run commands (`.claude`, `.codex`, `.vscode`, `.config/git`), any `.git` folder, and any file with an execute bit.
- **`~/Library`,** except iCloud Drive.
- Files with a second hard link, and files that are symlinks.

The list cannot name every file some program runs. To make every home file read-only, run `oppi config set fileEditing.hostFiles false` and restart. The server logs every save with its path and device, never file contents.
