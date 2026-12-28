# Viewers and the editor

Oppi opens files and tool output natively: Markdown, Org, code, diffs, terminal output, HTML, tables, math, diagrams, maps, charts, PDF, images, audio, video, 3D models and EPUB.

## Open a file

A file or folder named in backticks (`src/app.ts:12`, `docs/`) is a link, as are Markdown and wiki links. On Pi Roam, only existing paths become links, and [rules apply](../pi-extensions/oppi-roam/docs/reference.md#paths-in-messages) to files outside the chat's folder. `![[image.png]]` and `![alt](clip.mp4)` show a file in place. Types Oppi can't show open a card with **Share**, **Save to Files** and **Quick Look**.

| Content | Limit |
| --- | --- |
| Images, PDF, 3D models | 50 MB |
| EPUB | 100 MB; no DRM or fixed layout |
| Plain text | 100 MB |
| Large Markdown, Org, HTML, maps, code, CSV | Plain text with **Format Anyway** |

Exports leave out files with credentials.

## Reading

**Viewing Options** sets text size, spacing and wrapping; **Outline** and **Find** (⌘F) navigate. Touch and hold **Share** to export a PDF or image.

- **Tables:** tap a header to sort by numbers, sizes, dates or words. Full-screen CSV and TSV have a filter.
- **Math:** TeX, inline `$…$` and block `$$…$$`.
- **Org:** headings fold, and TODO states and dates show. In editable Markdown and Org files, tapping a checkbox, TODO state or date saves right away.
- **3D:** USD, `.reality`, STL, OBJ, PLY and Alembic; drag to orbit.

## Diagrams, maps and charts

- **Mermaid** blocks and `.mmd` files.
- **Maps:** GeoJSON and TopoJSON; GPX, KML, TCX and FIT tracks, with distance, pace, heart rate, laps and splits where recorded.
- **Vega-Lite:** common specs draw natively; others use the bundled Vega engine. Data comes from `data.values` (200 rows) or a local `data.url` file (CSV 5 MB, JSON 2 MB, 100,000 rows); remote URLs are refused. Charts, tables and maps in one message link through shared column names.
- **Columns:** `::: {layout-ncol=2}` … `:::` puts blocks side by side on wide screens.

## HTML pages

An HTML page runs in its own sandbox, with no app privileges, no lasting storage and **no internet by default**. It can only read files in its folder, never credential or dot files. It can use the bundled three.js and pinned exact versions from unpkg.com, cdn.jsdelivr.net, esm.sh and cdnjs.cloudflare.com, cached on the device.

**⋯ → Allow Internet** asks each time. Until you close the page, it can send any data from its folder to any website.

An open page reloads when its file changes; keep state in `sessionStorage`. In full-screen Mermaid or HTML, tap the pencil to pick an element to comment on.

## Edit files

Tap **Edit** on a text file up to 1 MiB (1 MB on Pi Roam). **Settings → Editor** sets indentation, wrapping, **Auto-Save** (off by default), the key bar and Vim bindings.

| Keys | Action |
| --- | --- |
| ⌘S | Save |
| ⌘L | Go to line |
| ⌘/ | Comment |
| ⌘] / ⌘[ | Indent / outdent |
| ⌥⌘[ / ⌥⌘] | Move lines |
| ⌘D / ⇧⌘K | Duplicate / delete line |
| ⌘B / ⌘I | Bold / italic |

Unsaved text stays on the device until saved. If the file changed on disk, you choose **Review Changes**, **Use Disk Version** or **Replace Disk Version**. Replacing a file with empty text asks you to confirm. See what can be changed [on Pi Roam](../pi-extensions/oppi-roam/docs/reference.md#changing-files).
