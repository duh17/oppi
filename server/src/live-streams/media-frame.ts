/**
 * The binary frames of `WS /media/v1/streams/{name}`: a 24-byte header, then the payload.
 *
 * | Offset | Field |
 * | --- | --- |
 * | 0 | version u8 = 1 |
 * | 1 | flags u8: bit 0 keyframe, bit 1 configuration |
 * | 2 | header size u8 = 24; a reader skips to it, so a later version can grow the header |
 * | 3 | codec u8: 1 H.264, 2 HEVC; audio codecs take later numbers on the same header |
 * | 4 | sequence u32be: frames of this publish, counting from 0; a gap is a dropped frame |
 * | 8 | server time u64be: epoch ms when the relay received the frame |
 * | 16 | decode timestamp u32be: the publisher's ms clock |
 * | 20 | composition offset i32be: presentation = decode timestamp + offset |
 * | 24 | payload |
 *
 * A configuration frame carries the decoder configuration record as the publisher sent it
 * (`avcC` for H.264, `hvcC` for HEVC); every frame after it carries one access unit as NAL units
 * with that record's length prefix. Fixture: `protocol/live-streams.json`.
 */
import type { LiveStreamCodec } from "../types.js";

export const MEDIA_HEADER_BYTES = 24;
export const MEDIA_WIRE_VERSION = 1;
export const MEDIA_FLAG_KEYFRAME = 1 << 0;
export const MEDIA_FLAG_CONFIG = 1 << 1;

export const MEDIA_CODEC_ID: Readonly<Record<LiveStreamCodec, number>> = { h264: 1, hevc: 2 };

export interface MediaFrameHeader {
  codec: LiveStreamCodec;
  keyframe: boolean;
  config: boolean;
  sequence: number;
  serverTimeMs: number;
  dts: number;
  cts: number;
}

/** One frame: the header and a copy of `payload`, sent as is to every viewer. */
export function encodeMediaFrame(header: MediaFrameHeader, payload: Buffer): Buffer {
  const out = Buffer.allocUnsafe(MEDIA_HEADER_BYTES + payload.length);
  out[0] = MEDIA_WIRE_VERSION;
  out[1] = (header.keyframe ? MEDIA_FLAG_KEYFRAME : 0) | (header.config ? MEDIA_FLAG_CONFIG : 0);
  out[2] = MEDIA_HEADER_BYTES;
  out[3] = MEDIA_CODEC_ID[header.codec];
  out.writeUInt32BE(header.sequence >>> 0, 4);
  out.writeUInt32BE(Math.floor(header.serverTimeMs / 0x1_0000_0000), 8);
  out.writeUInt32BE(header.serverTimeMs >>> 0, 12);
  out.writeUInt32BE(header.dts >>> 0, 16);
  out.writeInt32BE(header.cts | 0, 20);
  payload.copy(out, MEDIA_HEADER_BYTES);
  return out;
}

/** The header of an encoded frame; for tests and the fixture. */
export function readMediaFrameHeader(frame: Buffer): MediaFrameHeader & { payloadOffset: number } {
  const codecId = frame[3];
  const codec = (Object.keys(MEDIA_CODEC_ID) as LiveStreamCodec[]).find(
    (name) => MEDIA_CODEC_ID[name] === codecId,
  );
  if (frame[0] !== MEDIA_WIRE_VERSION || !codec) throw new Error("Not a live stream media frame");
  return {
    codec,
    keyframe: ((frame[1] ?? 0) & MEDIA_FLAG_KEYFRAME) !== 0,
    config: ((frame[1] ?? 0) & MEDIA_FLAG_CONFIG) !== 0,
    sequence: frame.readUInt32BE(4),
    serverTimeMs: frame.readUInt32BE(8) * 0x1_0000_0000 + frame.readUInt32BE(12),
    dts: frame.readUInt32BE(16),
    cts: frame.readInt32BE(20),
    payloadOffset: frame[2] ?? MEDIA_HEADER_BYTES,
  };
}
