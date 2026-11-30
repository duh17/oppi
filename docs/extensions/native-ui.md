# Native UI

Reference for how Oppi turns extension UI into native iPhone and iPad UI. There are three kinds:

| Kind | Defined by | Shows as |
|---|---|---|
| [Prompts](#prompts) | `ctx.ui.ask()`, `select()`, `confirm()`, `input()`, `editor()` | Cards and sheets the user answers |
| [Widgets](#widgets-version-1) | `ctx.ui.setWidget()` with `renderNative()` | A pill by the composer with a display-only drawer |
| [Panels](#panels-version-2) | `surface()` in a [plugin](plugins.md) | A pill, a drawer with buttons, and a pane on iPad |

Native UI needs explicit structure. Oppi never infers it from terminal output, and extensions cannot ship native views: every surface is data the app renders.

## Prompts

| Request | Shows as |
|---|---|
| `ask` | An Ask card above the composer, full screen when expanded |
| `select`, `confirm`, `input` | A prompt card |
| `confirm` with `url` | A card that shows the host and the whole address, with one **Open in Browser** action |
| `editor` | An editor sheet |

`ask` is Oppi-defined, because Pi's dialog API has no multi-question or multi-select form. It takes `questions`, each with `options`, `multiSelect`, and `allowCustom`. A question can carry `context` and an option `detail`, both optional Markdown: the card shows the context under the question, and an option's detail opens in the reader. The reference package [`server/plugins/ask`](https://github.com/duh17/oppi/tree/main/server/plugins/ask) uses `ctx.ui.ask()` when it exists and falls back to `ctx.ui.custom()`, `select()`, and `input()` in plain Pi.

Rules:

- The server owns timeout and cancellation. A client never invents an answer when a countdown ends.
- The first answer wins. When another device answers, the prompt closes everywhere.
- Leaving a session does not cancel its prompt. Pending prompts show again after a reconnect, in server order.
- A prompt carries no native surface.

## Widgets (version 1)

A widget that works in terminal Pi and in Oppi:

```ts
ctx.ui.setWidget("review", () => ({
  render: () => ["Review running", "3 findings"],
  renderNative: () => ({
    version: 1,
    id: "widget:review",
    source: "widget",
    presentation: { style: "surfacePanel", title: "Review running", subtitle: "3 findings" },
    blocks: [
      {
        type: "activityList",
        id: "findings",
        rows: [{ id: "finding-1", title: "Fix retry state", subtitle: "High confidence", state: "warning" }],
      },
      { type: "markdown", id: "summary", markdown: "**Summary:** Review is still running." },
    ],
    fallback: { lines: ["Review running", "3 findings"] },
  }),
}));
```

`renderNative()` returns a plain object; the extension imports nothing from Oppi. The server validates every surface and drops one that is malformed or over a [limit](#limits). When `renderNative()` is absent or throws, Oppi shows `fallback`, then a cleaned-up snapshot of `render(width)`.

```ts
interface ExtensionUINativeSurface {
  version: 1;
  id: string;                     // stable while shown; a new surface with the same id replaces it
  source: "widget";
  presentation: {
    style: "surfacePanel";
    title?: string;
    subtitle?: string;
    icon?: string;                // pane glyph; see Panel panes
    size?: "narrow" | "regular" | "wide";
  };
  blocks: ExtensionUINativeBlock[];
  fallback?: { text?: string; lines?: string[] };
}

type ExtensionUINativeBlock = { id?: string; accessibility?: { label?: string; value?: string; hint?: string } } & (
  | { type: "text"; spans: ExtensionUITextSpan[] }
  | { type: "markdown"; markdown: string }
  | { type: "section"; title?: string; subtitle?: string; blocks: ExtensionUINativeBlock[] }
  | { type: "activityList"; rows: ExtensionUIActivityRow[] }
  | { type: "progress"; label?: string; value?: number; indeterminate?: boolean }
  | { type: "terminal"; lines?: ExtensionUITextSpan[][]; text?: string }
  | { type: "code"; language?: string; text: string }
  | { type: "divider" }
  | { type: "spacer"; size?: "small" | "medium" | "large" }
  | { type: "table"; columns: string[]; rows: (string | number | null)[][]; truncated?: boolean }
  | { type: "chart"; kind: "bar" | "line" | "pie"; title?: string; labels: string[];
      series: Array<{ name?: string; values: number[] }>; truncated?: boolean }
);

interface ExtensionUITextSpan {
  text: string;
  role?: "primary" | "secondary" | "muted" | "accent" | "success" | "warning" | "danger" | "code";
  traits?: Array<"bold" | "italic" | "monospaced" | "strikethrough" | "underline">;
  link?: string;                  // a real URL, not [[wiki]] grammar
}

interface ExtensionUIActivityRow {
  id: string;
  title: string;
  subtitle?: string;
  detail?: string;
  state?: "queued" | "running" | "success" | "warning" | "error" | "inactive";
  progress?: number;              // 0 to 1: the fraction of the row's task that is complete
  since?: number;                 // epoch ms when the current state began; the client counts up
  link?: string;                  // such as oppi://session/<id>
  children?: ExtensionUIActivityRow[];
  blocks?: ExtensionUINativeBlock[];   // makes the row a disclosure row
}
```

- Roles and states are semantic. The app maps them to the theme, and color is never the only signal.
- A row whose `link` opens a session also gets that session's menu (Open, Copy Branch, Copy Session ID, Stop) on touch and hold.
- A `terminal` block's `text` is output as a program wrote it, with colors and carriage returns. It is a snapshot, not a stream: send the output's tail on each update. For live command output, put the tail in an activity row's `blocks`, so the client renders only output someone opened.
- `markdown` blocks follow the chat's link rules, wiki links included.

### Limits

The server drops a surface over a limit, except tables and charts, which it clips and marks `truncated: true`.

| Limit | Value |
|---|---|
| Surface size | 64 KB |
| Blocks | 80; nesting depth 6 |
| Text | 32 KB across the surface; 320 spans |
| Terminal lines | 160 |
| Activity rows | 160 |
| Table | 32 columns, 200 rows, 200 characters per cell |
| Chart | 48 labels, 8 series |
| Working indicator | 24 frames of up to 16 characters; interval 80 ms to 60 s |
| Working message and status text | 160 characters |

### Placement and lifetime

- `aboveEditor` (the default) puts the widget's pill in a strip above the composer; `belowEditor` in a strip below it. Tapping a pill opens its drawer. The drawer's header opens the whole widget: full screen on iPhone, in a [panel pane](#panel-panes) on a wide window.
- The pill's label is `presentation.title` and `subtitle`, then a `setStatus` value with the same key, then the widget key.
- `setWidget(key, undefined)` clears the widget. Calling `tui.requestRender()` sends a new snapshot, at most one per widget every 250 ms; the newest wins.
- A widget belongs to its session. It survives turn ends and reconnects, and clears when the session ends.

### Notifications and the working row

- `notify()` shows a temporary chip above the composer. It closes by itself after 6 to 12 seconds and is not shown again after a reconnect.
- `setEditorText()` and `pasteToEditor()` hand text to the composer once.
- `setWorkingIndicator({ frames, intervalMs })` animates custom frames in the timeline's working row. `frames: []` hides the glyph; `undefined` restores the default. `setWorkingMessage()` sets its text.

## Panels (version 2)

A [plugin](plugins.md) can publish a panel: a pill, and a drawer of sections with actions. Define it with `surface()` from `oppi/v1`. A section is a `blocks` section, whose `body` is a tree of the [nodes](#nodes) below, or one of the closed composites (`statusCard`, `checklist`, `dataTable`, `actionBar`). The server rejects a surface that breaks a rule; it never repairs one.

A panel stays until the plugin ends it or the session ends. A server restart ends every panel; the ones an extension lists in `surfaces` are drawn again when their chat attaches.

### A panel plugin

For a new plugin, write a [chat view](plugins.md#chat-views) instead: a page of rows by the composer that the server draws from the plugin's saved state, with nothing to publish or restore. [`example-board`](https://github.com/duh17/oppi/blob/main/server/plugins/example-board/server.ts) and [`example-shelf`](https://github.com/duh17/oppi/blob/main/server/plugins/example-shelf/server.ts) are chat views. Panels remain for the built-ins that publish them.

How the parts of a panel fit:

- **The plugin.** `server.ts` ends with `export default definePlugin({ extension })`, where the extension (`defineExtension`) holds the tool that publishes the panel and lists the panel in `surfaces`.
- **One panel object for every chat.** Create it once, at module level. Oppi keeps what it shows, and the state a tap's handler receives, separately for each chat.
- **`surface()` fields:** `id` (unique among the session's surfaces), `title`, `actions` (every action id a node can send, with its `title`, `role`, and optional `pending` words), `view(state)` returning `{ header, pill?, sections }`, and optional `load`, `placement`, `panel`, `lifecycle`, `empty`, and `fallback`.
- **Publishing:** `oppiHost().surfaces(api.env)` returns the chat's surface loop, or `undefined` when the chat has no live session. Pass it as `{ surfaces }`.
- **State lives in a document.** `load(conversation, context)` reads the panel's state and returns `undefined` when there is nothing to show. `panel.sync(ctx, context)` calls `load` and publishes the result, or ends the panel. Without a `load`, call `panel.publish(ctx, state)`.
- **Actions.** `panel.action(id, handler)` runs when someone taps a node whose `action.id` is `id`; the node's `action.values` arrive as `values`. A tap runs outside any tool call, so the handler commits through `conversation.commit(...)`, not a captured tool `api`. A handler can also return a replacement surface, a `{ patch }`, or an `{ error: { compositeId, message } }`.
- **After a restart.** List the panel in `defineExtension({ surfaces: [panel] })`, and Oppi calls `panel.sync` each time a chat attaches. A listed panel needs a `load`.
- **Ending it:** `panel.end(ctx)`, or `load` returning `undefined`.

### Nodes

`oppi/v1` has one builder per node kind, with the same name. Every node can take an `id` (stable, unique across the surface) and `accessibility`. A node with an `action` must have an `id`.

| `type` | Fields | Notes |
|---|---|---|
| `row` | `children`, `spacing?`, `align?`, `selected?`, `disabled?`, `action?`, `link?` | Children side by side. `align`: `leading`, `center`, `trailing`, `spread`. |
| `stack` | `children`, `spacing?`, `disabled?`, `action?`, `link?` | Children one above another |
| `group` | `title`, `children`, `collapsed?` | A titled region the reader can fold |
| `text` | `text`, `style?`, `tone?`, `selected?`, `disabled?`, `action?` | `style`: `body`, `headline`, `caption`, `mono` |
| `markdown` | `markdown` | |
| `badge` | `text`, `tone?`, `icon?`, `selected?`, `disabled?`, `action?` | A short status word |
| `icon` | `name`, `tone?` | An SF Symbol from the server's allow-list, or `working` for Oppi's working icon |
| `elapsed` | `since`, `format?`, `style?`, `tone?` | A count the client advances once a second. `format`: `clock` (`5:07`) or `short` (`5m`). |
| `progress` | `value?`, `kind?`, `label?`, `tone?` | `value` is 0–1; without it, indeterminate. `kind`: `bar`, `ring`. |
| `keyValue` | `pairs` | Up to 24 `{ key, value, tone? }` |
| `table` | `columns`, `rows`, `truncated?` | A row is `{ id?, cells, actions? }` |
| `chart` | `kind`, `labels`, `series`, `title?`, `truncated?` | `kind`: `bar`, `line`, `pie` |
| `code` | `text`, `language?`, `wrap?` | |
| `divider`, `spacer` | `size?` on `spacer` | |
| `button` | `id`, `title`, `action`, `role?`, `icon?`, `selected?`, `disabled?` | `role`: `primary`, `secondary`, `destructive` |
| `toggle` | `id`, `title`, `value`, `action`, `disabled?` | A tap sends the new value as `values.value` |
| `menu` | `id`, `items`, `title?`, `icon?`, `disabled?` | An item is `{ id?, title, role?, action }` |
| `tiles` | `items` | [Tiles](#tiles) |

- `tone` is `neutral`, `accent`, `success`, `warning`, or `danger`.
- A `link` on a row or stack opens a URL in place of an `action`: an `oppi://` link, a web page, or an internal URL of the session such as `proc://bash-3`. A row that links to a session also offers that session's menu.
- A field a node kind does not take makes the surface invalid.
- Limits: a body is at most 5 nodes deep, a layout node holds 1 to 12 children, a surface holds at most 300 nodes, and node text is at most 500 characters.
- A pill holds only `text`, `badge`, `icon`, `elapsed`, and `progress` nodes, with no actions. Use `headline` for its title and `caption` for secondary words. The pill's `tap` is `"drawer"` (the default) or an action.

### Tiles

A `tiles` node shows places the way the Pinned screen shows pins: a file's first page, a folder's first items, a session.

```ts
tiles({
  id: "files",
  items: [
    { id: "report", link: "oppi://file?session=<session id>&path=out/report.pdf" },
    { id: "review", link: "oppi://session/<session id>", title: "Review", subtitle: "Subagent" },
  ],
});
```

- `items` holds 1 to 12 tiles, each `{ id, link, title?, subtitle? }`. `title` and `subtitle` take at most 200 characters.
- `link` is an `oppi://` [pane link](../deeplinks.md#pane-links) to a place a pin can name: a session, thread, session list, file, folder, panel, or web page. The server refuses a Git link, a path that leaves its folder, a host file outside `~/`, and a link to another server.
- In a panel pane, a tap opens the place in that pane, with **Back** to the tiles. A tile whose place is gone reads **Not found**.

## Panel panes

On a wide window, any widget or panel can open in a pane beside its chat, at full height. It opens from the drawer header's button, from **Open in Pane** in the pill's menu, or from a link: `oppi://panel?session=<session id>&id=<surface id>` (`widget:<key>` for a widget).

Two optional hints change the pane. On a panel they go in `panel`; on a widget, in `presentation`.

| Field | Meaning | Default |
|---|---|---|
| `icon` | An SF Symbol from the server's allow-list | A generic glyph |
| `size` | The pane's first width: `narrow` (320 pt), `regular` (400 pt), or `wide` (560 pt) | `regular` |

On a panel, `placement: { kind: "panel" }` makes the pill open the pane directly, with no drawer, for content that does not fit a drawer.

## Mapping from Pi APIs

| Pi API | In Oppi |
|---|---|
| `ctx.ui.select()`, `ctx.ui.confirm()`, `ctx.ui.input()` | A prompt card |
| `ctx.ui.editor()` | An editor sheet |
| `ctx.ui.notify()` | A chip above the composer |
| `ctx.ui.setStatus()` | A status pill |
| `ctx.ui.setWidget()` | A pill and drawer: native blocks with `renderNative()`, otherwise the text fallback |
| `ctx.ui.setTitle()` | The surface's heading |
| `ctx.ui.setWorkingMessage()`, `ctx.ui.setWorkingVisible()`, `ctx.ui.setWorkingIndicator()` | The timeline's working row |
| `ctx.ui.setHiddenThinkingLabel()` | The thinking row's label |
| `ctx.ui.setEditorText()`, `ctx.ui.pasteToEditor()` | Text handed to the composer |
| `ctx.ui.getEditorText()` | Returns an empty string |
| `ctx.ui.setToolsExpanded()`, `ctx.ui.getToolsExpanded()` | Expands or collapses tool rows; reads that state |
| `ctx.ui.theme` | A text-preserving theme for `render()` snapshots |
| `ctx.ui.custom()` | Not shown; resolves `undefined` |
| `ctx.ui.onTerminalInput()`, `ctx.ui.setFooter()`, `ctx.ui.setHeader()`, `ctx.ui.addAutocompleteProvider()` | Ignored |
| `ctx.ui.setEditorComponent()`, `ctx.ui.getEditorComponent()` | The factory is kept and returned, never drawn |
| `ctx.ui.getAllThemes()`, `ctx.ui.getTheme()`, `ctx.ui.setTheme()` | Empty list, `undefined`, unsupported |
| `renderCall`, `renderResult`, `registerMessageRenderer()` | Not run. See [Tool output](index.md#tool-output). |

When you port a TUI component, map `Text` and `Markdown` to `text` and `markdown` blocks, `Box` and `Container` to `section`, loaders to `progress`, tabular results to `table`, and ANSI or box drawing to `terminal`. Replace `SelectList`, `Input`, and `Editor` with `ctx.ui.select()`, `input()`, and `editor()`.

`renderNative` receives `{ target: "oppi-native-v1", capabilities: string[], locale?: string }`.

[Oppi Mirror](../oppi-mirror.md#what-works-from-oppi) sessions show the same prompts and status; the terminal keeps custom components.

## Fallback

The server sends each client the shape it can draw. An older client gets a simpler projection of a surface, down to its `fallback` text, so always provide `fallback`. An extension does not need to check client capabilities.
