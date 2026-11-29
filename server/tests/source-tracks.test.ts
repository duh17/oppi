import { createServer, type Server } from "node:http";
import { mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { obj, oneOf, opt } from "@earendil-works/pi-schema";

import { createRouteHelpers } from "../src/routes/http.js";
import { createSourceRoutes } from "../src/routes/sources.js";
import type { RouteContext } from "../src/routes/types.js";
import {
  defineDataSource,
  DataSourceError,
  type DataSourceDefinition,
  type DataSourceTrack,
  type HostedSource,
} from "../src/sources.js";

/**
 * An audio data source over HTTP, as the app reads it: the read names a file, and the route sends
 * that file in ranges with its label and cover beside it. Every response is collected so the last
 * test can show none of them names the file's path.
 */

/** 16-bit mono PCM WAV of `seconds` of a ramp, with RIFF INFO tags when `tags` names any. */
function wav(seconds: number, tags: { title?: string; artist?: string; album?: string } = {}) {
  const sampleRate = 8_000;
  const dataBytes = Math.round(seconds * sampleRate) * 2;
  const header = Buffer.alloc(44);
  header.write("RIFF", 0, "ascii");
  header.write("WAVEfmt ", 8, "ascii");
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20);
  header.writeUInt16LE(1, 22);
  header.writeUInt32LE(sampleRate, 24);
  header.writeUInt32LE(sampleRate * 2, 28);
  header.writeUInt16LE(2, 32);
  header.writeUInt16LE(16, 34);
  header.write("data", 36, "ascii");
  header.writeUInt32LE(dataBytes, 40);
  const data = Buffer.alloc(dataBytes);
  for (let index = 0; index < dataBytes; index++) data[index] = index % 251;
  const fields = Object.entries({ INAM: tags.title, IART: tags.artist, IPRD: tags.album }).flatMap(
    ([id, value]) => {
      if (value === undefined) return [];
      const text = Buffer.from(`${value}\0`, "utf8");
      const size = Buffer.alloc(4);
      size.writeUInt32LE(text.length);
      return [Buffer.from(id, "latin1"), size, text, Buffer.alloc(text.length % 2)];
    },
  );
  const info = Buffer.concat([Buffer.from("INFO", "latin1"), ...fields]);
  const listSize = Buffer.alloc(4);
  listSize.writeUInt32LE(info.length);
  const list =
    fields.length > 0
      ? Buffer.concat([Buffer.from("LIST", "latin1"), listSize, info])
      : Buffer.alloc(0);
  const clip = Buffer.concat([header, data, list]);
  clip.writeUInt32LE(clip.length - 8, 4);
  return clip;
}

/** A WAV whose `id3 ` chunk holds one ID3v2.3 `APIC` PNG cover. */
function withCover(clip: Buffer, cover: Buffer): Buffer {
  const apic = Buffer.concat([
    Buffer.from([0]),
    Buffer.from("image/png\0", "latin1"),
    Buffer.from([3, 0]),
    cover,
  ]);
  const frameHeader = Buffer.alloc(10);
  frameHeader.write("APIC", 0, "latin1");
  frameHeader.writeUInt32BE(apic.length, 4);
  const frames = Buffer.concat([frameHeader, apic]);
  const size = frames.length;
  const tag = Buffer.concat([
    Buffer.from("ID3", "latin1"),
    Buffer.from([3, 0, 0]),
    Buffer.from([(size >> 21) & 0x7f, (size >> 14) & 0x7f, (size >> 7) & 0x7f, size & 0x7f]),
    frames,
  ]);
  const chunkSize = Buffer.alloc(4);
  chunkSize.writeUInt32LE(tag.length);
  const out = Buffer.concat([clip, Buffer.from("id3 ", "latin1"), chunkSize, tag]);
  out.writeUInt32LE(out.length - 8, 4);
  return out;
}

const COVER = Buffer.concat([
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
  Buffer.alloc(200, 0x5a),
]);

let dir: string;
let server: Server;
let base: string;
/** Which file each `radio/now` read names, and how many reads ran. */
const now = { file: "", words: {} as Omit<DataSourceTrack, "file">, reads: 0, refuse: "" };
const seen: { headers: string; body: string }[] = [];

const radio = defineDataSource({
  name: "radio/now",
  kind: "audio",
  description: "What plays now.",
  params: obj({ station: opt(oneOf(["jazz", "news"], { default: "jazz" })) }),
  async read() {
    now.reads++;
    if (now.refuse) throw new DataSourceError(now.refuse);
    return { audio: { file: now.file, ...now.words } };
  },
});

const kept = defineDataSource({
  name: "radio/kept",
  kind: "audio",
  description: "Kept for a minute.",
  params: obj({}),
  async read() {
    now.reads++;
    return { audio: { file: join(dir, "kept.wav") }, maxAge: 60 };
  },
});

const table = defineDataSource({
  name: "radio/plays",
  description: "Play counts.",
  params: obj({}),
  columns: { t: "Time" },
  read: async () => ({ rows: [{ t: "a" }] }),
});

beforeAll(async () => {
  dir = mkdtempSync(join(tmpdir(), "oppi-source-tracks-"));
  writeFileSync(
    join(dir, "one.wav"),
    withCover(wav(2, { title: "Tag title", artist: "Tag artist", album: "Tag album" }), COVER),
  );
  writeFileSync(join(dir, "two.wav"), wav(1));
  writeFileSync(join(dir, "kept.wav"), wav(1));
  writeFileSync(join(dir, "notes.md"), "# not audio\n");
  // Named as audio, the one is not: the file it resolves to decides.
  symlinkSync(join(dir, "notes.md"), join(dir, "song.mp3"));
  symlinkSync(join(dir, "two.wav"), join(dir, "alias.audio-link"));
  const sources: HostedSource[] = [radio, kept, table].map((definition) => ({
    definition: definition as unknown as DataSourceDefinition,
    extension: "radio",
  }));
  const ctx = { sessions: { pluginSources: async () => sources } } as unknown as RouteContext;
  const route = createSourceRoutes(ctx, createRouteHelpers());
  server = createServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://localhost");
    void route({ method: req.method ?? "GET", path: url.pathname, url, req, res }).then(
      (handled) => {
        if (!handled) {
          res.writeHead(404);
          res.end();
        }
      },
    );
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  base = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
});

afterAll(async () => {
  await new Promise((resolve) => server.close(resolve));
  rmSync(dir, { recursive: true, force: true });
});

async function get(path: string, headers: Record<string, string> = {}, method = "GET") {
  const response = await fetch(`${base}${path}`, { method, headers });
  const body = Buffer.from(await response.arrayBuffer());
  seen.push({ headers: JSON.stringify([...response.headers]), body: body.toString("latin1") });
  return { status: response.status, headers: response.headers, body };
}

const errorOf = (body: Buffer) => (JSON.parse(body.toString()) as { error: unknown }).error;

function playing(file: string, words: Omit<DataSourceTrack, "file"> = {}): void {
  now.file = join(dir, file);
  now.words = words;
  now.refuse = "";
}

describe("audio data sources", () => {
  it("lists the kind with no columns", async () => {
    const list = JSON.parse((await get("/data-sources")).body.toString()) as {
      dataSources: { name: string; kind: string; columns: object }[];
    };
    expect(list.dataSources.find((source) => source.name === "radio/now")).toMatchObject({
      kind: "audio",
      columns: {},
    });
  });

  it("sends the file the read names, whole or in ranges, under its own type and version", async () => {
    playing("one.wav");
    const bytes = withCover(
      wav(2, { title: "Tag title", artist: "Tag artist", album: "Tag album" }),
      COVER,
    );
    const whole = await get("/data-sources/radio/now.audio");
    expect(whole.status).toBe(200);
    expect(whole.headers.get("content-type")).toBe("audio/wav");
    expect(whole.headers.get("accept-ranges")).toBe("bytes");
    expect(whole.body.equals(bytes)).toBe(true);
    const etag = whole.headers.get("etag") ?? "";
    expect(etag).toMatch(/^"[^"]+"$/);

    const range = await get("/data-sources/radio/now.audio?station=news", { Range: "bytes=10-19" });
    expect(range.status).toBe(206);
    expect(range.headers.get("content-range")).toBe(`bytes 10-19/${bytes.length}`);
    expect(range.headers.get("etag")).toBe(etag);
    expect(range.body.equals(bytes.subarray(10, 20))).toBe(true);

    const head = await get("/data-sources/radio/now.audio", {}, "HEAD");
    expect(head.status).toBe(200);
    expect(head.headers.get("content-length")).toBe(String(bytes.length));
    expect(head.body.length).toBe(0);
  });

  it("never joins a range of an older track to a newer one", async () => {
    playing("one.wav");
    const first = await get("/data-sources/radio/now.audio", { Range: "bytes=0-99" });
    const etag = first.headers.get("etag") ?? "";
    // The same track still: the range is served.
    const same = await get("/data-sources/radio/now.audio", {
      Range: "bytes=100-199",
      "If-Range": etag,
    });
    expect(same.status).toBe(206);

    // The source now names another file: a range asked under the old version gets the new
    // track whole, so the player starts again instead of splicing two recordings.
    playing("two.wav");
    const changed = await get("/data-sources/radio/now.audio", {
      Range: "bytes=100-199",
      "If-Range": etag,
    });
    expect(changed.status).toBe(200);
    expect(changed.headers.get("etag")).not.toBe(etag);
    expect(changed.body.equals(wav(1))).toBe(true);
  });

  it("keeps which file for the answer's maxAge, across range requests", async () => {
    const before = now.reads;
    for (const range of ["bytes=0-9", "bytes=10-19", "bytes=20-29"])
      expect((await get("/data-sources/radio/kept.audio", { Range: range })).status).toBe(206);
    expect(now.reads - before).toBe(1);
  });

  it("refuses a table path for audio and an audio path for a table, in words", async () => {
    const asCsv = await get("/data-sources/radio/now.csv");
    expect(asCsv.status).toBe(406);
    expect(errorOf(asCsv.body)).toEqual({
      code: "wrong_format",
      message: "radio/now is audio; write radio/now.audio",
    });
    const asAudio = await get("/data-sources/radio/plays.audio");
    expect(asAudio.status).toBe(406);
    expect(errorOf(asAudio.body)).toEqual({
      code: "wrong_format",
      message: "radio/plays is a table; write radio/plays.csv",
    });
    // Parameters are checked before the read runs, for the track and its label alike.
    for (const path of [
      "/data-sources/radio/now.audio?station=pop",
      "/data-sources/radio/now.audio/media-info?station=pop",
    ]) {
      const reply = await get(path);
      expect(reply.status, path).toBe(400);
      expect(errorOf(reply.body), path).toMatchObject({ code: "invalid_param", param: "station" });
    }
  });

  it("answers did not answer for a file that is missing, not audio, or not absolute", async () => {
    for (const file of [
      join(dir, "absent.wav"),
      join(dir, "notes.md"),
      // A link named as audio to a file that is not: `song.mp3 -> /etc/hosts`.
      join(dir, "song.mp3"),
      "one.wav",
      dir,
    ]) {
      now.file = file;
      now.words = {};
      for (const part of ["", "/media-info", "/media-artwork"]) {
        const reply = await get(`/data-sources/radio/now.audio${part}`);
        expect(reply.status, `${file}${part}`).toBe(500);
        expect(errorOf(reply.body), `${file}${part}`).toEqual({
          code: "failed",
          message: "radio/now did not answer",
        });
      }
    }
  });

  it("types a linked track by the file it resolves to, not the link's name", async () => {
    playing("alias.audio-link");
    const reply = await get("/data-sources/radio/now.audio", { Range: "bytes=0-3" });
    expect(reply.status).toBe(206);
    expect(reply.headers.get("content-type")).toBe("audio/wav");
  });

  it("shows a read's refusal in its words, on the track and its label", async () => {
    now.refuse = "Nothing is playing.";
    for (const part of ["", "/media-info"]) {
      const reply = await get(`/data-sources/radio/now.audio${part}`);
      expect(reply.status).toBe(422);
      expect(errorOf(reply.body)).toEqual({ code: "refused", message: "Nothing is playing." });
    }
  });

  it("labels the track with the answer's words over the file's tags, and serves its cover", async () => {
    playing("one.wav", { title: "Answer title" });
    const label = await get("/data-sources/radio/now.audio/media-info");
    expect(label.status).toBe(200);
    expect(JSON.parse(label.body.toString())).toEqual({
      durationSeconds: 2,
      format: { codec: "pcm", sampleRate: 8_000, channels: 1, bitrate: 128_000 },
      tags: { title: "Answer title", artist: "Tag artist", album: "Tag album" },
      artwork: { mimeType: "image/png" },
    });

    // Every word the answer gives wins; text that breaks the tag rules is dropped, not shown.
    playing("one.wav", { title: "Jazz\u202e", artist: "Station", album: "x".repeat(300) });
    expect(
      JSON.parse((await get("/data-sources/radio/now.audio/media-info")).body.toString()).tags,
    ).toEqual({
      title: "Jazz",
      artist: "Station",
      album: "Tag album",
    });

    const cover = await get("/data-sources/radio/now.audio/media-artwork");
    expect(cover.status).toBe(200);
    expect(cover.headers.get("content-type")).toBe("image/png");
    expect(cover.body.equals(COVER)).toBe(true);

    // A file without tags or a cover: the answer's words alone, and no cover.
    playing("two.wav", { title: "Answer only" });
    expect(
      JSON.parse((await get("/data-sources/radio/now.audio/media-info")).body.toString()),
    ).toEqual({
      durationSeconds: 1,
      format: { codec: "pcm", sampleRate: 8_000, channels: 1, bitrate: 128_000 },
      tags: { title: "Answer only" },
    });
    expect((await get("/data-sources/radio/now.audio/media-artwork")).status).toBe(404);
  });

  it("names the file's path in no response", () => {
    expect(seen.length).toBeGreaterThan(20);
    for (const place of [dir, realpathSync(dir), "one.wav", "two.wav", "kept.wav", "notes.md"])
      for (const response of seen) {
        expect(response.headers).not.toContain(place);
        expect(response.body).not.toContain(place);
      }
  });
});
