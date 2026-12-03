# Views

A view is a page a [plugin](plugins.md) defines with plain functions. The app renders every view in its native Settings style—cards under section headers, with aligned counts, progress bars, and action buttons—without an app update.

Built-in pages such as **MCP Servers**, **Skills**, **Dictation Dictionary**, **Usage**, and **Server Metrics**, as well as the durable chat's **Jobs**, **Subagents**, and **Live** drawers, are all views.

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
```

**To Do** appears in the sidebar right after reload. Edit `server.ts` and reload again to redraw any open page.

## Placements and lifecycle

| Placement | Where it appears | Notes |
|---|---|---|
| `sidebar({ order })` | The app's sidebar | Lower `order` comes first |
| `settings({ order, topic, workspace? })` | **Server Settings** (and **Workspace Settings** when `workspace: true`) | `at.target` carries the server or workspace |
| `chat({ order, opens?, size?, pinnable? })` | A pill above a durable chat's composer | See [Chat views](#chat-views) |
| *(omitted)* | Nowhere in menus | Opened only via `oppi://panel` link |

Built-in plugins can also use `serverMenu({ order, listedWhen })` for the server switcher menu; owner plugins cannot.

- **Naming:** An owner plugin's view `id` must be unique and cannot start with `oppi.`. Breaking a rule fails the plugin's load (`oppi extensions reload` explains why).
- **Switch:** A view is offered while its plugin's `extension` is enabled. A view-only plugin (no `extension`) has no switch and is always on.
- **Loading and redrawing:** The app opens `page: "list"` first. `load(at, previous, context)` reads state (`at.page` is the route path; `at.target` is server, workspace, or session; `context` cancels when nobody watches). `page(state, at)` must be a pure function of its inputs. The host redraws after every action, on pull-to-refresh, when `watch(at, changed, context)` calls `changed()`, or when plugin code calls `view.changed()`. Any throw from `load` or `page` shows a failed page with **Retry** and logs the plugin name.
- **Actions:** `actions.<name>.run(input, on, context)` receives the tapped row's values and last state, and keeps running even if the user leaves the page. Throw `ViewError("message")` to show an error in words, or return `{ nav: { kind: "pop" } }` to close the page. A button or item action inherits the action's `title`, `role` (e.g. `"destructive"`), `confirm`, and `pending` label; an item action also inherits its `symbol`.
- **Custom facets:** Plugins built with `defineFacet` contribute views with `self.contribute(Views, [view])`.

## Rows for running work

Views can display live work (jobs, builds, subagents), embedded documents, and tile links:

| Field | On | Purpose |
|---|---|---|
| `summary` | page | `{ title, subtitle?, symbol?, status?, since?, progress? }` — populates a chat view's pill and `oppi view show` header |
| `since` | item | Epoch ms; counts up live on screen in a fixed-width column |
| `progress` | item | Progress bar (`0` to `1`, static) |
| `status` | item | `{ text, tone }` (`neutral`, `accent`, `success`, `warning`, `danger`) |
| `action` | item | `{ id, values }` — inline row button running `actions[id]`. The server reads `values` from the page it sent, never from the client; once an item claims an action on a page, that action only runs for items naming it until the page closes. |
| `actions` | item | Up to 3 swipe actions, `{ id, values, title?, symbol?, role?, confirm? }` each, running `actions[id]` with the same `values` rules as `action`. The app shows them on a trailing swipe (iPhone, iPad) and in the row's context menu (long press, right-click on Mac); `role: "destructive"` draws one red, and `confirm` asks first. A row may repeat its `action` here, with the same `values`. Apps before this one show no swipe; put an action that must always be reachable in `action` too. |
| `detail` | item | Collapsible child rows (one level deep; count toward the section's 200-row limit) |
| `link` | item | `oppi://` link (an item opens one of `push`, `url`, `file`, or `link`) |
| `icon` | item | Saved Agent icon (`emoji`, `symbol`, Genmoji, or image) or an [image the plugin ships](#images); also set `symbol` as a fallback |
| `collapsed` | section | Opens folded; the app remembers toggles while open |
| `markdown` | row kind | Renders Markdown (including `![label](stream:name)` live streams, which connect only while on screen) |
| `tiles` | row kind | `items: { id, link, title?, subtitle? }[]` drawn like the **Pinned** screen (links without `server=`) |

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
- **Session target:** `at.target` is `{ scope: "session", sessionId, conversation }`. Use `conversation` for `snapshot`/`commit`, or pass it to `oppiHost()` calls that accept `api`.
- **Stateless projection:** Pages are drawn from saved state on demand, after actions, and on `watch` / `view.changed(api)`, so they survive server restarts automatically.
- **Fast summaries:** The chat pill index calls `load` and `watch` with `at.summary` set. Skip expensive row-only work (such as sampling processes) when `at.summary` is true.
- **Runtime matching:** A chat view appears while its extension is enabled and its `runtimes` includes the chat's runtime (`host` or `sandbox`).
- **CLI inspection:**
  ```bash
  oppi view show oppi.chat --scope session:<id>   # list a chat's active pills
  oppi view show <view-id> --scope session:<id>   # print one chat view
  ```
- **Deep links:** `oppi://panel?session=<id>&id=<view>` opens a chat view beside its chat; omit `session` (or use `workspace=<id>`) for server and workspace views, and add `&page=<path>` for subpages ([Deep links](../deeplinks.md)).
