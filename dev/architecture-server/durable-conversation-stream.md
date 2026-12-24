# Durable conversation stream (experimental)

Direction: the wire, the shared code that makes its entries (`durable-conversation-view.ts`, `conversation-stream-parse.ts`), and the Apple client stay. In Pi Roam, `oppi-roam` serves it from Roam's own conversations (`phone/chat.ts`). Rooms, the classic-event socket rules, and `DurableHarness` belong to the Oppi server alone.

Part of [Oppi server architecture](../architecture-server.md). Replicates one durable conversation's `{ entries, docs }` to clients, plus the [Apple client](#apple-client) replica.

## Gate and transport

- `GET /server/info` advertises `capabilities.conversationStream: { version: 3 }` whenever a durable runtime exists (`live` tails and `detach` require v2, `attach.previewBytes` v3).
- Rides the focused session WebSocket (`/workspaces/:workspaceId/sessions/:sessionId/stream`); `attach` is socket-only, not a `ClientMessage`.
- Durable sockets suppress classic events restated by the stream (`restatedByConversationStream` in `stream.ts`, including `cache_miss`; `get_queue` replies still send). Non-stream frames (`state`, run boundaries, stop feedback, `error`, notices, `session_ended`, `extension_ui_*`, `command_result`, audio, `git_status`) still flow on the socket.

## Messages

Types: `server/src/shared/types/protocol.ts`; fixtures: `protocol/conversation-stream.json`.

```ts
// client → server
{ type: "attach"; conversationId?: number; sessionId?: string; mode?: "full" | "live"; afterEntryId?: number; previewBytes?: number; requestId?: string }
{ type: "detach"; conversationId: number; requestId?: string }
{ type: "older"; beforeEntryId: number; limit?: number; requestId?: string }

// server → client
{ type: "snapshot"; conversationId: number; head: number; hasOlder: boolean;
  entries: ConversationEntryView[]; docs: Record<string, JsonObject> }
{ type: "update"; conversationId: number;
  entries?: ConversationEntryView[]; docs?: Record<string, ConversationDocOp[] | null> }
{ type: "older"; conversationId: number; entries: ConversationEntryView[]; hasOlder: boolean }
```

- `attach` requires a bound session (`requestId` answers with `command_result` after the first frame); re-attaching replaces the conversation's stream on that socket. Tree navigation moves `full` streams to the new branch. Frames carry no `seq`—clients upsert by entry id and resume via `afterEntryId`.
- `ConversationEntryView` sends only allowlisted fields (`CLIENT_MESSAGE_FIELDS`, `CLIENT_BLOCK_FIELDS` in `durable-conversation-view.ts`). `resolveToolArguments` resolves tool args once across stream/trace/outline. Images leave as session attachment refs (`storeMessageImages` + `details.media`), never inline base64 (protects the client's 16 MiB inbound cap). Raw `data` never leaves; display cards sanitize; codemode calls project as `toolResult.nestedCalls` by shape, with sanitized `details`; running live ones add `startedAt`.
- `snapshot.entries` caps at `CONVERSATION_SNAPSHOT_LIMIT` (100) active entries (cut only after head); `older` pages before `beforeEntryId` (default 100, max 500) and hides recovered partials (`isRecoveredPartial`).
- `attach { previewBytes }` (v3) cuts text-only tool results to that many UTF-8 bytes in the snapshot, resume `update`, and that socket's `older` pages (`previewToolOutput`, marked `outputTruncated`/`outputTotalBytes`); presentation comes from the whole result. Entries landing while attached stay whole; `GET …/tool-output/:toolCallId` has the whole text.

## Live tails

`attach { conversationId, mode: "live" }` streams only `live`-marked docs (`pi.live`, `pi.inbox`), multiplexed by `conversationId`, for the bound conversation or its owned children (`DurableThreads.ownsWithin`; ancestors refused; no `afterEntryId`).

## Entry presentation

Uses `projectEntries` (`durable-history.ts`) so stream and trace agree without branching on extension names:

| Entry | Rule | Wire shape |
| --- | --- | --- |
| Extension-generated input | `readDurableInputCards` | `{ id, kind, card, inputCard: true }` (no raw input text) |
| Display card (no model) | `sanitizeTranscriptCard` | `{ id, kind, card }` |
| `oppi.agent-message` | `agentMessageOrigin` | entry + `origin`, `textOffset`; again once a plugin names its sender |
| `oppi.user-input` | `userInputData` | entry + `context` (no anchors), `textOffset` |
| Retried partial | `isRecoveredPartial` | omitted (or upserted `{ id, kind, hidden: true }`) |
| Cache miss | `trackDurableCacheMisses` | entry + `cacheMiss: { id, message }` (derived while `notices.cacheMisses` is on; seeded via `readCacheMissSeed`) |

Serialized presentation passes hold subscriber flushes until decided; failed passes close the room so `SessionHost` re-attaches from cursor. Restated presentations never emit below a subscriber's window floor.

## Documents

`CONVERSATION_CLIENT_DOCS` (`durable-client-docs.ts`) exposes `pi.live`, `pi.inbox`, `pi.agent`, `pi.usage`, and `oppi.extension-ui` (allowlisted); everything else stays server-side. Diffs use `@earendil-works/chord/delta` (`diffRevisions`; `null` = deleted), decoded by `OppiCore/Models/ConversationStream.swift`.

## Delivery

`durable-conversation-stream.ts` keeps one `ConversationRoom` per attached conversation (`SessionHost.transcript` / `olderEntries`).

- Commits subscribe before load and replay idempotently; sockets flush at most every 100 ms in whole-commit batches (new assistant entry and cleared `pi.live.generation` share a frame).
- `pi.live` reads from synchronous `observeConversation` (not deferred publications). Head entries (reset/compaction) trigger a `snapshot`. `afterEntryId` at/after head resumes with an `update`; older cursors receive a `snapshot`.

## Apple client

Durable sessions always use this stream when advertised (no event fallback; stopped sessions are history-only):

- `ConversationStreamDriver` keeps `ConversationReplica` across reconnects (`afterEntryId` resume, one cursorless retry, then fatal on repeat failure or oversized frame; bad apply triggers cursorless re-attach).
- `ConversationCommittedProjection` incrementally projects new entries onto `TimelineReducer.applyConversationCommitted`; new user entries consume optimistic prompts. `ConversationLiveProjector` reads `pi.live` only; commit and `pi.live` clear apply in one turn.
- `ChatSessionManager.isBusy` reads `pi.live.run` from the session's own replica (never children); `ConversationTraceProjector` maps `cacheMiss` to notice rows; remaining classic frames become `TimelineClientRow`s.
- `ConversationStreamDriver.composerSuggestions` reads `oppi.extension-ui` `suggestions` (`[{ text }]`) and optional `suggestionsRequest`; `ChatFooterAboveView` shows turn-scoped chips while idle and request-scoped chips for a single-question typed-answer ask/input (`shownComposerSuggestions`).
- `ConversationChildIndex` discovers children from tool `details` (`conversationId`, `sessionId`), attaching live tails only while waited on (v2+ servers, throttled to 4 Hz). Paging uses `older`.
- On v3 servers the own attach sends `previewBytes: 4096`; a preview is stored preview-only, so expand and copy fetch the whole text and the reader waits for it.

## Proof and limits

Tests: `durable-conversation-view.test.ts`, `durable-conversation-stream*.test.ts`, and `protocol/conversation-stream-golden.json` (`npm run protocol:fixtures:update`, replayed by Apple `ConversationStreamTests`). Known limits: `toolResult.display` cannot recover configured MCP spelling, codemode args >200 chars truncate to `argumentsBytes`, and overlapping double compactions can hide the earlier compaction marker from `older`.
