/**
 * Telemetry tag vocabulary: every tag key, its one meaning, enum values, and
 * bucket edges. Pure data plus types; no runtime imports (the event catalog
 * lives in `catalog.ts`, the `name` tag rules in `name-tag-rules.ts`).
 */

/**
 * `pct` is 0–100 (may exceed 100 for multi-core CPU), `ratio` is 0–1,
 * `bool` is 0 or 1, `usd_micros` is integer millionths of a US dollar.
 */
export type FieldUnit = "ms" | "count" | "bytes" | "mb" | "pct" | "ratio" | "usd_micros" | "bool";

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
      "Why an operation fell back instead of using its primary path: for chart blocks, a reason kind (`invalid_json`, `file_unreadable`, …) or outside-subset key (`mark:geoshape`, `transform:loess`); for dictation routing, why Cohere fell back to Apple (`device_unsupported`, `model_not_ready`, `locale_unsupported`, `insufficient_memory`, `thermal`), or `server_failed` when the dictation server did not start the take. Never spec text, a field name, a title, or data.",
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
  sqlite_database: {
    kind: "enum",
    values: ["durable_store", "session_state", "session_search"],
    description:
      "Which kind of server database: a session tree's durable store, the shared session-state file, or the search index. Never a path or a store id.",
  },
  sqlite_operation: {
    kind: "enum",
    values: ["commit", "checkpoint", "read", "write", "close"],
    description:
      "What a SQLite call did: `commit` (a write outside a transaction included), an explicit `checkpoint`, `read`, `write` (a statement inside a transaction, taking the write lock, or a connection setting), or `close`.",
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

export type VocabularyValue<K extends TagKey> = (typeof TAGS)[K] extends {
  kind: "enum";
  values: readonly (infer V)[];
}
  ? V
  : (typeof TAGS)[K] extends { kind: "bucket"; buckets: readonly { name: infer B }[] }
    ? B
    : string;

/** Untyped view for code that walks the vocabulary (ingest, docs, generator, checks). */
export const TAG_DEFS: Readonly<Record<string, TagDef>> = TAGS;
