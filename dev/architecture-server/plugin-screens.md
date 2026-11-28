# Plugin screens

A built-in plugin can add a sidebar entry whose pages are list screens the app draws generically. MCP Servers, Skills and Dictation Dictionary use it, with no app screen of their own.

## Owners

- `server/src/plugin-screens.ts` (`oppi/v1`): the `Sidebar` registry, `defineScreen` (a `local` Chord object per `{ scope, page }` with a `page` document and an `act` method), and `checkScreenPage`, the one vocabulary and budget check (64 KB a page, 200 rows a section, page ids three segments deep).
- `PluginHost` composes `Sidebar` in its core facet: built-ins' entries only, by `order`. A facet that contributes only to `Sidebar` has no extension; sessions and the extension lists never see it.
- `server/src/screens-stream.ts` owns `WS /screens/stream`: one watch per page, the first value whole, then `diffRevisions` ops against the last value sent.
- `/server/info` lists `sidebar` and `capabilities.screens` (`routes/identity.ts`) without waiting; the stream loads plugins on demand. `v` stays 1 (older apps list entries only while it equals theirs); watches name at most `max`.
- A `markdown` row's data is files in its `folder`; `PluginScreenMarkdownCell` rereads them on a new `rev`.
- An entry's `feature` names its server switch (`server-features.ts`); `ScreensStreamMux.featuresChanged` ends watches a save turns off. Scope `server` is the sidebar row; `workspace:<id>` is opened from Workspace Settings by that `feature`. A `settings` entry is listed in Settings by scope and `topic`, not the sidebar.
- `server/plugins/mcp-screen`: MCP Servers over `oppiHost().mcp()`. `server/plugins/skills-screen`: Skills over `oppiHost().skills()`. `dictionary-screen`: over `oppiHost().dictionary()`.
- Apple: `PluginScreenStream`, `PluginScreenReplica` (`ChordDelta`), and `PluginScreenViewController` on `ListScreenController`; the sidebar root (`showsHost`) leads with the host row. An item's `file` opens through `HostFileScreen`, which picks the viewer by the edit origin the server names.

## Invariants

- Swift draws from protocol data only. `scripts/plugin-screen-guard.ts` fails a `PluginScreen*` file that names an entry from `protocol/screens.json`; native screens reach an entry by `ServerConnection.pluginEntry(for:scope:)`.
- One integer versions the vocabulary. A new row kind needs two real screens and a fixture; an unknown kind draws as an update notice.
- Pages are projections: nothing is persisted, and a watch has no cursor. An `act` without a result fails and is never resent; one running when its page is unwatched still finishes.
- A dropped socket never fails its read. Both ends ping it (`startServerPing`; `PluginScreenStream` with `WebSocketPingDeadline`); the app also pings on a new watch and at foreground, replaces a socket on a missed pong or failed send, closes it in the background, and bounds `act`. A page still loading after `loadingDeadline` offers Retry.

## Tests

- Server: `screens-stream.test.ts`, `mcp-screen.test.ts`, `dictionary-screen.test.ts`, `screens-fixtures.test.ts`.
- Apple: `PluginScreenProtocolTests`, `PluginScreenStreamTests`, `PluginScreenViewControllerTests`.
- E2E: `PluginScreenE2ETests` against a native server (`e2e.sh --native`).
