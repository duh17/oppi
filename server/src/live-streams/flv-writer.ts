/**
 * FLV out: the mirror of `flv-stream.ts`, for a local read of a stream (`oppi stream read`). A
 * read is the FLV header, the stream's configuration tags (video, then AAC audio when the publish
 * has it), the cached keyframe group, then live tags, each with the publisher's own decode
 * timestamp, so `ffmpeg -f flv -i -` takes it as it would a file.
 *
 * H.264 goes out as legacy AVC tags (codec id 7), which every FLV reader takes; HEVC as Enhanced
 * RTMP `hvc1` tags, which need a recent reader (ffmpeg 6.1 or later). `flv-video.ts` reads both.
 * AAC goes out as legacy AAC tags (sound format 10), its AudioSpecificConfig and raw frames as the
 * publisher sent them; `flv-audio.ts` reads them.
 *
 * A tag is three pieces, so the payload is never copied: its header (the 11-byte tag header and
 * the video or audio tag header), the payload as it came, and the 4-byte size that follows each
 * tag.
 */
import type { LiveStreamCodec } from "../types.js";

const TAG_HEADER_BYTES = 11;
const TAG_AUDIO = 8;
const TAG_VIDEO = 9;
const PREVIOUS_TAG_SIZE_BYTES = 4;

const FRAME_KEY = 1;
const FRAME_INTER = 2;
const LEGACY_AVC = 7;
const LEGACY_SEQUENCE_HEADER = 0;
const LEGACY_NALU = 1;
const EX_HEADER = 0x80;
const EX_SEQUENCE_START = 0;
const EX_CODED_FRAMES = 1;
const HEVC_FOURCC = Buffer.from("hvc1", "latin1");

/**
 * AAC, with the rate, size and channel bits FLV fixes for it (44 kHz, 16-bit, stereo): a reader
 * takes the real ones from the AudioSpecificConfig.
 */
const AAC_SOUND_HEADER = 0xaf;
const AAC_SEQUENCE_HEADER = 0;
const AAC_RAW = 1;

const FLAG_AUDIO = 0x04;
const FLAG_VIDEO = 0x01;

/**
 * The FLV header, and the zero size of the tag before the first. It says whether audio follows:
 * a reader such as ffmpeg sets its streams up from it, and drops a track it did not announce.
 */
export function flvHeader(audio: boolean): Buffer {
  return Buffer.from([
    0x46,
    0x4c,
    0x56,
    0x01,
    FLAG_VIDEO | (audio ? FLAG_AUDIO : 0),
    0x00,
    0x00,
    0x00,
    0x09,
    0x00,
    0x00,
    0x00,
    0x00,
  ]);
}

/** The configuration tag: the `avcC` or `hvcC` record as the publisher sent it, at time 0. */
export function flvConfigTag(codec: LiveStreamCodec, record: Buffer): Buffer[] {
  return videoTag(codec, true, true, 0, 0, record);
}

/** One access unit: `dts` in ms (the publisher's clock), `cts` the composition offset in ms. */
export function flvFrameTag(
  codec: LiveStreamCodec,
  keyframe: boolean,
  dts: number,
  cts: number,
  data: Buffer,
): Buffer[] {
  return videoTag(codec, false, keyframe, dts, cts, data);
}

/** The AAC configuration tag: the AudioSpecificConfig as the publisher sent it, at time 0. */
export function flvAudioConfigTag(record: Buffer): Buffer[] {
  return audioTag(true, 0, record);
}

/** One raw AAC frame at `dts` ms on the publisher's clock. */
export function flvAudioFrameTag(dts: number, data: Buffer): Buffer[] {
  return audioTag(false, dts, data);
}

/** The tag header and the trailing size, in one allocation with `extra` bytes between them. */
function tagBytes(type: number, extra: number, bodyBytes: number, dts: number): Buffer {
  const bytes = Buffer.allocUnsafe(TAG_HEADER_BYTES + extra + PREVIOUS_TAG_SIZE_BYTES);
  bytes[0] = type;
  bytes.writeUIntBE(bodyBytes, 1, 3);
  // 24 bits, then the 8 above them.
  bytes.writeUIntBE(dts & 0xffffff, 4, 3);
  bytes[7] = (dts >>> 24) & 0xff;
  bytes.writeUIntBE(0, 8, 3);
  bytes.writeUInt32BE(TAG_HEADER_BYTES + bodyBytes, TAG_HEADER_BYTES + extra);
  return bytes;
}

function audioTag(config: boolean, dts: number, payload: Buffer): Buffer[] {
  const bytes = tagBytes(TAG_AUDIO, 2, 2 + payload.length, dts);
  bytes[TAG_HEADER_BYTES] = AAC_SOUND_HEADER;
  bytes[TAG_HEADER_BYTES + 1] = config ? AAC_SEQUENCE_HEADER : AAC_RAW;
  const tail = TAG_HEADER_BYTES + 2;
  return [bytes.subarray(0, tail), payload, bytes.subarray(tail)];
}

function videoTag(
  codec: LiveStreamCodec,
  config: boolean,
  keyframe: boolean,
  dts: number,
  cts: number,
  payload: Buffer,
): Buffer[] {
  const frameType = keyframe ? FRAME_KEY : FRAME_INTER;
  // Legacy AVC: frame type and codec, packet type, cts. Enhanced: frame type and packet type,
  // FourCC, then cts for coded frames only.
  const videoHeaderBytes = codec === "h264" ? 5 : config ? 5 : 8;
  const bytes = tagBytes(TAG_VIDEO, videoHeaderBytes, videoHeaderBytes + payload.length, dts);
  const video = TAG_HEADER_BYTES;
  if (codec === "h264") {
    bytes[video] = (frameType << 4) | LEGACY_AVC;
    bytes[video + 1] = config ? LEGACY_SEQUENCE_HEADER : LEGACY_NALU;
    bytes.writeIntBE(config ? 0 : cts, video + 2, 3);
  } else {
    bytes[video] = EX_HEADER | (frameType << 4) | (config ? EX_SEQUENCE_START : EX_CODED_FRAMES);
    HEVC_FOURCC.copy(bytes, video + 1);
    if (!config) bytes.writeIntBE(cts, video + 5, 3);
  }
  const tail = TAG_HEADER_BYTES + videoHeaderBytes;
  return [bytes.subarray(0, tail), payload, bytes.subarray(tail)];
}
