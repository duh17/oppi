import { describe, expect, it } from "vitest";

import { parseAudioTag } from "../src/live-streams/flv-audio.js";

/** FLV audio tag bodies as ffmpeg 9.0.2's FLV muxer writes them, cut after their first bytes. */
const tags = {
  /** `-c:a aac`: AAC-LC, 22.05 kHz mono. */
  aacConfig: "af001388",
  aacFrame: "af0121104e",
  /** `-c:a aac_at -profile:a 4`: HE-AAC, signalled after the AAC-LC config (sync extension). */
  heAacConfig: "af00139056e5a0",
  /** `-c:a aac_at -profile:a 28`: HE-AAC v2. */
  heAacV2Config: "af00138856e5a54880",
  /** `-c:a libopus`: Enhanced RTMP, sound format 9, FourCC `Opus`. */
  opusConfig: "904f707573" + "4f70757348656164",
  /** `-c:a libmp3lame`: sound format 2. */
  mp3: "2efffb50c4",
};

function parse(hex: string) {
  return parseAudioTag(Buffer.from(hex, "hex"));
}

describe("FLV audio tags", () => {
  it("carries AAC-LC and HE-AAC configurations and raw frames as they came", () => {
    expect(parse(tags.aacConfig)).toEqual({
      kind: "config",
      codec: "aac",
      record: Buffer.from("1388", "hex"),
    });
    expect(parse(tags.aacFrame)).toEqual({
      kind: "frame",
      codec: "aac",
      data: Buffer.from("21104e", "hex"),
    });
    expect(parse(tags.heAacConfig)).toMatchObject({ kind: "config" });
    expect(parse(tags.heAacV2Config)).toMatchObject({ kind: "config" });
    // HE-AAC signalled explicitly: object type 5 (SBR) and 29 (PS).
    expect(parse("af002b8a08")).toMatchObject({ kind: "config" });
    expect(parse("af00eb0a08")).toMatchObject({ kind: "config" });
  });

  it("reads AAC in an Enhanced RTMP mp4a tag as a legacy one", () => {
    expect(parse("90" + "6d703461" + "1388")).toEqual({
      kind: "config",
      codec: "aac",
      record: Buffer.from("1388", "hex"),
    });
    expect(parse("91" + "6d703461" + "2110")).toEqual({
      kind: "frame",
      codec: "aac",
      data: Buffer.from("2110", "hex"),
    });
  });

  it("refuses audio it does not carry, with a reason that names it", () => {
    expect(parse(tags.opusConfig)).toEqual({ kind: "unsupported", detail: 'audio codec "Opus"' });
    expect(parse(tags.mp3)).toEqual({ kind: "unsupported", detail: "MP3 audio" });
    // AAC Main (object type 1) and AAC-ELD (39, behind the escape of 31).
    expect(parse("af000a10")).toEqual({ kind: "unsupported", detail: "AAC object type 1" });
    expect(parse("af00f8e0")).toEqual({ kind: "unsupported", detail: "AAC object type 39" });
    expect(parse("af0013")).toEqual({ kind: "unsupported", detail: "truncated AAC configuration" });
    expect(parse("95" + "4f707573")).toEqual({
      kind: "unsupported",
      detail: "Enhanced RTMP audio packet type 5",
    });
  });

  it("passes over an AAC sequence end", () => {
    expect(parse("af02")).toEqual({ kind: "none" });
    expect(parse("92" + "6d703461")).toEqual({ kind: "none" });
  });
});
