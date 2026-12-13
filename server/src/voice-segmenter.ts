/**
 * Energy-based utterance detection over 16-bit mono PCM, and the WAV wrapper for one
 * detected utterance.
 *
 * Speech this long, without a silent frame, opens an utterance; shorter clicks and
 * coughs do not. A running noise floor follows the room between utterances, so a quiet
 * room and a noisy one use the same thresholds. Both Live Voice's OpenRouter cascade and
 * OpenAI-compatible dictation cut audio with this detector; only their pause lengths
 * differ.
 */

/** The phone sends 16-bit mono PCM at this rate. */
export const VOICE_SAMPLE_RATE = 16_000;
const DEFAULT_FRAME_MS = 20;
/** Speech this long without a silent frame opens an utterance. */
const DEFAULT_MIN_SPEECH_MS = 200;
/** Minimum speech in pre-roll before `cut(..., { includePendingSpeech: true })` flushes it. */
const MIN_PENDING_SPEECH_MS = 80;
/** Audio kept from before the utterance opened, so its first syllable is not clipped. */
const DEFAULT_PRE_ROLL_MS = 400;
/** Silence kept at the end of an upload; the rest of the closing pause is not sent. */
const DEFAULT_TRAILING_SILENCE_MS = 300;
/**
 * An utterance this long is cut and sent even mid-speech: uploads stay bounded
 * (OpenAI-compatible hosts and OpenRouter's upstreams time out after 60 s), and
 * steady noise that reads as speech cannot hold an utterance open forever.
 */
export const MAX_UTTERANCE_MS = 30_000;
/**
 * At `maxUtteranceMs` the cut moves back to the quietest frame this close to the end, so
 * a long stretch of speech splits between words instead of mid-word. The audio after it
 * stays open as the next utterance.
 */
const MAX_DURATION_CUT_SEARCH_MS = 1_500;
/** A frame is speech when it is this far above the noise floor... */
const SPEECH_OVER_FLOOR_DB = 12;
/** ...and at least this loud. The phone's voice processing leaves silence far below it. */
const MIN_SPEECH_DBFS = -50;
const INITIAL_FLOOR_DBFS = -70;
const MIN_FLOOR_DBFS = -90;

/** Why an utterance closed. `pause` and `max_duration` come from the audio; the rest from outside. */
export type VoiceUtteranceEnd = "pause" | "max_duration" | "call_stop" | "audio_stalled";

export interface VoiceSegmenterEvents {
  /** Sustained speech opened an utterance; not called again until it closes. */
  speechStarted(): void;
  /** A closed utterance's audio, with the closing pause trimmed. */
  utterance(pcm: Buffer, end: VoiceUtteranceEnd): void;
}

export interface VoiceSegmenterOptions {
  /** Pause that closes an utterance. */
  silenceDurationMs: number;
  frameMs?: number;
  minSpeechMs?: number;
  preRollMs?: number;
  trailingSilenceMs?: number;
  maxUtteranceMs?: number;
}

/** Root-mean-square level of one frame of 16-bit PCM, in dBFS. */
function frameDbfs(frame: Buffer): number {
  let sum = 0;
  const samples = frame.length / 2;
  for (let i = 0; i < samples; i++) {
    const sample = frame.readInt16LE(i * 2);
    sum += sample * sample;
  }
  const rms = Math.sqrt(sum / samples);
  return rms === 0 ? MIN_FLOOR_DBFS : Math.max(MIN_FLOOR_DBFS, 20 * Math.log10(rms / 32_768));
}

/**
 * Cuts PCM into frames and emits one utterance each time sustained speech is followed by
 * `silenceDurationMs` of quiet, or the utterance reaches `maxUtteranceMs`.
 */
export class EnergyVoiceSegmenter {
  private readonly frameMs: number;
  private readonly frameBytes: number;
  private readonly minSpeechMs: number;
  private readonly preRollFrames: number;
  private readonly trailingSilenceMs: number;
  private readonly maxUtteranceMs: number;
  /** Bytes fed that do not yet fill a frame. */
  private carry: Buffer = Buffer.alloc(0);
  private noiseFloorDb = INITIAL_FLOOR_DBFS;
  /** Recent frames while no utterance is open: the pre-roll, ending in any short speech. */
  private preRoll: Array<{ frame: Buffer; speech: boolean }> = [];
  private preRollSpeechFrames = 0;
  private speechRunMs = 0;
  /** The open utterance's frames; undefined between utterances. */
  private utterance: Buffer[] | undefined;
  /** Level of each frame in `utterance`, in dBFS. */
  private utteranceDb: number[] = [];
  private utteranceMs = 0;
  private silenceMs = 0;

  constructor(
    private readonly options: VoiceSegmenterOptions,
    private readonly events: VoiceSegmenterEvents,
  ) {
    this.frameMs = options.frameMs ?? DEFAULT_FRAME_MS;
    this.frameBytes = (VOICE_SAMPLE_RATE * 2 * this.frameMs) / 1_000;
    this.minSpeechMs = options.minSpeechMs ?? DEFAULT_MIN_SPEECH_MS;
    this.preRollFrames = (options.preRollMs ?? DEFAULT_PRE_ROLL_MS) / this.frameMs;
    this.trailingSilenceMs = options.trailingSilenceMs ?? DEFAULT_TRAILING_SILENCE_MS;
    this.maxUtteranceMs = options.maxUtteranceMs ?? MAX_UTTERANCE_MS;
  }

  /** True while an utterance is open. */
  get hasOpenUtterance(): boolean {
    return this.utterance !== undefined;
  }

  feedAudio(pcm: Buffer): void {
    if (pcm.length === 0) return;
    let bytes = this.carry.length > 0 ? Buffer.concat([this.carry, pcm]) : pcm;
    while (bytes.length >= this.frameBytes) {
      // A copy: the phone's frame buffer is not ours to keep.
      this.handleFrame(Buffer.from(bytes.subarray(0, this.frameBytes)));
      bytes = bytes.subarray(this.frameBytes);
    }
    this.carry = Buffer.from(bytes);
  }

  /**
   * Close the open utterance now (end of audio, mute, hold). When `includePendingSpeech`
   * is true and no utterance is open, also flushes `preRoll` if it holds at least
   * `MIN_PENDING_SPEECH_MS` of speech frames (ignoring brief clicks/taps and pure silence).
   */
  cut(
    end: Extract<VoiceUtteranceEnd, "call_stop" | "audio_stalled">,
    options?: { includePendingSpeech?: boolean },
  ): void {
    if (this.utterance) {
      this.close(end);
      return;
    }
    if (
      options?.includePendingSpeech &&
      this.preRollSpeechFrames * this.frameMs >= MIN_PENDING_SPEECH_MS
    ) {
      const audio = Buffer.concat(this.preRoll.map((entry) => entry.frame));
      this.preRoll = [];
      this.preRollSpeechFrames = 0;
      this.speechRunMs = 0;
      this.events.utterance(audio, end);
    }
  }

  private handleFrame(frame: Buffer): void {
    const db = frameDbfs(frame);
    const speech = db >= Math.max(MIN_SPEECH_DBFS, this.noiseFloorDb + SPEECH_OVER_FLOOR_DB);
    if (this.utterance) {
      this.utterance.push(frame);
      this.utteranceDb.push(db);
      this.utteranceMs += this.frameMs;
      this.silenceMs = speech ? 0 : this.silenceMs + this.frameMs;
      if (this.silenceMs >= this.options.silenceDurationMs) this.close("pause");
      else if (this.utteranceMs >= this.maxUtteranceMs) this.splitAtQuietestFrame();
      return;
    }
    if (!speech) {
      // Follows the room: down quickly, up slowly, and only between utterances.
      const rate = db < this.noiseFloorDb ? 0.3 : 0.05;
      this.noiseFloorDb += (db - this.noiseFloorDb) * rate;
    }
    this.preRoll.push({ frame, speech });
    if (speech) this.preRollSpeechFrames += 1;
    if (this.preRoll.length > this.preRollFrames) {
      if (this.preRoll.shift()?.speech) this.preRollSpeechFrames -= 1;
    }
    this.speechRunMs = speech ? this.speechRunMs + this.frameMs : 0;
    if (this.speechRunMs >= this.minSpeechMs) this.open();
  }

  private open(): void {
    this.utterance = this.preRoll.map((entry) => entry.frame);
    // Pre-roll levels are not kept; the max-duration search only looks at the newest frames.
    this.utteranceDb = this.utterance.map(() => Number.POSITIVE_INFINITY);
    this.utteranceMs = this.utterance.length * this.frameMs;
    this.preRoll = [];
    this.preRollSpeechFrames = 0;
    this.speechRunMs = 0;
    this.silenceMs = 0;
    this.events.speechStarted();
  }

  /**
   * Speech ran `maxUtteranceMs` without a pause: send it up to the quietest recent frame,
   * and keep the rest open as the start of the next utterance.
   */
  private splitAtQuietestFrame(): void {
    const frames = this.utterance;
    if (!frames) return;
    const searchFrames = Math.max(1, Math.floor(MAX_DURATION_CUT_SEARCH_MS / this.frameMs));
    const from = Math.max(0, frames.length - searchFrames);
    let cut = frames.length - 1;
    let quietest = Number.POSITIVE_INFINITY;
    for (let index = frames.length - 1; index >= from; index--) {
      const db = this.utteranceDb[index] ?? Number.POSITIVE_INFINITY;
      if (db < quietest) {
        quietest = db;
        cut = index;
      }
    }
    const sent = frames.slice(0, cut + 1);
    const kept = frames.slice(cut + 1);
    const keptMs = kept.length * this.frameMs;
    // `silenceMs` counts the quiet frames at the end: when they cover the whole tail, the
    // speaker stopped at the cut and nothing open is left to transcribe. An empty tail
    // after a speech frame means the speaker is mid-word: keep listening.
    const keptSpeech = kept.length === 0 ? this.silenceMs === 0 : this.silenceMs < keptMs;
    this.events.utterance(Buffer.concat(sent), "max_duration");
    if (!keptSpeech) {
      this.utterance = undefined;
      this.utteranceDb = [];
      this.utteranceMs = 0;
      this.silenceMs = 0;
      return;
    }
    this.utterance = kept;
    this.utteranceDb = this.utteranceDb.slice(cut + 1);
    this.utteranceMs = keptMs;
    // The tail opens the next utterance, so listeners see its start like any other.
    this.events.speechStarted();
  }

  private close(end: VoiceUtteranceEnd): void {
    const frames = this.utterance;
    if (!frames) return;
    this.utterance = undefined;
    this.utteranceDb = [];
    // Most of the closing pause is silence the recognizer does not need.
    const trailingFrames = Math.min(
      frames.length,
      Math.max(0, Math.floor((this.silenceMs - this.trailingSilenceMs) / this.frameMs)),
    );
    const audio = Buffer.concat(frames.slice(0, frames.length - trailingFrames));
    this.utteranceMs = 0;
    this.silenceMs = 0;
    this.events.utterance(audio, end);
  }
}

/** 16 kHz 16-bit mono PCM as a WAV file. */
export function pcm16kToWav(pcm: Buffer): Buffer {
  const header = Buffer.alloc(44);
  header.write("RIFF", 0, "ascii");
  header.writeUInt32LE(36 + pcm.length, 4);
  header.write("WAVE", 8, "ascii");
  header.write("fmt ", 12, "ascii");
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20); // PCM
  header.writeUInt16LE(1, 22); // mono
  header.writeUInt32LE(VOICE_SAMPLE_RATE, 24);
  header.writeUInt32LE(VOICE_SAMPLE_RATE * 2, 28);
  header.writeUInt16LE(2, 32);
  header.writeUInt16LE(16, 34);
  header.write("data", 36, "ascii");
  header.writeUInt32LE(pcm.length, 40);
  return Buffer.concat([header, pcm]);
}
