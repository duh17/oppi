# Plugin screens

Plugins (built-in or owner) contribute generic views rendered natively by the app at app-owned placements (sidebar, Settings, server menu, chat). Built-ins include server pages (`mcp`, `skills`, `dictionary`, `metrics`, `usage`) and durable chat views (`background-jobs`, `subagents`, `live-streams`).

## Owners

- `server/src/plugin-views.ts` (`oppi/v1`): `defineView`, placements, `Views` registry, `/server/info` `viewListings`, chat index (`CHAT_INDEX_ID`), `viewEnabled` (extension switch + chat runtime), `ViewSessions`, and the single Chord object serving every view (`load`, redraw, errors as `failed` pages). No other file defines a Chord view object.
- `server/src/plugin-screens.ts`: page vocabulary, `ROW_KINDS` (validation beside text floor), collections (`collectionProblem`, `menuProblem`, `switcherProblem`), `screenPageToSend` (floors + budgets), `screenPageText` (`oppi view show`); a tiles section's item links validate via `pinLinkProblem` (`pane-link.ts`).
- `server/src/plugin-server-docs.ts` (`defineServerDoc`): plugin state in `<dataDir>/plugins/<plugin>/<kind>.json`; `PluginHost`'s `ServerDocs` registry binds each to its plugin.
- `server/src/cli/commands/view.ts`: `oppi view show` and `oppi view run`.
- `PluginHost` composes `Views` in its core facet (chat index first) so watched pages survive plugin reloads (`viewsReloaded`). View-only plugins have no extension switch. `SessionManager.setPluginEnabled` triggers `viewSwitchesChanged`.
- `server/src/view-sessions.ts`: `session:<id>` admits via `admitSessionRoute`; only bound durable sessions provide a `conversation` target.
- `server/src/screens-stream.ts` (`WS /screens/stream`): one watch per page (full first snapshot, then `diffRevisions` ops). `ScreensStreamMux.featuresChanged` terminates watches when feature switches or listings change (`onSettingApplied` / reload emits `features_changed`).
- `/server/info` (`routes/identity.ts`) separates `sidebar` (sidebar + Settings), `serverMenu`, `chat` (`opens`, `size`), and `capabilities.screens` (`v`, `entries`).
- `markdown` rows read files in `folder` or live documents (`loadsLiveData`; [chart blocks](../vega-lite-views.md#data-and-live-documents)) via `PluginScreenMarkdownCell`.
- Apple: `PluginScreenStream`, `PluginScreenReplica`, `PluginScreenViewController` (collections in `+Collections`; `PluginScreenEditOrder`; per-device folds and switcher choice in `PluginScreenDeviceMemory`), and `HostSwitcherDestination.menuItems`.

## Invariants

- Swift renders from protocol data only: `scripts/plugin-screen-guard.ts` forbids referencing view IDs from `protocol/screens.json` in app files.
- `sidebar` never includes `serverMenu` or `chat` views (older apps list every `sidebar` entry there).
- Plugin code sees no Chord object and imports no server source (`plugin-server-imports`, `plugin-facet-imports.ts`). Owner views cannot take `oppi.*` IDs, duplicate IDs, `feature`, or `serverMenu` (`ownerViewsProblem`).
- Vocabulary is versioned by one integer; new row kinds must be additive with a text floor, fallback rendering for older apps, and a fixture.
- An entry's action (`ViewAction.entry`, required for every `menu` action by `viewPageLent`), on any page of its view, and an action an item named on that page (`claimed`), runs only for a row or section on `LivePage.shown`, with values one of its entries carries (`chosen`), and `run` gets only that target; a page naming one elsewhere fails (`viewPageLent`). Edit's `order` goes only to `shown.edit.action`, in reorderable sections' ids (`orderProblem`). Detail rows are one level deep with page-unique IDs, counted in their section.
- Collection fields are additive (older apps draw rows), so `SCREENS_VERSION` stays 1.
- Chat views and the chat index serve `session:<id>` only; the index passes `ViewAt.summary = true` to `load`/`watch`. Classic chats return an empty index and `gone` for chat views.
- Pages are stateless projections (no persistence, no cursor, no action retries; in-flight actions finish after unwatch). Both ends ping the socket; slow first loads show Retry after `loadingDeadline`.

## Tests

Server: `screens-stream.test.ts`, `view-collections.test.ts`, `plugin-server-docs.test.ts`, `durable-example-plugins`, `*-screen.test.ts`, `screens-fixtures`. Apple: `PluginScreen*Tests`, `HostSwitcherDestinationTests`. E2E: `PluginScreenE2ETests` (`e2e.sh --native`).
