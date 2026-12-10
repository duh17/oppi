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
}

/** What the upload sends besides the audio. */
interface UploadForm {
  model: string;
  language?: string;
  prompt?: string;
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
      ...(prompt ? { prompt } : {}),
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
    void this.upload(pcm, take)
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
        this.committedText = this.committedText
          ? `${this.committedText} ${segment.text}`
          : segment.text;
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

  /** One WAV upload. Records a failure; never rejects the take. */
  private async upload(pcm: Buffer, take: AbortSignal): Promise<{ text: string; failed: boolean }> {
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
    if (form.prompt) body.append("prompt", form.prompt);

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
        return { text: "", failed: true };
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
      return { text: "", failed: true };
    }
  }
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
