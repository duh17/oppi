# Views

> **For an Oppi server.** Nothing on this page loads in Pi Roam, which has plugins of its own: [Your plugin in the Oppi app](../../pi-extensions/oppi-roam/docs/plugins.md).

A view is a page a [plugin](plugins.md) defines with plain functions. The app renders every view in its native Settings style—cards under section headers, with aligned counts, progress bars, and action buttons—without an app update.

Built-in pages such as **Pinned**, **MCP Servers**, **Skills**, **Dictation Dictionary**, **Usage**, and **Server Metrics**, as well as the durable chat's **Jobs**, **Subagents**, and **Live** drawers, are all views.

## A sidebar page

This plugin lists the lines of `~/todo.txt` in the app's sidebar. Put `package.json` (`{ "name": "my-todo", "type": "module" }`) and `server.ts` in `~/.pi/agent/plugins/my-todo/`:

```ts
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { definePlugin, defineView, sidebar, ViewError } from "oppi/v1";

const todo = defineView({
  id: "my.todo", // lowercase dotted id; unique across plugins
  title: "To Do",
  icon: "checkmark.circle",
  placement: sidebar({ order: 50 }),
  load: async ({ page }) =>
    page === "list"
      ? (await readFile(join(homedir(), "todo.txt"), "utf8")).split("\n").filter(Boolean)
      : undefined, // undefined = no such page
  page: (lines) => ({
    title: "To Do",
    sections: [
      { id: "lines", rows: lines.map((text, i) => ({ kind: "text" as const, id: `line-${i}`, text })) },
    ],
  }),
});

export default definePlugin({ views: [todo] });
```

```bash
oppi extensions reload   # loads the plugin, or reports what failed
oppi view show my.todo   # prints the page as text, as the app gets it
oppi view show my.todo --json   # the page itself, with every id an action needs
oppi view run my.todo <action> [--row <id>] [field=value …]   # runs an action as a tap does
```

**To Do** appears in the sidebar right after reload. Edit `server.ts` and reload again to redraw any open page.

## Placements and lifecycle

| Placement | Where it appears | Notes |
|---|---|---|
| `sidebar({ order })` | The app's sidebar | Lower `order` comes first |
| `settings({ order, topic, workspace? })` | **Server Settings** (and **Workspace Settings** when `workspace: true`) | `at.target` carries the server or workspace |
| `chat({ order, opens?, size?, pinnable?, inLists? })` | A pill above a durable chat's composer | See [Chat views](#chat-views) |
| *(omitted)* | Nowhere in menus | Opened only via `oppi://panel` link |

Built-in plugins can also use `serverMenu({ order, listedWhen })` for the server switcher menu, and `appPlace("pinned")` to be the screen of one of the app's own places (Pinned): the app opens the view from that place's sidebar row, keyboard command and `oppi://pins` link, and lists it nowhere else. Owner plugins can use neither.

- **Naming:** An owner plugin's view `id` must be unique and cannot start with `oppi.`. Breaking a rule fails the plugin's load (`oppi extensions reload` explains why).
- **Switch:** A view is offered while its plugin's `extension` is enabled. A view-only plugin (no `extension`) has no switch and is always on.
- **Loading and redrawing:** The app opens `page: "list"` first. `load(at, previous, context)` reads state (`at.page` is the route path; `at.target` is server, workspace, or session; `context` cancels when nobody watches). `page(state, at)` must be a pure function of its inputs. The host redraws after every action, on pull-to-refresh, when `watch(at, changed, context)` calls `changed()`, or when plugin code calls `view.changed()`. Any throw from `load` or `page` shows a failed page with **Retry** and logs the plugin name.
- **Actions:** `actions.<name>.run(input, on, context)` receives the tapped row's (or menu entry's) values and last state, and keeps running even if the user leaves the page. Mark an action items or heading menus offer with `entry: true` (see [Menus](#menus)). Throw `ViewError("message")` to show an error in words, or return `{ nav: { kind: "pop" } }` to close the page. A button or item action inherits the action's `title`, `role` (e.g. `"destructive"`), `confirm`, and `pending` label; an item action also inherits its `symbol`.
- **Custom facets:** Plugins built with `defineFacet` contribute views with `self.contribute(Views, [view])`.

## Rows for running work

Views can display live work (jobs, builds, subagents), embedded documents, and tile links:

| Field | On | Purpose |
|---|---|---|
| `summary` | page | `{ title, subtitle?, symbol?, status?, since?, progress?, tallies? }` — populates a chat view's pill and `oppi view show` header |
| `note` | page | One plain sentence under the bar, above the first section: a caption, not Markdown |
| `since` | item | Epoch ms; counts up live on screen in a fixed-width column |
| `progress` | item | Progress bar (`0` to `1`, static) |
| `status` | item | `{ text, tone }` (`neutral`, `accent`, `success`, `warning`, `danger`) |
| `action` | item | `{ id, values }` — inline row button running `actions[id]`. The server reads `values` from the page it sent, never from the client; once an item claims an action on a page, that action only runs for items naming it until the page closes. With `entry: true` on the action, it runs only for an item that offers it on the page the act arrives on, on every page of the view. |
| `actions` | item | Up to 3 swipe actions, `{ id, values, title?, symbol?, role?, confirm? }` each, running `actions[id]` with the same `values` rules as `action`. The app shows them on a trailing swipe (iPhone, iPad) and in the row's context menu (long press, or right-click with a pointer); `role: "destructive"` draws one red, and `confirm` asks first. `fullSwipe: false` keeps a full pull from running one: the person taps it. A row may repeat its `action` here, with the same `values`. Apps before this one show no swipe; put an action that must always be reachable in `action` too. |
| `detail` | item | Collapsible child rows (one level deep; count toward the section's 200-row limit) |
| `link` | item | `oppi://` link (an item opens one of `push`, `url`, `file`, `link`, or `place`) |
| `place`, `placeItem` | item | On a server with a tree of projects (`capabilities.places`): the id of the project the item opens, and with `placeItem` that thing in it |
| `at` | item | Epoch ms when it last did something; the app words it (`42m ago`) and keeps it current. A running item has `since` instead |
| `titleFromLink` | item | `true`: `title` only stands in for the link's own name, so a tile shows a web page's own title once the app reads it |
| `gone` | item | `true`: what the item names is not there any more. The app draws it dimmed, reads no preview, and neither opens nor drags it; a tap runs its `action` (after its `confirm`), which then shows no button. Apps before this field open the link and show the button. |
| `icon` | item | Saved Agent icon (`emoji`, `symbol`, Genmoji, or image) or an [image the plugin ships](#images); also set `symbol` as a fallback |
| `more` | section | `{ title, after?, page? }`: shows the first rows, then the rest on a tap. See [Long lists](#long-lists) |
| `session` | row kind | One of the server's sessions, as the app's own lists draw it. See [Sessions](#sessions) |
| `counts` | row kind | Numbers side by side, each opening its rows in place. See [Counts](#counts) |
| `collapsed` | section | Opens folded; the app keeps the person's own fold on the device |
| `markdown` | row kind | Renders Markdown (including `![label](stream:name)` live streams, which connect only while on screen) |

A row whose swipe stops its job, with the title, symbol, role and confirmation its action lends:

```ts
actions: {
  stop: {
    title: "Stop",
    symbol: "stop",
    role: "destructive",
    confirm: { title: "Stop this job?", button: "Stop" },
    run: ({ values }) => jobs.stop(String(values.job)),
  },
},
page: (jobs) => ({
  title: "Jobs",
  sections: [{
    id: "jobs",
    rows: jobs.map((job) => ({
      kind: "item" as const, id: job.id, title: job.name,
      actions: [{ id: "stop", values: { job: job.id } }],
    })),
  }],
}),
```

### Long lists

A section holds up to 200 rows and a page 64 KB. `more` shows a list in steps and takes it past both:

```ts
// Page `list` has the first 50 jobs, page `jobs/50` the next, and so on.
const from = at.page === "list" ? 0 : Number(at.page.split("/")[1]);
const end = from + 50;
sections: [{
  id: "jobs",
  rows: jobs.slice(from, end).map(row),
  more: end < jobs.length
    ? { title: "Load more", after: 10, page: `jobs/${end}` }
    : { title: "Load more", after: 10 },
}]
```

- `after` is how many rows show before the person taps `title`. The rest are on the page already, so the tap needs no server. Once everything shows, the app ends the section with **Show less**.
- `page` names the page that holds the next rows, in a section with the same `id`; its own `more.page` names the one after it. The app opens it on the next tap, keeps it current like any page, and draws its rows as one list. A row on two pages shows once, on the first. An action runs on the page its row is on.
- Give each row, detail rows included, an id no other row of the list has.
- Search finds the rows that have loaded. The section's `footer` shows at the end of the list. A `reorderable` section cannot name a `page`.

### Sessions

```ts
{ kind: "session", id: session.id, title: session.name, at: session.lastActivity, mark: "failed", reason: "The model's sign-in has expired." }
```

- `id` is the session's id, and `at` (epoch ms) when it last did something. A tap opens its chat.
- `mark` is `needs_you`, `failed`, `working` or `unread`, in the app's words and colours. `reason` says why it failed; the app hides it while the session is locked.
- `place` is the id of the workspace or project it is in.
- The row has no actions of its own: Pin, Lock, panes, and Archive where the server has one, are the app's. Apps before this kind show the row's text without them.

### Counts

One thing counted by state, such as a chat's subagents:

```ts
{
  kind: "counts",
  id: "states",
  closed: waiting.map((row) => row.id),
  counts: [
    { id: "needs", title: "Needs you", value: waiting.length, tone: "warning", rows: waiting },
    { id: "working", title: "Working", value: working.length, tone: "accent", rows: working.slice(0, 8), push: "working" },
    { id: "done", title: "Done", value: done, tone: "secondary", push: "done" },
  ],
}
```

- Each count is a button. A tap opens its `rows` under the numbers, a second tap closes them, and only one count is open at a time. A count of `0` is not shown.
- `rows` are at most 8 items, without `detail`. When `value` is higher and the count has a `push`, **Show all** after them opens that page. A count with a `push` and no `rows` opens the page at once.
- `closed` names the rows to show while no count is open, by their ids.
- Up to 5 counts. Their rows need ids no other row of the page has, and count toward the section's 200 rows.
- Apps before this kind show the numbers as one line of text.

For a chat view, put the same numbers in the page's `summary.tallies` (`{ title, value, tone? }` each): they stand on its pill. With `chat({ inLists: true })` they also stand on the chat's row in session lists. The app then keeps the chat's views loaded for each row on screen, so set it only for a view whose `load` is cheap.

### Cards

A section with `card: true` is one card about one thing. An `item` that comes first is its head; its buttons stand on the card.

```ts
{
  id: "links",
  header: "Schedules · Website", // for an app from before cards
  card: true,
  rows: [
    {
      kind: "item",
      id: "links.words",
      title: "The schedule “Broken links” failed",
      subtitle: "The model's answer failed.",
      state: "failed",
      from: { title: "Schedules", symbol: "calendar.badge.clock", place: "Website" },
      at: endedAt,
      artifacts: [{ file: "/srv/site/report.png", name: "report.png" }],
    },
    { kind: "button", id: "again", action: "again", title: "Run again", symbol: "arrow.clockwise", as: "main", undo: true },
    { kind: "button", id: "leave", action: "leave", title: "Leave it", undo: true },
  ],
}
```

| Field | On | What it does |
|---|---|---|
| `state` | item | `failed`, `waiting` or `done`: the card's symbol and color |
| `from` | item | Who asks and for which project, each with an icon, in place of the section's `header` |
| `home` | item | `{ session?, workspace? }`: the chat and the project the item is about, by id. While one is locked on a device, the item, or the card it leads, shows only a name and **Unlock**. A `link` to a chat says the same; set `home` too, since a device may not list that chat, or for an item without such a link |
| `artifacts` | item | Up to 6 files, `{ file, name, session?, size?, kind?, rev? }`. Pictures and clips show small, and a tap opens any file large. `file` is an absolute path on the server's computer, or with `session` a path in that chat's folder |
| `approval` | text | On a card: the id of a request that takes a signed yes, on a server with `capabilities.requestApprovals`. The app draws **Review Request** in place of the text, and shows and signs only what the server answers for that id. Any other app draws the text, so let it say where else to answer |
| `as` | button, action | What the button means: `main` (one a card), `normal`, `quiet` or `careful`. The app picks the look. Give `careful` the `role: "destructive"` too |
| `symbol` | button | A symbol before the title |
| `undo` | button, action | The app holds the tap for 5 seconds with **Undo** in its place. It then sends it once, or as soon as the person leaves the page or the app. Without a connection it waits up to 10 minutes, then tells the person that it was not sent. It asks no `confirm` first, since Undo follows |
| `open` | choice | Every option in sight, with its `why`, `recommended` and `file`. An option whose `value` is empty stands for none and is not shown |
| `several` | open choice | Any number may be picked; `value` is the list of picked ones. Each option is a switch whose id is its `value`: a form sends `true` or `false` under it. Only an app that draws cards can show it or send such a form. An Oppi server does not tell a view which app is asking, so use a `toggle` for each option there |
| `foot` | page | Up to 2 buttons, by row id, that float over the end of the page. A form's `submit` floats there too and counts as one |
| `submit.requiresAny` | form | Row ids. Submit is off until one of them holds an answer: a field words, a toggle on, a choice a pick. An older app ignores it, so check the values in the action too |
| `noteCount` | page | Makes the page's `note` the heading of its first card, with this number |

Two short buttons stand side by side, the main one on the right; long ones stand under each other, the main one first. A `footnote` text right after a button is that button's reason. Put a button that gives consent after the whole text, never in `foot`. An app from before cards shows the same rows as a list and sends an `undo` button's tap at once.

## Collections

A page can arrange items the way **Pinned** does: groups the person folds, tiles or rows per group, menus on a group and on an item, Edit to drag items between groups, and a switcher between pages. All of it works on every placement: the sidebar, Server and Workspace Settings pages, and chat views. Apps before these fields show the page's items as rows, with each item's swipe actions in its context menu and no Edit.

| Field | On | Purpose |
|---|---|---|
| `switcher` | page | `{ id, options: [{ id, title, page }], selected }`: choosing an option watches its `page` in place |
| `edit` | page | `{ action }`: Edit in the bar; Done runs the action once with the new order |
| `layout` | section | `"tiles"` or `"rows"`: the section is a collection of its items under a heading |
| `menu` | section | The heading's `⋯` menu (needs `layout` and `header`) |
| `reorderable` | section | Edit moves its items, within it and to any other reorderable section (items only; needs the page's `edit`) |
| `menu` | item | The item's context menu instead of its swipe actions; submenus and checkmarks |

Run [`example-groups`](https://github.com/duh17/oppi/tree/main/server/plugins/example-groups) to see each of them on one page; copy the folder to `~/.pi/agent/plugins/` and run `oppi extensions reload`.

### Switcher

```ts
switcher: {
  id: "segment",
  options: [
    { id: "all", title: "All", page: "list" },
    { id: "work", title: "Work", page: "segment/work" },
  ],
  selected: at.page === "list" ? "all" : "work",
},
```

- The app draws a segmented control under the navigation bar (at the top of a chat view's drawer), and a pull-down menu past five options. It needs 2 to 24 options.
- Choosing an option watches that option's `page` in place: `load` and `page` read the choice from `at.page`, so `page` stays a pure function. Every option's page carries the same switcher with its own `selected`.
- The app remembers the person's choice on the device (per server, view, scope and page; one for every chat in a chat view) and opens it next time.
- On a sidebar page the server row moves under the page's sections, so the switcher sits right above what it filters. In a chat view's drawer the switcher's line also holds the drawer's open button.

### Layouts

```ts
{ id: "docs", header: "Docs", layout: "tiles", rows: docs.map((doc) => ({
    kind: "item" as const, id: doc.id, title: doc.title,
    link: `oppi://file?host=1&path=~/notes/${doc.file}`,
})) }
```

- `tiles` draws each item as **Pinned** draws a pin: a file, folder, web page or stream by its `link`, with the preview the app reads for it; a chat (`oppi://session/<id>`) the device has as its session card, across the width. An item without such a link is a tile of its `symbol`, `title` and `subtitle`. Where two tiles do not fit (a narrow pane), the section draws rows.
- A tiles section holds only item rows, and their links follow the pin rules: no `server=`, no Git route, paths inside their root. A tile draws its title, subtitle and link; its `actions` and `menu` are its context menu (long press, or right-click with a pointer). Status, buttons and detail rows draw only as rows.
- `rows` draws the same items on a card, as rows; any row kind may sit in it. An item drawn as a row whose `link` is a file says under its title what the file's tile would: its summary, else its kind and size or when it changed, else its `subtitle`.
- A section with a layout and a `header` folds from its heading, which shows the item count while folded. A section without a `header` (a first, ungrouped one) has no heading.
- A tiles section's `footer` shows under its tiles, so an empty open group can say what goes there.
- The person's folds stay on the device, per server, view, scope and section: a section folded on one page of the view is folded on every page that shows it, and a chat view folds alike in every chat. `collapsed` is only the state a section opens in until they fold or unfold it.

### Menus

A menu entry is an action (`id` names one of the view's `actions`, which lends its title, symbol, role, confirmation and pending state, and must say `entry: true`), a page (`push` or `present`), or a group (`children`, with `inline: true` for a run set apart by separators). An action entry may be `checked`.

```ts
actions: {
  layout: { title: "Layout", entry: true, run: ({ section, values }) => setLayout(section, values.layout) },
  deleteGroup: { title: "Delete Group", role: "destructive", entry: true, run: ({ section }) => remove(section) },
},
// … and in `page`, on a group's section:
menu: [
  { title: "Rename…", present: `rename/${group.id}` },          // a form page
  { title: "Layout", children: [
      { id: "layout", title: "Tiles", values: { layout: "tiles" }, checked: group.layout === "tiles" },
      { id: "layout", title: "Rows", values: { layout: "rows" }, checked: group.layout === "rows" },
  ] },
  { inline: true, children: [{ id: "deleteGroup" }] },
],
```

- A section's `menu` opens from the `⋯` on its heading and on a right-click of the heading. Its action's `run` gets `input.section`.
- An item's `menu` is its context menu; its `actions` (at most 3) stay its swipe. Its action's `run` gets `input.row`. An item whose `link` opens a pane leads its menu with **Open** (on a wide window, **Open Here**, **Open in New Pane** and **Open in Pane**), and drags into a pane on iPad.
- Unlike swipe actions, one menu may name an action several times with other `values` (Move to ▸ each group). The app sends back the chosen entry's values, and the server runs the action only with values one of that row's or section's entries carries on the page the act arrives on; anything else is refused, on every page of the view, even one that offers no such entry or was never drawn. That is what `entry: true` says: a page whose menu names an action without it fails with that reason. Put it on an item's button and swipe actions too, so no other page of the view runs them either. The action then receives only the row or section it was checked for, and an act that names both is refused. An entry's action runs only from an item or a menu, so a page whose button row, switch, choice, bar item or submit names one fails with that reason.
- A menu holds at most 64 entries, nested at most 3 deep.

### Edit

```ts
edit: { action: "reorder" },
sections: groups.map((group) => ({ id: group.id, header: group.name, layout: "tiles", reorderable: true, rows })),
actions: {
  reorder: {
    title: "Done",
    run: ({ order }) => store.update((state) => applyOrder(state, order ?? [])),
  },
},
```

- Edit in the bar lets the person drag items (tiles by a long press, rows by their handle) within a reorderable section and into any other. In Edit a tile shows a handle, the dragged one lifts, the heading of the section it would land in lights up, an empty open section shows a dashed "Drag items here" slot in place of its footer, and heading menus are off. Done runs the `edit` action once with `input.order`: `[{ section, items: [ids] }]` for each section whose items changed, every item of that section in order. Edit moves nothing in a folded section, and it is off while a search query is set. Nothing moved, nothing is sent; leaving the page in Edit sends the order as Done does.
- The server passes on only sections that are reorderable on the page it sent and items of those sections, each once; it refuses anything else ("Item x is not on this page"). Items it does not list stay where they are.
- Edit needs a bar: a chat view's drawer offers it once the person opens the view in a pane or full screen.

### Scripting

`oppi view run <view> <action>` runs an action on the page the server serves now, as a tap does, and prints the page it left. `field=value` pairs (`field:=true|false` for a switch) are its input, as a form sends its draft; `--row` or `--section` names the item or heading whose entry it is, and the input then only chooses among that entry's values; `--order` is Edit's order as JSON. `oppi view show <view> --json` prints the page with the ids and values to use.

```bash
oppi view run example-groups move --row p-swift group=g-docs
oppi view run example-groups layout --section g-reading layout=tiles
oppi view run example-groups reorder --order '[{"section":"g-docs","items":["p-collection","p-hig"]}]'
```

## Images

A plugin can ship its own row icons as PNG or WebP files (at most 1 MiB each) beside its code. `defineImage` reads one; list them in `definePlugin({ images })` and put an image's `icon` in a row:

```ts
import { defineImage, definePlugin, defineView, sidebar } from "oppi/v1";

const logo = defineImage(new URL("./logo.png", import.meta.url));

const tools = defineView({
  id: "my.tools",
  title: "Tools",
  icon: "hammer",
  placement: sidebar({ order: 60 }),
  load: ({ page }) => (page === "list" ? 1 : undefined),
  page: () => ({
    title: "Tools",
    sections: [
      {
        id: "tools",
        rows: [{ kind: "item" as const, id: "logo", title: "Logo", symbol: "hammer", icon: logo.icon }],
      },
    ],
  }),
});

export default definePlugin({ views: [tools], images: [logo] });
```

- **Storage:** Loading the plugin stores its images in the server's icon store, where the app fetches them like an Agent's image icon (`{ kind: "image", assetId }`). They stay while the plugin is loaded; the cleanup that drops unused icons after a day skips them.
- **Changes:** An image's id is the hash of its bytes. Edit the file and run `oppi extensions reload`: rows show the new image, and the old one is cleaned up like any unused icon, as are a removed plugin's images.
- **Errors:** A missing file, or one that is not PNG or WebP, fails the plugin's load, which names the file. Include the images in the plugin's `package.json` `files` when you publish it.

## Chat views

A chat view belongs to one durable chat. While `load` returns state for that chat, the app shows a pill above the composer built from `page.summary`. Tapping the pill opens a drawer—or, with `opens: "pane"`, a side pane (`size`: `"narrow"`, `"regular"`, or `"wide"`). Set `pinnable: true` only for views that make sense on **Pinned** (omit it for chat-local views like running jobs).

Core of [`example-board`](https://github.com/duh17/oppi/tree/main/server/plugins/example-board):

```ts
import { chat, defineDoc, defineExtension, definePlugin, defineTool, defineView, ViewError } from "oppi/v1";
import { obj, str } from "oppi/v1/schema";

type Board = { items: { id: string; title: string; done: boolean }[] };

const BoardDoc = defineDoc<Board>({
  kind: "acme.board",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "current",
  initial: () => ({ items: [] }),
  checkpointWhen: () => false,
});

const board = defineView<Board>({
  id: "acme.board",
  title: "Board",
  icon: "list.bullet",
  placement: chat({ pinnable: true }),
  // Returning undefined hides the pill for this chat.
  load: async ({ target }, _previous, context) => {
    const conv = target.scope === "session" ? target.conversation : undefined;
    if (!conv) return undefined;
    const saved = await conv.snapshot(BoardDoc, conv.conversationId, context);
    return saved && saved.items.length > 0 ? saved : undefined;
  },
  actions: {
    done: {
      title: "Done",
      pending: "Saving…",
      run: async ({ values }, { at }, context) => {
        const conv = at.target.scope === "session" ? at.target.conversation : undefined;
        if (!conv) throw new ViewError("This chat has no board.");
        await conv.commit(async (tx) => {
          const item = (await tx.doc(BoardDoc, conv.conversationId)).items.find((i) => i.id === values.item);
          if (item) item.done = true;
        }, context);
      },
    },
  },
  page: ({ items }) => {
    const open = items.filter((item) => !item.done).length;
    return {
      title: "Board",
      summary: { title: "Board", status: { text: `${open} open`, tone: open > 0 ? "accent" : "success" } },
      sections: [
        {
          id: "items",
          rows: items.map((item) => ({
            kind: "item" as const,
            id: item.id,
            title: item.title,
            ...(item.done
              ? { status: { text: "Done", tone: "success" as const } }
              : { action: { id: "done", values: { item: item.id } } }),
          })),
        },
      ],
    };
  },
});

const add = defineTool({
  name: "acme_board_add",
  description: "Add an item to this chat's board.",
  parameters: obj({ title: str() }),
  async execute(args, api, context) {
    await api.commit(async (tx) => {
      const saved = await tx.doc(BoardDoc, api.conversationId);
      saved.items.push({ id: `item-${saved.items.length + 1}`, title: args.title, done: false });
    }, context);
    board.changed(api); // redraws this chat's page and pill
    return { output: [{ type: "text", text: `Added "${args.title}".` }] };
  },
});

export default definePlugin({
  extension: defineExtension({ name: "acme-board", runtimes: ["host", "sandbox"], tools: [add] }),
  views: [board],
});
```

### Rules for chat views

- **Durable sessions only:** Classic sessions have no durable conversation store and show no chat views.
- **Session target:** `at.target` is `{ scope: "session", sessionId, conversation }`. Use `conversation` for `snapshot`, `commit`, and `submit`, or pass it to `oppiHost()` calls that accept `api`.
- **Message the agent:** An action can call `await conversation.submit({ text, requestId }, context)` to send a user-role message to its own chat's agent. If the session is stopped, the server wakes it first; if it is busy, the message queues as a follow-up (kept on abort). Reusing the same `requestId` is idempotent and never sends twice. The server stamps the calling view's origin (`kind: "view"`) and prefixes a model-only header (`From the <title> view:`) hidden from display by `textOffset`, so the message always draws as coming from the view rather than as the person's own bubble; a plugin cannot override the origin.
- **Stateless projection:** Pages are drawn from saved state on demand, after actions, and on `watch` / `view.changed(api)`, so they survive server restarts automatically.
- **Fast summaries:** The chat pill index calls `load` and `watch` with `at.summary` set. Skip expensive row-only work (such as sampling processes) when `at.summary` is true.
- **Runtime and session matching:** A chat view appears while its extension is enabled and its `runtimes` includes the chat's runtime (`host` or `sandbox`). For an extension declared with `selection: "named"`, a chat shows the view only when that session selected the extension.
- **CLI inspection:**
  ```bash
  oppi view show oppi.chat --scope session:<id>   # list a chat's active pills
  oppi view show <view-id> --scope session:<id>   # print one chat view
  ```
- **Deep links:** `oppi://panel?session=<id>&id=<view>` opens a chat view beside its chat; omit `session` (or use `workspace=<id>`) for server and workspace views, and add `&page=<path>` for subpages ([Deep links](../deeplinks.md)).
