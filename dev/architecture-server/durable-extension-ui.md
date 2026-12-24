# Durable extension UI

Direction: the app's cards and dialogs stay, as does the shared card shape (`transcript-card.ts`). In Pi Roam, questions and requests are Roam's own, and `oppi-roam` shows them in the chat and the Inbox. `oppi/v1` and the built-in plugins here belong to the Oppi server alone.

Part of [Oppi server architecture](../architecture-server.md). Convention for durable plugins' dialogs, persistent notification slots, transcript cards, and background jobs.

## Requests

- Replay-safe tools call `requestUI(api, request, context)` from `oppi/v1` (`server/src/oppi-v1.ts`) with a deterministic id (e.g. `durable-ui:${api.taskId}`), return `{ park }` (sleeps on `oppi.ui-answer` until `timeoutAt` without holding a process), and set `cancel: withdrawUI`. Methods: `ask`, `select`, `confirm`, `input`, `editor`.
- Open requests live in `oppi.extension-ui` (`taskId`, `request`); always use `requestUI`, never raw `tx.doc` writes. `DurableUIProjection` watches via `watchDoc` and emits standard backend events without branching on extension/tool/widget names.
- `answerUI` commits signal delivery and request removal atomically (first answer wins; ended/aborted calls refuse). Native `ask` allows one call per model turn. Startup restores pending UI before resuming; Stop marks calls aborted before `cancelAllUI`.

## Persistent state

`notifications` in `oppi.extension-ui` holds replacement slots (`setStatus`, `setWidget`, `setWorkingMessage`, `setWorkingIndicator`, `setWorkingVisible`) keyed per slot. Always clear by writing an empty replacement—never delete the key—so reconnecting clients clear stale state (`background-jobs` pill, `sql-explorer` `widget:data`).

- **Composer suggestions:** `suggestions` in `oppi.extension-ui` (`{ after, items }` or `{ request, items }`), written via `oppiHost().composerSuggestions` (`setComposerSuggestions`: ≤3 one-line items ≤100 chars; `{ after }` requires newest entry and no pending dialogs; `{ request }` requires a pending single-question `ask` with custom allowed or `input`). `DurableBackend` drops stale sets via `dropStaleComposerSuggestions`; settling/cancelling clears its set atomically (`clearUIRequest`/`cancelAllUI`). Subagents get no slot; clients read `suggestions` (`[{ text }]`) plus optional sibling `suggestionsRequest` from `DurableUIClientDoc`. Extensions observe live dialog arrivals via `defineExtension({ onUIRequest })` (best-effort, not replayed on attach/restart), dispatched by `DurableBackend` from `DurableUIProjection`; `composer-suggestions` fills turns in `afterRun` and asks in `onUIRequest`.
- **Working words:** watches `pi.live` and publishes a working message, cleared when idle (one task per attachment).
- **Subagent pill:** `oppi.subagent-widget` (`widget.ts`) tracks `oppi.subagents` plus child `pi.live`/`oppi.extension-ui` documents (no timers) to feed `subagents/view.ts`. Attach calls `ensureSubagentWidget` (`subagents/contract.ts`); Stop/Dismiss: `oppiHost().stopSubagent`/`childSessions`.

## The `oppi/v1` surface

- `tsconfig.v1-types.json` emits `oppi/v1` declarations (`tests/plugin-types.test.ts`).
- `oppi-v1.ts` uses explicit named exports only (no `export *`); `tests/plugin-v1-exports.test.ts` pins exports by upstream package so Chord/pi-durable changes fail explicitly.

## Transcript cards

Entries without `model` carrying `data.card` (`TranscriptCard`, `sanitizeTranscriptCard`) render display-only (title, `at`, subtitle/status/body ≤4096 B, ≤8 fields ≤500 chars, accent, `output`; unknown keys dropped; `actions` ≤4 `pickModel` on `oppi.failure` only). History projects as `system` (`presentation.kind="custom"`); live append emits `entry:<id>`. Never sent to the model.

## Build and loading

- `server/plugins/package.json` (`chord.plugins`) lists built-ins in prompt order (`auto-name` is excluded and loads as an opt-in Pi package). `server/scripts/copy-plugins.mjs` copies `package.json` and classic Pi `.ts` files into `dist/plugins/`, never `server.ts` beside emitted `server.js`.
- Facets load through `plugin-host.ts` (never statically imported) so `oppi/v1` resolves. Server code reads shared constants from `contract.ts` (which never imports `oppi/v1`).
- Every server constructs `DurableHarness` (plugin screens and extension lists read it; see [Server durable](runtime.md#server-durable)).

## Background jobs

- Replaces CodingTools `bash` and adds `background_job__start/__cancel`. Each run is a conversation task claimed by a memo before execution so crashes report `interrupted` without rerunning; `SessionHost` tracks clean store closes to warn when processes may still run.
- Completion commits under `background-job:<id>` (`onAbort: "keep"`, ignored by `hasPendingWork`; wakes stopped sessions via `oppiHost().wakeSession`) and records a card in `oppi.input-cards` (excluded from editable queue and `get_messages`). Clients cannot use the reporter prefix.
- Last 64,000 chars go to task-scoped `oppi.background-job-output` (retired with the runner). Stop preserves background jobs. `background-jobs/view.ts` and `processes.ts` (`oppiHost().execPids`) own the Jobs chat view.

## Input-card output

Input cards may advertise `output: { kind: "terminal", offset, length, command?, truncated? }` (UTF-16 offsets, ≤64,000). `GET /workspaces/:workspaceId/sessions/:sessionId/input-card-output/:entryId` verifies ownership, ancestry, card match, and bounds (else 404) without resuming execution.

## SQLite explorer

`sql-explorer` runs `sqlite_schema`/`sqlite_query` (`replay: "safe"`) exclusively through `api.env.exec` as `sqlite3 -readonly -safe -noinit -json -- <path> <sql>` (`-noinit` prevents `~/.sqliterc` running before `-safe`) with timeout and output caps—never `node:fs` or in-process SQLite. It publishes no surface and writes only the cleared form of a legacy `widget:data` slot.

## Proof commands

From `server/`: `npm run check:server`, `npm test`, `npm run check:pack-contents` after a build.
