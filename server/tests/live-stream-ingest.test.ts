import { readFileSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { networkInterfaces } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import { LiveStreamRelay, type ViewerSocket } from "../src/live-streams/relay.js";
import { isLoopbackAddress, RtmpIngest } from "../src/live-streams/rtmp-ingest.js";

/**
 * Publishes recorded from real ffmpeg 9.0.2 (`-f flv rtmp://…/live/<key>`), client to server: the
 * handshake, connect, releaseStream, FCPublish, createStream, publish, `@setDataFrame`, AAC audio,
 * 12 video frames with a keyframe every 5, then FCUnpublish and deleteStream. H.264 is a legacy
 * AVC tag; HEVC is Enhanced RTMP (`hvc1`). The server's answers are not in the files: replaying
 * them works because the server checks nothing in C2.
 */
const FIXTURES = join(import.meta.dirname, "fixtures", "live-streams");
const FIXTURE_KEY = "fixture-AAAAAAAAAAAAAAAAAAAAAA";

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
      return header.config
        ? `config:${header.codec}`
        : `${header.keyframe ? "K" : "P"}${header.sequence}`;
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

async function startIngest(key: string): Promise<{ relay: LiveStreamRelay; port: number }> {
  const relay = new LiveStreamRelay();
  relay.define([{ name: "fixture", key }]);
  const ingest = new RtmpIngest(relay);
  ingests.push(ingest);
  return { relay, port: await ingest.listen(0) };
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
    expect(viewer.log()).toEqual([
      "hello",
      "state:true",
      "config:h264",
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
    expect(log.slice(0, 4)).toEqual(["hello", "state:true", "config:hevc", "K0"]);
    expect(log.filter((entry) => entry.startsWith("K"))).toEqual(["K0", "K5", "K10"]);
    const config = viewer.media()[0]!;
    expect(readMediaFrameHeader(config).codec).toBe("hevc");
    // An hvcC record starts with configurationVersion 1.
    expect(config[readMediaFrameHeader(config).payloadOffset]).toBe(1);
    expect(relay.list()).toEqual([{ name: "fixture", live: false, viewers: 1 }]);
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
