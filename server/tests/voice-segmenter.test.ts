import { describe, expect, it } from "vitest";
import { EnergyVoiceSegmenter, type VoiceUtteranceEnd } from "../src/voice-segmenter.js";

/** `ms` of 16 kHz mono PCM: a loud tone (speech) or digital silence. */
function pcm(ms: number, amplitude = 0): Buffer {
  const samples = (16_000 * ms) / 1_000;
  const out = Buffer.alloc(samples * 2);
  for (let i = 0; i < samples; i++) {
    out.writeInt16LE(Math.round(amplitude * Math.sin((2 * Math.PI * 220 * i) / 16_000)), i * 2);
  }
  return out;
}

const speech = (ms: number) => pcm(ms, 8_000);
const silence = (ms: number) => pcm(ms);

describe("EnergyVoiceSegmenter", () => {
  it("flushes short <200 ms speech on cut when includePendingSpeech is set", () => {
    const utterances: Array<{ pcm: Buffer; end: VoiceUtteranceEnd }> = [];
    let speechStarts = 0;
    const segmenter = new EnergyVoiceSegmenter(
      { silenceDurationMs: 800 },
      {
        speechStarted: () => {
          speechStarts += 1;
        },
        utterance: (audio, end) => utterances.push({ pcm: audio, end }),
      },
    );

    segmenter.feedAudio(Buffer.concat([silence(60), speech(120)]));
    expect(segmenter.hasOpenUtterance).toBe(false);
    expect(speechStarts).toBe(0);
    expect(utterances).toHaveLength(0);

    segmenter.cut("call_stop", { includePendingSpeech: true });
    expect(utterances).toHaveLength(1);
    expect(utterances[0]?.end).toBe("call_stop");
    expect(utterances[0]?.pcm.length).toBe((60 + 120) * 32);

    // Calling cut again after flush is a no-op.
    segmenter.cut("call_stop", { includePendingSpeech: true });
    expect(utterances).toHaveLength(1);
  });

  it("still flushes short speech when a brief pause precedes stop inside the pre-roll window", () => {
    const utterances: Buffer[] = [];
    const segmenter = new EnergyVoiceSegmenter(
      { silenceDurationMs: 800 },
      {
        speechStarted: () => undefined,
        utterance: (audio) => utterances.push(audio),
      },
    );

    segmenter.feedAudio(Buffer.concat([speech(100), silence(160)]));
    expect(segmenter.hasOpenUtterance).toBe(false);
    expect(utterances).toHaveLength(0);

    segmenter.cut("call_stop", { includePendingSpeech: true });
    expect(utterances).toHaveLength(1);
    expect(utterances[0]?.length).toBe((100 + 160) * 32);
  });

  it("ignores a 40 ms click before cut while flushing 80 ms and 120 ms pending speech", () => {
    const run = (audio: Buffer): Buffer[] => {
      const utterances: Buffer[] = [];
      const segmenter = new EnergyVoiceSegmenter(
        { silenceDurationMs: 800 },
        {
          speechStarted: () => undefined,
          utterance: (chunk) => utterances.push(chunk),
        },
      );
      segmenter.feedAudio(audio);
      segmenter.cut("call_stop", { includePendingSpeech: true });
      return utterances;
    };

    // A 40 ms (2-frame) or 60 ms (3-frame) click right before Stop must not trigger an upload.
    expect(run(Buffer.concat([silence(100), speech(40)]))).toHaveLength(0);
    expect(run(Buffer.concat([silence(100), speech(60)]))).toHaveLength(0);

    // 80 ms (4 frames, minimum) and 120 ms (6 frames) flush cleanly.
    const atThreshold = run(Buffer.concat([silence(100), speech(80)]));
    expect(atThreshold).toHaveLength(1);
    expect(atThreshold[0]?.length).toBe((100 + 80) * 32);

    const shortWord = run(Buffer.concat([silence(100), speech(120)]));
    expect(shortWord).toHaveLength(1);
    expect(shortWord[0]?.length).toBe((100 + 120) * 32);
  });

  it("does not flush pure silence or speech that aged out of pre-roll", () => {
    const utterances: Buffer[] = [];
    const segmenter = new EnergyVoiceSegmenter(
      { silenceDurationMs: 800 },
      {
        speechStarted: () => undefined,
        utterance: (audio) => utterances.push(audio),
      },
    );

    segmenter.feedAudio(silence(600));
    segmenter.cut("call_stop", { includePendingSpeech: true });
    expect(utterances).toHaveLength(0);

    // Speech that would otherwise flush shifts out of the 400 ms pre-roll after 500 ms of silence.
    segmenter.feedAudio(Buffer.concat([speech(120), silence(500)]));
    segmenter.cut("call_stop", { includePendingSpeech: true });
    expect(utterances).toHaveLength(0);
  });

  it("leaves default cut() without includePendingSpeech ignoring sub-threshold speech", () => {
    const utterances: Buffer[] = [];
    const segmenter = new EnergyVoiceSegmenter(
      { silenceDurationMs: 800 },
      {
        speechStarted: () => undefined,
        utterance: (audio) => utterances.push(audio),
      },
    );

    segmenter.feedAudio(speech(120));
    segmenter.cut("call_stop");
    expect(utterances).toHaveLength(0);
  });

  it("cuts a long run of speech at its quietest recent frame and keeps the rest open", () => {
    const utterances: Array<{ pcm: Buffer; end: VoiceUtteranceEnd }> = [];
    let speechStarts = 0;
    const segmenter = new EnergyVoiceSegmenter(
      { silenceDurationMs: 800, maxUtteranceMs: 2_000 },
      {
        speechStarted: () => {
          speechStarts += 1;
        },
        utterance: (audio, end) => utterances.push({ pcm: audio, end }),
      },
    );
    // 1.5 s of speech, a quieter 100 ms dip between words, then speech past the 2 s cap.
    segmenter.feedAudio(Buffer.concat([speech(1_500), pcm(100, 300), speech(600)]));
    expect(utterances).toHaveLength(1);
    // The open tail starts a new utterance, so a live call re-arms its stall timer.
    expect(speechStarts).toBe(2);
    expect(utterances[0]?.end).toBe("max_duration");
    // The cut lands inside the dip, not at the 2 s mark.
    const sentMs = (utterances[0]?.pcm.length ?? 0) / 32;
    expect(sentMs).toBeGreaterThan(1_500);
    expect(sentMs).toBeLessThanOrEqual(1_600);
    // What followed the dip is still open and goes out with the next close.
    expect(segmenter.hasOpenUtterance).toBe(true);
    segmenter.cut("call_stop");
    expect(utterances).toHaveLength(2);
    expect((utterances[1]?.pcm.length ?? 0) / 32).toBeGreaterThanOrEqual(400);
  });

  it("sends no silence-only utterance when speech stops right at the cap", () => {
    const utterances: Array<{ pcm: Buffer; end: VoiceUtteranceEnd }> = [];
    const segmenter = new EnergyVoiceSegmenter(
      { silenceDurationMs: 800, maxUtteranceMs: 2_000 },
      {
        speechStarted: () => undefined,
        utterance: (audio, end) => utterances.push({ pcm: audio, end }),
      },
    );
    segmenter.feedAudio(Buffer.concat([speech(1_900), silence(1_500)]));
    expect(utterances.map((utterance) => utterance.end)).toEqual(["max_duration"]);
    expect(segmenter.hasOpenUtterance).toBe(false);
    segmenter.cut("call_stop");
    expect(utterances).toHaveLength(1);
  });
});
