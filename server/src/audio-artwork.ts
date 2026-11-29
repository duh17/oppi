/**
 * Embedded cover art: ID3v2 `APIC` (v2.2 `PIC`) for MP3 and a WAV's `id3 `
 * chunk, the MP4 `covr` item, FLAC `PICTURE` blocks, and Ogg Vorbis or Opus
 * `METADATA_BLOCK_PICTURE` comments.
 *
 * This is a third pass over the file with its own budget, sized for one
 * picture, so a cover never costs the length or the tags (and vice versa). A
 * picture counts only as JPEG or PNG by its own leading bytes, whatever MIME
 * type the tag declares, and only up to `MAX_ARTWORK_BYTES`: anything else is
 * no artwork, and the app draws its own cover. With several pictures the front
 * cover (picture type 3) wins, else the first usable one.
 */

import {
  type AudioByteSource,
  BoundedReader,
  childBoxes,
  findBox,
  MAX_READ_BYTES,
  newBoxBudget,
  unknown,
} from "./audio-bytes.js";
import { detectContainer } from "./audio-container.js";
import { findIlst, flacBlocks, id3v2Frames, leadingId3v2Tags, riffChunks } from "./audio-tags.js";

export type ArtworkMimeType = "image/jpeg" | "image/png";

export interface AudioArtwork {
  mimeType: ArtworkMimeType;
  bytes: Buffer;
}

/** A larger picture is no artwork: a thumbnail-sized cover is never megabytes. */
export const MAX_ARTWORK_BYTES = 4 * 1024 * 1024;
/** An Ogg comment carries the picture as base64 (4/3 its size) beside the other comments. */
const MAX_OGG_PACKET_BYTES = Math.ceil((MAX_ARTWORK_BYTES * 4) / 3) + 64 * 1024;
/** One picture, plus the structure walked to find it. */
const ARTWORK_PASS_BUDGET_BYTES = MAX_OGG_PACKET_BYTES + 512 * 1024;
/** A picture's own header: MIME type and description come before the image. */
const MAX_PICTURE_HEADER_BYTES = 4 * 1024;
/** Pictures considered in one file; most carry one. */
const MAX_PICTURES = 16;
const MAX_MP4_BOXES = 1_024;
/** Pages read to reach the comment header, the stream's second packet. */
const MAX_OGG_PAGES = 512;
const FRONT_COVER = 3;

/** The cover the file embeds, or undefined when it has none this pass can serve. */
export async function readAudioArtwork(
  source: AudioByteSource,
  deadline: AbortSignal,
): Promise<AudioArtwork | undefined> {
  try {
    return await parse(new BoundedReader(source, deadline, ARTWORK_PASS_BUDGET_BYTES));
  } catch {
    return undefined;
  }
}

async function parse(reader: BoundedReader): Promise<AudioArtwork | undefined> {
  const container = await detectContainer(reader);
  switch (container.kind) {
    case "mp3":
      return chooseInFile(reader, mp3Pictures(reader));
    case "wav":
      return chooseInFile(reader, wavPictures(reader));
    case "mp4":
      return chooseInFile(reader, mp4Pictures(reader));
    case "flac":
      return chooseInFile(reader, flacPictures(reader, container.start));
    case "ogg":
      return oggArtwork(reader);
  }
}

// MARK: - Choosing a picture

/** A picture's image bytes in the file, with the picture type its tag states. */
interface PictureRange {
  type: number;
  start: number;
  end: number;
}

function imageType(bytes: Buffer): ArtworkMimeType | undefined {
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return "image/jpeg";
  }
  if (
    bytes.length >= 8 &&
    bytes.readUInt32BE(0) === 0x8950_4e47 &&
    bytes.readUInt32BE(4) === 0x0d0a_1a0a
  ) {
    return "image/png";
  }
  return undefined;
}

/**
 * The front cover, else the first usable picture. Only each candidate's first
 * bytes are read until one is chosen, so a file with several large pictures
 * reads one of them.
 */
async function chooseInFile(
  reader: BoundedReader,
  pictures: AsyncGenerator<PictureRange>,
): Promise<AudioArtwork | undefined> {
  let chosen: { range: PictureRange; mimeType: ArtworkMimeType } | undefined;
  let seen = 0;
  for await (const range of pictures) {
    if (++seen > MAX_PICTURES) break;
    const length = range.end - range.start;
    if (length <= 0 || length > MAX_ARTWORK_BYTES) continue;
    const mimeType = imageType(await reader.read(range.start, Math.min(8, length)));
    if (mimeType === undefined) continue;
    if (chosen === undefined || (range.type === FRONT_COVER && chosen.range.type !== FRONT_COVER)) {
      chosen = { range, mimeType };
    }
    if (range.type === FRONT_COVER) break;
  }
  if (chosen === undefined) return undefined;
  return { mimeType: chosen.mimeType, bytes: await readSpan(reader, chosen.range) };
}

/** Bytes over the reader's single-read ceiling, read in pieces. */
async function readSpan(
  reader: BoundedReader,
  range: { start: number; end: number },
): Promise<Buffer> {
  const parts: Buffer[] = [];
  for (let at = range.start; at < range.end; at += MAX_READ_BYTES) {
    parts.push(await reader.read(at, Math.min(MAX_READ_BYTES, range.end - at)));
  }
  return Buffer.concat(parts);
}

// MARK: - ID3v2 (MP3, WAV)

async function* mp3Pictures(reader: BoundedReader): AsyncGenerator<PictureRange> {
  for await (const tag of leadingId3v2Tags(reader)) yield* id3Pictures(reader, tag.start, tag.end);
}

async function* wavPictures(reader: BoundedReader): AsyncGenerator<PictureRange> {
  for await (const chunk of riffChunks(reader)) {
    if (chunk.id === "id3 " || chunk.id === "ID3 ") {
      yield* id3Pictures(reader, chunk.start, chunk.end);
    }
  }
}

async function* id3Pictures(
  reader: BoundedReader,
  start: number,
  limit: number,
): AsyncGenerator<PictureRange> {
  for await (const frame of id3v2Frames(reader, start, limit)) {
    if (frame.id !== (frame.major === 2 ? "PIC" : "APIC")) continue;
    const head = await reader.read(
      frame.start,
      Math.min(frame.end - frame.start, MAX_PICTURE_HEADER_BYTES),
    );
    const header = apicHeader(head, frame.major);
    if (header) yield { type: header.type, start: frame.start + header.length, end: frame.end };
  }
}

/**
 * An `APIC` frame's fields before the image: a text encoding, the MIME type
 * (v2.2 `PIC`: a three-letter format), the picture type, and a description
 * terminated in that encoding. Undefined when they do not end inside `head`.
 */
function apicHeader(head: Buffer, major: number): { type: number; length: number } | undefined {
  const encoding = head[0];
  if (encoding === undefined || encoding > 3) return undefined;
  let at = 1;
  if (major === 2) {
    at += 3;
  } else {
    const mimeEnd = head.indexOf(0, at);
    if (mimeEnd === -1) return undefined;
    at = mimeEnd + 1;
  }
  const type = head[at];
  if (type === undefined) return undefined;
  at += 1;
  // UTF-16 (encodings 1 and 2) ends on a two-byte NUL; the others on one byte.
  if (encoding === 1 || encoding === 2) {
    for (; at + 1 < head.length; at += 2) {
      if (head[at] === 0 && head[at + 1] === 0) return { type, length: at + 2 };
    }
    return undefined;
  }
  const descriptionEnd = head.indexOf(0, at);
  return descriptionEnd === -1 ? undefined : { type, length: descriptionEnd + 1 };
}

// MARK: - MP4 `covr`

async function* mp4Pictures(reader: BoundedReader): AsyncGenerator<PictureRange> {
  const boxes = newBoxBudget(MAX_MP4_BOXES);
  const ilst = await findIlst(reader, boxes);
  if (!ilst) return;
  const covr = await findBox(reader, ilst.start, ilst.end, "covr", boxes);
  if (!covr) return;
  // Each `data` box: version and type (13 JPEG, 14 PNG), a locale, then the
  // image. `covr` names no picture type; the first image is the cover.
  for await (const data of childBoxes(reader, covr.start, covr.end, boxes)) {
    if (data.type === "data" && data.end - data.start > 8) {
      yield { type: FRONT_COVER, start: data.start + 8, end: data.end };
    }
  }
}

// MARK: - FLAC `PICTURE`

async function* flacPictures(reader: BoundedReader, start: number): AsyncGenerator<PictureRange> {
  for await (const block of flacBlocks(reader, start)) {
    if (block.type !== 6) continue;
    const head = await reader.read(
      block.start,
      Math.min(block.end - block.start, MAX_PICTURE_HEADER_BYTES),
    );
    const picture = flacPictureHeader(head);
    if (!picture) continue;
    const imageStart = block.start + picture.offset;
    if (imageStart + picture.length > block.end) continue;
    yield { type: picture.type, start: imageStart, end: imageStart + picture.length };
  }
}

/**
 * A FLAC `PICTURE` body's fields before the image: picture type, MIME type and
 * description (each length-prefixed), four dimensions, and the image length.
 * The same structure is what an Ogg `METADATA_BLOCK_PICTURE` comment encodes.
 */
function flacPictureHeader(
  body: Buffer,
): { type: number; offset: number; length: number } | undefined {
  if (body.length < 8) return undefined;
  const type = body.readUInt32BE(0);
  let at = 8 + body.readUInt32BE(4);
  if (at + 4 > body.length) return undefined;
  at += 4 + body.readUInt32BE(at);
  // Width, height, colour depth and palette size, then the image length.
  if (at + 20 > body.length) return undefined;
  const length = body.readUInt32BE(at + 16);
  return { type, offset: at + 20, length };
}

// MARK: - Ogg Vorbis and Opus

/** The comment header's leading bytes, by the identification header's. */
const OGG_COMMENT_HEADERS: [identification: string, comment: string][] = [
  ["\x01vorbis", "\x03vorbis"],
  ["OpusHead", "OpusTags"],
];

/**
 * The first logical stream's comment header is its second packet. It carries a
 * picture as a base64 `METADATA_BLOCK_PICTURE` comment, so the whole packet is
 * read, up to `MAX_OGG_PACKET_BYTES`.
 */
async function oggArtwork(reader: BoundedReader): Promise<AudioArtwork | undefined> {
  const packets = oggPackets(reader);
  const identification = (await packets.next()).value;
  if (!identification) return undefined;
  const codec = OGG_COMMENT_HEADERS.find(([prefix]) =>
    identification.subarray(0, prefix.length).equals(Buffer.from(prefix, "latin1")),
  );
  const comment = codec && (await packets.next()).value;
  if (!codec || !comment) return undefined;
  const prefix = Buffer.from(codec[1], "latin1");
  if (!comment.subarray(0, prefix.length).equals(prefix)) return undefined;
  return choosePictureComment(comment.subarray(prefix.length));
}

/**
 * Packets of the first logical stream, from its pages' lacing values. Pages
 * of another stream (a multiplexed file) are skipped; a page that is not one
 * ends the walk as unknown.
 */
async function* oggPackets(reader: BoundedReader): AsyncGenerator<Buffer, undefined> {
  let serial: number | undefined;
  let pending: Buffer[] = [];
  let pendingLength = 0;
  let offset = 0;
  for (let pages = 0; pages < MAX_OGG_PAGES && offset + 27 <= reader.size; pages++) {
    const header = await reader.read(offset, 27);
    if (header.toString("latin1", 0, 4) !== "OggS" || header[4] !== 0) unknown();
    const pageSerial = header.readUInt32LE(14);
    const lacing = await reader.read(offset + 27, header.readUInt8(26));
    const bodyStart = offset + 27 + lacing.length;
    const bodyLength = lacing.reduce((sum, value) => sum + value, 0);
    serial ??= pageSerial;
    if (pageSerial === serial) {
      const body = await reader.read(bodyStart, bodyLength);
      let packetStart = 0;
      let at = 0;
      for (const value of lacing) {
        at += value;
        // A lacing value under 255 ends a packet; 255 continues it.
        if (value < 255) {
          pending.push(body.subarray(packetStart, at));
          yield Buffer.concat(pending);
          pending = [];
          pendingLength = 0;
          packetStart = at;
        }
      }
      if (packetStart < at) {
        pending.push(body.subarray(packetStart, at));
        pendingLength += at - packetStart;
        if (pendingLength > MAX_OGG_PACKET_BYTES) unknown();
      }
    }
    offset = bodyStart + bodyLength;
  }
  return undefined;
}

/**
 * A Vorbis comment list's `METADATA_BLOCK_PICTURE` values (case-insensitive
 * key, base64 of a FLAC `PICTURE` body): the front cover, else the first.
 */
function choosePictureComment(comments: Buffer): AudioArtwork | undefined {
  if (comments.length < 4) return undefined;
  let at = 4 + comments.readUInt32LE(0);
  if (at + 4 > comments.length) return undefined;
  const count = comments.readUInt32LE(at);
  at += 4;
  const key = Buffer.from("METADATA_BLOCK_PICTURE=", "latin1");
  let chosen: { type: number; artwork: AudioArtwork } | undefined;
  for (let i = 0, seen = 0; i < count && at + 4 <= comments.length; i++) {
    const length = comments.readUInt32LE(at);
    const start = at + 4;
    at = start + length;
    if (at > comments.length) break;
    if (length <= key.length) continue;
    if (comments.toString("latin1", start, start + key.length).toUpperCase() !== key.toString()) {
      continue;
    }
    if (++seen > MAX_PICTURES) break;
    const picture = pictureFromBase64(comments.toString("latin1", start + key.length, at));
    if (!picture) continue;
    if (chosen === undefined || (picture.type === FRONT_COVER && chosen.type !== FRONT_COVER)) {
      chosen = picture;
    }
    if (picture.type === FRONT_COVER) break;
  }
  return chosen?.artwork;
}

function pictureFromBase64(value: string): { type: number; artwork: AudioArtwork } | undefined {
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(value)) return undefined;
  const body = Buffer.from(value, "base64");
  const header = flacPictureHeader(body);
  if (!header || header.length === 0 || header.length > MAX_ARTWORK_BYTES) return undefined;
  if (header.offset + header.length > body.length) return undefined;
  const bytes = body.subarray(header.offset, header.offset + header.length);
  const mimeType = imageType(bytes);
  return mimeType ? { type: header.type, artwork: { mimeType, bytes } } : undefined;
}
