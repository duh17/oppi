/**
 * FLV audio tag bodies as RTMP audio messages carry them (FLV spec 10.1 `AUDIODATA`, and
 * Enhanced RTMP v2 `ExAudioTagHeader`). The relay carries AAC only, the audio every RTMP
 * publisher sends by default (ffmpeg's `aac`, OBS, hardware encoders): its AudioSpecificConfig
 * (the sequence header) and raw AAC frames, as the tag holds them. Payloads are subarrays of the
 * message: nothing is copied here.
 *
 * AAC-LC and HE-AAC (v1 and v2, which are AAC-LC with SBR and PS) are carried; another AAC
 * object type (Main, LTP, LD, ELD), another FLV sound format (MP3, Speex, Nellymoser, G.711,
 * PCM), and Enhanced RTMP audio other than `mp4a` (Opus, FLAC, AC-3, multitrack) are refused
 * with a reason: the publish goes on with its video, and the relay drops that audio.
 */
import type { LiveStreamAudioCodec } from "../types.js";

export type AudioTag =
  | { kind: "config"; codec: LiveStreamAudioCodec; record: Buffer }
  | { kind: "frame"; codec: LiveStreamAudioCodec; data: Buffer }
  /** A tag that carries no sound: an AAC sequence end. */
  | { kind: "none" }
  | { kind: "unsupported"; detail: string };

const SOUND_AAC = 10;
const SOUND_EX_HEADER = 9;
const AAC_SEQUENCE_HEADER = 0;
const AAC_RAW = 1;

const EX_SEQUENCE_START = 0;
const EX_CODED_FRAMES = 1;
const EX_SEQUENCE_END = 2;

/** FLV sound formats by number, for a refusal's reason. */
const SOUND_FORMATS: Record<number, string> = {
  0: "PCM",
  1: "ADPCM",
  2: "MP3",
  3: "PCM",
  4: "Nellymoser",
  5: "Nellymoser",
  6: "Nellymoser",
  7: "G.711 A-law",
  8: "G.711 µ-law",
  11: "Speex",
  14: "MP3",
};

/** AAC-LC, and the HE-AAC object types layered on it: SBR (v1) and PS (v2). */
const CARRIED_OBJECT_TYPES = new Set([2, 5, 29]);

export function parseAudioTag(body: Buffer): AudioTag {
  if (body.length < 1) return { kind: "unsupported", detail: "empty audio tag" };
  const format = body.readUInt8(0) >> 4;
  if (format === SOUND_EX_HEADER) return parseEnhanced(body);
  if (format !== SOUND_AAC) {
    const name = SOUND_FORMATS[format];
    return { kind: "unsupported", detail: name ? `${name} audio` : `FLV sound format ${format}` };
  }
  if (body.length < 2) return { kind: "unsupported", detail: "truncated audio tag" };
  return aacPacket(body.readUInt8(1), body.subarray(2));
}

function parseEnhanced(body: Buffer): AudioTag {
  const packetType = body.readUInt8(0) & 0x0f;
  if (packetType !== EX_SEQUENCE_START && packetType !== EX_CODED_FRAMES) {
    return packetType === EX_SEQUENCE_END
      ? { kind: "none" }
      : { kind: "unsupported", detail: `Enhanced RTMP audio packet type ${packetType}` };
  }
  if (body.length < 5) return { kind: "unsupported", detail: "truncated audio tag" };
  const fourcc = body.toString("latin1", 1, 5);
  if (fourcc !== "mp4a") {
    return { kind: "unsupported", detail: `audio codec ${JSON.stringify(fourcc)}` };
  }
  // `mp4a` carries what a legacy AAC tag does, its packet types named apart.
  return aacPacket(
    packetType === EX_SEQUENCE_START ? AAC_SEQUENCE_HEADER : AAC_RAW,
    body.subarray(5),
  );
}

/** A legacy AAC packet type and the payload after it. */
function aacPacket(packetType: number, payload: Buffer): AudioTag {
  if (packetType === AAC_SEQUENCE_HEADER) {
    const objectType = audioObjectType(payload);
    if (objectType === undefined) {
      return { kind: "unsupported", detail: "truncated AAC configuration" };
    }
    if (!CARRIED_OBJECT_TYPES.has(objectType)) {
      return { kind: "unsupported", detail: `AAC object type ${objectType}` };
    }
    return { kind: "config", codec: "aac", record: payload };
  }
  if (packetType !== AAC_RAW) return { kind: "none" };
  return { kind: "frame", codec: "aac", data: payload };
}

/**
 * The audio object type an AudioSpecificConfig starts with (ISO 14496-3 1.6.2.1): 5 bits, or 6
 * more after an escape of 31. Undefined for a record too short to hold one and its sampling
 * frequency and channels (2 bytes).
 */
function audioObjectType(record: Buffer): number | undefined {
  if (record.length < 2) return undefined;
  const first = record.readUInt8(0) >> 3;
  if (first !== 31) return first;
  return 32 + (((record.readUInt8(0) & 0x07) << 3) | (record.readUInt8(1) >> 5));
}
