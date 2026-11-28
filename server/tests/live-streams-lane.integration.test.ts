/**
 * `WS /media/v1/streams/{name}` end to end: a real server with TLS, paired-device tokens, the
 * loopback RTMP ingest fed a recorded ffmpeg publish, and the owner's routes on the local socket.
 */
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { connect, createConnection, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket, type RawData } from "ws";

import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import { CLOCK_SKEW_MS } from "../src/storage/device-auth.js";
import type { DevicePublicKey, LiveStreamListResponse } from "../src/types.js";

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
            ? `${String(message.type)}:${String(message.live)}`
            : `${String(message.type)}:${String(message.reason)}`,
        );
        return;
      }
      const header = readMediaFrameHeader(bytes);
      this.entries.push(
        header.config ? "config" : `${header.keyframe ? "K" : "P"}${header.sequence}`,
      );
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
): Promise<{ status: number; body: unknown }> {
  return new Promise((resolve, reject) => {
    const req = httpsRequest(
      `https://127.0.0.1:${server.port}${path}`,
      { method, rejectUnauthorized: false, headers: { Authorization: `Bearer ${token}` } },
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
    req.end();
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

describe("live stream lane", { timeout: 30_000 }, () => {
  it("relays a publish to a paired device, and starts a late joiner at the last keyframe", async () => {
    const device = enroll(storage);
    const early = watch(device.token);
    await early.until("hello:false");

    const publisher = await publish(PUBLISH_STILL_LIVE);
    await early.until("K10");
    expect(early.entries.slice(0, 4)).toEqual(["hello:false", "state:true", "config", "K0"]);

    const late = watch(device.token);
    await late.until("K10");
    // Live, then the configuration and the cached group from its keyframe, nothing older.
    expect(late.entries.slice(0, 3)).toEqual(["hello:true", "config", "K10"]);
    expect(late.entries).not.toContain("K5");

    publisher.end();
    await late.until("state:false");
    await early.until("state:false");
  });

  it("lists streams for devices without publish URLs, and keeps adding and removing to the owner", async () => {
    const device = enroll(storage);
    const listed = await network("/media/v1/streams", device.token);
    expect(listed.status).toBe(200);
    expect(listed.body).toEqual({ streams: [{ name: "fixture", live: false, viewers: 0 }] });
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
});
