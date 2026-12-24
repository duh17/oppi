# Oppi server architecture

The Oppi server owns its own sessions, workspace access, runtime configuration, and the mobile projection of Pi session state; it never renders the timeline. It serves authenticated HTTP and the bearer-free mirror bridge on an owner-only Unix socket, and authenticated HTTPS/WSS to iPhone and iPad ([Listeners](architecture-server/blocks-and-boundaries.md#listeners)).

## Where this is going

Pi Roam with Oppi's plugins is the server Oppi builds for; the Oppi server serves the app too, for whoever runs it ([picture and rules](architecture.md#where-this-is-going)). Here that means:

- This server changes only for faults, security, and what the shared code needs. A new feature goes into a Roam plugin, the shared code, or the app.
- What `oppi-roam` and `oppi-usage` need too lives in `server/src/shared/`, under its [import rule](#server-boundary-rules-current-code). A change there keeps what this server's users have.
- Both servers speak one client protocol, and `/server/info` capabilities say how much of it each serves.

## Detail map

| Page | Covers |
| --- | --- |
| [Blocks and HTTP/WebSocket boundaries](architecture-server/blocks-and-boundaries.md) | Block owners, listeners, routes, file writes, upgrade paths |
| [Session runtime](architecture-server/runtime.md) | Runtime dispatch, managed SDK, server durable, subagents, Agents and schedules, mirror |
| [Read models and event stream](architecture-server/read-models.md) | List buckets, session change views, app-event allowlist |
| [State storage](architecture-server/state-storage.md) | What the data directory holds, what must survive, the state store seam |
| [Tool inspection](architecture-server/tool-inspection.md) | Producer facts, renderer registry, full output |
| [Durable conversation stream](architecture-server/durable-conversation-stream.md) | `attach` / `snapshot` / `update` replica wire |
| [Durable extension UI](architecture-server/durable-extension-ui.md) | Durable dialogs, notification slots, cards, background jobs |
| [Plugin screens](architecture-server/plugin-screens.md) | `defineView` pages, placements, chat views, `/screens/stream` |
| [Live streams](architecture-server/live-streams.md) | Loopback RTMP ingest, relay, the media lane, and the app's viewer |
| [Cleanup targets and code map](architecture-server/code-map.md) | Cleanup targets, file pointers |

```mermaid
graph TD
  Root[server.ts composition root] --> REST[routes/*]
  Root --> AppEvents[app-event-stream.ts]
  Root --> Live[stream.ts + ws-message-handler.ts]
  Root --> MirrorWS["Mirror bridge WS (/mirror/v1/bridge)"]
  REST --> Services[SessionLifecycle / SessionList / SessionTrace / AgentLaunch]
  Live --> Router[SessionRuntimes runtime-router.ts]
  Services --> Router
  Router --> Sessions[SessionManager + session-* coordinators]
  Router --> Mirror[PiTuiMirrorRuntime]
  MirrorWS --> Mirror
  Sessions --> Backends[sdk-backend.ts / durable-backend.ts]
  Sessions --> Projection[session-events.ts + session-agent-events.ts + session-protocol.ts]
  Mirror --> Projection
  Projection --> Sqlite[session-sqlite-store.ts]
```

## Engines

A managed session runs on classic (`sdk-backend.ts`), Pi's own runtime and the default, or opt-in durable (`durable-backend.ts`), both behind `AgentBackend`. **Classic is fixes-only:** it changes only to fix a bug or follow Pi; what else the [rules above](#where-this-is-going) allow lands on durable. It also carries what durable cannot: Incognito, a terminal Pi session the terminal keeps continuing, Pi extensions without a plugin. Rules: [Server durable](architecture-server/runtime.md#server-durable).

## Session lifecycle

`server/src/session-lifecycle-state.ts` is the sole writer of `Session.status` (enforced by `session-status-writer`; new rows initialize it in literals). Transitions run through `applyLifecycle`; disallowed events log and drop, and read paths never transition. The six wire values stay frozen (`abort` and `terminate` both project to `stopping`). `turnRunning` is the one active-turn check; idle expiry reads the phase. A stop during `starting` wins before registration. `aborting` and `terminating` carry `StopState` timers in every engine; `runtime_ended` emits a stopped summary before `session_ended`.

## Program status

`Session.programStatus` is the one status vocabulary for every session (OSC 7501: `idle`, `working`, `done`, `blocked` with a `kind`, `error`), owned by `server/src/program-status.ts`: `trackProgramRunEvent` folds Pi events (`trackProgramRunState` a durable backend's run state), `deriveProgramStatus` derives, `syncProgramStatus` stores. Managed and mirrored sessions call the same sync (`SessionEventProcessor`, `SessionBroadcaster`, the mirror's bridge-state path).

- `Storage.saveSession` re-derives every `stopped` and `error` row from the stored outcome (persisted as `program_status_json`), so a stop of a disconnected mirror never leaves `working`/`blocked`; `starting` rows are excluded so a stop mid-start keeps the last outcome.
- Lifecycle `Session.status` stays for controls; list summaries, pushes, and `oppi session wait` read program status. The `message` is never a prompt. `editor` dialogs count as blocking replies (`isPendingUserReplyRequest`).
- `session.pendingWake` (`SessionManager.awaitsNextTurn`) is derived per request on a live session snapshot and never stored.
- A stopped session keeps an error with its first line (never without one) until a Dismiss (`SessionRuntimes.dismissError`, in the runtime that owns the session: `POST /sessions/{id}/dismiss`, `oppiHost().childSessions`) or the owner's Stop makes it `idle`. A durable run that ends without an answer for a reason the session did not choose (`DurableBackend`, `runFailure`) is such an error unless an errored answer said why first; a run cut short by the stop is `idle`. `stopped_error_dismissal_v1` dismissed the errors stopped sessions held before, once per data directory.

## Push

Push is relay-only and end-to-end encrypted ([protocol/push/spec.md](../protocol/push/spec.md)); the server holds no APNs key. `server/src/shared/push/` owns sealing and delivery:

- `envelope.ts` is the only way to make a `SealedPushEnvelope`; `hpke.ts` implements RFC 9180, and X-Wing, from `node:crypto` and WebCrypto only (no third-party crypto package).
- `relay-client.ts` prunes a registration only on a primary `410`. `push-sender.ts` keeps no per-push state and never writes config; the phone deduplicates on the envelope's HPKE `enc` (its SHA-256 for X-Wing).
- `registration.ts`: the device's enrolled P-256 key signs the push keys and send token, the X-Wing key in a second signature. `relay-origin.ts`: relays are HTTPS (HTTP only on loopback), with no path or credentials.
- `SessionPushNotifier` (`server/src/session-push-notifier.ts`) is the one owner of session alerts (pairing alerts stay in `device-pairing.ts`) and of who is offered the agent `notify` tool, whose contract (`plugins/notify/contract.ts`) both engines share. `PushSender` sends a device only the events its registration lists.
- `live-activity-notifier.ts` owns the Live Activity; `LiveActivityBoard.swift` mirrors its card.
- `PushRegistration` records live on `ServerConfig.pushRegistrations`; revoking a device or rotating the owner token removes them in the same write.
- `relay/` imports nothing from `server/` or `clients/` and no HPKE/KEM package (`check-architecture-boundaries.ts --scope relay`). `protocol/push/vectors/` change only through `protocol/push/scripts/generate-vectors.sh` and `npm run push:canary -- --write-capture`.

## Live Voice

A call belongs to one session over a second focused stream (`voice_call_*` frames + binary PCM: 16 kHz in, 24 kHz out; playback PCM skips permessage-deflate in `stream.ts`).

- Owners: `VoiceCallController` (`continuous-voice-call.ts`), `VoiceCallMediaCoordinator` (`continuous-voice-media.ts`), `TranscriptionVoiceMediaAdapter`, `LiveVoiceSessionLink`, and `LiveVoiceSpeech` (`live-voice-speech.ts`). Call guidance lives in `plugins/live-voice/contract.ts`.
- Caller turns route through `sendPrompt` with steering; `SpokenOpening` speaks the opening paragraph and `speak` is a heads-up tool. Classic uses hidden `display: false` messages; durable attaches `oppi.live-voice` only while a call is active (never inherited by children).
- Paired devices are the sole voice principals; owner tokens and terminal mirrors are refused. `voice_media.*` telemetry logs counts/durations/reasons only, never text or per-frame metrics.
- `RealtimeTranscriptionClient` (`realtime-transcription.ts`, wire in `server/docs/asr.md`) streams to `asr.sttEndpoint` without reconnecting after `session.updated`; `OpenRouterLiveTranscription` (`openrouter-live-voice.ts`) runs server-side turn cutting for `openrouter`. Dictation keeps HTTP (`stt-provider.ts`).

### Barge-in

While speech is audible (`playbackEndsAt`), three paths cancel via `cancelAssistantSpeech()` (bumping speech generation so queued sentences drop; no path changes turn-taking):

1. **Phone** (`source: local`): `voice_call_barge_in` cancels before sending `command_result` (idempotent on `requestId`). Client: [Live Voice calls](architecture-client.md#live-voice-calls).
2. **Server VAD** (`source: vad`, local route): `speech_started` cancels immediately and emits `"…"`.
3. **Transcript** (`source: transcript`): first new words cancel. On Grok Voice, xAI's VAD interrupts natively; phone barge-in only withholds audio.

## Protocol boundary

Server protocol types live in `server/src/shared/types/protocol.ts`; `server/src/types.ts` is a barrel that only re-exports type modules. When changing protocol messages:

1. Update server protocol types.
2. Update Apple models: `ClientMessage.swift`, `ServerMessage.swift`, `AppEventMessage.swift`, `RenderPreviewWire.swift` (render preview's device side), and stream wrappers.
3. Update `protocol/*.json` when the wire shape changes. Ordinary tests compare canonical bytes and never write tracked fixtures; regenerate with `cd server && npm run protocol:fixtures:update`.
4. Run server protocol tests, then Apple Codable tests.
5. Keep a setting's `protocol/settings.json` row and its [registry](#settings-registry) entry in step.

The durable conversation stream types sit outside the `ServerMessage`/`ClientMessage` unions (fixtures `protocol/conversation-stream.json`, `protocol/conversation-stream-golden.json`; Apple `OppiCore/Models/ConversationStream.swift`). See [Durable conversation stream](architecture-server/durable-conversation-stream.md).

Untrusted JSON (parsed files, wire payloads, Pi and provider events) narrows through `isRecord` / `asRecord` in `server/src/shared/json-shape.ts`: an array is never a record, and `asRecord` misses with `undefined`. Import them; do not keep a local copy.

### Settings registry

`server/src/settings/registry.ts` declares every server-owned setting (key, scope, storage, default, `revisioned`, `validate`). Routes and stores validate through the definition; `validate` throws `SettingValidationError` (400). `server/tests/settings-registry.test.ts` holds `protocol/settings.json` to the registry; a new setting adds both together.

Revisioned saves: responses carry `revision`; a stale `baseRevision` answers `409 { code: "revision_conflict", current }` and changes nothing. The config-stored settings (Server Metrics, Durable Sessions, Mobile Output Guide, the prompt hints) save through `applySetting` in `settings/config-settings.ts`, under the config lock; without `baseRevision` that is last-writer-wins, but the Mobile Output Guide route requires it. `oppi config set` does not bump a revision.

Feature switches (`server-features.ts`: `schedules`, `mcp`, `liveStreams`, `providerAuth`) are unrevisioned; a change calls `RouteContext.featuresChanged`. Server readers: the schedule runner, `mcpEnabled` in both session backends, the RTMP ingest, the provider sign-in routes (every write but a cancel answers 409 while `providerAuth` is off, and turning it off cancels the sign-ins still running), and built-in view placements (`placement.feature`; `ownerViewProblem` refuses it in owner plugins). `RETIRED_FEATURES` (`storage/config-validation.ts`) only drops an earlier server's switches from `config.json` on load, which rewrites the file once; `PUT /server/features` refuses them with 400 like any unknown name.

Host facilities (`host-facilities.ts`): QEMU is probed for sandbox workspaces (`probeQemu`, which `isQemuAvailable` shares; a run that fails or times out counts as present), while `terminal.hostShell` is configured because a probe cannot see whether a paired device reaches the host's shell. `/server/info` sends both as `capabilities.host` (`shell` from the config) and never waits for the probe: it answers with the last read and starts the next, so a host change shows at the next `/server/info` read. `false` only hides the app's folder Terminal entry points; it is not an access control.

### Route registry

`server/src/routes/registry.ts` lists every HTTP and WebSocket route. `RouteHandler` answers 404 for a path with no row and 405 for a disallowed method before any dispatcher runs, so a handler without its row is unreachable (UI fixtures under `/e2e/ui/` are exempt). WebSocket upgrades (`server.ts`) and `/health` (`http-request-gate.ts`) are answered before the gate. `server/tests/route-registry.integration.test.ts` requires 401 without credentials on exactly the `owner` rows. A new route adds its row and handler together; metrics name requests by the row's template. `protocol/routes.json` is generated from the registry (`npm run protocol:fixtures:update`), and Apple `APIClientRouteContractTests` requires every `APIClient` endpoint method to build a request for one of its rows, so a new endpoint method adds its row there.

Pi resource failures (Skills, Extensions) map to HTTP by error class through `httpStatusForPiResourceError` (`settings/pi-resource-errors.ts`), never by message text.

## Server boundary rules current code

`server/scripts/check-architecture-boundaries.ts` and ESLint local rules enforce:

- Server tests live under `server/tests/**`, not `server/src/**`.
- `server/src/server.ts` is the single composition root; lower layers never import it.
- Core modules never import `server/src/routes/**`. Route modules never import each other; compose in `routes/index.ts` and share only through the approved helper modules.
- `server/src/types.ts` only re-exports `server/src/types/` and `server/src/shared/types.ts`.
- `server/src/shared/` (package `oppi-shared`) is what the server and the Pi Roam plugins `pi-extensions/oppi-roam` and `oppi-usage` use. It imports only itself, `node:*`, and the packages its `package.json` lists, types included; the plugins import nothing else from `server/`. When a file needs more, split it or pass that in; never widen the rule.
- `session-*` modules never import the `sessions.ts` facade.
- `.updateConfig(` only in `server/src/storage/**` and `server/src/settings/**`; declared settings save through the registry and `applySetting`, other locked writes use `Storage.mutateConfig`.
- `server/src/storage/**` is an infrastructure leaf: no routes, streams, or session runtime imports.
- Host-loaded plugins import `@earendil-works/*` only via `oppi/v1`; exceptions in `architecture-layer-rules.mjs`. A plugin's `server.ts` imports only `oppi/v1`, `oppi/v1/schema`, `node:*`, its own files, and other plugins' `contract.ts`; `subagents` also `server/src/shared/agent-message.ts`.
- No `@earendil-works/pi-ai/compat`: model/auth requests use `ModelRuntime`; static pricing reads `@earendil-works/pi-ai/providers/all`.
- `mirror-session-resume.ts` is imported only by `session-lifecycle-service.ts`.
- `runtime == "pi-tui"` checks live only in runtime, lifecycle, mirror-resume, and input-command boundary modules; others consume typed results or capabilities.
- Generic extension UI relay and rendering never branch on tool, extension, status, widget, or display names; add protocol metadata at the producer.
- Production sources under `server/src` and `server/plugins` stay at or under 1,500 lines; bigger files have a budget in `scripts/file-line-budget-baseline.json` and fail past 10% growth (`server/tests` is only reported).
