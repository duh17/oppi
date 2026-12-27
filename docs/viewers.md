# Viewers and the editor

Oppi opens files and tool output in native viewers: Markdown, code, diffs, terminal output, HTML, Org, tables, math, diagrams, maps, charts, PDFs, images, audio, video, 3D models, and EPUB books. Text files can be edited in place. Inline media in replies is covered in [Attachments](extensions/attachments.md).

## File links

A file or folder named in backticks is a link, in replies, in your own messages, and in Markdown files. On Pi Roam only one that is there is: anything else in backticks stays code. So are wiki links and Markdown links. Tap a link to open it; Back returns to the chat.

| Link | Opens |
|---|---|
| `` `src/app.ts` ``, `` `src/app.ts:12` ``, `` `docs/` ``, `` `~/notes/todo.md` `` | That file, at that line, or that folder. A name needs its extension, a folder its slash; `origin/main`, `@scope/name` and other code stay code |
| `[[path/to/file]]`, `[[path\|label]]` | Workspace file (without extension: exact match, then `.md`, then folder) |
| `[[Sources/App.swift#L12-L18]]` | File with those lines highlighted |
| `[label](notes.md#setup)` | Markdown or Org file at that heading |
| `[[~/notes/todo.md]]`, `[[/tmp/debug.log]]`, `file://` | File on the server's host |
| `![[image.png]]`, `![alt](clip.mp4)`, `![[laps.csv]]` | Inline [embed](extensions/attachments.md#markdown-embeds): image, audio, video, 3D model, table, or map |
| `![Simulator](stream:sim)`, `![[stream:sim]]` | Inline [live stream](live-streams.md#watch); `[Simulator](stream:sim)` links to it |

- **Path resolution:** Paths in backticks and wiki links resolve from the workspace root; a wiki link that starts with `./` or `../` resolves from the current file. In an opened Markdown or Org file, a Markdown link (`[label](notes.md)`) and a picture resolve from that file's folder, and also open what lies outside the workspace. Notes outside any workspace (host files) resolve relative paths from their own folder. A chart's `data.url` always resolves from the current file, so write sibling data files as `./data/x.csv` in both embeds and charts (`~/…` for files elsewhere).
- Multiple matches open a chooser; a worktree missing a file falls back to the main checkout. Unsupported file types (`.zip`, `.docx`) open a card with **Share**, **Save to Files**, and **Quick Look**.
- Turn on the [Mobile Output Guide](agents.md#what-an-agent-sees) to teach agents this.

### Who can read what

Reading a file is an owner action gated by device pairing:

- **Host workspaces** can read any path the server process can read, including `.env` files and keys.
- **Sandbox workspaces** stay confined to their VM mount.
- File search and `@` suggestions skip Git-ignored files, but direct links and browsing still open them.
- **Exports exclude credentials:** Image and PDF exports omit credential files (including through symlinks) and show **Credential file not included**. This covers the credentials under [Home files](#home-files), Oppi's keys/tokens/backups, Pi's `models.json`/`mcp.json`/`identity_ed25519*`, and Pi Roam's `~/.config/pi` secrets, data folders (`~/Library/Application Support/Pi`, `~/.local/share/pi`, `%LOCALAPPDATA%\Pi`) outside `scratch` and `uploads`, state folders (`~/Library/Logs/Pi`, `~/.local/state/pi`), and `.<name>.secrets-key-*` vault keys (repo `secrets.*`, `*tokens.json`, and `credentials` inside a checkout remain normal files).

### Size limits

| Content | Limit |
|---|---|
| Images, PDFs, 3D models | 50 MB |
| Plain text read whole | 100 MB |
| Formatted Markdown, Org, HTML, maps (> 1 MB); code (> 5 MB); CSV/TSV (> 50 MB) | Opens as plain text with **Format Anyway** / **Highlight Anyway** |
| Audio, video, **Share**, **Save to Files**, **Quick Look** | Streamed or downloaded, no cap |

## Reading

**Viewing Options** sets **Text Size** (85%–135%), Markdown **Spacing**, and code/terminal **Wrap Text** per content type on this device (**Reset View** resets). Customize bar buttons (**Edit**, **Find**, **Outline**, **Copy**, **Share**, source toggle, Previous/Next File) in **Settings → Editor → Reader Bar**. Touch and hold **Share** for PDF, image, or source file export.

- **Outline** lists Markdown and Org headings. **Find** (⌘F) searches text and code blocks (not tables, diagrams, or math).

### Tables

- Columns follow delimiter colons (`:---`, `:---:`, `---:`); all-number columns right-align.
- Tap a column header to sort by what the column holds: numbers, sizes (`1.2 MB`), durations (`4:59`, `1h 20m`, `250 ms`), dates (`2026-11-26`, `Nov 30`, `Dec 1, 2026`, `30.11.2026` in your locale's order, `yesterday`, `9:41 am`), percentages, versions in a version column (`1.10` after `1.9`), ticks and yes/no, and otherwise words A→Z. A cell that leads with a value (`83 (Dec 1)`) sorts by that value, and a header word settles a cell two kinds read (`Duration` makes `4:59` a lap, `Start time` a clock time). Largest or newest first for every kind but words, then reversed, then the table's own order; blanks last. A column of short unrelated values — a measure name per row — has no order to offer, so its header shows no arrow and does not sort. Works on Markdown, Org, CSV/TSV blocks, embedded `![[laps.csv]]`, query results, and `.csv` viewers.
- Chat tables over 20 rows show the first 20 with **Show N more rows** (sorting covers all rows). Touch and hold for **View Full Screen**, **Copy as Markdown**, and **Copy as TSV** (copies the current sort without editing the file).
- Full-screen `.csv` and `.tsv` viewers show all rows with virtualized scrolling, a frozen first column when scrolling horizontally, and a case-insensitive filter bar with matching row counts.

### Math

Markdown renders TeX math: inline `$…$` / `\(…\)`, and block `$$` / `\[ … \]`. `$` opens math only before a non-space (`$5 and $10` stays text; `\$` is literal). Supports `aligned`, `align`, `split`, `gather`, `cases`, `equation`, and matrices; unsupported TeX renders as written.

### HTML in Markdown

Inline styling tags render natively (`<b>`, `<strong>`, `<i>`, `<em>`, `<u>`, `<ins>`, `<s>`, `<del>`, `<strike>`, `<code>`, `<kbd>`, `<mark>`, `<sub>`, `<sup>`, `<a href>`, `<br>`, `<hr>`); `<ul>`, `<ol>` (with `start`) and `<li>` draw as bulleted or numbered lines, in prose and inside table cells. Comments are hidden. Nothing executes or loads; other tags and attributes are ignored or shown as text.

### Org files and tasks

Org files render formatted headings, TODO states, priorities, tags, and Scheduled/Deadline/Closed dates (overdue deadlines turn red). Tap a heading to fold locally. Bare `[[file:laps.csv]]` embeds supported files in place; `[[*Heading]]`, `[[#custom-id]]`, and `[[id:…]]` jump inside the file.

In editable Markdown and Org files, tapping checkboxes, Org TODO states (adds `CLOSED:` when done), or dates saves immediately.

### 3D models

Opens native iOS formats: USD (`.usdz`, `.usd`, `.usda`, `.usdc`) and `.reality` via RealityKit, and STL, OBJ, PLY, and Alembic (`.abc`) via Model I/O. Other formats (glTF, FBX, 3MF) open as file cards.

- Drag to orbit, pinch to zoom, two-finger drag to pan (tap **Interact** first in chat).
- Header shows dimensions and triangle/point count (STL/OBJ/PLY/Alembic assume mm; USD uses real units).
- STL, OBJ, PLY, and Alembic render in neutral color (external `.mtl` / textures and external `.usd` references are not loaded). USD and Alembic animations loop automatically with a pause button.

### Books

`.epub` files up to 100 MB open in the book reader with **Table of Contents**, **Aa** (size, theme, font, **Pages** or **Scrolling**), and saved reading position on this device. Fixed-layout and DRM books are not supported.

## Diagrams, maps, and charts

- **Mermaid:** ` ```mermaid ` blocks and `.mmd` files render flowchart, sequence, class, state, ER, gantt, pie, mindmap, timeline, xyChart, journey, quadrantChart, gitGraph, sankey, and kanban diagrams (`pie`, `xyChart`, and `quadrantChart` draw as interactive charts). Tap to open full screen.
- **Maps:** `.geojson`/`.topojson` files, fences, and `![[route.geojson]]` embeds render natively with [simplestyle](https://github.com/mapbox/simplestyle-spec) properties (`stroke`, `fill`, `marker-color`, `marker-symbol`, `title`). GPS tracks (`.gpx`, `.kml`, `.tcx`, `.fit`) open as maps too. A recorded activity (a track with timestamps) opens with its map on top and a page below: distance, moving time, average pace, elevation gain, heart rate, cadence and power; a chart over distance for pace, heart rate, elevation, cadence and power where the file has them; the device laps (FIT and TCX), with each lap's climb; and per-mile or per-kilometre splits, left out when the device laps already are those splits. A stop leaves a gap in the pace line, and so does walking during a run or ride (slower than twice its typical pace); a walk or hike keeps every moving pace. Tap a lap or split to highlight it on the map and charts; scrub a chart to follow it along the track. A workout recorded without GPS (treadmill, strength) shows the same page without a map, and a session with no distance charts over time. Units follow your region and measurement system (Settings → General → Language & Region): miles and feet, or kilometres and metres; a swim's pace is per 100 yd or 100 m. An embedded track shows a one-line summary on the map.
- **Vega-Lite charts:** ` ```vega-lite ` blocks draw natively for common specs (bars, lines, areas, points, pies, histograms, `facet`/`repeat`, `concat`, `regression`/`loess`, error bars/bands, stacked shares). Anything else Vega-Lite supports (box plots, density, nested views) renders offline via the bundled Vega engine in the app's theme with touch readouts and legend chips. Broken or over-budget specs show a card with **Send to agent** to stage the error as a review comment.
  - **Interaction:** Touch and drag to scrub values; tap legend chips to hide/show a series (hold to solo); tap a mark to highlight, or tap to open full screen for pan/zoom/interval brush.
  - **Automatic linking:** Native charts, tables (`![[laps.csv]]` or ` ```csv `), and maps in one message or note link automatically through shared column names (scrubbing syncs cursors; tapping highlights matching categories; per-vertex map values use `properties.coordinateProperties`). Engine-drawn charts do not link.
  - **Authoring rules (for agents):**
    - Load data via `data.url` (local CSV/TSV/JSON relative to the file, max 5 MB CSV / 2 MB JSON / 100,000 rows) or inline `data.values` (max 200 rows). Remote URLs and named datasets are refused.
    - Prefer the native subset: it fits mobile width, is 5–10× faster, and supports cross-block linking.
    - Put selection `params` on one layer (not a layer parent); give reversed-axis bars a baseline (`y2: {"datum": …}`); pass thresholds via `"scale": {"type": "threshold", …}`; let Oppi theme colors unless color carries meaning.
    - Set `height`, color `scale.domain`, and facet `sort` so charts don't jump while loading.
  - **Check before sending:** Run `oppi render <file>` (add `--width ipad` to test tablet layout; exit code `1` means a block is broken or a card). On a paired server, `oppi render` can also ask a connected app to render PNG previews (opt out in **Settings → Privacy & Security → Draw Previews for Agents**).
- **Columns:** Wrap blocks in `::: {layout-ncol=2}` … `:::` in Markdown to lay them out in two equal columns on wide screens (automatically stacks on narrow screens; Org ignores divs).
- **Live data:** Charts, tables, maps, and audio embeds can query server plugins via `datasource:<source>/<dataset>.<ext>` and declare interactive YAML `controls:`, `::: {.stats}` cards, and `usermeta.headline` titles. User documents wait for **Load live data**; chat replies read once unless marked live. See [Data sources](extensions/data-sources.md#in-a-document).
- **HTML:** Opens in a sandboxed web view with no app privileges, no persistent storage, and no direct internet access by default; loads files from its own folder, bundled libraries, and version-pinned assets cached on device from four allowlisted CDNs, with per-page **Allow Internet** in the **⋯** menu. One that an agent embeds with `![[page.html]]` runs right in the chat, without **Allow Internet**, and opens full screen or in the viewer (see [HTML pages](#html-pages)).

**Visual Markup:** In full-screen Mermaid or HTML previews, tap the pencil to pick a diagram node, message, or HTML element (**Pick Object** / **Pick Element**) and stage a targeted **Comment** for the agent.

### HTML pages

Every HTML page — workspace files, Git revisions, session files, host files outside a workspace, files a session touched, and HTML shown from tool rows with a file path, whether opened from a chat link, the file browser, a `![[page.html]]` embed, or a tool row — opens on a per-view sandboxed `oppi-view://` origin with no persistent storage, no app privileges, and **no direct internet access by default**: Oppi serves only the files in the HTML file's own folder, and never the server's credential files (keys, tokens, env files), dot files or dot folders, or a symlink that leads out of the folder. Relative sibling assets (CSS, ES modules, images, fonts, CSV/JSON/glTF files in the same folder or below) load normally. PDF and image exports render the page the same way, always with internet off, so sibling assets, allowlisted CDN libraries and three.js/WebGL scenes appear in exports too. The page's origin is its own and nothing shares it: `localStorage` and `sessionStorage` last while it is open, IndexedDB, the Cache API and cookies don't work, `history.pushState` keeps its state but not another path (use the hash), an SVG `use` can't draw from another file, and a page that sends itself messages must send them to `*`, not to `location.origin`. HTML without a file path has no folder, so it loads alone, and so does a page sitting directly in `/`, the home folder, or `~/Desktop`, `~/Documents`, `~/Downloads` or `~/Library` (a subfolder of those is fine), or opened from a server older than this feature. Bundled libraries and the CDN cache work either way.

**Live reload (for agents):** While an HTML page is open, Oppi reloads it automatically when the page's own HTML file changes. Reloads keep the same web view, the same `oppi-view://` address, and document scroll position — store state you want to keep across reloads (such as camera pose, game state, or toggles) in `sessionStorage`.

**Bundled three.js and allowlisted CDNs:** Write pages the way standard web examples do. Oppi bundles three.js r187 with `OrbitControls`, `GLTFLoader`, `BufferGeometryUtils` and `SkeletonUtils`, and serves it offline immediately for:

- bare imports: `three` and `three/addons/…`
- matching-version (`0.187.0` / `r187`) or unpinned `three` URLs on the allowlisted CDNs

For any other library — or a different exact version of `three` — Oppi routes four allowlisted CDNs through an on-device cache: **unpkg.com**, **cdn.jsdelivr.net**, **esm.sh**, and **cdnjs.cloudflare.com** (in ES module `import`s, import maps, `<script src>`, or `<link href>`).

- **Exact versions only:** URLs must pin an exact version (`x.y.z`, or cdnjs `r<N>`). Unpinned tags and ranges (`@latest`, `@0.160`, `^1.0.0`) are blocked (except unpinned `three`, which serves the bundled copy).
- **Offline after first use:** Oppi fetches pinned CDN files natively with no cookies, credentials, or page headers and stores them in an immutable on-device cache (100 MB cap). Cached assets work offline on every subsequent open.
- **Offline fallback notice:** If a page requests a different pinned version of a bundled library (such as `three@0.160.0`) while offline or after hitting the per-page download limit, Oppi falls back to the bundled r187 copy and displays a neutral, dismissible notice naming the version difference.

**Other network requests and Allow Internet:** All other remote `http(s)` scripts, stylesheets, fetches, and external navigations are blocked by default. Blocked requests show a dismissible on-page notice pointing to **··· > Allow Internet**. To give a page direct internet access, open the viewer's **⋯** menu and choose **Allow Internet**. Oppi asks for confirmation every time (never remembered); until you close the page, it reloads with internet access and can send any data from its folder to any website.

A page gets a few defaults its own CSS overrides: it follows the system's light or dark appearance unless it sets `color-scheme`, a page without a viewport tag gets `width=device-width`, and a `<canvas>` placed directly in `<body>` (as `document.body.appendChild(renderer.domElement)` does) fills the screen with no margin or scrolling and receives touches, so drag, pinch and tap reach the page's own handlers.

## Edit files

Tap **Edit** on any text file up to 1 MiB (Markdown, Org, code, JSON, plain text; binaries and symlinks are read-only). Files opened from a chat edit inside that session's worktree.

Configure indentation, wrapping, **Auto-Save**, key bar (**Customize Keys**), and Vim **Keybindings** in **Settings → Editor**.

| Keys | Action |
|---|---|
| ⌘S | Save |
| ⌘L | Go to line |
| ⌘/ | Toggle comment |
| ⌘] / ⌘[ | Indent / outdent |
| ⌥⌘[ / ⌥⌘] | Move lines |
| ⌘D / ⇧⌘K | Duplicate / delete line |
| ⌘B / ⌘I | Bold / italic in Markdown |

- **Saving:** With **Auto-Save** off (default), tap **Done** or press ⌘S. With it on, edits save 1 second after typing stops. On-device drafts survive until saved; line endings and trailing newlines are preserved byte-for-byte.
- **Not saved:** When a save doesn't go through, the page says why, and your text stays on this device. Tap the note to edit or review it. An empty text replaces a file only after you confirm.
- **Conflicts:** If the file changed on disk, choose **Review Changes**, **Use Disk Version**, or **Replace Disk Version**.

### What you can edit

Editing resolves the real file's owner in order: (1) Pi's `SYSTEM.md`, (2) user-owned Skills (package Skills are read-only), (3) the workspace checkout or worktree, (4) [Home files](#home-files). Everything else is read-only. Sandbox links edit only inside that sandbox.

### Home files

Text files in the server account's home folder outside workspaces are editable, except protected paths that hold secrets or execute code:

- **Credentials:** `.ssh`, `.aws`, `.gnupg`, `.kube`, `.env*` (except `.env.example`/`.sample`/`.template`), `.netrc`, `.npmrc`, `auth.json`, `*.pem`, `*.key`, private SSH keys (`id_ed25519`, `id_rsa`), `secrets.*`, `*tokens.json`, `credentials`.
- **Oppi, Pi, and Pi Roam:** Oppi's data directory, `~/.pi`, Pi Roam's `~/.config/pi` credential files (`models.json`, `mcp.json`, `identity_ed25519*`, including under `server/<name>`), Pi Roam's data folders (`~/Library/Application Support/Pi`, `~/.local/share/pi`, `%LOCALAPPDATA%\Pi`) outside `scratch` and `uploads`, its state folders (`~/Library/Logs/Pi`, `~/.local/state/pi`), and `.<name>.secrets-key-*` vault keys.
- **Executable / startup paths:** shell rc files, `PATH` bins and toolchains (`.local/bin`, `.cargo`, `node_modules`, `.venv`), tool configs (`.claude`, `.codex`, `.vscode`, `.config/git`), `.git` folders, executable files, `~/Library` (except iCloud Drive), symlinks, and multi-hard-link files.

To make all home files read-only: `oppi config set fileEditing.hostFiles false` and restart. Saves log path and device only, never contents.
