import { describe, expect, it } from "vitest";

import { MAX_ARTWORK_BYTES, readAudioArtwork } from "../src/audio-artwork.js";
import { boundedPassProblem, mutate, seeded, source } from "./harness/audio-fuzz.js";

function ascii(text: string): Buffer {
  return Buffer.from(text, "latin1");
}

function u32be(value: number): Buffer {
  const out = Buffer.alloc(4);
  out.writeUInt32BE(value);
  return out;
}

function u32le(value: number): Buffer {
  const out = Buffer.alloc(4);
  out.writeUInt32LE(value);
  return out;
}

function syncsafe(value: number): Buffer {
  return Buffer.from([
    (value >> 21) & 0x7f,
    (value >> 14) & 0x7f,
    (value >> 7) & 0x7f,
    value & 0x7f,
  ]);
}

/** Image bytes by their leading signature; the pass never decodes the rest. */
function jpeg(size = 600, fill = 0x11): Buffer {
  return Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(size - 4, fill)]);
}

function png(size = 600, fill = 0x22): Buffer {
  const signature = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  return Buffer.concat([signature, Buffer.alloc(size - signature.length, fill)]);
}

async function artwork(bytes: Buffer) {
  return readAudioArtwork(source(bytes), AbortSignal.timeout(5_000));
}

const MP3_FRAME = Buffer.concat([Buffer.from([0xff, 0xfb, 0x90, 0x44]), Buffer.alloc(413)]);
const mp3Audio = Buffer.concat([MP3_FRAME, MP3_FRAME, MP3_FRAME]);

// MARK: - ID3

function frame(version: 2 | 3 | 4, id: string, body: Buffer, flags = 0): Buffer {
  const headerSize = version === 2 ? 6 : 10;
  const header = Buffer.alloc(headerSize);
  header.write(id, 0, "latin1");
  if (version === 2) header.writeUIntBE(body.length, 3, 3);
  else if (version === 4) syncsafe(body.length).copy(header, 4);
  else header.writeUInt32BE(body.length, 4);
  if (headerSize === 10) header.writeUInt8(flags, 9);
  return Buffer.concat([header, body]);
}

function id3v2(version: 2 | 3 | 4, frames: Buffer[]): Buffer {
  const body = Buffer.concat(frames);
  return Buffer.concat([ascii("ID3"), Buffer.from([version, 0, 0]), syncsafe(body.length), body]);
}

/** An `APIC` body: Latin-1 text, MIME type, picture type, description, image. */
function apic(image: Buffer, options: { type?: number; mime?: string; description?: string } = {}) {
  return Buffer.concat([
    Buffer.from([0]),
    ascii(options.mime ?? "image/jpeg"),
    Buffer.from([0, options.type ?? 3]),
    ascii(options.description ?? "Cover"),
    Buffer.from([0]),
    image,
  ]);
}

describe("ID3 artwork", () => {
  it("reads an ID3v2.3 APIC picture and types it by its bytes, not its MIME claim", async () => {
    const cover = png();
    const file = Buffer.concat([
      id3v2(3, [frame(3, "APIC", apic(cover, { mime: "image/jpeg" }))]),
      mp3Audio,
    ]);
    expect(await artwork(file)).toEqual({ mimeType: "image/png", bytes: cover });
  });

  it("reads an ID3v2.4 APIC whose description is UTF-16", async () => {
    const cover = jpeg();
    // Encoding 1 (UTF-16 with BOM): the description ends on a two-byte NUL,
    // and the JPEG's own leading zero must not be mistaken for it.
    const body = Buffer.concat([
      Buffer.from([1]),
      ascii("image/jpeg"),
      Buffer.from([0, 3, 0xff, 0xfe]),
      Buffer.from("Front", "utf16le"),
      Buffer.from([0, 0]),
      cover,
    ]);
    const file = Buffer.concat([id3v2(4, [frame(4, "APIC", body)]), mp3Audio]);
    expect(await artwork(file)).toEqual({ mimeType: "image/jpeg", bytes: cover });
  });

  it("reads an ID3v2.2 PIC picture", async () => {
    const cover = jpeg();
    const body = Buffer.concat([Buffer.from([0]), ascii("JPG"), Buffer.from([3, 0]), cover]);
    const file = Buffer.concat([id3v2(2, [frame(2, "PIC", body)]), mp3Audio]);
    expect(await artwork(file)).toEqual({ mimeType: "image/jpeg", bytes: cover });
  });

  it("prefers the front cover over an earlier picture of another type", async () => {
    const back = jpeg(600, 0x33);
    const front = jpeg(600, 0x44);
    const file = Buffer.concat([
      id3v2(3, [frame(3, "APIC", apic(back, { type: 4 })), frame(3, "APIC", apic(front))]),
      mp3Audio,
    ]);
    expect((await artwork(file))?.bytes).toEqual(front);
  });

  it("falls back to the first usable picture when none is the front cover", async () => {
    const artist = png(600, 0x55);
    const file = Buffer.concat([
      id3v2(3, [
        frame(3, "APIC", apic(Buffer.from("not an image at all"), { type: 0 })),
        frame(3, "APIC", apic(artist, { type: 8 })),
      ]),
      mp3Audio,
    ]);
    expect((await artwork(file))?.bytes).toEqual(artist);
  });

  it("reads a picture larger than one read", async () => {
    const cover = jpeg(300 * 1024, 0x66);
    const file = Buffer.concat([id3v2(3, [frame(3, "APIC", apic(cover))]), mp3Audio]);
    expect((await artwork(file))?.bytes.equals(cover)).toBe(true);
  });

  it("reads an APIC from a WAV's id3 chunk", async () => {
    const cover = png();
    const tag = id3v2(3, [frame(3, "APIC", apic(cover))]);
    const wav = Buffer.concat([
      ascii("RIFF"),
      u32le(4 + 8 + tag.length + 8 + 16),
      ascii("WAVE"),
      ascii("fmt "),
      u32le(16),
      Buffer.alloc(16),
      ascii("id3 "),
      u32le(tag.length),
      tag,
    ]);
    expect(await artwork(wav)).toEqual({ mimeType: "image/png", bytes: cover });
  });
});

// MARK: - MP4

function box(type: string, ...children: Buffer[]): Buffer {
  const body = Buffer.concat(children);
  return Buffer.concat([u32be(8 + body.length), ascii(type), body]);
}

function m4aWithCover(...images: Buffer[]): Buffer {
  const data = images.map((image) =>
    box("data", u32be(image[0] === 0x89 ? 14 : 13), Buffer.alloc(4), image),
  );
  const ilst = box("ilst", box("covr", ...data));
  const meta = box("meta", Buffer.alloc(4), box("hdlr", Buffer.alloc(25)), ilst);
  return Buffer.concat([
    box("ftyp", ascii("M4A "), Buffer.alloc(4)),
    box("moov", box("udta", meta)),
  ]);
}

describe("MP4 artwork", () => {
  it("reads the first covr image", async () => {
    const cover = png();
    expect(await artwork(m4aWithCover(cover, jpeg()))).toEqual({
      mimeType: "image/png",
      bytes: cover,
    });
  });

  it("reports none for a movie without covr", async () => {
    const meta = box("meta", Buffer.alloc(4), box("ilst"));
    const file = Buffer.concat([
      box("ftyp", ascii("M4A "), Buffer.alloc(4)),
      box("moov", box("udta", meta)),
    ]);
    expect(await artwork(file)).toBeUndefined();
  });
});

// MARK: - FLAC

/** A `PICTURE` block body, the structure Ogg comments also carry. */
function flacPicture(image: Buffer, type = 3, mime = "image/jpeg"): Buffer {
  return Buffer.concat([
    u32be(type),
    u32be(mime.length),
    ascii(mime),
    u32be(5),
    ascii("Cover"),
    u32be(600),
    u32be(600),
    u32be(24),
    u32be(0),
    u32be(image.length),
    image,
  ]);
}

function flacWithBlocks(blocks: { type: number; body: Buffer }[]): Buffer {
  const streamInfo = { type: 0, body: Buffer.alloc(34) };
  const all = [streamInfo, ...blocks];
  return Buffer.concat([
    ascii("fLaC"),
    ...all.map((block, index) => {
      const header = Buffer.alloc(4);
      header.writeUInt8((index === all.length - 1 ? 0x80 : 0) | block.type, 0);
      header.writeUIntBE(block.body.length, 1, 3);
      return Buffer.concat([header, block.body]);
    }),
  ]);
}

describe("FLAC artwork", () => {
  it("reads the front cover among PICTURE blocks", async () => {
    const front = jpeg(700, 0x77);
    const file = flacWithBlocks([
      { type: 6, body: flacPicture(png(), 4) },
      { type: 6, body: flacPicture(front, 3) },
    ]);
    expect(await artwork(file)).toEqual({ mimeType: "image/jpeg", bytes: front });
  });

  it("reports none for a PICTURE whose image runs past its block", async () => {
    const body = flacPicture(jpeg());
    body.writeUInt32BE(10_000, body.length - 600 - 4);
    expect(await artwork(flacWithBlocks([{ type: 6, body }]))).toBeUndefined();
  });
});

// MARK: - Ogg

/** Ogg pages for one stream's packets; a packet over a page spills onto the next. */
function oggStream(packets: Buffer[], serial = 0x1234): Buffer {
  const pages: Buffer[] = [];
  let sequence = 0;
  for (const packet of packets) {
    // Lacing: 255s then the remainder (a 0 when the packet is a multiple of 255).
    const lacing: number[] = [];
    for (let left = packet.length; ; left -= 255) {
      lacing.push(Math.min(left, 255));
      if (left < 255) break;
    }
    let offset = 0;
    for (let at = 0; at < lacing.length; at += 255) {
      const table = lacing.slice(at, at + 255);
      const length = table.reduce((sum, value) => sum + value, 0);
      const header = Buffer.alloc(27);
      header.write("OggS", 0, "latin1");
      header.writeUInt8(at > 0 ? 1 : 0, 5);
      header.writeUInt32LE(serial, 14);
      header.writeUInt32LE(sequence++, 18);
      header.writeUInt8(table.length, 26);
      pages.push(header, Buffer.from(table), packet.subarray(offset, offset + length));
      offset += length;
    }
  }
  return Buffer.concat(pages);
}

function vorbisComments(comments: string[]): Buffer {
  return Buffer.concat([
    u32le(6),
    ascii("vendor"),
    u32le(comments.length),
    ...comments.flatMap((comment) => [u32le(Buffer.byteLength(comment)), Buffer.from(comment)]),
  ]);
}

function pictureComment(image: Buffer, type = 3, key = "METADATA_BLOCK_PICTURE"): string {
  return `${key}=${flacPicture(image, type).toString("base64")}`;
}

describe("Ogg artwork", () => {
  it("reads an Opus METADATA_BLOCK_PICTURE that spans several pages", async () => {
    const cover = jpeg(120 * 1024, 0x88);
    const file = oggStream([
      Buffer.concat([ascii("OpusHead"), Buffer.alloc(11)]),
      Buffer.concat([
        ascii("OpusTags"),
        vorbisComments(["TITLE=Episode 12", pictureComment(cover)]),
      ]),
    ]);
    const read = await artwork(file);
    expect(read?.mimeType).toBe("image/jpeg");
    expect(read?.bytes.equals(cover)).toBe(true);
  });

  it("reads a Vorbis comment header with a lowercase key, preferring the front cover", async () => {
    const front = png(800, 0x99);
    const file = oggStream([
      Buffer.concat([Buffer.from([1]), ascii("vorbis"), Buffer.alloc(23)]),
      Buffer.concat([
        Buffer.from([3]),
        ascii("vorbis"),
        vorbisComments([
          pictureComment(jpeg(), 4),
          pictureComment(front, 3, "metadata_block_picture"),
        ]),
        Buffer.from([1]),
      ]),
    ]);
    expect(await artwork(file)).toEqual({ mimeType: "image/png", bytes: front });
  });

  it("skips pages of another stream", async () => {
    const cover = jpeg();
    const other = oggStream([ascii("other stream bytes")], 0x9999);
    const first = oggStream([
      Buffer.concat([ascii("OpusHead"), Buffer.alloc(11)]),
      Buffer.concat([ascii("OpusTags"), vorbisComments([pictureComment(cover)])]),
    ]);
    // The first page names the stream to follow; the other stream's page sits between.
    const firstPageEnd = 27 + 1 + 19;
    const file = Buffer.concat([
      first.subarray(0, firstPageEnd),
      other,
      first.subarray(firstPageEnd),
    ]);
    expect((await artwork(file))?.bytes).toEqual(cover);
  });

  it("reports none for a picture comment that is not base64", async () => {
    const file = oggStream([
      Buffer.concat([ascii("OpusHead"), Buffer.alloc(11)]),
      Buffer.concat([
        ascii("OpusTags"),
        vorbisComments(["METADATA_BLOCK_PICTURE=%%%not base64%%%"]),
      ]),
    ]);
    expect(await artwork(file)).toBeUndefined();
  });
});

// MARK: - Limits and corrupt art

describe("corrupt and oversized artwork", () => {
  it("reports none for a picture over the size cap and keeps a smaller one", async () => {
    const huge = jpeg(MAX_ARTWORK_BYTES + 1, 0x01);
    const small = png();
    const oversizedOnly = flacWithBlocks([{ type: 6, body: flacPicture(huge) }]);
    expect(await artwork(oversizedOnly)).toBeUndefined();

    const both = flacWithBlocks([
      { type: 6, body: flacPicture(huge, 3) },
      { type: 6, body: flacPicture(small, 4) },
    ]);
    expect(await artwork(both)).toEqual({ mimeType: "image/png", bytes: small });
  });

  it("reads a picture at exactly the size cap", async () => {
    const cover = jpeg(MAX_ARTWORK_BYTES, 0x02);
    const read = await artwork(flacWithBlocks([{ type: 6, body: flacPicture(cover) }]));
    expect(read?.bytes.length).toBe(MAX_ARTWORK_BYTES);
  });

  it("reports none for an image that is neither JPEG nor PNG", async () => {
    const gif = Buffer.concat([ascii("GIF89a"), Buffer.alloc(200)]);
    const file = Buffer.concat([
      id3v2(3, [frame(3, "APIC", apic(gif, { mime: "image/gif" }))]),
      mp3Audio,
    ]);
    expect(await artwork(file)).toBeUndefined();
  });

  it("reports none for an APIC whose description never ends", async () => {
    const body = Buffer.concat([
      Buffer.from([0]),
      ascii("image/jpeg"),
      Buffer.from([0, 3]),
      Buffer.alloc(5_000, 0x41),
    ]);
    const file = Buffer.concat([id3v2(3, [frame(3, "APIC", body)]), mp3Audio]);
    expect(await artwork(file)).toBeUndefined();
  });

  it("reports none for a truncated APIC and for files with no tags", async () => {
    const tagged = Buffer.concat([id3v2(3, [frame(3, "APIC", apic(jpeg()))]), mp3Audio]);
    expect(await artwork(tagged.subarray(0, 300))).toBeUndefined();
    expect(await artwork(mp3Audio)).toBeUndefined();
    expect(await artwork(ascii("not audio"))).toBeUndefined();
  });

  it("steps over an APIC with a format flag it cannot undo", async () => {
    // 0x02: unsynchronised frame data, which would need a transform first.
    const file = Buffer.concat([id3v2(4, [frame(4, "APIC", apic(jpeg()), 0x02)]), mp3Audio]);
    expect(await artwork(file)).toBeUndefined();
  });
});

// MARK: - Seeded mutation fuzz

const FUZZ_SEED = 0xa7_1c0e;
const FUZZ_CASES_PER_FORMAT = 1_000;
/** One picture plus the walk around it: the pass's own budget (`audio-artwork.ts`). */
const ARTWORK_BUDGET_BYTES = Math.ceil((MAX_ARTWORK_BYTES * 4) / 3) + 64 * 1024 + 512 * 1024;

const fuzzBases: [string, Buffer][] = [
  ["ID3v2.3 with APIC", Buffer.concat([id3v2(3, [frame(3, "APIC", apic(jpeg()))]), mp3Audio])],
  ["MP4 with covr", m4aWithCover(png())],
  ["FLAC with PICTURE", flacWithBlocks([{ type: 6, body: flacPicture(jpeg()) }])],
  [
    "Opus with a picture comment",
    oggStream([
      Buffer.concat([ascii("OpusHead"), Buffer.alloc(11)]),
      Buffer.concat([ascii("OpusTags"), vorbisComments([pictureComment(png())])]),
    ]),
  ],
];

describe("readAudioArtwork under seeded mutation", () => {
  it.each(fuzzBases.map(([name, bytes], index) => [name, bytes, index] as const))(
    "keeps every guarantee for 1,000 mutated %s files",
    async (name, base, index) => {
      const caseSeeds = seeded(FUZZ_SEED + index);
      const failures: string[] = [];
      for (let n = 0; n < FUZZ_CASES_PER_FORMAT; n++) {
        const seed = Math.floor(caseSeeds() * 2 ** 32);
        const problem = await boundedPassProblem(
          mutate(base, seeded(seed)),
          async (file, deadline) => {
            const read = await readAudioArtwork(file, deadline);
            const bad =
              read === undefined
                ? undefined
                : read.bytes.length === 0 || read.bytes.length > MAX_ARTWORK_BYTES
                  ? `artwork of ${read.bytes.length} bytes`
                  : undefined;
            return { result: read, problem: bad };
          },
          ARTWORK_BUDGET_BYTES,
        );
        if (problem) failures.push(`${name} case ${n}, seed 0x${seed.toString(16)}: ${problem}`);
      }
      expect(failures.slice(0, 5), `fuzz seed 0x${FUZZ_SEED.toString(16)}`).toEqual([]);
    },
    30_000,
  );
});
