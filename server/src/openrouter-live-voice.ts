/**
 * Live Voice over OpenRouter's plain HTTP audio endpoints, for a server whose only credential
 * is an OpenRouter key.
 *
 * OpenRouter has no realtime or streaming speech-to-text, only `POST /audio/transcriptions`
 * (whole clip in, text out) and `POST /audio/speech` (text in, audio bytes out). So this side
 * decides when the caller's turn ends: an energy detector over the phone's 16 kHz PCM opens an
 * utterance on sustained speech and closes it after a fixed pause, and each closed utterance
 * is uploaded as one WAV. There are no live captions; a turn's text arrives when its upload
 * is transcribed, so a reply starts at best the pause plus one transcription request later.
 *
 * The models and the voice are Speech to Text's and Read Aloud's OpenRouter choices, or this
 * file's defaults for a job that is off or on another service (`openRouterLiveVoiceModels`), so
 * the call works with an OpenRouter key alone whatever the voice jobs use. The speech model
 * must return 16-bit mono PCM at LIVE_VOICE_PLAYBACK_SAMPLE_RATE: OpenRouter documents `pcm`
 * from Azure MAI-Voice as 24 kHz mono, and other models' rates are not documented.
 */

import {
  LIVE_VOICE_PLAYBACK_SAMPLE_RATE,
  type LiveVoiceTtsPort,
} from "./continuous-voice-media.js";
import {
  defaultSttModel,
  isDictationStreamEnabled,
  resolveAsrProvider,
} from "./dictation-types.js";
import { createLogger } from "./logger.js";
import type {
  LiveTranscription,
  LiveTranscriptionEvents,
  LiveTurnEndReason,
} from "./realtime-transcription.js";
import { isSpeechEnabled, resolveTtsProvider } from "./speech-synthesis.js";
import { SttSessionCreateError } from "./stt-provider.js";
import type { ServerConfig } from "./types.js";
import {
  EnergyVoiceSegmenter,
  MAX_UTTERANCE_MS,
  pcm16kToWav,
  type VoiceUtteranceEnd,
} from "./voice-segmenter.js";

const log = createLogger({ base: { component: "openrouter_live_voice" } });

export const OPENROUTER_API_BASE = "https://openrouter.ai/api/v1";
/** The Pi model provider whose credential OpenRouter voice uses. */
export const OPENROUTER_PROVIDER = "openrouter";
/**
 * What OpenRouter Live Voice hears and speaks with while Speech to Text or Read Aloud is not on
 * OpenRouter: the models it always used before those jobs chose them. Whisper Turbo is served by
 * Groq and DeepInfra; Azure's MAI-Voice `pcm` is 24 kHz mono.
 */
export const OPENROUTER_LIVE_VOICE_DEFAULT_STT_MODEL = defaultSttModel(
  "openai",
  OPENROUTER_PROVIDER,
);
export const OPENROUTER_LIVE_VOICE_DEFAULT_TTS_MODEL = "microsoft/mai-voice-2.1-flash";
export const OPENROUTER_LIVE_VOICE_DEFAULT_TTS_VOICE = "en-US-Harper:MAI-Voice-2.1-Flash";
/**
 * Why a half of the call uses its default: its voice job is off, on another service, or (Read
 * Aloud) on an OpenRouter model or format the call cannot play at its rate.
 */
export type OpenRouterLiveVoiceDefault = "off" | "elsewhere" | "unplayable";

/** What an OpenRouter call hears and speaks with. */
export interface OpenRouterLiveVoiceModels {
  sttModel: string;
  ttsModel: string;
  ttsVoice?: string;
  /** Present when hearing uses the default model instead of Speech to Text's. */
  sttDefault?: Exclude<OpenRouterLiveVoiceDefault, "unplayable">;
  /** Present when speaking uses the default model and voice instead of Read Aloud's. */
  ttsDefault?: OpenRouterLiveVoiceDefault;
}

/**
 * OpenRouter Live Voice's models. Each half is its voice job's OpenRouter choice, else the
 * default above, so a config that worked before the voice jobs chose models keeps working.
 */
export function openRouterLiveVoiceModels({
  asr,
  tts,
}: Pick<ServerConfig, "asr" | "tts">): OpenRouterLiveVoiceModels {
  const models: OpenRouterLiveVoiceModels = {
    sttModel: OPENROUTER_LIVE_VOICE_DEFAULT_STT_MODEL,
    ttsModel: OPENROUTER_LIVE_VOICE_DEFAULT_TTS_MODEL,
    ttsVoice: OPENROUTER_LIVE_VOICE_DEFAULT_TTS_VOICE,
  };
  if (!isDictationStreamEnabled(asr)) models.sttDefault = "off";
  else if (
    resolveAsrProvider(asr) !== "openai" ||
    asr?.modelProvider?.trim() !== OPENROUTER_PROVIDER
  ) {
    models.sttDefault = "elsewhere";
  } else {
    models.sttModel = asr?.sttModel?.trim() || OPENROUTER_LIVE_VOICE_DEFAULT_STT_MODEL;
  }
  const ttsModel = tts?.model?.trim();
  if (!isSpeechEnabled(tts)) models.ttsDefault = "off";
  else if (
    resolveTtsProvider(tts) !== "openai" ||
    tts?.modelProvider?.trim() !== OPENROUTER_PROVIDER
  ) {
    models.ttsDefault = "elsewhere";
  } else if (
    !ttsModel ||
    (tts?.responseFormat ?? "pcm") !== "pcm" ||
    (tts?.sampleRate ?? LIVE_VOICE_PLAYBACK_SAMPLE_RATE) !== LIVE_VOICE_PLAYBACK_SAMPLE_RATE
  ) {
    models.ttsDefault = "unplayable";
  } else {
    models.ttsModel = ttsModel;
    models.ttsVoice = tts?.voice?.trim() || undefined;
  }
  return models;
}

/** The phone sends 16-bit mono PCM at this rate. */
const INPUT_SAMPLE_RATE = 16_000;
const TRANSCRIPTION_TIMEOUT_MS = 30_000;
/** How long End waits for the caller's last words to be transcribed before giving up on them. */
const DRAIN_TIMEOUT_MS = 10_000;

export interface OpenRouterAudioOptions {
  /** The server's OpenRouter credential, resolved per request. */
  resolveApiKey: () => Promise<string | undefined>;
  /** Defaults to OPENROUTER_API_BASE; tests point it at a fake. */
  baseUrl?: string;
  fetchFn?: typeof globalThis.fetch;
}

export interface OpenRouterLiveTranscriptionOptions extends OpenRouterAudioOptions {
  /** Speech to Text's OpenRouter model. */
  model: string;
  /** The pause that ends a turn, and how long an open turn may go without audio. */
  silenceDurationMs: number;
  transcriptionTimeoutMs?: number;
  drainTimeoutMs?: number;
}

interface PendingTurn {
  reason: LiveTurnEndReason;
  committedAt: number;
  /** Set when the transcription request settles; "" when it failed or heard nothing. */
  text?: string;
}

/** OpenRouter's error message from a JSON error body; never the request. */
async function errorMessage(response: Response): Promise<string> {
  try {
    const body = (await response.json()) as { error?: { message?: unknown } };
    const message = body.error?.message;
    if (typeof message === "string" && message) return `HTTP ${response.status}: ${message}`;
  } catch {
    // Not JSON.
  }
  return `HTTP ${response.status}`;
}

/**
 * The listening half: turn detection on this server, one OpenRouter transcription per turn.
 * Turns are handed over in the order they ended, whichever transcription finishes first.
 */
export class OpenRouterLiveTranscription implements LiveTranscription {
  private events: LiveTranscriptionEvents | undefined;
  private apiKey = "";
  private closing = false;
  private readonly baseUrl: string;
  private readonly fetchFn: typeof globalThis.fetch;
  private readonly segmenter: EnergyVoiceSegmenter;
  private lastAudioAt = 0;
  private stallTimer: ReturnType<typeof setTimeout> | undefined;
  /** Turns cut and not yet handed over, in the order they ended. */
  private readonly pending: PendingTurn[] = [];
  private readonly requests = new Set<AbortController>();
  private drainWait: (() => void) | undefined;

  constructor(private readonly options: OpenRouterLiveTranscriptionOptions) {
    this.baseUrl = (options.baseUrl ?? OPENROUTER_API_BASE).replace(/\/+$/, "");
    this.fetchFn = options.fetchFn ?? globalThis.fetch;
    this.segmenter = new EnergyVoiceSegmenter(
      {
        silenceDurationMs: options.silenceDurationMs,
        maxUtteranceMs: MAX_UTTERANCE_MS,
      },
      {
        speechStarted: () => {
          this.armStallTimer(options.silenceDurationMs);
          this.events?.speechStarted();
        },
        utterance: (pcm, end) => this.queueTurn(pcm, end),
      },
    );
  }

  /** Nothing to connect: a call starts once the server has an OpenRouter credential. */
  async start(events: LiveTranscriptionEvents): Promise<void> {
    const key = (await this.options.resolveApiKey())?.trim();
    if (!key) throw new SttSessionCreateError({ category: "auth" });
    this.apiKey = key;
    this.events = events;
  }

  feedAudio(pcm: Buffer): void {
    if (this.closing || !this.events || pcm.length === 0) return;
    this.lastAudioAt = Date.now();
    this.segmenter.feedAudio(pcm);
  }

  async stop(): Promise<void> {
    if (this.closing) return;
    this.closing = true;
    this.clearStallTimer();
    // End can arrive mid-sentence: what the caller was saying still goes to the agent.
    if (this.segmenter.hasOpenUtterance) this.segmenter.cut("call_stop");
    if (this.pending.length > 0) {
      await new Promise<void>((resolve) => {
        const timer = setTimeout(() => {
          log.warn("openrouter_live_voice.drain_timeout", { pendingTurns: this.pending.length });
          resolve();
        }, this.options.drainTimeoutMs ?? DRAIN_TIMEOUT_MS);
        this.drainWait = () => {
          clearTimeout(timer);
          resolve();
        };
      });
      this.drainWait = undefined;
    }
    for (const request of this.requests) request.abort();
    this.requests.clear();
    this.events = undefined;
  }

  // ─── Turn detection ───

  /** Close the detector's turn and send it for transcription. */
  private queueTurn(pcm: Buffer, end: VoiceUtteranceEnd): void {
    this.clearStallTimer();
    const reason: LiveTurnEndReason = end === "pause" ? "server_vad" : end;
    const turn: PendingTurn = { reason, committedAt: Date.now() };
    this.pending.push(turn);
    void this.transcribe(pcm).then((text) => {
      turn.text = text;
      this.deliver();
    });
  }

  /** Hand over settled turns from the front, so they reach the agent in the order spoken. */
  private deliver(): void {
    while (this.pending[0]?.text !== undefined) {
      const turn = this.pending.shift() as PendingTurn;
      this.events?.turn({
        text: turn.text ?? "",
        reason: turn.reason,
        finalMs: Date.now() - turn.committedAt,
      });
    }
    if (this.pending.length === 0) this.drainWait?.();
  }

  /**
   * Mute or hold stops the phone's audio mid-utterance; without frames the pause is never
   * counted. Cut the utterance once no audio has arrived for the same pause.
   */
  private armStallTimer(delayMs: number): void {
    this.stallTimer = setTimeout(() => {
      this.stallTimer = undefined;
      if (!this.segmenter.hasOpenUtterance || this.closing) return;
      const quietMs = Date.now() - this.lastAudioAt;
      if (quietMs < this.options.silenceDurationMs) {
        this.armStallTimer(this.options.silenceDurationMs - quietMs);
        return;
      }
      this.segmenter.cut("audio_stalled");
    }, delayMs);
  }

  private clearStallTimer(): void {
    if (this.stallTimer) clearTimeout(this.stallTimer);
    this.stallTimer = undefined;
  }

  // ─── OpenRouter ───

  /** The utterance's text, or "" when the request failed. Never throws. */
  private async transcribe(pcm: Buffer): Promise<string> {
    const request = new AbortController();
    this.requests.add(request);
    const startedAt = Date.now();
    const audioMs = Math.round(pcm.length / ((INPUT_SAMPLE_RATE * 2) / 1_000));
    try {
      const response = await this.fetchFn(`${this.baseUrl}/audio/transcriptions`, {
        method: "POST",
        headers: { Authorization: `Bearer ${this.apiKey}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          model: this.options.model,
          input_audio: { data: pcm16kToWav(pcm).toString("base64"), format: "wav" },
        }),
        signal: AbortSignal.any([
          request.signal,
          AbortSignal.timeout(this.options.transcriptionTimeoutMs ?? TRANSCRIPTION_TIMEOUT_MS),
        ]),
      });
      if (!response.ok) {
        log.warn("openrouter_live_voice.transcription_failed", {
          error: await errorMessage(response),
          audioMs,
        });
        return "";
      }
      const body = (await response.json()) as { text?: unknown };
      const text = typeof body.text === "string" ? body.text.trim() : "";
      // Durations only, never the words.
      log.info("openrouter_live_voice.transcribed", {
        audioMs,
        requestMs: Date.now() - startedAt,
        empty: text === "",
      });
      return text;
    } catch (error) {
      if (!request.signal.aborted) {
        log.warn("openrouter_live_voice.transcription_failed", {
          error: error instanceof Error ? error.message : String(error),
          audioMs,
        });
      }
      return "";
    } finally {
      this.requests.delete(request);
    }
  }
}

/**
 * The speaking half: one OpenRouter speech request per sentence, its PCM passed on as it
 * streams in.
 */
export interface OpenRouterLiveVoiceTtsOptions extends OpenRouterAudioOptions {
  /** Read Aloud's OpenRouter model and voice. */
  model: string;
  voice?: string;
}

export class OpenRouterLiveVoiceTts implements LiveVoiceTtsPort {
  private readonly baseUrl: string;
  private readonly fetchFn: typeof globalThis.fetch;

  constructor(private readonly options: OpenRouterLiveVoiceTtsOptions) {
    this.baseUrl = (options.baseUrl ?? OPENROUTER_API_BASE).replace(/\/+$/, "");
    this.fetchFn = options.fetchFn ?? globalThis.fetch;
  }

  async *speak(text: string, signal: AbortSignal): AsyncIterable<Buffer> {
    const key = (await this.options.resolveApiKey())?.trim();
    if (!key) throw new Error("No OpenRouter credential");
    const response = await this.fetchFn(`${this.baseUrl}/audio/speech`, {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        model: this.options.model,
        ...(this.options.voice ? { voice: this.options.voice } : {}),
        input: text,
        response_format: "pcm",
      }),
      signal,
    });
    if (!response.ok) throw new Error(`OpenRouter speech failed: ${await errorMessage(response)}`);
    if (!response.body) return;
    // Network chunks can split a sample; hold the odd byte for the next one.
    let odd: Buffer | undefined;
    for await (const chunk of response.body) {
      let bytes = Buffer.from(chunk);
      if (odd) bytes = Buffer.concat([odd, bytes]);
      const even = bytes.length - (bytes.length % 2);
      odd = even < bytes.length ? bytes.subarray(even) : undefined;
      if (even > 0) yield bytes.subarray(0, even);
    }
  }
}
