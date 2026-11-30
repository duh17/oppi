import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

import { FlvStreamReader } from "../src/live-streams/flv-stream.js";
import {
  flvAudioConfigTag,
  flvAudioFrameTag,
  flvConfigTag,
  flvFrameTag,
  flvHeader,
} from "../src/live-streams/flv-writer.js";
import type { PublishSink } from "../src/live-streams/relay.js";
import type { LiveStreamCodec } from "../src/types.js";

type Tag =
  | { kind: "config"; codec: LiveStreamCodec; record: string }
  | {
      kind: "frame";
      codec: LiveStreamCodec;
      keyframe: boolean;
      dts: number;
      cts: number;
      data: string;
    }
  | { kind: "audioConfig"; record: string }
  | { kind: "audio"; dts: number; data: string };

/** Reads FLV bytes back as the publish path does, fed in `step`-byte chunks. */
function readBack(bytes: Buffer, step = bytes.length): Tag[] {
  const tags: Tag[] = [];
  const sink: PublishSink = {
    name: "read",
    config: (codec, record) => tags.push({ kind: "config", codec, record: record.toString("hex") }),
    frame: (codec, keyframe, dts, cts, data) =>
      tags.push({ kind: "frame", codec, keyframe, dts, cts, data: data.toString("hex") }),
    audioConfig: (_codec, record) =>
      tags.push({ kind: "audioConfig", record: record.toString("hex") }),
    audioFrame: (_codec, dts, data) =>
      tags.push({ kind: "audio", dts, data: data.toString("hex") }),
    audioRefused: (detail) => {
      throw new Error(detail);
    },
    end: () => {},
  };
  const reader = new FlvStreamReader(sink);
  for (let offset = 0; offset < bytes.length; offset += step) {
    const invalid = reader.write(bytes.subarray(offset, offset + step));
    if (invalid) throw new Error(invalid);
  }
  return tags;
}

function write(tags: readonly Tag[]): Buffer {
  const pieces = [flvHeader(tags.some((tag) => tag.kind === "audioConfig"))];
  for (const tag of tags) {
    switch (tag.kind) {
      case "config":
        pieces.push(...flvConfigTag(tag.codec, Buffer.from(tag.record, "hex")));
        break;
      case "frame":
        pieces.push(
          ...flvFrameTag(tag.codec, tag.keyframe, tag.dts, tag.cts, Buffer.from(tag.data, "hex")),
        );
        break;
      case "audioConfig":
        pieces.push(...flvAudioConfigTag(Buffer.from(tag.record, "hex")));
        break;
      case "audio":
        pieces.push(...flvAudioFrameTag(tag.dts, Buffer.from(tag.data, "hex")));
        break;
    }
  }
  return Buffer.concat(pieces);
}

describe("FLV writer", () => {
  for (const codec of ["h264", "hevc"] as const) {
    it(`writes ${codec} with AAC that reads back tag for tag, split anywhere`, () => {
      const tags: Tag[] = [
        { kind: "config", codec, record: "01640028ffe1" },
        { kind: "audioConfig", record: "1210" },
        { kind: "frame", codec, keyframe: true, dts: 0, cts: 0, data: "0000000265888040" },
        { kind: "audio", dts: 0, data: "211b4c" },
        { kind: "audio", dts: 23, data: "2119" },
        { kind: "frame", codec, keyframe: false, dts: 33, cts: 66, data: "000000024188" },
        // A composition offset below zero, and a clock past 24 bits (its extended byte).
        { kind: "frame", codec, keyframe: false, dts: 0x1234_5678, cts: -33, data: "0000000141" },
        { kind: "audio", dts: 0x1234_5690, data: "21" },
        { kind: "frame", codec, keyframe: true, dts: 0xffff_fff0, cts: 0, data: "0000000265" },
      ];
      const bytes = write(tags);
      expect(readBack(bytes)).toEqual(tags);
      expect(readBack(bytes, 7)).toEqual(tags);
    });
  }

  it("rewrites an ffmpeg FLV publish to the same video and audio", () => {
    const original = readBack(
      readFileSync(join(import.meta.dirname, "fixtures", "live-streams", "ffmpeg-h264-aac.flv")),
    );
    expect(original.filter((tag) => tag.kind === "frame").length).toBeGreaterThan(5);
    expect(original.filter((tag) => tag.kind === "audio").length).toBeGreaterThan(5);
    expect(readBack(write(original))).toEqual(original);
  });
});
