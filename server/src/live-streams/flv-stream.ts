/**
 * An FLV byte stream, as `ffmpeg … -f flv pipe:1` writes it, read into a relay publish: the way an
 * extension publishes video it makes without an RTMP connection or a publish key
 * (`LiveStreams.publish`). FLV 1.0 (Annex E): a header whose last field is its own size, then
 * tags, each followed by a 4-byte size of the tag. A video tag's body is what an RTMP video
 * message carries (`flv-video.ts`), and its timestamp is the decode timestamp in ms. An audio
 * tag's body is an RTMP audio message's (`flv-audio.ts`): AAC goes to the relay, other audio is
 * refused there and the video goes on. Script tags are skipped.
 *
 * Bytes arrive in chunks split anywhere. Whole tags are read in place from the chunk; only the
 * unfinished tail is copied, and joined with the next chunk once.
 */
import type { PublishSink } from "./relay.js";
import { parseAudioTag } from "./flv-audio.js";
import { parseVideoTag } from "./flv-video.js";

const SIGNATURE = Buffer.from("FLV", "latin1");
/** Header fields before its size: signature, version, type flags. */
const HEADER_FIXED_BYTES = 9;
const TAG_HEADER_BYTES = 11;
const PREVIOUS_TAG_SIZE_BYTES = 4;
const TAG_AUDIO = 8;
const TAG_VIDEO = 9;
/** A header claims at most this much; FLV 1 headers are 9 bytes. */
const MAX_HEADER_BYTES = 1024;

export class FlvStreamReader {
  /** Bytes left of the stream's start: its header, then the first previous-tag-size. */
  private preamble: number | undefined;
  private pending: Buffer | undefined;
  private failed: string | undefined;

  constructor(private readonly sink: PublishSink) {}

  /**
   * Reads `chunk` and hands each whole video and audio tag to the sink. Returns why the bytes are not an
   * FLV stream; once it has, every later chunk is refused with the same reason.
   */
  write(chunk: Uint8Array): string | undefined {
    if (this.failed) return this.failed;
    const input = Buffer.isBuffer(chunk)
      ? chunk
      : Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    const data = this.pending ? Buffer.concat([this.pending, input]) : input;
    this.pending = undefined;
    let offset = 0;
    if (this.preamble === undefined) {
      if (data.length < HEADER_FIXED_BYTES) {
        this.pending = Buffer.from(data);
        return undefined;
      }
      if (!data.subarray(0, 3).equals(SIGNATURE)) return this.fail("not an FLV stream");
      const headerBytes = data.readUInt32BE(5);
      if (headerBytes < HEADER_FIXED_BYTES || headerBytes > MAX_HEADER_BYTES)
        return this.fail(`FLV header of ${headerBytes} bytes`);
      this.preamble = headerBytes + PREVIOUS_TAG_SIZE_BYTES;
    }
    if (this.preamble > 0) {
      const skipped = Math.min(this.preamble, data.length);
      this.preamble -= skipped;
      offset = skipped;
    }
    while (data.length - offset >= TAG_HEADER_BYTES) {
      const size = data.readUIntBE(offset + 1, 3);
      const end = offset + TAG_HEADER_BYTES + size + PREVIOUS_TAG_SIZE_BYTES;
      if (end > data.length) break;
      const type = data.readUInt8(offset) & 0x1f;
      // 24 bits, then 8 more above them.
      const dts = (data.readUIntBE(offset + 4, 3) | (data.readUInt8(offset + 7) << 24)) >>> 0;
      const body = data.subarray(offset + TAG_HEADER_BYTES, offset + TAG_HEADER_BYTES + size);
      if (type === TAG_VIDEO) {
        const tag = parseVideoTag(body);
        if (tag.kind === "unsupported") return this.fail(tag.detail);
        if (tag.kind === "config") this.sink.config(tag.codec, tag.record);
        else if (tag.kind === "frame")
          this.sink.frame(tag.codec, tag.keyframe, dts, tag.cts, tag.data);
      } else if (type === TAG_AUDIO) {
        const tag = parseAudioTag(body);
        if (tag.kind === "config") this.sink.audioConfig(tag.codec, tag.record);
        else if (tag.kind === "frame") this.sink.audioFrame(tag.codec, dts, tag.data);
        else if (tag.kind === "unsupported") this.sink.audioRefused(tag.detail);
      }
      offset = end;
    }
    if (offset < data.length) this.pending = Buffer.from(data.subarray(offset));
    return undefined;
  }

  private fail(reason: string): string {
    this.failed = reason;
    this.pending = undefined;
    return reason;
  }
}
