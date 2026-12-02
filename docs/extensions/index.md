# Extensions in Oppi

How to make a Pi extension work well in Oppi. For the extension API itself (package layout, hooks, tools, TUI rendering), read Pi's docs: [Pi extensions](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/extensions.md) and [Pi packages](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/packages.md).

- [Native UI](native-ui.md): prompts and Pi widgets
- [Attachments](attachments.md): images, audio, video
- [Plugins](plugins.md): extensions for durable sessions
- [Views](views.md): native sidebar, Settings, and chat drawer pages
- [Data sources](data-sources.md): live data a plugin offers to charts, tables, maps, and audio cards

To turn extensions on and off as a user, see [Settings](../settings.md#extensions).

## What Oppi loads

| Session | Loads |
|---|---|
| Classic host session | Every Pi extension Pi resolves for the session's folder (`~/.pi/agent/extensions/`, `.pi/extensions/`, `settings.json` paths, installed packages), plus Pi's built-in `mcp`, `codemode`, and `tool-search` |
| Classic sandbox session | Only extensions that declare the sandbox runtime or that the workspace opts in ([Host extensions](../sandbox.md#host-extensions)) |
| Durable session | [Plugins](plugins.md), not Pi extensions |
| Oppi Mirror | Whatever the terminal's own Pi loads |

While the server's **Durable Sessions** setting is on (it is off by default), new sessions are [durable](../sessions.md#durable-sessions) unless started on Classic, so an extension reaches them only with a plugin beside it. Classic gets fixes only.

Oppi never runs `pi install` and installs no extension by itself. A project's `.pi/extensions` load only when the project is [trusted](../mcp.md#project-trust).

A Pi package whose extensions touch nothing on the host, such as one whose only tool asks the user, can declare `"oppi": { "classicRuntimes": ["host", "sandbox"] }` in its `package.json` to load in sandbox sessions.

## Make an extension work on a phone

Build a normal Pi extension first. Then make its user-facing parts structured enough for Oppi to render without a terminal.

**Do:**

1. Test in terminal Pi and in an Oppi workspace.
2. Keep tool `content` short for the model. Put readable output in `details.expandedText` with a `details.presentationFormat`.
3. Return generated images and video as [stored attachments](attachments.md). For PDFs and other files, return a path or link.
4. Give custom widgets a text fallback.

**Do not:**

- Use `ctx.ui.custom()` for a decision the user must make on the phone. Use `ctx.ui.ask()`, `select()`, `confirm()`, `input()`, or `editor()`.
- Rely on `renderResult()` without `details.expandedText`. Oppi does not run TUI render hooks.
- Put base64 media or long logs in Markdown or a collapsed summary.
- Depend on ANSI colors or terminal-only glyphs. Branch on `ctx.mode === "tui"` for those.

The full list of what each `ctx.ui` call becomes is in [Native UI](native-ui.md#mapping-from-pi-apis).

**Approval prompts** belong to extensions. An extension intercepts `tool_call` or another Pi event and asks with `ctx.ui.confirm()` or `ask()`; Oppi renders the prompt and returns the answer. Oppi adds no approval layer of its own.

## Tool output

Oppi reads the normal Pi tool result and looks for structured `details`:

```typescript
return {
  content: [{ type: "text", text: "Created release notes." }],
  details: {
    expandedText: "# Release notes\n\n- Added mobile extension defaults",
    presentationFormat: "markdown",
  },
};
```

| `details` field | Effect |
|---|---|
| `expandedText` | The text shown when the user expands the tool row |
| `presentationFormat` | `markdown`, `json`, `diff`, `org`, `terminal`, or `code` (with `language` or `filePath`, and optional `startLine`) |
| `media`, `image`, `audio` | [Stored attachments](attachments.md) |
| `liveStream` | `{ name, label? }`: a [live stream](../live-streams.md) of the session's server that shows the tool's work. While the turn runs, the chat shows it live under the newest row that names it, with **Open**. A plugin publishes one with `oppiHost().liveStreams` ([Stream a tool's work live](plugins.md#stream-a-tools-work-live)), and may name it on another tool's running row ([Show work you watch](plugins.md#show-work-you-watch)); any tool may name a stream another program publishes. |

Without `expandedText`, Oppi parses the tool's text as JSON, a diff, Markdown, or plain text. Double-tapping a row opens the full-screen reader, whose **Raw** view keeps every argument and the full output.

### Collapsed rows

A tool row's one-line summary comes from the first source that applies: Oppi's built-in renderers, then a sidecar in `~/.pi/agent/mobile-renderers/*.ts`, then generic rendering from `content` and `details`.

A sidecar is a default-exported object keyed by the exact Pi tool name:

```typescript
export default {
  run_thing: {
    inputPresentation: { fields: { command: { role: "command", language: "shell" } } },
    outputPresentation: { kind: "terminal" },
    renderCall(args) {
      return [{ text: "$ ", style: "bold" }, { text: String(args.command ?? ""), style: "accent" }];
    },
    renderResult(details, isError) { return []; },
  },
};
```

| Field | Values |
|---|---|
| `inputPresentation.fields.<name>.role` | `code` (with `language`), `command`, `filePath`, `fileContent`, `edits` (an array of `{ oldText, newText }`) |
| `outputPresentation.kind` | `terminal`, `fileContent`, `diffOfEdits`, `interactive` |
| `outputPresentation.provenance` | `requested` (the input's content) or `result` (the tool result's), for the file kinds |

`details.outputPresentation` on a result wins over the sidecar's declaration.

## Event channels

Plain Pi has no listener for these `pi.events` channels, so an emit there does nothing.

### Provider quota

A globally enabled extension can add a provider's quota to **Model Providers**, the model picker, `oppi quota`, and `oppi models`. Register the provider with Pi, then emit a declaration inside the extension factory:

```typescript
pi.events.emit("oppi:provider-quota:v1", {
  providerId: "example-cloud",       // a provider this extension registered
  displayName: "Example Cloud",
  async fetch({ signal, getAuth }) {
    const auth = await getAuth();    // the provider's Pi request auth; never a refresh token
    if (!auth?.apiKey) return { authenticated: false, windows: [] };
    const response = await fetch("https://example.invalid/usage", {
      headers: { Authorization: `Bearer ${auth.apiKey}` }, signal,
    });
    const usage = await response.json() as { usedPercent: number; resetAt: number };
    return {
      authenticated: true,
      windows: [{
        key: "five_hour", shortLabel: "5h", title: "5-hour",
        usedPercent: usage.usedPercent,          // 0–100
        limitWindowSeconds: 18_000,
        resetAt: usage.resetAt,                  // Unix seconds, or null
        includeWeekdayInReset: false,
      }],
    };
  },
});
```

- `fetch` runs only when a client asks for quota, with a 10-second deadline. Honor `signal` and cache upstream responses yourself.
- A result holds up to 12 windows. Optional fields: `planType`, `credits: { hasCredits, unlimited, balance }`, `prepaidBalanceCents`, and `error`.
- Declarations load only from global Pi resources, not project extensions. Two declarations for one ID are both ignored.
- An extension that registers a provider ID replaces that ID's built-in quota adapter, so a custom token never reaches a built-in quota URL.

### Pending wake

Oppi stops a session that has been idle for the idle timeout. A classic extension that will wake its session later, such as one running a background job, reports its pending work to keep the session alive:

```typescript
pi.events.emit("oppi:pending-wake:v1", { source: "my-extension", count: runningJobs.size });
```

Emit again whenever the count changes, and emit `count: 0` from `session_shutdown`. A server restart ends that work: persist what you started and tell the agent on the next `session_start`, or pass `survivesRestart: true` if your extension resumes its wait by itself. Durable sessions do not use this channel.

## Reference extensions

The packages in [`server/plugins/`](https://github.com/duh17/oppi/tree/main/server/plugins) each hold a classic Pi extension and its durable plugin: `ask` (`ctx.ui.ask()` with a terminal fallback), `subagents` (a launch tool with a status widget), `background-jobs` (jobs and the pending wake channel), and `auto-name` (a hook). Link one into `~/.pi/agent/extensions/` or run `pi -e <path>`.

Live-stream plugins in [`pi-extensions/`](https://github.com/duh17/oppi/tree/main/pi-extensions) (link into `~/.pi/agent/plugins/`): [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser) streams a browser driven by Chrome DevTools MCP or `agent-browser`, and [`live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender) streams Blender's 3D viewport via Blender MCP. Both use `ToolTask` hooks and `oppiHost().sessionLiveStreams`.
