/**
 * A restarted server listens before it brings back the sessions that were open, and a client
 * that opens one of them gets it back first: a real `Server` over its network listener, with
 * durable sessions and a faux provider.
 */
import { generateKeyPairSync } from "node:crypto";
import { rmSync } from "node:fs";
import { join } from "node:path";
import { afterAll, afterEach, beforeAll, beforeEach, expect, it, vi } from "vitest";
import { WebSocket, type RawData } from "ws";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  type FauxProviderHandle,
} from "@earendil-works/pi-ai/providers/faux";

import { runSessionWatch } from "../src/cli/commands/session-watch.js";
import { DurableHarness } from "../src/durable-harness.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import type { Session, Workspace } from "../src/types.js";
import { featuresOn } from "./harness/durable-features.js";
import { makeTempDir } from "./harness/temp-dir.js";

type Frame = Record<string, unknown> & { type: string };

let dataDir: string;
let token: string;
let workspace: Workspace;
let faux: FauxProviderHandle;
const servers: Server[] = [];
const sockets: WebSocket[] = [];
let previousTls: string | undefined;
let previousAgentDir: string | undefined;

beforeAll(() => {
  previousTls = process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
});
afterAll(() => {
  if (previousTls === undefined) delete process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  else process.env.NODE_TLS_REJECT_UNAUTHORIZED = previousTls;
});

beforeEach(async () => {
  dataDir = makeTempDir("oppi-startup-restore-");
  previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  process.env.PI_CODING_AGENT_DIR = join(dataDir, "agent");
  const models = await ModelRuntime.create({
    authPath: join(dataDir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dataDir, "models-cache.json"),
    refreshOnCreate: false,
  });
  // Slow enough that a stopped server leaves the turn mid-stream, as a real model call would.
  faux = fauxProvider({ tokensPerSecond: 5, tokenSize: { min: 1, max: 1 } });
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });
  vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
  vi.spyOn(SettingsManager, "create").mockImplementation(() =>
    SettingsManager.inMemory({ defaultProvider: "faux", defaultModel: "faux-1" }),
  );
  const storage = new Storage(dataDir);
  storage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
    experimental: { serverDurable: true, durableExtensions: featuresOn() },
  }));
  storage.ensurePaired();
  token = enrollTestDevice(storage);
  workspace = storage.createWorkspace({ name: "Startup restore", hostMount: dataDir });
}, 60_000);

afterEach(async () => {
  for (const ws of sockets.splice(0)) ws.terminate();
  for (const server of servers.splice(0)) await server.stop().catch(() => {});
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
  rmSync(dataDir, { recursive: true, force: true });
}, 60_000);

function enrollTestDevice(target: Storage): string {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const result = target.enrollViaPairing(target.issuePairingToken(), {
    name: "startup-restore-test",
    publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
  });
  if (!result) throw new Error("test device enrollment failed");
  return result.accessToken;
}

async function callServer<T>(
  server: Server,
  path: string,
  init?: { method?: string; body?: unknown },
): Promise<T> {
  const res = await fetch(`https://127.0.0.1:${server.port}${path}`, {
    method: init?.method ?? "GET",
    headers: {
      Authorization: `Bearer ${token}`,
      ...(init?.body === undefined ? {} : { "Content-Type": "application/json" }),
    },
    ...(init?.body === undefined ? {} : { body: JSON.stringify(init.body) }),
  });
  expect(res.status).toBe(200);
  return (await res.json()) as T;
}

function durableSession(storage: Storage, name: string): Session {
  const session = storage.createSession(name, "faux/faux-1");
  session.workspaceId = workspace.id;
  session.serverDurable = { storeId: session.id };
  storage.saveSession(session);
  return session;
}

async function startServer(storage: Storage): Promise<Server> {
  const server = new Server(storage);
  servers.push(server);
  let timer: NodeJS.Timeout | undefined;
  await Promise.race([
    server.start(),
    new Promise((_resolve, reject) => {
      timer = setTimeout(() => reject(new Error("server did not start listening")), 20_000);
    }),
  ]).finally(() => clearTimeout(timer));
  return server;
}

/** Open the session's focused stream, as tapping it does; resolves with its first `state` frame. */
function openSession(server: Server, session: Session): Promise<Frame> {
  const ws = new WebSocket(
    `wss://127.0.0.1:${server.port}/workspaces/${workspace.id}/sessions/${session.id}/stream`,
    { headers: { Authorization: `Bearer ${token}` }, rejectUnauthorized: false },
  );
  sockets.push(ws);
  return new Promise((resolve, reject) => {
    ws.on("message", (data: RawData) => {
      const frame = JSON.parse(Buffer.from(data as Buffer).toString("utf8")) as Frame;
      if (frame.type === "state") resolve(frame);
    });
    ws.once("error", reject);
    ws.once("close", (code) => reject(new Error(`stream closed (${code}) before its state`)));
  });
}

it("serves requests before restoring open sessions, and restores an opened one first", async () => {
  const storage = new Storage(dataDir);
  const tapped = durableSession(storage, "Tapped");
  const other = durableSession(storage, "Other");
  const first = await startServer(storage);
  for (const session of [tapped, other])
    expect((await openSession(first, session)).session).toMatchObject({ status: "ready" });
  for (const ws of sockets.splice(0)) ws.terminate();
  await first.stop();
  servers.splice(servers.indexOf(first), 1);
  expect(
    storage
      .listRestartResume()
      .map((entry) => entry.sessionId)
      .sort(),
  ).toEqual([tapped.id, other.id].sort());

  // The other session's store takes as long as the test lets it to open.
  let releaseOther!: () => void;
  const otherReleased = new Promise<void>((resolve) => {
    releaseOther = resolve;
  });
  const openHost = DurableHarness.prototype.openHost;
  vi.spyOn(DurableHarness.prototype, "openHost").mockImplementation(async function (
    this: DurableHarness,
    ...args
  ) {
    if (args[0] === other.id) await otherReleased;
    return openHost.apply(this, args);
  });

  const restarted = new Storage(dataDir);
  const server = await startServer(restarted);
  const info = await fetch(`https://127.0.0.1:${server.port}/server/info`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  expect(info.status).toBe(200);
  expect((await openSession(server, tapped)).session).toMatchObject({ status: "ready" });

  // Until its restore, the other session reads `starting` to clients, so a wait holds; its
  // stored row stays `stopped`.
  const call = async <T>(path: string, options?: { signal?: AbortSignal }): Promise<T> => {
    const res = await fetch(`https://127.0.0.1:${server.port}${path}`, {
      headers: { Authorization: `Bearer ${token}` },
      ...(options?.signal ? { signal: options.signal } : {}),
    });
    expect(res.status).toBe(200);
    return (await res.json()) as T;
  };
  const listed = await call<{ sessions: Session[] }>("/sessions");
  expect(listed.sessions.find((session) => session.id === other.id)?.status).toBe("starting");
  const waitIdle = (timeoutMs: number) =>
    runSessionWatch(
      [other.id],
      { condition: "idle", requireAll: false, intervalMs: 50, timeoutMs },
      call,
      () => {},
    );
  expect(await waitIdle(400)).toMatchObject({ kind: "timeout" });
  expect(restarted.getSession(other.id)?.status).toBe("stopped");

  releaseOther();
  expect(await waitIdle(20_000)).toMatchObject({ kind: "session", status: "ready" });
  await vi.waitFor(() => expect(restarted.listRestartResume()).toEqual([]), { timeout: 20_000 });
  expect(restarted.getSession(other.id)?.status).toBe("ready");
}, 90_000);

it("continues a chat that was busy when the server stopped", async () => {
  const storage = new Storage(dataDir);
  const session = durableSession(storage, "Busy at shutdown");
  const first = await startServer(storage);
  expect((await openSession(first, session)).session).toMatchObject({ status: "ready" });

  // The turn is on the model when the server stops, so the restart queue records it busy.
  faux.setResponses([
    fauxAssistantMessage("A reply still streaming when the server stops. ".repeat(40)),
    fauxAssistantMessage("RESUMED_AFTER_LAZY_RESTORE"),
  ]);
  await callServer(first, `/sessions/${session.id}/command`, {
    method: "POST",
    body: { type: "prompt", message: "Keep working while the server stops." },
  });
  await vi.waitFor(
    async () =>
      expect(
        (await callServer<{ session: Session }>(first, `/sessions/${session.id}`)).session.status,
      ).toBe("busy"),
    { timeout: 10_000 },
  );
  // Let the stream begin, then stop it before its reply can commit.
  await new Promise((resolve) => setTimeout(resolve, 250));
  for (const ws of sockets.splice(0)) ws.terminate();
  await first.stop();
  servers.splice(servers.indexOf(first), 1);
  expect(storage.listRestartResume()).toEqual([
    expect.objectContaining({ sessionId: session.id, wasBusy: true }),
  ]);

  const restarted = new Storage(dataDir);
  const server = await startServer(restarted);
  // Opening it waits for its store's restore, after which the interrupted turn continues.
  const opened = openSession(server, session);
  await vi.waitFor(
    async () => {
      const row = await callServer<{ session: Session }>(server, `/sessions/${session.id}`);
      expect(row.session.status).toBe("ready");
      expect(row.session.messageCount).toBeGreaterThanOrEqual(2);
      expect(row.session.lastMessage).toContain("RESUMED_AFTER_LAZY_RESTORE");
    },
    { timeout: 30_000 },
  );
  // The stream connected while the resumed turn ran, so its first frame is that turn's state.
  expect((await opened).type).toBe("state");
  await vi.waitFor(() => expect(restarted.listRestartResume()).toEqual([]), { timeout: 20_000 });
}, 90_000);
