/**
 * Telemetry catalog: the single declaration of every telemetry event Oppi
 * records. Pure data plus types; no runtime imports (the review groups live in
 * `groups.ts`, the `name` tag rules in `name-tag-rules.ts`).
 *
 * Every consumer derives from this file or is checked against it:
 * - server ingest (`POST /telemetry/events`) validates app events against it,
 * - server emitters get compile-time types from it (`ServerTelemetry.record`),
 * - the server collector reads `storage` to aggregate before writing,
 * - `scripts/generate-telemetry-catalog.ts` writes the Swift event structs,
 * - `scripts/telemetry-review.ts` reads groups, units, and SLOs,
 * - `scripts/check-telemetry.ts` enforces the invariants below in `npm run check`.
 *
 * Rules (enforced by check-telemetry):
 * - Event names are `<origin>.<snake_case>`; origin `app` (Apple client) or `server`.
 * - Field names are snake_case and end with their unit suffix (`_ms`, `_bytes`,
 *   `_mb`, `_pct`, `_ratio`, `_usd_micros`); `count` and `bool` fields have none.
 * - Tag keys are snake_case and have exactly one meaning, declared once in
 *   `TAGS`. Numbers are never tags (counts and sizes are fields); IDs are never
 *   tags (`sessionId`/`workspaceId` are record fields).
 * - An event may narrow an enum tag to a subset of its vocabulary.
 * - Removed events are deleted, not retired.
 */

import type { GroupKey } from "./groups.js";

export type TelemetryOrigin = "app" | "server";

/**
 * `pct` is 0–100 (may exceed 100 for multi-core CPU), `ratio` is 0–1,
 * `bool` is 0 or 1, `usd_micros` is integer millionths of a US dollar.
 */
export type FieldUnit = "ms" | "count" | "bytes" | "mb" | "pct" | "ratio" | "usd_micros" | "bool";

export interface FieldSpec {
  readonly unit: FieldUnit;
  /** Absent on some occurrences of the event (for example a phase that never ran). */
  readonly optional?: true;
}

export type FieldDef = FieldUnit | FieldSpec;

export interface BucketEdge {
  readonly name: string;
  /** Exclusive upper bound of the measured value; the last bucket has none. */
  readonly below?: number;
}

/**
 * - `enum`: closed value set; events may narrow it.
 * - `bucket`: a number mapped to a named bucket; both sides share the edges.
 * - `name`: open but bounded identifier matching `NAME_TAG_PATTERN` (`name-tag-rules.ts`) that does
 *   not look like a host, URL, or path (`looksLikeLocation`); anything else is
 *   stored as `unknown`. `route` lets a value start with `/` (a normalized
 *   route template such as `/workspaces/:workspaceId`); no other key may.
 */
export type TagDef =
  | { readonly kind: "enum"; readonly values: readonly string[]; readonly description: string }
  | {
      readonly kind: "bucket";
      readonly source: FieldUnit;
      readonly buckets: readonly BucketEdge[];
      readonly description: string;
    }
  | { readonly kind: "name"; readonly description: string; readonly route?: true };

export interface TagUse {
  readonly required?: true;
  /** Narrowed subset of an enum tag's vocabulary. */
  readonly values?: readonly string[];
}

/**
 * Drop the event when `field` is present and outside `[min, max)`. A rule with
 * `where` applies only when every listed tag has one of the listed values.
 * Applied by the emitter (Swift generated code, server emitters) and again at
 * ingest.
 */
export interface EmitRule {
  readonly field: string;
  readonly min?: number;
  readonly max?: number;
  readonly where?: Readonly<Record<string, readonly string[]>>;
}

export type AggregateOp = "sum";

/**
 * Server only. `aggregate` folds every event with the same tag set, session,
 * and workspace in one collector flush window (60 s) into one record, combining
 * each field with its op. Without `storage`, every event is one record.
 */
export interface StorageSpec {
  readonly aggregate: Readonly<Record<string, AggregateOp>>;
}

/**
 * A release SLO on one field, judged per device (once for server events) by one statistic:
 * `tm99` caps the trimmed mean of the lowest 99%; `p1` floors the 1st percentile (a
 * headroom's low tail); `over` + `perMinute` caps values above `over` per foreground minute
 * (`FOREGROUND_CLOCK`); `over` + `share` caps the share of values above `over`.
 */
export type SloSpec = {
  readonly field: string;
  readonly label: string;
  /** Only events whose tags match count toward the SLO series. */
  readonly where?: Readonly<Record<string, readonly string[]>>;
  /**
   * Events whose tags match stay in the SLO series but are judged per device in a verdict of their
   * own, `<device> <as>`, against `limit` (the same statistic): a route that cannot meet the
   * SLO's limit by design keeps a bound that still catches its regressions.
   */
  readonly split?: {
    readonly where: Readonly<Record<string, readonly string[]>>;
    readonly as: string;
    readonly limit: number;
  };
} & (
  | { readonly tm99: number }
  | { readonly p1: number }
  | { readonly over: number; readonly perMinute: number }
  | { readonly over: number; readonly share: number }
);

/** Foreground time: one sample of `event` every `seconds` while the app is active. */
export const FOREGROUND_CLOCK = { event: "app.device_resources", seconds: 10 } as const;

export interface EventDef {
  /** The question this event answers. */
  readonly description: string;
  readonly group: GroupKey;
  readonly fields: Readonly<Record<string, FieldDef>>;
  readonly tags?: Readonly<Record<string, TagUse>>;
  readonly emit?: readonly EmitRule[];
  readonly storage?: StorageSpec;
  readonly slo?: readonly SloSpec[];
  /** App only. Otherwise the app drops an event whose longest `_ms` value, as an interval ending
   * when recorded, overlapped a background period; set when that time may rightly run there. */
  readonly spansBackground?: true;
}

// ── Tag vocabulary ──

const SIZE_BUCKETS = [
  { name: "under_1kb", below: 1_000 },
  { name: "under_10kb", below: 10_000 },
  { name: "under_50kb", below: 50_000 },
  { name: "under_200kb", below: 200_000 },
  { name: "over_200kb" },
] as const satisfies readonly BucketEdge[];

/** Chart rows: a few points, a dashboard's months, a file's rows, up to the caps. */
const ROW_BUCKETS = [
  { name: "under_10", below: 10 },
  { name: "under_100", below: 100 },
  { name: "under_1k", below: 1_000 },
  { name: "under_10k", below: 10_000 },
  { name: "over_10k" },
] as const satisfies readonly BucketEdge[];

const TAGS = {
  status: {
    kind: "enum",
    values: ["ok", "error", "cancelled", "timeout"],
    description:
      "Mechanical outcome of the measured operation. Success is always `ok`; failure `error`.",
  },
  result: {
    kind: "enum",
    values: [
      // app.catchup
      "missing_epoch_baseline",
      "missing_epoch",
      "seq_regression",
      "epoch_baseline",
      "epoch_changed",
      "no_gap",
      "fetch_failed",
      "not_live",
      "epoch_mismatch",
      "ring_miss",
      "applied",
      // app.ws_wait
      "already_connected",
      "connected",
      "timeout",
      // server.compaction
      "will_retry",
      // server.push
      "delivered",
      "gone",
      "rejected",
      "unavailable",
      "failed",
      "throttled",
      "no_activity",
      // app.ask_response
      "answered",
      "empty",
      "ignored",
      // server.dictation_finalize
      "transcribed",
      "no_audio",
      // server.ws_auth_renew
      "renewed",
      // app.rex_reconnect
      "resumed",
      "attached",
      "gave_up",
      // app.live_stream_visit (the viewer's phase when the view ended)
      "connecting",
      "waiting",
      "live",
      "paused",
      "reconnecting",
      "ended",
      "undecodable",
      // app.chart_load
      "native",
      "engine",
      "fallback",
      // app.dictation_final_pass (also "failed")
      "finished",
      "timed_out",
    ],
    description: "Event-specific domain outcome; each event narrows it.",
  },
  reason: {
    kind: "enum",
    values: [
      // app.fresh_content_lag
      "cache_hit",
      "conversation_stream",
      "reconnect_conversation_stream",
      "reconnect_no_gap",
      "reconnect_applied",
      "reconnect_full_reload_scheduled",
      "stream_seq",
      "history_empty",
      "history_applied_empty",
      "history_deferred_to_live",
      "history_unchanged",
      "history_applied",
      "history_replayed",
      "history_first_message_fallback",
      // app.app_event_stream_reconnect
      "receive_error",
      "handshake_http",
      "protocol_close",
      "recoverable_receive",
      "ping_watchdog",
      "auth_current_token",
      "auth_refresh",
      // server.session_end
      "completed",
      "stopped",
      "error",
      "idle_timeout",
      "server_restart",
      "store_failed",
      // server.schedule_run
      "lease_lost",
      "not_found",
      "launch_in_progress",
      // server.dictation_stream_error
      "dictation_unavailable",
      "unsupported_message",
      "other",
      // server.ws_auth_renew
      "unknown_token",
      "expired",
      "revoked",
      "evicted",
      "wrong_device",
      "not_renewable",
      "past_deadline",
      "gate_denied",
      "rate_limited",
      // server.live_stream_refused, server.live_stream_publish
      "unknown_key",
      "busy",
      "not_loopback",
      "deadline",
      "protocol_error",
      "play_refused",
      "publisher_left",
      "stream_closed",
      "unsupported_video",
      "paused",
      // app.chart_load
      "invalid_content",
      "unsupported_content",
      "over_budget",
      "file_unavailable",
      "engine_busy",
      // app.embed_file_read
      "refused",
    ],
    description: "Why the event happened; each event narrows it.",
  },
  error_kind: {
    kind: "enum",
    values: [
      "network",
      "timeout",
      "decode",
      "cancelled",
      "not_connected",
      "no_connection",
      "no_workspace",
      "agent_launch_failed",
      "request_failed",
      "prompt_delivery",
      "http_status",
      "url_error",
      "misconfigured",
      "capture_buffer_overflow",
      "bluetooth_route_lost",
      "route_lost",
      "capture_pipeline_dead",
      "engine_stopped",
      "converter_failed",
      "unsupported_mime",
      "remote_error",
      "invalid_format",
      "oversized_chunk",
      "avfoundation",
      "stt",
      "stt_final_incomplete",
      "stt_audio_lost",
      "request_too_large",
      "overloaded",
      "rate_limit",
      "auth",
      "connect",
      "config",
      "json_parse",
      "terminated",
      // server.turn
      "runtime_crash",
      "http_4xx",
      "http_5xx",
      // app.cohere_model
      "checksum_mismatch",
      "insufficient_space",
      "conversion_failed",
      "insufficient_memory",
      "other",
    ],
    description:
      "Coarse error class, one vocabulary for every event. Never a platform type name, error text, or code.",
  },
  phase: {
    kind: "enum",
    values: [
      "initial",
      "refresh",
      "deferred",
      "start",
      "load",
      "stream",
      "activate",
      "chunk",
      "source",
      "player_item",
      "player_state",
      "stall",
      "download",
      "convert",
      "delete",
      "unload",
    ],
    description: "Step of the operation in which the event happened; each event narrows it.",
  },
  transport: {
    kind: "enum",
    values: ["paired", "lan", "unix", "local"],
    description:
      "Client connection transport path. `local` is on-device work with no server connection.",
  },
  route: {
    kind: "enum",
    values: ["lan", "socks", "system_vpn", "paired"],
    description:
      "Client network route. `system_vpn` is inferred: MagicDNS without a published embedded SOCKS proxy.",
  },
  host_kind: {
    kind: "enum",
    values: ["tailscale", "local", "ip", "dns"],
    description: "Class of the server host. Never the host itself.",
  },
  path_type: {
    kind: "enum",
    values: ["wifi", "cell", "eth", "other", "unknown"],
    description: "Device network interface type.",
  },
  stream: {
    kind: "enum",
    values: ["session", "dictation", "app_events", "screens", "media"],
    description: "Server WebSocket stream.",
  },
  message_type: {
    kind: "name",
    description:
      "Protocol message type of a WebSocket frame, or `binary` / `binary_audio` / `client_frame_ignored`.",
  },
  close_code: { kind: "name", description: "WebSocket close code as a decimal string." },
  connection_state: {
    kind: "enum",
    values: ["connected", "connecting", "disconnected", "reconnecting", "no_stream"],
    description:
      "Client focused-stream connection state before a wait began; `no_stream` when no stream existed.",
  },
  stream_state: {
    kind: "name",
    description:
      "Client focused-stream coordinator state (`idle`, `connectingTransport`, `queueSync.initial`, `streaming`, …).",
  },
  intent: {
    kind: "enum",
    values: ["steer", "follow_up"],
    description: "Composer queue intent of a busy send.",
  },
  queue_event: {
    kind: "enum",
    values: ["queue_state", "queue_item_started"],
    description: "Queue frame that revealed a stale client queue.",
  },
  command: { kind: "name", description: "Session command type (`get_queue`, `prompt`, …)." },
  provider: {
    kind: "name",
    description:
      "LLM provider from the session-configured canonical `provider/modelId` route. Omitted when missing or malformed.",
  },
  model: {
    kind: "name",
    description:
      "LLM model id after the first `/` of the session-configured route. Never a family alias.",
  },
  thinking: {
    kind: "enum",
    values: ["off", "minimal", "low", "medium", "high", "xhigh", "max"],
    description: "Session-configured Pi thinking level. Per-response reasoning can differ.",
  },
  runtime: {
    kind: "enum",
    values: ["oppi", "durable", "pi-tui"],
    description:
      "Session runtime: `oppi` (classic SDK), `durable` (live durable engine), `pi-tui` (terminal mirror).",
  },
  tool: {
    kind: "name",
    description: "Sanitized tool name. Never arguments, output, or paths.",
  },
  method: { kind: "name", description: "HTTP method." },
  path_pattern: {
    kind: "name",
    route: true,
    description:
      "Normalized HTTP route pattern (`/workspaces/:workspaceId`), or `unregistered`. Never a raw path.",
  },
  status_code: { kind: "name", description: "HTTP status code as a decimal string." },
  notification: {
    kind: "enum",
    values: [
      "blocked",
      "error",
      "notify",
      "live_stream_started",
      "pairing_approval",
      "device_enrolled",
      "plugin_disabled",
      "live_activity_start",
      "live_activity_update",
      "live_activity_end",
    ],
    description: "Push notification kind.",
  },
  suite: {
    kind: "enum",
    values: ["aes-256-gcm", "xwing-aes-256-gcm"],
    description:
      "Envelope suite a push was sealed with: `xwing-aes-256-gcm` is post-quantum (X-Wing), `aes-256-gcm` classical (X25519).",
  },
  run_kind: {
    kind: "enum",
    values: ["due", "manual"],
    description: "What started a schedule run.",
  },
  host_scope: {
    kind: "enum",
    values: ["host", "container"],
    description:
      "Whether `host_*` fields describe the machine or the container Oppi runs in (cgroup limits).",
  },
  load_path: {
    kind: "enum",
    values: [
      "cache_hit",
      "cache_miss",
      "full_reload",
      "first_message_fallback",
      "conversation_stream",
      "open",
      "return_from_chat",
    ],
    description: "How a screen's content was loaded.",
  },
  load_source: {
    kind: "enum",
    values: ["cache", "history", "history_replay", "history_first_message_fallback"],
    description: "Where the timeline reducer rebuilt its state from.",
  },
  row_type: {
    kind: "name",
    description: "Timeline row type (`tool`, `load_more`, `quiet_work`, …).",
  },
  row_kind: {
    kind: "name",
    description: "Timeline cell kind, one per `TimelineCellFactory.Kind` (`assistant`, `tool`, …).",
  },
  content_type: {
    kind: "name",
    description: "Kind of rendered or shared content (`code`, `diff`, `markdown`, …).",
  },
  output_size: {
    kind: "bucket",
    source: "bytes",
    buckets: SIZE_BUCKETS,
    description: "Size class of a tool row's output.",
  },
  input_size: {
    kind: "bucket",
    source: "bytes",
    buckets: SIZE_BUCKETS,
    description: "Size class of the input a render step processed.",
  },
  render_mode: {
    kind: "name",
    description: "Render strategy (`bash.output.deferred`, `code.highlight`, `diff.stream`, …).",
  },
  measure: {
    kind: "name",
    description: "Tool row measurement pass (`width.<name>`, `viewport.<name>`).",
  },
  language: { kind: "name", description: "Syntax-highlight language." },
  rex_route: {
    kind: "enum",
    values: ["ssh", "tailscale"],
    description:
      "How a Rex terminal reached Rex: the SSH bridge on the host, or Rex's own Tailscale serving.",
  },
  terminal_mode: {
    kind: "enum",
    values: ["shell", "herdr", "tmux", "rex"],
    description: "What the SSH terminal runs: a plain shell, Herdr, tmux, or a Rex session.",
  },
  timeline_activity: {
    kind: "enum",
    values: ["scroll", "stream"],
    description:
      "What the visible chat timeline was doing while frames were counted: the user scrolling it (finger down through coasting), or an agent turn putting new content on it with nothing scrolling (only frames near each change count; a turn that changes nothing counts no frames).",
  },
  scroll_path: {
    kind: "enum",
    values: ["history", "wheel", "keys"],
    description: "Where a terminal scroll went: local history, mouse-wheel reports, or arrow keys.",
  },
  change: {
    kind: "enum",
    values: ["append", "block"],
    description:
      "What a streaming markdown cycle did: grew the open block's view in place (`append`), or built views because a block opened or closed (`block`).",
  },
  tail: {
    kind: "enum",
    values: ["text", "table", "fence"],
    description:
      "The block streamed markdown ends in: prose (`text`), a table, or a fenced block such as code, a chart, a diagram or math (`fence`).",
  },
  surface: {
    kind: "name",
    description:
      "UI surface where the event happened (`inline`, `expanded`, `fullscreen.markdown`, …).",
  },
  screen: {
    kind: "name",
    description: "Coarse client screen label from the diagnostic context.",
  },
  agents: {
    kind: "enum",
    values: ["running", "idle"],
    description: "Whether any agent session was running on the device.",
  },
  voice: {
    kind: "enum",
    values: ["on", "off"],
    description: "Whether voice input was active.",
  },
  voice_engine: {
    kind: "enum",
    values: ["speech", "dictation", "server", "cohere"],
    description:
      "Client voice input engine: Apple SpeechTranscriber, Apple DictationTranscriber, server dictation, or on-device Cohere.",
  },
  locale: { kind: "name", description: "BCP 47 keyboard locale (Apple) or auto (Cohere, server)." },
  opener: {
    kind: "enum",
    values: ["prewarm", "model_load", "settings_preview", "ready_at_mic", "unknown"],
    description:
      "What was running when a dictation microphone opened outside a take: a voice prewarm, an on-device model load, the Voice settings page, a Cohere take's own capture (ready-at-mic), or nothing reported.",
  },
  trigger: {
    kind: "name",
    description: "Call site that started the operation (`chat_view_task`, `composer_mic`, …).",
  },
  model_path: {
    kind: "enum",
    values: ["warm_cache", "cold", "join_prewarm", "dictation_audio_ws"],
    description: "How the dictation model or stream was obtained at setup.",
  },
  stt_provider: {
    kind: "name",
    description: "Speech-to-text provider id (`apple_modern_speech`, `stt_mlx_server`, …).",
  },
  stt_provider_kind: {
    kind: "enum",
    values: ["on_device", "local_server"],
    description: "Where speech-to-text runs.",
  },
  stt_backend: { kind: "name", description: "Speech-to-text backend name." },
  stt_model: { kind: "name", description: "Speech-to-text model name." },
  result_type: {
    kind: "name",
    description: "Kind of the first transcript event (`partial`, `final`, …).",
  },
  audio_category: { kind: "name", description: "AVAudioSession category raw value." },
  audio_mode: { kind: "name", description: "AVAudioSession mode raw value." },
  audio_inputs: {
    kind: "name",
    description:
      "AVAudioSession input port types joined with `/`. Port types only, never names or hardware ids.",
  },
  audio_outputs: {
    kind: "name",
    description: "AVAudioSession output port types joined with `/`.",
  },
  audio_route: {
    kind: "enum",
    values: ["built_in_fallback"],
    description: "Set when capture fell back to the built-in microphone.",
  },
  dictation_capture: {
    kind: "enum",
    values: ["raw", "voice_processing", "voice_processing_isolation"],
    description:
      "How the take captured the microphone: the plain input node (`raw`, the default), AVAudioEngine voice processing, or voice processing with the system microphone mode picker (Voice Isolation).",
  },
  microphone_mode: {
    kind: "enum",
    values: ["standard", "wide_spectrum", "voice_isolation", "unknown"],
    description:
      "AVCaptureDevice.activeMicrophoneMode at the end of the take: the system's microphone mode (standard, wide spectrum, voice isolation), or unknown where the system has none.",
  },
  media_kind: {
    kind: "enum",
    values: ["video", "audio", "image", "unknown"],
    description: "Kind of media being played.",
  },
  playback_source: {
    kind: "name",
    description: "Where played media came from (`speech`, `stream_pcm`, `authenticated_media`, …).",
  },
  playback_mode: {
    kind: "name",
    description: "How playback was presented (`manual`, `autoplay`, `fullscreen`, …).",
  },
  response_encoding: {
    kind: "enum",
    values: ["ask", "select", "confirm", "input"],
    description: "How an ask card encodes its answer.",
  },
  export_format: { kind: "name", description: "Share export format (`image`, `pdf`, `source`)." },
  origin_surface: {
    kind: "enum",
    values: ["sheet", "intent"],
    description: "Where a quick session was started: the in-app sheet or an App Intent.",
  },
  workspace_selection: {
    kind: "name",
    description: "How a workspace was chosen (`last_used`, `default`, `first_available`, …).",
  },
  worktree: {
    kind: "enum",
    values: ["main", "other"],
    description: "Whether a session launched on the main worktree.",
  },
  session_engine: {
    kind: "enum",
    values: ["classic", "durable"],
    description: "Session engine chosen at launch.",
  },
  video_codec: {
    kind: "enum",
    values: ["h264", "hevc"],
    description: "Video codec of a live stream, from its publisher's configuration.",
  },
  stream_audio: {
    kind: "enum",
    values: ["aac", "unsupported"],
    description:
      "A live stream publish's audio: AAC the relay carried, or audio it does not carry (another codec or AAC object type), which it dropped while the video went on. Absent for a publish without audio.",
  },
  live_final_pass: {
    kind: "enum",
    values: ["stop", "thermal", "thermal_critical", "engine_error", "memory", "batch_error"],
    description:
      "Which final pass produced an on-device live dictation take's text, and why: stop (the Cohere batch pass after live text, or after live paused when the app unloaded the model or went inactive), thermal (live partials stopped at serious or critical heat, then the Cohere batch pass), thermal_critical (still critical at stop: Apple's offline pass), engine_error (the Cohere engine failed or could not load: Apple's offline pass), memory (the model could not load under the 1.5x memory gate, at take start or at stop: Apple's offline pass), batch_error (the Cohere batch pass failed: Apple's offline pass).",
  },
  final_segment_languages: {
    kind: "name",
    description:
      "Language codes of an on-device dictation take's final-pass stretches, in order and joined by `-` (`en-zh-en`; `auto` for the auto language token; `pending` for a stretch whose scoring did not finish), at most 8. Absent when the take was one stretch.",
  },
  fallback: {
    kind: "enum",
    values: ["none", "live_text", "apple_offline"],
    description:
      "What gave a dictation take its text in place of its own final pass: none (the final pass did), apple_offline (Apple's on-device offline pass over the kept audio), or live_text (the words shown live were kept).",
  },
  stop_path: {
    kind: "enum",
    values: [
      "stop",
      "tap",
      "leave_chat",
      "length_cap",
      "interruption",
      "route_lost",
      "backend_drop",
    ],
    description:
      "What ended a dictation take: stop (the mic button or Send), tap (tapping the text field), leave_chat (leaving the chat), length_cap (the take's length limit), interruption (iOS took the audio session), route_lost (the microphone route went away), or backend_drop (the speech engine or its connection failed).",
  },
  interruption: {
    kind: "enum",
    values: ["audio_session", "route_lost", "backend_drop"],
    description:
      "What ended a dictation take without the person's Stop or Cancel: another audio session (a call, Siri, another app), a microphone route that went away, or the speech backend or its connection failing.",
  },
  audio_interruption_reason: {
    kind: "enum",
    values: [
      "other_session",
      "app_was_suspended",
      "built_in_mic_muted",
      "route_disconnected",
      "unknown",
    ],
    description:
      "The reason iOS gave for an audio session interruption (AVAudioSession.InterruptionReason): another audio session was activated (`other_session`, iOS's `default`), the app was suspended, the built-in microphone was muted (an iPad cover closed), the route disconnected, or a reason this build does not know (`unknown`). Absent when iOS gave none.",
  },
  ingest: {
    kind: "enum",
    values: ["rtmp", "plugin"],
    description:
      "How a live-stream publisher reached the relay: the loopback RTMP listener, or an extension (plugin) publishing in process.",
  },
  response_body: {
    kind: "enum",
    values: ["whole", "streamed"],
    description:
      "How an HTTP response's body went out: in one chunk, or streamed in several (spoken audio, a file piped from disk).",
  },
  embed_kind: {
    kind: "enum",
    values: ["data", "map", "model"],
    description:
      "What a document read for a block: a chart's or embedded table's data file, an embedded map, or a 3D model.",
  },
  draw_path: {
    kind: "enum",
    values: ["native", "engine", "card"],
    description:
      "Which renderer drew a chart block: the native renderer, the bundled Vega engine, or neither (the block showed its fallback card).",
  },
  chart_source: {
    kind: "enum",
    values: ["vega_lite", "mermaid"],
    description:
      "Which fence a chart block came from: a `vega-lite` spec, or a Mermaid chart kind (`pie`, `xychart`, `quadrantChart`) translated to a Vega-Lite spec.",
  },
  chart_rows: {
    kind: "bucket",
    source: "count",
    buckets: ROW_BUCKETS,
    description:
      "Size class of the rows a chart block drew: the largest table a native chart draws, or the rows an engine chart inlined.",
  },
  chart_marks: {
    kind: "name",
    description:
      "Mark kinds a chart block drew, joined with `/` for a multi-layer chart, from the subset's mark vocabulary and the engine's own mark types.",
  },
  fallback_reason: {
    kind: "name",
    description:
      "Why an operation fell back instead of using its primary path: for chart blocks, a reason kind (`invalid_json`, `file_unreadable`, …) or outside-subset key (`mark:geoshape`, `transform:loess`); for dictation routing, why Cohere fell back to Apple (`platform_disabled`, `device_unsupported`, `model_not_ready`, `locale_unsupported`, `insufficient_memory`, `thermal`). Never spec text, a field name, a title, or data.",
  },
  feature: {
    kind: "enum",
    values: [
      "outline",
      "reader_task_edit",
      "timed_text",
      "html_element_picker",
      "vim_mode",
      "living_pi",
      "game_of_life_spinner",
      "markup_canvas",
      "keyboard_shortcut",
      "app_lock",
      "scoped_lock",
      "review_comment_stash",
      "herdr",
      "device_calendar",
    ],
    description:
      "A feature that had no usage signal of its own: the session outline, a reader task edit, timed lyrics or transcript, the HTML element picker, Vim mode, the Living π scene, the Game of Life spinner, the markup canvas, a keyboard shortcut, an App Lock or scoped-lock prompt, the review-comment stash, the Herdr sheet, or device calendar events in Schedules.",
  },
  dropped_event: {
    kind: "name",
    description:
      "Name of an uploaded app event that ingest refused, as the client sent it (`unknown` when it was not a string or not a safe identifier).",
  },
  drop_reason: {
    kind: "name",
    description:
      "Why ingest refused an uploaded app event: a `TelemetryDropReason` (`unknown_field`, `emit_policy`, …). A name tag so the server-only vocabulary stays out of the generated Swift.",
  },
} as const satisfies Readonly<Record<string, TagDef>>;

export type TagKey = keyof typeof TAGS;

// ── Shared tag sets ──

const NETWORK_ROUTE_TAGS = {
  route: {},
  host_kind: {},
  path_type: {},
  transport: { values: ["paired", "lan", "unix"] },
} as const;

const SERVER_ROUTING_TAGS = {
  runtime: { required: true },
  provider: {},
  model: {},
  thinking: {},
} as const;

/** Dictation context every app dictation event carries. */
const DICTATION_TAGS = {
  voice_engine: { required: true },
  locale: {},
  trigger: {},
} as const;

/** Provider and audio-route context known once dictation setup has run. */
const DICTATION_PROVIDER_TAGS = {
  model_path: {},
  stt_provider: {},
  stt_provider_kind: {},
  stt_backend: {},
  stt_model: {},
  audio_category: {},
  audio_mode: {},
  audio_inputs: {},
  audio_outputs: {},
  audio_route: {},
} as const;

const SERVER_STT_TAGS = {
  stt_provider: { required: true },
  stt_backend: { required: true },
  stt_model: { required: true },
} as const;

const SHARE_POLICY_FIELDS = {
  redact_emails: "bool",
  redact_phones: "bool",
  redact_user_paths: "bool",
  redact_ip_addresses: "bool",
  redact_jwt_bearer: "bool",
  redact_names: "bool",
  redact_skills: "bool",
} as const;

const OPT_COUNT = { unit: "count", optional: true } as const;
const OPT_MS = { unit: "ms", optional: true } as const;
const OPT_MB = { unit: "mb", optional: true } as const;
const OPT_BOOL = { unit: "bool", optional: true } as const;
const FOOTPRINT_CHANGE = { footprint_before_mb: OPT_MB, footprint_after_mb: OPT_MB } as const;

/** The longest plausible screen load; a longer sample is an abandoned visit. */
const LOAD_CEILING_MS = 60_000;

// ── Events ──

const EVENTS = {
  // ─── App: session and chat responsiveness ───
  "app.ttft": {
    description: "How long did the user wait for the first assistant token of a turn?",
    group: "ux",
    fields: { duration_ms: "ms" },
    tags: { provider: {}, model: {} },
    slo: [{ field: "duration_ms", tm99: 20_000, label: "Time to first token" }],
  },
  "app.catchup": {
    description: "How long did catch-up take when (re)subscribing, and how did it resolve?",
    group: "ux",
    fields: { duration_ms: "ms" },
    tags: {
      result: {
        required: true,
        values: [
          "missing_epoch_baseline",
          "missing_epoch",
          "seq_regression",
          "epoch_baseline",
          "epoch_changed",
          "no_gap",
          "fetch_failed",
          "not_live",
          "epoch_mismatch",
          "ring_miss",
          "applied",
        ],
      },
    },
    slo: [{ field: "duration_ms", tm99: 500, label: "Reconnection catch-up" }],
  },
  "app.cache_load": {
    description: "How long did loading the cached timeline take?",
    group: "ux",
    fields: { duration_ms: "ms", hit: "bool", events: "count" },
    slo: [{ field: "duration_ms", tm99: 200, label: "Cache load" }],
  },
  "app.reducer_load": {
    description: "How long did rebuilding the timeline reducer take?",
    group: "ux",
    fields: { duration_ms: "ms", events: "count", items: "count" },
    tags: { load_source: { required: true } },
    slo: [{ field: "duration_ms", tm99: 200, label: "Timeline rebuild" }],
  },
  "app.session_load": {
    description: "How long from selecting a session until its content was visible?",
    group: "ux",
    fields: { duration_ms: "ms", items: "count" },
    tags: {
      load_path: {
        required: true,
        values: [
          "cache_hit",
          "cache_miss",
          "full_reload",
          "first_message_fallback",
          "conversation_stream",
        ],
      },
    },
    slo: [{ field: "duration_ms", tm99: 600, label: "Session load" }],
  },
  "app.fresh_content_lag": {
    description: "How long until the timeline showed fresh content after connecting?",
    group: "ux",
    fields: { duration_ms: "ms", cached: "bool" },
    tags: {
      reason: {
        required: true,
        values: [
          "cache_hit",
          "conversation_stream",
          "reconnect_conversation_stream",
          "reconnect_no_gap",
          "reconnect_applied",
          "reconnect_full_reload_scheduled",
          "stream_seq",
          "history_empty",
          "history_applied_empty",
          "history_deferred_to_live",
          "history_unchanged",
          "history_applied",
          "history_replayed",
          "history_first_message_fallback",
        ],
      },
      transport: { values: ["paired", "lan", "unix"] },
    },
    slo: [{ field: "duration_ms", tm99: 1_000, label: "Fresh content lag" }],
  },
  "app.session_switch": {
    description: "How long from tapping a session row until chat content was visible?",
    group: "ux",
    fields: { duration_ms: "ms", cached: "bool" },
    emit: [{ field: "duration_ms", max: LOAD_CEILING_MS }],
    slo: [{ field: "duration_ms", tm99: 600, label: "Session switch" }],
  },
  "app.trace_fetch": {
    description: "How long did fetching and decoding a trace page take?",
    group: "ux",
    fields: { duration_ms: "ms", trace_events: OPT_COUNT },
    tags: { status: { required: true, values: ["ok", "error"] }, error_kind: {} },
    slo: [
      { field: "duration_ms", tm99: 1_500, label: "Trace fetch (ok)", where: { status: ["ok"] } },
    ],
  },
  "app.chart_load": {
    description:
      "How long did preparing a Vega-Lite chart take, its data files read included, and did it draw natively, through the Vega engine, or show its fallback card, and why? For an engine chart, engine_ms is the engine's run and cold is 1 when the preparation had to load the engine first. Cached charts and cancelled preparations are not recorded, so each engine run counts once.",
    group: "ux",
    fields: { duration_ms: "ms", engine_ms: OPT_MS, cold: OPT_BOOL },
    tags: {
      result: { required: true, values: ["native", "engine", "fallback"] },
      reason: {
        values: [
          "invalid_content",
          "unsupported_content",
          "over_budget",
          "file_unavailable",
          "engine_busy",
        ],
      },
    },
  },
  "app.embed_file_read": {
    description:
      "How did reading a file a document draws go: a chart's or embedded table's data, an embedded map, or a 3D model? duration_ms includes the retries a file being written needed (retries). note_folder is 1 when the workspace root had no such file and the note's own folder was read instead; status then says whether that found it. Cancelled reads are not recorded.",
    group: "ux",
    fields: { duration_ms: "ms", retries: OPT_COUNT, note_folder: OPT_BOOL },
    tags: {
      embed_kind: { required: true },
      status: { required: true, values: ["ok", "error"] },
      reason: { values: ["not_found", "refused", "other"] },
    },
  },
  "app.workspace_load": {
    description: "How long until the workspace screen was usable?",
    group: "ux",
    fields: { duration_ms: "ms" },
    tags: { load_path: { required: true, values: ["open", "return_from_chat"] } },
    emit: [{ field: "duration_ms", max: LOAD_CEILING_MS }],
    slo: [{ field: "duration_ms", tm99: 1_000, label: "Workspace load" }],
  },

  // ─── App: connection, commands, and queue ───
  "app.ws_wait": {
    description: "How long did the client wait for the focused session stream to connect?",
    group: "connection",
    fields: { duration_ms: "ms", socks_generation: "count" },
    tags: {
      ...NETWORK_ROUTE_TAGS,
      connection_state: { required: true },
      result: { required: true, values: ["already_connected", "connected", "timeout"] },
    },
    slo: [{ field: "duration_ms", tm99: 1_000, label: "Client WS connected wait" }],
  },
  "app.network_handshake": {
    description: "How long did an HTTPS candidate handshake take on each route?",
    group: "connection",
    fields: { duration_ms: "ms", socks_generation: "count" },
    tags: {
      ...NETWORK_ROUTE_TAGS,
      status: { required: true, values: ["ok", "error"] },
      error_kind: {},
    },
  },
  "app.ws_ping": {
    description: "What is the client WebSocket ping round-trip time on each route?",
    group: "connection",
    fields: { rtt_ms: "ms", socks_generation: "count" },
    tags: NETWORK_ROUTE_TAGS,
    emit: [{ field: "rtt_ms", min: 0 }],
  },
  "app.command": {
    description:
      "How long did a session command take to send and to resolve? Fire-and-forget commands have no round trip.",
    group: "connection",
    fields: { send_ms: "ms", roundtrip_ms: OPT_MS },
    tags: {
      command: { required: true },
      transport: { required: true, values: ["paired", "lan", "unix"] },
      status: { required: true, values: ["ok", "cancelled", "error"] },
      error_kind: {},
    },
    // Successful get_queue polls are routine; keep only slow ones.
    emit: [{ field: "roundtrip_ms", min: 500, where: { command: ["get_queue"], status: ["ok"] } }],
  },
  "app.command_resolve_lag": {
    description: "How long from a command_result frame arriving to its waiter resolving?",
    group: "connection",
    fields: { lag_ms: "ms" },
    tags: {
      command: { required: true },
      transport: { required: true, values: ["paired", "lan", "unix"] },
      status: { required: true, values: ["ok", "error"] },
    },
    emit: [{ field: "lag_ms", min: 50, where: { command: ["get_queue"], status: ["ok"] } }],
  },
  "app.queue_sync": {
    description: "How long did refreshing the queued steer/follow-up snapshot take?",
    group: "connection",
    fields: { duration_ms: "ms" },
    tags: {
      transport: { required: true, values: ["paired", "lan", "unix"] },
      phase: { required: true, values: ["initial", "deferred"] },
      status: { required: true, values: ["ok", "cancelled", "error"] },
      error_kind: {},
    },
    slo: [{ field: "duration_ms", tm99: 500, label: "Queue sync (ok)", where: { status: ["ok"] } }],
  },
  "app.message_queue_ack": {
    description:
      "How long from a busy send to server acknowledgement? A turn that already ended prompts it normally.",
    group: "connection",
    fields: { duration_ms: "ms" },
    tags: {
      intent: { required: true },
      transport: { required: true, values: ["paired", "lan", "unix"] },
      status: { required: true, values: ["ok", "error"] },
      error_kind: {},
    },
    slo: [
      {
        field: "duration_ms",
        tm99: 300,
        label: "Message queue ack (ok)",
        where: { status: ["ok"] },
      },
    ],
  },
  "app.message_queue_stale_drop": {
    description: "Did the client drop a queue update because its queue state was stale?",
    group: "connection",
    fields: { incoming_version: "count", current_version: "count" },
    tags: { queue_event: { required: true } },
  },
  "app.message_queue_start_miss": {
    description: "Did a queue item start that the client never saw queued?",
    group: "connection",
    fields: { queue_version: "count" },
    tags: { intent: { required: true } },
  },
  "app.app_event_stream_connect": {
    description: "How long until global app updates, attention cards, and list events were live?",
    group: "connection",
    fields: { duration_ms: "ms", attempt: "count", snapshot_required: "bool" },
    slo: [{ field: "duration_ms", tm99: 1_000, label: "App-event stream ready" }],
  },
  "app.app_event_stream_reconnect": {
    description: "Why and how often did the global app-event stream schedule a reconnect?",
    group: "connection",
    fields: { attempt: "count", socks_generation: "count" },
    tags: {
      ...NETWORK_ROUTE_TAGS,
      reason: {
        required: true,
        values: [
          "receive_error",
          "handshake_http",
          "protocol_close",
          "recoverable_receive",
          "ping_watchdog",
          "auth_current_token",
          "auth_refresh",
        ],
      },
      close_code: {},
    },
  },
  "app.rex_reconnect": {
    description:
      "Did a Rex terminal whose connection dropped come back by itself, after how many tries, and how long from the drop (waits while it was off screen included)? resumed: Rex continued the client; attached: it attached again as a new client; gave_up: the terminal said it was disconnected.",
    group: "connection",
    fields: { duration_ms: "ms", attempts: "count" },
    tags: {
      result: { required: true, values: ["resumed", "attached", "gave_up"] },
      rex_route: { required: true },
    },
    spansBackground: true,
  },
  "app.app_event_stream_decode_error": {
    description: "Did a global app-event stream frame fail to decode?",
    group: "connection",
    fields: {},
    tags: { error_kind: { required: true, values: ["decode", "network", "other"] } },
  },

  // ─── App: rendering ───
  "app.timeline_apply": {
    description: "How long did a timeline snapshot apply take during streaming?",
    group: "rendering",
    // `self_sizing_ms` is the rows' Auto Layout measuring inside the apply;
    // `row_kind` is absent when no row was configured or measured in it.
    fields: { duration_ms: "ms", items: "count", changed: "count", self_sizing_ms: OPT_MS },
    tags: { row_kind: {} },
    emit: [{ field: "duration_ms", min: 4 }],
    slo: [{ field: "duration_ms", over: 8.3, perMinute: 2, label: "Slow timeline applies" }],
  },
  "app.timeline_layout": {
    description: "How long did timeline layout take during streaming?",
    group: "rendering",
    fields: { duration_ms: "ms", items: "count" },
    emit: [{ field: "duration_ms", min: 2 }],
    slo: [{ field: "duration_ms", over: 8.3, perMinute: 2, label: "Slow timeline layouts" }],
  },
  "app.cell_configure": {
    description: "How long did configuring a timeline row take, especially large tool output?",
    group: "rendering",
    fields: { duration_ms: "ms", expanded: OPT_BOOL },
    tags: { row_type: { required: true }, tool: {}, content_type: {}, output_size: {} },
    emit: [{ field: "duration_ms", min: 1 }],
    slo: [{ field: "duration_ms", over: 8.3, perMinute: 2, label: "Slow row setups" }],
  },
  "app.render_strategy": {
    description: "How long did highlighting, ANSI parsing, or diff building take for a tool row?",
    group: "rendering",
    fields: { duration_ms: "ms" },
    tags: { render_mode: { required: true }, input_size: { required: true }, language: {} },
    emit: [{ field: "duration_ms", min: 1 }],
  },
  "app.tool_row_measure": {
    description: "How long did measuring a tool row's width or viewport take?",
    group: "rendering",
    fields: { duration_ms: "ms" },
    tags: { measure: { required: true }, input_size: { required: true } },
    emit: [{ field: "duration_ms", min: 1 }],
  },
  "app.markdown_streaming": {
    description: "How long did one streaming markdown parse, build, and apply cycle take?",
    group: "rendering",
    fields: { duration_ms: "ms", segments: "count" },
    // `change` and `tail` are optional only because builds before them send neither.
    tags: { surface: { required: true }, change: {}, tail: {} },
    emit: [{ field: "duration_ms", min: 1 }],
    slo: [{ field: "duration_ms", over: 8.3, perMinute: 0.5, label: "Slow markdown cycles" }],
  },
  "app.chat_frame_visit": {
    description:
      "How smoothly did the chat timeline draw in one visit while the user scrolled it or an agent turn updated it? Hitch time per second is SUM(hitch_ms) / SUM(duration_ms) × 1000 and hitches per minute SUM(hitches) / SUM(duration_ms) × 60000, pooled over visits, never averaged per visit.",
    group: "rendering",
    fields: {
      duration_ms: "ms",
      frames: "count",
      hitches: "count",
      hitch_ms: "ms",
      worst_frame_ms: "ms",
      items: "count",
    },
    tags: { timeline_activity: { required: true } },
    emit: [{ field: "frames", min: 2 }],
    spansBackground: true,
  },
  "app.coalescer_window": {
    description:
      "How much stream traffic did the delta coalescer flush per window of 200 flushes (or a non-trivial partial drain)?",
    group: "rendering",
    fields: { flushes: "count", events: "count", payload_bytes: "bytes" },
  },
  "app.diff_reader_session": {
    description: "How fast did a review diff open and how smoothly did it scroll?",
    group: "rendering",
    fields: {
      open_ms: "ms",
      lines: "count",
      chunks: "count",
      content_width_points: "count",
      scroll_frames: "count",
      hitches: "count",
      hitch_ratio: "ratio",
      worst_frame_ms: "ms",
    },
    spansBackground: true,
  },
  "app.file_open": {
    description: "What did showing a file in the viewer cost in time and memory, by kind and size?",
    group: "rendering",
    fields: { duration_ms: "ms", ...FOOTPRINT_CHANGE },
    tags: { content_type: { required: true }, input_size: { required: true } },
  },
  "app.terminal_scroll_visit": {
    description:
      "How smoothly did scrolling run in one SSH terminal visit (every gesture, finger down through coasting, summed)?",
    group: "rendering",
    fields: {
      gestures: "count",
      duration_ms: "ms",
      frames: "count",
      hitches: "count",
      hitch_ratio: "ratio",
      worst_frame_ms: "ms",
      deferred_bytes: "bytes",
    },
    tags: { terminal_mode: { required: true }, scroll_path: { required: true } },
    emit: [{ field: "frames", min: 2 }],
    spansBackground: true,
  },
  "app.pane_resize_visit": {
    description: "How smoothly did dividers move and settle in a visit? Pool hitch_ms/duration_ms.",
    group: "rendering",
    fields: { duration_ms: "ms", hitch_ms: "ms", worst_frame_ms: "ms", reflow_ms: "ms" },
    spansBackground: true,
  },

  // ─── App: session list ───
  "app.session_list_compute": {
    description: "How long did computing the session list view data take?",
    group: "session_list",
    fields: { duration_ms: "ms", active_sessions: "count", stopped_sessions: "count" },
    emit: [{ field: "duration_ms", min: 1 }],
    slo: [{ field: "duration_ms", tm99: 10, label: "List compute" }],
  },
  "app.session_list_row_compute": {
    description: "How long did computing the visible session rows take?",
    group: "session_list",
    fields: { duration_ms: "ms", rows: "count" },
    emit: [{ field: "duration_ms", min: 1 }],
  },
  "app.session_list_body_rate": {
    description:
      "How many times did the session list recompute its rows in one fixed 5 s window, opened by a recompute and closed by a timer (store churn)?",
    group: "session_list",
    fields: { evaluations: "count" },
    slo: [{ field: "evaluations", tm99: 12, label: "List recomputes/5s" }],
  },

  // ─── App: workload snapshot ───
  "app.session_usage": {
    description: "How large has a session grown (messages, tokens, edits, context)?",
    group: "workload",
    fields: {
      message_count: "count",
      input_tokens: "count",
      output_tokens: "count",
      mutating_tool_calls: "count",
      files_changed: "count",
      context_tokens: "count",
      context_window: "count",
    },
    tags: { provider: {}, model: {} },
  },

  // ─── App: dictation and voice ───
  "app.dictation_prewarm": {
    description: "How long did prewarming the voice pipeline take?",
    group: "dictation_ux",
    fields: { duration_ms: "ms" },
    tags: {
      ...DICTATION_TAGS,
      fallback_reason: {},
      status: { required: true, values: ["ok", "cancelled", "error"] },
      error_kind: {},
    },
    slo: [
      {
        field: "duration_ms",
        tm99: 100,
        label: "Dictation prewarm (ok)",
        where: { status: ["ok"] },
      },
    ],
  },
  "app.dictation_setup": {
    description:
      "How long from starting dictation to recording, per setup phase? Failed or cancelled setups carry only total_ms.",
    group: "dictation_ux",
    fields: {
      total_ms: "ms",
      model_ready_ms: OPT_MS,
      transcriber_create_ms: OPT_MS,
      analyzer_start_ms: OPT_MS,
      audio_session_ms: OPT_MS,
      audio_start_ms: OPT_MS,
      // Split of audio_start_ms for providers that measure it (server dictation):
      // route_settle_ms + retry_ms + engine_start_ms + first_audio_wait_ms = audio_start_ms.
      route_settle_ms: OPT_MS,
      retry_ms: OPT_MS,
      engine_start_ms: OPT_MS,
      first_audio_wait_ms: OPT_MS,
      audio_sample_rate: OPT_COUNT,
    },
    tags: {
      ...DICTATION_TAGS,
      ...DICTATION_PROVIDER_TAGS,
      fallback_reason: {},
      status: { required: true, values: ["ok", "cancelled", "error"] },
      error_kind: {},
    },
    slo: [
      {
        field: "total_ms",
        tm99: 350,
        label: "Dictation setup (ok)",
        where: { status: ["ok"] },
        // Starting the audio engine on a Bluetooth headset microphone alone takes ~450 ms
        // (owner decision 2026-11-23). Bluetooth input port types: HFP and LE audio.
        split: {
          where: { audio_inputs: ["BluetoothHFP", "BluetoothLE"] },
          as: "bluetooth",
          limit: 700,
        },
      },
    ],
  },
  "app.dictation_first_result": {
    description: "How long until the user saw the first transcript feedback?",
    group: "dictation_ux",
    fields: { duration_ms: "ms" },
    tags: { ...DICTATION_TAGS, ...DICTATION_PROVIDER_TAGS, result_type: {} },
    slo: [{ field: "duration_ms", tm99: 6_000, label: "Dictation first result" }],
  },
  "app.dictation_end": {
    description:
      "How did a completed dictation take finish: finalize latency, length, and quality?",
    group: "dictation_ux",
    fields: {
      finalize_ms: "ms",
      session_ms: "ms",
      audio_duration_ms: "ms",
      result_updates: "count",
      preview_final_delta_ratio: "ratio",
      input_level_peak_ratio: "ratio",
      // On-device live steps only: decode latency per step (p50, p95, p99, max).
      step_p50_ms: OPT_MS,
      step_p95_ms: OPT_MS,
      step_p99_ms: OPT_MS,
      step_max_ms: OPT_MS,
      steps_coalesced: OPT_COUNT,
      first_committed_ms: OPT_MS,
      thermal_state: OPT_COUNT,
      // On-device live take health: thermal_state_max is the highest state (0 nominal … 3
      // critical) sampled per step; thermal_fallback is 1 when heat stopped live partials or
      // sent the final pass to Apple; memory_peak_mb is the highest phys_footprint per step.
      decode_count: OPT_COUNT,
      thermal_state_max: OPT_COUNT,
      thermal_fallback: OPT_BOOL,
      memory_peak_mb: OPT_MB,
      // Audio recorded before live text started (the mic ran while the model loaded), caught up
      // in one live step; past the 2 s live window only its last 2 s shows live.
      live_catchup_ms: OPT_MS,
      // On-device live take at stop, numbers only: live_committed_words is the committed live
      // words shown at stop (CJK and kana count per character); live_missing_run_max is the
      // longest run of them the final text lacks (word LCS), absent when the take is too long
      // to align. A run of 3 or more flags a dropped span; shorter ones are rewrites.
      // batch_retried is 1 when the Cohere batch pass failed with the app inactive and ran
      // again once the app was active.
      live_committed_words: OPT_COUNT,
      live_missing_run_max: OPT_COUNT,
      batch_retried: OPT_BOOL,
      // On-device live take: live_retracted_words counts tentative words shown and then
      // withdrawn without being committed (CJK and kana count per character); speech_ratio is
      // the share of the audio live dictation took in that the speech gate judged as speech;
      // live_vetoed_steps is how many live decodes the whole-window CTC blank veto suppressed.
      live_retracted_words: OPT_COUNT,
      speech_ratio: { unit: "ratio", optional: true },
      live_vetoed_steps: OPT_COUNT,
      // Internal Cohere pause pass: attempts, attempts that failed or heard nothing, and pass times.
      pause_pass_count: OPT_COUNT,
      pause_pass_failures: OPT_COUNT,
      pause_pass_p50_ms: OPT_MS,
      pause_pass_p95_ms: OPT_MS,
      pause_pass_max_ms: OPT_MS,
      // A take whose live text changed script (Latin words, Han/kana/Hangul characters) gets
      // its final pass per stretch: final_segments is the stretch count, absent for one;
      // final_segments_scored is how many character stretches the model's score decided
      // between candidate languages.
      final_segments: OPT_COUNT,
      final_segments_scored: OPT_COUNT,
    },
    tags: {
      ...DICTATION_TAGS,
      ...DICTATION_PROVIDER_TAGS,
      dictation_capture: {},
      microphone_mode: {},
      live_final_pass: {},
      final_segment_languages: {},
    },
    slo: [
      { field: "finalize_ms", tm99: 500, label: "Dictation finalize" },
      { field: "preview_final_delta_ratio", tm99: 0.15, label: "Preview/final delta" },
    ],
  },
  "app.dictation_capture_error": {
    description:
      "Did audio capture fail while dictating? Setup failures are app.dictation_setup errors.",
    group: "dictation_ux",
    fields: {},
    tags: { ...DICTATION_TAGS, ...DICTATION_PROVIDER_TAGS, error_kind: { required: true } },
  },
  "app.dictation_cancel": {
    description: "Did the user cancel a dictation take after recording started?",
    group: "dictation_ux",
    fields: {},
    tags: { ...DICTATION_TAGS, ...DICTATION_PROVIDER_TAGS },
  },
  "app.dictation_mic_outside_take": {
    description:
      "Did a dictation microphone open while no take was running, and how long did it stay open? The mic must open only for a take a person started. open_ms is absent when the app left the foreground with the mic still open.",
    group: "dictation_ux",
    fields: { open_ms: OPT_MS },
    tags: { ...DICTATION_TAGS, opener: { required: true } },
  },
  "app.dictation_interrupted": {
    description:
      "Did something other than the person's Stop or Cancel end a dictation take, and did the composer keep its words? audio_session: a call, Siri or another app took the audio session, and the take finished as Stop would (a take still starting is cancelled, with no session_ms); route_lost: the microphone went away and capture could not be rebuilt; backend_drop: the speech backend or its connection failed while recording. audio_interruption_reason is the reason iOS gave for an audio_session interruption. kept_text is 1 when the take had words to hand over. Route and backend failures also count as app.dictation_capture_error; this event says the take's words were kept.",
    group: "dictation_ux",
    fields: { session_ms: OPT_MS, kept_text: "bool" },
    tags: {
      ...DICTATION_TAGS,
      ...DICTATION_PROVIDER_TAGS,
      interruption: { required: true },
      audio_interruption_reason: {},
    },
    // Background audio keeps a take recording with the phone locked, where calls interrupt it.
    spansBackground: true,
  },
  "app.dictation_final_pass": {
    description:
      "How long did a dictation take wait from Stop to its final text, did its own final pass finish, time out or fail, what gave the text instead, and what ended the take? One per take that reached Stop, for every engine; a cancelled take has none. duration_ms runs from Stop until the final text or its fallback. result: finished (the final pass gave the text, or ran as designed through Apple's offline pass, as at critical heat), timed_out (Stop stopped waiting for it at its bound), failed (its engine, connection or capture failed).",
    group: "dictation_ux",
    fields: { duration_ms: "ms" },
    tags: {
      ...DICTATION_TAGS,
      ...DICTATION_PROVIDER_TAGS,
      result: { required: true, values: ["finished", "timed_out", "failed"] },
      fallback: { required: true },
      stop_path: { required: true },
    },
    // Cohere's final pass waits for the app to be active again after an interruption.
    spansBackground: true,
  },
  "app.dictation_final_pass_waiting": {
    description:
      "Is a dictation take's final pass still running long after Stop? Sent once at 5 s and again at 15 s while the take still waits; waited_ms is how long it had waited.",
    group: "dictation_ux",
    fields: { waited_ms: "ms" },
    tags: { ...DICTATION_TAGS, ...DICTATION_PROVIDER_TAGS, stop_path: { required: true } },
    spansBackground: true,
  },
  "app.dictation_final_pass_undone": {
    description:
      "Did the user undo a dictation final pass back to the live text, and how many words had the final pass changed?",
    group: "dictation_ux",
    fields: {
      changed_words: "count",
    },
    tags: { ...DICTATION_TAGS, ...DICTATION_PROVIDER_TAGS },
  },
  "app.cohere_model": {
    description:
      "How did a Cohere on-device model lifecycle step go: download, conversion, delete, load, or unload, its duration, bytes, and any failure kind?",
    group: "dictation_ux",
    fields: {
      duration_ms: OPT_MS,
      model_bytes: { unit: "bytes", optional: true },
    },
    tags: {
      stt_model: { required: true },
      phase: { required: true, values: ["download", "convert", "delete", "load", "unload"] },
      status: { required: true, values: ["ok", "cancelled", "error"] },
      error_kind: {},
    },
    spansBackground: true,
  },
  "app.live_voice_call_playback": {
    description: "How smoothly did Live Voice call audio play?",
    group: "media",
    fields: {
      chunks: "count",
      received_ms: "ms",
      max_gap_ms: "ms",
      underruns: "count",
      flushes: "count",
      min_prime_ms: "ms",
      final_prime_ms: "ms",
      max_lag_ms: "ms",
      audio_restarts: "count",
      echo_cancellation: "bool",
    },
    spansBackground: true,
  },

  // ─── App: attention, media, share, quick session ───
  "app.voice_playback_start": {
    description: "How long did voice replies and replayable voice media take to start playing?",
    group: "media",
    fields: { duration_ms: "ms" },
    tags: { playback_source: { required: true }, playback_mode: {} },
  },
  "app.voice_playback_error": {
    description: "Where did voice playback fail?",
    group: "media",
    fields: {},
    tags: {
      playback_source: { required: true },
      phase: { required: true, values: ["start", "load", "stream", "activate", "chunk"] },
      error_kind: { required: true },
    },
  },
  "app.media_playback_start": {
    description: "How long from player setup to playable video or audio?",
    group: "media",
    fields: { duration_ms: "ms" },
    tags: { media_kind: { required: true }, playback_source: {}, playback_mode: {} },
    slo: [{ field: "duration_ms", tm99: 2_000, label: "Media playback start" }],
  },
  "app.media_playback_error": {
    description: "Where did a media preview or player fail?",
    group: "media",
    fields: {},
    tags: {
      media_kind: { required: true },
      playback_source: {},
      phase: { required: true, values: ["source", "player_item", "player_state", "stall"] },
      error_kind: { required: true },
    },
  },
  "app.live_stream_visit": {
    description:
      "How did one on-screen view of a live stream go? One event per period the viewer was on screen in an active scene, or played in Picture in Picture (surface pip, a period of its own that ends when the window closes or pauses). first_frame_ms runs from the view's start, or from the stream going live if it was not, to the first picture sent to the renderer, and is absent when none was. reconnects counts sockets opened again after a drop or a decode failure; decode_failures counts frames the renderer failed, configure_failures configurations the device could not make a format from; retries counts Retry taps. result is what the viewer showed when the view ended: undecodable and unavailable are final until Retry.",
    group: "media",
    fields: {
      duration_ms: "ms",
      first_frame_ms: OPT_MS,
      reconnects: "count",
      decode_failures: "count",
      configure_failures: "count",
      retries: "count",
    },
    tags: {
      result: {
        required: true,
        values: [
          "connecting",
          "waiting",
          "live",
          "not_live",
          "paused",
          "reconnecting",
          "ended",
          "unavailable",
          "undecodable",
        ],
      },
      surface: {},
      video_codec: {},
    },
    // An on-screen view ends when its scene leaves the foreground; a Picture in Picture period
    // (surface pip) can run in the background, and the flag keeps its ending.
    spansBackground: true,
  },
  "app.ask_response": {
    description: "How long did a visible ask card block the agent before answer or ignore?",
    group: "media",
    fields: {
      duration_ms: "ms",
      questions: "count",
      answered: "count",
      ignored: "count",
      multi_select_questions: "count",
      selected: "count",
      custom: "bool",
      allow_custom: "bool",
    },
    tags: {
      result: { required: true, values: ["answered", "empty", "ignored"] },
      surface: {},
      response_encoding: {},
    },
    spansBackground: true,
  },
  "app.share_export": {
    description: "How long did rendering share-sheet content take?",
    group: "media",
    fields: { duration_ms: "ms" },
    tags: { export_format: { required: true }, content_type: {} },
    emit: [{ field: "duration_ms", min: 1 }],
  },
  "app.share_prepare": {
    description: "How long did the shared-session redaction preflight take, and what did it find?",
    group: "media",
    fields: {
      duration_ms: "ms",
      findings: OPT_COUNT,
      replacements: OPT_COUNT,
      blocked: OPT_BOOL,
      can_publish: OPT_BOOL,
      ...SHARE_POLICY_FIELDS,
    },
    tags: { status: { required: true, values: ["ok", "error"] }, error_kind: {} },
  },
  "app.share_publish": {
    description: "How long did publishing a shared session take?",
    group: "media",
    fields: {
      duration_ms: "ms",
      findings: OPT_COUNT,
      replacements: OPT_COUNT,
      ...SHARE_POLICY_FIELDS,
    },
    tags: { status: { required: true, values: ["ok", "error"] }, error_kind: {} },
  },
  "app.quick_session_create": {
    description:
      "How long did creating a quick session take, and did it fail? An intent whose prompt was not delivered is status=error, error_kind=prompt_delivery.",
    group: "media",
    fields: {
      duration_ms: "ms",
      has_message: "bool",
      has_model: "bool",
      has_attachments: OPT_BOOL,
      has_repo_refs: OPT_BOOL,
      has_agent: OPT_BOOL,
      incognito: OPT_BOOL,
    },
    tags: {
      origin_surface: { required: true },
      workspace_selection: {},
      worktree: {},
      session_engine: {},
      status: { required: true, values: ["ok", "error"] },
      error_kind: {},
    },
  },

  // ─── App: feature use ───
  // Temporary: evidence for the keep-or-cut round. A value goes when its feature is cut or
  // gains a signal of its own, and the event goes with the last value.
  "app.feature_open": {
    description:
      "Was a feature with no other usage signal opened or turned on? One event per open or activation (a sheet, screen, or mode opening, a reader task edit, a key command run, an unlock prompt), never per frame or redraw.",
    group: "usage",
    fields: {},
    tags: { feature: { required: true } },
  },
  // Temporary: evidence for whether the bundled Vega engine (and its bundle) can go. Goes
  // once the engine is cut or kept.
  "app.chart_draw": {
    description:
      "How was a distinct chart drawn — natively, through the Vega engine, or as its fallback card — where, how long the draw took, and how many rows and which marks it drew? One event per chart applied to a block, once per surface per app run: never per frame, scroll, cell reuse, resize, data refresh, title rewrite, or selection. The engine's own time is app.chart_load's.",
    group: "usage",
    fields: { draw_ms: "ms" },
    tags: {
      draw_path: { required: true },
      chart_source: { required: true },
      surface: { required: true },
      fallback_reason: {},
      chart_rows: {},
      chart_marks: {},
    },
  },

  // ─── App: device ───
  "app.device_resources": {
    description: `What did the app cost in CPU and memory, and how much headroom was left, on each screen and state? Sampled every ${FOREGROUND_CLOCK.seconds} s while active.`,
    group: "device",
    fields: {
      cpu_pct: { unit: "pct", optional: true },
      memory_mb: OPT_MB,
      memory_available_mb: "mb",
      thermal_state: "count",
    },
    tags: { screen: {}, stream_state: {}, agents: {}, voice: {} },
    slo: [
      { field: "cpu_pct", tm99: 20, label: "CPU usage %" },
      { field: "memory_mb", tm99: 250, label: "Memory footprint" },
      { field: "memory_available_mb", p1: 100, label: "Memory headroom (p1)" },
      { field: "thermal_state", over: 1, share: 0.01, label: "Thermal serious+ share" },
    ],
  },
  "app.memory_warning": {
    description: "How large was the app when iOS sent a memory warning, and what did it free?",
    group: "device",
    fields: { ...FOOTPRINT_CHANGE, cache_entries: "count", cache_bytes: "bytes" },
    tags: { screen: {} },
  },
  "app.foreground": {
    description: "How large was the app when it returned to the foreground?",
    group: "device",
    fields: { footprint_mb: OPT_MB, reconnect: "bool" },
    tags: { screen: {} },
  },
  "app.main_thread_stall_detected": {
    description: "Did the main thread miss the watchdog probe, and how large was the app?",
    group: "device",
    fields: { threshold_ms: "ms", footprint_mb: OPT_MB, sequence: "count" },
    tags: { screen: {} },
    spansBackground: true,
  },
  "app.main_thread_stall_recovered": {
    description: "How long did a detected main-thread stall last?",
    group: "device",
    fields: { duration_ms: "ms", sequence: "count" },
    tags: { screen: {} },
    spansBackground: true,
  },

  // ─── Server: connection ───
  "server.ws_handshake": {
    description: "How long did a WebSocket upgrade take on the server?",
    group: "connection",
    fields: { duration_ms: "ms" },
    tags: { stream: { required: true } },
    slo: [{ field: "duration_ms", tm99: 100, label: "Server WS handshake" }],
  },
  "server.ws_first_message": {
    description: "How long from WebSocket open to the first client message?",
    group: "server_ops",
    fields: { duration_ms: "ms" },
    tags: { stream: { required: true } },
  },
  "server.ws_auth_renew": {
    description:
      "Did a live WebSocket renew its access in band before expiry, and why was a renewal refused?",
    group: "connection",
    fields: {},
    tags: {
      stream: { required: true },
      result: { required: true, values: ["renewed", "rejected"] },
      reason: {
        values: [
          "unknown_token",
          "expired",
          "revoked",
          "evicted",
          "wrong_device",
          "not_renewable",
          "past_deadline",
          "gate_denied",
          "rate_limited",
        ],
      },
    },
  },
  "server.ws_ping": {
    description: "What is the server-initiated ping round-trip time?",
    group: "server_ops",
    fields: { rtt_ms: "ms" },
  },
  "server.ws_ping_timeout": {
    description: "Did the server terminate a dead connection after missed pongs?",
    group: "server_ops",
    fields: {},
  },
  "server.ws_session": {
    description: "How long did a WebSocket connection live, how busy was it, and how did it close?",
    group: "server_ops",
    fields: { duration_ms: "ms", messages_sent: "count", messages_received: "count" },
    tags: { stream: { required: true }, close_code: { required: true } },
  },
  "server.ws_message_sent": {
    description: "How many frames did the server send, by stream and message type?",
    group: "server_ops",
    fields: { messages: "count" },
    tags: { stream: { required: true }, message_type: { required: true } },
    storage: { aggregate: { messages: "sum" } },
  },
  "server.ws_message_received": {
    description: "How many frames and binary bytes did the server receive, by stream and type?",
    group: "server_ops",
    fields: { messages: "count", binary_bytes: "bytes" },
    tags: { stream: { required: true }, message_type: { required: true } },
    storage: { aggregate: { messages: "sum", binary_bytes: "sum" } },
  },
  "server.session_subscribe": {
    description: "How long did the server's session subscribe and catch-up path take?",
    group: "connection",
    fields: {
      duration_ms: "ms",
      catchup_requested: "bool",
      catchup_complete: "bool",
      started_session: "bool",
      pending_ui_requests: "count",
    },
    tags: { status: { required: true, values: ["ok", "error"] } },
    slo: [{ field: "duration_ms", tm99: 300, label: "Server session subscribe" }],
  },

  // ─── Server: session lifecycle ───
  "server.session_create": {
    description: "How long did creating a session runtime take?",
    group: "server_ops",
    fields: { duration_ms: "ms" },
  },
  "server.sdk_session_setup": {
    description: "How did classic SDK session creation split between SDK setup and extension bind?",
    group: "server_ops",
    fields: { sdk_ms: "ms", bind_ms: "ms" },
  },
  "server.session_end": {
    description: "Why did sessions end?",
    group: "server_ops",
    fields: {},
    tags: {
      reason: {
        required: true,
        values: [
          "completed",
          "stopped",
          "error",
          "idle_timeout",
          "server_restart",
          "store_failed",
          "other",
        ],
      },
    },
  },
  "server.ask_round_trip": {
    description: "How long from a direct ask UI request to the user's answer?",
    group: "media",
    fields: { duration_ms: "ms", questions: "count" },
    tags: { status: { required: true, values: ["ok", "cancelled"] } },
  },

  // ─── Server: agent workload ───
  "server.turn": {
    description:
      "How long did a full agent turn take, how many tools did it run, and did it end in an error? A failed turn's error_kind names the cause: context overflow, provider status class, network, abort, or a crashed agent runtime process.",
    group: "workload",
    fields: { duration_ms: OPT_MS, tool_calls: OPT_COUNT },
    tags: {
      ...SERVER_ROUTING_TAGS,
      status: { required: true, values: ["ok", "error"] },
      error_kind: {
        values: [
          "request_too_large",
          "overloaded",
          "rate_limit",
          "auth",
          "timeout",
          "network",
          "cancelled",
          "json_parse",
          "terminated",
          "runtime_crash",
          "http_4xx",
          "http_5xx",
          "other",
        ],
      },
    },
  },
  "server.turn_ttft": {
    description: "How long from agent_start to the first text or thinking token on the server?",
    group: "workload",
    fields: { duration_ms: "ms" },
    tags: SERVER_ROUTING_TAGS,
  },
  "server.turn_usage": {
    description: "How many tokens and how much money did turns use, per route?",
    group: "workload",
    fields: { input_tokens: "count", output_tokens: "count", cost_usd_micros: "usd_micros" },
    tags: SERVER_ROUTING_TAGS,
    storage: {
      aggregate: { input_tokens: "sum", output_tokens: "sum", cost_usd_micros: "sum" },
    },
  },
  "server.tool_call": {
    description:
      "How long did a tool call take and did it fail mechanically? Unpaired ends have no duration.",
    group: "workload",
    fields: { duration_ms: OPT_MS },
    tags: {
      ...SERVER_ROUTING_TAGS,
      tool: { required: true },
      status: { required: true, values: ["ok", "error"] },
    },
  },
  "server.auto_retry": {
    description: "How often did Pi auto-retry a turn?",
    group: "workload",
    fields: { attempt: "count" },
    tags: SERVER_ROUTING_TAGS,
  },
  "server.compaction": {
    description: "How long did auto-compaction take, and did it finish?",
    group: "workload",
    fields: { duration_ms: OPT_MS },
    tags: {
      ...SERVER_ROUTING_TAGS,
      status: { required: true, values: ["ok", "error", "cancelled"] },
      result: { values: ["will_retry"] },
    },
  },

  // ─── Server: operations ───
  "server.http_request": {
    description:
      "How long did an HTTP request take, how long until its first body byte, and how many body bytes did it write? A streamed response (spoken audio, a file piped from disk) lasts as long as it streams, so its wait is first_byte_ms, not duration_ms. Fast successful routine routes are omitted.",
    group: "server_ops",
    fields: {
      duration_ms: "ms",
      first_byte_ms: OPT_MS,
      response_bytes: { unit: "bytes", optional: true },
    },
    tags: {
      method: { required: true },
      path_pattern: { required: true },
      status_code: { required: true },
      response_body: {},
    },
  },
  "server.http_requests": {
    description:
      "How many HTTP requests did each route answer, and how many failed (status 400 or more)? Every request counts, the fast routine ones server.http_request leaves out included.",
    group: "server_ops",
    fields: { requests: "count", errors: "count" },
    tags: { method: { required: true }, path_pattern: { required: true } },
    storage: { aggregate: { requests: "sum", errors: "sum" } },
  },
  "server.telemetry_dropped": {
    description:
      "Which uploaded app events did ingest refuse, why, and from which build and device? One record per event name and reason in an upload, carrying the upload's client envelope. The review marks a device's SLO on that event missing, not ok.",
    group: "server_ops",
    fields: { count: "count" },
    tags: { dropped_event: { required: true }, drop_reason: { required: true } },
  },
  "server.mcp_connect": {
    description:
      "How long did a durable session's first connect to an MCP server take, at session start or at the first call of a codemode-only server, and did it fail?",
    group: "server_ops",
    fields: { duration_ms: "ms" },
    tags: {
      status: { required: true, values: ["ok", "error"] },
      error_kind: { values: ["auth", "connect", "config"] },
    },
  },
  "server.schedule_run": {
    description: "How long did dispatching a schedule run take, and why did it fail?",
    group: "server_ops",
    fields: { duration_ms: "ms" },
    tags: {
      run_kind: { required: true },
      status: { required: true, values: ["ok", "error"] },
      reason: { values: ["lease_lost", "not_found", "launch_in_progress", "other"] },
    },
  },
  "server.push": {
    description:
      "How did a push send resolve, in which envelope suite, and how long did seal-and-relay take?",
    group: "server_ops",
    fields: { send_ms: OPT_MS },
    tags: {
      notification: { required: true },
      // Absent when nothing was sealed: throttled, or a Live Activity push without a top line.
      suite: {},
      result: {
        required: true,
        values: [
          "delivered",
          "gone",
          "rejected",
          "unavailable",
          "failed",
          "throttled",
          "no_activity",
        ],
      },
    },
  },

  // ─── Server: dictation ───
  "server.dictation_first_audio": {
    description: "How long from dictation_start to the first audio frame?",
    group: "dictation_backend",
    fields: { duration_ms: "ms" },
    tags: SERVER_STT_TAGS,
  },
  "server.dictation_first_result": {
    description:
      "How long until the first visible streaming transcript, and how much audio had arrived?",
    group: "dictation_backend",
    fields: { duration_ms: "ms", audio_ms: "ms" },
    tags: SERVER_STT_TAGS,
  },
  "server.dictation_finalize": {
    description:
      "How did a server dictation session finish: session length, final STT latency and real-time factor, total finalize time, and retried audio uploads? error_kind stt_final_incomplete counts takes the backend never finalized; stt_audio_lost counts takes whose audio upload failed past its retries. Both keep their best text, marked incomplete for the app.",
    group: "dictation_backend",
    fields: {
      session_ms: "ms",
      audio_duration_ms: "ms",
      result_updates: "count",
      audio_retries: OPT_COUNT,
      stt_ms: OPT_MS,
      stt_audio_ratio: { unit: "ratio", optional: true },
      finalize_ms: OPT_MS,
    },
    tags: {
      ...SERVER_STT_TAGS,
      status: { required: true, values: ["ok", "error"] },
      result: { values: ["transcribed", "no_audio"] },
      error_kind: { values: ["stt", "stt_final_incomplete", "stt_audio_lost"] },
    },
    slo: [
      { field: "stt_ms", tm99: 200, label: "STT inference" },
      { field: "stt_audio_ratio", tm99: 0.1, label: "STT real-time factor" },
      { field: "finalize_ms", tm99: 250, label: "Finalize total" },
    ],
  },
  "server.dictation_stream_error": {
    description: "Did the dictation stream refuse a connection or a message?",
    group: "dictation_backend",
    fields: {},
    tags: {
      reason: { required: true, values: ["dictation_unavailable", "unsupported_message"] },
    },
  },

  // ─── Server: live streams ───
  "server.live_stream_publish": {
    description:
      "How did one live-stream publish go, recorded when it ended: how long, the video frames the relay took from its publisher and their payload bytes, its AAC audio frames and their payload bytes apart (audio_*; stream_audio says whether the publish carried AAC or sent audio the relay drops), the viewers who joined and the most at once, the bytes relayed to them, and how often a slow viewer skipped ahead to the next keyframe? reader_* fields count local FLV readers (`oppi stream read`) the same way, apart from viewers. reason says why it ended: the publisher stopped or hung up, went idle, was closed by the server (the stream was removed or Live Streams turned off), sent video the relay does not carry, broke the protocol (for an extension, sent an invalid FLV stream), the stream was paused, or the server stopped. ingest says whether the publisher came over RTMP or was an extension (plugin).",
    group: "media",
    fields: {
      duration_ms: "ms",
      frames: "count",
      ingest_bytes: "bytes",
      audio_frames: "count",
      audio_ingest_bytes: "bytes",
      viewer_joins: "count",
      viewers_peak: "count",
      sent_bytes: "bytes",
      viewer_skips: "count",
      reader_joins: "count",
      readers_peak: "count",
      read_bytes: "bytes",
      reader_skips: "count",
    },
    tags: {
      reason: {
        required: true,
        values: [
          "publisher_left",
          "idle_timeout",
          "stream_closed",
          "unsupported_video",
          "protocol_error",
          "paused",
          "server_restart",
        ],
      },
      ingest: { required: true },
      video_codec: {},
      stream_audio: {},
    },
  },
  "server.live_stream_refused": {
    description:
      "Why was a live-stream publisher refused, or an RTMP connection dropped before it published: an unknown publish key, a stream that already has a publisher, a paused stream, a connection from off this Mac, a step that missed its deadline, a protocol error, or a play request?",
    group: "media",
    fields: {},
    tags: {
      reason: {
        required: true,
        values: [
          "unknown_key",
          "busy",
          "paused",
          "not_loopback",
          "deadline",
          "protocol_error",
          "play_refused",
        ],
      },
      ingest: { required: true },
    },
  },

  // ─── Server: resources ───
  "server.resources": {
    description:
      "How much CPU, memory, GPU, event-loop delay, and concurrency did the server and its host use? Sampled every 30 s while server metrics are on.",
    group: "server",
    fields: {
      cpu_total_pct: "pct",
      cpu_user_pct: "pct",
      cpu_system_pct: "pct",
      rss_mb: "mb",
      heap_used_mb: "mb",
      heap_total_mb: "mb",
      external_mb: "mb",
      sessions_busy: "count",
      sessions_ready: "count",
      sessions_starting: "count",
      sessions_total: "count",
      sessions_peak: "count",
      ws_connections: "count",
      event_loop_p50_ms: "ms",
      event_loop_p95_ms: "ms",
      event_loop_p99_ms: "ms",
      event_loop_max_ms: "ms",
      event_ring_peak_ratio: { unit: "ratio", optional: true },
      host_cpu_pct: { unit: "pct", optional: true },
      host_cpu_cores: OPT_COUNT,
      host_cpu_limited: OPT_BOOL,
      host_load1: OPT_COUNT,
      host_mem_used_mb: OPT_MB,
      host_mem_total_mb: OPT_MB,
      host_mem_limited: OPT_BOOL,
      host_disk_used_mb: OPT_MB,
      host_disk_total_mb: OPT_MB,
      host_gpu_pct: { unit: "pct", optional: true },
      host_gpu_cores: OPT_COUNT,
      host_gpu_mem_used_mb: OPT_MB,
    },
    tags: { host_scope: {} },
    slo: [
      { field: "cpu_total_pct", tm99: 10, label: "Server CPU %" },
      { field: "rss_mb", tm99: 800, label: "Server RSS" },
      // Level only: the heap does not grow with uptime (24 h TM99 since Nov 2:
      // median 192 MB, p90 247 MB, over 200 MB 40% of the time), so a leak shows
      // as heap slope over uptime, not as this line.
      { field: "heap_used_mb", tm99: 250, label: "Server heap" },
      { field: "ws_connections", tm99: 5, label: "WS connections" },
      { field: "sessions_total", tm99: 8, label: "Active sessions" },
      // Stall gate, not the typical interval. TM99 of the interval max was 50 ms on
      // 2026-10-06 and 111 ms on 2026-10-07, so 100 ms passes the calm day and fails
      // the stall days. event_loop_p99_ms stays the ungated trend.
      { field: "event_loop_max_ms", tm99: 100, label: "Event-loop stall max" },
    ],
  },
} as const satisfies Readonly<Record<string, EventDef>>;

// ── Derived types ──

type Events = typeof EVENTS;
export type EventName = keyof Events;
export type ServerEventName = Extract<EventName, `server.${string}`>;

type FieldDefs<N extends EventName> = Events[N]["fields"];
type IsOptionalField<D> = D extends { optional: true } ? true : false;
type RequiredFieldKeys<N extends EventName> = {
  [K in keyof FieldDefs<N>]: IsOptionalField<FieldDefs<N>[K]> extends true ? never : K;
}[keyof FieldDefs<N>];
type OptionalFieldKeys<N extends EventName> = Exclude<keyof FieldDefs<N>, RequiredFieldKeys<N>>;
type Simplify<T> = { [K in keyof T]: T[K] };

/** Numeric field values of an event; `bool` fields take 0 or 1. */
export type EventFields<N extends EventName> = Simplify<
  { [K in RequiredFieldKeys<N>]: number } & { [K in OptionalFieldKeys<N>]?: number }
>;

type TagUses<N extends EventName> = Events[N] extends { tags: infer T } ? T : Record<never, never>;
type VocabularyValue<K extends TagKey> = (typeof TAGS)[K] extends {
  kind: "enum";
  values: readonly (infer V)[];
}
  ? V
  : (typeof TAGS)[K] extends { kind: "bucket"; buckets: readonly { name: infer B }[] }
    ? B
    : string;
type TagValueOf<K, U> = K extends TagKey
  ? U extends { values: readonly (infer V)[] }
    ? V
    : VocabularyValue<K>
  : never;
type RequiredTagKeys<T> = { [K in keyof T]: T[K] extends { required: true } ? K : never }[keyof T];

export type EventTags<N extends EventName> = Simplify<
  { [K in RequiredTagKeys<TagUses<N>>]: TagValueOf<K, TagUses<N>[K]> } & {
    [K in Exclude<keyof TagUses<N>, RequiredTagKeys<TagUses<N>>>]?: TagValueOf<K, TagUses<N>[K]>;
  }
>;

/** Untyped view for code that walks the catalog (ingest, review, generator, checks). */
export const EVENT_DEFS: Readonly<Record<string, EventDef>> = EVENTS;
export const TAG_DEFS: Readonly<Record<string, TagDef>> = TAGS;

export function fieldSpec(def: FieldDef): FieldSpec {
  return typeof def === "string" ? { unit: def } : def;
}

export function eventOrigin(name: string): TelemetryOrigin | undefined {
  if (name.startsWith("app.")) return "app";
  if (name.startsWith("server.")) return "server";
  return undefined;
}
