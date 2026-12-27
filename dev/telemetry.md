# Telemetry and diagnostics

Diagnostics answer one question: does the app feel fast, reliable, and safe while someone supervises a Pi session? Every event (name, fields and units, tags, emit policy, storage, group, SLO) is declared once in the catalog (`server/src/shared/telemetry/catalog.ts`); the event tables below are generated from it. Out of scope: Pi's own install telemetry, provider billing, and raw session content.

## Review commands

From `server/`:

```bash
npm run telemetry:review -- --days 1 --wide   # also --http, --models
npm run telemetry:chart-draw -- --days 7 --release-only   # how charts drew: path shares, fallback reasons, draw and engine times
npm run telemetry:client-logs -- --days 1 --limit 30
npm run telemetry:metrickit -- --days 14 --limit 50
npm run telemetry:server-log -- --days 1 --limit 30
npm run diagnostics:review -- --days 1 # client reviews take --device iphone|ipad|mac
npm run telemetry:review:gate -- --commit <rc> # release gate, per device
```

`--device` uses `server/scripts/device-family.ts`, which derives `iPhone`, `iPad`, `Mac`, or `Other` from client kind and model.

## Privacy model

- Public iOS builds (`OPPI_TELEMETRY_MODE=public`) upload only when **Settings → Privacy & Security → Send Diagnostics** is on; internal and debug builds (`internal`) upload automatically. Uploads go only to the configured Oppi server; no external crash-reporting SDK is linked.
- The server enforces `OPPI_TELEMETRY_MODE` too: `public`, `release`, `prod`, `off`, and equivalents reject uploads with 403.
- Telemetry never contains prompt text, assistant output, tool arguments, command output, dictation transcripts, relay URLs or hosts, IP addresses, tokens, tickets, node or endpoint ids, secrets, raw URLs, or local paths.
- Allowed: low-cardinality ids (session, workspace, app instance, boot), bounded tags, numeric timings, counts, ratios, bytes, sanitized MetricKit summaries, coarse screen and lifecycle context, redacted client logs.

## Upload channels and storage

| Channel | Endpoint | Stored at (`<OPPI_DATA_DIR>/diagnostics/telemetry/`) |
| --- | --- | --- |
| App events | `POST /telemetry/events` | `app-events-YYYY-MM-DD.jsonl` |
| MetricKit | `POST /telemetry/metrickit` | `metrickit-YYYY-MM-DD.jsonl` |
| Client logs | `POST /telemetry/client-logs` | `client-logs-YYYY-MM-DD.jsonl` |
| Server events | local writer | `server-events-YYYY-MM-DD.jsonl` |
| Server log | local | `<OPPI_DATA_DIR>/server.log` |

The `oppi-roam` plugin takes the same three uploads from a paired phone (`pi-extensions/oppi-roam/phone/diagnostics.ts`) and keeps them in `<Pi's data>/oppi.mobile/diagnostics/telemetry/`, 14 days, at most 50 MB per file. Its files go by the day an upload came, not by `generatedAt`. The checks, limits and writer are shared (`server/src/shared/telemetry/uploads.ts`, `event-writer.ts`). The app asks the server (`capabilities.surfaces.diagnostics`). Without `--data-dir` or `OPPI_DATA_DIR` the review scripts read the Oppi server's folder and that of every Pi Roam on the computer (`server/scripts/telemetry-folders.ts`).

- All three uploads carry one `client` envelope (`kind: "ios" | "mac"`, versions, `gitCommit`, `deviceModel`, ids, `debugBuild` on Debug builds); an upload without a valid `client.kind` is 400. MetricKit and client-log files keep their pre-envelope stored shape.
- `appInstanceId` is a this-device-only keychain item.
- Daily files are named by the server's UTC write date; readers filter by each record's `ts`.
- Retention: MetricKit and app events/client logs 14 days, server events 30 (`OPPI_METRICKIT_RETENTION_DAYS`, `OPPI_CHAT_METRICS_RETENTION_DAYS`, `OPPI_SERVER_METRICS_RETENTION_DAYS`). Daily caps: `OPPI_TELEMETRY_DAILY_FILE_MAX_BYTES`, `OPPI_SERVER_METRICS_DAILY_FILE_MAX_BYTES`; the server cap excludes `server.resources`, so ops events and samples cannot starve each other.
- `server.log` (`launchd.ts` stdout/stderr): `server-log-rotation.ts` extracts finished UTC days to `server-YYYY-MM-DD.log` (14-day retention, `OPPI_SERVER_LOG_RETENTION_DAYS`) by rewriting in place—never renaming, because launchd holds the fd open with `O_APPEND`. `server-log-review.ts` reads daily files first. `oppi-mirror-*.log` prunes at 14 days; `serve.log` (non-systemd `install.sh`) is unbounded.

## Server resource sampling

- `ServerResourceSampler` runs only while `serverMetrics.enabled` is true (default false): off means no timer, host reads, or samples, so the app's Server Metrics page and the `server.resources.event_loop_max_ms` gate input stay empty. The switch is latched at startup; `PUT /server/metrics/settings` toggles it live, `oppi config set` needs a restart.
- Each sample is one `server.resources` event. `host-resource-probe.ts` adds host or container readings (a container reads its cgroup like `docker stats`); a failed read is omitted, never estimated, and an unreadable container cgroup never reports the machine instead. On macOS it also reads GPU use from IOAccelerator's `PerformanceStatistics` via `ioreg`, unprivileged. Process `cpu_total_pct` is a share of one core and can exceed 100.
- `GET /server/metrics?range=1h|24h|7d|30d` buckets `server.resources` directly from daily files (`server-metrics-history.ts`; no derived files; current apps read `metrics/*` data sources).

## Telemetry catalog

The catalog is pure data and types; everything else derives from it or is checked against it:

- `POST /telemetry/events` (`shared/telemetry/uploads.ts`, `shared/telemetry/validate.ts`) validates name, origin, fields and units, tags, and emit policy, dropping failures with counts by reason. Each upload's drops are stored as `server.telemetry_dropped` (event, reason, client envelope); the review reads a device's SLO on that event as `missing`, not ok.
- `ServerTelemetry.record(name, fields, tags, ids?)` takes catalog types, so an unknown event, field, tag, or value does not compile; the collector folds `storage.aggregate` events per 60 s window.
- `server/scripts/generate-telemetry-catalog.ts` writes `clients/apple/Oppi/Core/Telemetry/TelemetryCatalog.generated.swift`; never edit it by hand.
- `server/scripts/check-telemetry.ts` (in `npm run check`) enforces the invariants below, fails on stale generated Swift or tables, and checks the review script's event and field names against the catalog.

### Naming and units

- Event names are `<origin>.<snake_case>` (`app.*`, `server.*`); values measured together are fields of one event.
- Units: `ms`, `count`, `bytes`, `mb`, `pct` (0–100), `ratio` (0–1), `usd_micros`, `bool`; field names end with the unit suffix (`count` and `bool` have none). An absent optional field is never written as 0.
- Numbers and ids are never tags.
- `emit` rules drop out-of-range events, in the generated Swift before building anything and again at ingest.
- `slo` is a field's release limit, judged per device (server events once); `SloSpec` defines its statistics (`tm99`, `p1`, `perMinute` over `FOREGROUND_CLOCK`, `share`), `apart` series, and `split` scopes judged at their own limit.
- Removed events are deleted from the catalog, not retired.

### Tag vocabulary

Each tag key has exactly one meaning and one kind (`TAGS`): `enum` (closed, narrowable per event), `bucket` (shared size classes), or `name` (bounded identifier, 1–128 of `A-Za-z0-9._/:@-`, else `unknown`).

- `name` values shaped like a location are stored as `unknown` by catalog rules (`NAME_LOCATION_RULES`) that the server (`looksLikeLocation`) and Swift (`TelemetryName`) share, with `protocol/telemetry-name-tags.json` as the accept/reject list. That is only defence in depth (a bare hostname or relative path looks like any identifier), so **every source of a `name` tag must be bounded**: a constant or a value from a closed set, never a configured endpoint, URL, or path.
- Shared meanings: `status` the mechanical outcome (`ok`, `error`, `cancelled`, `timeout`); `result` an event-specific outcome; `reason` why; `error_kind` the one coarse error vocabulary (never a type name, text, or code); `phase` the step; `stream` the server WebSocket stream; `transport` `paired`/`lan`/`unix`/`local`; `provider`/`model`/`thinking`/`runtime` the session's configured route.
- `check-telemetry.ts` refuses retired two-meaning keys (`RETIRED_TAG_KEYS`, each naming its replacement). The raw server `host` is never a tag.

### Wire format and storage

- An upload is `{ generatedAt, client, events: [{ ts, name, fields, tags?, sessionId?, workspaceId? }] }`, at most 500 events (extras dropped as `over_batch_limit`); the response counts drops by reason (`malformed`, `unknown_event`, `invalid_tag_value`, `emit_policy`, …). A dropped event cannot succeed on retry.
- `protocol/telemetry-events-upload.json` is a golden upload encoded by the generated Swift: server ingest must accept every event, and `TelemetryEventsUploadContractTests` fails on any byte difference.
- Each stored event is one JSONL line `{ v: 2, ts, origin, name, fields, tags, sessionId?, workspaceId?, client? }`. An aggregated record stores the window's sum and no event count, so an event that needs one declares a count field.

### Apple client recording

- One path: `Telemetry.record(<generated struct>, sessionId:, workspaceId:)` (`clients/apple/Oppi/Core/Telemetry/Telemetry.swift`). Applies `emit` rules first, drops non-finite fields (NaN breaks batch JSON encoding), and queues to `TelemetryEventUploader`. A 2xx never requeues; dropped events never resend.
- `Telemetry.record` drops durations that overlapped a background period (`TelemetryBackgroundSpans`); catalog `spansBackground` opts an event out.
- `TelemetryContext` is the one provider of ambient `screen`, `stream_state`, `agents`, `voice`; unknown is `unknown`, never absent.
- `TelemetryErrorKind.classify` is the one mapping from errors to `error_kind`. `OppiCore` vocabularies are enums whose raw values are catalog values; a test fails on any case without a catalog counterpart.
- Numbers belong in events, not log lines.
- `FrameHitchCounter` is the one hitch rule (a frame over 1.5× its interval). The chat timeline (`ChatTimelineFrameMeter`), SSH terminal, and diff reader feed it; hitch time pools as Σ`hitch_ms` / Σ`duration_ms`, never a mean of per-visit ratios.

### Event reference

The tables between the markers are generated from the catalog; `npm run check` fails while they are stale. Regenerate with `bun server/scripts/generate-telemetry-docs.ts`.

<!-- telemetry-catalog:begin (generated by server/scripts/generate-telemetry-docs.ts; do not edit) -->

Generated from `server/src/shared/telemetry/catalog.ts`. A `*` marks a required tag; a field without "(optional)" is always present.

#### UX Wait Time

User-visible wait time. Do not put full agent work duration in this group.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.ttft` | How long did the user wait for the first assistant token of a turn? | `duration_ms` ms | `provider`<br>`model` | SLO `duration_ms` TM99 ≤ 20000 |
| `app.catchup` | How long did catch-up take when (re)subscribing, and how did it resolve? | `duration_ms` ms | `result`*: `missing_epoch_baseline`, `missing_epoch`, `seq_regression`, `epoch_baseline`, `epoch_changed`, `no_gap`, `fetch_failed`, `not_live`, `epoch_mismatch`, `ring_miss`, `applied` | SLO `duration_ms` TM99 ≤ 500 |
| `app.cache_load` | How long did loading the cached timeline take? | `duration_ms` ms<br>`hit` bool<br>`events` count | none | SLO `duration_ms` TM99 ≤ 200 |
| `app.reducer_load` | How long did rebuilding the timeline reducer take? | `duration_ms` ms<br>`events` count<br>`items` count | `load_source`* | SLO `duration_ms` TM99 ≤ 200 |
| `app.session_load` | How long from selecting a session until its content was visible? | `duration_ms` ms<br>`items` count | `load_path`*: `cache_hit`, `cache_miss`, `full_reload`, `first_message_fallback`, `conversation_stream` | SLO `duration_ms` TM99 ≤ 600 |
| `app.fresh_content_lag` | How long until the timeline showed fresh content after connecting? | `duration_ms` ms<br>`cached` bool | `reason`*: `cache_hit`, `conversation_stream`, `reconnect_conversation_stream`, `reconnect_no_gap`, `reconnect_applied`, `reconnect_full_reload_scheduled`, `stream_seq`, `history_empty`, `history_applied_empty`, `history_deferred_to_live`, `history_unchanged`, `history_applied`, `history_replayed`, `history_first_message_fallback`<br>`transport`: `paired`, `lan`, `unix` | SLO `duration_ms` TM99 ≤ 1000 |
| `app.session_switch` | How long from tapping a session row until chat content was visible? | `duration_ms` ms<br>`cached` bool | none | emit `duration_ms` < 60000<br>SLO `duration_ms` TM99 ≤ 600 |
| `app.trace_fetch` | How long did fetching and decoding a trace page take? | `duration_ms` ms<br>`trace_events` count (optional) | `status`*: `ok`, `error`<br>`error_kind` | SLO `duration_ms` TM99 ≤ 1500 when status=ok |
| `app.chart_load` | How long did preparing a Vega-Lite chart take, its data files read included, and did it draw natively, through the Vega engine, or show its fallback card, and why? For an engine chart, engine_ms is the engine's run and cold is 1 when the preparation had to load the engine first. Cached charts and cancelled preparations are not recorded, so each engine run counts once. | `duration_ms` ms<br>`engine_ms` ms (optional)<br>`cold` bool (optional) | `result`*: `native`, `engine`, `fallback`<br>`reason`: `invalid_content`, `unsupported_content`, `over_budget`, `file_unavailable`, `engine_busy` | none |
| `app.embed_file_read` | How did reading a file a document draws go: a chart's or embedded table's data, an embedded map, or a 3D model? duration_ms includes the retries a file being written needed (retries). note_folder is 1 when the workspace root had no such file and the note's own folder was read instead; status then says whether that found it. Cancelled reads are not recorded. | `duration_ms` ms<br>`retries` count (optional)<br>`note_folder` bool (optional) | `embed_kind`*<br>`status`*: `ok`, `error`<br>`reason`: `not_found`, `refused`, `other` | none |
| `app.workspace_load` | How long until the workspace screen was usable? | `duration_ms` ms | `load_path`*: `open`, `return_from_chat` | emit `duration_ms` < 60000<br>SLO `duration_ms` TM99 ≤ 1000 |

#### Connection Reliability

Command/session readiness and stream health. These are user-blocking when they fail or tail out.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.ws_wait` | How long did the client wait for the focused session stream to connect? | `duration_ms` ms<br>`socks_generation` count | `route`<br>`host_kind`<br>`path_type`<br>`transport`: `paired`, `lan`, `unix`<br>`connection_state`*<br>`result`*: `already_connected`, `connected`, `timeout` | SLO `duration_ms` TM99 ≤ 1000 |
| `app.network_handshake` | How long did an HTTPS candidate handshake take on each route? | `duration_ms` ms<br>`socks_generation` count | `route`<br>`host_kind`<br>`path_type`<br>`transport`: `paired`, `lan`, `unix`<br>`status`*: `ok`, `error`<br>`error_kind` | none |
| `app.ws_ping` | What is the client WebSocket ping round-trip time on each route? | `rtt_ms` ms<br>`socks_generation` count | `route`<br>`host_kind`<br>`path_type`<br>`transport`: `paired`, `lan`, `unix` | emit `rtt_ms` ≥ 0 |
| `app.command` | How long did a session command take to send and to resolve? Fire-and-forget commands have no round trip. | `send_ms` ms<br>`roundtrip_ms` ms (optional) | `command`*<br>`transport`*: `paired`, `lan`, `unix`<br>`status`*: `ok`, `cancelled`, `error`<br>`error_kind` | emit `roundtrip_ms` ≥ 500 when command=get_queue, status=ok |
| `app.command_resolve_lag` | How long from a command_result frame arriving to its waiter resolving? | `lag_ms` ms | `command`*<br>`transport`*: `paired`, `lan`, `unix`<br>`status`*: `ok`, `error` | emit `lag_ms` ≥ 50 when command=get_queue, status=ok |
| `app.queue_sync` | How long did refreshing the queued steer/follow-up snapshot take? | `duration_ms` ms | `transport`*: `paired`, `lan`, `unix`<br>`phase`*: `initial`, `deferred`<br>`status`*: `ok`, `cancelled`, `error`<br>`error_kind` | SLO `duration_ms` TM99 ≤ 500 when status=ok |
| `app.message_queue_ack` | How long from a busy send to server acknowledgement? A turn that already ended prompts it normally. | `duration_ms` ms | `intent`*<br>`transport`*: `paired`, `lan`, `unix`<br>`status`*: `ok`, `error`<br>`error_kind` | SLO `duration_ms` TM99 ≤ 300 when status=ok |
| `app.message_queue_stale_drop` | Did the client drop a queue update because its queue state was stale? | `incoming_version` count<br>`current_version` count | `queue_event`* | none |
| `app.message_queue_start_miss` | Did a queue item start that the client never saw queued? | `queue_version` count | `intent`* | none |
| `app.app_event_stream_connect` | How long until global app updates, attention cards, and list events were live? | `duration_ms` ms<br>`attempt` count<br>`snapshot_required` bool | none | SLO `duration_ms` TM99 ≤ 1000 |
| `app.app_event_stream_reconnect` | Why and how often did the global app-event stream schedule a reconnect? | `attempt` count<br>`socks_generation` count | `route`<br>`host_kind`<br>`path_type`<br>`transport`: `paired`, `lan`, `unix`<br>`reason`*: `receive_error`, `handshake_http`, `protocol_close`, `recoverable_receive`, `ping_watchdog`, `auth_current_token`, `auth_refresh`<br>`close_code` | none |
| `app.rex_reconnect` | Did a Rex terminal whose connection dropped come back by itself, after how many tries, and how long from the drop (waits while it was off screen included)? resumed: Rex continued the client; attached: it attached again as a new client; gave_up: the terminal said it was disconnected. | `duration_ms` ms<br>`attempts` count | `result`*: `resumed`, `attached`, `gave_up`<br>`rex_route`* | kept across background |
| `app.app_event_stream_decode_error` | Did a global app-event stream frame fail to decode? | none | `error_kind`*: `decode`, `network`, `other` | none |
| `server.ws_handshake` | How long did a WebSocket upgrade take on the server? | `duration_ms` ms | `stream`* | SLO `duration_ms` TM99 ≤ 100 |
| `server.ws_auth_renew` | Did a live WebSocket renew its access in band before expiry, and why was a renewal refused? | none | `stream`*<br>`result`*: `renewed`, `rejected`<br>`reason`: `unknown_token`, `expired`, `revoked`, `evicted`, `wrong_device`, `not_renewable`, `past_deadline`, `gate_denied`, `rate_limited` | none |
| `server.session_subscribe` | How long did the server's session subscribe and catch-up path take? | `duration_ms` ms<br>`catchup_requested` bool<br>`catchup_complete` bool<br>`started_session` bool<br>`pending_ui_requests` count | `status`*: `ok`, `error` | SLO `duration_ms` TM99 ≤ 300 |

#### Rendering Smoothness

Main-thread work against the 120 Hz frame (8.3 ms). SLOs count slow updates per foreground minute.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.timeline_apply` | How long did a timeline snapshot apply take during streaming? | `duration_ms` ms<br>`items` count<br>`changed` count<br>`self_sizing_ms` ms (optional) | `row_kind` | emit `duration_ms` ≥ 4<br>SLO `duration_ms` > 8.3 at most 2 per foreground minute |
| `app.timeline_layout` | How long did timeline layout take during streaming? | `duration_ms` ms<br>`items` count | none | emit `duration_ms` ≥ 2<br>SLO `duration_ms` > 8.3 at most 2 per foreground minute |
| `app.cell_configure` | How long did configuring a timeline row take, especially large tool output? | `duration_ms` ms<br>`expanded` bool (optional) | `row_type`*<br>`tool`<br>`content_type`<br>`output_size` (bucket) | emit `duration_ms` ≥ 1<br>SLO `duration_ms` > 8.3 at most 2 per foreground minute |
| `app.render_strategy` | How long did highlighting, ANSI parsing, or diff building take for a tool row? | `duration_ms` ms | `render_mode`*<br>`input_size`* (bucket)<br>`language` | emit `duration_ms` ≥ 1 |
| `app.tool_row_measure` | How long did measuring a tool row's width or viewport take? | `duration_ms` ms | `measure`*<br>`input_size`* (bucket) | emit `duration_ms` ≥ 1 |
| `app.markdown_streaming` | How long did one streaming markdown parse, build, and apply cycle take? | `duration_ms` ms<br>`segments` count | `surface`*<br>`change`<br>`tail` | emit `duration_ms` ≥ 1<br>SLO `duration_ms` > 8.3 at most 0.5 per foreground minute |
| `app.chat_frame_visit` | How smoothly did the chat timeline draw in one visit while the user scrolled it or an agent turn updated it? Hitch time per second is SUM(hitch_ms) / SUM(duration_ms) × 1000 and hitches per minute SUM(hitches) / SUM(duration_ms) × 60000, pooled over visits, never averaged per visit. | `duration_ms` ms<br>`frames` count<br>`hitches` count<br>`hitch_ms` ms<br>`worst_frame_ms` ms<br>`items` count | `timeline_activity`* | emit `frames` ≥ 2<br>kept across background |
| `app.coalescer_window` | How much stream traffic did the delta coalescer flush per window of 200 flushes (or a non-trivial partial drain)? | `flushes` count<br>`events` count<br>`payload_bytes` bytes | none | none |
| `app.diff_reader_session` | How fast did a review diff open and how smoothly did it scroll? | `open_ms` ms<br>`lines` count<br>`chunks` count<br>`content_width_points` count<br>`scroll_frames` count<br>`hitches` count<br>`hitch_ratio` ratio<br>`worst_frame_ms` ms | none | kept across background |
| `app.file_open` | What did showing a file in the viewer cost in time and memory, by kind and size? | `duration_ms` ms<br>`footprint_before_mb` mb (optional)<br>`footprint_after_mb` mb (optional) | `content_type`*<br>`input_size`* (bucket) | none |
| `app.terminal_scroll_visit` | How smoothly did scrolling run in one SSH terminal visit (every gesture, finger down through coasting, summed)? | `gestures` count<br>`duration_ms` ms<br>`frames` count<br>`hitches` count<br>`hitch_ratio` ratio<br>`worst_frame_ms` ms<br>`deferred_bytes` bytes | `terminal_mode`*<br>`scroll_path`* | emit `frames` ≥ 2<br>kept across background |
| `app.pane_resize_visit` | How smoothly did dividers move and settle in a visit? Pool hitch_ms/duration_ms. | `duration_ms` ms<br>`hitch_ms` ms<br>`worst_frame_ms` ms<br>`reflow_ms` ms | none | kept across background |

#### Attention and Media UX

Human-in-the-loop, sharing, and media playback. Ask response is user dwell time, not app latency.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.live_voice_call_playback` | How smoothly did Live Voice call audio play? | `chunks` count<br>`received_ms` ms<br>`max_gap_ms` ms<br>`underruns` count<br>`flushes` count<br>`min_prime_ms` ms<br>`final_prime_ms` ms<br>`max_lag_ms` ms<br>`audio_restarts` count<br>`echo_cancellation` bool | none | kept across background |
| `app.voice_playback_start` | How long did voice replies and replayable voice media take to start playing? | `duration_ms` ms | `playback_source`*<br>`playback_mode` | none |
| `app.voice_playback_error` | Where did voice playback fail? | none | `playback_source`*<br>`phase`*: `start`, `load`, `stream`, `activate`, `chunk`<br>`error_kind`* | none |
| `app.media_playback_start` | How long from player setup to playable video or audio? | `duration_ms` ms | `media_kind`*<br>`playback_source`<br>`playback_mode` | SLO `duration_ms` TM99 ≤ 2000 |
| `app.media_playback_error` | Where did a media preview or player fail? | none | `media_kind`*<br>`playback_source`<br>`phase`*: `source`, `player_item`, `player_state`, `stall`<br>`error_kind`* | none |
| `app.live_stream_visit` | How did one on-screen view of a live stream go? One event per period the viewer was on screen in an active scene, or played in Picture in Picture (surface pip, a period of its own that ends when the window closes or pauses). first_frame_ms runs from the view's start, or from the stream going live if it was not, to the first picture sent to the renderer, and is absent when none was. reconnects counts sockets opened again after a drop or a decode failure; decode_failures counts frames the renderer failed, configure_failures configurations the device could not make a format from; retries counts Retry taps. result is what the viewer showed when the view ended: undecodable and unavailable are final until Retry. | `duration_ms` ms<br>`first_frame_ms` ms (optional)<br>`reconnects` count<br>`decode_failures` count<br>`configure_failures` count<br>`retries` count | `result`*: `connecting`, `waiting`, `live`, `not_live`, `paused`, `reconnecting`, `ended`, `unavailable`, `undecodable`<br>`surface`<br>`video_codec` | kept across background |
| `app.ask_response` | How long did a visible ask card block the agent before answer or ignore? | `duration_ms` ms<br>`questions` count<br>`answered` count<br>`ignored` count<br>`multi_select_questions` count<br>`selected` count<br>`custom` bool<br>`allow_custom` bool | `result`*: `answered`, `empty`, `ignored`<br>`surface`<br>`response_encoding` | kept across background |
| `app.share_export` | How long did rendering share-sheet content take? | `duration_ms` ms | `export_format`*<br>`content_type` | emit `duration_ms` ≥ 1 |
| `app.share_prepare` | How long did the shared-session redaction preflight take, and what did it find? | `duration_ms` ms<br>`findings` count (optional)<br>`replacements` count (optional)<br>`blocked` bool (optional)<br>`can_publish` bool (optional)<br>`redact_emails` bool<br>`redact_phones` bool<br>`redact_user_paths` bool<br>`redact_ip_addresses` bool<br>`redact_jwt_bearer` bool<br>`redact_names` bool<br>`redact_skills` bool | `status`*: `ok`, `error`<br>`error_kind` | none |
| `app.share_publish` | How long did publishing a shared session take? | `duration_ms` ms<br>`findings` count (optional)<br>`replacements` count (optional)<br>`redact_emails` bool<br>`redact_phones` bool<br>`redact_user_paths` bool<br>`redact_ip_addresses` bool<br>`redact_jwt_bearer` bool<br>`redact_names` bool<br>`redact_skills` bool | `status`*: `ok`, `error`<br>`error_kind` | none |
| `app.quick_session_create` | How long did creating a quick session take, and did it fail? An intent whose prompt was not delivered is status=error, error_kind=prompt_delivery. | `duration_ms` ms<br>`has_message` bool<br>`has_model` bool<br>`has_attachments` bool (optional)<br>`has_repo_refs` bool (optional)<br>`has_agent` bool (optional)<br>`incognito` bool (optional) | `origin_surface`*<br>`workspace_selection`<br>`worktree`<br>`session_engine`<br>`status`*: `ok`, `error`<br>`error_kind` | none |
| `server.ask_round_trip` | How long from a direct ask UI request to the user's answer? | `duration_ms` ms<br>`questions` count | `status`*: `ok`, `cancelled` | none |
| `server.live_stream_publish` | How did one live-stream publish go, recorded when it ended: how long, the video frames the relay took from its publisher and their payload bytes, its AAC audio frames and their payload bytes apart (audio_*; stream_audio says whether the publish carried AAC or sent audio the relay drops), the viewers who joined and the most at once, the bytes relayed to them, and how often a slow viewer skipped ahead to the next keyframe? reader_* fields count local FLV readers (`oppi stream read`) the same way, apart from viewers. reason says why it ended: the publisher stopped or hung up, went idle, was closed by the server (the stream was removed or Live Streams turned off), sent video the relay does not carry, broke the protocol (for an extension, sent an invalid FLV stream), the stream was paused, or the server stopped. ingest says whether the publisher came over RTMP or was an extension (plugin). | `duration_ms` ms<br>`frames` count<br>`ingest_bytes` bytes<br>`audio_frames` count<br>`audio_ingest_bytes` bytes<br>`viewer_joins` count<br>`viewers_peak` count<br>`sent_bytes` bytes<br>`viewer_skips` count<br>`reader_joins` count<br>`readers_peak` count<br>`read_bytes` bytes<br>`reader_skips` count | `reason`*: `publisher_left`, `idle_timeout`, `stream_closed`, `unsupported_video`, `protocol_error`, `paused`, `server_restart`<br>`ingest`*<br>`video_codec`<br>`stream_audio` | none |
| `server.live_stream_refused` | Why was a live-stream publisher refused, or an RTMP connection dropped before it published: an unknown publish key, a stream that already has a publisher, a paused stream, a connection from off this Mac, a step that missed its deadline, a protocol error, or a play request? | none | `reason`*: `unknown_key`, `busy`, `paused`, `not_loopback`, `deadline`, `protocol_error`, `play_refused`<br>`ingest`* | none |

#### Dictation UX

Client dictation and voice input as the user experiences it.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.dictation_prewarm` | How long did prewarming the voice pipeline take? | `duration_ms` ms | `voice_engine`*<br>`locale`<br>`trigger`<br>`fallback_reason`<br>`status`*: `ok`, `cancelled`, `error`<br>`error_kind` | SLO `duration_ms` TM99 ≤ 100 when status=ok |
| `app.dictation_setup` | How long from starting dictation to recording, per setup phase? Failed or cancelled setups carry only total_ms. | `total_ms` ms<br>`model_ready_ms` ms (optional)<br>`transcriber_create_ms` ms (optional)<br>`analyzer_start_ms` ms (optional)<br>`audio_session_ms` ms (optional)<br>`audio_start_ms` ms (optional)<br>`route_settle_ms` ms (optional)<br>`retry_ms` ms (optional)<br>`engine_start_ms` ms (optional)<br>`first_audio_wait_ms` ms (optional)<br>`audio_sample_rate` count (optional) | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route`<br>`fallback_reason`<br>`status`*: `ok`, `cancelled`, `error`<br>`error_kind` | SLO `total_ms` TM99 ≤ 350 when status=ok; limit 700 when audio_inputs=BluetoothHFP\|BluetoothLE, judged as `<device> bluetooth` |
| `app.dictation_first_result` | How long until the user saw the first transcript feedback? | `duration_ms` ms | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route`<br>`result_type` | SLO `duration_ms` TM99 ≤ 6000 |
| `app.dictation_end` | How did a completed dictation take finish: finalize latency, length, and quality? | `finalize_ms` ms<br>`session_ms` ms<br>`audio_duration_ms` ms<br>`result_updates` count<br>`preview_final_delta_ratio` ratio<br>`input_level_peak_ratio` ratio<br>`step_p50_ms` ms (optional)<br>`step_p95_ms` ms (optional)<br>`step_p99_ms` ms (optional)<br>`step_max_ms` ms (optional)<br>`steps_coalesced` count (optional)<br>`first_committed_ms` ms (optional)<br>`thermal_state` count (optional)<br>`decode_count` count (optional)<br>`thermal_state_max` count (optional)<br>`thermal_fallback` bool (optional)<br>`memory_peak_mb` mb (optional)<br>`live_catchup_ms` ms (optional)<br>`live_committed_words` count (optional)<br>`live_missing_run_max` count (optional)<br>`batch_retried` bool (optional)<br>`live_retracted_words` count (optional)<br>`speech_ratio` ratio (optional)<br>`live_vetoed_steps` count (optional)<br>`pause_pass_count` count (optional)<br>`pause_pass_failures` count (optional)<br>`pause_pass_p50_ms` ms (optional)<br>`pause_pass_p95_ms` ms (optional)<br>`pause_pass_max_ms` ms (optional)<br>`final_segments` count (optional)<br>`final_segments_scored` count (optional) | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route`<br>`live_final_pass`<br>`final_segment_languages` | SLO `finalize_ms` TM99 ≤ 500<br>SLO `preview_final_delta_ratio` TM99 ≤ 0.15 |
| `app.dictation_capture_error` | Did audio capture fail while dictating? Setup failures are app.dictation_setup errors. | none | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route`<br>`error_kind`* | none |
| `app.dictation_cancel` | Did the user cancel a dictation take after recording started? | none | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route` | none |
| `app.dictation_mic_outside_take` | Did a dictation microphone open while no take was running, and how long did it stay open? The mic must open only for a take a person started. open_ms is absent when the app left the foreground with the mic still open. | `open_ms` ms (optional) | `voice_engine`*<br>`locale`<br>`trigger`<br>`opener`* | none |
| `app.dictation_interrupted` | Did something other than the person's Stop or Cancel end a dictation take, and did the composer keep its words? audio_session: a call, Siri or another app took the audio session, and the take finished as Stop would (a take still starting is cancelled, with no session_ms); route_lost: the microphone went away and capture could not be rebuilt; backend_drop: the speech backend or its connection failed while recording. audio_interruption_reason is the reason iOS gave for an audio_session interruption. kept_text is 1 when the take had words to hand over. Route and backend failures also count as app.dictation_capture_error; this event says the take's words were kept. | `session_ms` ms (optional)<br>`kept_text` bool | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route`<br>`interruption`*<br>`audio_interruption_reason` | kept across background |
| `app.dictation_final_pass` | How long did a dictation take wait from Stop to its final text, did its own final pass finish, time out or fail, what gave the text instead, and what ended the take? One per take that reached Stop, for every engine; a cancelled take has none. duration_ms runs from Stop until the final text or its fallback. result: finished (the final pass gave the text, or ran as designed through Apple's offline pass, as at critical heat), timed_out (Stop stopped waiting for it at its bound), failed (its engine, connection or capture failed). | `duration_ms` ms | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route`<br>`result`*: `finished`, `timed_out`, `failed`<br>`fallback`*<br>`stop_path`* | kept across background |
| `app.dictation_final_pass_waiting` | Is a dictation take's final pass still running long after Stop? Sent once at 5 s and again at 15 s while the take still waits; waited_ms is how long it had waited. | `waited_ms` ms | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route`<br>`stop_path`* | kept across background |
| `app.dictation_final_pass_undone` | Did the user undo a dictation final pass back to the live text, and how many words had the final pass changed? | `changed_words` count | `voice_engine`*<br>`locale`<br>`trigger`<br>`model_path`<br>`stt_provider`<br>`stt_provider_kind`<br>`stt_backend`<br>`stt_model`<br>`audio_category`<br>`audio_mode`<br>`audio_inputs`<br>`audio_outputs`<br>`audio_route` | none |
| `app.cohere_model` | How did a Cohere on-device model lifecycle step go: download, conversion, delete, load, or unload, its duration, bytes, and any failure kind? | `duration_ms` ms (optional)<br>`model_bytes` bytes (optional) | `stt_model`*<br>`phase`*: `download`, `convert`, `delete`, `load`, `unload`<br>`status`*: `ok`, `cancelled`, `error`<br>`error_kind` | kept across background |

#### Dictation Backend

Server speech-to-text and finalize work.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `server.dictation_first_audio` | How long from dictation_start to the first audio frame? | `duration_ms` ms | `stt_provider`*<br>`stt_backend`*<br>`stt_model`* | none |
| `server.dictation_first_result` | How long until the first visible streaming transcript, and how much audio had arrived? | `duration_ms` ms<br>`audio_ms` ms | `stt_provider`*<br>`stt_backend`*<br>`stt_model`* | none |
| `server.dictation_finalize` | How did a server dictation session finish: session length, final STT latency and real-time factor, total finalize time, and retried audio uploads? error_kind stt_final_incomplete counts takes the backend never finalized; stt_audio_lost counts takes whose audio upload failed past its retries. Both keep their best text, marked incomplete for the app. | `session_ms` ms<br>`audio_duration_ms` ms<br>`result_updates` count<br>`audio_retries` count (optional)<br>`stt_ms` ms (optional)<br>`stt_audio_ratio` ratio (optional)<br>`finalize_ms` ms (optional) | `stt_provider`*<br>`stt_backend`*<br>`stt_model`*<br>`status`*: `ok`, `error`<br>`result`: `transcribed`, `no_audio`<br>`error_kind`: `stt`, `stt_final_incomplete`, `stt_audio_lost` | SLO `stt_ms` TM99 ≤ 200<br>SLO `stt_audio_ratio` TM99 ≤ 0.1<br>SLO `finalize_ms` TM99 ≤ 250 |
| `server.dictation_stream_error` | Did the dictation stream refuse a connection or a message? | none | `reason`*: `dictation_unavailable`, `unsupported_message` | none |

#### Session List

Session list compute time and recompute churn.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.session_list_compute` | How long did computing the session list view data take? | `duration_ms` ms<br>`active_sessions` count<br>`stopped_sessions` count | none | emit `duration_ms` ≥ 1<br>SLO `duration_ms` TM99 ≤ 10 |
| `app.session_list_row_compute` | How long did computing the visible session rows take? | `duration_ms` ms<br>`rows` count | none | emit `duration_ms` ≥ 1 |
| `app.session_list_body_rate` | How many times did the session list recompute its rows in one fixed 5 s window, opened by a recompute and closed by a timer (store churn)? | `evaluations` count | none | SLO `evaluations` TM99 ≤ 12 |

#### Device

Client CPU, memory, thermal pressure, and main-thread stalls.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.device_resources` | What did the app cost in CPU and memory, and how much headroom was left, on each screen and state? Sampled every 10 s while active. | `cpu_pct` pct (optional)<br>`memory_mb` mb (optional)<br>`memory_available_mb` mb<br>`thermal_state` count | `screen`<br>`stream_state`<br>`agents`<br>`voice` | SLO `cpu_pct` TM99 ≤ 20<br>SLO `memory_mb` TM99 ≤ 250<br>SLO `memory_available_mb` p1 ≥ 100<br>SLO `thermal_state` > 1 in at most 1% of events |
| `app.memory_warning` | How large was the app when iOS sent a memory warning, and what did it free? | `footprint_before_mb` mb (optional)<br>`footprint_after_mb` mb (optional)<br>`cache_entries` count<br>`cache_bytes` bytes | `screen` | none |
| `app.foreground` | How large was the app when it returned to the foreground? | `footprint_mb` mb (optional)<br>`reconnect` bool | `screen` | none |
| `app.main_thread_stall_detected` | Did the main thread miss the watchdog probe, and how large was the app? | `threshold_ms` ms<br>`footprint_mb` mb (optional)<br>`sequence` count | `screen` | kept across background |
| `app.main_thread_stall_recovered` | How long did a detected main-thread stall last? | `duration_ms` ms<br>`sequence` count | `screen` | kept across background |

#### Server

Resource pressure. event_loop_p99_ms is the ungated trend; the release gate uses event_loop_max_ms.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `server.resources` | How much CPU, memory, GPU, event-loop delay, and concurrency did the server and its host use? Sampled every 30 s while server metrics are on. | `cpu_total_pct` pct<br>`cpu_user_pct` pct<br>`cpu_system_pct` pct<br>`rss_mb` mb<br>`heap_used_mb` mb<br>`heap_total_mb` mb<br>`external_mb` mb<br>`sessions_busy` count<br>`sessions_ready` count<br>`sessions_starting` count<br>`sessions_total` count<br>`sessions_peak` count<br>`ws_connections` count<br>`event_loop_p50_ms` ms<br>`event_loop_p95_ms` ms<br>`event_loop_p99_ms` ms<br>`event_loop_max_ms` ms<br>`event_ring_peak_ratio` ratio (optional)<br>`host_cpu_pct` pct (optional)<br>`host_cpu_cores` count (optional)<br>`host_cpu_limited` bool (optional)<br>`host_load1` count (optional)<br>`host_mem_used_mb` mb (optional)<br>`host_mem_total_mb` mb (optional)<br>`host_mem_limited` bool (optional)<br>`host_disk_used_mb` mb (optional)<br>`host_disk_total_mb` mb (optional)<br>`host_gpu_pct` pct (optional)<br>`host_gpu_cores` count (optional)<br>`host_gpu_mem_used_mb` mb (optional) | `host_scope` | SLO `cpu_total_pct` TM99 ≤ 10<br>SLO `rss_mb` TM99 ≤ 800<br>SLO `heap_used_mb` TM99 ≤ 250<br>SLO `ws_connections` TM99 ≤ 5<br>SLO `sessions_total` TM99 ≤ 8<br>SLO `event_loop_max_ms` TM99 ≤ 100 |

#### Agent Workload

Long values usually mean the agent was working. Call them bad only when correlated with no progress, high TTFT, tool hangs, errors, or missing UI updates. Operational success is not accepted-task correctness.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.session_usage` | How large has a session grown (messages, tokens, edits, context)? | `message_count` count<br>`input_tokens` count<br>`output_tokens` count<br>`mutating_tool_calls` count<br>`files_changed` count<br>`context_tokens` count<br>`context_window` count | `provider`<br>`model` | none |
| `server.turn` | How long did a full agent turn take, how many tools did it run, and did it end in an error? A failed turn's error_kind names the cause: context overflow, provider status class, network, abort, or a crashed agent runtime process. | `duration_ms` ms (optional)<br>`tool_calls` count (optional) | `runtime`*<br>`provider`<br>`model`<br>`thinking`<br>`status`*: `ok`, `error`<br>`error_kind`: `request_too_large`, `overloaded`, `rate_limit`, `auth`, `timeout`, `network`, `cancelled`, `json_parse`, `terminated`, `runtime_crash`, `http_4xx`, `http_5xx`, `other` | none |
| `server.turn_ttft` | How long from agent_start to the first text or thinking token on the server? | `duration_ms` ms | `runtime`*<br>`provider`<br>`model`<br>`thinking` | none |
| `server.turn_usage` | How many tokens and how much money did turns use, per route? | `input_tokens` count<br>`output_tokens` count<br>`cost_usd_micros` usd_micros | `runtime`*<br>`provider`<br>`model`<br>`thinking` | aggregate per 60 s: sum `input_tokens`, sum `output_tokens`, sum `cost_usd_micros` |
| `server.tool_call` | How long did a tool call take and did it fail mechanically? Unpaired ends have no duration. | `duration_ms` ms (optional) | `runtime`*<br>`provider`<br>`model`<br>`thinking`<br>`tool`*<br>`status`*: `ok`, `error` | none |
| `server.auto_retry` | How often did Pi auto-retry a turn? | `attempt` count | `runtime`*<br>`provider`<br>`model`<br>`thinking` | none |
| `server.compaction` | How long did auto-compaction take, and did it finish? | `duration_ms` ms (optional) | `runtime`*<br>`provider`<br>`model`<br>`thinking`<br>`status`*: `ok`, `error`, `cancelled`<br>`result`: `will_retry` | none |

#### Server Operations

HTTP routes, WebSocket plumbing, push, MCP, schedules, and session lifecycle drill-down.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `server.ws_first_message` | How long from WebSocket open to the first client message? | `duration_ms` ms | `stream`* | none |
| `server.ws_ping` | What is the server-initiated ping round-trip time? | `rtt_ms` ms | none | none |
| `server.ws_ping_timeout` | Did the server terminate a dead connection after missed pongs? | none | none | none |
| `server.ws_session` | How long did a WebSocket connection live, how busy was it, and how did it close? | `duration_ms` ms<br>`messages_sent` count<br>`messages_received` count | `stream`*<br>`close_code`* | none |
| `server.ws_message_sent` | How many frames did the server send, by stream and message type? | `messages` count | `stream`*<br>`message_type`* | aggregate per 60 s: sum `messages` |
| `server.ws_message_received` | How many frames and binary bytes did the server receive, by stream and type? | `messages` count<br>`binary_bytes` bytes | `stream`*<br>`message_type`* | aggregate per 60 s: sum `messages`, sum `binary_bytes` |
| `server.session_create` | How long did creating a session runtime take? | `duration_ms` ms | none | none |
| `server.sdk_session_setup` | How did classic SDK session creation split between SDK setup and extension bind? | `sdk_ms` ms<br>`bind_ms` ms | none | none |
| `server.session_end` | Why did sessions end? | none | `reason`*: `completed`, `stopped`, `error`, `idle_timeout`, `server_restart`, `store_failed`, `other` | none |
| `server.http_request` | How long did an HTTP request take, how long until its first body byte, and how many body bytes did it write? A streamed response (spoken audio, a file piped from disk) lasts as long as it streams, so its wait is first_byte_ms, not duration_ms. Fast successful routine routes are omitted. | `duration_ms` ms<br>`first_byte_ms` ms (optional)<br>`response_bytes` bytes (optional) | `method`*<br>`path_pattern`*<br>`status_code`*<br>`response_body` | none |
| `server.http_requests` | How many HTTP requests did each route answer, and how many failed (status 400 or more)? Every request counts, the fast routine ones server.http_request leaves out included. | `requests` count<br>`errors` count | `method`*<br>`path_pattern`* | aggregate per 60 s: sum `requests`, sum `errors` |
| `server.telemetry_dropped` | Which uploaded app events did ingest refuse, why, and from which build and device? One record per event name and reason in an upload, carrying the upload's client envelope. The review marks a device's SLO on that event missing, not ok. | `count` count | `dropped_event`*<br>`drop_reason`* | none |
| `server.mcp_connect` | How long did a durable session's first connect to an MCP server take, at session start or at the first call of a codemode-only server, and did it fail? | `duration_ms` ms | `status`*: `ok`, `error`<br>`error_kind`: `auth`, `connect`, `config` | none |
| `server.schedule_run` | How long did dispatching a schedule run take, and why did it fail? | `duration_ms` ms | `run_kind`*<br>`status`*: `ok`, `error`<br>`reason`: `lease_lost`, `not_found`, `launch_in_progress`, `other` | none |
| `server.push` | How did a push send resolve, in which envelope suite, and how long did seal-and-relay take? | `send_ms` ms (optional) | `notification`*<br>`suite`<br>`result`*: `delivered`, `gone`, `rejected`, `unavailable`, `failed`, `throttled`, `no_activity` | none |
| `server.sqlite_slow_call` | Which synchronous SQLite calls held the server's event loop for 100 ms or more, on which kind of database, doing what? A commit includes the automatic WAL checkpoint it may run. Not timed: the driver opening a file, and calls while the server is constructed. ts is when the call ended. Read it beside server.resources event_loop_max_ms. | `duration_ms` ms | `sqlite_database`*<br>`sqlite_operation`* | none |

#### Feature Use

How often a feature with no usage signal of its own is used: evidence for keep-or-cut decisions, not health.

| Event | Answers | Fields | Tags | Emit, storage, SLO |
| --- | --- | --- | --- | --- |
| `app.feature_open` | Was a feature with no other usage signal opened or turned on? One event per open or activation (a sheet, screen, or mode opening, a reader task edit, a key command run, an unlock prompt), never per frame or redraw. | none | `feature`* | none |
| `app.chart_draw` | How was a distinct chart drawn — natively, through the Vega engine, or as its fallback card — where, how long the draw took, and how many rows and which marks it drew? One event per chart applied to a block, once per surface per app run: never per frame, scroll, cell reuse, resize, data refresh, title rewrite, or selection. The engine's own time is app.chart_load's. | `draw_ms` ms | `draw_path`*<br>`chart_source`*<br>`surface`*<br>`fallback_reason`<br>`chart_rows` (bucket)<br>`chart_marks` | none |

<!-- telemetry-catalog:end -->

## Reading events

- Front-page events (catalog `group`) answer a user-visible question with a unit, owner, bounded tags, and a threshold or trend; drill-down events explain them and never define product health alone.
- `server.turn.duration_ms` is workload, not latency: a long turn matters only alongside missing progress, high TTFT, stuck tools, errors, blocked asks, or disconnected clients. Turn and tool events carry a required `runtime` tag and the configured route; `server.tool_call` pairs calls by `toolCallId`, and `status=ok` means no mechanical error, not a correct task. Neither carries tool arguments, output, or paths.
- `storage.aggregate` events store one row per flush window: `SUM` its fields, never count rows as events. `server.http_request` skips fast routine successes, timing a `streamed` one by `first_byte_ms`; `server.http_requests` counts all. Filter optional fields `IS NOT NULL` before averaging.
- Release gates: `app.workspace_load` TM99 1000 ms, `app.session_switch` TM99 600 ms, and `server.resources.event_loop_max_ms` TM99 100 ms (`event_loop_p99_ms` is a trend, not a second gate).

## Lifecycle and hang correlation

- The client persists a bounded diagnostic context (ids, coarse screen, scene phase, last lifecycle step, stream state, large-payload counts), never content, URLs, or paths. The first write in a new process rotates it into a previous-process slot, which MetricKit serialization uses, because MetricKit delivers crash and hang diagnostics after the process ended.
- A release-build watchdog probes the main thread once per second while active (700 ms threshold) and for ten seconds after backgrounding. Background steps, watchdog events, MetricKit notices, and `Navigation` breadcrumbs flush the client-log queue in order, so a crash shortly after still has the route; breadcrumbs carry no prompt, file contents, or paths.

## Build identity

`clients/apple/scripts/stamp-git-commit.sh` stamps `OPPIGitCommit` (12-character SHA, plus `-dirty`) through a prefix header that Info.plist preprocessing expands, because `ProcessInfoPlistFile` overwrites post-build plist edits. It fails the build when git cannot read the checkout and never stamps a placeholder (on Xcode Cloud it marks the checkout safe), so every compile lane runs in a git checkout. The server stores `client.gitCommit` only when it is a short SHA (optionally `-dirty`), so a bad stamp cannot store a path.

## Adding or changing an event

1. Declare it in `server/src/shared/telemetry/catalog.ts` first: the user question it answers (its `description`), fields with units, bounded tags (reuse a key with the same meaning or add one with one meaning in `server/src/shared/telemetry/tags.ts`), `group`, and any `emit`, `storage`, `slo`. Say whether it is front-page, drill-down, or temporary, and what removes or promotes it.
2. `app.*`: run `bun server/scripts/generate-telemetry-catalog.ts` and record the generated struct; server: `ServerTelemetry.record`.
3. `cd server && npm run check`, fix what `check-telemetry.ts` reports, and commit the regenerated Swift and tables.
4. Raw platform error details (`NSURLErrorDomain`, HTTP status, close reasons) go in log lines; events carry bounded numbers. Prefer fewer, better-shaped events; aggregate, sample, demote, or delete high-volume ones that inform no release decision. Tests never pin event names or wording.
