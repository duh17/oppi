/**
 * Dictation pipeline manager.
 *
 * Handles per-connection lifecycle: forwarding audio to the SttProvider,
 * relaying transcript updates to the client, and emitting dictation metrics.
 *
 * Final transcript correctness lives in the upstream streaming STT service
 * (Yuwp segment-commit). Oppi forwards streaming updates and the provider's
 * final text instead of re-running a second whole-audio batch pass.
 *
 * Audio preservation belongs in the upstream STT backend, not Oppi server.
 */

import {
  parseDictationContextualStrings,
  type DictationClientMessage,
  type DictationServerMessage,
} from "./dictation-types.js";
import { SttSessionCreateError, type SttProvider } from "./stt-provider.js";
import type { EventTags } from "./shared/telemetry/catalog.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import { AiSharingRequiredError, requireSharing, voiceRecipient } from "./shared/ai-sharing.js";
import { createLogger } from "./logger.js";
import type { AiSharing } from "./shared/types/protocol.js";

// ─── Constants ───

/** PCM audio format: 16-bit signed, 16kHz, mono. */
const SAMPLE_RATE = 16000;
const BITS_PER_SAMPLE = 16;
const NUM_CHANNELS = 1;
const BYTES_PER_SAMPLE = BITS_PER_SAMPLE / 8;

const log = createLogger({ base: { component: "dictation_manager" } });

// ─── Per-connection session state ───

interface DictationSession {
  /** Total PCM bytes received for this session. */
  totalBytes: number;
  /** High-res monotonic start time for latency measurement. */
  startHrMs: number;
  /** Time the first binary audio frame arrived, if any. */
  firstAudioHrMs?: number;
  /** Time the first visible transcript update arrived, if any. */
  firstResultHrMs?: number;
  /** Total PCM bytes received when the first visible transcript update arrived. */
  firstResultBytes?: number;
  /** Number of visible transcript updates forwarded before final. */
  resultUpdateCount: number;
  /** Set to true once dictation_stop is received. */
  stopping: boolean;
  /** Immutable vocabulary for this take. */
  contextualStrings?: string[];
  /** What the speaker's device allowed. */
  sharing?: AiSharing;
}

// ─── DictationManager ───

/** Callback for sending dictation responses through the transport layer. */
export type DictationSendFn = (msg: DictationServerMessage) => void;

export class DictationManager {
  private sttProvider: SttProvider;

  /** Server telemetry for the dictation pipeline, when configured. */
  private metrics: ServerTelemetry | null;

  /** Active dictation session state. */
  private session: DictationSession | null = null;

  /** Callback for sending messages to the client. Set by handleControlMessage. */
  private sendFn: DictationSendFn | null = null;

  /** Bumped on each dictation_start. Stale start() must not emit ready/fatal. */
  private startGeneration = 0;

  /** Serialize provider.start() and its stale-stop so they finish before a newer take starts. */
  private startChain: Promise<void> = Promise.resolve();

  constructor(
    sttProvider: SttProvider,
    metrics?: ServerTelemetry,
    /** Where this connection's audio goes (`voiceBackends[].target`). */
    private readonly target?: () => Promise<string | undefined>,
  ) {
    this.sttProvider = sttProvider;
    this.metrics = metrics ?? null;
  }

  // ─── Public API ───

  /** True from dictation_start until final/error is sent, or the take is canceled/disconnected. */
  isActive(): boolean {
    return this.session !== null;
  }

  /** Handle a parsed dictation control message from the transport layer. */
  handleControlMessage(msg: DictationClientMessage, send: DictationSendFn): void {
    this.sendFn = send;

    switch (msg.type) {
      case "dictation_start": {
        if (this.session) {
          this.send({
            type: "dictation_error",
            error: "Dictation already active",
            fatal: false,
          });
          return;
        }
        const parsed = parseDictationContextualStrings(msg.contextualStrings);
        if (!parsed.ok) {
          this.send({
            type: "dictation_error",
            error: parsed.error,
            fatal: false,
          });
          return;
        }
        this.session = {
          totalBytes: 0,
          startHrMs: performance.now(),
          resultUpdateCount: 0,
          stopping: false,
          ...(parsed.contextualStrings ? { contextualStrings: parsed.contextualStrings } : {}),
          ...(msg.sharing ? { sharing: msg.sharing } : {}),
        };
        this.startSession();
        break;
      }

      case "dictation_stop": {
        const session = this.session;
        if (!session) {
          this.send({
            type: "dictation_error",
            error: "No active dictation session",
            fatal: false,
          });
          return;
        }
        if (session.stopping) return;
        session.stopping = true;
        void this.finalizeSession(session);
        break;
      }

      case "dictation_cancel":
        if (!this.session || this.session.stopping) return;
        this.cancelSession();
        this.session = null;
        break;

      default:
        this.send({
          type: "dictation_error",
          error: `Unknown message type: ${(msg as { type: string }).type}`,
          fatal: false,
        });
    }
  }

  /** Handle an incoming binary audio frame. */
  handleAudioData(buf: Buffer): void {
    if (!this.session || this.session.stopping) return;

    if (buf.length > 0 && this.session.firstAudioHrMs === undefined) {
      this.session.firstAudioHrMs = performance.now();
      this.metrics?.record(
        "server.dictation_first_audio",
        { duration_ms: Math.round(this.session.firstAudioHrMs - this.session.startHrMs) },
        this.sttTags(),
      );
    }

    this.session.totalBytes += buf.length;
    this.sttProvider.feedAudio(buf);
  }

  /** Clean up on transport disconnect. */
  handleDisconnect(): void {
    if (this.session) {
      // Stop already owns provider shutdown once dictation_stop has been accepted.
      if (!this.session.stopping) {
        this.cancelSession();
      }
      this.session = null;
    }
    this.sendFn = null;
  }

  // ─── Private send ───

  /** Send a dictation message through the stored transport callback. */
  private send(msg: DictationServerMessage): void {
    this.sendFn?.(msg);
  }

  // ─── Session lifecycle ───

  private startSession(): void {
    // Start the STT provider (async — validates backend is reachable).
    // Only send dictation_ready after the session is confirmed.
    const generation = ++this.startGeneration;
    const run = this.startChain.then(
      () => this.startSttAndSignalReady(generation),
      () => this.startSttAndSignalReady(generation),
    );
    this.startChain = run.then(
      () => undefined,
      () => undefined,
    );
    void run;
  }

  private async startSttAndSignalReady(generation: number): Promise<void> {
    const session = this.session;
    // Superseded before start() — do not touch the provider; the owner will.
    if (!session || this.startGeneration !== generation || session.stopping) return;
    let startResult: { contextApplied: boolean };
    try {
      // Before the backend hears anything, this take's vocabulary included.
      if (session.sharing)
        requireSharing(session.sharing, voiceRecipient("dictation", await this.target?.()));
      startResult = await this.sttProvider.start(
        session.contextualStrings && session.contextualStrings.length > 0
          ? { contextualStrings: session.contextualStrings }
          : undefined,
      );
    } catch (err) {
      if (this.startGeneration !== generation || this.session !== session || session.stopping) {
        return;
      }
      const errorMsg = err instanceof Error ? err.message : String(err);
      log.error("dictation.stt_start.failed", { error: errorMsg });
      this.send({
        type: "dictation_error",
        // A create failure's message is already written for the user.
        error:
          err instanceof SttSessionCreateError || err instanceof AiSharingRequiredError
            ? errorMsg
            : `STT failed to start: ${errorMsg}`,
        fatal: true,
        ...(err instanceof AiSharingRequiredError
          ? { code: err.code, sharingRequired: err.required }
          : {}),
      });
      // Clear the session so the manager knows dictation is not active
      this.session = null;
      return;
    }

    // Stop/Cancel/disconnect during start() can race StreamingSttProvider installing
    // sessionId/timer after that earlier stop. Clean the just-started session once
    // before the next serialized start(); a newer take is queued, not started.
    if (this.startGeneration !== generation || this.session !== session || session.stopping) {
      await this.sttProvider.stop().catch(() => {});
      return;
    }

    // STT session is confirmed — now tell the client
    this.send({
      type: "dictation_ready",
      sttProvider: this.sttProvider.name,
      sttModel: this.sttProvider.model,
      contextApplied: startResult.contextApplied === true,
    });

    // Forward transcript updates to the client.
    // Keep this as a thin proxy for the upstream STT semantics so iOS can
    // render committed vs. active text like Yuwp without inferring splits.
    this.sttProvider.onToken((update) => {
      if (!this.session || this.session.stopping) return;
      this.session.resultUpdateCount += 1;

      if (this.session.firstResultHrMs === undefined) {
        this.session.firstResultHrMs = performance.now();
        this.session.firstResultBytes = this.session.totalBytes;
        const firstResultMs = Math.round(this.session.firstResultHrMs - this.session.startHrMs);
        const firstResultAudioMs = Math.round(
          (this.session.firstResultBytes / (SAMPLE_RATE * BYTES_PER_SAMPLE * NUM_CHANNELS)) * 1000,
        );
        this.metrics?.record(
          "server.dictation_first_result",
          { duration_ms: firstResultMs, audio_ms: firstResultAudioMs },
          this.sttTags(),
        );
        log.info("dictation.first_result", {
          latencyMs: firstResultMs,
          audioMs: firstResultAudioMs,
          textLength: update.text.length,
          resultUpdateCount: this.session.resultUpdateCount,
        });
      }

      this.send({
        type: "dictation_result",
        text: update.text,
        ...(update.snap ? { snap: true } : {}),
        ...(update.committedText !== undefined ? { committedText: update.committedText } : {}),
        ...(update.activeText !== undefined ? { activeText: update.activeText } : {}),
      });
    });
  }

  private cancelSession(): void {
    // dispose() drops buffered audio without a finalize upload; stop() transcribes.
    const cleanup = this.sttProvider.dispose?.() ?? this.sttProvider.stop();
    void Promise.resolve(cleanup).catch(() => {});
  }

  private async finalizeSession(session: DictationSession): Promise<void> {
    const finalizeT0 = performance.now();

    try {
      const sessionFields = {
        session_ms: Math.round(performance.now() - session.startHrMs),
        audio_duration_ms: Math.round(
          (session.totalBytes / (SAMPLE_RATE * BYTES_PER_SAMPLE * NUM_CHANNELS)) * 1000,
        ),
        result_updates: session.resultUpdateCount,
      };

      if (session.totalBytes === 0) {
        this.metrics?.record("server.dictation_finalize", sessionFields, {
          ...this.sttTags(),
          status: "ok",
          result: "no_audio",
        });
        await this.sttProvider.stop().catch(() => {});
        this.send({ type: "dictation_final", text: "" });
        return;
      }

      // Final STT — close audio stream, get final text
      const audioSeconds = session.totalBytes / (SAMPLE_RATE * BYTES_PER_SAMPLE * NUM_CHANNELS);
      let finalTranscript;
      let finalSttMs: number;
      const sttT0 = performance.now();
      try {
        finalTranscript = await this.sttProvider.stop();
        finalSttMs = Math.round(performance.now() - sttT0);
      } catch (err) {
        const errorMsg = err instanceof Error ? err.message : String(err);
        this.metrics?.record("server.dictation_finalize", this.withAudioRetries(sessionFields), {
          ...this.sttTags(),
          status: "error",
          error_kind: "stt",
        });
        this.send({
          type: "dictation_error",
          // A provider error's message is already written for the user.
          error: err instanceof SttSessionCreateError ? errorMsg : `STT failed: ${errorMsg}`,
          fatal: true,
        });
        return;
      }

      this.metrics?.record(
        "server.dictation_finalize",
        {
          ...this.withAudioRetries(sessionFields),
          stt_ms: finalSttMs,
          stt_audio_ratio: Math.round((finalSttMs / (audioSeconds * 1000)) * 100) / 100,
          finalize_ms: Math.round(performance.now() - finalizeT0),
        },
        finalTranscript.incomplete
          ? {
              ...this.sttTags(),
              status: "error",
              result: "transcribed",
              error_kind: finalTranscript.incomplete,
            }
          : { ...this.sttTags(), status: "ok", result: "transcribed" },
      );

      // An incomplete take keeps its best text; the flag lets the app say so.
      // Apps that predate the flag ignore it and keep the text as before.
      this.send({
        type: "dictation_final",
        text: finalTranscript.text,
        ...(finalTranscript.committedText !== undefined
          ? { committedText: finalTranscript.committedText }
          : {}),
        ...(finalTranscript.activeText !== undefined
          ? { activeText: finalTranscript.activeText }
          : {}),
        ...(finalTranscript.incomplete ? { incomplete: true } : {}),
      });
    } finally {
      // Keep isActive() true until the terminal frame has been handed to send().
      if (this.session === session) {
        this.session = null;
      }
    }
  }

  // ─── Metrics ───

  private withAudioRetries<T extends object>(fields: T): T & { audio_retries?: number } {
    const retries = this.sttProvider.audioRetries;
    return retries === undefined ? fields : { ...fields, audio_retries: retries };
  }

  private sttTags(): EventTags<"server.dictation_first_audio"> {
    return {
      stt_provider: `stt_${this.sttProvider.name.replace(/[^a-z0-9]+/gi, "_").toLowerCase()}`,
      stt_backend: this.sttProvider.name,
      stt_model: this.sttProvider.model,
    };
  }
}
