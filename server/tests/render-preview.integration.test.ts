/**
 * Render preview on a real server: paired devices admitted with their own access tokens over
 * TLS, the owner on the local socket, and `oppi render` itself. A fake device draws two pages
 * and the CLI collects them; the other device and the owner's socket hear nothing.
 */
import { generateKeyPairSync } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createConnection } from "node:net";
import { join } from "node:path";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { WebSocket, type RawData } from "ws";

import type { LocalApiConnection } from "../src/cli/local-api-client.js";
import { localApiSocketPath } from "../src/local-api-socket.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import type { DevicePublicKey, RenderDeviceReport } from "../src/types.js";
import { runRender } from "./harness/render-cli.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { PROVIDER_FRAME } from "./render-preview-fixtures.js";

const PNG = (label: string): Buffer =>
  Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.from(label),
  ]);

const REPORT: RenderDeviceReport = {
  v: 1,
  renderer: {
    idiom: "phone",
    surface: "chat",
    window: 393,
    contentWidth: 361,
    scale: 2,
    theme: "dark",
    textSize: "L",
    build: "1.2.0 (62)",
  },
  pages: [
    { n: 1, width: 393, height: 750 },
    { n: 2, width: 393, height: 412 },
  ],
  blocks: [{ kind: "table", outcome: "drawn", page: 1, frame: [16, 40, 361, 88] }],
};

let dataDir: string;
let storage: Storage;
let server: Server;
let ownerToken: string;
let baseUrl: string;
let previousTls: string | undefined;
const sockets: WebSocket[] = [];

/** The owner's local socket, as `oppi render` reaches it. */
function owner(): LocalApiConnection {
  return {
    getConfig: () => storage.getConfig(),
    getToken: () => ownerToken,
    getDataDir: () => dataDir,
  };
}

function enroll(name: string): string {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const key: DevicePublicKey = { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
  const result = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: key,
    name,
  });
  if (!result) throw new Error("enrollment failed");
  return result.accessToken;
}

/** An app-event socket and the frames it received. */
async function connect(ws: WebSocket): Promise<{
  ws: WebSocket;
  frames: Array<Record<string, unknown>>;
  next: (type: string) => Promise<Record<string, unknown>>;
}> {
  sockets.push(ws);
  const frames: Array<Record<string, unknown>> = [];
  ws.on("message", (data: RawData) =>
    frames.push(JSON.parse(String(data)) as Record<string, unknown>),
  );
  const next = async (type: string): Promise<Record<string, unknown>> => {
    const deadline = Date.now() + 10_000;
    for (;;) {
      const frame = frames.find((candidate) => candidate.type === type);
      if (frame) return frame;
      if (Date.now() > deadline) throw new Error(`no ${type} in ${JSON.stringify(frames)}`);
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  };
  await next("app_events_connected");
  return { ws, frames, next };
}

function deviceSocket(token: string): WebSocket {
  return new WebSocket(`${baseUrl.replace(/^https:/, "wss:")}/app/events/stream`, {
    headers: { Authorization: `Bearer ${token}` },
  });
}

function device(
  token: string,
  method: string,
  path: string,
  body?: Buffer | object,
): Promise<Response> {
  const png = Buffer.isBuffer(body);
  return fetch(`${baseUrl}${path}`, {
    method,
    headers: {
      Authorization: `Bearer ${token}`,
      ...(body !== undefined ? { "Content-Type": png ? "image/png" : "application/json" } : {}),
    },
    ...(body !== undefined ? { body: png ? new Uint8Array(body) : JSON.stringify(body) } : {}),
  });
}

/** Sends `frame` and waits until the server has read it: `auth_renew` answers on the same socket. */
async function declare(
  socket: Awaited<ReturnType<typeof connect>>,
  frame: Record<string, unknown>,
): Promise<void> {
  socket.ws.send(JSON.stringify(frame));
  socket.ws.send(JSON.stringify({ type: "auth_renew", token: "at_not_a_token" }));
  await socket.next("auth_renew_result");
}

beforeAll(() => {
  previousTls = process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
});

afterAll(() => {
  if (previousTls === undefined) delete process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  else process.env.NODE_TLS_REJECT_UNAUTHORIZED = previousTls;
});

beforeEach(async () => {
  dataDir = makeTempDir("oppi-render-preview-server-");
  storage = new Storage(dataDir);
  ownerToken = storage.ensurePaired();
  storage.mutateConfig(() => ({ port: 0, host: "127.0.0.1", tls: { mode: "self-signed" } }));
  // Pages an earlier run kept.
  mkdirSync(join(dataDir, "render-preview", "rr_earlier"), { recursive: true });
  writeFileSync(join(dataDir, "render-preview", "rr_earlier", "page-1.png"), PNG("old"));
  server = new Server(storage);
  await server.start();
  baseUrl = `https://127.0.0.1:${server.port}`;
});

afterEach(async () => {
  for (const ws of sockets.splice(0)) ws.terminate();
  await server.stop().catch(() => {});
});

describe("render preview on a real server", { timeout: 60_000 }, () => {
  it("advertises the capability and deletes an earlier run's pages at start", async () => {
    const info = (await (
      await fetch(`${baseUrl}/server/info`, {
        headers: { Authorization: `Bearer ${enroll("iPhone")}` },
      })
    ).json()) as { capabilities: Record<string, unknown> };
    expect(info.capabilities.renderPreview).toEqual({ version: 1 });
    expect(existsSync(join(dataDir, "render-preview"))).toBe(false);
  });

  it("oppi render gets two pages from the chosen device; the other device and the owner's socket hear nothing", async () => {
    const phoneToken = enroll("Sam's iPhone");
    const padToken = enroll("Sam's iPad");
    const phone = await connect(deviceSocket(phoneToken));
    const pad = await connect(deviceSocket(padToken));
    const ownerSocket = await connect(
      new WebSocket("ws://localhost/app/events/stream", {
        headers: { Authorization: `Bearer ${ownerToken}` },
        createConnection: () => createConnection(localApiSocketPath(dataDir)),
      }),
    );
    await declare(phone, { ...PROVIDER_FRAME });
    await declare(pad, { ...PROVIDER_FRAME, idiom: "pad" });
    // The owner token, which agents on this Mac hold, cannot offer to draw.
    await declare(ownerSocket, { ...PROVIDER_FRAME, idiom: "mac" });

    const notes = makeTempDir("oppi-render-preview-note-");
    writeFileSync(join(notes, "note.md"), "# A note\n\n```csv\nweek,km\nW1,3\n```\n");
    const out = join(notes, "pages");
    const run = runRender(owner(), [join(notes, "note.md"), "--out", out]);

    const id = String((await phone.next("render_requested")).requestId);
    // Another device is not the chosen one: the request is not there for it.
    expect((await device(padToken, "GET", `/render/requests/${id}`)).status).toBe(404);
    const request = (await (await device(phoneToken, "GET", `/render/requests/${id}`)).json()) as {
      subject: { markdown: string };
    };
    expect(request.subject.markdown).toContain("week,km");
    expect(
      (await device(phoneToken, "POST", `/render/requests/${id}/state`, { state: "drawing" }))
        .status,
    ).toBe(200);
    for (const page of REPORT.pages) {
      const put = await device(
        phoneToken,
        "PUT",
        `/render/requests/${id}/pages/${page.n}`,
        PNG(`page ${page.n}`),
      );
      expect(put.status).toBe(200);
    }
    const done = await device(phoneToken, "POST", `/render/requests/${id}/state`, {
      state: "done",
      report: REPORT,
    });
    expect(done.status).toBe(200);

    const { lines, exitCode } = await run;
    expect(lines[0]).toBe(
      "picture: 2 pages · Sam's iPhone · chat 361 pt · dark · text size L · exact for iPhone and iPad",
    );
    // A lone table is a block the checker does not report; the device's outcome stands.
    expect(lines).toContain("  table: app: drawn, page 1");
    expect(exitCode).toBe(0);
    expect(readFileSync(join(out, "page-1.png"))).toEqual(PNG("page 1"));
    expect(readFileSync(join(out, "page-2.png"))).toEqual(PNG("page 2"));
    for (const socket of [pad, ownerSocket]) {
      expect(socket.frames.map((frame) => frame.type)).not.toContain("render_requested");
    }
  });

  it("with no device that can draw, oppi render says why on its first line", async () => {
    const phone = await connect(deviceSocket(enroll("Sam's iPhone")));
    await declare(phone, { ...PROVIDER_FRAME, phase: "background" });
    enroll("Sam's Mac");
    const notes = makeTempDir("oppi-render-preview-note-");
    writeFileSync(join(notes, "note.md"), "# A note\n");
    const { lines, exitCode } = await runRender(owner(), [join(notes, "note.md")]);
    expect(lines[0]).toBe(
      "picture: none. No Oppi app is connected that can draw (Sam's iPhone: in the background; Sam's Mac: not connected).",
    );
    expect(exitCode).toBe(0);
  });
});
