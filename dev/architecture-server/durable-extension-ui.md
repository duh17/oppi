# Durable extension UI

Part of [Oppi server architecture](../architecture-server.md). The convention for durable extensions' dialogs, persistent UI, and transcript cards; it adds no slash commands, terminal components, or protocol fields.

## Requests

- Native implementations are plugins (`server/plugins/<name>/server.ts`). Inside a replay-safe tool, call `requestUI(api, request, context)` from `oppi/v1` (`server/src/oppi-v1.ts`, re-exporting `durable-extension-api.ts` and `durable-ui.ts`) with a stable id such as `durable-ui:${api.taskId}`; a rerun must reuse it. Methods: `ask`, `select`, `confirm`, `input`, `editor`. A relative `timeout` becomes an absolute `timeoutAt` on first publication.
- The tool returns `requestUI`'s `{ park }`, a sleep on the `oppi.ui-answer` signal until `timeoutAt` that holds no process; the woken run gets `{ response }`. Tools set `cancel: withdrawUI`.
- Each open request is one `oppi.extension-ui` document entry (`taskId`, `request`). Writers are trusted in-process code; use `requestUI`, never direct `tx.doc` writes. The field allowlist guards against accidents, not hostile writers.
- `DurableUIProjection` watches the document (`watchDoc`; custom documents are not in `viewState`) and emits the same backend events as `SdkUiBridge`; the extension UI state owner sanitizes and bounds them. No relay code tests extension, tool, status, or widget identities.
- `respondToExtensionUIRequest` goes through `answerUI`: one commit delivers the signal and removes the request, so the first answer wins; ended and abort-marked calls refuse.
- `ask` answers use the existing wire format; the native ask allows one call per model turn (a rerun of the same task is allowed).
- Startup restores pending UI before resuming the Harness. Abort and Stop mark the calls aborted first, then remove requests through `cancelAllUI`: only a call Stop left alive receives its `cancelled` answer.

## Persistent state

`notifications` in the same document is a map of replacement slots (`setStatus`, `setWidget`, `setWorkingMessage`, `setWorkingIndicator`, `setWorkingVisible`), one per key. Clear a slot by replacing it with an empty notification of the same method and key, never by removing it, so reconnect also clears stale client state. A plugin that drops a slot still clears it when it next writes (`background-jobs` pill, `sql-explorer` `widget:data`). Storage follows pi-durable's `pi.live` rule (a complete base whenever no working message shows).

- **Working words:** a background task watches `pi.live` and publishes only a working message, cleared while idle; the host ensures one task per attachment.
- **Subagent pill:** `oppi.sessions`' conversation-scoped task (`oppi.subagent-widget`, `widget.ts`) owns the children's rows, which the chat view `subagents/view.ts` draws. It follows documents (`oppi.subagents`, each child's `pi.live` and `oppi.extension-ui`), never a timer, and writes only when derived state changes; attach calls `ensureSubagentWidget` (`sessions/contract.ts`). Stop uses `oppiHost().stopSubagent`, refused for another chat's child. Cadence and invocation lifetime: `widget.ts`.

## Panels

- `surface()` (`durable-surface.ts`) keeps a panel's state per Session loop, so one module-level panel serves every chat.
- `SessionHost.surfacesFor` is `oppiHost().surfaces(env)`: the loop plus the conversation's reads and commits, one object per loop.
- Owner: `SessionSurfaces` (`session-surfaces.ts`), one per live Session, stopped with it; its `ExtensionSurfaceRuntime` runs publish, act, and patch. Clients draw the shape their `client_capabilities` declare. Neither names a plugin.
- Surfaces are memory only; never persist them. On attach, `DurableBackend.restoreSurfaces` syncs the panels selected extensions list in `surfaces`.
- `tsconfig.v1-types.json` emits `oppi/v1`'s declarations; exported types must be nameable from public exports (`tests/plugin-types.test.ts`).
- `oppi-v1.ts` names every export, upstream ones too, never `export *`; `tests/plugin-v1-exports.test.ts` pins the surface by declaring package, so a Chord or pi-durable bump that changes it fails there.

## Transcript cards

An entry with no `model` and a `data.card` (`TranscriptCard`, `sanitizeTranscriptCard` from `transcript-card.ts`, so classic trace reads do not load the durable runtime) is a display card: non-empty title, millisecond `at`, optional `subtitle`, `status`, `body` (≤4096 UTF-8 bytes), up to eight `fields` (≤500 chars), `accent` (`info`, `success`, `warning`, `error`); unknown properties are dropped. History projects it as a `system` event with `presentation.kind="custom"`; live append emits a notice `entry:<entry-id>`. Cards never appear in `get_messages` or model context.

## Build and loading

- `server/plugins/` is the built-in plugin root: its `package.json` `chord.plugins` lists the built-ins in install (prompt section) order, and each folder holds a feature's facet (`server.ts`), its classic entry when it has one, and shared code. `auto-name` is not listed: it loads as an opt-in Pi package. TypeScript emits `dist/plugins/`, and `scripts/copy-plugins.mjs` copies every `package.json` and the TypeScript of Pi packages, never a `server.ts` beside the emitted `server.js`.
- Every facet loads through the plugin host (`plugin-host.ts`), never a static import, because only it resolves `oppi/v1`. What the server reads of a built-in lives in its `contract.ts`, which imports nothing from `oppi/v1`. Tests import facets through the `oppi/v1` alias in `vitest.config.ts`.
- The durable import graph stays behind the lazy backend boundary: `SessionManager` loads the Harness only when `experimental.serverDurable` is on or a stored session is bound to a conversation.

## Background jobs

- The native extension replaces CodingTools bash and offers `background_job start/cancel`.
- Each execution is a conversation-owned task; a memo claims it before the shell starts, so a claimed, unfinished execution reports `interrupted` after a restart or shutdown and never reruns. `SessionHost` marks a clean store close (after killing invocations and sandbox work) and clears it on open; without that mark the report warns the process may still run.
- Reporting persists the result, then submits a follow-up under the stable `background-job:<id>` request id and finishes once admitted (pattern cited in `server.ts`). It is `onAbort: "keep"` input, which `hasPendingWork` ignores; `oppiHost().wakeSession` starts a stopped Session first. Clients cannot use the reporter namespace for `clientTurnId`.
- A card in `oppi.input-cards` (keyed by request id) marks the report as generated input: outside the editable queue and `get_messages`, drawn as a card in history.
- Output (the last 64,000 characters) goes into the task-scoped `oppi.background-job-output` document, retired with the runner, so it stays only in the transcript; the live tail is memory. Ordinary Stop preserves background jobs.
- `background-jobs/view.ts` owns the jobs chat view; `processes.ts` the process tree, rooted at `oppiHost().execPids` (the one reader of pi-durable's private `activeChildPids`). The classic `index.ts` keeps its v1 widget.

## Input-card output

An input card may advertise `output: { kind: "terminal", offset, length, command?, truncated? }` (UTF-16 offsets into the submitted text, length ≤64,000). Projection publishes only `{ kind, entryId, command?, truncated? }`. `GET /workspaces/:workspaceId/sessions/:sessionId/input-card-output/:entryId` (and the control equivalent) checks ownership, visible ancestry, the receipt/card association, and bounds; anything else is 404, and reading never resumes execution. Truncation is disclosed, never claimed recoverable.

## SQLite explorer

`sql-explorer` offers read-only `sqlite_schema`/`sqlite_query` (`replay: "safe"`). Every query runs through `api.env.exec` as `sqlite3 -readonly -safe -noinit -json -- <path> <sql>` (`-noinit` because `~/.sqliterc` runs before `-safe`) with a timeout and output cap, never `node:fs`, `node:child_process`, or in-process SQLite. The tool result (a markdown table) is the whole answer, shown as an ordinary tool row; the plugin publishes no surface and writes no widget slot.

## Proof commands

From `server/`: `npm run check:server`, `npm test`, `npm run check:pack-contents` after a build.
