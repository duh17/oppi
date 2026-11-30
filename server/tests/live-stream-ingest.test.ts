import { readFileSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { networkInterfaces } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";

// One test reads the refusal log from stderr. The pre-commit hook runs with
// OPPI_LOG_LEVEL=error and loggers bind their level at import, so set it before imports.
vi.hoisted(() => {
  process.env.OPPI_LOG_LEVEL = "info";
});

import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import { LiveStreamRelay, type ViewerSocket } from "../src/live-streams/relay.js";
import {
  isLoopbackAddress,
  REFUSAL_LOG_INTERVAL_MS,
  RtmpIngest,
} from "../src/live-streams/rtmp-ingest.js";
import { ServerTelemetry } from "../src/telemetry/server-telemetry.js";
import type { TelemetryEventRecord } from "../src/types.js";

/**
 * Publishes recorded from real ffmpeg 9.0.2 (`-f flv rtmp://…/live/<key>`), client to server: the
 * handshake, connect, releaseStream, FCPublish, createStream, publish, `@setDataFrame`, AAC audio,
 * 12 video frames with a keyframe every 5, then FCUnpublish and deleteStream. H.264 is a legacy
 * AVC tag; HEVC is Enhanced RTMP (`hvc1`). The server's answers are not in the files: replaying
 * them works because the server checks nothing in C2.
 */
const FIXTURES = join(import.meta.dirname, "fixtures", "live-streams");
const FIXTURE_KEY = "fixture-AAAAAAAAAAAAAAAAAAAAAA";
const H264_PUBLISH = readFileSync(join(FIXTURES, "ffmpeg-publish-h264.bin"));
// The recording up to its FCUnpublish: the publisher stays connected after its last frame. The
// command's chunk starts 11 bytes before its name: an 8-byte type 1 header, then the AMF0 string
// marker and length.
const H264_STILL_LIVE = H264_PUBLISH.subarray(
  0,
  H264_PUBLISH.indexOf(Buffer.from("FCUnpublish")) - 11,
);
/** C0, C1 and C2: the server checks only C0's version. */
const HANDSHAKE = Buffer.concat([Buffer.from([3]), Buffer.alloc(2 * 1536)]);

/**
 * One RTMP message: a type 0 header naming `length` bytes (the payload's own by default), then
 * as much of `payload` as is given, in chunks of `chunkSize` behind type 3 headers.
 */
function rtmpMessage(
  csid: number,
  typeId: number,
  payload: Buffer,
  options: { length?: number; chunkSize?: number; streamId?: number; timestamp?: number } = {},
): Buffer {
  const header = Buffer.alloc(12);
  header[0] = csid;
  header.writeUIntBE(options.timestamp ?? 0, 1, 3);
  header.writeUIntBE(options.length ?? payload.length, 4, 3);
  header[7] = typeId;
  header.writeUInt32LE(options.streamId ?? 0, 8);
  const chunkSize = options.chunkSize ?? 128;
  const parts = [header];
  for (let offset = 0; offset < payload.length; offset += chunkSize) {
    if (offset > 0) parts.push(Buffer.from([0xc0 | csid]));
    parts.push(payload.subarray(offset, offset + chunkSize));
  }
  return Buffer.concat(parts);
}

class Viewer implements ViewerSocket {
  readyState = 1;
  bufferedAmount = 0;
  readonly sent: (Buffer | string)[] = [];
  private waiters: (() => void)[] = [];

  send(data: Buffer | string): void {
    this.sent.push(data);
    for (const wake of this.waiters.splice(0)) wake();
  }

  close(): void {
    this.readyState = 3;
  }

  log(): string[] {
    return this.sent.map((item) => {
      if (typeof item === "string") {
        const message = JSON.parse(item) as { type: string; live?: boolean };
        return message.type === "state" ? `state:${message.live}` : message.type;
      }
      const header = readMediaFrameHeader(item);
      if (header.config) return `config:${header.codec}`;
      if (header.codec === "aac") return `A${header.sequence}`;
      return `${header.keyframe ? "K" : "P"}${header.sequence}`;
    });
  }

  media(): Buffer[] {
    return this.sent.filter((item): item is Buffer => typeof item !== "string");
  }

  async until(entry: string): Promise<void> {
    const deadline = Date.now() + 5_000;
    while (!this.log().includes(entry)) {
      if (Date.now() > deadline) throw new Error(`no ${entry} in ${this.log().join(" ")}`);
      await new Promise<void>((resolve) => {
        this.waiters.push(resolve);
        setTimeout(resolve, 50);
      });
    }
  }
}

const ingests: RtmpIngest[] = [];
const sockets: Socket[] = [];
afterEach(async () => {
  for (const socket of sockets.splice(0)) socket.destroy();
  await Promise.all(ingests.splice(0).map((ingest) => ingest.close()));
});

async function startIngest(
  key: string,
  metrics?: ServerTelemetry,
): Promise<{ relay: LiveStreamRelay; port: number }> {
  const relay = new LiveStreamRelay({ metrics });
  relay.define([{ name: "fixture", key }]);
  const ingest = new RtmpIngest(relay, { metrics });
  ingests.push(ingest);
  return { relay, port: await ingest.listen(0) };
}

/** Opens a connection and sends `bytes` at once; the connection stays open. */
async function send(port: number, bytes: Buffer): Promise<Socket> {
  const socket = connect(port, "127.0.0.1");
  sockets.push(socket);
  socket.on("data", () => {});
  socket.on("error", () => {});
  await new Promise<void>((resolve) => socket.once("connect", () => resolve()));
  socket.write(bytes);
  return socket;
}

/** Whether the server closes `socket` within `ms`. */
function closesWithin(socket: Socket, ms: number): Promise<boolean> {
  if (socket.destroyed) return Promise.resolve(true);
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve(false), ms);
    socket.once("close", () => {
      clearTimeout(timer);
      resolve(true);
    });
  });
}

/** Sends `bytes` in pieces of 1 to 700 bytes, one per turn of the event loop; resolves with the reply once the server closes. */
async function replay(port: number, bytes: Buffer): Promise<Buffer> {
  const socket = connect(port, "127.0.0.1");
  sockets.push(socket);
  socket.setNoDelay(true);
  const reply: Buffer[] = [];
  socket.on("data", (data: Buffer) => reply.push(data));
  const closed = new Promise<void>((resolve) => socket.on("close", () => resolve()));
  socket.on("error", () => {});
  await new Promise<void>((resolve) => socket.once("connect", () => resolve()));
  let offset = 0;
  let size = 1;
  while (offset < bytes.length && !socket.destroyed) {
    socket.write(bytes.subarray(offset, offset + size));
    offset += size;
    size = (size * 37 + 11) % 700 || 1;
    await new Promise((resolve) => setImmediate(resolve));
  }
  socket.end();
  await closed;
  return Buffer.concat(reply);
}

describe("RTMP ingest", () => {
  it("relays a real ffmpeg H.264 publish: configuration, then keyframe-led groups", async () => {
    const { relay, port } = await startIngest(FIXTURE_KEY);
    const viewer = new Viewer();
    relay.watch("fixture", viewer);

    const reply = await replay(port, readFileSync(join(FIXTURES, "ffmpeg-publish-h264.bin")));
    await viewer.until("state:false");

    expect(reply.toString("latin1")).toContain("NetConnection.Connect.Success");
    expect(reply.toString("latin1")).toContain("NetStream.Publish.Start");
    // A viewer that never subscribed to audio, as an app that predates it: video only.
    expect(viewer.log()).toEqual([
      "hello",
      "state:true",
      "config:h264",
      "tracks",
      "K0",
      "P1",
      "P2",
      "P3",
      "P4",
      "K5",
      "P6",
      "P7",
      "P8",
      "P9",
      "K10",
      "P11",
      "state:false",
    ]);
    const [config, first, second] = viewer.media();
    // An avcC record: version 1, then profile, compatibility and level of the SPS.
    const record = config!.subarray(readMediaFrameHeader(config!).payloadOffset);
    expect(record[0]).toBe(1);
    expect(record.length).toBe(39);
    // Access units are NAL units with 4-byte lengths that add up to the payload.
    const unit = first!.subarray(readMediaFrameHeader(first!).payloadOffset);
    let offset = 0;
    while (offset < unit.length) offset += 4 + unit.readUInt32BE(offset);
    expect(offset).toBe(unit.length);
    // The publisher's clock, 100 ms a frame at 10 fps.
    expect(readMediaFrameHeader(second!).dts - readMediaFrameHeader(first!).dts).toBe(100);
  });

  it("relays a real ffmpeg HEVC publish over Enhanced RTMP", async () => {
    const { relay, port } = await startIngest(FIXTURE_KEY);
    const viewer = new Viewer();
    relay.watch("fixture", viewer);

    await replay(port, readFileSync(join(FIXTURES, "ffmpeg-publish-hevc.bin")));
    await viewer.until("state:false");

    const log = viewer.log();
    expect(log.slice(0, 5)).toEqual(["hello", "state:true", "config:hevc", "tracks", "K0"]);
    expect(log.filter((entry) => entry.startsWith("K"))).toEqual(["K0", "K5", "K10"]);
    const config = viewer.media()[0]!;
    expect(readMediaFrameHeader(config).codec).toBe("hevc");
    // An hvcC record starts with configurationVersion 1.
    expect(config[readMediaFrameHeader(config).payloadOffset]).toBe(1);
    expect(relay.list()).toEqual([{ name: "fixture", live: false, paused: false, viewers: 1 }]);
  });

  it("relays a real ffmpeg publish's AAC to a viewer that subscribed, interleaved with its video", async () => {
    const { relay, port } = await startIngest(FIXTURE_KEY);
    const viewer = new Viewer();
    relay.watch("fixture", viewer);
    relay.subscribe("fixture", viewer, { audio: true });

    await replay(port, H264_PUBLISH);
    await viewer.until("state:false");

    const log = viewer.log();
    expect(log.slice(0, 6)).toEqual([
      "hello",
      "state:true",
      "config:h264",
      "tracks",
      "config:aac",
      "A0",
    ]);
    expect(log.filter((entry) => /^K|^P/.test(entry))).toHaveLength(12);
    const audio = viewer.media().filter((frame) => readMediaFrameHeader(frame).codec === "aac");
    const [config, ...frames] = audio;
    // An AudioSpecificConfig of AAC-LC: object type 2 in its first five bits.
    expect(config![readMediaFrameHeader(config!).payloadOffset]! >> 3).toBe(2);
    expect(frames.length).toBeGreaterThan(10);
    // Every frame counts on in its own track, on the publisher's clock with the video.
    expect(frames.map((frame) => readMediaFrameHeader(frame).sequence)).toEqual(
      frames.map((_, index) => index),
    );
    const times = frames.map((frame) => readMediaFrameHeader(frame).dts);
    expect(times).toEqual([...times].sort((a, b) => a - b));
  });

  it("refuses a publish whose key names no stream and drops the connection", async () => {
    const { relay, port } = await startIngest("fixture-BBBBBBBBBBBBBBBBBBBBBB");
    const viewer = new Viewer();
    relay.watch("fixture", viewer);

    const reply = await replay(port, readFileSync(join(FIXTURES, "ffmpeg-publish-h264.bin")));

    expect(reply.toString("latin1")).toContain("NetStream.Publish.BadName");
    expect(reply.toString("latin1")).not.toContain("NetStream.Publish.Start");
    expect(viewer.log()).toEqual(["hello"]);
  });

  it("refuses a paused stream's producer every time, and logs it once a minute without the key", async () => {
    const clock = { now: 1_000_000 };
    const relay = new LiveStreamRelay();
    relay.define([{ name: "fixture", key: FIXTURE_KEY, paused: true }]);
    const ingest = new RtmpIngest(relay, { now: () => clock.now });
    ingests.push(ingest);
    const port = await ingest.listen(0);
    const viewer = new Viewer();
    relay.watch("fixture", viewer);

    const stderr = vi.spyOn(process.stderr, "write").mockImplementation(() => true);
    let logged: string[];
    try {
      // A producer in a retry loop: refused each time, before any frame reaches a viewer.
      for (let attempt = 0; attempt < 3; attempt++) {
        const reply = (await replay(port, H264_PUBLISH)).toString("latin1");
        expect(reply).toContain("NetStream.Publish.Denied");
        expect(reply).toContain("Stream fixture is paused");
        expect(reply).not.toContain("NetStream.Publish.Start");
      }
      clock.now += REFUSAL_LOG_INTERVAL_MS;
      await replay(port, H264_PUBLISH);
      logged = stderr.mock.calls.map(([line]) => String(line));
    } finally {
      stderr.mockRestore();
    }
    const refusals = logged.filter((line) => line.includes("live_stream.publish_refused"));
    expect(refusals.map((line) => JSON.parse(line) as Record<string, unknown>)).toMatchObject([
      { reason: "paused", stream: "fixture" },
      { reason: "paused", stream: "fixture", notLogged: 2 },
    ]);
    expect(logged.join("")).not.toContain(FIXTURE_KEY);
    expect(viewer.log()).toEqual(["hello"]);

    // Resumed, the same producer publishes.
    relay.define([{ name: "fixture", key: FIXTURE_KEY }]);
    await replay(port, H264_PUBLISH);
    await viewer.until("K10");
  });

  it("drops a connection that names or holds more than a command's worth before it publishes", async () => {
    const { port } = await startIngest(FIXTURE_KEY);
    // A header naming a megabyte, with none of it sent: nothing is set aside for it.
    const named = await send(
      port,
      Buffer.concat([HANDSHAKE, rtmpMessage(3, 20, Buffer.alloc(128), { length: 1024 * 1024 })]),
    );
    // Messages that each stay short of the limit but are held, unfinished, together past it.
    const held = await send(
      port,
      Buffer.concat([
        HANDSHAKE,
        ...[3, 4, 5].map((csid) =>
          rtmpMessage(csid, 20, Buffer.alloc(40 * 1024), { length: 48 * 1024 }),
        ),
      ]),
    );
    // Well before any deadline: the bytes alone end them.
    expect(await closesWithin(named, 1_000)).toBe(true);
    expect(await closesWithin(held, 1_000)).toBe(true);
  });

  it("takes a keyframe far larger than that once it publishes", async () => {
    const { relay, port } = await startIngest(FIXTURE_KEY);
    const viewer = new Viewer();
    relay.watch("fixture", viewer);
    const socket = await send(port, H264_STILL_LIVE);
    await viewer.until("K10");

    // A scene change at a phone's resolution: one 400 KB IDR, as a legacy AVC NALU tag.
    const idr = Buffer.alloc(400_000, 0x5a);
    idr.writeUInt32BE(idr.length - 4, 0);
    idr[4] = 0x65;
    const chunkSize = Buffer.alloc(4);
    chunkSize.writeUInt32BE(64 * 1024);
    socket.write(
      Buffer.concat([
        rtmpMessage(2, 1, chunkSize),
        rtmpMessage(10, 9, Buffer.concat([Buffer.from([0x17, 1, 0, 0, 0]), idr]), {
          chunkSize: 64 * 1024,
          streamId: 1,
          timestamp: 2_000,
        }),
      ]),
    );
    await viewer.until("K12");

    const keyframe = viewer.media().at(-1)!;
    expect(keyframe.subarray(readMediaFrameHeader(keyframe).payloadOffset)).toEqual(idr);
  });

  it("records a publish's end and each refused connection by reason", async () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    const { port } = await startIngest(FIXTURE_KEY, metrics);
    const other = await startIngest("fixture-BBBBBBBBBBBBBBBBBBBBBB", metrics);

    await replay(port, H264_PUBLISH);
    await replay(other.port, H264_PUBLISH);
    await replay(port, Buffer.from("GET / HTTP/1.1\r\nHost: x\r\n\r\n".padEnd(2000, "x")));
    metrics.flush();

    expect(written.map((record) => [record.name, record.tags])).toEqual([
      [
        "server.live_stream_publish",
        { reason: "publisher_left", ingest: "rtmp", video_codec: "h264", stream_audio: "aac" },
      ],
      ["server.live_stream_refused", { reason: "unknown_key", ingest: "rtmp" }],
      ["server.live_stream_refused", { reason: "protocol_error", ingest: "rtmp" }],
    ]);
    expect(written[0]?.fields.frames).toBe(12);
  });

  it("drops a connection that does not speak RTMP and keeps listening", async () => {
    const { relay, port } = await startIngest(FIXTURE_KEY);
    const reply = await replay(
      port,
      Buffer.from("GET / HTTP/1.1\r\nHost: x\r\n\r\n".padEnd(2000, "x")),
    );
    expect(reply.length).toBe(0);

    const viewer = new Viewer();
    relay.watch("fixture", viewer);
    await replay(port, readFileSync(join(FIXTURES, "ffmpeg-publish-h264.bin")));
    await viewer.until("state:false");
    expect(viewer.log()).toContain("K10");
  });

  it("listens on loopback only", async () => {
    const { port } = await startIngest(FIXTURE_KEY);
    const outside = Object.values(networkInterfaces())
      .flat()
      .filter((address) => address && address.family === "IPv4" && !address.internal)
      .map((address) => address!.address);
    // Bound to every address, a connection to this machine's own address would open at once; it
    // is refused, or dropped by a firewall, instead.
    const reached = await Promise.all(
      outside.map(
        (address) =>
          new Promise<string | undefined>((resolve) => {
            const socket = connect(port, address);
            sockets.push(socket);
            socket.once("connect", () => resolve(address));
            socket.once("error", () => resolve(undefined));
            setTimeout(() => resolve(undefined), 1_000);
          }),
      ),
    );
    expect(reached.filter(Boolean)).toEqual([]);
    expect(isLoopbackAddress("127.0.0.1")).toBe(true);
    expect(isLoopbackAddress("::ffff:127.0.0.1")).toBe(true);
    expect(isLoopbackAddress("::1")).toBe(true);
    expect(isLoopbackAddress("::ffff:192.168.1.20")).toBe(false);
    expect(isLoopbackAddress("10.0.0.1")).toBe(false);
    expect(isLoopbackAddress(undefined)).toBe(false);
  });
});
