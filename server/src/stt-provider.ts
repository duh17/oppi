/**
 * STT provider interface and implementations.
 *
 * Single interface: SttProvider (streaming).
 * Lifecycle: start() → feedAudio()* → onToken() → stop() → final text
 *
 * StreamingSttProvider talks to any server implementing the stateful
 * session API (see docs/asr.md). The API was designed alongside
 * any Yuwp-compatible streaming session endpoint (not tied to a specific backend).
 */

import { createLogger } from "./logger.js";
import { joinTranscriptPieces } from "./transcript-join.js";

// ─── Interface ───

/**
 * Streaming transcript update forwarded from the upstream STT backend.
 *
 * `text` is the full visible transcript. When available, `committedText` and
 * `activeText` preserve Yuwp's segment-commit split so downstream clients can
 * render settled vs. volatile text without guessing.
 */
export interface SttTranscriptUpdate {
  text: string;
  snap?: boolean;
  committedText?: string;
  activeText?: string;
}

/** Final transcript payload returned when the backend session is closed. */
export interface SttFinalTranscript {
  text: string;
  committedText?: string;
  activeText?: string;
  /** Set when the text may miss part of the take; the text is still the best one known. */
  incomplete?: SttIncompleteReason;
}

/**
 * Why a take's final transcript may miss speech:
 * - `stt_final_incomplete`: the backend did not return a final (timeout, error, lost session),
 *   so the text is the last streaming partial.
 * - `stt_audio_lost`: an audio upload kept failing past its retries, so the backend never
 *   heard part of the take.
 * The values double as the `error_kind` telemetry tag.
 */
export type SttIncompleteReason = "stt_final_incomplete" | "stt_audio_lost";

/** Immutable per-take vocabulary forwarded to the STT backend. */
export interface SttStartOptions {
  readonly contextualStrings?: readonly string[];
}

/** Result of creating the upstream streaming session for this take. */
export interface SttStartResult {
  /** True only when the backend acknowledged consuming this take's hints. */
  contextApplied: boolean;
}

/**
 * Streaming STT provider. Audio is piped incrementally and transcript
 * updates arrive via callback as they're produced.
 *
 * Lifecycle: start() → feedAudio()* → onToken() callbacks → stop() → final text
 */
export interface SttProvider {
  /** Provider identifier for logs/metrics. */
  readonly name: string;
  /** Model identifier: the one the backend reports when it does, else the configured one. */
  readonly model: string;
  /** Audio uploads retried during the current or last take, when the provider retries them. */
  readonly audioRetries?: number;
  /** Spawn the STT process / prepare for audio input. Throws if the backend is unreachable. */
  start(options?: SttStartOptions): Promise<SttStartResult>;
  /** Write raw PCM audio (s16le, 16kHz, mono). */
  feedAudio(pcm: Buffer): void;
  /** Register callback for transcript updates (full replacement text each time). */
  onToken(cb: (update: SttTranscriptUpdate) => void): void;
  /**
   * Close audio input, wait for completion, return full final text. When the text
   * may miss speech it is still returned, marked `incomplete`, never passed off as whole.
   */
  stop(): Promise<SttFinalTranscript>;
  /** Clean up provider resources (e.g. remote sessions). Call on shutdown. */
  dispose?(): Promise<void>;
}

// ─── Streaming Session Provider ───

export interface StreamingSttOptions {
  /** Base URL of the STT server. */
  endpoint: string;
  /** Model identifier sent to the backend. */
  model: string;
}

export type SttSessionCreateErrorCategory =
  | "http_error"
  | "invalid_response"
  | "network"
  | "auth"
  | "config"
  /** The speech service answers but has no realtime route: a Yuwp from before Live Voice. */
  | "realtime_unsupported";

/**
 * What the user reads when speech recognition cannot start. Dictation and Live Voice pass
 * a create failure's message to the phone as is, so it is plain copy, not a diagnostic.
 */
function sttSessionCreateMessage(category: SttSessionCreateErrorCategory, status?: number): string {
  switch (category) {
    case "network":
      return "Speech recognition is unavailable. Check that the speech service is running, then try again.";
    case "auth":
      return "Speech recognition was not accepted by the speech service. Check its credentials, then try again.";
    case "config":
      return "Dictation is not set up on this server. Check its voice settings, then try again.";
    case "http_error":
      return `Speech recognition could not start${status !== undefined ? ` (HTTP ${status})` : ""}. Try again.`;
    case "invalid_response":
      return "Speech recognition got an unexpected reply from the speech service. Check that it is up to date.";
    case "realtime_unsupported":
      // The call's composer shows about 28 characters on an iPhone, so the first sentence is
      // the whole fix; retrying cannot help.
      return "Update Yuwp for Live Voice. This Yuwp has no Live Voice endpoint.";
  }
}

/** Bounded create failure. Never includes upstream bodies, parser text, or hints. */
export class SttSessionCreateError extends Error {
  readonly status: number | undefined;
  readonly category: SttSessionCreateErrorCategory;

  /** `message` replaces the category's own copy when the cause has a more exact fix. */
  constructor(opts: {
    category: SttSessionCreateErrorCategory;
    status?: number;
    message?: string;
  }) {
    super(opts.message ?? sttSessionCreateMessage(opts.category, opts.status));
    this.name = "SttSessionCreateError";
    this.category = opts.category;
    this.status = opts.status;
  }
}

/**
 * Streaming STT via stateful session endpoints.
 *
 * Talks to any server implementing the streaming session API:
 *   POST   {endpoint}/v1/audio/transcriptions/stream       → create session
 *   POST   {endpoint}/v1/audio/transcriptions/stream/:id   → feed audio chunk
 *   DELETE  {endpoint}/v1/audio/transcriptions/stream/:id   → stop, get final text
 *   DELETE  {endpoint}/v1/audio/transcriptions/stream/:id?discard=true → abandon without final pass
 *
 * Uses encoder window caching + decoder KV reuse for O(1) per-chunk latency.
 * Compatible with any streaming STT endpoint that implements the session API.
 */
const log = createLogger({ base: { component: "stt_provider" } });

function parseSttCreateEnvelope(
  data: unknown,
  sentHints: boolean,
): { sessionId: string; contextApplied: boolean } {
  if (typeof data !== "object" || data === null || Array.isArray(data)) {
    throw new SttSessionCreateError({ category: "invalid_response" });
  }
  const record = data as Record<string, unknown>;
  if (typeof record.session_id !== "string" || record.session_id.length === 0) {
    throw new SttSessionCreateError({ category: "invalid_response" });
  }
  if (record.context_applied !== undefined && typeof record.context_applied !== "boolean") {
    throw new SttSessionCreateError({ category: "invalid_response" });
  }
  return {
    sessionId: record.session_id,
    contextApplied: sentHints && record.context_applied === true,
  };
}

// Keep the server proxy behaviorally close to direct Yuwp usage.
// Large batching here adds noticeable pause-to-commit lag even on localhost.
const DEFAULT_FEED_INTERVAL_MS = 200;

/** 200ms of s16le 16kHz mono. Yuwp E7 peeks first-text only while pending is in [0.9s, 1.2s]. */
const STARTUP_FEED_MAX_BYTES = 6400;
/** Retries for one unsent chunk before the take stops uploading and is marked incomplete. */
const MAX_FEED_RETRIES = 3;
/** Raw PCM rate: 16 kHz, 16-bit signed, mono. */
const PCM_BYTES_PER_SECOND = 16_000 * 2;
/**
 * Leave startup immediate-forward mode once first non-empty text arrives, or after
 * this cap (6 s wall-clock or 6 s of forwarded PCM) if the take stays silent.
 */
const STARTUP_FEED_MAX_MS = 6_000;
const STARTUP_FEED_MAX_AUDIO_BYTES = 6 * PCM_BYTES_PER_SECOND;
/**
 * Floor and ceiling for how long `stop()` waits for drain + final transcription.
 * Scales with the take's audio length so a long take on a slow final-pass model is
 * not cut off and marked `stt_final_incomplete`, while short takes and stalled
 * engines still settle quickly.
 */
const STOP_DEADLINE_MIN_MS = 3_000;
const STOP_DEADLINE_MAX_MS = 60_000;
/** Extra stop budget per millisecond of captured audio (200 ms per audio second). */
const STOP_DEADLINE_AUDIO_RATIO = 0.2;

export function computeStopDeadlineMs(audioBytes: number): number {
  if (!Number.isFinite(audioBytes) || audioBytes <= 0) return STOP_DEADLINE_MIN_MS;
  const audioMs = (audioBytes / PCM_BYTES_PER_SECOND) * 1_000;
  return Math.min(
    STOP_DEADLINE_MAX_MS,
    Math.max(
      STOP_DEADLINE_MIN_MS,
      Math.round(STOP_DEADLINE_MIN_MS + audioMs * STOP_DEADLINE_AUDIO_RATIO),
    ),
  );
}
/** How long a `/v1/info` engine-model probe stays fresh across takes. */
const ENGINE_MODEL_CACHE_TTL_MS = 15_000;

interface EngineModelCacheEntry {
  model: string | undefined;
  checkedAt?: number;
  refreshing?: Promise<void>;
}

/**
 * Shared across `StreamingSttProvider` instances using the same `fetchFn` (e.g. every
 * `/dictation/stream` WebSocket in production uses `globalThis.fetch`), while keeping
 * unit tests with distinct mock `fetchFn` instances isolated.
 */
const engineModelCacheByFetch = new WeakMap<
  typeof globalThis.fetch,
  Map<string, EngineModelCacheEntry>
>();

function getEngineModelCache(fetchFn: typeof globalThis.fetch): Map<string, EngineModelCacheEntry> {
  let byEndpoint = engineModelCacheByFetch.get(fetchFn);
  if (!byEndpoint) {
    byEndpoint = new Map();
    engineModelCacheByFetch.set(fetchFn, byEndpoint);
  }
  return byEndpoint;
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/** Settle with `work`, or reject with the abort reason once `signal` aborts, whichever is first. */
export function untilAborted<T>(work: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    // Still observe `work` so a later rejection is not reported as unhandled.
    work.catch(() => undefined);
    return Promise.reject(signal.reason);
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = (): void => reject(signal.reason);
    signal.addEventListener("abort", onAbort, { once: true });
    work.then(resolve, reject).finally(() => signal.removeEventListener("abort", onAbort));
  });
}

/** Take up to `maxBytes` from the front of `queue`, leaving any remainder in place and in order. */
function takeQueuedBytes(queue: Buffer[], maxBytes: number): Buffer {
  const chunks: Buffer[] = [];
  let remaining = maxBytes;
  while (queue.length > 0 && remaining > 0) {
    const head = queue[0];
    if (!head) break;
    if (head.length <= remaining) {
      chunks.push(head);
      remaining -= head.length;
      queue.shift();
    } else {
      chunks.push(head.subarray(0, remaining));
      queue[0] = head.subarray(remaining);
      remaining = 0;
    }
  }
  if (chunks.length === 0) return Buffer.alloc(0);
  const only = chunks[0];
  if (chunks.length === 1 && only) return only;
  return Buffer.concat(chunks);
}

export class StreamingSttProvider implements SttProvider {
  /** Constant: it reaches telemetry tags and the client, so it never carries the endpoint host. */
  readonly name = "streaming";
  readonly endpoint: string;
  /** Model requested on session create. Yuwp serves whatever it loaded, regardless. */
  private readonly configuredModel: string;
  /** Model id from the engine's `GET /v1/info`, cached across takes. */
  private engineModel: string | undefined;
  private fetchFn: typeof globalThis.fetch;
  private sessionId: string | null = null;
  private tokenCb: ((update: SttTranscriptUpdate) => void) | null = null;
  private lastText = "";
  /**
   * Last preview signature emitted to the client.
   * Includes committed/active split when the backend provides it so a
   * segment-commit can still surface even when the visible text is unchanged.
   */
  private lastPreviewSignature: string | null = null;
  private audioQueue: Buffer[] = [];
  private feeding = false;
  private stopped = false;
  private feedTimer: ReturnType<typeof setInterval> | null = null;
  private inFlightFlush: Promise<boolean> | null = null;
  /** Max time audio may sit in the proxy queue before forwarding upstream. */
  private feedIntervalMs: number;
  /** True until the first nonempty transcript or the 6 s startup cap elapses. */
  private startupFeed = true;
  /** Wall-clock start of the current startup immediate-forward window. */
  private startupFeedStartedAt = 0;
  /** Bytes accepted by Yuwp during startup. Failed feeds are requeued, not counted. */
  private forwardedStartupBytes = 0;
  /** Failed uploads of the chunk now at the front of the queue. */
  private consecutiveFeedFailures = 0;
  /** Retried uploads this take, for telemetry. */
  private retriedFeeds = 0;
  /** Total PCM bytes fed during the current take, used to scale the stop deadline. */
  private totalAudioBytes = 0;
  /** A chunk exhausted its retries or the session could not be recreated: the take misses audio. */
  private audioLost = false;
  /**
   * Text the take had when its session was lost and recreated. The new session only
   * hears audio from the recreate on, so this leads everything it returns.
   */
  private recoveredPrefix = "";
  /** Frozen vocabulary for the current take. Never reused across different hints. */
  private takeContextualStrings: readonly string[] | undefined;
  private contextApplied = false;
  /**
   * Aborts every request of the current take: at the stop deadline, when the stop settles,
   * or on dispose. A request that comes back after its take was aborted changes nothing.
   */
  private takeAbort = new AbortController();

  constructor(
    opts: StreamingSttOptions,
    fetchFn: typeof globalThis.fetch = globalThis.fetch,
    feedIntervalMs = DEFAULT_FEED_INTERVAL_MS,
  ) {
    this.endpoint = opts.endpoint;
    this.configuredModel = opts.model;
    this.fetchFn = fetchFn;
    this.feedIntervalMs = feedIntervalMs;
  }

  get model(): string {
    return this.engineModel ?? this.configuredModel;
  }

  get audioRetries(): number {
    return this.retriedFeeds;
  }

  async start(options?: SttStartOptions): Promise<SttStartResult> {
    // Cleanup existing active session if start() called again without stop()
    if (this.sessionId) {
      void this.deleteSession(this.sessionId);
      this.sessionId = null;
    }
    if (this.feedTimer) {
      clearInterval(this.feedTimer);
      this.feedTimer = null;
    }

    this.takeAbort.abort();
    this.takeAbort = new AbortController();
    this.lastText = "";
    this.lastPreviewSignature = null;
    this.audioQueue = [];
    this.feeding = false;
    this.inFlightFlush = null;
    this.stopped = false;
    this.startupFeed = true;
    this.startupFeedStartedAt = Date.now();
    this.forwardedStartupBytes = 0;
    this.consecutiveFeedFailures = 0;
    this.retriedFeeds = 0;
    this.totalAudioBytes = 0;
    this.audioLost = false;
    this.recoveredPrefix = "";
    this.contextApplied = false;
    this.takeContextualStrings =
      options?.contextualStrings && options.contextualStrings.length > 0
        ? Object.freeze([...options.contextualStrings])
        : undefined;

    // On the very first probe for this endpoint, fetch `/v1/info` alongside session
    // create so `dictation_ready` reports the loaded model. Once checked, serve from the
    // 15 s cache and refresh stale entries in the background off the critical path.
    const cached = getEngineModelCache(this.fetchFn).get(this.endpoint);
    if (cached?.model !== undefined) {
      this.engineModel = cached.model;
    }
    const now = Date.now();
    if (cached?.checkedAt === undefined) {
      await Promise.all([this.createSession(), this.refreshEngineModel()]);
    } else if (now - cached.checkedAt >= ENGINE_MODEL_CACHE_TTL_MS) {
      void this.refreshEngineModel();
      await this.createSession();
    } else {
      await this.createSession();
    }

    // stop()/cancel() landed while the create was in flight and saw no session to close;
    // release the new one instead of orphaning it with a feed timer.
    if (this.stopped && this.sessionId) {
      void this.deleteSession(this.sessionId);
      this.sessionId = null;
      return { contextApplied: this.contextApplied };
    }

    if (!this.sessionId) {
      throw new SttSessionCreateError({ category: "invalid_response" });
    }

    this.startupFeedStartedAt = Date.now();
    this.feedTimer = setInterval(() => void this.flushAudio(), this.feedIntervalMs);
    return { contextApplied: this.contextApplied };
  }

  feedAudio(pcm: Buffer): void {
    // After lost audio nothing more can reach the backend; buffering would only grow memory.
    if (this.stopped || this.audioLost) return;
    this.totalAudioBytes += pcm.length;
    this.audioQueue.push(pcm);
    if (this.startupFeed && Date.now() - this.startupFeedStartedAt >= STARTUP_FEED_MAX_MS) {
      this.startupFeed = false;
    }
    // Startup audio must not wait for the coalesce timer before first visible text
    // arrives; a large iOS dictation_ready dump would otherwise land as one >=1.5s POST.
    // A chunk awaiting retry waits for the timer so retries stay spaced.
    if (this.startupFeed && this.sessionId && this.consecutiveFeedFailures === 0) {
      void this.flushAudio();
    }
  }

  onToken(cb: (update: SttTranscriptUpdate) => void): void {
    this.tokenCb = cb;
  }

  async stop(): Promise<SttFinalTranscript> {
    this.stopped = true;
    if (this.feedTimer) {
      clearInterval(this.feedTimer);
      this.feedTimer = null;
    }

    const take = this.takeAbort;
    const deadlineMs = computeStopDeadlineMs(this.totalAudioBytes);
    const deadline = setTimeout(
      () => take.abort(new Error(`stop exceeded ${deadlineMs} ms`)),
      deadlineMs,
    );
    try {
      return await this.finishTake(take.signal);
    } finally {
      clearTimeout(deadline);
      // Release anything of this take still in flight; its results are ignored from here on.
      take.abort();
    }
  }

  private async finishTake(takeSignal: AbortSignal): Promise<SttFinalTranscript> {
    // Flush remaining audio and wait for any in-flight feed request before
    // closing the upstream session. Without this, dictation_stop can race a
    // POST already carrying microphone audio and DELETE the session first.
    if (this.sessionId) {
      await this.drainAudioQueue(takeSignal);
    }

    const sessionId = this.sessionId;
    this.sessionId = null;
    this.inFlightFlush = null;
    this.takeContextualStrings = undefined;
    this.contextApplied = false;

    // Lost audio still keeps what the backend heard: its final when the session
    // lives, else the last partial.
    const audioLost: SttIncompleteReason | undefined = this.audioLost
      ? "stt_audio_lost"
      : undefined;
    // After a recreate, the lost session's last partial stands in for its final.
    const recovered: SttIncompleteReason | undefined =
      audioLost ?? (this.recoveredPrefix ? "stt_final_incomplete" : undefined);
    if (!sessionId) {
      return recovered ? { text: this.lastText, incomplete: recovered } : { text: this.lastText };
    }
    if (takeSignal.aborted) {
      // The deadline passed while audio was still uploading: no final is coming in time.
      log.warn("stt.final.deadline", { sessionId, phase: "drain" });
      void this.deleteSession(sessionId);
      return { text: this.lastText, incomplete: audioLost ?? "stt_final_incomplete" };
    }

    // Stop session and get final text. Anything short of the backend's own final
    // leaves only the last partial, which may miss the tail of the take.
    let data: { text?: string; committed_text?: string; active_text?: string };
    try {
      data = await untilAborted(
        (async () => {
          const res = await this.fetchFn(`${this.basePath}/${sessionId}`, {
            method: "DELETE",
            signal: takeSignal,
          });
          if (!res.ok) {
            await res.arrayBuffer().catch(() => undefined);
            throw new Error(`HTTP ${res.status}`);
          }
          return (await res.json()) as typeof data;
        })(),
        takeSignal,
      );
    } catch (err) {
      log.warn("stt.final.failed", {
        sessionId,
        error: err instanceof Error ? err.message : String(err),
      });
      return { text: this.lastText, incomplete: audioLost ?? "stt_final_incomplete" };
    }
    const prefix = this.recoveredPrefix;
    if (data.text !== undefined) this.lastText = joinTranscriptPieces(prefix, data.text);
    const result: SttFinalTranscript = { text: this.lastText };
    if (data.committed_text !== undefined) {
      result.committedText = joinTranscriptPieces(prefix, data.committed_text);
    }
    if (data.active_text !== undefined) result.activeText = data.active_text;
    if (recovered) result.incomplete = recovered;
    return result;
  }

  /** Cleanup all sessions. Call on server shutdown. */
  async dispose(): Promise<void> {
    this.stopped = true;
    if (this.feedTimer) {
      clearInterval(this.feedTimer);
      this.feedTimer = null;
    }
    this.takeAbort.abort();

    // Release this take's state before awaiting the DELETE (up to 5 s): a newer take's
    // start() may install its own session and hints meanwhile, and they stay its own.
    const sessionId = this.sessionId;
    this.sessionId = null;
    this.takeContextualStrings = undefined;
    this.contextApplied = false;
    if (sessionId) {
      await this.deleteSession(sessionId);
    }
  }

  // ─── Internal ───

  /** Base path for streaming session endpoints. */
  private get basePath(): string {
    return `${this.endpoint}/v1/audio/transcriptions/stream`;
  }

  /** DELETE a session without a final pass (`?discard=true`). Best-effort, logs errors. */
  private async deleteSession(id: string): Promise<void> {
    try {
      await this.fetchFn(`${this.basePath}/${id}?discard=true`, {
        method: "DELETE",
        signal: AbortSignal.timeout(5_000),
      });
    } catch (err) {
      log.warn("stt.session_delete.failed", {
        sessionId: id,
        error: err instanceof Error ? err.message : String(err),
      });
    }
  }

  /** Build the JSON body for session creation (model + optional stream_config). */
  private sessionCreateBody(): string {
    const body: Record<string, unknown> = { model: this.configuredModel };
    const streamConfig: Record<string, unknown> = {};
    if (this.takeContextualStrings && this.takeContextualStrings.length > 0) {
      streamConfig.contextual_strings = [...this.takeContextualStrings];
    }
    if (Object.keys(streamConfig).length > 0) body.stream_config = streamConfig;
    return JSON.stringify(body);
  }

  /** Read the engine's loaded model id. A failed read keeps the last known id. */
  private async refreshEngineModel(): Promise<void> {
    const cache = getEngineModelCache(this.fetchFn);
    const existing = cache.get(this.endpoint);
    if (existing?.refreshing) {
      await existing.refreshing;
      const updated = cache.get(this.endpoint);
      if (updated?.model !== undefined) this.engineModel = updated.model;
      return;
    }

    const entry: EngineModelCacheEntry = existing ?? { model: this.engineModel };
    cache.set(this.endpoint, entry);

    const refresh = (async () => {
      try {
        const res = await this.fetchFn(`${this.endpoint}/v1/info`, {
          signal: AbortSignal.timeout(2_000),
        });
        if (!res.ok) {
          await res.arrayBuffer().catch(() => undefined);
          return;
        }
        const data = (await res.json()) as unknown;
        const model =
          typeof data === "object" && data !== null
            ? (data as Record<string, unknown>).model
            : undefined;
        if (typeof model === "string" && model.trim().length > 0) {
          const trimmed = model.trim();
          entry.model = trimmed;
          this.engineModel = trimmed;
        }
      } catch {
        // Older engines without /v1/info keep the configured label.
      } finally {
        entry.checkedAt = Date.now();
        entry.refreshing = undefined;
      }
    })();

    entry.refreshing = refresh;
    await refresh;
  }

  /** `takeSignal` bounds a mid-take recreate by the take's stop deadline. */
  private async createSession(takeSignal?: AbortSignal): Promise<void> {
    if (this.stopped) return;
    const sentHints =
      this.takeContextualStrings !== undefined && this.takeContextualStrings.length > 0;
    let res: Response;
    try {
      res = await this.fetchFn(this.basePath, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: this.sessionCreateBody(),
        signal: takeSignal
          ? AbortSignal.any([AbortSignal.timeout(10_000), takeSignal])
          : AbortSignal.timeout(10_000),
      });
    } catch {
      throw new SttSessionCreateError({ category: "network" });
    }
    if (!res.ok) {
      await res.arrayBuffer().catch(() => undefined);
      throw new SttSessionCreateError({ category: "http_error", status: res.status });
    }
    let data: unknown;
    try {
      data = await res.json();
    } catch {
      throw new SttSessionCreateError({ category: "invalid_response", status: res.status });
    }
    const parsed = parseSttCreateEnvelope(data, sentHints);
    if (takeSignal?.aborted) {
      // The take ended while this recreate was in flight; release it instead of adopting it.
      void this.deleteSession(parsed.sessionId);
      return;
    }
    this.sessionId = parsed.sessionId;
    this.contextApplied = parsed.contextApplied;
  }

  /** Returns early once `takeSignal` aborts, even if an upload ignores its abort. */
  private async drainAudioQueue(takeSignal: AbortSignal): Promise<void> {
    try {
      while (this.sessionId && !this.audioLost && !takeSignal.aborted) {
        if (this.inFlightFlush) {
          await untilAborted(this.inFlightFlush, takeSignal);
          continue;
        }
        if (this.audioQueue.length === 0) return;
        // Space retries like the live feed timer would, so a brief blip can recover.
        if (this.consecutiveFeedFailures > 0) await delay(this.feedIntervalMs);
        if (takeSignal.aborted) break;
        await untilAborted(this.flushAudio(), takeSignal);
      }
    } catch (err) {
      // Aborted at the stop deadline; the caller settles the take with what it has.
      if (!takeSignal.aborted) throw err;
    }
  }

  private shouldDrainImmediately(): boolean {
    return this.startupFeed || this.stopped;
  }

  private dequeueFlushPcm(): Buffer {
    if (this.stopped || !this.startupFeed) {
      const pcm = Buffer.concat(this.audioQueue);
      this.audioQueue = [];
      return pcm;
    }
    return takeQueuedBytes(this.audioQueue, STARTUP_FEED_MAX_BYTES);
  }

  private async flushAudio(): Promise<void> {
    if (this.inFlightFlush) {
      await this.inFlightFlush;
      if (!this.shouldDrainImmediately()) return;
    }

    while (this.sessionId && this.audioQueue.length > 0) {
      if (this.inFlightFlush) {
        await this.inFlightFlush;
        if (!this.shouldDrainImmediately()) return;
        continue;
      }
      if (this.feeding || !this.sessionId || this.audioQueue.length === 0) return;

      const flush = this.flushAudioOnce();
      this.inFlightFlush = flush;
      let delivered: boolean;
      try {
        delivered = await flush;
      } finally {
        if (this.inFlightFlush === flush) {
          this.inFlightFlush = null;
        }
      }

      // A failed chunk waits for the next timer tick (or stop's spaced drain).
      if (!delivered || !this.shouldDrainImmediately()) return;
    }
  }

  /**
   * Put an undelivered chunk back at the front of the queue for the next flush.
   * After MAX_FEED_RETRIES the take is marked as missing audio and feeding stops.
   */
  private requeueFailedChunk(pcm: Buffer, reason: string): void {
    this.consecutiveFeedFailures += 1;
    if (this.consecutiveFeedFailures > MAX_FEED_RETRIES) {
      log.warn("stt.feed.audio_lost", { attempts: this.consecutiveFeedFailures, reason });
      this.markAudioLost();
      return;
    }
    this.retriedFeeds += 1;
    this.audioQueue.unshift(pcm);
  }

  private markAudioLost(): void {
    this.audioLost = true;
    this.audioQueue = [];
    if (this.feedTimer) {
      clearInterval(this.feedTimer);
      this.feedTimer = null;
    }
  }

  /** One upload. Resolves true when the backend accepted the chunk (or there was none). */
  private async flushAudioOnce(): Promise<boolean> {
    this.feeding = true;
    const take = this.takeAbort.signal;

    try {
      const pcm = this.dequeueFlushPcm();
      if (pcm.length === 0) return true;

      let res: Response;
      try {
        res = await this.fetchFn(`${this.basePath}/${this.sessionId}`, {
          method: "POST",
          headers: { "Content-Type": "application/octet-stream" },
          body: new Uint8Array(pcm),
          signal: AbortSignal.any([AbortSignal.timeout(10_000), take]),
        });
      } catch (err) {
        // An aborted take has settled (or is settling) without this chunk; leave its state alone.
        if (take.aborted) return false;
        const error = err instanceof Error ? err.message : String(err);
        log.warn("stt.feed.failed", { error });
        this.requeueFailedChunk(pcm, error);
        return false;
      }
      if (take.aborted) {
        await res.body?.cancel().catch(() => undefined);
        return false;
      }

      if (res.ok) {
        this.consecutiveFeedFailures = 0;
        if (this.startupFeed) {
          this.forwardedStartupBytes += pcm.length;
        }
        const data = (await res.json()) as {
          text?: string;
          batch_corrected?: boolean;
          committed_text?: string;
          active_text?: string;
        } & Record<string, unknown>;
        if (take.aborted) return false;
        const text = (data.text ?? "").trim();
        if (
          this.startupFeed &&
          (text.length > 0 ||
            this.forwardedStartupBytes >= STARTUP_FEED_MAX_AUDIO_BYTES ||
            Date.now() - this.startupFeedStartedAt >= STARTUP_FEED_MAX_MS)
        ) {
          this.startupFeed = false;
        }
        const snap = data.batch_corrected === true;
        const committedText = data.committed_text?.trim();
        const activeText = data.active_text?.trim();
        const signature =
          committedText !== undefined || activeText !== undefined
            ? JSON.stringify([text, committedText ?? "", activeText ?? ""])
            : JSON.stringify([text, snap]);

        if (text && signature !== this.lastPreviewSignature) {
          const prefix = this.recoveredPrefix;
          const fullText = joinTranscriptPieces(prefix, text);
          this.lastText = fullText;
          this.lastPreviewSignature = signature;
          this.tokenCb?.({
            text: fullText,
            ...(snap ? { snap: true } : {}),
            ...(committedText !== undefined
              ? { committedText: joinTranscriptPieces(prefix, committedText) }
              : {}),
            ...(activeText !== undefined ? { activeText } : {}),
          });
        }
        return true;
      }

      await res.arrayBuffer().catch(() => undefined);
      if (take.aborted) return false;
      this.requeueFailedChunk(pcm, `HTTP ${res.status}`);
      if (res.status === 404 && !this.audioLost) {
        // Stale session — server likely restarted. The chunk goes to the new
        // session; its empty pending audio restarts the startup byte budget.
        log.warn("stt.session_not_found_recreating", {
          sessionId: this.sessionId,
          status: res.status,
        });
        this.sessionId = null;
        try {
          await this.createSession(take);
        } catch (err) {
          log.warn("stt.session_recreate.failed", {
            error: err instanceof Error ? err.message : String(err),
          });
        }
        if (take.aborted) return false;
        // No session (failed, or stop already began) leaves the requeued chunk nowhere to go.
        if (this.sessionId) {
          // The new session starts from silence: keep what the lost one already heard.
          this.recoveredPrefix = this.lastText;
          this.startupFeed = true;
          this.startupFeedStartedAt = Date.now();
          this.forwardedStartupBytes = 0;
          // The new session's first text is new speech, even if it repeats the old text.
          this.lastPreviewSignature = null;
        } else {
          this.markAudioLost();
        }
      }
      return false;
    } catch (err) {
      if (take.aborted) return false;
      // The backend accepted the chunk but its reply was unreadable; the audio is not replayed.
      log.warn("stt.feed.response_invalid", {
        error: err instanceof Error ? err.message : String(err),
      });
      return true;
    } finally {
      // A late upload of an ended take must not clear a newer take's in-flight flag.
      if (this.takeAbort.signal === take) this.feeding = false;
    }
  }
}
