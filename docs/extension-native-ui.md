# Extension native UI contract

API reference for how Oppi turns Pi extension UI into native Apple UI. Use it to keep a terminal-first Pi extension usable in Oppi, and to give an extension native cards, sheets, rows, and display surfaces without writing Swift. For packaging, tool output, and mobile do's and don'ts, see [Oppi extension behavior](extensions.md).

Most of this page is version 1 of the contract. [Composable surfaces](#composable-surfaces-version-2) are version 2.

**Core rule:** native UI needs explicit semantics. An extension always provides terminal output through `render(width): string[]`, which Oppi shows as a styled terminal fallback. To get native UI, the extension returns a serializable native surface from `renderNative()`. Oppi never infers native behavior from terminal art.

**Non-goals:** Oppi is not a terminal emulator and does not reproduce ANSI or box drawing pixel for pixel. Extensions cannot ship native views or extension-specific native UI. This contract does not replace Pi TUI in terminal mode.

## Example

A widget that works in terminal Pi and Oppi:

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

`renderNative()` returns a plain object; extensions import nothing from Oppi. The server validates every surface and drops one that is malformed or over a limit. If `renderNative()` is absent or throws, Oppi uses `fallback`, then a sanitized terminal snapshot.

## Surface model

```ts
export interface ExtensionUINativeSurface {
  version: 1;
  id: string;
  source: "widget";
  presentation: ExtensionUINativePresentation;
  blocks: ExtensionUINativeBlock[];
  fallback?: ExtensionUINativeFallback;
}

export interface ExtensionUINativePresentation {
  style: "surfacePanel";
  title?: string;
  subtitle?: string;
  icon?: string; // pane glyph; see Panel panes
  size?: "narrow" | "regular" | "wide"; // pane width; see Panel panes
}

export interface ExtensionUINativeFallback {
  text?: string;
  lines?: string[];
}
```

Native surfaces are display-only widget snapshots with no actions. Placement is not part of the surface: `extension_ui_notification.widgetPlacement` controls where the widget appears. Every surface produced from an opaque TUI component should include `fallback`. Clients use it when a block is unsupported, native rendering fails, or the platform prefers terminal-compatible display.

### Blocks

```ts
export interface ExtensionUIAccessibility {
  label?: string;
  value?: string;
  hint?: string;
}

export interface ExtensionUIBlockBase {
  id?: string;
  accessibility?: ExtensionUIAccessibility;
}

export type ExtensionUINativeBlock = ExtensionUIBlockBase &
  (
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
    | {
        type: "chart";
        kind: "bar" | "line" | "pie";
        title?: string;
        labels: string[];
        series: Array<{ name?: string; values: number[] }>;
        truncated?: boolean;
      }
  );
```

Accessibility metadata is optional. Clients derive labels from visible text and use `accessibility` to clarify glyph-only controls, progress rows, and terminal snapshots. Color is never the only state signal.

On iOS, blocks use the chat timeline's renderers: `markdown` uses the chat Markdown view, `code` the highlighted code block (`language` drives highlighting), `terminal` and widget lines unwrapped horizontally scrolling monospaced text, `table` the delimited-table grid, and `chart` the Core Graphics bar, line, and pie renderers.

### Text spans

```ts
export interface ExtensionUITextSpan {
  text: string;
  role?: "primary" | "secondary" | "muted" | "accent" | "success" | "warning" | "danger" | "code";
  traits?: Array<"bold" | "italic" | "monospaced" | "strikethrough" | "underline">;
  link?: string;
}
```

Roles are semantic; the Apple client maps them to the active Oppi theme. Do not depend on raw colors.

### Activity lists

```ts
export interface ExtensionUIActivityRow {
  id: string;
  title: string;
  subtitle?: string;
  detail?: string;
  state?: "queued" | "running" | "success" | "warning" | "error" | "inactive";
  progress?: number;
  since?: number;
  link?: string;
  children?: ExtensionUIActivityRow[];
  blocks?: ExtensionUINativeBlock[];
}
```

Use activity lists for persistent task state: running jobs, queued work, substeps, and recent results.

iOS draws each row as a list row: the state symbol, the `title` on one line, the `subtitle` under it, the `detail` on a quieter line, and a thin bar for `progress`. The title is cut in the middle when it is too long. The subtitle is one line, or two on a `warning` or `error` row. To group rows, put each `activityList` in a `section`: the section's `title` is the group's header, and the section draws no box of its own.

| State | Meaning | Treatment |
| --- | --- | --- |
| `queued` | Waiting to start | Muted or pending |
| `running` | Active work or stopping | Oppi's static working icon, a blue circle with a play arrow |
| `success` | Ready or completed | Green |
| `warning` | Completed with caveat | Orange, warning |
| `error` | Failed | Red |
| `inactive` | Stopped, dismissed, or no longer active | Muted |

- `since` is the time, in epoch milliseconds, when the row's current state began. The client shows the time since then and updates it itself, so a running row needs no new snapshot to stay current. Send it only while that time is useful, for example while the row runs or waits. The server drops a surface whose `since` is negative or not a finite number.
- `progress` is the fraction of the row's task that is complete, from 0 to 1. Do not use it for other quantities.
- `link` is a row navigation target such as `oppi://session/<id>` and routes through app-level link handling. A row that links to a session also gets that session's menu (Open, Copy Branch, Copy Session ID, Stop) on touch and hold, secondary click, and as accessibility actions. While a `running` row's session is busy, the client can show that session's newest tool or text line in place of the `subtitle`.
- `blocks` makes the row a disclosure row: tapping shows or hides those blocks under it. They are ordinary blocks (Markdown with links, terminal output, code, progress, nested activity lists) and count against the surface limits one nesting level below the list. If the row also has a `link`, the link gets its own trailing button. Clients build disclosure content only while shown, and keep a row open across snapshots while its `id` is stable.
- Keep the model generic; do not encode extension-specific concepts.

### Terminal output

A `terminal` block carries styled `lines` or raw `text`. `text` is output as a program wrote it: SGR colors, carriage returns, and cursor motion. iOS resolves it with the same terminal engine as bash tool output, with terminal effects disabled, so progress bars redraw in place and escapes never show as text. A client without that engine shows the plain projection: escapes stripped, and only the text after each line's last carriage return.

`text` is a bounded snapshot, not a stream. Send the output tail on each widget update. For live command output, use one activity row per command with its tail in `blocks`, so the client renders only output someone opened:

```ts
{
  type: "activityList",
  rows: [{
    id: "bash-3",
    title: "bash-3",
    subtitle: "npm test",
    state: "running",
    blocks: [{ type: "terminal", id: "output:bash-3", text: tail }],
  }],
}
```

### Links

`span.link` and `activityRow.link` are real URLs and do not accept `[[wiki]]` grammar. `markdown` blocks follow the chat link policy: wiki links rewrite to resource-reference URLs and then open through the chat handlers. Links are untrusted content and go through normal platform URL handling.

### Limits

The server drops a surface that is malformed or over a limit, except tables and charts, which it clips and marks `truncated: true`. Clients show a truncation notice. Move large content to uploads or file paths rather than inline JSON.

| Limit | Value |
| --- | --- |
| Surface size | 64 KB |
| Blocks | 80; nesting depth 6 |
| Text | 32 KB across the surface; 320 spans |
| Terminal lines | 160 |
| Activity rows | 160 |
| Table | 32 columns, 200 rows, 200 characters per cell |
| Chart | 48 labels, 8 series |
| Working indicator | 24 frames of up to 16 characters; interval 80 ms to 60 s |
| Working message and status text | 160 characters |

## Blocking prompts

Blocking prompts are not native-surface blocks. They stay Pi-shaped in `extension_ui_request` and map to native iOS presentations:

| Request | Presentation |
| --- | --- |
| `ask` | AskCard inline, full-screen when expanded |
| `select`, `confirm`, `input` | Inline AskCard-style prompt card |
| `confirm` with `url` | Inline AskCard showing the host and the whole address, one **Open in Browser** action |
| `editor` | Native editor sheet |

`ask` is Oppi-defined, because Pi's standard dialog API has no portable multi-select or multi-question form; it adds `questions`, `options`, `multiSelect`, and `allowCustom`. A question may carry `context` and an option `detail`, both optional Markdown: the card shows the context under the question, and an option with a detail opens it in the reader, where the person can page between options and choose one. Images, file and HTML links, diffs, and video in either render as they do in chat; the answer format is the same. The reference package `server/plugins/ask` uses `ctx.ui.ask()` when available and falls back to `ctx.ui.custom()`, `select()`, and `input()` in plain Pi.

A question an MCP server asks during a tool call ([Questions from MCP servers](server-configuration.md#questions-from-mcp-servers)) is an `ask` request too, with `extensionScopeId` `mcp:<server>` and a `timeout`: one question per field of the server's form, the server's own words escaped as plain text, and the server named in the first question's `context`. Clients draw it like any `ask`.

A server that asks you to open a page (MCP URL mode, `oppi.elicitation` `form-and-links`) sends `confirm` with an optional `url` instead, and the server's message as `message`. A client that draws a `url`:

- shows the host on its own, large, and the whole address under it, so the person can see where the link goes; it warns when the host is Punycode (`xn--`) or outside ASCII, both of which can pass for another site;
- offers one **Open in Browser** action (the confirm value) and no Cancel: Ignore declines;
- opens the address in a browser it cannot read — `SFSafariViewController` on iOS, the default browser on the Mac — and nothing is fetched before the tap;
- answers `confirmed` once it opened the page: that means the person consented, not that the sign-in behind it worked. A client without `url` support falls back to the plain Confirm and Cancel card.

Responses return through `extension_ui_response`:

```ts
export type ExtensionUIResponse = {
  type: "extension_ui_response";
  id: string;
  value?: string;
  confirmed?: boolean;
  cancelled?: boolean;
};
```

Lifecycle:

1. The server emits an `extension_ui_request` with a stable `id`.
2. The client shows one active blocking surface for the focused session.
3. The user acts and the client sends `extension_ui_response`.
4. The server resolves the extension promise and broadcasts `extension_ui_settled`.
5. All clients dismiss the surface with that `id`.

Rules:

- The server is authoritative for timeout and cancellation. Clients can show a countdown from `timeoutAt` but must not invent a successful response when it expires locally, or auto-submit.
- If another device answers first, `extension_ui_settled` dismisses the request everywhere. Late responses for settled IDs are ignored.
- Leaving a session does not cancel a request; it stays pending for that session and returns when the user does.
- Pending requests replay after reconnect until settled. With several pending in one session, clients present them in server order.
- Do not attach native surfaces to `ask`, `select`, `confirm`, `input`, or `editor`.

## Widgets

Persistent surfaces come from `setWidget(component)` when the component provides `renderNative()`.

- A surface `id` is stable while displayed, and a new surface with the same `id` replaces the previous snapshot. Widget IDs derive from the widget key, such as `widget:<widgetKey>`. Clients can keep local state such as expanded rows across replacements while block IDs stay stable.
- `setWidget(key, undefined)` or an empty normalized widget clears that surface. Component widgets update by replacing snapshots after `tui.requestRender()`.
- The managed bridge sends at most one snapshot per widget key every 250 ms. `requestRender()` and repeated `setWidget(key, ...)` share that limit and the newest content wins. A new key sends at once and a clear is never delayed, so extensions need no render timer.
- A full-screen reader opened from a surface follows replacements for the same `id` and keeps the last snapshot after the widget is cleared.
- Surfaces survive turn boundaries and agent stops unless cleared, are scoped to the session, and clear on session end, session deletion, or runtime disposal. Reconnecting clients receive persistent surfaces again.

### Placement

`aboveEditor` (or no placement) renders in a strip above the composer, and `belowEditor` in a separate strip below it. A widget never moves to the other strip.

```text
aboveEditor strip
[ Agents · 1 running ] [ Tools · 2 active ] [ Git · +3.5k -118 ]

composer

belowEditor strip
[ Fleet · 2 sessions ] [ Queue · 1 follow-up ]
```

- A collapsed strip is one row of pills that scrolls horizontally; empty strips are hidden. One pill is one widget or one standalone status entry. The pill label comes from, in order: native `presentation.title` and `subtitle`, an attached `setStatus` value, the `widgetKey`, then the first fallback line. Accessibility sizes can change row height or promote content to a sheet, but the collapsed state stays bounded.
- Each placement has one drawer. Tapping a pill opens that widget there, tapping another pill replaces the content, and tapping the active pill or the collapse control closes it. The drawer has a maximum height and scrolls. Its header button opens the whole widget: full screen on a narrow screen, or in its [panel pane](#panel-panes) beside the chat on a wide one, where the drawer closes so the content shows only once. The pill above the drawer shows the widget's title and status, so the drawer's header does not repeat them. `renderNative()` content renders as native blocks; a widget without it shows the sanitized terminal fallback.
- `setStatus(key, text)` attaches to a widget when `key === widgetKey`. If exactly one status and one widget share an extension scope, a client can attach them by scope. Other statuses render as standalone pills in the same group.
- Native blocks are viewport-independent. Clients decide iPhone, iPad, Dynamic Type, color scheme, and scroll ownership locally.

### Notifications, editor handoffs, and the working row

- **`notify()`** is fire-and-forget: a muted temporary chip above the composer; tap to read it. It closes on its own after 6 seconds plus 1 second per 15 words, at most 12 seconds, and waits while expanded; its **Dismiss** button closes it sooner. It needs no response and is not replayed after reconnect.
- **`setEditorText()` and `pasteToEditor()`** are one-shot handoffs to the target session's composer. The text then belongs to the user; later settlement neither removes nor submits it.
- **`setWorkingIndicator`, `setWorkingMessage`, and `setStatus`** are data, not terminal frames, so Oppi projects them cheaply:
  - iOS animates custom frames locally from `frames` and `intervalMs`. `frames: []` hides the working glyph; `undefined` restores the native spinner.
  - `setWorkingMessage()` updates the timeline working row while the session is busy.
  - `setStatus(key, text)` is keyed composer-adjacent state that persists until cleared.
  - Hosts strip control sequences, cap sizes, coalesce duplicate payloads, and throttle high-frequency updates. iOS owns Dynamic Type, VoiceOver labels, Reduce Motion, color, and spacing.
  - Terminal-only fonts or private-use glyphs can fall back to the native spinner or plain text. Branch on `ctx.mode === "tui"` for exact terminal glyphs and give other modes portable frames.
- **Tool and custom-message renderers** stay on the timeline path, not in surfaces. Tool rows update during `tool_execution_start`, `_update`, and `_end`, and final output stays in the timeline. Expansion state is client-local. Custom message renderers persist with their session entry.

### Rendering failure

If native rendering fails, the client renders `fallback`, then a sanitized terminal snapshot, then a compact unsupported-UI message with the surface title and source. A rendering failure never settles or cancels the extension request.

## Mapping from Pi extension APIs

| Pi API | Native surface | Apple rendering | Fallback |
| --- | --- | --- | --- |
| `ctx.ui.ask()` / Oppi `ask` tool | Pi request fields | AskCard inline, expanded full-screen | existing AskCard behavior |
| `ctx.ui.select(title, options)` | Pi request fields | AskCard-style inline | terminal/TUI select |
| `ctx.ui.confirm(title, message)` | Pi request fields | compact confirmation card | terminal/TUI confirm |
| `ctx.ui.input()` | Pi request fields | inline text prompt | terminal/TUI input |
| `ctx.ui.editor()` | Pi request fields | editor sheet | terminal/TUI editor |
| `ctx.ui.notify()` | notification fields | muted chip above the iOS composer | terminal/TUI notify |
| `ctx.ui.onTerminalInput()` | terminal-owned input stream | no native mapping | no-op unsubscribe in SDK sessions |
| `ctx.ui.setTitle()` | title notification | extension surface heading | terminal window/tab title |
| `ctx.ui.setStatus()` | status text fields | generic status projection/chips | text status |
| `ctx.ui.setWidget(string[])` | `widgetLines` | terminal strip/drawer fallback | styled line card |
| `ctx.ui.setWidget(component)` | `renderNative()` if present | native strip/drawer blocks | terminal snapshot |
| `ctx.ui.custom()` | TUI component | no native mapping | resolves undefined in SDK sessions |
| `ctx.ui.setFooter()` | terminal-owned/footer text | no native mapping | ignored in SDK sessions |
| `ctx.ui.setHeader()` | terminal-owned/header text | no native mapping | ignored in SDK sessions |
| `ctx.ui.setWorkingMessage()` | working-row text | native timeline working row | default working text |
| `ctx.ui.setWorkingVisible()` | working-row visibility | hide/show native working row | visible by default |
| `ctx.ui.setWorkingIndicator()` | working indicator frames | static/animated/hidden row indicator | default native spinner |
| `ctx.ui.setHiddenThinkingLabel()` | hidden thinking label | thinking row accessibility/source metadata | default thinking label |
| `ctx.ui.pasteToEditor()` | `set_editor_text` notification | composer text handoff | same as `setEditorText()` in RPC |
| `ctx.ui.setEditorText()` | `set_editor_text` notification | composer text handoff | host-owned editor text handoff |
| `ctx.ui.getEditorText()` | not portable synchronously | empty string | empty string in RPC |
| `ctx.ui.getToolsExpanded()` | bridge-local state | current native tool expansion flag | `false` by default |
| `ctx.ui.setToolsExpanded()` | tool expansion state | expand/collapse native tool rows | collapsed by default |
| `ctx.ui.setEditorComponent()` | not portable | no native mapping | preserve factory only |
| `ctx.ui.getEditorComponent()` | not portable | no native mapping | return preserved factory |
| `ctx.ui.addAutocompleteProvider()` | terminal-owned autocomplete | no native mapping | ignored in SDK sessions |
| `ctx.ui.theme` | snapshot render theme | terminal snapshot styling helper | text-preserving theme shim |
| `ctx.ui.getAllThemes()` | terminal-owned theme registry | no native mapping | empty list in SDK sessions |
| `ctx.ui.getTheme()` | terminal-owned theme registry | no native mapping | undefined in SDK sessions |
| `ctx.ui.setTheme()` | terminal-owned theme switching | no native mapping | unsupported result in SDK sessions |
| `renderCall` / `renderResult` | timeline renderer output | current mobile renderer / raw text | current mobile renderer / raw text |
| `registerMessageRenderer()` | custom message text | current mobile renderer / raw text | raw custom message text |

### Pi TUI components

| Component or pattern | Native block | Apple design |
| --- | --- | --- |
| `Text` | `text` or `markdown` | selectable native text with wrapping and Dynamic Type |
| `Markdown` | `markdown` | compact chat Markdown with the chat link policy |
| `Box` | `section` | rounded card, theme background, subtle stroke |
| `Container` | `section.blocks` | vertical stack |
| `Spacer` | `spacer` | native spacing token |
| `Loader` / `CancellableLoader` / `BorderedLoader` | `progress` | progress row or card |
| tabular query results | `table` | the delimited-table grid |
| categorical numeric series | `chart` | Core Graphics bar, line, or pie |
| arbitrary ANSI or box drawing | `terminal` | monospaced selectable card |
| `Image`, `SettingsList`, overlay `custom(..., { overlay })` | terminal fallback | no native mapping |
| `SelectList`, `Input`, `Editor` | terminal fallback | use `ctx.ui.select()`, `input()`, or `editor()` |

### Pi TUI lifecycle

In terminal Pi the TUI owns focus and disposal. In Oppi the server owns request state and sends snapshots; clients render them and return responses. Clients may dismiss optimistically after a response is accepted, but `extension_ui_settled` stays the authoritative cleanup signal.

| Pi TUI concept | Native behavior |
| --- | --- |
| Component factory creates an object | Server creates a surface with a stable `id` |
| `render(width)` | `renderNative(context)` returns semantic blocks, or fallback lines render |
| `tui.requestRender()` | Server emits a replacement snapshot for the same `id` |
| `handleInput(data)` | Terminal-owned; native event forwarding is not supported |
| `invalidate()` | Next snapshot is recomputed; clients can re-render locally for theme or size changes |
| `dispose()` | Clear, request settlement, session end, or runtime disposal removes the surface |
| `ctx.ui.custom()` and overlays | Terminal-owned |
| `setWidget(key, ...)`, `setStatus(key, ...)` | Persist until replaced, cleared, or session cleanup |

`renderNative` receives this context and component type:

```ts
export interface NativeRenderableComponent extends Component {
  renderNative?(context: NativeRenderContext): ExtensionUINativeSurface;
}

export interface NativeRenderContext {
  target: "oppi-native-v1";
  capabilities: string[];
  locale?: string;
}
```

## Managed and mirrored sessions

| Capability | Managed Oppi session | Mirrored terminal session |
| --- | --- | --- |
| Standard dialogs (`ask`, `select`, `confirm`, `input`, `editor`) | Native iOS presentation from Pi request fields | Native presentation from the forwarded request; first answer wins across terminal and Oppi |
| Status, title, widget text, `notify` | Native notification or persistent projection | Same, from the forwarded notification |
| Component widget terminal fallback | Server calls `render(width)` | Needs a bridge-forwarded snapshot; otherwise terminal-only |
| Component widget `renderNative()` | Server calls it directly | Needs the mirror bridge native-snapshot capability |
| Custom component interaction | Terminal-first compatibility loop | Terminal-owned |
| Footer, header, editor replacement | Limited mapping or ignored | Terminal-owned |
| Lifecycle authority | Oppi server SDK state | Terminal Pi state, mirrored through the bridge |
| Cross-device cleanup | `extension_ui_settled` from the server | `extension_ui_settled` mirrored from the terminal and bridge |

In managed sessions Oppi creates the `ctx.ui` bridge, so the server translates extension UI at the source. `getEditorText` returns an empty string, `getToolsExpanded` returns the bridge's native tool expansion state, and `onTerminalInput`, `setFooter`, `setHeader`, `custom`, `addAutocompleteProvider`, and theme switching are no-op or unsupported shims. In mirrored sessions the terminal Pi process owns the real component objects. Both kinds render the same semantic payloads the same way; they differ only where terminal ownership hides opaque components.

## Composable surfaces (version 2)

A server plugin can publish a composable surface: a pill in the strip above or below the composer, and a drawer of sections with actions. Define it with `surface()` from `oppi/v1`. A section is one of the closed composites (`statusCard`, `checklist`, `dataTable`, `actionBar`) or a `blocks` section, whose `body` is a tree of the nodes below. The pill, when the surface has one, is one row of inline nodes. The server rejects a surface that breaks a rule; it never repairs one.

The drawer has a maximum height and scrolls. While its body is taller than that, the drawer's header offers full screen: every section without the height cap, following the surface's updates, with working actions.

A surface stays until the plugin ends it, its deadline passes, or the session ends. A server restart ends every surface; the panels an extension lists in `surfaces` are drawn again when their chat attaches. A client that reconnects is sent the surfaces still live and drops any that ended while it was away. A tap on a surface that has already ended closes it on the client; no handler runs.

### A panel plugin

This is the shipped `example-board` plugin, complete. Its tool puts an item on the chat's board, the board shows as a pill with a drawer, and each open item has a **Done** button that saves the change. Turn it on with `oppi extensions enable example-board` (see [Example plugins](extensions.md#example-plugins)). CI type-checks this file against the published `oppi/v1` types ([Types](extensions.md#types)).

```ts
/**
 * Example plugin: a panel with a pill, a drawer, and a button that saves state.
 *
 * `example_board_add` puts an item on the chat's board. The board shows as a pill above the
 * composer ("Board · 2 open"); tapping it opens a drawer that lists the items, each open one with
 * a Done button. Done marks the item in the plugin's document, so the change survives a server
 * restart, and the panel comes back by itself when the chat opens again.
 *
 * It ships off. Turn it on with `oppi extensions enable example-board`; see README.md.
 */
import {
  badge,
  blocks,
  button,
  defineDoc,
  defineExtension,
  defineFacet,
  defineTool,
  Extensions,
  oppiHost,
  pill,
  row,
  stack,
  surface,
  text,
} from "oppi/v1";
import { obj, str } from "oppi/v1/schema";

type Item = { id: string; title: string; done: boolean };
type Board = { items: Item[] };

/**
 * The board. `scope: "conversation"` keeps one board per conversation, the same unit a panel
 * belongs to: each chat, and each subagent it starts, has its own. A conversation document also
 * says what a rewind keeps (`history`) and what a fork starts with (`fork`).
 */
const BoardDoc = defineDoc<Board>({
  kind: "oppi.example.board",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "current",
  initial: () => ({ items: [] }),
  checkpointWhen: () => false,
});

/** A drawer's list holds at most 12 rows; the board shows the newest. */
const SHOWN = 12;

/**
 * One panel object for every chat: Oppi keeps what each chat's panel shows apart. `load` reads
 * the chat's board, and is how the panel is drawn after any change and when the chat attaches.
 */
const panel = surface<Board>({
  id: "example-board",
  title: "Board",
  actions: { done: { title: "Done", role: "primary", pending: { title: "Saving…" } } },
  load: async (conversation, context) => {
    const board = await conversation.snapshot(BoardDoc, conversation.conversationId, context);
    // No items, no panel: `undefined` ends it.
    return board && board.items.length > 0 ? { items: [...board.items] } : undefined;
  },
  view: ({ items }) => {
    const open = items.filter((item) => !item.done).length;
    return {
      header: { title: "Board", subtitle: `${open} open · ${items.length - open} done` },
      pill: pill({
        content: [
          text({ text: "Board", style: "headline" }),
          badge({ text: `${open} open`, tone: open > 0 ? "accent" : "success" }),
        ],
      }),
      sections: [
        blocks({
          id: "items",
          fallback: `Board: ${open} open`,
          body: stack({
            id: "list",
            children: items.slice(-SHOWN).map((item) =>
              row({
                id: `row:${item.id}`,
                align: "spread",
                children: [
                  text({ id: `title:${item.id}`, text: item.title }),
                  item.done
                    ? badge({ id: `done:${item.id}`, text: "Done", tone: "success" })
                    : button({
                        id: `mark:${item.id}`,
                        title: "Done",
                        action: { id: "done", values: { item: item.id } },
                      }),
                ],
              }),
            ),
          }),
        }),
      ],
    };
  },
});

// A tap runs outside any tool call. `conversation` is the tapped chat's: commit there, as a tool
// commits through `api`, then draw the panel from the saved board.
panel.action("done", async (_state, { values, conversation, context, ctx }) => {
  await conversation.commit(async (tx) => {
    const board = await tx.doc(BoardDoc, conversation.conversationId);
    const item = board.items.find((candidate) => candidate.id === values?.item);
    if (item) item.done = true;
  }, context);
  await panel.sync(ctx, context);
});

const add = defineTool({
  name: "example_board_add",
  description: "Add an item to the board panel of this chat.",
  parameters: obj({ title: str() }),
  async execute(args, api, context) {
    const count = await api.commit(async (tx) => {
      const board = await tx.doc(BoardDoc, api.conversationId);
      board.items.push({ id: `item-${board.items.length + 1}`, title: args.title, done: false });
      return board.items.length;
    }, context);
    // Undefined while the chat has no live Session to draw into (a bare Harness, a test).
    const surfaces = oppiHost().surfaces(api.env);
    if (surfaces) await panel.sync({ surfaces }, context);
    return {
      output: [{ type: "text", text: `Added "${args.title}". ${count} item(s) on the board.` }],
    };
  },
});

const ExampleBoard = defineExtension({
  name: "example-board",
  runtimes: ["host", "sandbox"],
  tools: [add],
  // The panels Oppi draws again when a chat attaches, after a server restart too.
  surfaces: [panel],
});

export default defineFacet((_host, self) => self.contribute(Extensions, ExampleBoard));
```

How the parts fit:

- **One panel for every chat.** Create the panel once, at module level. Oppi keeps what the panel shows, and the state a tap's handler receives, separately for each chat's surface loop (`ctx.surfaces`), so one chat's taps never see another chat's state.
- **`surface()` fields:** `id` (unique among the session's surfaces), `title`, `actions` (every action id a node or section can send, with its `title`, `role`, and optional `pending` words), `view(state)` returning `{ header, pill?, sections }`, and optional `load`, `placement`, `panel`, `lifecycle`, `empty`, and `fallback` (the words a client without composable surfaces shows; default: the header's title).
- **Where it publishes:** `oppiHost().surfaces(api.env)` in a tool returns the chat's surface loop, or `undefined` when the chat has no live session. Pass it as `{ surfaces }`.
- **State lives in a document.** `load(conversation, context)` reads the panel's state from the plugin's own documents and returns `undefined` when there is nothing to show. `panel.sync(ctx, context)` calls `load` and publishes the result, or ends the panel. Syncs of one chat run one at a time, so the last one drawn is current. Without a `load`, publish a state directly with `panel.publish(ctx, state)`, and redraw the last one with `panel.refresh(ctx)`.
- **Actions can save.** `panel.action(id, handler)` runs when someone taps a node whose `action.id` is `id`; the node's `action.values` arrive as `values`. A tap runs outside any tool call, so a captured tool `api` cannot commit. The handler gets `conversation` instead: `conversation.commit(change, context)` and `conversation.snapshot(...)` work like `api.commit` and `api.snapshot` on the tapped chat's conversation, and `context` is aborted when the surface ends. A handler can also return a replacement surface, a `{ patch }`, or an `{ error: { compositeId, message } }` that the tapped card shows.
- **The panel returns after a restart.** A session's surfaces live in server memory. List the panel in `defineExtension({ surfaces: [panel] })`, and Oppi calls `panel.sync` each time a chat that selects the extension attaches, including after a server restart. A listed panel needs a `load`; without one, its restore fails and the server log says so.
- **Ending it:** `panel.end(ctx)` dismisses the chat's panel, and `load` returning `undefined` does the same.

### Blocks nodes

`oppi/v1` has one builder per node kind, with the same name (`row`, `text`, `elapsed`, and so on). Every node can take an `id` and `accessibility` (`label`, `value`, `hint`). An `id` is a stable identifier, unique across the whole surface, and a node that offers an `action` must have one.

| `type` | Fields | Notes |
| --- | --- | --- |
| `row` | `children`, `spacing?`, `align?`, `selected?`, `disabled?`, `action?`, `link?` | Children side by side. `spacing`: `tight`, `normal`. `align`: `leading`, `center`, `trailing`, `spread`. |
| `stack` | `children`, `spacing?`, `disabled?`, `action?`, `link?` | Children one above another. |
| `group` | `title`, `children`, `collapsed?` | A titled region the reader can fold. |
| `text` | `text`, `style?`, `tone?`, `selected?`, `disabled?`, `action?` | `style`: `body`, `headline`, `caption`, `mono`. |
| `markdown` | `markdown` | |
| `badge` | `text`, `tone?`, `icon?`, `selected?`, `disabled?`, `action?` | A short status word. |
| `icon` | `name`, `tone?` | An SF Symbol name from the server's allow-list, or `working`: Oppi's static working icon, a blue circle with a play arrow, which ignores `tone`. |
| `elapsed` | `since`, `format?`, `style?`, `tone?` | A live count. See [Elapsed](#elapsed). |
| `progress` | `value?`, `kind?`, `label?`, `tone?` | `value` is 0–1; without it the progress is indeterminate. `kind`: `bar`, `ring`. |
| `keyValue` | `pairs` | Each pair is `{ key, value, tone? }`; at most 24. |
| `table` | `columns`, `rows`, `truncated?` | A row is `{ id?, cells, actions? }`. A row with actions needs an `id`, and so does its table. |
| `chart` | `kind`, `labels`, `series`, `title?`, `truncated?` | `kind`: `bar`, `line`, `pie`. |
| `code` | `text`, `language?`, `wrap?` | In a drawer, the block's header opens the text full screen. `wrap: true` opens it with its lines wrapped, for a command meant to be read whole; the reader can turn wrapping off. |
| `divider` | | |
| `spacer` | `size?` | `small`, `medium`, `large`. |
| `button` | `id`, `title`, `action`, `role?`, `icon?`, `selected?`, `disabled?` | `role`: `primary`, `secondary`, `destructive`. |
| `toggle` | `id`, `title`, `value`, `action`, `disabled?` | A tap sends the new value as `values.value`. |
| `menu` | `id`, `items`, `title?`, `icon?`, `disabled?` | An item is `{ id?, title, role?, action }`. |
| `tiles` | `items` | Places drawn as the Pinned screen's tiles. See [Tiles](#tiles). |

A `link` makes a row or a stack open a URL when tapped, in place of an `action`; a node takes one or the other. The URL opens through the chat's link handling: an `oppi://` link, a web page, or an internal URL of the surface's session that the server shows, such as a background job's `proc://bash-3`, which opens that job's view beside the chat. A linked region is one tap target, so keep controls such as buttons out of it; the controls keep their own touches. A client without links draws the node without the tap.

A `row` or `stack` whose `link` opens a session (`oppi://session/<id>`) also offers that session's menu on touch and hold, secondary click, and as accessibility actions, exactly as a version 1 activity row linked to a session does: **Open**, **Copy Branch** when the session works in a worktree, **Copy Session ID**, and **Stop** while the session runs. A tree node carries no state of its own, so the menu reads the session itself, and that has one consequence worth knowing: a version 1 activity row could also offer **Stop** on a failed row whose session had already stopped, and a tree row cannot. An extension that dismisses failures says so with an action of its own instead — the subagents pill's **Dismiss** is that action, and it neither stops nor touches the child.

`tone` is `neutral`, `accent`, `success`, `warning`, or `danger`. A field that a node kind does not take, such as a `tone` on `markdown` or an `action` on `icon`, makes the surface invalid. A body is at most 5 nodes deep, a layout node holds 1 to 12 children, a surface holds at most 300 nodes, and node text is at most 500 characters.

A pill holds only `text`, `badge`, `icon`, `elapsed`, and `progress` nodes, and none of them can have an `action`. The pill's own `tap` is `"drawer"` (the default), which opens the drawer, or an action.

In a pill, text draws at the size of the strip's other pills. Use `headline` for the pill's title, which draws like the title of a pill made from a header. Use `caption` for secondary words, which draw like that pill's subtitle.

### Elapsed

An `elapsed` node shows the time since `since`, in epoch milliseconds. The client advances it once a second while it is on screen, so a running timer needs no republish and costs no server traffic. A `since` in the future shows zero.

| `format` | Under a minute | Under an hour | An hour or more |
| --- | --- | --- | --- |
| `clock` (default) | `0:42` | `5:07` | `1:05:10` |
| `short` | `42s` | `5m` | `1h 5m`, or `2h` on the hour |

`style` and `tone` work as they do on `text`. The digits keep a fixed width, so the line does not shift as the count changes. VoiceOver reads the current count in words ("1 minute, 5 seconds") when it focuses the count, or the pill or row that holds it. `accessibility.label` names the count, and `accessibility.value` replaces the spoken count.

A client that cannot tick the node gets the count as it was when the server sent the surface. A client that draws blocks but not `elapsed` gets a `text` node with the same words, `style`, and `tone`, and the version 1 projection shows the same words. That text changes only when the surface is published again.

### Tiles

A `tiles` node shows places as the Pinned screen shows pins, in rows of as many as fit: a file's first page or picture, a folder's first items, a game's last frame, a session. In a panel pane, a tap opens the place in that same pane, with **Back** to the tiles. Elsewhere, such as the chat's drawer, a tap opens the place as its link opens: beside the chat on a wide window, or in the chat's stack on an iPhone. A tile loads its preview as soon as it is drawn, without a tap, and like a pin it can name any place on the session's server.

```ts
tiles({
  id: "files",
  items: [
    { id: "report", link: "oppi://file?session=<session id>&path=out/report.pdf" },
    { id: "review", link: "oppi://session/<session id>", title: "Review", subtitle: "Subagent" },
  ],
});
```

| Field | Meaning |
| --- | --- |
| `items` | 1 to 12 tiles, each `{ id, link, title?, subtitle? }`. |
| `id` | A stable identifier, unique across the surface, like a node `id`. Each tile counts as a node toward the surface's 300. |
| `link` | An `oppi://` pane link to a place a pin can name: a session, thread, or session list, a file or folder, a panel, a web page, or a Godot game. |
| `title` | The name to show. Without it the tile shows the place's own name: a file's name, a session's title, a game's name. |
| `subtitle` | The line under the name. Without it the tile shows what Oppi reads of the place (a PDF's pages and size, a folder's items, a game's build), or where it lives. |

The server refuses a surface with a tile whose link is not a pane link, breaks the link rules in `protocol/links.json`, or names a place a pin cannot: a Git link, a path that leaves its folder, a host file outside `~/`, or another server (`server=`). A `title` and a `subtitle` take at most 200 characters. A tile has no `action`, `tone`, or other field of a node, and a pill cannot hold one.

If the place is gone (the file was deleted, the session or game removed), its tile is dimmed, says **Not found**, and opens nothing.

The shipped `example-shelf` plugin uses tiles for the files a chat wrote, its subagents, and its game. It has no tool: a hook draws it again after each round of tool calls, and `oppiHost().sessionActivity` reads what the session did. See its [source](https://github.com/duh17/oppi/tree/main/server/plugins/example-shelf).

## Panel panes

On a wide window, such as an iPad's, any native or composable surface can open in a pane beside its chat, at full height. The pane shows the same surface as the pill and the drawer; an extension declares nothing to make it possible. The pane's bar shows the surface's title and subtitle and Close. The line under the bar shows the panel's icon, the extension's display name, and the chat it belongs to. The body is the surface's full-screen reader: every block or section, with no height cap, and working actions on a composable surface.

A panel pane opens in three ways:

- The drawer header's button, which opened the whole widget beside the chat before.
- **Open in Pane** in the pill's context menu (wide windows only).
- A link: `oppi://panel?session=<session id>&id=<surface id>`. The `id` is the surface's own `id` (`widget:<key>` for a version 1 surface). The chat opens with the pane beside it.

While a pane shows a surface, its pill is drawn selected, and tapping it focuses the pane instead of opening the drawer. The pane follows the session's snapshots the same way the drawer does, and it shows the newest one when it returns after being hidden. A narrow window (iPhone, or a narrow iPad window) shows the same surface full screen instead.

A pane belongs to its chat: it closes with the chat, and a relaunch reopens it beside the chat. If its surface has not been published, the pane says it is waiting while the session works, and that the panel is not available once the session is idle. If the extension clears the surface, or the session ends, the pane keeps the last snapshot, dimmed, under **Ended**, with **Close Pane**.

Two optional hints change how the pane looks. They are the same for both versions: on a composable surface they go in `panel`, and on a version 1 surface they go in `presentation`.

| Field | Meaning | Default |
| --- | --- | --- |
| `icon` | An SF Symbol name from the server's allow-list, the same list the `icon` node uses. | A generic extension glyph |
| `size` | The width the panel is designed for: `narrow` (a list, 320 pt), `regular` (400 pt), or `wide` (tables and charts, 560 pt). Oppi uses it only for the pane's first width; after the person resizes a pane, their width wins. | `regular` |

On a composable surface, `placement.kind: "panel"` makes the pill open the pane directly, with no drawer, for a surface that does not fit a capped drawer (a board or a long table). On a narrow window the pill opens it full screen.

```ts
surface({
  id: "jobs",
  title: "Jobs",
  placement: { kind: "panel" },
  panel: { icon: "terminal", size: "wide" },
  // view, actions, fallback as usual
});
```

The server refuses a composable surface whose `panel.icon` is not on the allow-list or whose `size` is not one of the three values. On a version 1 surface, the server drops a hint it cannot use and keeps the widget.

Oppi reads only protocol fields to draw a pane, so every extension's panel takes the same path.

## Capabilities and fallback

The server advertises these capability levels and clients must support at least text fallback:

| Capability | Level |
| --- | --- |
| `extension-native-ui:v1:text-fallback` | `fallback.text`, `fallback.lines`, and `terminal` blocks |
| `extension-native-ui:v1:prompt-native` | Standard Pi dialog mappings from `extension_ui_request` |
| `extension-native-ui:v1:surface-native` | All blocks and persistent surface panels |
| `extension-native-ui:v1:osc8-links` | OSC 8 hyperlinks in terminal fallback as tappable links |
| `extension-native-ui:v2:composites` | Composable surfaces with the closed composites, and their actions |
| `extension-native-ui:v2:blocks` | `blocks` sections and composed pills |
| `extension-native-ui:v2:elapsed` | The `elapsed` node, ticked by the client, and pill text at the strip's size |
| `extension-native-ui:v2:panel` | [Panel panes](#panel-panes): a composable surface's `panel` hints and the `panel` placement |
| `extension-native-ui:v2:working` | The `working` icon, drawn as Oppi's static working icon |
| `extension-native-ui:v2:tiles` | The [`tiles`](#tiles) node |

A client names the version 2 capabilities it draws in a `client_capabilities` message on its session stream, and the server sends each client the shape it can draw. A client without `composites` gets the version 1 projection of every composable surface. A client without `blocks` gets the projection of a surface that has a `blocks` section or a pill. A client without `elapsed` gets each `elapsed` node as static text, and a pill's `headline` text as `caption`, because it draws `headline` too large for the strip. A client without `panel` gets each composable surface without its `panel` hints, and a `panel` placement as `strip`, so its pill opens the drawer as before. A client without `working` gets each `working` icon as the `arrow.triangle.2.circlepath` symbol. A client without `tiles` gets each `tiles` node as a `markdown` node with the same `id`: a list of links, one per tile, with its title (or the place's name) and subtitle. The version 1 projection shows each tile as a line of text that opens its link. Version 1 hints go to every client: a client that does not read them ignores them.

Terminal fallback is part of the contract:

- Lines are sanitized before reaching clients. Unknown escape sequences are stripped.
- ANSI SGR styles map to `ExtensionUITextSpan` roles and traits, and OSC 8 hyperlinks map to `span.link`.
- Box drawing stays text. Fallback blocks are selectable when practical and need a useful linear accessibility label.
- Fallback never crashes the chat timeline.

## Presentation guardrails

- **Modality:** use modal UI only for a narrow user-facing task, and never stack extension sheets: queue or replace them. Blocking prompts have a clear Cancel or Ignore. Confirm before closing a modal that would lose typed text. Long inline content promotes to a sheet or full screen instead of nested same-axis scrolling above the composer.
- **Accessibility:** use native controls and system text styles, and honor reduced motion. Visible controls are at least 44×44 pt. Pair color with text, icons, or shape. Avoid flashing, blinking spinners, and layout-jumping progress rows. Keep streaming updates height-stable.
- **Trust:** label surfaces with their source (extension, workspace, or session) when a prompt could surprise. Make it clear when a response goes to the running session. Do not echo sensitive fields, persist them in chat history, or log them. Extension text and links are untrusted.
- **No downloaded code:** surfaces are data rendered by the app. Clients never download or execute extension code, and surfaces cannot call native platform APIs.
- **Generic rendering:** keep widgets in the generic strips and drawers, with no extension-specific panels. A widget snapshot never gets unbounded inline height.
