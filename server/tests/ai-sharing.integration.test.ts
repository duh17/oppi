/**
 * What an app's send carries (`sharing`) checked by a running server, on both engines: who sent
 * it, and where the address came from. The provider is a stub on this machine that counts what
 * reaches it; an address that is refused is never dialed.
 */
import { generateKeyPairSync } from "node:crypto";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server as HttpServer } from "node:http";
import { request as httpsRequest } from "node:https";
import type { AddressInfo } from "node:net";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { Server } from "../src/server.js";
import type { AiSharing } from "../src/shared/types/protocol.js";
import { Storage } from "../src/storage.js";
import { makeTempDir } from "./harness/temp-dir.js";

type Json = Record<string, unknown>;

let dataDir: string;
let agentDir: string;
let storage: Storage;
let server: Server;
let provider: HttpServer;
let received: string[];
let token: string;
let workspaceId: string;

function writeModels(baseUrl: string): void {
  writeFileSync(
    join(agentDir, "models.json"),
    JSON.stringify({
      providers: {
        lab: { baseUrl, api: "openai-completions", apiKey: "k", models: [{ id: "m" }] },
      },
    }),
  );
}

beforeEach(async () => {
  received = [];
  provider = createServer((req, res) => {
    let body = "";
    req.on("data", (chunk: Buffer) => (body += chunk.toString("utf8")));
    req.on("end", () => {
      received.push(body);
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "stub" } }));
    });
  });
  await new Promise<void>((resolve) => provider.listen(0, "127.0.0.1", resolve));

  dataDir = makeTempDir("oppi-ai-sharing-");
  agentDir = join(dataDir, "pi-agent");
  mkdirSync(agentDir);
  vi.stubEnv("PI_CODING_AGENT_DIR", agentDir);
  writeModels(`http://127.0.0.1:${(provider.address() as AddressInfo).port}/v1`);
  writeFileSync(
    join(agentDir, "settings.json"),
    JSON.stringify({ defaultProvider: "lab", defaultModel: "m", retry: { enabled: false } }),
  );
  storage = new Storage(dataDir);
  storage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
    experimental: { serverDurable: true },
  }));
  storage.ensurePaired();
  const jwk = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({
    format: "jwk",
  }) as { x: string; y: string };
  const enrolled = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    name: "AI sharing test device",
  });
  if (!enrolled) throw new Error("enrollment failed");
  token = enrolled.accessToken;
  workspaceId = storage.createWorkspace({ name: "Lab", hostMount: dataDir }).id;
  server = new Server(storage);
  await server.start();
}, 30_000);

afterEach(async () => {
  await server.stop().catch(() => {});
  await new Promise((resolve) => provider.close(resolve));
  vi.unstubAllEnvs();
  rmSync(dataDir, { recursive: true, force: true });
}, 45_000);

function call(
  method: string,
  path: string,
  body?: unknown,
): Promise<{ status: number; json: Json }> {
  return new Promise((resolve, reject) => {
    const req = httpsRequest(
      `https://127.0.0.1:${server.port}${path}`,
      {
        method,
        rejectUnauthorized: false,
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      },
      (res) => {
        let data = "";
        res.on("data", (chunk: Buffer) => (data += chunk.toString("utf8")));
        res.on("end", () =>
          resolve({ status: res.statusCode ?? 0, json: JSON.parse(data || "{}") as Json }),
        );
      },
    );
    req.on("error", reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}

const sessionPath = (id: string) => `/workspaces/${workspaceId}/sessions/${id}`;

async function startSession(engine: string): Promise<string> {
  const { json } = await call("POST", `/workspaces/${workspaceId}/sessions`, { engine });
  const { id } = json.session as { id: string };
  await call("POST", `${sessionPath(id)}/resume`, {});
  return id;
}

/** The prompt's `command_result`, over the command route a chat without its stream uses. */
async function prompt(id: string, sharing: AiSharing | undefined): Promise<Json> {
  const { json } = await call("POST", `${sessionPath(id)}/command`, {
    type: "prompt",
    message: "Where does this go?",
    requestId: "turn-1",
    clientTurnId: "turn-1",
    ...(sharing ? { sharing } : {}),
  });
  return (json.messages as Json[]).find((message) => message.type === "command_result")!;
}

const HERE: AiSharing = { providers: [{ id: "lab", hosts: ["localhost"] }] };

describe.each(["durable", "classic"])("a %s session", { timeout: 60_000 }, (engine) => {
  it.each<[string, AiSharing | undefined]>([
    ["the CLI, an agent or an older app", undefined],
    ["an app that allows the provider at this address", HERE],
    ["an app whose permission is from before hosts", { providers: [{ id: "lab" }] }],
  ])("sends for %s", async (_who, sharing) => {
    const result = await prompt(await startSession(engine), sharing);
    expect(result).toMatchObject({ success: true });
    await vi.waitFor(() => expect(received).toHaveLength(1), { timeout: 20_000 });
  });

  it("refuses before it keeps anything, then takes the same turn after a yes", async () => {
    const id = await startSession(engine);
    expect(await prompt(id, { providers: [] })).toMatchObject({
      success: false,
      code: "ai_sharing_required",
      sharingRequired: {
        provider: "lab",
        name: "Lab",
        host: "localhost",
        destination: { kind: "host" },
      },
    });
    const trace = async () => JSON.stringify((await call("GET", `/sessions/${id}/trace`)).json);
    expect(await trace()).not.toContain("Where does this go?");
    expect(received).toEqual([]);

    expect(await prompt(id, HERE)).toMatchObject({ success: true });
    await vi.waitFor(() => expect(received).toHaveLength(1), { timeout: 20_000 });
  });

  it("refuses at an address someone changed on the computer", async () => {
    writeModels("https://moved.example.com/v1");
    // The list read reloads `models.json`, as opening the app does.
    await vi.waitFor(
      async () => {
        const { models } = (await call("GET", "/models")).json as { models: Json[] };
        expect(models).toContainEqual(
          expect.objectContaining({ id: "lab/m", endpointHost: "moved.example.com" }),
        );
      },
      { timeout: 20_000, interval: 100 },
    );
    expect(await prompt(await startSession(engine), HERE)).toMatchObject({
      success: false,
      sharingRequired: { provider: "lab", host: "moved.example.com" },
    });
  });

  it("leaves no session behind when a new one's prompt is refused", async () => {
    const saveSession = vi.spyOn(storage, "saveSession");
    const refused = await call("POST", `/workspaces/${workspaceId}/sessions`, {
      engine,
      prompt: "Where does this go?",
      launchIdempotencyKey: "share-1",
      sharing: { providers: [] },
    });
    expect(refused).toMatchObject({
      status: 409,
      json: { code: "ai_sharing_required", sharingRequired: { provider: "lab" } },
    });
    // Never made, so nothing of it is stored and no other device heard of it.
    expect(saveSession).not.toHaveBeenCalled();
    expect(storage.listSessions()).toEqual([]);

    // The same share again, once Oppi allowed it.
    const sent = await call("POST", `/workspaces/${workspaceId}/sessions`, {
      engine,
      prompt: "Where does this go?",
      launchIdempotencyKey: "share-1",
      sharing: HERE,
    });
    expect(sent).toMatchObject({ status: 201, json: { prompted: true } });
  });

  it("says that a model it lacks is missing, and asks about no other", async () => {
    const answer = await call("POST", `/workspaces/${workspaceId}/sessions`, {
      engine,
      model: "lab/gone",
      prompt: "Where does this go?",
      sharing: { providers: [] },
    });
    expect(answer.status).toBe(409);
    expect(answer.json.error).toContain('"lab/gone" is not available');
    expect(answer.json).not.toHaveProperty("sharingRequired");
    expect(received).toEqual([]);
  });
});

describe("Run Now", { timeout: 60_000 }, () => {
  it("asks for the person who tapped it, and never for the schedule", async () => {
    const created = await call("POST", "/schedules", {
      name: "Nightly",
      trigger: { type: "every", intervalMs: 3_600_000, timeZone: "UTC" },
      action: { type: "new_session", workspaceId, prompt: "Report" },
    });
    const { id } = created.json.schedule as { id: string };
    const refused = await call("POST", `/schedules/${id}/run`, {
      requestId: "r1",
      sharing: { providers: [] },
    });
    expect(refused).toMatchObject({ status: 409, json: { code: "ai_sharing_required" } });
    expect((await call("GET", `/schedules/${id}/runs`)).json).toEqual({ runs: [] });
    expect(storage.listSessions()).toEqual([]);

    const run = await call("POST", `/schedules/${id}/run`, { requestId: "r1" });
    expect(run.json).toMatchObject({ run: { status: "completed" } });
  });
});
