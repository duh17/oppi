/**
 * FLV video tag bodies as RTMP video messages carry them (FLV spec 10.1 `VIDEODATA`, and
 * Enhanced RTMP v1 `ExVideoTagHeader` for HEVC). The relay needs only three things from a tag:
 * a decoder configuration record (`avcC` / `hvcC`), a coded access unit (length-prefixed NAL
 * units, the record's length size) with its keyframe flag and composition offset, or nothing.
 * Payloads are subarrays of the message: nothing is copied here.
 *
 * Legacy tags: codec id 7 is AVC; 12 is the HEVC id some encoders used before Enhanced RTMP,
 * with the same layout. Enhanced tags name the codec by FourCC; `avc1` and `hvc1` are read, the
 * rest (`av01`, `vp09`) and Enhanced RTMP v2 multitrack are refused as unsupported.
 */
import type { LiveStreamCodec } from "../types.js";

export type VideoTag =
  | { kind: "config"; codec: LiveStreamCodec; record: Buffer }
  | {
      kind: "frame";
      codec: LiveStreamCodec;
      keyframe: boolean;
      /** Composition time offset in ms: presentation = decode timestamp + `cts`. */
      cts: number;
      data: Buffer;
    }
  /** A tag that carries no picture: end of sequence, a command frame, HDR metadata. */
  | { kind: "none" }
  | { kind: "unsupported"; detail: string };

const FRAME_KEY = 1;
const FRAME_GENERATED_KEY = 4;
const FRAME_COMMAND = 5;

const LEGACY_AVC = 7;
const LEGACY_HEVC = 12;
const LEGACY_SEQUENCE_HEADER = 0;
const LEGACY_NALU = 1;

const EX_HEADER = 0x80;
const EX_SEQUENCE_START = 0;
const EX_CODED_FRAMES = 1;
const EX_CODED_FRAMES_X = 3;

const FOURCC: Record<string, LiveStreamCodec> = { avc1: "h264", hvc1: "hevc" };

export function parseVideoTag(body: Buffer): VideoTag {
  if (body.length < 1) return { kind: "unsupported", detail: "empty video tag" };
  const first = body.readUInt8(0);
  if ((first & EX_HEADER) !== 0) return parseEnhanced(body, first);

  const frameType = first >> 4;
  const codecId = first & 0x0f;
  if (frameType === FRAME_COMMAND) return { kind: "none" };
  const codec = codecId === LEGACY_AVC ? "h264" : codecId === LEGACY_HEVC ? "hevc" : undefined;
  if (!codec) return { kind: "unsupported", detail: `FLV video codec id ${codecId}` };
  if (body.length < 5) return { kind: "unsupported", detail: "truncated video tag" };
  const packetType = body.readUInt8(1);
  if (packetType === LEGACY_SEQUENCE_HEADER) {
    return { kind: "config", codec, record: body.subarray(5) };
  }
  if (packetType !== LEGACY_NALU) return { kind: "none" };
  return {
    kind: "frame",
    codec,
    keyframe: isKeyframe(frameType),
    cts: body.readIntBE(2, 3),
    data: body.subarray(5),
  };
}

function parseEnhanced(body: Buffer, first: number): VideoTag {
  const frameType = (first >> 4) & 0x07;
  const packetType = first & 0x0f;
  if (frameType === FRAME_COMMAND) return { kind: "none" };
  if (body.length < 5) return { kind: "unsupported", detail: "truncated video tag" };
  const fourcc = body.toString("latin1", 1, 5);
  const codec = FOURCC[fourcc];
  if (!codec) return { kind: "unsupported", detail: `video codec ${JSON.stringify(fourcc)}` };
  switch (packetType) {
    case EX_SEQUENCE_START:
      return { kind: "config", codec, record: body.subarray(5) };
    case EX_CODED_FRAMES:
      if (body.length < 8) return { kind: "unsupported", detail: "truncated video tag" };
      return {
        kind: "frame",
        codec,
        keyframe: isKeyframe(frameType),
        cts: body.readIntBE(5, 3),
        data: body.subarray(8),
      };
    case EX_CODED_FRAMES_X:
      return {
        kind: "frame",
        codec,
        keyframe: isKeyframe(frameType),
        cts: 0,
        data: body.subarray(5),
      };
    default:
      // Sequence end, metadata, and the MPEG-TS sequence start carry no picture. Multitrack and
      // ModEx (Enhanced RTMP v2) would need parsing this relay does not do.
      return packetType <= 5
        ? { kind: "none" }
        : { kind: "unsupported", detail: `Enhanced RTMP packet type ${packetType}` };
  }
}

function isKeyframe(frameType: number): boolean {
  return frameType === FRAME_KEY || frameType === FRAME_GENERATED_KEY;
}
