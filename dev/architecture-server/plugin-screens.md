# Plugin screens

A plugin, built-in or the owner's, adds views: pages of rows the app draws generically, listed at a placement the app owns (sidebar, Settings, server menu, chat). MCP Servers, Skills, Dictation Dictionary, Usage and Server Metrics are views; `example-board` and `example-shelf` are chat views.

## Owners

- `server/src/plugin-views.ts` (`oppi/v1`): `defineView`, the placements, the `Views` registry, `viewListings` for `/server/info`, the chat index (`CHAT_INDEX_ID`), `viewEnabled` (the extension switch, and a chat's runtime), the `ViewSessions` port, and the one Chord object (`local` per `{ view, scope, page }`) that serves every view: loading, drawing again, and a throw as a `failed` page with the plugin in the log. No other file defines a Chord object for views.
- `server/src/plugin-screens.ts`: the page vocabulary, `ROW_KINDS` (each kind's check beside its text floor), `screenPageToSend` (checks, adds `sendsFloor` floors, budgets as sent) and `screenPageText` for `oppi view show`. `tiles` links follow `pinLinkProblem` (`pane-link.ts`).
- `PluginHost` composes `Views` in its core facet (the chat index first), each with its plugin's extension and runtimes, and serves the view object there, so a watched page outlives its plugin's reload (`viewsReloaded`). A plugin with only views has no extension and no switch. `SessionManager.setPluginEnabled` calls `viewSwitchesChanged`.
- `server/src/view-sessions.ts` (`SessionManager.viewSessions`, bound in `server.ts`): a `session:<id>` scope is any session `admitSessionRoute` admits; only a bound durable session is a chat view's target, with its conversation, read through its store at each draw.
- `server/src/screens-stream.ts` owns `WS /screens/stream`: one watch per page, the first value whole, then `diffRevisions` ops.
- `/server/info` (`routes/identity.ts`) lists `sidebar` (sidebar and Settings views, with `at`), `serverMenu` and `chat` (with `opens`, `size`) apart, and `capabilities.screens` (`v`, every served id in `entries`), without waiting.
- A `markdown` row's data is files in its `folder`, or a live document (`loadsLiveData`; [chart blocks](../vega-lite-views.md#data)) drawn by `PluginScreenMarkdownCell`.
- A placement's `feature` is its server switch; `ScreensStreamMux.featuresChanged` ends watches no longer offered, after a feature save or an `announce` (a listing or extension switch moved). `workspace:<id>` scope exists for a placement with `workspace`. A view's `changed()`, a saved setting (`onSettingApplied`) and a reload re-check the listings; a change emits `features_changed`.
- `server/plugins`: `mcp-screen`, `skills-screen`, `dictionary-screen`, `metrics-screen`, `usage-screen`, each a `defineView` over its `oppiHost()` service; `example-board`, `example-shelf`.
- Apple: `PluginScreenStream`, `PluginScreenReplica`, `PluginScreenViewController` (one clock per shown page). `PlaceTilesView` draws every tile. `HostSwitcherDestination.menuItems` puts the server's `serverMenu` views among the native items by `order`, or keeps the native menu for a server that sends none.

## Invariants

- Swift draws from protocol data only. `scripts/plugin-screen-guard.ts` fails an app file that names a view id from `protocol/screens.json` (and a `PluginScreen*` file that names its last word).
- `sidebar` never holds a server-menu or chat view: an app from before placements lists every entry there.
- Plugin code sees no Chord object and imports no server source (`plugin-server-imports`). An owner facet is checked as it loads (`plugin-facet-imports.ts`).
- An owner plugin's view never takes an `oppi.` id, another plugin's id, or `serverMenu`: its load error (`ownerViewsProblem`).
- One integer versions the vocabulary. A new row kind is additive: a text floor beside its check, two real screens and a fixture.
- A `fallback` travels when authored, or computed for a kind newer than the floor (`tiles`). An app draws it for an unknown kind, or a known one with an unreadable field.
- An action an item has named on a page runs only for an item, with values from the sent page (`LivePage.shown`, `itemActions`), never the app's, until the page closes.
- Detail rows: one level, page-unique ids, counted in their section.
- A chat view and the index serve only `session:<id>`. The index lists each offered chat view whose `load` answers, by `order` then id, each item an `oppi://panel` link; it calls their `load` and `watch` with `ViewAt.summary` set. A Classic chat's index is empty and its chat views end `gone`.
- Pages are projections: nothing is persisted, a watch has no cursor, and an `act` is never resent; one running when its page is unwatched still finishes.
- A dropped socket never fails its read: both ends ping it, and a page still loading after `loadingDeadline` offers Retry.

## Tests

- Server: `screens-stream.test.ts` (stream, view host, chat views), `durable-example-plugins` (chat views over real sessions), `mcp-screen`, `skills-screen`, `dictionary-screen`, `metrics-screen`, `screens-fixtures`.
- Apple: `PluginScreenProtocolTests`, `PluginScreenStreamTests`, `PluginScreenViewControllerTests`, `HostSwitcherDestinationTests`.
- E2E: `PluginScreenE2ETests` (`e2e.sh --native`).
