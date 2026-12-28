# Extensions in Oppi

> **For an Oppi server.** Nothing on this page loads in Pi Roam, which has plugins of its own: [Your plugin in the Oppi app](../../pi-extensions/oppi-roam/docs/plugins.md).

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

Oppi never runs `pi install`. As in Pi, a host session start installs missing packages that Pi's settings list; a project's own list counts only when the project is trusted. A sandbox session does not install the packages its workspace lists. The app's lists of prompts, Skills, and extensions show only what is installed. A project's `.pi/extensions` load only when the project is [trusted](../mcp.md#project-trust).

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
    icon: "hammer",
    inputPresentation: { fields: { command: { role: "command", language: "shell" } } },
    outputPresentation: { kind: "terminal" },
    renderCall(args) {
      return [{ text: "$ ", style: "bold" }, { text: String(args.command ?? ""), style: "accent" }];
    },
    renderResult(details, isError, output) { return []; },
  },
};
```

`renderResult` gets the result's `details`, whether it failed, and its text as the model read it (`output`), in a live chat and in history alike.

| Field | Values |
|---|---|
| `icon` | An SF Symbol name the tool's rows lead with, in script calls and where a row shows no glyph of its own. Oppi's own icon for a tool it knows wins; yours replaces the generic MCP icon. |
| `inputPresentation.fields.<name>.role` | `code` (with `language`), `command`, `filePath`, `fileContent`, `edits` (an array of `{ oldText, newText }`) |
| `outputPresentation.kind` | `terminal`, `fileContent`, `diffOfEdits`, `interactive` |
| `outputPresentation.provenance` | `requested` (the input's content) or `result` (the tool result's), for the file kinds |

`details.outputPresentation` on a result wins over the sidecar's declaration.

## Event channels

Plain Pi has no listener for these `pi.events` channels, so an emit there does nothing.

### Provider quota

A globally enabled extension can add a provider's quota to **Providers**, the model picker, `oppi quota`, and `oppi models`. Register the provider with Pi, then emit a declaration inside the extension factory:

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

An extension can also report quota for a provider it does not register when Pi already knows that provider (a built-in provider, a `models.json` provider, or one another extension registers). A quota-only source runs only when the provider is signed in, `getAuth()` resolves `undefined` so it never receives the provider's credentials, and it yields to the registering extension's source or a built-in quota adapter; it shows on the provider's existing row in **Providers**, the model picker, `oppi quota`, and `oppi models`. If an extension registers a provider ID that has a built-in quota adapter, that adapter is switched off and quota-only sources for that ID stay blocked.

### Provider prompt

An extension that registers a provider with its own `streamSimple` decides what prompt that provider's requests carry, so Oppi cannot list it in **Session Info**. Declare what you send: the panel then lists your sections with their source and size instead of Pi's, and **Whole prompt** reads them in the order you sent them.

```typescript
const sent = new Map<string, { key: string; group?: string; source?: string; text: string }[]>();

pi.registerProvider("anthropic", {
  streamSimple(model, context, options) {
    const sections = layout(context, model);       // your request's sections, in wire order
    sent.set(options?.sessionId ?? "", sections);
    return stream(sections);
  },
});

pi.events.emit("oppi:provider-prompt:v1", {
  providerId: "anthropic",                         // a provider this extension registered
  name: "Anthropic (Trenchcoat)",                  // what the panel calls it; defaults to the id
  sections: (sessionId) => sent.get(sessionId ?? ""),
});
```

- `sections` runs only when a client opens the Session Info panel. Keep the last request's sections in memory and return them: do no work there.
- Its rows are `{ key, group?, source?, text }` in the order the request carries them. `key` names the row, `source` is where the text comes from, and `text` is exactly what you sent. Up to 64 rows, each key once. Return `null` or nothing until the first request.
- `group` files the row under the panel group that adds that part of the prompt: `agents` (the AGENTS files), `skills`, `oppi` (Oppi's own texts) or `extensions`, so a section is listed once, with its source, and the groups still add up to the prompt. Anything else, absent included, is `base`, the base prompt. A group Oppi does not know makes the whole report unreadable, so it reads as not reported.
- Reported rows are the prompt the model got, so the panel lists them instead of Pi's sections, and the window's **System prompt** figure counts them. Only the session's owner sees them, after the same pairing as any other panel content, and nothing Oppi does changes a byte of what you send.
- Until the first request, the panel lists Pi's sections and adds one line under them: `Rewritten by <name>, not reported`. It names the extension when one load has declared for that provider, and the provider itself when several have, because Oppi cannot tell which one streams this session. An extension that overrides a provider's stream without declaring shows the same line, named by the provider.
- Declarations are kept per extension load: one per session's runtime, and one for the server's provider catalog. A reload replaces its own load's declaration and leaves another session's alone, so two sessions of one extension each read their own report. The server keeps a provider's newest loads and forgets a session's when its runtime goes away.
- Where a declaration is checked against what the extension registered: the catalog (which durable sessions read) ignores a declaration for a provider that extension did not register. A classic session's declaration is read only for a provider that same session's runtime streams itself, so it cannot name a provider the session does not override — but Oppi does not check there *which* extension registered it.
- `sessionId` is the one your `streamSimple` receives as `options.sessionId`. A classic session loads the declaration with that session's extensions; a durable session reaches the provider through the server's shared catalog, where the declaration loads too.

### Pending wake

Oppi stops a session that has been idle for the idle timeout. A classic extension that will wake its session later, such as one running a background job, reports its pending work to keep the session alive:

```typescript
pi.events.emit("oppi:pending-wake:v1", { source: "my-extension", count: runningJobs.size });
```

Emit again whenever the count changes, and emit `count: 0` from `session_shutdown`. A server restart ends that work: persist what you started and tell the agent on the next `session_start`, or pass `survivesRestart: true` if your extension resumes its wait by itself. Durable sessions do not use this channel.

## Reference extensions

The packages in [`server/plugins/`](https://github.com/duh17/oppi/tree/main/server/plugins) each hold a classic Pi extension and its durable plugin: `ask` (`ctx.ui.ask()` with a terminal fallback), `subagents` (a launch tool with a status widget), `background-jobs` (jobs and the pending wake channel), and `auto-name` (a hook). Link one into `~/.pi/agent/extensions/` or run `pi -e <path>`.

The live-stream plugins `live-browser` and `live-blender` are listed in [Plugins](plugins.md#examples); both use [`ToolTask` hooks and `oppiHost().sessionLiveStreams`](plugins.md#show-work-you-watch).
