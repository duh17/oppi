import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

import { FlvStreamReader } from "../src/live-streams/flv-stream.js";
import { FLV_HEADER, flvConfigTag, flvFrameTag } from "../src/live-streams/flv-writer.js";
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
    };

/** Reads FLV bytes back as the publish path does, fed in `step`-byte chunks. */
function readBack(bytes: Buffer, step = bytes.length): Tag[] {
  const tags: Tag[] = [];
  const sink: PublishSink = {
    name: "read",
    config: (codec, record) => tags.push({ kind: "config", codec, record: record.toString("hex") }),
    frame: (codec, keyframe, dts, cts, data) =>
      tags.push({ kind: "frame", codec, keyframe, dts, cts, data: data.toString("hex") }),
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
  const pieces = [FLV_HEADER];
  for (const tag of tags) {
    pieces.push(
      ...(tag.kind === "config"
        ? flvConfigTag(tag.codec, Buffer.from(tag.record, "hex"))
        : flvFrameTag(tag.codec, tag.keyframe, tag.dts, tag.cts, Buffer.from(tag.data, "hex"))),
    );
  }
  return Buffer.concat(pieces);
}

describe("FLV writer", () => {
  for (const codec of ["h264", "hevc"] as const) {
    it(`writes ${codec} that reads back tag for tag, split anywhere`, () => {
      const tags: Tag[] = [
        { kind: "config", codec, record: "01640028ffe1" },
        { kind: "frame", codec, keyframe: true, dts: 0, cts: 0, data: "0000000265888040" },
        { kind: "frame", codec, keyframe: false, dts: 33, cts: 66, data: "000000024188" },
        // A composition offset below zero, and a clock past 24 bits (its extended byte).
        { kind: "frame", codec, keyframe: false, dts: 0x1234_5678, cts: -33, data: "0000000141" },
        { kind: "frame", codec, keyframe: true, dts: 0xffff_fff0, cts: 0, data: "0000000265" },
      ];
      const bytes = write(tags);
      expect(readBack(bytes)).toEqual(tags);
      expect(readBack(bytes, 7)).toEqual(tags);
    });
  }

  it("rewrites an ffmpeg FLV publish to the same video", () => {
    const original = readBack(
      readFileSync(join(import.meta.dirname, "fixtures", "live-streams", "ffmpeg-h264-aac.flv")),
    );
    expect(original.filter((tag) => tag.kind === "frame").length).toBeGreaterThan(5);
    expect(readBack(write(original))).toEqual(original);
  });
});
