# Plugins

> **For an Oppi server.** Nothing on this page loads in Pi Roam, which has plugins of its own: [Your plugin in the Oppi app](../../pi-extensions/oppi-roam/docs/plugins.md).

A plugin is an extension for [durable sessions](../sessions.md#durable-sessions). Classic sessions and terminal Pi run a package's classic `index.ts` and ignore plugins.

Plugin code runs in the Oppi server process with your user permissions. It is **not** sandboxed, even when called from a sandbox session.

- **Turning a plugin off stops its code loading.** `oppi extensions disable <name>` on a plugin of yours unloads it and keeps it from loading at the next start, until `oppi extensions enable <name>`. A timer or listener its code already started runs until the server restarts.
- **A plugin that crashes the server is turned off.** An uncaught exception from one of your plugins stops the server, and the log names the plugin. The next start turns that plugin off, sends a phone notification, and reports a warning in `/server/info`; fix it, then enable it. Crashes inside built-in plugins are logged without auto-disabling anything.
- **Saved Agents fail closed.** A saved Agent whose listed plugins are held back (off, auto-disabled after a crash, removed, or held by safe mode) refuses to start with an error naming the plugin(s) instead of running unguarded.
- **Safe mode.** Start with `OPPI_SAFE_MODE=1 oppi serve` to load none of your plugins.

## Try one

1. Put the plugin folder in `~/.pi/agent/plugins/<name>/` and run `oppi extensions reload`. Check `oppi extensions list` for its tools and any load errors.
2. Turn on **Server Settings → Durable Sessions** (off by default) and start a durable session.

## Layout

A plugin folder has a `package.json` (`name`, `"type": "module"`) and a `server.ts` exporting `definePlugin(…)`, following [Chord's plugin guide](https://github.com/earendil-works/pi/blob/main/packages/chord/docs/plugin-authoring.md). One folder can ship both durable and classic entries:

```text
my-feature/
  package.json   { "name": "my-feature", "type": "module", "pi": { "extensions": ["./index.ts"] } }
  server.ts      plugin (durable sessions)
  index.ts       classic Pi extension (classic sessions, terminal Pi)
```

In the Agents editor, a package with only `server.ts` can be chosen once the Agent's Engine is **Durable**; one that also ships `index.ts` can be named on either engine.

`definePlugin` accepts:

- `extension` — tools, slash commands, prompt sections, hooks, and tasks from `defineExtension`. Its `name` is the enable/disable switch (`oppi extensions disable <name>`).
- `dataSources` *(optional)* — read-only [data sources](data-sources.md) for documents (`defineDataSource`). Follows `extension`'s switch.
- `views` *(optional)* — native app pages and chat drawers (`defineView`, see [Views](views.md)). A view-only plugin may omit `extension` and stays always on.
- `images` *(optional)* — PNG or WebP files its views' rows show as icons (`defineImage`, see [Images](views.md#images)). The server keeps them while the plugin is loaded.
- `serverDocs` *(optional)* — state for the whole server (`defineServerDoc`, see [Keep state](#keep-state)), kept in the plugin's own folder.

Tools, tasks, hooks, and documents come from [pi-durable](https://github.com/earendil-works/pi/tree/main/packages/durable#readme). `oppi/v1` re-exports that API (`defineTool`, `defineTask`, `hook`, `section`, `defineDoc`) and adds `definePlugin`, `defineCommand`, data sources, views, images, and `oppiHost()`. `oppi/v1/schema` holds schema builders. If your plugin needs startup code on load, use `defineFacet` instead of `definePlugin`.

## Examples

Oppi ships five example plugins, off by default (`oppi extensions enable <name>`):

| Plugin | Demonstrates |
|---|---|
| [`example-release-notes`](https://github.com/duh17/oppi/tree/main/server/plugins/example-release-notes) | Tool running a command in `api.env` |
| [`example-bookmarks`](https://github.com/duh17/oppi/tree/main/server/plugins/example-bookmarks) | Two tools storing state in a durable document |
| [`example-board`](https://github.com/duh17/oppi/tree/main/server/plugins/example-board) | [Chat view](views.md#chat-views) with a pill, drawer, and Done action backed by a document |
| [`example-shelf`](https://github.com/duh17/oppi/tree/main/server/plugins/example-shelf) | [Chat view](views.md#chat-views) of tiles updated by a hook |
| [`example-datasource`](https://github.com/duh17/oppi/tree/main/server/plugins/example-datasource) | Three [data sources](data-sources.md): table rows, map, and audio track |

The built-in [`rex-panes`](https://github.com/duh17/oppi/tree/main/server/plugins/rex-panes) plugin ([Settings](../settings.md#extensions)) is a larger one to read: tools running other harnesses in Rex panes as jobs, one of which can wait on Rex's events for a pane's turn to end, and a [chat view](views.md#chat-views) redrawn from a long-lived `rex events` child (`view.changed` / `watch`, no timer) whose rows show each pane's harness mark ([images](views.md#images)), status and exit code and open it by [terminal link](../deeplinks.md#terminal-links).

Two live-stream plugins live in [`pi-extensions/`](https://github.com/duh17/oppi/tree/main/pi-extensions) (link into `~/.pi/agent/plugins/`):

| Plugin | Demonstrates |
|---|---|
| [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser) | Streaming a browser driven by Chrome DevTools MCP or `agent-browser` ([Show work you watch](#show-work-you-watch)) |
| [`live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender) | Streaming Blender's 3D viewport via Blender MCP without Screen Recording permission |

[`example-groups`](https://github.com/duh17/oppi/tree/main/server/plugins/example-groups) does not ship with the server: copy it into `~/.pi/agent/plugins/` to run it. It is a sidebar page and a chat view of places in groups, with a switcher, tiles and rows, menus, Edit ([Collections](views.md#collections)), and its state in a server document.

To start from an example, copy it to `~/.pi/agent/plugins/<your-name>/` and rename the package, extension, tools, view `id`, and document `kind`. Keeping a built-in's names fails to load.

## Write a tool

Core of `example-release-notes` (`api.env.exec()` resolves to the exit code; output streams to `onOutput`):

```ts
import { defineExtension, definePlugin, defineTool } from "oppi/v1";
import { num, obj, opt } from "oppi/v1/schema";

const releaseNotes = defineTool({
  name: "example_release_notes",
  description: "Read the top of CHANGELOG.md in the working directory.",
  parameters: obj({ lines: opt(num()) }),
  replay: "safe", // safe to rerun after a restart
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
  extension: defineExtension({
    name: "example-release-notes",
    runtimes: ["host", "sandbox"],
    tools: [releaseNotes],
  }),
});
```

- `runtimes` defaults to `["host"]`. Add `"sandbox"` only when all commands and file access go through `api.env`.
- `selection` defaults to `"default"`. Set `selection: "named"` so the extension's tools, slash commands, and chat views load only in sessions whose saved Agent names it in `capabilities.plugins`—never in plain sessions or in child sessions copying a parent without a saved Agent. Turning the plugin off (`oppi extensions disable <name>`) still removes it everywhere.
- `obj()` rejects undeclared arguments unless you pass `{ open: true }`.
- A session that has `codemode` offers your tool to `codemode` scripts only ([Tools and code mode](../sessions.md#tools-and-code-mode)): its prompt lists the name, and a script reads the `description` and parameters with `api()`. Keep the `description` under about 400 characters so `api()` shows it whole. A tool with several actions reads best as one tool per action in a namespace: name them `<namespace>__<action>` and give each `namespace: { name, description, instructions }`, a one-line `description` and longer `instructions` that `api("<namespace>")` returns. Without `codemode` the session offers every tool directly.
- A `structuredOutputSchema` makes a script's call resolve to your tool's `structuredOutput` value; without one it resolves to the output's text.
- A section that guides the model on your tool should render when the request reaches it: offered (`input.agent.tools`) or only from scripts (`input.agent.callable`).

## Add a slash command

Declare prompt-expanding slash commands on `defineExtension({ commands })` with `defineCommand` (or `{ name, description, prompt }`):

```ts
import { defineCommand, defineExtension, definePlugin } from "oppi/v1";

const review = defineCommand({
  name: "review",
  description: "Review uncommitted changes before committing",
  prompt(args) {
    const base = "Inspect `git diff` and summarize bugs, missing tests, or risky edge cases.";
    return args ? `${base}\n\nFocus on: ${args}` : base;
  },
});

export default definePlugin({
  extension: defineExtension({
    name: "acme-review",
    runtimes: ["host", "sandbox"],
    commands: [review],
  }),
});
```

- **Session scope:** a command appears in the composer's slash list (`source: "extension"`) and expands only in durable sessions that select its extension.
- **Expansion:** `/name` or `/name <args>` expands into the string `prompt(args)` returns (`args` is trimmed; `prompt` may be async) before the message is placed for the model, following the same prompt path as `/skill:*` (including steer and follow-up while a turn runs). The chat shows the expanded text as the user's message.
- **Names:** lowercase letters, digits, and `-`, starting with a letter. `reload`, `compact`, `share`, and `review-comments` belong to built-in commands; a reserved, malformed, or duplicate name fails the plugin's load.

### Type-checking

Install `oppi-server` under the alias `oppi` at your server's version (`oppi --version`):

```bash
npm install --save-dev oppi@npm:oppi-server@<version>
```

Set `"module": "NodeNext"` and `"moduleResolution": "NodeNext"` in `tsconfig.json`. The installed copy is for TypeScript only; at runtime the server supplies its own `oppi/v1`.

A classic `index.ts` also needs `@earendil-works/pi-coding-agent` as a dev dependency, at the version your server ships, for Pi's extension API types. A plugin with only `server.ts` gets its types from `oppi/v1` and does not need it.

## Keep state

Store durable state in a `defineDoc` document and update it inside `api.commit`:

```ts
const Bookmarks = defineDoc<{ items: Bookmark[] }>({
  kind: "oppi.example.bookmarks",
  version: 1,
  scope: "session", // shared across forks and subagents of this chat
  initial: () => ({ items: [] }),
  checkpointWhen: () => false, // required
});

// Inside execute():
await api.commit(async (tx) => {
  (await tx.doc(Bookmarks)).items.push({ url: args.url, title: args.title ?? args.url, addedAt: api.now() });
}, context);
```

- `scope: "session"` is shared by a chat, its forks, and its subagents; `scope: "conversation"` is local to one conversation. Neither shares across chats: for that, use a server document.
- Committed changes survive server restarts. `checkpointWhen` is required or the first write fails.

### State for the whole server

A server document holds a plugin's state across chats, devices and restarts: a view's sidebar page, its chat views, its tools and its hooks all read the same one. Declare it like `defineDoc`, with `scope: "server"`, and list it in `definePlugin({ serverDocs })`:

```ts
import { defineServerDoc, definePlugin, defineView, sidebar } from "oppi/v1";

const Bookmarks = defineServerDoc<{ items: { url: string; title: string }[] }>({
  kind: "acme.bookmarks",
  version: 1,
  scope: "server",
  initial: () => ({ items: [] }),
  check: (value) => typeof value === "object" && value !== null && "items" in value, // optional
});

const view = defineView({
  id: "acme.bookmarks",
  title: "Bookmarks",
  icon: "book",
  placement: sidebar({ order: 50 }),
  load: () => Bookmarks.read(), // { revision, value }
  watch: (_at, changed) => Bookmarks.watch(changed), // any change redraws open pages
  page: ({ value }) => ({ title: "Bookmarks", sections: [/* … */] }),
  actions: {
    clear: { title: "Clear", run: () => void Bookmarks.update((state) => void (state.items = [])) },
  },
});

export default definePlugin({ views: [view], serverDocs: [Bookmarks] });
```

- `read()` answers `{ revision, value }`: `initial()` at revision 0 until the first change.
- `update(change, { baseRevision? })` reads, changes and writes in one step: `change` edits a copy in place or returns a new value. A change that leaves the value as it was writes nothing. Every write bumps `revision` once; with `baseRevision`, a document that moved since throws `ServerDocConflict` instead of changing it. `update` is synchronous, so no other change interleaves.
- `watch(listener)` calls back after each change, from any code; return it from a view's `watch` so every open page and the chat's pills redraw.
- The file is `<dataDir>/plugins/<plugin>/<kind>.json`, written atomically, never through a symbolic link, at most 1 MiB. A file that does not read as the document (damaged, a link, a version this code does not know, a value `check` refuses) leaves it unavailable: `read` and `update` throw `ServerDocUnavailable` naming the file, which is never overwritten. `migrate(value, version)` may read an older version.

## Keep the session awake

Oppi stops an idle session after its idle timeout. A durable task that will wake its chat later can keep the session up while it runs: declare the task's kind as a waking task, and a live task of that kind counts as pending work until it ends. Subagent reporters work this way, and so do the subagents pill and `subagent__wait`: a child chat with a live waking task is not finished.

```ts
import { declareWakingTask, defineExtension, definePlugin, defineTask } from "oppi/v1";

const WaitForTurn = defineTask({
  name: "acme.wait-for-turn",
  version: 1,
  // initial, phases, …
});

declareWakingTask(WaitForTurn.name);

export default definePlugin({
  extension: defineExtension({ name: "acme.panes", tasks: [WaitForTurn] }),
});
```

- Call it once as the plugin loads, with the task's `defineTask` name. Declaring the same kind again changes nothing, and the declaration lasts until the server restarts.
- Create the task in the chat it should wake, from that chat's commit, with `{ ownership: { kind: "conversation" }, background: true }`, as subagent reporters are. A task that is not `background` is aborted when the person stops the composer, and the chat never goes idle while it lives.
- A task counts while it is live and its definition is available. A task Oppi cannot run (no definition, or a migration it cannot apply) does not hold the session.
- Stop aborts the stopped session's live waking tasks, as it aborts subagent reporters. Background jobs are separate: Stop leaves them running until they finish or you cancel them.
- The built-in subagents plugin reads the same declaration. `oppi.session-reporter` is the first declared kind, and a child chat with a live task of any declared kind shows as working and keeps `subagent__wait` waiting.

## Ask the user

`requestUI(api, request, context)` shows a native dialog from a tool with `replay: "safe"`. On the first run it returns `{ park }`, putting the call to sleep across restarts. Once the user answers (or `timeout` expires), the tool runs again from the start and `requestUI` returns `{ response }`.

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

- Use a deterministic `id` across runs, keep code before `requestUI` side-effect-free, and set `cancel: withdrawUI` so stopping the turn closes the dialog.
- A `beforeTool` hook can gate tools the same way: return `{ sleep: asked.park.sleep }` while parked, then `undefined` to allow or `{ block: "reason" }` to refuse.

## Oppi's host API

`oppiHost()` from `oppi/v1` accesses the Oppi session owning a conversation:

| Call | Returns / Does |
|---|---|
| `oppiHost().notify(api.env)` | Function sending `{ title, body }` as a push under `notify` rules (`undefined` without an Oppi session) |
| `oppiHost().sessionName(api, context)` | `{ sessionId, get(), set(name) }` |
| `oppiHost().allowedModels(entry)` | For a plugin that gives a user message to a model of its own: a function answering whether the person who sent `entry` from an app allowed that model's provider and host, or `undefined` when no app sent it |
| `oppiHost().sessionActivity(api, context)` | Read-only `{ sessionId, changedFiles, children }` |
| `oppiHost().composerSuggestions(api, context)` | `{ set(items, { after } \| { request }) }`: chips above the chat's empty composer ([below](#suggest-next-messages)) |
| `oppiHost().liveStreams(api.env)` | `{ publish(name), viewers(name), onWatchers(name, listener) }` ([below](#stream-a-tools-work-live)) |
| `oppiHost().sessionLiveStreams(api, context)` | Same from a hook/task, plus `showOnRunningCall(stream)` ([below](#show-work-you-watch)) |
| `oppiHost().execPids(api.env)` | PIDs of commands running in `api.env` (empty in a sandbox) |
| `oppiHost().deviceHost()` | Hostname paired devices use to reach this server (`publicUrl`, Tailscale, or local name), or `undefined` |
| `oppiHost().stopSubagent(api, sessionId, context)` | Stops a child session started by this session; returns `false` otherwise |
| `oppiHost().childSessions(api, context)` | The sessions this session started: `statuses` (each one's `state`, one-line `message` and `since`, as the session list shows it) `dismiss(sessionId)`, the app's Dismiss of a child's error, and `watch(listener)`, called on each change of a child's status from anywhere; returns its stop |
| `oppiHost().pins()` | The server's pins: `list()`, `add(target, { label? })`, `reorder(ids)`, `rename(id, label)`, `remove(id)`, `watch(listener)` ([below](#pin-something)) |

For dialogs use `requestUI`; for status, widgets, and transcript cards use `DurableUI` / `DurableInputCards`; for next messages the person may send use `composerSuggestions`; for interactive composer UI write a [chat view](views.md#chat-views).

### Pin something

`oppiHost().pins()` is the server's one pin list, the list **Pinned** shows and `oppi pin` changes. `add(target, { label? })` takes a pane route (`PinRoute`), the shape [`oppi://` links](../deeplinks.md) decode to, checks it as `POST /pins` does, and answers the saved pin:

```ts
const pin = await oppiHost().pins()?.add(
  { kind: "browser", url: "https://example.com/status" },
  { label: "Status" },
);
```

A missing file, folder or session, an invalid route, or a label over 40 characters is refused as `oppi pin add` refuses it; a folder already pinned answers its pin. `pin.id` names it in `reorder`, `rename` and `remove`, and `watch` calls back after every change, from any device or the command line. Groups and segments belong to the **Pinned** page, not to a pin ([Pins](../sessions.md#pins)).

## Suggest next messages

A chat has one set of composer suggestions: up to 3 short messages the app shows as chips right above the empty composer—either for the finished turn while the chat is idle, or for a pending `ask` (with custom answers allowed) or `input` dialog while that card is up. A tap puts the chip's text in the composer as a draft (message or ask answer) and focuses it; it never sends. Typing or sending hides the chips.

```ts
import {
  defineExtension,
  GenerationTask,
  hook,
  oppiHost,
  uiRequestAcceptsTypedAnswer,
} from "oppi/v1";

defineExtension({
  name: "my-suggestions",
  hooks: [
    hook(GenerationTask, {
      async afterRun(run, api, context) {
        const suggestions = await oppiHost().composerSuggestions(api, context);
        // Return at once and set them later: the turn never waits for its suggestions.
        void suggestions?.set([{ text: "Run the tests" }, { text: "Show me the diff" }], {
          after: run.last,
        });
      },
    }),
  ],
  async onUIRequest(request, api, context) {
    if (!uiRequestAcceptsTypedAnswer(request)) return;
    const suggestions = await oppiHost().composerSuggestions(api, context);
    void suggestions?.set([{ text: "Use SQLite for local dev" }], { request: request.id });
  },
});
```

- `set(items, { after })` sets turn-scoped suggestions for the turn that ended with entry `after` (`run.last`), replacing any existing set; `[]` clears it. `set` resolves `false` once another entry has landed since `after` or while a dialog is pending, and the next message takes the set down.
- `set(items, { request })` sets request-scoped suggestions for a pending extension-UI request that accepts a typed answer (a single-question `ask` allowing custom answers, or `input`). `set` resolves `false` for multi-question asks, approvals (`confirm`), fixed-option dialogs (`select`, `ask` with `allowCustom: false`), `editor` sheets, or unknown/settled requests. Answering, cancelling, or letting the request expire takes the set down.
- `onUIRequest(request, api, context)` on `defineExtension` runs asynchronously and best-effort on live arrival whenever a new dialog request appears in `DurableUI` for an attached conversation that selects the extension (it is not replayed across session attach or server restart; a turn waiting on a dialog is still running, so `afterRun` has not fired yet). `api` provides `conversationId`, `models`, `snapshot`, and `entries`.
- Each item is `{ text }`: one trimmed line of 1 to 100 characters (`COMPOSER_SUGGESTION_MAX_CHARS`), at most 3 items (`COMPOSER_SUGGESTIONS_MAX`), no repeats. Anything else throws.
- The set lives in the conversation's `oppi.extension-ui` document (`suggestions`: `[{ text }]` plus optional sibling `suggestionsRequest` on the client stream), so it survives reconnects and server restarts. Durable sessions only.
- `composerSuggestions` is `undefined` for a child session (a subagent): the person types in its parent's chat.
- The built-in [`composer-suggestions`](https://github.com/duh17/oppi/tree/main/server/plugins/composer-suggestions) plugin (off by default) fills both turn-scoped and ask-scoped suggestions from one small-model call.

## Stream a tool's work live

A tool can stream video (a simulator, render, or browser) into a [live stream](../live-streams.md) and show it under its tool row while the turn runs:

```ts
import { spawn } from "node:child_process";

// Inside execute():
const publish = await oppiHost().liveStreams(api.env)!.publish("my-tool");
await api.details({ liveStream: { name: publish.name, label: "My tool" } }, context);

const ffmpeg = spawn("ffmpeg", [
  "-probesize", "32", "-analyzeduration", "0", "-use_wallclock_as_timestamps", "1", "-f", "mjpeg", "-i", "pipe:0",
  "-c:v", "libx264", "-preset", "veryfast", "-tune", "zerolatency",
  "-bf", "0", "-force_key_frames", "expr:if(isnan(prev_forced_t),1,gte(t,prev_forced_t+2))", "-pix_fmt", "yuv420p", "-f", "flv", "pipe:1",
]);
ffmpeg.stdout.on("data", (chunk) => publish.write(chunk));
// Feed frames to ffmpeg.stdin while working, then finish:
ffmpeg.stdin.end();
ffmpeg.once("exit", () => publish.end());

return { output: [{ type: "text", text: "Done." }], details: { liveStream: { name: publish.name, label: "My tool" } } };
```

- `publish(name)` creates an in-memory stream if none exists (dropped ~10 minutes after last live/watched or on restart; max 32 streams; never exposes a publish key) or publishes to an existing `oppi stream add` stream. It rejects if **Live Streams** is off, the name is invalid, or another publisher is active.
- Pipe FLV with H.264/HEVC, keyframes every 1–2 s, and no B-frames (see [Live streams](../live-streams.md#publish)).
- Call `api.details({ liveStream })` before work begins and return `details.liveStream` in the result. Stop your producer when `publish.ended` settles or at the turn's end (`GenerationTask` `onYield` hook). `viewers(name)` is the devices watching now.
- `onWatchers(name, listener)` calls `listener(watchers)` with the devices watching plus local readers, soon after the call (never during it) and then at each change; it returns the call that stops it. It follows the name through publishes, pauses and the stream's removal, so a producer that publishes again keeps it. Stop capturing and encoding at 0 and keep the publish open (an in-process publish has no idle timeout); at the next watcher, capture again and send a keyframe first (`-force_key_frames 'expr:if(isnan(prev_forced_t),1,gte(t,prev_forced_t+2))'` makes the first frame after a pause of 2 s or more one). Stop the listener when the producer stops: nothing else does.
- `publish.ended` with `closed` means the server let go (the stream was stopped from the app, or the server is stopping): a producer that should keep going publishes again with backoff; `removed` and `off` are the owner's choice, so stop.
- Plugin publishes are attributed to the calling session and trigger **Live Stream Started** once per session and stream ([Who started a stream](../live-streams.md#who-started-a-stream)).

### Show work you watch

To stream work performed by *other* tools (such as an MCP browser or code mode script), observe `ToolTask` hooks (which see nested calls via `call.parent`) and attach the stream to the currently running row:

```ts
const streams = await oppiHost().sessionLiveStreams(api, context);
const callId = streams?.showOnRunningCall({ name: "browser", label: "Browser" });
```

- Returns the active call's ID, or `undefined` if no call is running. Calling it again moves the live view to the newest matching row. Equivalent to [`oppi stream show <name>`](../live-streams.md#turn-it-on).
- To preserve the stream on the stored result after reconnects, add `details.liveStream` in an `afterTool` hook for `callId`.
- Complete examples: [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser) and [`live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender).

## Loading rules

- **Discovery order:** built-ins → `~/.pi/agent/plugins/` (folders or `<name>.server.ts` single files) → enabled user-scope Pi packages with a top-level `server.ts` or `"chord": { "plugins": [...] }` in `package.json`. Project `.pi/extensions` are never loaded as plugins.
- **Reloading:** plugins load at startup, on `oppi extensions reload`, and on `/reload`. Running tool calls finish on old code; a broken plugin keeps its previous working code and reports its error.
- **Session scope:** enabled plugins with `selection: "default"` (the default) load in every durable session matching their `runtimes`. Plugins with `selection: "named"` load their tools and chat views only where a saved [Agent](../agents.md#tools) explicitly names them in `capabilities.plugins`, and are dropped when a child session without a saved Agent copies its parent. Saved Agents always load only the plugins they list.
- **View messages:** when a chat view action calls `conversation.submit({ text, requestId }, context)` ([Chat views](views.md#rules-for-chat-views)), the server stamps a `view` message origin (`{ kind: "view", sessionId, name, intent: "message", view }`) and prefixes a model-only header (`From the <name> view:`) hidden from display by `textOffset`. The app draws it as a message from the view with no session link, never as the person's own bubble.
- **Allowed imports:** `server.ts` may import only `oppi/v1`, `oppi/v1/schema`, `node:*`, files inside its own folder, and packages listed in its own `dependencies`/`optionalDependencies` (never `@earendil-works/*`). Type-only imports (`import type`) are exempt. Include `server.ts` and all local imports in `package.json` `files`.
- **Name collisions:** duplicate extension, tool, command, or view names fail the newcomer—except an owner plugin may override a non-core built-in by reusing its extension or tool name.
- **Toggle or remove:** `oppi extensions enable|disable <name>` turns a plugin on or off (disabling one of your plugins unloads its code completely until enabled again); `oppi extensions remove|restore <name>` unloads or restores a built-in completely.
- **Prompt preview:** the **Extensions** page displays a prompt section's text only when its `render` is synchronous and ignores `input`/`context`.
