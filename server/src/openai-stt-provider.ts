/**
 * Dictation through an OpenAI-compatible `POST {baseUrl}/audio/transcriptions`.
 *
 * The phone streams 16 kHz PCM; there are no live partials here. The server cuts
 * utterances at pauses with the shared energy segmenter and uploads each closed one as
 * a WAV multipart request, so text appears segment by segment. `stop` flushes the open
 * tail and resolves the final transcript; `dispose` (cancel) aborts uploads in flight.
 *
 * Served by OpenAI, OpenRouter, Groq, Together, and local servers such as speaches,
 * Kokoro-FastAPI and mlx-audio. The base URL includes its version (`…/v1`).
 */

import { createLogger } from "./logger.js";
import {
  SttSessionCreateError,
  type SttFinalTranscript,
  type SttIncompleteReason,
  type SttProvider,
  type SttStartOptions,
  type SttStartResult,
  type SttTranscriptUpdate,
} from "./stt-provider.js";
import { joinTranscriptPieces } from "./transcript-join.js";
import { EnergyVoiceSegmenter, pcm16kToWav } from "./voice-segmenter.js";

const log = createLogger({ base: { component: "openai_stt_provider" } });

/**
 * A pause that ends a dictation utterance. Shorter than Live Voice's two-second turn:
 * dictation text settles sooner, and a mid-sentence breath does not split the take.
 */
export const DICTATION_SILENCE_MS = 800;
/**
 * One upload's bound. OpenRouter's upstreams time out after 60 s of processing; 30 s
 * leaves room under that while the phone still waits for a segment's text.
 */
const TRANSCRIPTION_TIMEOUT_MS = 30_000;
/** How long `stop()` waits for in-flight uploads before returning the text so far as incomplete. */
const STOP_DRAIN_TIMEOUT_MS = 10_000;
/** Keeps a host prompt bounded; the app's consented hint list is already capped in bytes. */
const MAX_PROMPT_CHARS = 1_000;
/**
 * Text already heard that leads each upload's prompt. Whisper-style models read the
 * prompt as the preceding transcript, so a segment cut at an 800 ms pause keeps the
 * casing, punctuation and names of the sentence it continues.
 */
const PREVIOUS_TEXT_PROMPT_CHARS = 200;
/** Retries of one segment's upload after a network error, 408, 429 or 5xx. */
const MAX_UPLOAD_RETRIES = 2;
/** First retry's wait; each later retry doubles it. A 429's Retry-After wins, up to the cap. */
const UPLOAD_RETRY_BASE_MS = 300;
const UPLOAD_RETRY_MAX_WAIT_MS = 2_000;

export interface OpenAiSttOptions {
  /**
   * OpenAI-style base URL including its version, e.g. `https://openrouter.ai/api/v1`.
   * A function resolves it at each `start()`, so a provider whose runtime entry appears
   * after the take's manager was built is still found.
   */
  baseUrl: string | (() => string | undefined);
  model: string;
  /** BCP-47 language when known; omitted lets the backend detect it. */
  language?: string;
  /** Resolves the host credential. Omitted for a keyless local server. */
  resolveApiKey?: () => Promise<string | undefined>;
  fetchFn?: typeof globalThis.fetch;
  silenceDurationMs?: number;
  transcriptionTimeoutMs?: number;
  stopDrainTimeoutMs?: number;
  /** Retries of one upload after a transient failure (default 2). */
  maxUploadRetries?: number;
  /** First retry's wait in ms (default 300); later retries double it. */
  uploadRetryBaseMs?: number;
}

/** What the upload sends besides the audio. */
interface UploadForm {
  model: string;
  language?: string;
  /** The consented phrases; each upload adds the text heard so far. */
  hints?: string;
}

interface PendingSegment {
  settled: boolean;
  text: string;
  failed: boolean;
}

export class OpenAiSttProvider implements SttProvider {
  readonly name = "openai";
  readonly model: string;
  private readonly baseUrlOption: string | (() => string | undefined);
  /** This take's resolved base URL; empty until a start finds one. */
  private baseUrl = "";
  private readonly language: string | undefined;
  private readonly resolveApiKey: (() => Promise<string | undefined>) | undefined;
  private readonly fetchFn: typeof globalThis.fetch;
  private readonly silenceDurationMs: number;
  private readonly transcriptionTimeoutMs: number;
  private readonly stopDrainTimeoutMs: number;
  private readonly maxUploadRetries: number;
  private readonly uploadRetryBaseMs: number;
  /** Uploads retried this take, for telemetry. */
  private retriedUploads = 0;

  private tokenCb: ((update: SttTranscriptUpdate) => void) | null = null;
  private segmenter: EnergyVoiceSegmenter | undefined;
  private form: UploadForm | undefined;
  /** Resolved once per take; undefined for a keyless local server. */
  private apiKey: string | undefined;
  /** Audio that arrived while `start` was still resolving the credential. */
  private pendingPcm: Buffer[] = [];
  /** Settled text from every uploaded segment, joined in the order spoken. */
  private committedText = "";
  /** Segments uploaded concurrently and committed in the order spoken. */
  private pending: PendingSegment[] = [];
  private drainWait: (() => void) | undefined;
  /** The take's requests; aborted by dispose, stop timeout, auth failure, or a newer start. */
  private takeAbort = new AbortController();
  private stopped = false;
  private disposed = false;
  private authFailed = false;
  private uploadFailed = false;

  constructor(options: OpenAiSttOptions) {
    this.baseUrlOption = options.baseUrl;
    this.model = options.model;
    this.language = options.language?.trim() || undefined;
    this.resolveApiKey = options.resolveApiKey;
    this.fetchFn = options.fetchFn ?? globalThis.fetch;
    this.silenceDurationMs = options.silenceDurationMs ?? DICTATION_SILENCE_MS;
    this.transcriptionTimeoutMs = options.transcriptionTimeoutMs ?? TRANSCRIPTION_TIMEOUT_MS;
    this.stopDrainTimeoutMs = options.stopDrainTimeoutMs ?? STOP_DRAIN_TIMEOUT_MS;
    this.maxUploadRetries = options.maxUploadRetries ?? MAX_UPLOAD_RETRIES;
    this.uploadRetryBaseMs = options.uploadRetryBaseMs ?? UPLOAD_RETRY_BASE_MS;
  }

  get audioRetries(): number {
    return this.retriedUploads;
  }

  async start(options?: SttStartOptions): Promise<SttStartResult> {
    this.takeAbort.abort();
    this.takeAbort = new AbortController();
    const take = this.takeAbort.signal;
    this.committedText = "";
    this.stopped = false;
    this.disposed = false;
    this.authFailed = false;
    this.uploadFailed = false;
    this.retriedUploads = 0;
    this.pending = [];
    this.drainWait = undefined;
    this.pendingPcm = [];
    // The previous take's segmenter must not receive this take's opening audio while the
    // base URL and credential resolve; feedAudio parks it in pendingPcm instead.
    this.segmenter = undefined;
    const prompt = promptFromContext(options?.contextualStrings);
    this.form = {
      model: this.model,
      ...(this.language ? { language: this.language } : {}),
      ...(prompt ? { hints: prompt } : {}),
    };
    this.apiKey = undefined;
    const baseUrl = (
      typeof this.baseUrlOption === "function" ? this.baseUrlOption() : this.baseUrlOption
    )
      ?.trim()
      .replace(/\/+$/, "");
    if (!baseUrl) throw new SttSessionCreateError({ category: "config" });
    this.baseUrl = baseUrl;

    if (this.resolveApiKey) {
      const key = (await this.resolveApiKey())?.trim();
      // Stopped, canceled or superseded while the credential resolved: that take already
      // ended, so none of its audio may leave now.
      if (take.aborted) return { contextApplied: false };
      if (this.stopped) {
        this.pendingPcm = [];
        return { contextApplied: false };
      }
      if (!key) throw new SttSessionCreateError({ category: "auth" });
      this.apiKey = key;
    }

    this.segmenter = new EnergyVoiceSegmenter(
      { silenceDurationMs: this.silenceDurationMs },
      {
        speechStarted: () => undefined,
        utterance: (pcm) => this.enqueue(pcm),
      },
    );
    const pending = this.pendingPcm;
    this.pendingPcm = [];
    for (const pcm of pending) this.segmenter.feedAudio(pcm);
    return { contextApplied: prompt !== undefined };
  }

  feedAudio(pcm: Buffer): void {
    if (this.stopped || this.disposed || this.authFailed) return;
    if (!this.segmenter) {
      this.pendingPcm.push(pcm);
      return;
    }
    this.segmenter.feedAudio(pcm);
  }

  onToken(cb: (update: SttTranscriptUpdate) => void): void {
    this.tokenCb = cb;
  }

  async stop(): Promise<SttFinalTranscript> {
    this.stopped = true;
    // What the caller said after the last pause (including short one-word takes) is still uploaded.
    this.segmenter?.cut("call_stop", { includePendingSpeech: true });
    let drainTimedOut = false;
    if (this.pending.length > 0 && !this.authFailed) {
      const take = this.takeAbort.signal;
      drainTimedOut = await new Promise<boolean>((resolve) => {
        const timer = setTimeout(() => {
          take.removeEventListener("abort", onAbort);
          this.drainWait = undefined;
          log.warn("openai_stt.stop.drain_timeout", { pendingSegments: this.pending.length });
          resolve(true);
        }, this.stopDrainTimeoutMs);
        const onAbort = (): void => {
          clearTimeout(timer);
          this.drainWait = undefined;
          resolve(false);
        };
        take.addEventListener("abort", onAbort, { once: true });
        this.drainWait = () => {
          clearTimeout(timer);
          take.removeEventListener("abort", onAbort);
          this.drainWait = undefined;
          resolve(false);
        };
      });
    }
    if (drainTimedOut) {
      this.pending = [];
      this.takeAbort.abort();
    }
    if (this.authFailed) throw new SttSessionCreateError({ category: "auth" });
    const incomplete: SttIncompleteReason | undefined = drainTimedOut
      ? "stt_final_incomplete"
      : this.uploadFailed
        ? "stt_audio_lost"
        : undefined;
    return {
      text: this.committedText,
      committedText: this.committedText,
      ...(incomplete ? { incomplete } : {}),
    };
  }

  /** Cancel: drop buffered audio and abort uploads in flight. */
  async dispose(): Promise<void> {
    this.disposed = true;
    this.stopped = true;
    this.segmenter = undefined;
    this.pendingPcm = [];
    this.pending = [];
    this.takeAbort.abort();
  }

  // ─── Internals ───

  private enqueue(pcm: Buffer): void {
    const take = this.takeAbort.signal;
    if (!this.form || this.disposed || this.authFailed || take.aborted) return;
    const segment: PendingSegment = { settled: false, text: "", failed: false };
    this.pending.push(segment);
    // Segments upload concurrently, so the prompt carries what had settled when this one closed.
    const prompt = uploadPrompt(this.form.hints, this.committedText);
    void this.upload(pcm, take, prompt)
      .then((outcome) => {
        if (take.aborted || this.disposed) return;
        segment.text = outcome.text;
        segment.failed = outcome.failed;
        segment.settled = true;
        this.deliver();
      })
      .catch((error) => {
        if (take.aborted || this.disposed) return;
        log.warn("openai_stt.segment.failed", {
          error: error instanceof Error ? error.message : String(error),
        });
        segment.settled = true;
        segment.failed = true;
        this.deliver();
      });
  }

  /** Commit settled segments from the front in spoken order, whichever upload finished first. */
  private deliver(): void {
    while (this.pending[0]?.settled) {
      const segment = this.pending.shift() as PendingSegment;
      if (segment.failed) {
        this.uploadFailed = true;
      }
      if (segment.text) {
        this.committedText = joinTranscriptPieces(this.committedText, segment.text);
        try {
          this.tokenCb?.({ text: this.committedText, committedText: this.committedText });
        } catch (error) {
          log.warn("openai_stt.token_cb.failed", {
            error: error instanceof Error ? error.message : String(error),
          });
        }
      }
    }
    if (this.pending.length === 0) this.drainWait?.();
  }

  /**
   * One segment's upload, retried after a transient failure (network error, 408, 429,
   * 5xx). A timed-out upload is not retried: segments commit in order, so another full
   * wait would hold back every later segment. Records a failure; never rejects the take. `stop()` still bounds the take
   * with its drain timeout, whatever retries remain.
   */
  private async upload(
    pcm: Buffer,
    take: AbortSignal,
    prompt: string | undefined,
  ): Promise<{ text: string; failed: boolean }> {
    for (let attempt = 0; ; attempt++) {
      const outcome = await this.uploadOnce(pcm, take, prompt);
      if (outcome.retryAfterMs === undefined || attempt >= this.maxUploadRetries) {
        return { text: outcome.text, failed: outcome.failed };
      }
      if (take.aborted || this.disposed || this.authFailed) return { text: "", failed: false };
      this.retriedUploads += 1;
      const backoff = this.uploadRetryBaseMs * 2 ** attempt;
      const wait = Math.min(UPLOAD_RETRY_MAX_WAIT_MS, Math.max(backoff, outcome.retryAfterMs));
      log.info("openai_stt.transcription.retry", { attempt: attempt + 1, waitMs: wait });
      const aborted = await waitOrAbort(wait, take);
      if (aborted || this.disposed || this.authFailed) return { text: "", failed: false };
    }
  }

  /** One attempt. `retryAfterMs` is set when the failure is worth another attempt. */
  private async uploadOnce(
    pcm: Buffer,
    take: AbortSignal,
    prompt: string | undefined,
  ): Promise<{ text: string; failed: boolean; retryAfterMs?: number }> {
    const form = this.form;
    if (!form || this.disposed || this.authFailed || take.aborted) {
      return { text: "", failed: false };
    }

    const body = new FormData();
    body.append(
      "file",
      new Blob([new Uint8Array(pcm16kToWav(pcm))], { type: "audio/wav" }),
      "audio.wav",
    );
    body.append("model", form.model);
    if (form.language) body.append("language", form.language);
    if (prompt) body.append("prompt", prompt);

    try {
      const apiKey = this.apiKey;
      const response = await this.fetchFn(`${this.baseUrl}/audio/transcriptions`, {
        method: "POST",
        headers: apiKey ? { Authorization: `Bearer ${apiKey}` } : undefined,
        body,
        signal: AbortSignal.any([take, AbortSignal.timeout(this.transcriptionTimeoutMs)]),
      });
      if (take.aborted || this.disposed) {
        await response.body?.cancel().catch(() => undefined);
        return { text: "", failed: false };
      }
      if (response.status === 401 || response.status === 403) {
        await response.body?.cancel().catch(() => undefined);
        this.authFailed = true;
        this.pending = [];
        this.takeAbort.abort();
        return { text: "", failed: true };
      }
      if (!response.ok) {
        await response.body?.cancel().catch(() => undefined);
        log.warn("openai_stt.transcription.failed", { status: response.status });
        return {
          text: "",
          failed: true,
          ...(isRetryableStatus(response.status)
            ? { retryAfterMs: retryAfterMs(response.headers.get("retry-after")) }
            : {}),
        };
      }
      const data = (await response.json()) as { text?: unknown };
      if (take.aborted || this.disposed) return { text: "", failed: false };
      if (typeof data.text !== "string") {
        return { text: "", failed: true };
      }
      return { text: data.text.trim(), failed: false };
    } catch (error) {
      if (take.aborted || this.disposed) return { text: "", failed: false };
      log.warn("openai_stt.transcription.failed", {
        error: error instanceof Error ? error.message : String(error),
      });
      // A dropped connection: the host may not have heard the segment at all.
      const timedOut = error instanceof Error && error.name === "TimeoutError";
      return { text: "", failed: true, ...(timedOut ? {} : { retryAfterMs: 0 }) };
    }
  }
}

function isRetryableStatus(status: number): boolean {
  return status === 408 || status === 429 || status >= 500;
}

/** A Retry-After header in seconds; 0 when absent or not a number of seconds. */
function retryAfterMs(header: string | null): number {
  if (!header) return 0;
  const seconds = Number(header.trim());
  return Number.isFinite(seconds) && seconds > 0 ? seconds * 1_000 : 0;
}

/** Resolves true when `signal` aborts before `ms` passes. */
function waitOrAbort(ms: number, signal: AbortSignal): Promise<boolean> {
  if (signal.aborted) return Promise.resolve(true);
  return new Promise<boolean>((resolve) => {
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve(false);
    }, ms);
    const onAbort = (): void => {
      clearTimeout(timer);
      resolve(true);
    };
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

/**
 * The prompt for one upload: the consented phrases, then the end of the text heard so
 * far, cut at a word (or, for unspaced scripts, a character) so the host reads a clean
 * lead-in. Bounded by `MAX_PROMPT_CHARS`.
 */
export function uploadPrompt(hints: string | undefined, previousText: string): string | undefined {
  const tail = previousTextTail(previousText);
  if (!hints) return tail;
  if (!tail) return hints;
  const room = MAX_PROMPT_CHARS - hints.length - 2;
  if (room <= 0) return hints;
  const fitted = tail.length > room ? previousTextTail(tail, room) : tail;
  return fitted ? `${hints}. ${fitted}` : hints;
}

function previousTextTail(text: string, max = PREVIOUS_TEXT_PROMPT_CHARS): string | undefined {
  const trimmed = text.trim();
  if (!trimmed) return undefined;
  if (trimmed.length <= max) return trimmed;
  const cut = trimmed.slice(trimmed.length - max);
  const space = cut.indexOf(" ");
  // Spaced text starts at the next word; unspaced text (Chinese, Japanese) at any character.
  const tail = space >= 0 && space < cut.length - 1 ? cut.slice(space + 1) : cut;
  return tail.trim() || undefined;
}

/**
 * The consented phrases as a prompt for the host. Empty hints send no prompt; the cap
 * never splits a phrase.
 */
function promptFromContext(contextualStrings: readonly string[] | undefined): string | undefined {
  if (!contextualStrings || contextualStrings.length === 0) return undefined;
  const phrases: string[] = [];
  let length = 0;
  for (const phrase of contextualStrings) {
    const next = length + (phrases.length > 0 ? 2 : 0) + phrase.length;
    if (next > MAX_PROMPT_CHARS) break;
    phrases.push(phrase);
    length = next;
  }
  return phrases.length > 0 ? phrases.join(", ") : undefined;
}
