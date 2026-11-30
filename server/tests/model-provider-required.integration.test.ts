/**
 * A prompt on a server with no model provider signed in, which is where a new install starts:
 * both engines refuse it over the focused stream with `command_result.code`
 * `model_provider_required`, so a client can say it in its own words, and keep Pi's text in
 * `error` for the CLI and logs.
 */
import { generateKeyPairSync } from "node:crypto";
import { rmSync } from "node:fs";
import { request as httpsRequest } from "node:https";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket, type RawData } from "ws";

// Loggers bind their level at import; the pre-commit run sets it to error, which hides warnings.
const pi = vi.hoisted(() => {
  process.env.OPPI_LOG_LEVEL = "warn";
  return { authGuidanceMoved: false };
});
// Pi's dist as it is, until a test moves the module the refusal's wording comes from.
vi.mock("../src/pi-private.js", async (importOriginal) => {
  const original = await importOriginal<typeof import("../src/pi-private.js")>();
  return {
    ...original,
    importPiDist: (path: string, names: readonly string[]) =>
      pi.authGuidanceMoved && path === "core/auth-guidance.js"
        ? Promise.reject(new Error(`Pi's dist/${path} no longer exports ${names.join(", ")}`))
        : original.importPiDist(path, names),
  };
});

import { MODEL_PROVIDER_REQUIRED } from "../src/model-resolution.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import { makeTempDir } from "./harness/temp-dir.js";

type Frame = Record<string, unknown>;

let dataDir: string;
let storage: Storage;
let server: Server;
let baseUrl: string;
let token: string;
let sockets: WebSocket[] = [];

beforeEach(async () => {
  // The test home has no Pi credentials (vitest.setup.ts), so no model is usable.
  dataDir = makeTempDir("oppi-provider-required-");
  storage = new Storage(dataDir);
  // Durable Sessions on, so a create may name either engine.
  storage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
    experimental: { serverDurable: true },
  }));
  storage.ensurePaired();
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const enrolled = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    name: "Provider-required test device",
  });
  if (!enrolled) throw new Error("enrollment failed");
  token = enrolled.accessToken;
  server = new Server(storage);
  await server.start();
  baseUrl = `https://127.0.0.1:${server.port}`;
}, 30_000);

afterEach(async () => {
  for (const ws of sockets) ws.terminate();
  sockets = [];
  await server.stop().catch(() => {});
  rmSync(dataDir, { recursive: true, force: true });
}, 45_000);

function post(path: string, body: unknown): Promise<Frame> {
  return new Promise((resolve, reject) => {
    const payload = JSON.stringify(body);
    const req = httpsRequest(
      `${baseUrl}${path}`,
      {
        method: "POST",
        rejectUnauthorized: false,
        headers: {
          "Content-Type": "application/json",
          "Content-Length": Buffer.byteLength(payload),
          Authorization: `Bearer ${token}`,
        },
      },
      (res) => {
        let data = "";
        res.on("data", (chunk: Buffer) => (data += chunk.toString("utf8")));
        res.on("end", () => resolve(JSON.parse(data) as Frame));
      },
    );
    req.on("error", reject);
    req.end(payload);
  });
}

/** Opens the session's focused stream and returns a reader of its frames by predicate. */
async function openStream(path: string) {
  const ws = new WebSocket(`${baseUrl.replace(/^https:/, "wss:")}${path}`, {
    headers: { Authorization: `Bearer ${token}` },
    rejectUnauthorized: false,
  });
  sockets.push(ws);
  const frames: Frame[] = [];
  ws.on("message", (data: RawData, isBinary) => {
    if (!isBinary) frames.push(JSON.parse(String(data)) as Frame);
  });
  await new Promise<void>((resolve, reject) => {
    ws.once("open", () => resolve());
    ws.once("unexpected-response", (_req, res) => reject(new Error(`HTTP ${res.statusCode}`)));
    ws.once("error", reject);
  });
  const next = async (matches: (frame: Frame) => boolean, what: string): Promise<Frame> => {
    const deadline = Date.now() + 20_000;
    while (Date.now() < deadline) {
      const frame = frames.find(matches);
      if (frame) return frame;
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    throw new Error(`timed out waiting for ${what}; saw ${frames.map((f) => f.type).join(",")}`);
  };
  return { ws, next };
}

/** A new session's first prompt over its focused stream, and the `command_result` it gets. */
async function firstPrompt(engine: "durable" | "classic"): Promise<Frame> {
  const workspace = storage.createWorkspace({ name: "First run", hostMount: dataDir });
  const created = await post(`/workspaces/${workspace.id}/sessions`, { engine });
  const sessionId = (created.session as { id: string }).id;

  // The chat opens: the session starts without a usable model.
  const stream = await openStream(`/workspaces/${workspace.id}/sessions/${sessionId}/stream`);
  await stream.next((frame) => frame.type === "connected", "connected");

  stream.ws.send(JSON.stringify({ type: "prompt", message: "Hello", requestId: "first" }));
  return stream.next(
    (frame) => frame.type === "command_result" && frame.requestId === "first",
    "the prompt's command_result",
  );
}

describe("a prompt with no model provider signed in", { timeout: 60_000 }, () => {
  afterEach(() => {
    pi.authGuidanceMoved = false;
    vi.restoreAllMocks();
  });

  it.each(["durable", "classic"] as const)(
    "is refused by a %s session with a code beside Pi's text",
    async (engine) => {
      const result = await firstPrompt(engine);
      expect(result).toMatchObject({
        command: "prompt",
        success: false,
        code: MODEL_PROVIDER_REQUIRED,
      });
      // Pi's own words stay in `error`, for the CLI and logs.
      expect(result.error).toContain("No API key found");
      expect(result.error).toContain("/login");
    },
  );

  it("is refused with the same code over the HTTP command route", async () => {
    // What Quick Session's Agent launch sends its prompt through.
    const workspace = storage.createWorkspace({ name: "First run", hostMount: dataDir });
    const created = await post(`/workspaces/${workspace.id}/sessions`, {});
    const sessionId = (created.session as { id: string }).id;
    await post(`/workspaces/${workspace.id}/sessions/${sessionId}/resume`, {});

    const response = await post(`/workspaces/${workspace.id}/sessions/${sessionId}/command`, {
      type: "prompt",
      message: "Hello",
      requestId: "first",
    });
    expect(response.messages).toEqual([
      expect.objectContaining({
        type: "command_result",
        success: false,
        code: MODEL_PROVIDER_REQUIRED,
      }),
    ]);
  });

  it("is still refused by a classic session, with a warning logged, when Pi's wording cannot be read", async () => {
    // Classic tells Pi's refusal from any other error by the text Pi's formatter makes.
    pi.authGuidanceMoved = true;
    const stderr = vi.spyOn(process.stderr, "write").mockImplementation(() => true);

    const result = await firstPrompt("classic");
    const logged = stderr.mock.calls.map(([chunk]) => String(chunk)).join("");

    expect(result).toMatchObject({ command: "prompt", success: false });
    expect(result.error).toContain("No API key found");
    expect(result.code).toBeUndefined();
    expect(logged).toContain("sdk.prompt.refusal_unclassified");
    expect(logged).toContain("core/auth-guidance.js");
  });
});
