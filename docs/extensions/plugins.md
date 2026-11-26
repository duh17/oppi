# Plugins

A plugin is an extension for [durable sessions](../sessions.md#durable-sessions). Classic sessions and terminal Pi run a package's classic `index.ts` and never its plugin. A plugin's code runs in the Oppi server process with your permissions. It is not sandboxed, even for sandbox sessions.

## Try one

1. Turn on **Server Settings → Durable Sessions**.
2. Put the plugin in `~/.pi/agent/plugins/<name>/` and run `oppi extensions reload`. `oppi extensions list` shows its row, its tools, and any load error.
3. Start a durable session: in Quick Session, tap the **Classic** pill to make it **∞ Durable**.

## Layout

A plugin is a folder with a `package.json` whose `name` is the plugin's, and a `server.ts` whose default export is a facet. It follows [Chord's plugin guide](https://github.com/earendil-works/pi/blob/main/packages/chord/docs/plugin-authoring.md). One folder can hold both entries of a feature:

```text
my-feature/
  package.json   { "name": "my-feature", "type": "module", "pi": { "extensions": ["./index.ts"] } }
  server.ts      the plugin (durable sessions)
  index.ts       the classic Pi extension (classic sessions, terminal Pi)
```

Tools, tasks, hooks, and documents are pi-durable's; its [README](https://github.com/earendil-works/pi/tree/main/packages/durable#readme) is their reference. `oppi/v1` re-exports that authoring API (`defineTool`, `defineTask`, `hook`, `section`, `defineDoc`) and adds `defineFacet`, the `Extensions` registry, and Oppi's host API. `oppi/v1/schema` holds pi-schema's builders.

## Examples

Oppi ships four example plugins, off until you turn one on with `oppi extensions enable <name>`:

| Plugin | Shows |
|---|---|
| [`example-release-notes`](https://github.com/duh17/oppi/tree/main/server/plugins/example-release-notes) | A tool that runs a command in the session's environment |
| [`example-bookmarks`](https://github.com/duh17/oppi/tree/main/server/plugins/example-bookmarks) | Two tools that keep state in a durable document |
| [`example-board`](https://github.com/duh17/oppi/tree/main/server/plugins/example-board) | A panel with a pill, a drawer, and a button that saves ([A panel plugin](native-ui.md#a-panel-plugin)) |
| [`example-shelf`](https://github.com/duh17/oppi/tree/main/server/plugins/example-shelf) | A panel of [tiles](native-ui.md#tiles), drawn by a hook |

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

export default defineFacet((_host, self) =>
  self.contribute(Extensions, defineExtension({ name: "example-release-notes", runtimes: ["host", "sandbox"], tools: [releaseNotes] })),
);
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
| `oppiHost().surfaces(api.env)` | The chat's surface loop, for [panels](native-ui.md#panels-version-2) |
| `oppiHost().sessionSurfaces(api, context)` | The same, from a hook or task, which has no `api.env` |
| `oppiHost().sessionName(api, context)` | `sessionId`, `get()`, and `set(name)` for the session's name |
| `oppiHost().sessionActivity(api, context)` | Read only: `{ sessionId, changedFiles, children }`, the files its `edit` and `write` calls named and its subagent sessions |

`requestUI` shows dialogs, `surface()` defines panels, and the `DurableUI` and `DurableInputCards` documents hold status, widgets, and transcript cards.

## Loading rules

- **Where Oppi looks:** its built-in plugins, then `~/.pi/agent/plugins/`, then your enabled user-scope Pi packages. A Pi package is a plugin when its top folder has a `server.ts`, or its `package.json` lists several in `"chord": { "plugins": ["./a", "plugins/*"] }`. A file `<name>.server.ts` directly in `~/.pi/agent/plugins/` is a single-file plugin. Project `.pi/extensions` packages are never loaded as plugins.
- **When:** at server start, on `oppi extensions reload`, and on `/reload` in a durable session. A running tool call finishes on its old code. A plugin that fails to load keeps its previous code and is reported; the others load.
- **Which sessions:** every durable session whose runtime the extension lists, once the plugin is enabled. An [Agent](../agents.md#tools) gets the plugins it names. A session picks up a newly enabled plugin the next time it attaches.
- **Shared modules:** `oppi/v1`, `oppi/v1/schema`, and the `@earendil-works` packages `pi-durable`, `chord`, `pi-ai`, and `pi-schema` resolve to the server's own copies. Ship `server.ts` and every file it imports in the package's `files`.
- **Names:** a name another plugin already has is a load error for the newcomer. The exception: your plugin replaces a built-in (other than file tools and project context) when it uses that built-in's extension name or one of its tool names.
- **Turn off, remove:** `oppi extensions disable <name>` and `enable <name>`; `oppi extensions remove <name>` stops a built-in from loading at all, and `restore <name>` brings it back.
- **Prompt sections:** the **Extensions** page shows a section's text only when its `render` is synchronous and returns a string without reading its `input` or `context`.
