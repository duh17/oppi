/**
 * `WS /media/v1/streams/{name}` end to end: a real server with TLS, paired-device tokens, the
 * loopback RTMP ingest fed a recorded ffmpeg publish, the owner's routes on the local socket,
 * and a device's pause and resume, which outlast a restart.
 */
import { spawn } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { connect, createConnection, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket, type RawData } from "ws";

import { FlvStreamReader } from "../src/live-streams/flv-stream.js";
import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import { PushSender } from "../src/shared/push/push-sender.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import { CLOCK_SKEW_MS } from "../src/shared/storage/device-auth.js";
import type {
  DevicePublicKey,
  LiveStreamListResponse,
  LiveStreamPauseResponse,
  PinsResponse,
} from "../src/types.js";

const FIXTURE_KEY = "fixture-AAAAAAAAAAAAAAAAAAAAAA";
const PUBLISH = readFileSync(
  join(import.meta.dirname, "fixtures", "live-streams", "ffmpeg-publish-h264.bin"),
);
// The recording up to its FCUnpublish: the publisher stays connected after its last frame. The
// command's chunk starts 11 bytes before its name: an 8-byte type 1 header, then the AMF0 string
// marker and length.
const PUBLISH_STILL_LIVE = PUBLISH.subarray(0, PUBLISH.indexOf(Buffer.from("FCUnpublish")) - 11);

function enroll(storage: Storage): { id: string; token: string } {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const key: DevicePublicKey = { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
  const result = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: key,
    name: "Live stream test device",
  });
  if (!result) throw new Error("enrollment failed");
  return { id: result.deviceId, token: result.accessToken };
}

/** One lane socket: its text frames by type and its media frames by kind and sequence. */
class Watcher {
  readonly entries: string[] = [];
  /** Media bytes it got of each track, headers included. */
  audioBytes = 0;
  videoBytes = 0;
  readonly opened: Promise<void>;
  readonly closed: Promise<{ code: number; reason: string }>;
  readonly refused: Promise<number>;

  constructor(readonly ws: WebSocket) {
    let refuse: (status: number) => void = () => {};
    this.refused = new Promise((resolve) => (refuse = resolve));
    this.opened = new Promise((resolve, reject) => {
      ws.once("open", () => resolve());
      ws.once("unexpected-response", (_req, res) => {
        refuse(res.statusCode ?? 0);
        reject(new Error(`upgrade refused with ${res.statusCode}`));
      });
      ws.once("error", reject);
    });
    this.opened.catch(() => {});
    this.closed = new Promise((resolve) =>
      ws.once("close", (code, reason) => resolve({ code, reason: reason.toString() })),
    );
    ws.on("message", (data: RawData, isBinary) => {
      const bytes = Buffer.isBuffer(data) ? data : Buffer.from(data as ArrayBuffer);
      if (!isBinary) {
        const message = JSON.parse(bytes.toString("utf8")) as Record<string, unknown>;
        this.entries.push(
          message.type === "hello" || message.type === "state"
            ? `${String(message.type)}:${String(message.live)}${message.paused === true ? ":paused" : ""}`
            : message.type === "tracks"
              ? `tracks:${String(message.audio)}`
              : `${String(message.type)}:${String(message.reason)}`,
        );
        return;
      }
      const header = readMediaFrameHeader(bytes);
      if (header.codec === "aac") {
        this.audioBytes += bytes.length;
        this.entries.push(header.config ? "aconfig" : `A${header.sequence}`);
        return;
      }
      this.videoBytes += bytes.length;
      this.entries.push(
        header.config ? "config" : `${header.keyframe ? "K" : "P"}${header.sequence}`,
      );
    });
  }

  /**
   * Says which tracks this device wants, and resolves once the server has read it: a ping after
   * it is answered only after the frames before it.
   */
  async subscribe(tracks: { video?: boolean; audio?: boolean }): Promise<void> {
    this.ws.send(JSON.stringify({ type: "subscribe", ...tracks }));
    await new Promise<void>((resolve) => {
      this.ws.once("pong", () => resolve());
      this.ws.ping();
    });
  }

  async until(entry: string): Promise<void> {
    const deadline = Date.now() + 10_000;
    while (!this.entries.includes(entry)) {
      if (Date.now() > deadline) throw new Error(`no ${entry} in ${this.entries.join(" ")}`);
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
  }
}

let dataDir: string;
let storage: Storage;
let server: Server;
let ownerToken: string;
const watchers: Watcher[] = [];
const publishers: Socket[] = [];

beforeEach(async () => {
  dataDir = mkdtempSync(join(tmpdir(), "oppi-live-streams-"));
  storage = new Storage(dataDir);
  ownerToken = storage.ensurePaired();
  storage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
    features: { liveStreams: true },
    liveStreams: { rtmpPort: 0 },
  }));
  // A stream defined before start, with the key the recording publishes to.
  writeFileSync(
    join(dataDir, "live-streams.json"),
    JSON.stringify({ version: 1, streams: [{ name: "fixture", key: FIXTURE_KEY, createdAt: 1 }] }),
  );
  server = new Server(storage);
  await server.start();
}, 30_000);

afterEach(async () => {
  vi.restoreAllMocks();
  for (const watcher of watchers.splice(0)) watcher.ws.terminate();
  for (const socket of publishers.splice(0)) socket.destroy();
  await server.stop().catch(() => {});
  rmSync(dataDir, { recursive: true, force: true });
}, 30_000);

function local(
  path: string,
  method = "GET",
  body?: unknown,
): Promise<{ status: number; body: unknown }> {
  return new Promise((resolve, reject) => {
    const req = httpRequest(
      {
        socketPath: server.socketPath,
        path,
        method,
        headers: { Authorization: `Bearer ${ownerToken}`, "Content-Type": "application/json" },
      },
      (res) => {
        let text = "";
        res.on("data", (chunk: Buffer) => (text += chunk.toString("utf8")));
        res.on("end", () =>
          resolve({ status: res.statusCode ?? 0, body: text ? JSON.parse(text) : null }),
        );
      },
    );
    req.on("error", reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}

function network(
  path: string,
  token: string,
  method = "GET",
  body?: unknown,
): Promise<{ status: number; body: unknown }> {
  return new Promise((resolve, reject) => {
    const req = httpsRequest(
      `https://127.0.0.1:${server.port}${path}`,
      {
        method,
        rejectUnauthorized: false,
        headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      },
      (res) => {
        let text = "";
        res.on("data", (chunk: Buffer) => (text += chunk.toString("utf8")));
        res.on("end", () => {
          let body: unknown = text;
          try {
            body = JSON.parse(text);
          } catch {
            // Not JSON: keep the text.
          }
          resolve({ status: res.statusCode ?? 0, body });
        });
      },
    );
    req.on("error", reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}

function watch(token: string | undefined, name = "fixture"): Watcher {
  const watcher = new Watcher(
    new WebSocket(`wss://127.0.0.1:${server.port}/media/v1/streams/${name}`, {
      headers: token ? { Authorization: `Bearer ${token}` } : {},
      rejectUnauthorized: false,
    }),
  );
  watchers.push(watcher);
  return watcher;
}

/** The device's app-event stream; its text frames are listed as `<type>:<reason>`. */
function appEvents(token: string): Watcher {
  const watcher = new Watcher(
    new WebSocket(`wss://127.0.0.1:${server.port}/app/events/stream`, {
      headers: { Authorization: `Bearer ${token}` },
      rejectUnauthorized: false,
    }),
  );
  watchers.push(watcher);
  return watcher;
}

async function rtmpPort(): Promise<number> {
  const listed = (await local("/media/v1/streams")).body as LiveStreamListResponse;
  expect(listed.ingest?.listening).toBe(true);
  return listed.ingest!.port;
}

async function publish(bytes: Buffer): Promise<Socket> {
  const socket = connect(await rtmpPort(), "127.0.0.1");
  publishers.push(socket);
  socket.on("error", () => {});
  socket.on("data", () => {});
  await new Promise<void>((resolve) => socket.once("connect", () => resolve()));
  socket.write(bytes);
  return socket;
}

/** Publishes the whole recording; resolves with what the server answered once it closed. */
async function publishAndRead(bytes: Buffer): Promise<string> {
  const socket = connect(await rtmpPort(), "127.0.0.1");
  publishers.push(socket);
  socket.on("error", () => {});
  const reply: Buffer[] = [];
  socket.on("data", (data: Buffer) => reply.push(data));
  const closed = new Promise<void>((resolve) => socket.once("close", () => resolve()));
  await new Promise<void>((resolve) => socket.once("connect", () => resolve()));
  socket.end(bytes);
  await closed;
  return Buffer.concat(reply).toString("latin1");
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

describe("live stream lane", { timeout: 30_000 }, () => {
  it("relays a publish to a paired device, and starts a late joiner at the last keyframe", async () => {
    const device = enroll(storage);
    const early = watch(device.token);
    await early.until("hello:false");

    const publisher = await publish(PUBLISH_STILL_LIVE);
    await early.until("K10");
    expect(early.entries.slice(0, 5)).toEqual([
      "hello:false",
      "state:true",
      "config",
      "tracks:true",
      "K0",
    ]);

    const late = watch(device.token);
    await late.until("K10");
    // Live, then the configuration and the cached group from its keyframe, nothing older.
    expect(late.entries.slice(0, 3)).toEqual(["hello:true", "config", "K10"]);
    expect(late.entries).not.toContain("K5");

    publisher.end();
    await late.until("state:false");
    await early.until("state:false");
  });

  it("sends a device audio and video only while it asks for them", async () => {
    const device = enroll(storage);
    const listener = watch(device.token);
    const muted = watch(device.token);
    await listener.until("hello:false");
    await muted.until("hello:false");
    // The app in the background: sound, no picture.
    await listener.subscribe({ audio: true, video: false });

    await publish(PUBLISH_STILL_LIVE);
    await muted.until("P11");
    await listener.until("A10");
    expect(listener.entries.slice(0, 4)).toEqual([
      "hello:false",
      "state:true",
      "tracks:true",
      "aconfig",
    ]);
    expect(listener.videoBytes).toBe(0);
    // A device that never asked for audio gets none of it: an app that predates audio.
    expect(muted.audioBytes).toBe(0);
    expect(muted.entries.filter((entry) => entry.startsWith("A"))).toEqual([]);

    // Back in the foreground: video starts again at the configuration and the cached group.
    const heard = listener.entries.length;
    await listener.subscribe({ video: true });
    await listener.until("P11");
    expect(listener.entries.slice(heard)).toEqual(["config", "K10", "P11"]);
    // Unmuted mid-publish: the AAC configuration at once, then the live frames.
    await muted.subscribe({ audio: true });
    expect(muted.entries.at(-1)).toBe("aconfig");
  });

  it("lists streams for devices without publish URLs, and keeps adding and removing to the owner", async () => {
    const device = enroll(storage);
    const listed = await network("/media/v1/streams", device.token);
    expect(listed.status).toBe(200);
    expect(listed.body).toEqual({
      streams: [{ name: "fixture", live: false, paused: false, viewers: 0 }],
    });
    expect(JSON.stringify(listed.body)).not.toContain(FIXTURE_KEY);

    expect((await network("/media/v1/streams", device.token, "POST")).status).toBe(403);
    expect((await network("/media/v1/streams/fixture", device.token, "DELETE")).status).toBe(403);

    const created = await local("/media/v1/streams", "POST", { name: "sim" });
    expect(created.status).toBe(201);
    const url = (created.body as { stream: { url: string } }).stream.url;
    expect(url).toMatch(/^rtmp:\/\/127\.0\.0\.1:\d+\/live\/sim-[A-Za-z0-9_-]{22}$/);
    expect((await local("/media/v1/streams", "POST", { name: "sim" })).status).toBe(409);
    expect((await local("/media/v1/streams", "POST", { name: "Bad Name" })).status).toBe(400);
  });

  it("lets a device stop a stream: the publish ends, a re-publish is refused, and resume takes one again", async () => {
    const device = enroll(storage);
    const watcher = watch(device.token);
    await watcher.until("hello:false");
    const publisher = await publish(PUBLISH_STILL_LIVE);
    await watcher.until("K10");
    const events = appEvents(device.token);
    await events.until("app_events_connected:undefined");

    const paused = await network("/media/v1/streams/fixture/pause", device.token, "POST");
    expect(paused.status).toBe(200);
    // The device's answer is its own view of the stream: no publish URL, no key.
    const expected: LiveStreamPauseResponse = {
      stream: { name: "fixture", live: false, paused: true, viewers: 1 },
    };
    expect(paused.body).toEqual(expected);
    expect(JSON.stringify(paused.body)).not.toContain(FIXTURE_KEY);
    // The publish ended: the producer's connection drops, and its viewer hears one change.
    expect(await closesWithin(publisher, 2_000)).toBe(true);
    await watcher.until("state:false:paused");
    expect(watcher.entries.filter((entry) => entry.startsWith("state:"))).toEqual([
      "state:true",
      "state:false:paused",
    ]);
    // Apps showing the stream's state elsewhere (a pin) hear that the list changed.
    await events.until("live_streams_changed:undefined");

    // A producer retrying is refused, and its viewer sees nothing of it.
    const refused = await publishAndRead(PUBLISH);
    expect(refused).toContain("NetStream.Publish.Denied");
    expect(refused).not.toContain("NetStream.Publish.Start");
    const listed = (await network("/media/v1/streams", device.token))
      .body as LiveStreamListResponse;
    expect(listed.streams).toEqual([{ name: "fixture", live: false, paused: true, viewers: 1 }]);
    expect(watcher.entries.at(-1)).toBe("state:false:paused");

    // A device still adds and removes nothing, and never reads the owner's list.
    expect((await network("/media/v1/streams", device.token, "POST", { name: "x" })).status).toBe(
      403,
    );
    expect((await network("/media/v1/streams/fixture", device.token, "DELETE")).status).toBe(403);
    expect((await network("/media/v1/streams/nothing/pause", device.token, "POST")).status).toBe(
      404,
    );

    const resumed = await network("/media/v1/streams/fixture/resume", device.token, "POST");
    expect(resumed.status).toBe(200);
    await watcher.until("state:false");
    await publish(PUBLISH_STILL_LIVE);
    await watcher.until("state:true");
    await watcher.until("K10");
  });

  it("keeps a stream paused across a restart, until it is resumed", async () => {
    expect((await local("/media/v1/streams/fixture/pause", "POST")).status).toBe(200);
    // The owner's answer carries the publish URL, as the owner's list does.
    expect((await local("/media/v1/streams")).body).toMatchObject({
      streams: [{ name: "fixture", paused: true, url: expect.stringContaining(FIXTURE_KEY) }],
    });

    await server.stop();
    server = new Server(storage);
    await server.start();

    const device = enroll(storage);
    const watcher = watch(device.token);
    await watcher.until("hello:false:paused");
    expect(await publishAndRead(PUBLISH)).toContain("NetStream.Publish.Denied");

    expect((await local("/media/v1/streams/fixture/resume", "POST")).status).toBe(200);
    await watcher.until("state:false");
    await publish(PUBLISH_STILL_LIVE);
    await watcher.until("K10");
  });

  it("pins a stream like any place, and its pin reads missing once the stream is removed", async () => {
    const device = enroll(storage);
    const added = await network("/pins", device.token, "POST", {
      target: { kind: "stream", name: "fixture" },
    });
    expect(added.status).toBe(200);
    expect((added.body as PinsResponse).pins).toMatchObject([
      { target: { kind: "stream", name: "fixture" }, status: "ok" },
    ]);
    const unknown = await network("/pins", device.token, "POST", {
      target: { kind: "stream", name: "nothing" },
    });
    expect(unknown.status).toBe(404);

    expect((await local("/media/v1/streams/fixture", "DELETE")).status).toBe(200);
    const listed = (await network("/pins", device.token)).body as PinsResponse;
    expect(listed.pins).toMatchObject([
      { target: { kind: "stream", name: "fixture" }, status: "missing" },
    ]);
  });

  it("refuses the upgrade to anyone but a paired device of a defined stream while the switch is on", async () => {
    const device = enroll(storage);
    expect(await watch(undefined).refused).toBe(401);
    expect(await watch("at_not-a-real-token").refused).toBe(401);
    expect(await watch(device.token, "nothing-here").refused).toBe(404);

    // The owner token, on the owner's own socket, is refused like an unknown stream: agents on
    // this Mac can reach it.
    const owner = new Watcher(
      new WebSocket("ws://localhost/media/v1/streams/fixture", {
        headers: { Authorization: `Bearer ${ownerToken}` },
        createConnection: () => createConnection(server.socketPath),
      }),
    );
    watchers.push(owner);
    expect(await owner.refused).toBe(404);

    storage.mutateConfig(() => ({
      authAccessTokens: (storage.getConfig().authAccessTokens ?? []).map((token) => ({
        ...token,
        expiresAt: Date.now() - CLOCK_SKEW_MS - 1,
      })),
    }));
    expect(await watch(device.token).refused).toBe(401);

    const fresh = enroll(storage);
    expect((await local("/server/features", "PUT", { liveStreams: false })).status).toBe(200);
    expect(await watch(fresh.token).refused).toBe(404);
  });

  it("closes a revoked device's stream", async () => {
    const device = enroll(storage);
    const watcher = watch(device.token);
    await watcher.until("hello:false");
    expect((await local(`/auth/devices/${device.id}`, "DELETE")).status).toBe(200);
    expect((await watcher.closed).code).toBe(1008);
  });

  it("ends viewers for good when the switch goes off or the stream is removed", async () => {
    const device = enroll(storage);
    expect((await local("/media/v1/streams", "POST", { name: "sim" })).status).toBe(201);
    const fixture = watch(device.token);
    const sim = watch(device.token, "sim");
    await fixture.until("hello:false");
    await sim.until("hello:false");

    expect((await local("/media/v1/streams/sim", "DELETE")).status).toBe(200);
    await sim.until("ended:removed");
    expect((await sim.closed).code).toBe(1000);

    expect((await local("/server/features", "PUT", { liveStreams: false })).status).toBe(200);
    await fixture.until("ended:off");
    expect((await fixture.closed).code).toBe(1000);
    const listed = (await local("/media/v1/streams")).body as LiveStreamListResponse;
    expect(listed.ingest).toMatchObject({ enabled: false, listening: false });
  });

  it("reads a publish as FLV on the local socket, from its last keyframe to its end", async () => {
    const publisher = await publish(PUBLISH_STILL_LIVE);
    const device = enroll(storage);
    const watcher = watch(device.token);
    await watcher.until("K10");

    const read = localRead("fixture");
    expect(await read.status).toBe(200);
    await read.until("K");
    // Local readers are counted apart from the devices watching.
    const listed = (await local("/media/v1/streams")).body as LiveStreamListResponse;
    expect(listed.streams).toMatchObject([{ name: "fixture", viewers: 1, readers: 1 }]);
    expect(
      ((await network("/media/v1/streams", device.token)).body as LiveStreamListResponse).streams,
    ).toEqual([{ name: "fixture", live: true, paused: false, codec: "h264", viewers: 1 }]);

    publisher.end();
    const ended = await read.ended;
    expect(ended.trailer).toBe("ended");
    // Joined late: the configurations, then the cached group from its keyframe, with its sound.
    expect(ended.tags.slice(0, 2)).toEqual(["config", "aconfig"]);
    expect(ended.tags[2]).toMatch(/^K/);
    expect(ended.tags.filter((tag) => tag.startsWith("K"))).toHaveLength(1);
    expect(ended.tags.filter((tag) => tag.startsWith("A")).length).toBeGreaterThan(0);
  });

  it("says who started a stream and its publish, and tells the owner once of a session's", async () => {
    const session = storage.createSession("Simulator QA", "faux/faux-1");
    const device = enroll(storage);
    storage.setPushRegistration({
      deviceId: device.id,
      keyId: "kid-phone",
      publicKey: "public-key",
      sendToken: "osp1.r_a.p_a.secret-a",
      registeredAt: 1,
      events: ["blocked", "live_stream_started"],
      suites: ["aes-256-gcm"],
    });
    // The relay is never called: what the server hands the push sender is the alert.
    const send = vi.spyOn(PushSender.prototype, "send").mockResolvedValue({ status: "delivered" });
    const streamAlerts = () =>
      send.mock.calls
        .map(([, notification]) => notification)
        .filter((notification) => notification.event === "live_stream_started");

    // `oppi stream add` from a session's tool call: the CLI sends the session it runs in.
    const created = await local("/media/v1/streams", "POST", {
      name: "sim",
      callerSessionId: session.id,
    });
    expect(created.status).toBe(201);
    const bySession = { kind: "session", sessionId: session.id, sessionName: "Simulator QA" };
    expect(created.body).toMatchObject({ stream: { name: "sim", origin: bySession } });
    // From a plain terminal it is the owner's.
    expect((await local("/media/v1/streams", "POST", { name: "desk" })).status).toBe(201);
    const listed = (await network("/media/v1/streams", device.token))
      .body as LiveStreamListResponse;
    expect(listed.streams).toEqual([
      { name: "fixture", live: false, paused: false, viewers: 0 },
      { name: "sim", live: false, paused: false, viewers: 0, origin: bySession },
      { name: "desk", live: false, paused: false, viewers: 0, origin: { kind: "owner" } },
    ]);

    // The recording publishes to `fixture`'s key: make it a stream that session added.
    await server.stop();
    writeFileSync(
      join(dataDir, "live-streams.json"),
      JSON.stringify({
        version: 1,
        streams: [
          {
            name: "fixture",
            key: FIXTURE_KEY,
            createdAt: 1,
            origin: { kind: "session", sessionId: session.id },
          },
        ],
      }),
    );
    server = new Server(storage);
    await server.start();

    const watcher = watch(device.token);
    await watcher.until("hello:false");
    const first = await publish(PUBLISH_STILL_LIVE);
    await watcher.until("K10");
    expect(
      ((await network("/media/v1/streams", device.token)).body as LiveStreamListResponse).streams,
    ).toEqual([
      {
        name: "fixture",
        live: true,
        paused: false,
        codec: "h264",
        viewers: 1,
        origin: bySession,
        publisher: bySession,
      },
    ]);
    await vi.waitFor(() => expect(streamAlerts()).toHaveLength(1));
    expect(streamAlerts()[0]).toMatchObject({
      title: "Live Stream Started",
      body: "Simulator QA started streaming fixture",
      sessionId: session.id,
      subtitle: "Simulator QA",
    });

    // The producer reconnects: the same start, no second alert.
    first.end();
    await watcher.until("state:false");
    await publish(PUBLISH_STILL_LIVE);
    await watcher.until("state:true");
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect(streamAlerts()).toHaveLength(1);
  });

  it("prints the watchers as devices come and go through oppi stream watch, and exits 1 when the server stops", async () => {
    const cli = spawn("bun", ["src/cli.ts", "stream", "watch", "fixture"], {
      cwd: join(import.meta.dirname, ".."),
      env: { ...process.env, OPPI_DATA_DIR: dataDir },
      stdio: ["ignore", "pipe", "pipe"],
    });
    const exit = new Promise<number | null>((resolve) => cli.on("close", resolve));
    let stdout = "";
    let stderr = "";
    cli.stdout.setEncoding("utf8").on("data", (text: string) => (stdout += text));
    cli.stderr.setEncoding("utf8").on("data", (text: string) => (stderr += text));
    const lines = () =>
      stdout
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line) as unknown);
    const until = async (count: number): Promise<void> => {
      const deadline = Date.now() + 15_000;
      while (lines().length < count) {
        if (Date.now() > deadline) throw new Error(`${count} lines? ${stdout} ${stderr}`);
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
    };

    await until(1);
    const device = enroll(storage);
    const watcher = watch(device.token);
    await watcher.until("hello:false");
    await until(2);
    watcher.ws.close();
    await until(3);
    expect(lines()).toEqual([
      { name: "fixture", watchers: 0 },
      { name: "fixture", watchers: 1 },
      { name: "fixture", watchers: 0 },
    ]);

    // A producer idling on it learns the server went away, and goes back to running.
    await server.stop();
    expect(await exit).toBe(1);
    expect(stderr).toContain("The watch of fixture ended");
  });

  it("streams the watchers to the owner only, of a stream that exists while the switch is on", async () => {
    const device = enroll(storage);
    expect((await network("/media/v1/streams/fixture/watchers", device.token)).status).toBe(404);
    expect((await local("/media/v1/streams/nothing/watchers")).status).toBe(404);
    expect((await local("/server/features", "PUT", { liveStreams: false })).status).toBe(200);
    expect((await local("/media/v1/streams/fixture/watchers")).status).toBe(404);
  });

  it("refuses a read anywhere but the owner's local socket", async () => {
    const device = enroll(storage);
    expect((await network("/media/v1/streams/fixture/flv", device.token)).status).toBe(404);
    // The owner token never works over the network at all.
    expect((await network("/media/v1/streams/fixture/flv", ownerToken)).status).toBe(401);
    // On the local socket, an unknown stream and the switch off say so.
    expect(await localRead("nothing").status).toBe(404);
    expect((await local("/server/features", "PUT", { liveStreams: false })).status).toBe(200);
    expect(await localRead("fixture").status).toBe(404);
  });
});

/** A local read: its status, the FLV tags it got so far, and how it ended. */
function localRead(name: string): {
  status: Promise<number>;
  until(prefix: string): Promise<void>;
  ended: Promise<{ trailer: string | undefined; tags: string[] }>;
} {
  const tags: string[] = [];
  const reader = new FlvStreamReader({
    name,
    config: () => tags.push("config"),
    frame: (_codec, keyframe, dts) => tags.push(`${keyframe ? "K" : "P"}${dts}`),
    audioConfig: () => tags.push("aconfig"),
    audioFrame: (_codec, dts) => tags.push(`A${dts}`),
    audioRefused: (detail) => tags.push(`refused:${detail}`),
    end: () => {},
  });
  let settleStatus: (status: number) => void = () => {};
  const status = new Promise<number>((resolve) => (settleStatus = resolve));
  const ended = new Promise<{ trailer: string | undefined; tags: string[] }>((resolve, reject) => {
    const req = httpRequest(
      {
        socketPath: server.socketPath,
        path: `/media/v1/streams/${name}/flv`,
        headers: { Authorization: `Bearer ${ownerToken}` },
      },
      (res) => {
        settleStatus(res.statusCode ?? 0);
        res.on("data", (chunk: Buffer) => {
          if (res.statusCode === 200) reader.write(chunk);
        });
        res.on("end", () => {
          const trailer = res.trailers["x-oppi-read-end"];
          resolve({ trailer, tags });
        });
      },
    );
    req.on("error", reject);
    req.end();
  });
  ended.catch(() => {});
  return {
    status,
    ended,
    async until(prefix) {
      const deadline = Date.now() + 10_000;
      while (!tags.some((tag) => tag.startsWith(prefix))) {
        if (Date.now() > deadline) throw new Error(`no ${prefix} in ${tags.join(" ")}`);
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
    },
  };
}
