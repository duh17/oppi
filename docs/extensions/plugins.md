# Plugins

A plugin is an extension for [durable sessions](../sessions.md#durable-sessions). Classic sessions and terminal Pi run a package's classic `index.ts` and never its plugin. A plugin's code runs in the Oppi server process with your permissions. It is not sandboxed, even for sandbox sessions.

## Try one

1. Put the plugin in `~/.pi/agent/plugins/<name>/` and run `oppi extensions reload`. `oppi extensions list` shows its row, its tools, and any load error.
2. Start a session. Quick Session starts on **∞ Durable** while **Server Settings → Durable Sessions** is on; it is off until you turn it on.

## Layout

A plugin is a folder with a `package.json` whose `name` is the plugin's, and a `server.ts` whose default export is `definePlugin(…)`. The folder follows [Chord's plugin guide](https://github.com/earendil-works/pi/blob/main/packages/chord/docs/plugin-authoring.md). One folder can hold both entries of a feature:

```text
my-feature/
  package.json   { "name": "my-feature", "type": "module", "pi": { "extensions": ["./index.ts"] } }
  server.ts      the plugin (durable sessions)
  index.ts       the classic Pi extension (classic sessions, terminal Pi)
```

`definePlugin` takes what the plugin offers:

- `extension`: what sessions get, from `defineExtension`: tools, prompt sections, hooks, and tasks. Its name is the plugin's switch (`oppi extensions disable <name>`).
- `dataSources` (optional): the [data sources](data-sources.md) documents read, from `defineDataSource`. They follow the extension's switch.
- `views` (optional): pages the app lists, from `defineView` ([below](#views)). A plugin that offers only views may leave out `extension`; it then has no switch and no row in the extension lists.

Tools, tasks, hooks, and documents are pi-durable's; its [README](https://github.com/earendil-works/pi/tree/main/packages/durable#readme) is their reference. `oppi/v1` re-exports that authoring API (`defineTool`, `defineTask`, `hook`, `section`, `defineDoc`) by name and adds `definePlugin`, data sources, views, and Oppi's host API. `oppi/v1/schema` holds pi-schema's builders. `definePlugin` returns a Chord facet; a plugin that must also run code as it loads writes its facet with `defineFacet` instead.

## Examples

Oppi ships five example plugins, off until you turn one on with `oppi extensions enable <name>`:

| Plugin | Shows |
|---|---|
| [`example-release-notes`](https://github.com/duh17/oppi/tree/main/server/plugins/example-release-notes) | A tool that runs a command in the session's environment |
| [`example-bookmarks`](https://github.com/duh17/oppi/tree/main/server/plugins/example-bookmarks) | Two tools that keep state in a durable document |
| [`example-board`](https://github.com/duh17/oppi/tree/main/server/plugins/example-board) | A [chat view](#chat-views): a pill, a drawer, and a Done button that saves to a conversation document |
| [`example-shelf`](https://github.com/duh17/oppi/tree/main/server/plugins/example-shelf) | A [chat view](#chat-views) of tiles that open the chat's files and subagents, drawn again by a hook |
| [`example-datasource`](https://github.com/duh17/oppi/tree/main/server/plugins/example-datasource) | Three [data sources](data-sources.md) a document charts, maps or plays: rows, a map and a track |

Two more, in [`pi-extensions/`](https://github.com/duh17/oppi/tree/main/pi-extensions), stream work the agent's own tools do, under the tool rows at work ([Show work you watch](#show-work-you-watch)); link one into `~/.pi/agent/plugins/`:

| Plugin | Shows |
|---|---|
| [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser) | The browser the agent drives with the Chrome DevTools MCP or agent-browser |
| [`live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender) | Blender's 3D viewport while the agent drives it through the Blender MCP; Blender draws the frames, so no Screen Recording permission |

To start from one, copy its folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, its tools, and any document `kind`. A copy that keeps a built-in's names fails to load.

## A tool

The core of `example-release-notes`. `api.env.exec()` resolves to the exit code; the command's output arrives in `onOutput` chunks.

```ts
const releaseNotes = defineTool({
  name: "example_release_notes",
  description: "Read the latest release notes: the top of CHANGELOG.md in the working directory.",
  parameters: obj({ lines: opt(num()) }),
  replay: "safe", // a read: safe to run again after a restart
  async execute(args, api, context) {
    if (!api.env) throw new Error("No execution environment is available.");
    let text = "";
    const result = await api.env.exec(
      ["head", "-n", String(args.lines ?? 60), "CHANGELOG.md"],
      { onOutput: (chunk) => (text += chunk) },
      context,
    );
    if (!result.ok) return { output: [{ type: "text", text: result.error.message }], isError: true };
    return { output: [{ type: "text", text }], isError: result.value.exitCode !== 0 };
  },
});

export default definePlugin({
  extension: defineExtension({ name: "example-release-notes", runtimes: ["host", "sandbox"], tools: [releaseNotes] }),
});
```

- `runtimes` is `"host"`, `"sandbox"`, or both, and defaults to `["host"]`. Add `"sandbox"` only if every command and file access goes through `api.env`.
- Build schemas with `obj`, `str`, `opt`, and the other builders. An `obj()` rejects arguments it does not declare; pass `{ open: true }` to accept others.

### Types

To type-check a plugin, install the server package in the plugin's folder under the name `oppi`, at your server's version (`oppi --version`):

```bash
npm install --save-dev oppi@npm:oppi-server@<version>
```

Use `"module": "NodeNext"` and `"moduleResolution": "NodeNext"` in `tsconfig.json`. The installed copy is for the type checker only: at run time the server hands the plugin its own `oppi/v1`.

## State

A plugin keeps state in a pi-durable document and writes it in a commit. From `example-bookmarks`:

```ts
const Bookmarks = defineDoc<{ items: Bookmark[] }>({
  kind: "oppi.example.bookmarks",
  version: 1,
  scope: "session", // one list per Oppi chat
  initial: () => ({ items: [] }),
  checkpointWhen: () => false, // required
});

// In a tool's execute():
await api.commit(async (tx) => {
  (await tx.doc(Bookmarks)).items.push({ url: args.url, title: args.title ?? args.url, addedAt: api.now() });
}, context);
```

- `scope: "session"` is one document per chat, shared by its forks and the subagents it starts. `scope: "conversation"` is one per conversation within the chat.
- No scope is shared across chats. To share state between chats, write a file of your own.
- A change is stored with its commit and survives a server restart.
- `checkpointWhen` is required. A definition without it fails at the first write.

## Ask the user

`requestUI(api, request, context)` asks a question from a tool with `replay: "safe"`. It does not wait. The first run shows the dialog and returns `{ park }`, which the tool returns. The call then sleeps, across server restarts too. When the person answers, or the request's `timeout` passes, the tool runs again with the same arguments and the same `requestUI` call returns `{ response }`.

```ts
import { defineTool, requestUI, withdrawUI } from "oppi/v1";
import { obj } from "oppi/v1/schema";

const deploy = defineTool({
  name: "deploy",
  description: "Deploy after the user confirms.",
  parameters: obj({}),
  replay: "safe",
  async execute(_args, api, context) {
    const asked = await requestUI(
      api,
      { id: `deploy:${api.taskId}`, method: "confirm", title: "Deploy now?", timeout: 600_000 },
      context,
    );
    if (asked.park) return asked.park;
    if (!asked.response.confirmed) return { output: [{ type: "text", text: "Not deployed." }] };
    return { output: [{ type: "text", text: "Deployed." }] };
  },
  cancel: withdrawUI,
});
```

- Give the dialog an `id` that stays the same across runs, and set `cancel: withdrawUI` so a stopped call takes its dialog down.
- Code before `requestUI` runs again on every run. Keep it free of side effects.
- A `beforeTool` hook can ask the same way, as a permission gate does: call `requestUI` with the hook's `api` and return `{ sleep: asked.park.sleep }` while it is parked, then `undefined` to allow or `{ block: "reason" }` to refuse.

## Oppi's host API

`oppiHost()` from `oppi/v1` reaches the Oppi session a conversation belongs to:

| Call | Does |
|---|---|
| `oppiHost().notify(api.env)` | Returns a function that sends `{ title, body }` as a push under the same rules as the `notify` tool, or `undefined` when the conversation has no Oppi session |
| `oppiHost().sessionName(api, context)` | `sessionId`, `get()`, and `set(name)` for the session's name |
| `oppiHost().sessionActivity(api, context)` | Read only: `{ sessionId, changedFiles, children }`, the files its `edit` and `write` calls named and its subagent sessions |
| `oppiHost().liveStreams(api.env)` | The server's [live streams](../live-streams.md): `publish(name)` and `viewers(name)` ([below](#stream-a-tools-work-live)) |
| `oppiHost().sessionLiveStreams(api, context)` | The same from a hook or task, plus `showOnRunningCall(stream)` for the Session's running call ([below](#show-work-you-watch)) |
| `oppiHost().execPids(api.env)` | The pids of the commands that env runs now, one per `exec` in flight; none in a sandbox. What they started is under them in the host's process table |
| `oppiHost().deviceHost()` | The host paired devices reach this server at, as its pairing invite names it (`publicUrl`, Tailscale, or the local name), or `undefined`: where a device opens another port on this machine |
| `oppiHost().stopSubagent(api, sessionId, context)` | Stops a subagent session of the session `api` is for, as the app's **Stop** does. `false`, stopping nothing, for a session that session did not start |

`requestUI` shows dialogs, and the `DurableUI` and `DurableInputCards` documents hold status, widgets, and transcript cards. A plugin's own UI by the composer is a [chat view](#chat-views).

## Views

A view is a page the app draws with its own list rows: a title and sections of rows, computed by plain functions. The app draws every view alike, in the look of its own Settings: each section is a card under its header, with counts, percentages and buttons in aligned columns. MCP Servers, Skills, the Dictation Dictionary, Usage and Server Metrics are views. Your own plugins add views as Oppi's built-ins do ([Your own page](#your-own-page)).

```ts
import { definePlugin, defineView, sidebar, ViewError } from "oppi/v1";

const notes = new Map<string, string>(); // the plugin's own store

const board = defineView({
  id: "acme.board", // lowercase and dotted: the app's entry id
  title: "Board",
  icon: "list.bullet",
  placement: sidebar({ order: 70 }),
  load: ({ page }) => (page === "list" ? [...notes] : undefined), // undefined: no such page
  page: (entries) => ({
    title: "Board",
    sections: [
      { id: "notes", rows: entries.map(([id, text]) => ({ kind: "text" as const, id, text })) },
      { id: "actions", rows: [{ kind: "button", id: "clear", action: "clear" }] },
    ],
  }),
  actions: {
    clear: {
      title: "Clear Board",
      role: "destructive",
      confirm: { title: "Clear the board?", button: "Clear" },
      pending: "Clearing…",
      run: () => {
        if (notes.size === 0) throw new ViewError("The board is empty.");
        notes.clear();
      },
    },
  },
});

export default definePlugin({ views: [board] });
```

- `placement` lists the view: `sidebar({ order })`, `settings({ order, topic })` (Server Settings, and with `workspace: true` Workspace Settings too), `serverMenu({ order, listedWhen })`, the host pill's menu, beside Model Providers and Server Settings, or `chat({ order, opens, size, pinnable })`, by each chat's composer ([below](#chat-views)). `listedWhen` lists a server-menu view only while it answers true: the server checks it again after every saved server setting, and when it reads any other state, call `view.changed()` as that state moves. Without a placement, only a link opens the view.
- A view is offered while its plugin's extension is on: `oppi extensions disable <name>` hides its views with its tools and data sources. A plugin that offers only views has no switch and is always on.
- The app opens the page `list` first. `load(at, previous, context)` reads what a page shows; `at.page` is the path a row opened and `at.target` the server, one workspace, or one chat. `context` ends when nobody watches the page. `page(state, at)` turns it into the page, and must not read anything else.
- The host shows the page loading while its first `load` runs, and draws it again after each action, on a pull to refresh, and when `watch(at, changed, context)` calls `changed` or plugin code calls `view.changed()`. A throw from `load` or `page` shows the page as failed with Retry, and the server log names the plugin.
- An action's `run(input, on, context)` gets the tapped row's values and the page's last state. Throw `ViewError` to refuse in words; return `{ nav: { kind: "pop" } }` to close the page. A button that names an action takes its title, `role` and `confirm` where it sets none, and shows `pending` while it runs. Its `context` is not the page's: leaving the page does not cancel the change.
- `oppi view show <id>` prints a view's page as text.
- A view of your own may not take an id another plugin has, nor one that starts with `oppi.`, and only Oppi's built-ins add views to the server menu. A view that breaks one of these rules, or that Oppi could not draw, fails its plugin's load and `oppi extensions reload` says why.

### Your own page

A page of your own needs no app update: the app draws it with its own rows. This one lists the lines of `~/todo.txt` in the sidebar. Put a `package.json` with `{ "name": "my-todo", "type": "module" }` and this `server.ts` in `~/.pi/agent/plugins/my-todo/`:

```ts
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { definePlugin, defineView, sidebar } from "oppi/v1";

const todo = defineView({
  id: "my.todo",
  title: "To Do",
  icon: "checkmark.circle",
  placement: sidebar({ order: 50 }),
  load: async () => (await readFile(join(homedir(), "todo.txt"), "utf8")).split("\n").filter(Boolean),
  page: (lines) => ({
    title: "To Do",
    sections: [{ id: "lines", rows: lines.map((text, i) => ({ kind: "text" as const, id: `line-${i}`, text })) }],
  }),
});

export default definePlugin({ views: [todo] });
```

```bash
oppi extensions reload   # loads it, or names the problem
oppi view show my.todo   # the page as text, as the app gets it
```

The app's sidebar lists **To Do** after the reload, with no restart. Without a `todo.txt` the page shows the error with Retry. Edit `server.ts` and reload again to change the page; an open page redraws with the new code.

### Rows for running work

A page can show work that runs: jobs, builds, agents. These fields are additive: an older Oppi draws the row without them.

```ts
page: (jobs) => ({
  title: "Jobs",
  summary: { title: `${jobs.length} running`, symbol: "terminal" }, // one line, for places that list the page
  sections: [
    {
      id: "running",
      header: "Running",
      rows: jobs.map((job) => ({
        kind: "item" as const,
        id: job.id,
        title: job.command,
        status: { text: "Running", tone: "accent" as const },
        since: job.startedAt, // epoch ms: the app counts up
        progress: job.done, // 0 to 1: a bar
        action: { id: "stop", values: { job: job.id } }, // a Stop button on the row
        detail: [{ kind: "text" as const, id: `${job.id}.tail`, text: job.tail, mono: true }],
      })),
    },
    { id: "finished", header: "Finished", collapsed: true, rows: [] },
    {
      id: "output",
      rows: [{ kind: "tiles", id: "places", items: [{ id: "log", link: "oppi://file?workspace=ws-1&path=out/test.log" }] }],
    },
  ],
}),
actions: {
  stop: { title: "Stop", role: "destructive", pending: "Stopping…", confirm: { title: "Stop this job?", button: "Stop" },
    run: ({ values }) => jobs.stop(String(values.job)) },
},
```

| Field | Where | What the app does |
|---|---|---|
| `summary` | page | `{ title, subtitle?, symbol?, status?, since?, progress? }`. A [chat view](#chat-views)'s pill is made from it; `oppi view show` prints it under the title. |
| `since` | item | Counts up from it (epoch milliseconds) while the page is on screen, in a fixed column as wide as `10:03:22`, so a tick moves nothing on the row. |
| `progress` | item | A bar with its percentage, 0 to 1. Nothing spins or animates. |
| `action` | item | A small button on the row's title line, in one fixed column down the section (a detail row's too), red for a destructive action. It runs the view action `id` names, which lends its title, `role`, `confirm` and `pending`. `run` gets the `values` written on the row: the server reads them from the page it sent, never from the app. Once an item on a page has named an action, that action runs only for an item on the page that names it, with that row's values, until the page closes, even after no item shows it. `pending` shows on the tapped row alone. |
| `detail` | item | Rows behind a chevron, opened in place. Detail rows count toward their section's 200 and carry no `detail` of their own. |
| `link` | item | An `oppi://` link, opened as a link in a chat opens. An item opens one of `push`, `url`, `file` or `link`. |
| `icon` | item | An icon the person chose, in a saved Agent's shape: `{ kind: "emoji", value }`, `{ kind: "symbol", name }`, a Genmoji or an imported image. It leads the row in `symbol`'s place, drawn as the session list draws an Agent's icon. Keep a `symbol` too: an app without icons draws it, and so does one that cannot read the icon. |
| `collapsed` | section | The section opens folded; its header folds and unfolds it, and the app keeps the person's choice while the page is open. |
| `markdown` | row kind | A document, drawn as a note draws it. `![label](stream:name)` in it plays the stream live while the row is on screen, so a closed drawer plays nothing. |
| `tiles` | row kind | Places drawn as the Pinned screen draws pins: `items: { id, link, title?, subtitle? }[]`, each link one a pin could name (a file, a folder, a session, a stream), without `server=`. An older Oppi shows the tiles' titles as text. |

### Chat views

A chat view is about one chat. With `placement: chat()`, each chat lists it by its composer as a pill, made from the page's `summary`, while its `load` answers for that chat; a tap opens it in a drawer, or with `opens: "pane"` in a pane beside the chat (`size`: `narrow`, `regular` or `wide`). `order` sorts a chat's pills, then their ids. `pinnable: true` lets the person pin the view from its drawer; leave it off for a view that only matters inside its chat, such as a list of the chat's jobs. The core of [`example-board`](https://github.com/duh17/oppi/tree/main/server/plugins/example-board):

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
  // No items: no view, so the chat shows no pill.
  load: async ({ target }, _previous, context) => {
    const conversation = target.scope === "session" ? target.conversation : undefined;
    if (!conversation) return undefined;
    const saved = await conversation.snapshot(BoardDoc, conversation.conversationId, context);
    return saved && saved.items.length > 0 ? saved : undefined;
  },
  actions: {
    done: {
      title: "Done",
      pending: "Saving…",
      run: async ({ values }, { at }, context) => {
        const conversation = at.target.scope === "session" ? at.target.conversation : undefined;
        if (!conversation) throw new ViewError("This chat has no board.");
        await conversation.commit(async (tx) => {
          const item = (await tx.doc(BoardDoc, conversation.conversationId)).items.find((i) => i.id === values.item);
          if (item) item.done = true;
        }, context);
      }, // the host loads and draws the page, and the pill, again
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
  description: "Add an item to the board of this chat.",
  parameters: obj({ title: str() }),
  async execute(args, api, context) {
    await api.commit(async (tx) => {
      const saved = await tx.doc(BoardDoc, api.conversationId);
      saved.items.push({ id: `item-${saved.items.length + 1}`, title: args.title, done: false });
    }, context);
    board.changed(api); // this chat's board and pill draw again
    return { output: [{ type: "text", text: `Added "${args.title}".` }] };
  },
});

export default definePlugin({
  extension: defineExtension({ name: "acme-board", runtimes: ["host", "sandbox"], tools: [add] }),
  views: [board],
});
```

- **Chat views need a durable session:** their state lives in its conversation, so a Classic chat has none.
- **The target is the chat:** `{ scope: "session", sessionId, conversation }`. `conversation` reads (`snapshot`) and commits on the chat's conversation, as a tool's `api` does; pass it where an `oppiHost()` call takes `api`.
- **Drawn from saved state.** The host loads and draws the page whenever someone looks, after each of its actions, and when the view's `watch` or `view.changed()` says so; the chat's pill follows. A tool, hook or task passes its `api` (`board.changed(api)`) to draw that chat's. Nothing is published or restored, so a chat view comes back after a server restart as it was.
- **Its switch.** A chat view shows while its plugin's extension is on and lists the chat's runtime in `runtimes`: a chat in a sandbox workspace runs `sandbox`. It does not wait for a session to select the extension.
- `oppi view show oppi.chat --scope session:<id>` prints a chat's pills, and `oppi view show <view id> --scope session:<id>` one view. A unique prefix of the session id works too.
- The chat draws its pills from its index, a page the server serves per chat; an app from before chat views shows none. The index calls the view's `load` and `watch` with `at.summary` set: it reads only the summary, so skip what only the rows show, such as sampling a process.
- A plugin that writes its own facet with `defineFacet` offers views with `self.contribute(Views, [view])`, as `definePlugin({ views })` does.
- **In the app.** The pill sits in the strip above the composer with the chat's other pills and shows the summary's title, symbol, status word and tone, a count from `since`, and `progress` as a percentage. Only the count moves. The drawer holds the view's page as any page draws, as tall as its rows, however few, up to `size` and the room above the composer, and scrolls past that; the pill opens and closes it. One button sits at the end of the page's first section header, after that section's fold chevron, so a page always has a header on its first section there, and it scrolls away with it. The button opens the page beside the chat (**Open in Side Pane**), or full screen on iPhone (**Open Full Screen**). There the page's **…** menu has **Pin** for a view placed with `pinnable: true`; both use the view's link. A pin made before still opens the view.
- **Links.** `oppi://panel?session=<id>&id=<view>` opens a chat's view beside that chat. Without `session`, `oppi://panel?id=<view>` opens a server view in a pane, and `&workspace=<id>` opens one workspace's view. `&page=<path>` opens a page other than the first. A pin names a chat's view.

## Stream a tool's work live

A tool can show what it does as video: a simulator, a render, a browser. It publishes into a [live stream](../live-streams.md), and its row in the chat shows the stream live while the turn runs.

```ts
import { spawn } from "node:child_process";

// In a tool's execute():
const live = oppiHost().liveStreams(api.env);
const publish = await live!.publish("my-tool"); // adds the stream when there is none
await api.details({ liveStream: { name: publish.name, label: "My tool" } }, context);
const ffmpeg = spawn("ffmpeg", [
  "-probesize", "32", "-analyzeduration", "0", "-use_wallclock_as_timestamps", "1", "-f", "mjpeg", "-i", "pipe:0",
  "-c:v", "libx264", "-preset", "veryfast", "-tune", "zerolatency",
  "-bf", "0", "-force_key_frames", "expr:gte(t,n_forced*2)", "-pix_fmt", "yuv420p", "-f", "flv", "pipe:1",
]);
ffmpeg.stdout.on("data", (chunk) => publish.write(chunk));
// … write frames to ffmpeg.stdin while the work goes on, then:
ffmpeg.stdin.end();
ffmpeg.once("exit", () => publish.end());
return { output: [{ type: "text", text: "Done." }], details: { liveStream: { name: publish.name, label: "My tool" } } };
```

- `publish(name)` takes the FLV that ffmpeg writes to a pipe: H.264, or HEVC through Enhanced RTMP. Send a keyframe every second or two and no B-frames, so a device that joins starts at once. The server keeps the stream's publish key; the plugin never sees it.
- It rejects with a reason to show the model when Live Streams is off, the name is not a stream name, the server keeps 32 streams already, or the stream will not take the publish: one publisher per stream, so try another name when it is in use.
- A stream it adds shows in `oppi stream list` but is not saved: it stays between publishes and goes about 10 minutes after it was last live or watched, or with a server restart, so a tool can name a stream per run and leave nothing behind. A stream `oppi stream add` made stays until it is removed, and a plugin publishes into it as into its own. `publish.ended` settles when the publish ends: by `end()`, bytes that are not FLV, or the server (the stream was removed or stopped, or Live Streams went off). Stop the work that feeds it then.
- `details.liveStream` names the stream on the tool's row: set it with `api.details()` before the work starts, so the row shows the stream while the tool runs, and return it in the result. See [Tool output](index.md#tool-output).
- Stream only while the work goes on: end the publish when it stops, and at the turn's final answer (an `onYield` hook on `GenerationTask` that returns nothing). `viewers(name)` says how many devices watch, for a tool that waits for someone to watch before it starts.
- Your publish counts as started by a plugin in the Session whose call or hook made it: the owner sees that in the app's live indicator and `oppi stream list`, and gets **Live Stream Started** once per Session and stream ([Who started a stream](../live-streams.md#who-started-a-stream)).

### Show work you watch

A plugin can stream work other tools do, such as a browser the agent drives through an MCP server or a code mode script. `ToolTask` hooks see every call start and end, a script's nested calls too (`call.parent`). From a hook, `oppiHost().sessionLiveStreams(api, context)` publishes like `liveStreams(env)`, and its `showOnRunningCall({ name, label })` names the stream on the row of the call the Session runs now (the newest, when several run), as if that call had set `details.liveStream`. A script's work shows under the code mode row.

```ts
const streams = await oppiHost().sessionLiveStreams(api, context); // in beforeTool, say
// … later, when the watched work happens:
const callId = streams?.showOnRunningCall({ name: "browser", label: "Browser" });
```

- It returns the call's id, or `undefined` while no call runs. Call it again at each piece of work: the stream moves to the newest row that names it.
- It is the same step as `oppi stream show <name>`, which a command run in a tool call uses ([Live streams](../live-streams.md#turn-it-on)).
- The row shows the stream until its call ends. To keep it in the stored result, which a reconnecting device reads, add `details.liveStream` in an `afterTool` hook for that call id.
- [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser) is a complete example: it watches the browsers the agent's own tools drive and shows them under the call at work.

## Loading rules

- **Where Oppi looks:** its built-in plugins, then `~/.pi/agent/plugins/`, then your enabled user-scope Pi packages. A Pi package is a plugin when its top folder has a `server.ts`, or its `package.json` lists several in `"chord": { "plugins": ["./a", "plugins/*"] }`. A file `<name>.server.ts` directly in `~/.pi/agent/plugins/` is a single-file plugin. Project `.pi/extensions` packages are never loaded as plugins.
- **When:** at server start, on `oppi extensions reload`, and on `/reload` in a durable session. A running tool call finishes on its old code. A plugin that fails to load keeps its previous code and is reported; the others load.
- **Which sessions:** every durable session whose runtime the extension lists, once the plugin is enabled. An [Agent](../agents.md#tools) gets the plugins it names. A session picks up a newly enabled plugin the next time it attaches.
- **Imports:** `server.ts` imports only `oppi/v1`, `oppi/v1/schema`, Node's own modules, files in its own folder, and the packages its `package.json` lists in `dependencies` or `optionalDependencies`, installed in the plugin's folder. Oppi checks this before the plugin runs. Any other import fails its load: a file outside the folder, an unlisted package, or an `@earendil-works` package even when listed. A type-only import (`import type`) loads nothing and is not checked. `oppi/v1` and `oppi/v1/schema` resolve to the server's own copies. Ship `server.ts` and every file it imports in the package's `files`.
- **Names:** a name another plugin already has is a load error for the newcomer, and so is a view id. The exception: your plugin replaces a built-in (other than file tools and project context) when it uses that built-in's extension name or one of its tool names.
- **Turn off, remove:** `oppi extensions disable <name>` and `enable <name>`; `oppi extensions remove <name>` stops a built-in from loading at all, and `restore <name>` brings it back.
- **Prompt sections:** the **Extensions** page shows a section's text only when its `render` is synchronous and returns a string without reading its `input` or `context`.
