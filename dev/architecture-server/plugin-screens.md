# Plugin screens

Direction: the page vocabulary, `/screens/stream`, and the app's drawing stay. In Pi Roam, `oppi-roam` serves the stream, and other plugins reach the app through its registries ([README](../../pi-extensions/oppi-roam/docs/plugins.md#show-your-plugins-things-natively)). `defineView` and the built-in pages belong to the Oppi server alone.

Built-in and owner plugins contribute views the app renders natively at its placements (sidebar, Settings, server menu, chat, app place). Built-ins include server pages (`mcp`, `skills`, `dictionary`, `metrics`, `usage`, `pinned`) and durable chat views (`background-jobs`, `subagents`, `live-streams`).

## Owners

- `server/src/plugin-views.ts` (`oppi/v1`): `defineView`, placements, `Views`, `viewListings`, `CHAT_INDEX_ID`, `viewEnabled` (switch, runtime, and per-session `AgentDoc` selection for `selection: "named"`), `ViewSessions`, and the single Chord view object. Siblings: `plugin-view-conversation.ts` (`ViewConversation.submit` via `wakeSession` with server-stamped `view` origin) and `plugin-view-validation.ts` (`viewProblem`).
- `server/src/shared/plugin-screens.ts`: page vocabulary, `ROW_KINDS` (validation beside text floor), collections (`collectionProblem`, `menuProblem`, `switcherProblem`), `screenPageToSend` (floors + budgets), `screenPageText` (`oppi view show`); a tiles section's item links validate via `pinLinkProblem` (`pane-link.ts`).
- `server/src/plugin-server-docs.ts` (`defineServerDoc`): plugin state in `<dataDir>/plugins/<plugin>/<kind>.json`; `PluginHost`'s `ServerDocs` registry binds each to its plugin.
- `server/src/cli/commands/view.ts`: `oppi view show` and `oppi view run`.
- `server/src/pins-service.ts`: pins for `/pins` and `oppiHost().pins()` (`plugins/pinned`).
- `PluginHost` composes `Views` in its core facet (chat index first) so watched pages survive reloads (`viewsReloaded`). View-only plugins have no switch. The plugin switches (`DurablePluginSwitches`, `durable-plugin-switches.ts`) trigger `viewSwitchesChanged`.
- `server/src/view-sessions.ts`: `session:<id>` admits via `admitSessionRoute`; only bound durable sessions provide a `conversation` target.
- `server/src/screens-stream.ts` (`WS /screens/stream`): one watch per page (full first snapshot, then `diffRevisions` ops). `ScreensStreamMux.featuresChanged` terminates watches when feature switches or listings change (`onSettingApplied` / reload emits `features_changed`).
- `/server/info` (`routes/identity.ts`) separates `sidebar` (sidebar + Settings), `serverMenu`, `chat` (`opens`, `size`), `places`, and `capabilities.screens` (`v`, `entries`).
- `markdown` rows read files in `folder` or live documents (`loadsLiveData`; [chart blocks](../vega-lite-views.md#data-and-live-documents)) via `PluginScreenMarkdownCell`.
- Apple: `PluginScreenStream`, `PluginScreenReplica`, `PluginScreenViewController` (`+Collections`, `+Parts`, `+Sessions`; `PluginScreenEditOrder`; per-device folds and switcher choice in `PluginScreenDeviceMemory`), `HostSwitcherDestination.menuItems`, and `AppPlaceRouteViewController`.

## Invariants

- Swift renders from protocol data only: `scripts/plugin-screen-guard.ts` forbids view IDs from `protocol/screens.json` in app files.
- `sidebar` never holds `serverMenu`, `chat` or `place` views (older apps list it all).
- Plugin code sees no Chord object and imports no server source (`plugin-server-imports`, `plugin-facet-imports.ts`). Owner views cannot take `oppi.*` or duplicate IDs, `feature`, `serverMenu` or `appPlace` (`ownerViewsProblem`).
- One integer versions the vocabulary; new row kinds are additive, with a text floor, older-app fallback and a fixture.
- An entry's action (`ViewAction.entry`, required for every `menu` action by `viewPageLent`), on any page of its view, and an action an item named on that page (`claimed`), runs only for a row or section on `LivePage.shown`, with values one of its entries carries (`chosen`), and `run` gets only that target; a page naming one elsewhere fails (`viewPageLent`). Edit's `order` goes only to `shown.edit.action`, in reorderable sections' ids (`orderProblem`). Detail rows are one level deep with page-unique IDs, counted in their section.
- Collection fields are additive (older apps draw rows), so `SCREENS_VERSION` stays 1.
- Chat views and the chat index serve `session:<id>` only; the index passes `ViewAt.summary = true` to `load`/`watch`. Classic chats get an empty index and `gone` chat views.
- Pages are stateless projections (no persistence, cursor or action retries; in-flight actions finish after unwatch). Both ends ping the socket; slow first loads show Retry after `loadingDeadline`.

## Tests

Server: `screens-stream.test.ts`, `view-collections.test.ts`, `plugin-server-docs.test.ts`, `pin*.test.ts`, `durable-example-plugins`, `*-screen.test.ts`, `screens-fixtures`. Apple: `PluginScreen*Tests`, `HostSwitcherDestinationTests`. E2E: `PluginScreenE2ETests` (`e2e.sh --native`).
