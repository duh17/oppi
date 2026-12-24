# Oppi server architecture: Read models and event stream

Direction: the app-event wire stays. In Pi Roam, session lists, history, and search are Roam's own, and `oppi-roam` gives them to the app. The read models, `SearchIndex`, and the replay ring belong to the Oppi server alone.

Part of [Oppi server architecture](../architecture-server.md).

## Session list and history read models

- `SessionListService` builds lists from live snapshots, `session-sqlite-store.ts`, and `local-sessions.ts`—never full JSONL traces. Optional compact Git summaries (`workspace-git-summaries.ts`) serve the newest held probe without blocking after first probe and emit `workspace_git_changed`.
- Recent sessions are time-bounded (`sinceMs`, `untilMs`); `SessionListService` buckets older/importable sessions by server local day (≤30 days) or month. Clients cap bucket requests at `beforeMs` to avoid duplicates across lanes.
- `SessionTraceService` owns trace paging, outlines, recovery, tool output lookup, diffs, and changed-file previews. Full trace reads (`readSessionTraceFromFiles`) stay behind recovery and compatibility paths.
- Prompt context uses `oppi.user-input` on durable entries and `oppi-prompt-context` custom entries on classic (`SdkBackend.recordPromptContext`); `prompt-context.ts` resolves both for live echo and history.
- `SearchIndex` (`search-index.ts`) indexes each session's full current branch (including compacted text; user/assistant text and tool names only via `extractSearchTranscriptFromEntries`, never thinking or tool output).
- Turn ends append from a cursor (file byte offset + leaf in `search-index-file-cursor.ts`, or durable `<conversation>:<tip>` marker), matching a full extraction (`mergeSearchTranscript`). Durable appends fall back to paged full reads if the newest indexed answer was an aborted attempt; schema bumps (`fts_schema`) drop cursors to re-extract once. Background sync pages both FTS5 rows and parsed files per event-loop turn to avoid blocking.
- Transcript notices (`notices.ts`) derive Pi's four notice kinds from saved data (never stored), gated by Pi switches at read time; `buildSessionContext` emits them as `system` events with `cacheMiss: true`.

## Session change views

- **Touched list** (`changeStats.changedFiles`, `GET …/changes`, `…/diff?path=`): paths named by `edit`/`write` (`updateSessionChangeStats`), excluding internal URLs (`agent://`, `local://`). Per-file diffs rebuild from the trace (`diff-core.ts`).

## App event stream

`AppEventStreamMux` emits only allowlisted `AppEventMessage` types (lifecycle/summaries, stop feedback, errors, extension dialogs and non-surface notifications, workspace git changes, pins, pairing approvals); exclusions are a [cross-system invariant](../architecture.md#cross-system-invariants). Surface/editor notifications (`setStatus`, `setWidget`, `setTitle`, `setWorking*`, `setHiddenThinkingLabel`, `setToolsExpanded`, `set_editor_text`) stay on the focused session stream. Connect sends `app_events_connected { snapshotRequired: true }` so clients repair over HTTP.

Capability `appEventStream` v2 adds resume: a socket opened with `resume=1` gets every broadcast event numbered (`cursor`) and a handshake naming the boot (`streamEpoch`) and newest `cursor`; reopened with `streamEpoch` and `afterCursor`, it gets `snapshotRequired: false` and the missed events in order while the mux's replay ring (`APP_EVENT_REPLAY_MAX_EVENTS`, `APP_EVENT_REPLAY_MAX_BYTES`) still holds them all and the last event the app saw is at most `APP_EVENT_REPLAY_MAX_AGE_MS` old, otherwise a snapshot handshake. Targeted render events are never numbered or replayed; the app keeps the point per connection in memory (`AppEventStreamCoordinator.resumePoint`).
