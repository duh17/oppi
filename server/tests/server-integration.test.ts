/**
 * Server integration tests — real HTTP server on a random port.
 *
 * Starts a real Server with a temp data dir, makes actual HTTP requests,
 * and tests auth, REST endpoints, and WebSocket connections.
 *
 * Does NOT spawn pi or containers — just the HTTP/WS layer.
 */
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { createHash, generateKeyPairSync, sign, type KeyObject } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Server } from "../src/server.js";
import { OPPI_PROTOCOL_VERSION } from "../src/http-request-gate.js";
import { materializeToolMediaContentBlocks } from "../src/session-attachments.js";
import {
  discoverLocalSessions,
  getPiSessionsRoot,
  listCatalogedLocalSessions,
} from "../src/local-sessions.js";
import { Storage } from "../src/storage.js";
import { pushRegistrationMessage, pushRegistrationPqMessage } from "../src/push/registration.js";
import { ensureIdentityMaterial, identityConfigForDataDir } from "../src/security.js";
import { structuralHeifFixture } from "./harness/heic-fixture.js";
import { gifFixture, pngFixture, webpFixture } from "./harness/image-fixtures.js";
import { runCli } from "../src/cli/runner.js";
import { WebSocket } from "ws";

let dataDir: string;
let storage: Storage;
let server: Server;
let baseUrl: string;
let token: string;
let deviceId: string;
let originalTlsRejectUnauthorized: string | undefined;

const authDeviceToken = "dt_test_auth_device_token";
const pushOnlyToken = "osp1.r_fixture.p_fixture.push_only_send_token";
const pushOnlyRecord = {
  deviceId: "dev_push_fixture",
  keyId: "fixture-key-id",
  publicKey: "fixture-public-key",
  sendToken: pushOnlyToken,
  registeredAt: 1,
  events: ["blocked", "error", "notify", "pairing_approval", "device_enrolled"],
};
/** The push relay the server starts with: `push` config is read at startup only. */
const pushRelay = "https://push.example.test";
const deviceKeys = generateKeyPairSync("ec", { namedCurve: "P-256" });

function devicePublicKey(): { kty: string; crv: string; x: string; y: string } {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  return { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
}

function get(path: string, auth = true): Promise<Response> {
  const headers: Record<string, string> = {};
  if (auth) headers["Authorization"] = `Bearer ${token}`;
  return fetch(`${baseUrl}${path}`, { headers });
}

/** `/files/current` URL for a workspace-origin read. */
function workspaceFileUrl(workspaceId: string, path: string): string {
  return `/files/current?${new URLSearchParams({ origin: "workspace", workspaceId, path })}`;
}

/** `/files/current` URL for a session-origin read. */
function sessionFileUrl(sessionId: string, path: string): string {
  return `/files/current?${new URLSearchParams({ origin: "session", sessionId, path })}`;
}

function post(path: string, body: unknown, auth = true): Promise<Response> {
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (auth) headers["Authorization"] = `Bearer ${token}`;
  return fetch(`${baseUrl}${path}`, {
    method: "POST",
    headers,
    body: JSON.stringify(body),
  });
}

function put(path: string, body: unknown, auth = true): Promise<Response> {
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (auth) headers["Authorization"] = `Bearer ${token}`;
  return fetch(`${baseUrl}${path}`, {
    method: "PUT",
    headers,
    body: JSON.stringify(body),
  });
}

function patch(path: string, body: unknown, auth = true): Promise<Response> {
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (auth) headers["Authorization"] = `Bearer ${token}`;
  return fetch(`${baseUrl}${path}`, {
    method: "PATCH",
    headers,
    body: JSON.stringify(body),
  });
}

function del(path: string, auth = true): Promise<Response> {
  const headers: Record<string, string> = {};
  if (auth) headers["Authorization"] = `Bearer ${token}`;
  return fetch(`${baseUrl}${path}`, { method: "DELETE", headers });
}

async function waitForServerShutdown(targetBaseUrl: string, timeoutMs = 30_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      await fetch(`${targetBaseUrl}/health`);
    } catch {
      return;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Server still accepted connections after ${timeoutMs}ms`);
}

beforeAll(async () => {
  originalTlsRejectUnauthorized = process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
  dataDir = mkdtempSync(join(tmpdir(), "oppi-server-integration-"));
  storage = new Storage(dataDir);
  storage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
    pushRegistrations: [pushOnlyRecord],
    push: { mode: "relay", relays: [pushRelay] },
  }));
  storage.ensurePaired();
  const deviceJwk = deviceKeys.publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const enrolled = storage.enrollViaPairing(storage.issuePairingToken(), {
    publicKey: { kty: "EC", crv: "P-256", x: deviceJwk.x, y: deviceJwk.y },
    name: "integration",
  });
  if (!enrolled) throw new Error("enrollment failed");
  token = enrolled.accessToken;
  deviceId = enrolled.deviceId;
  server = new Server(storage);
  await server.start();
  baseUrl = `https://127.0.0.1:${server.port}`;
}, 30_000);

afterAll(async () => {
  await server.stop().catch(() => {});
  await waitForServerShutdown(baseUrl);
  rmSync(dataDir, { recursive: true, force: true });
  if (originalTlsRejectUnauthorized === undefined) {
    delete process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  } else {
    process.env.NODE_TLS_REJECT_UNAUTHORIZED = originalTlsRejectUnauthorized;
  }
}, 45_000);

// ── Health ──

function expectNoCorsHeaders(res: Response): void {
  expect(res.headers.get("access-control-allow-origin")).toBeNull();
  expect(res.headers.get("access-control-allow-methods")).toBeNull();
  expect(res.headers.get("access-control-allow-headers")).toBeNull();
}

describe("health", () => {
  it("GET /health returns ok (no auth required)", async () => {
    const res = await get("/health", false);
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.ok).toBe(true);
    // Body and header are the same advertised protocol version.
    expect(body.protocol).toBe(OPPI_PROTOCOL_VERSION);
    expect(res.headers.get("x-oppi-protocol")).toBe(String(OPPI_PROTOCOL_VERSION));
  });

  it("does not set Access-Control-Allow-* headers", async () => {
    const health = await get("/health", false);
    expect(health.status).toBe(200);
    expectNoCorsHeaders(health);
    expect(health.headers.get("x-oppi-protocol")).toBe("2");

    const unauthorized = await get("/me", false);
    expect(unauthorized.status).toBe(401);
    expectNoCorsHeaders(unauthorized);
    expect(unauthorized.headers.get("x-oppi-protocol")).toBe("2");
  });

  it("answers HEAD without a body", async () => {
    const head = await fetch(`${baseUrl}/health`, { method: "HEAD" });
    expect(head.status).toBe(200);
    expect(await head.text()).toBe("");
  });

  it("leaves methods other than GET and HEAD to authentication and the routes", async () => {
    expect((await post("/health", {}, false)).status).toBe(401);
    expect((await post("/health", {})).status).toBe(405);
  });

  it("treats unauthenticated OPTIONS like other methods", async () => {
    const health = await fetch(`${baseUrl}/health`, { method: "OPTIONS" });
    expect(health.status).toBe(401);
    expectNoCorsHeaders(health);

    const unauthorized = await fetch(`${baseUrl}/me`, { method: "OPTIONS" });
    expect(unauthorized.status).toBe(401);
    expectNoCorsHeaders(unauthorized);
  });
});

// ── Auth ──

describe("auth", () => {
  it("rejects requests without auth header", async () => {
    const res = await get("/me", false);
    expect(res.status).toBe(401);
  });

  it("rejects malformed Authorization header variants", async () => {
    const variants = [
      "Bearer",
      "Bearer    ",
      "Bearer\t",
      "bearer sk_wrong_token_123",
      "Token sk_wrong_token_123",
    ];

    for (const value of variants) {
      const res = await fetch(`${baseUrl}/me`, {
        headers: { Authorization: value },
      });
      expect(res.status).toBe(401);
    }
  });

  it("rejects requests with wrong token", async () => {
    const res = await fetch(`${baseUrl}/me`, {
      headers: { Authorization: "Bearer sk_wrong_token_123" },
    });
    expect(res.status).toBe(401);
  });

  it("recovers from invalid->valid token attempts", async () => {
    const bad = await fetch(`${baseUrl}/me`, {
      headers: { Authorization: "Bearer sk_wrong_token_123" },
    });
    expect(bad.status).toBe(401);

    const good = await get("/me");
    expect(good.status).toBe(200);
  });

  it("invalidates old owner token and derived device credentials after rotation", async () => {
    // Rotate on an isolated server so the shared auth fixture used by the
    // token-separation tests keeps its pre-rotation device credentials.
    const rotationDataDir = mkdtempSync(join(tmpdir(), "oppi-rotation-integration-"));
    const rotationStorage = new Storage(rotationDataDir);
    rotationStorage.mutateConfig(() => ({
      port: 0,
      host: "127.0.0.1",
      tls: { mode: "disabled" },
      pushRegistrations: [pushOnlyRecord],
    }));
    rotationStorage.ensurePaired();
    const rotationServer = new Server(rotationStorage);
    await rotationServer.start();
    const rotationBaseUrl = `http://127.0.0.1:${rotationServer.port}`;

    try {
      const oldToken = rotationStorage.getToken();
      const rotated = rotationStorage.rotateToken();

      const oldRes = await fetch(`${rotationBaseUrl}/me`, {
        headers: { Authorization: `Bearer ${oldToken}` },
      });
      expect(oldRes.status).toBe(401);

      const deviceRes = await fetch(`${rotationBaseUrl}/me`, {
        headers: { Authorization: `Bearer ${authDeviceToken}` },
      });
      expect(deviceRes.status).toBe(401);

      const pushRes = await fetch(`${rotationBaseUrl}/me`, {
        headers: { Authorization: `Bearer ${pushOnlyToken}` },
      });
      expect(pushRes.status).toBe(401);

      const newRes = await fetch(`${rotationBaseUrl}/me`, {
        headers: { Authorization: `Bearer ${rotated}` },
      });
      // Owner `sk_` is local-only: rejected on the network listener.
      expect(newRes.status).toBe(401);
    } finally {
      await rotationServer.stop().catch(() => {});
      await waitForServerShutdown(rotationBaseUrl);
      rmSync(rotationDataDir, { recursive: true, force: true });
    }
  });

  it("accepts requests with correct token", async () => {
    const res = await get("/me");
    expect(res.status).toBe(200);
  });

  it("treats google-ai-ultra as OAuth-only in /provider-auth/status", async () => {
    const res = await get("/provider-auth/status");
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      providers: Array<{ id: string; supportsApiKey: boolean }>;
    };
    const byId = new Map(body.providers.map((provider) => [provider.id, provider]));
    expect(byId.get("google-ai-ultra")?.supportsApiKey).toBe(false);
  });
});

// ── Icon assets through the global auth shell ──

describe("icon asset global auth shell", () => {
  it("rejects missing and wrong tokens and accepts the owner token for POST, GET, and HEAD", async () => {
    const bytes = structuralHeifFixture();
    const postRequest = (authorization?: string) =>
      fetch(`${baseUrl}/icon-assets`, {
        method: "POST",
        headers: {
          "Content-Type": "image/heic",
          ...(authorization ? { Authorization: authorization } : {}),
        },
        body: bytes,
      });

    const unauthorizedPost = await postRequest();
    expect(unauthorizedPost.status).toBe(401);

    const wrongTokenPost = await postRequest("Bearer sk_wrong_icon_token");
    expect(wrongTokenPost.status).toBe(401);

    const authorizedPost = await postRequest(`Bearer ${token}`);
    expect(authorizedPost.status).toBe(201);
    const { asset } = (await authorizedPost.json()) as { asset: { assetId: string } };

    for (const method of ["GET", "HEAD"] as const) {
      const path = `${baseUrl}/icon-assets/${asset.assetId}`;
      const unauthorized = await fetch(path, { method });
      expect(unauthorized.status, `${method} without token`).toBe(401);

      const wrongToken = await fetch(path, {
        method,
        headers: { Authorization: "Bearer sk_wrong_icon_token" },
      });
      expect(wrongToken.status, `${method} with wrong token`).toBe(401);

      const authorized = await fetch(path, {
        method,
        headers: { Authorization: `Bearer ${token}` },
      });
      expect(authorized.status, `${method} with owner token`).toBe(200);
      expect(authorized.headers.get("content-type")).toBe("image/heic");
      if (method === "GET") {
        expect(Buffer.from(await authorized.arrayBuffer())).toEqual(bytes);
      } else {
        expect((await authorized.arrayBuffer()).byteLength).toBe(0);
      }
    }
  });
});

// ── Image icons round trip through upload, Agent save, and fetch ──

describe("Agent image icon round trip", () => {
  it("saves an uploaded WebP as an Agent's image icon and serves it back", async () => {
    const webp = webpFixture("VP8X");
    const upload = await fetch(`${baseUrl}/icon-assets`, {
      method: "POST",
      headers: { "Content-Type": "application/octet-stream", Authorization: `Bearer ${token}` },
      body: webp,
    });
    expect(upload.status).toBe(201);
    const { asset } = (await upload.json()) as { asset: { assetId: string; contentType: string } };
    expect(asset.contentType).toBe("image/webp");

    const icon = { kind: "image", assetId: asset.assetId };
    const created = await post("/agents", { name: "Orbit", icon });
    expect(created.status).toBe(201);
    const { agent } = (await created.json()) as { agent: { id: string } };

    const read = await get(`/agents/${agent.id}`);
    expect(
      ((await read.json()) as { agent: { definition: { icon: unknown } } }).agent.definition.icon,
    ).toEqual(icon);

    const served = await get(`/icon-assets/${asset.assetId}`);
    expect(served.headers.get("content-type")).toBe("image/webp");
    expect(Buffer.from(await served.arrayBuffer())).toEqual(webp);

    // The same asset cannot pose as a Genmoji, and a missing asset is refused.
    const asGenmoji = await post("/agents", {
      name: "Orbit Genmoji",
      icon: { kind: "genmoji", assetId: asset.assetId, contentDescription: "Orbit" },
    });
    expect(asGenmoji.status).toBe(400);
    const missing = await post("/agents", {
      name: "Orbit Missing",
      icon: { kind: "image", assetId: `ia_${"m".repeat(43)}` },
    });
    expect(missing.status).toBe(400);
  });
});

// ── A workspace's icon takes the same image and symbol effect as an Agent's ──

describe("Workspace image and animated symbol icons", () => {
  it("saves both through the app's routes and keeps the image only while referenced", async () => {
    const upload = await fetch(`${baseUrl}/icon-assets`, {
      method: "POST",
      headers: { "Content-Type": "application/octet-stream", Authorization: `Bearer ${token}` },
      body: webpFixture("VP8X", { width: 4, height: 4 }),
    });
    const { asset } = (await upload.json()) as { asset: { assetId: string } };
    const image = { kind: "image", assetId: asset.assetId };
    const workspaceIcon = async (id: string): Promise<unknown> =>
      ((await (await get(`/workspaces/${id}`)).json()) as { workspace: { icon?: unknown } })
        .workspace.icon;

    const created = await post("/workspaces", { name: "Image icon", icon: image });
    expect(created.status).toBe(201);
    const { workspace } = (await created.json()) as { workspace: { id: string } };
    expect(await workspaceIcon(workspace.id)).toEqual(image);

    // A day and more later, the sweep keeps the asset a workspace names.
    const removed = storage.cleanupUnreferencedIconAssets(new Set([asset.assetId]), {
      now: Date.now() + 2 * 24 * 60 * 60 * 1000,
    });
    expect(removed).toEqual([]);
    expect((await get(`/icon-assets/${asset.assetId}`)).status).toBe(200);

    // The same asset cannot pose as a Genmoji, and an unknown effect is refused.
    const asGenmoji = await put(`/workspaces/${workspace.id}`, {
      icon: { kind: "genmoji", assetId: asset.assetId, contentDescription: "Orbit" },
    });
    expect(asGenmoji.status).toBe(400);
    const badEffect = await put(`/workspaces/${workspace.id}`, {
      icon: { kind: "symbol", name: "folder", effect: "spin" },
    });
    expect(badEffect.status).toBe(400);
    expect(await workspaceIcon(workspace.id)).toEqual(image);

    // Once an animated symbol replaces it, the image is no longer kept.
    const symbol = { kind: "symbol", name: "folder", effect: "bounce" };
    const updated = await put(`/workspaces/${workspace.id}`, { icon: symbol });
    expect(updated.status).toBe(200);
    expect(await workspaceIcon(workspace.id)).toEqual(symbol);
    expect(
      storage.cleanupUnreferencedIconAssets(new Set([asset.assetId]), {
        now: Date.now() + 2 * 24 * 60 * 60 * 1000,
      }),
    ).toEqual([asset.assetId]);
    expect((await del(`/workspaces/${workspace.id}`)).status).toBeLessThan(300);
  });
});

// ── Image icons set from a host file by the CLI ──

describe("--icon-image", () => {
  type Envelope = { ok: boolean; data?: Record<string, unknown>; error?: { message: string } };
  const oppi = async (argv: string[]): Promise<Envelope> =>
    (await runCli(argv, { dataDir, forceJson: true, captureHuman: true })).json as Envelope;
  const agentIcon = async (id: string): Promise<unknown> =>
    ((await (await get(`/agents/${id}`)).json()) as { agent: { definition: { icon?: unknown } } })
      .agent.definition.icon;
  const hostFile = (name: string, bytes: Buffer | string): string => {
    const path = join(dataDir, "host-files", name);
    mkdirSync(join(dataDir, "host-files"), { recursive: true });
    writeFileSync(path, bytes);
    return path;
  };

  it("stores a host image through the upload route, sets it, and keeps it while referenced", async () => {
    const webp = webpFixture("VP8X");
    const created = await oppi([
      "agent",
      "create",
      "--name",
      "Fox",
      "--icon-image",
      hostFile("fox.webp", webp),
    ]);
    expect(created.ok, JSON.stringify(created.error)).toBe(true);
    const agentId = (created.data?.agent as { id: string }).id;
    const icon = (await agentIcon(agentId)) as { kind: string; assetId: string };
    expect(icon.kind).toBe("image");

    const served = await get(`/icon-assets/${icon.assetId}`);
    expect(served.headers.get("content-type")).toBe("image/webp");
    expect(Buffer.from(await served.arrayBuffer())).toEqual(webp);

    // A day and more later, the sweep removes an unreferenced upload and keeps the Agent's icon.
    const orphan = storage.putIconAsset(pngFixture()).assetId;
    const removed = storage.cleanupUnreferencedIconAssets(new Set([icon.assetId, orphan]), {
      now: Date.now() + 2 * 24 * 60 * 60 * 1000,
    });
    expect(removed).toEqual([orphan]);
    expect((await get(`/icon-assets/${icon.assetId}`)).status).toBe(200);

    // Update replaces it; the clear twin and --icon cannot ride along.
    const png = pngFixture({ width: 8, height: 8 });
    const updated = await oppi([
      "agent",
      "update",
      agentId,
      "--icon-image",
      hostFile("fox.png", png),
    ]);
    expect(updated.ok, JSON.stringify(updated.error)).toBe(true);
    const replaced = (await agentIcon(agentId)) as { kind: string; assetId: string };
    expect(replaced.kind).toBe("image");
    expect(replaced.assetId).not.toBe(icon.assetId);
    for (const extra of [["--clear-icon"], ["--icon", "🦊"]]) {
      const both = await oppi([
        "agent",
        "update",
        agentId,
        "--icon-image",
        hostFile("fox.png", png),
        ...extra,
      ]);
      expect(both.error?.message).toContain("cannot be used together");
    }
  });

  it("names why a file is refused and leaves the Agent's icon alone", async () => {
    const created = await oppi(["agent", "create", "--name", "Badger", "--icon", "🦡"]);
    const agentId = (created.data?.agent as { id: string }).id;
    const cases: Array<[string, string]> = [
      [hostFile("big.webp", Buffer.alloc(1024 * 1024 + 1, 0x47)), "exceeds the 1 MiB maximum"],
      [hostFile("fox.gif", gifFixture()), "use WebP for an animated icon"],
      [hostFile("notes.txt", "not an image"), "Unsupported icon asset"],
      [join(dataDir, "host-files", "missing.png"), "ENOENT"],
    ];
    for (const [file, reason] of cases) {
      const refused = await oppi(["agent", "update", agentId, "--icon-image", file]);
      expect(refused.ok).toBe(false);
      expect(refused.error?.message).toContain(`--icon-image ${file}`);
      expect(refused.error?.message).toContain(reason);
    }
    expect(await agentIcon(agentId)).toEqual({ kind: "emoji", value: "🦡" });
  });
});

// ── GET /me ──

describe("GET /me", () => {
  it("returns owner info", async () => {
    const res = await get("/me");
    const body = await res.json();
    expect(body.name).toBeTypeOf("string");
  });
});

// ── GET /server/info ──

describe("GET /server/info", () => {
  it("returns version, uptime, and capabilities", async () => {
    // The update block is absent until the server's `npm root -g` lookup finishes, which a
    // loaded host can delay past the first request.
    let res = await get("/server/info");
    let body = await res.json();
    for (let tries = 0; tries < 100 && !body.update; tries += 1) {
      await new Promise((resolve) => setTimeout(resolve, 100));
      res = await get("/server/info");
      body = await res.json();
    }
    expect(res.status).toBe(200);
    expect(body.version).toMatch(/^\d+\.\d+\.\d+$/);
    expect(body.uptime).toBeTypeOf("number");
    expect(body.os).toBeTypeOf("string");
    expect(body.runtimeUpdate).toBeUndefined();
    // Depends on the host: a developer checkout linked with `npm link` is source-link.
    expect(body.update?.installKind).toMatch(/^(npm-global|source-link|other)$/);
    expect(body.update?.status).toBe("idle");
    expect(body.update).toHaveProperty("latestVersion");
    expect(body.update?.manualCommand).toMatch(
      body.update?.installKind === "source-link"
        ? /npm run build:in-place/
        : /npm install -g oppi-server/,
    );
    expect(body.capabilities?.sessionStream?.version).toBe(1);
    expect(body.capabilities?.appEventStream?.version).toBe(2);
    expect(body.capabilities?.workspaceFileEditing).toEqual({
      version: 1,
      maxBytes: 1_048_576,
    });
    expect(body.capabilities?.extensionNativeUI).toEqual({
      version: 1,
      capabilities: [
        "extension-native-ui:v1:text-fallback",
        "extension-native-ui:v1:prompt-native",
        "extension-native-ui:v1:surface-native",
        "extension-native-ui:v1:osc8-links",
      ],
    });
  });
});

// ── Models ──

describe("GET /models", () => {
  it("returns model list", async () => {
    const res = await get("/models");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.models).toBeInstanceOf(Array);
  });
});

// ── Skills ──

describe("skills API", () => {
  it("GET /skills returns skill list", async () => {
    const res = await get("/skills");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.skills).toBeInstanceOf(Array);
  });
});

// ── Workspaces ──

describe("workspaces API", () => {
  it("GET /workspaces returns an empty list for a new install", async () => {
    const res = await get("/workspaces");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.workspaces).toEqual([]);
    expect(body.summaries).toEqual([]);
    expect(body.serverNow).toBeTypeOf("number");
  });

  it("POST /workspaces creates a workspace", async () => {
    const res = await post("/workspaces", { name: "test-ws" });
    expect(res.status).toBe(201);
    const body = await res.json();
    expect(body.workspace.id).toBeTypeOf("string");
    expect(body.workspace.name).toBe("test-ws");
  });

  it("GET /workspaces/:id returns workspace detail", async () => {
    const createRes = await post("/workspaces", { name: "detail-test" });
    const { workspace } = await createRes.json();

    const res = await get(`/workspaces/${workspace.id}`);
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.workspace.name).toBe("detail-test");
  });

  it("PUT /workspaces/:id updates workspace", async () => {
    const createRes = await post("/workspaces", { name: "before" });
    const { workspace } = await createRes.json();

    const res = await put(`/workspaces/${workspace.id}`, { name: "after" });
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.workspace.name).toBe("after");
  });

  it("PUT /workspaces/:id clears system prompt with null", async () => {
    const createRes = await post("/workspaces", {
      name: "prompt-test",
      systemPrompt: "Keep it",
      systemPromptMode: "append",
    });
    const { workspace } = await createRes.json();

    const res = await put(`/workspaces/${workspace.id}`, { systemPrompt: null });
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.workspace.systemPrompt).toBeUndefined();
    expect(body.workspace.systemPromptMode).toBe("append");
  });

  it("DELETE /workspaces/:id removes workspace", async () => {
    const createRes = await post("/workspaces", { name: "delete-me" });
    const { workspace } = await createRes.json();

    const delRes = await del(`/workspaces/${workspace.id}`);
    expect(delRes.status).toBe(200);

    const getRes = await get(`/workspaces/${workspace.id}`);
    expect(getRes.status).toBe(404);
  });

  it("GET /workspaces/:id/sessions returns sectioned workspace sessions", async () => {
    const createRes = await post("/workspaces", { name: "sessions-test" });
    const { workspace } = await createRes.json();

    const res = await get(
      `/workspaces/${workspace.id}/sessions?status=active,stopped&sinceMs=0&untilMs=${Date.now()}`,
    );
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.workspaceId).toBe(workspace.id);
    expect(body.active).toBeInstanceOf(Array);
    expect(body.stopped).toBeInstanceOf(Array);
    expect(body.active.length).toBe(0);
    expect(body.stopped.length).toBe(0);
  });

  it("GET /workspaces/:id/sessions status=stopped excludes active sessions", async () => {
    const createRes = await post("/workspaces", { name: "stopped-scope-test" });
    const { workspace } = await createRes.json();
    const now = Date.now();
    const sinceMs = now - 40 * 86_400_000;
    const untilMs = sinceMs + 86_400_000;

    storage.saveSession({
      id: `${workspace.id}-stopped-in-bucket`,
      workspaceId: workspace.id,
      workspaceName: workspace.name,
      status: "stopped",
      createdAt: sinceMs,
      lastActivity: sinceMs + 1_000,
      messageCount: 1,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
    });
    storage.saveSession({
      id: `${workspace.id}-active-outside-bucket`,
      workspaceId: workspace.id,
      workspaceName: workspace.name,
      status: "busy",
      createdAt: now,
      lastActivity: now,
      messageCount: 1,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
    });

    const res = await get(
      `/workspaces/${workspace.id}/sessions?status=stopped&sinceMs=${sinceMs}&untilMs=${untilMs}`,
    );
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.stopped.map((session: { id: string }) => session.id)).toEqual([
      `${workspace.id}-stopped-in-bucket`,
    ]);
  });

  it("GET /workspaces/:id/attention returns an authoritative empty snapshot", async () => {
    const createRes = await post("/workspaces", { name: "attention-test" });
    const { workspace } = await createRes.json();

    const res = await get(`/workspaces/${workspace.id}/attention`);
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.workspaceId).toBe(workspace.id);
    expect(body.serverNow).toBeTypeOf("number");
    expect(body.attention).toEqual({ asks: [] });
  });
});

// ── Workspace File Serving ──

describe("workspace file serving", () => {
  let wsId: string;
  let wsRoot: string;

  beforeAll(async () => {
    wsRoot = mkdtempSync(join(tmpdir(), "oppi-ws-files-"));
    mkdirSync(join(wsRoot, "output"), { recursive: true });
    // 1x1 red PNG (minimal valid PNG)
    const pngHeader = Buffer.from([
      0x89,
      0x50,
      0x4e,
      0x47,
      0x0d,
      0x0a,
      0x1a,
      0x0a, // signature
      0x00,
      0x00,
      0x00,
      0x0d,
      0x49,
      0x48,
      0x44,
      0x52, // IHDR chunk
      0x00,
      0x00,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x01, // 1x1
      0x08,
      0x02,
      0x00,
      0x00,
      0x00,
      0x90,
      0x77,
      0x53,
      0xde, // 8bit RGB + CRC
    ]);
    writeFileSync(join(wsRoot, "chart.png"), pngHeader);
    writeFileSync(join(wsRoot, "output", "figure.jpg"), Buffer.alloc(16, 0xab));
    writeFileSync(join(wsRoot, "settings.env"), "SECRET=bad");

    const res = await post("/workspaces", {
      name: "file-test",
      hostMount: wsRoot,
    });
    const body = await res.json();
    wsId = body.workspace.id;
  });

  afterAll(() => {
    rmSync(wsRoot, { recursive: true, force: true });
  });

  it("serves an image file with correct content-type", async () => {
    const res = await get(workspaceFileUrl(wsId, "chart.png"));
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("image/png");
    expect(res.headers.get("cache-control")).toBe("private, no-cache");
    const body = await res.arrayBuffer();
    expect(body.byteLength).toBeGreaterThan(0);
  });

  it("serves files in subdirectories", async () => {
    const res = await get(workspaceFileUrl(wsId, "output/figure.jpg"));
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("image/jpeg");
    const body = await res.arrayBuffer();
    expect(body.byteLength).toBe(16);
  });

  it("returns byte-identical content", async () => {
    const res = await get(workspaceFileUrl(wsId, "output/figure.jpg"));
    const buf = Buffer.from(await res.arrayBuffer());
    expect(buf).toEqual(Buffer.alloc(16, 0xab));
  });

  it("serves non-image file extensions", async () => {
    const res = await get(workspaceFileUrl(wsId, "settings.env"));
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("SECRET=bad");
  });

  it("returns 404 for nonexistent files", async () => {
    const res = await get(workspaceFileUrl(wsId, "missing.png"));
    expect(res.status).toBe(404);
  });

  it("returns 404 for nonexistent workspace", async () => {
    const res = await get(workspaceFileUrl("BOGUS", "chart.png"));
    expect(res.status).toBe(404);
    const body = await res.json();
    expect(body.error).toContain("not found");
  });

  it("serves an in-workspace symlink that points outside the root", async () => {
    const outsideFile = join(tmpdir(), `oppi-escape-target-${Date.now()}.png`);
    writeFileSync(outsideFile, "escaped");
    symlinkSync(outsideFile, join(wsRoot, "escape.png"));
    try {
      const res = await get(workspaceFileUrl(wsId, "escape.png"));
      expect(res.status).toBe(200);
      expect(await res.text()).toBe("escaped");
    } finally {
      rmSync(outsideFile, { force: true });
    }
  });

  it("no longer serves the retired legacy byte routes", async () => {
    for (const route of [
      `/workspaces/${wsId}/raw/chart.png`,
      "/files/raw?path=%2Ftmp%2Fchart.png",
      `/workspaces/${wsId}/sessions/any-session/raw/chart.png`,
    ]) {
      for (const method of ["GET", "HEAD"]) {
        const res = await fetch(`${baseUrl}${route}`, {
          method,
          headers: { Authorization: `Bearer ${token}` },
        });
        expect({ route, method, status: res.status }).toEqual({ route, method, status: 404 });
      }
    }
  });

  it("rejects requests without auth", async () => {
    const res = await get(workspaceFileUrl(wsId, "chart.png"), false);
    expect(res.status).toBe(401);
  });

  it("rejects query-param token auth for current-file reads", async () => {
    const res = await fetch(`${baseUrl}${workspaceFileUrl(wsId, "chart.png")}&token=${token}`);
    expect(res.status).toBe(401);
  });
});

// ── Workspace File Browser (raw files, directory listing, search) ──

describe("workspace file browser", () => {
  let wsId: string;
  let wsRoot: string;

  beforeAll(async () => {
    wsRoot = mkdtempSync(join(tmpdir(), "oppi-ws-browser-"));
    mkdirSync(join(wsRoot, "src", "components"), { recursive: true });
    mkdirSync(join(wsRoot, "node_modules", "dep"), { recursive: true });
    mkdirSync(join(wsRoot, ".build", "videos"), { recursive: true });
    mkdirSync(join(wsRoot, ".git", "objects"), { recursive: true });
    writeFileSync(join(wsRoot, "README.md"), "# Hello world");
    writeFileSync(join(wsRoot, "package.json"), '{"name":"test"}');
    writeFileSync(join(wsRoot, ".env"), "SECRET=bad");
    writeFileSync(join(wsRoot, "id_rsa"), "-----BEGIN RSA PRIVATE KEY-----");
    writeFileSync(join(wsRoot, "chart.png"), Buffer.alloc(16, 0xff));
    writeFileSync(join(wsRoot, "src", "index.ts"), "console.log('hi')");
    writeFileSync(
      join(wsRoot, "src", "components", "Button.tsx"),
      "export const Button = () => {}",
    );
    writeFileSync(join(wsRoot, "node_modules", "dep", "index.js"), "module.exports = {}");
    writeFileSync(join(wsRoot, ".build", "videos", "recording.mp4"), "video");
    writeFileSync(join(wsRoot, ".git", "HEAD"), "ref: refs/heads/main");

    const res = await post("/workspaces", {
      name: "browser-test",
      hostMount: wsRoot,
    });
    const body = await res.json();
    wsId = body.workspace.id;
  });

  afterAll(() => {
    rmSync(wsRoot, { recursive: true, force: true });
  });

  // ── Current-file bytes ──

  it("current-file route serves text files with correct content-type", async () => {
    const res = await get(workspaceFileUrl(wsId, "README.md"));
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("text/plain; charset=utf-8");
    expect(res.headers.get("cache-control")).toBe("private, no-cache");
    const body = await res.text();
    expect(body).toBe("# Hello world");
  });

  it("current-file route serves images with image content-type", async () => {
    const res = await get(workspaceFileUrl(wsId, "chart.png"));
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("image/png");
  });

  it("current-file route serves .env files", async () => {
    const res = await get(workspaceFileUrl(wsId, ".env"));
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("SECRET=bad");
  });

  it("current-file route serves private keys", async () => {
    const res = await get(workspaceFileUrl(wsId, "id_rsa"));
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("-----BEGIN RSA PRIVATE KEY-----");
  });

  it("current-file route serves .git directory contents", async () => {
    const res = await get(workspaceFileUrl(wsId, ".git/HEAD"));
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("ref: refs/heads/main");
  });

  // ── Directory listing ──

  it("lists workspace root directory", async () => {
    const res = await get(`/workspaces/${wsId}/contents`);
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.path).toBeTruthy();
    expect(body.entries).toBeInstanceOf(Array);
    expect(typeof body.truncated).toBe("boolean");

    const names = body.entries.map((e: { name: string }) => e.name);
    expect(names).toContain("src");
    expect(names).toContain("README.md");
    // Directory browsing shows real filesystem entries, including sensitive names.
    expect(names).toContain("node_modules");
    expect(names).toContain(".build");
    expect(names).toContain(".git");
  });

  it("lists subdirectory entries", async () => {
    const res = await get(`/workspaces/${wsId}/contents/src`);
    expect(res.status).toBe(200);
    const body = await res.json();
    const names = body.entries.map((e: { name: string }) => e.name);
    expect(names).toContain("index.ts");
    expect(names).toContain("components");
  });

  it("contents route lists workspace directories", async () => {
    const res = await get(`/workspaces/${wsId}/contents/src`);
    expect(res.status).toBe(200);
    const body = await res.json();
    const names = body.entries.map((e: { name: string }) => e.name);
    expect(names).toContain("index.ts");
    expect(names).toContain("components");
  });

  it("directory entries have correct shape", async () => {
    const res = await get(`/workspaces/${wsId}/contents`);
    const body = await res.json();
    const readme = body.entries.find((e: { name: string }) => e.name === "README.md");
    expect(readme).toBeDefined();
    expect(readme.type).toBe("file");
    expect(readme.size).toBe(13); // "# Hello world"
    expect(readme.modifiedAt).toBeGreaterThan(0);
  });

  it("returns 404 for nonexistent directory", async () => {
    const res = await get(`/workspaces/${wsId}/contents/nonexistent`);
    expect(res.status).toBe(404);
  });

  it("directory listing blocks path traversal", async () => {
    const res = await get(`/workspaces/${wsId}/contents/../`);
    expect(res.status).toBe(404);
  });

  // ── File index ──

  it("paths route returns file index for client-side search", async () => {
    const res = await get(`/workspaces/${wsId}/paths`);
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.paths).toBeInstanceOf(Array);
    expect(typeof body.truncated).toBe("boolean");
    expect(body.paths).toContain("src/components/Button.tsx");
    expect(body.paths).toContain(".env");
    expect(body.paths).toContain("id_rsa");
    expect(body.paths).not.toContain(".git/HEAD");
  });

  it("paths route returns 404 for nonexistent workspace", async () => {
    const res = await get("/workspaces/BOGUS/paths");
    expect(res.status).toBe(404);
  });

  // ── Auth ──

  it("all new endpoints require auth", async () => {
    const endpoints = [
      `/workspaces/${wsId}/contents`,
      workspaceFileUrl(wsId, "README.md"),
      `/workspaces/${wsId}/paths`,
    ];
    for (const endpoint of endpoints) {
      const res = await get(endpoint, false);
      expect(res.status).toBe(401);
    }
  });
});

// ── Sessions (workspace-scoped) ──

describe("sessions API", () => {
  it("streams authenticated session-reported files through the real router", async () => {
    const workspaceRoot = mkdtempSync(join(tmpdir(), "oppi-session-file-router-ws-"));
    const externalRoot = mkdtempSync(join(tmpdir(), "oppi-session-file-router-external-"));
    const externalFile = join(externalRoot, "movie clip.mp4");
    writeFileSync(externalFile, "0123456789", "utf8");

    try {
      const wsRes = await post("/workspaces", {
        name: "session-file-router",
        hostMount: workspaceRoot,
      });
      expect(wsRes.status).toBe(201);
      const { workspace } = await wsRes.json();
      const sessionId = `session-file-router-${Date.now()}`;
      storage.saveSession({
        id: sessionId,
        workspaceId: workspace.id,
        workspaceName: workspace.name,
        status: "stopped",
        createdAt: Date.now(),
        lastActivity: Date.now(),
        messageCount: 1,
        tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        cost: 0,
        changeStats: {
          mutatingToolCalls: 1,
          filesChanged: 1,
          changedFiles: [externalFile],
        },
      });

      const route = sessionFileUrl(sessionId, externalFile);
      const unauthorized = await fetch(`${baseUrl}${route}`);
      expect(unauthorized.status).toBe(401);

      const full = await get(route);
      expect(full.status).toBe(200);
      expect(full.headers.get("accept-ranges")).toBe("bytes");
      expect(full.headers.get("content-length")).toBe("10");
      expect(await full.text()).toBe("0123456789");

      const head = await fetch(`${baseUrl}${route}`, {
        method: "HEAD",
        headers: { Authorization: `Bearer ${token}` },
      });
      expect(head.status).toBe(200);
      expect(head.headers.get("accept-ranges")).toBe("bytes");
      expect(head.headers.get("content-length")).toBe("10");
      expect((await head.arrayBuffer()).byteLength).toBe(0);

      const singleByte = await fetch(`${baseUrl}${route}`, {
        headers: {
          Authorization: `Bearer ${token}`,
          Range: "bytes=2-2",
        },
      });
      expect(singleByte.status).toBe(206);
      expect(singleByte.headers.get("content-range")).toBe("bytes 2-2/10");
      expect(singleByte.headers.get("content-length")).toBe("1");
      expect(await singleByte.text()).toBe("2");

      const unsatisfiable = await fetch(`${baseUrl}${route}`, {
        headers: {
          Authorization: `Bearer ${token}`,
          Range: "bytes=20-30",
        },
      });
      expect(unsatisfiable.status).toBe(416);
      expect(unsatisfiable.headers.get("content-range")).toBe("bytes */10");
      expect(unsatisfiable.headers.get("content-length")).toBe("0");
    } finally {
      rmSync(workspaceRoot, { recursive: true, force: true });
      rmSync(externalRoot, { recursive: true, force: true });
    }
  });

  it("POST /workspaces/:id/sessions creates a session", async () => {
    const wsRes = await post("/workspaces", { name: "session-ws" });
    const { workspace } = await wsRes.json();

    const res = await post(`/workspaces/${workspace.id}/sessions`, {
      prompt: "say hello",
      model: "anthropic/claude-sonnet-4-20250514",
    });
    // Session creation may fail (no pi executable in test) but should not 404
    expect(res.status).not.toBe(404);
  });

  it("DELETE /workspaces/:id/sessions/:sessionId deletes metadata, traces, and attachments", async () => {
    const workspaceRoot = mkdtempSync(join(tmpdir(), "oppi-delete-session-ws-"));
    const piSessionsRoot = getPiSessionsRoot();
    mkdirSync(piSessionsRoot, { recursive: true });
    const piSessionDir = mkdtempSync(join(piSessionsRoot, "oppi-delete-session-e2e-"));
    const sessionId = `delete-e2e-${Date.now()}`;
    const jsonlPath = join(piSessionDir, "session.jsonl");
    const workspaceAttachmentDir = join(workspaceRoot, ".pi", "attachments", sessionId, "turn-1");
    const generatedAttachmentDir = join(dataDir, "session-attachments", sessionId);

    try {
      const wsRes = await post("/workspaces", {
        name: "delete-session-ws",
        hostMount: workspaceRoot,
      });
      expect(wsRes.status).toBe(201);
      const { workspace } = await wsRes.json();

      writeFileSync(
        jsonlPath,
        `${JSON.stringify({ type: "session", id: sessionId, cwd: workspaceRoot, timestamp: "2026-05-03T00:00:00.000Z" })}\n`,
      );
      await discoverLocalSessions(undefined, { dataDir });
      expect(
        listCatalogedLocalSessions(undefined, { dataDir }).sessions.some(
          (session) => session.path === jsonlPath,
        ),
      ).toBe(true);

      mkdirSync(workspaceAttachmentDir, { recursive: true });
      writeFileSync(join(workspaceAttachmentDir, "image-1.jpg"), Buffer.from("attached image"));

      const pngBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAYAAACZFr56AAAADElEQVR42mP8z8AARQAIMQH+6k9QbQAAAABJRU5ErkJggg==";
      const generatedBlocks = materializeToolMediaContentBlocks({
        dataDir,
        sessionId,
        toolCallId: "tool-image",
        contents: [
          { type: "image", data: pngBase64, mimeType: "image/png", fileName: "chart.png" },
        ],
      });
      const generatedBlock = generatedBlocks[0];
      if (
        !generatedBlock ||
        typeof generatedBlock !== "object" ||
        !("id" in generatedBlock) ||
        typeof (generatedBlock as { id?: unknown }).id !== "string"
      ) {
        throw new Error("Expected generated image attachment block with id");
      }
      const generatedAttachmentId = (generatedBlock as { id: string }).id;
      expect(existsSync(generatedAttachmentDir)).toBe(true);

      storage.saveSession({
        id: sessionId,
        workspaceId: workspace.id,
        workspaceName: workspace.name,
        status: "stopped",
        createdAt: Date.now(),
        lastActivity: Date.now(),
        messageCount: 1,
        tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        cost: 0,
        piSessionFile: jsonlPath,
        piSessionFiles: [jsonlPath],
      });

      const attachmentRoute = `/sessions/${sessionId}/attachments/${generatedAttachmentId}`;
      const attachmentBeforeDelete = await get(attachmentRoute);
      expect(attachmentBeforeDelete.status).toBe(200);

      const attachmentHead = await fetch(`${baseUrl}${attachmentRoute}`, {
        method: "HEAD",
        headers: { Authorization: `Bearer ${token}` },
      });
      expect(attachmentHead.status).toBe(200);
      expect(attachmentHead.headers.get("accept-ranges")).toBe("bytes");
      expect((await attachmentHead.arrayBuffer()).byteLength).toBe(0);

      const attachmentRange = await fetch(`${baseUrl}${attachmentRoute}`, {
        headers: {
          Authorization: `Bearer ${token}`,
          Range: "bytes=0-0",
        },
      });
      expect(attachmentRange.status).toBe(206);
      expect(attachmentRange.headers.get("content-range")).toMatch(/^bytes 0-0\/\d+$/);
      expect((await attachmentRange.arrayBuffer()).byteLength).toBe(1);

      const retiredWorkspaceAttachmentRoute = await get(
        `/workspaces/${workspace.id}/sessions/${sessionId}/attachments/${generatedAttachmentId}`,
      );
      expect(retiredWorkspaceAttachmentRoute.status).toBe(404);

      const deleteRes = await del(`/workspaces/${workspace.id}/sessions/${sessionId}`);
      expect(deleteRes.status).toBe(200);
      const body = await deleteRes.json();
      expect(body.deleted).toEqual({
        sqliteMetadata: true,
        localPiJsonlFiles: 1,
        workspaceAttachmentCopies: true,
        generatedMediaAttachments: true,
      });

      expect(storage.getSession(sessionId)).toBeUndefined();
      expect(existsSync(jsonlPath)).toBe(false);
      expect(existsSync(join(workspaceRoot, ".pi", "attachments", sessionId))).toBe(false);
      expect(existsSync(generatedAttachmentDir)).toBe(false);
      expect(
        listCatalogedLocalSessions(undefined, { dataDir }).sessions.some(
          (session) => session.path === jsonlPath,
        ),
      ).toBe(false);

      const sessionListRes = await get(
        `/workspaces/${workspace.id}/sessions?status=stopped&sinceMs=0&untilMs=${Date.now() + 1_000}`,
      );
      expect(sessionListRes.status).toBe(200);
      const sessionList = await sessionListRes.json();
      expect(
        sessionList.stopped.some(
          (session: { source?: string; path?: string }) =>
            session.source === "tui" && session.path === jsonlPath,
        ),
      ).toBe(false);
    } finally {
      rmSync(workspaceRoot, { recursive: true, force: true });
      rmSync(piSessionDir, { recursive: true, force: true });
    }
  });
});

// ── WebSocket ──

function waitForUpgradeRejection(
  ws: WebSocket,
): Promise<{ statusCode: number; headers: Record<string, string | string[] | undefined> }> {
  return new Promise((resolve, reject) => {
    const cleanup = (): void => {
      clearTimeout(timer);
      ws.off("unexpected-response", onUnexpectedResponse);
      ws.off("open", onOpen);
      ws.off("error", onError);
    };

    const onUnexpectedResponse = (
      _request: unknown,
      response: {
        statusCode?: number;
        headers: Record<string, string | string[] | undefined>;
        resume(): void;
      },
    ): void => {
      cleanup();
      response.resume();
      resolve({
        statusCode: response.statusCode ?? 0,
        headers: response.headers,
      });
    };

    const onOpen = (): void => {
      cleanup();
      ws.close();
      reject(new Error("Expected upgrade rejection but connection opened"));
    };

    const onError = (error: Error): void => {
      cleanup();
      reject(error);
    };

    const timer = setTimeout(() => {
      cleanup();
      ws.terminate();
      reject(new Error("Timed out waiting for WebSocket upgrade rejection after 30000ms"));
    }, 30_000);

    ws.once("unexpected-response", onUnexpectedResponse);
    ws.once("open", onOpen);
    ws.once("error", onError);
  });
}

describe("WebSocket", () => {
  it("rejects unauthenticated WS upgrade with Bearer challenge", async () => {
    const ws = new WebSocket(`${baseUrl.replace("http", "ws")}/workspaces/test/stream`);
    const rejection = await waitForUpgradeRejection(ws);
    expect(rejection.statusCode).toBe(401);
    expect(rejection.headers["www-authenticate"]).toBe('Bearer realm="oppi"');
  });

  it("rejects WS upgrade with malformed Authorization header", async () => {
    const ws = new WebSocket(`${baseUrl.replace("http", "ws")}/workspaces/test/stream`, {
      headers: { Authorization: "bearer malformed" },
    });

    const rejection = await waitForUpgradeRejection(ws);
    expect(rejection.statusCode).toBe(401);
    expect(rejection.headers["www-authenticate"]).toBe('Bearer realm="oppi"');
  });

  it("rejects WS upgrade to unknown path", async () => {
    const ws = new WebSocket(`${baseUrl.replace("http", "ws")}/nonexistent`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    const rejection = await waitForUpgradeRejection(ws);
    expect(rejection.statusCode).toBe(404);
  });

  it("rejects WS upgrade with mismatched Origin header", async () => {
    const ws = new WebSocket(
      `${baseUrl.replace("http", "ws")}/workspaces/test/sessions/test/stream`,
      {
        headers: {
          Authorization: `Bearer ${token}`,
          Origin: "http://evil.example.com",
        },
      },
    );
    const rejection = await waitForUpgradeRejection(ws);
    expect(rejection.statusCode).toBe(403);
  });

  it("rejects retired workspace WS path", async () => {
    const ws = new WebSocket(`${baseUrl.replace("http", "ws")}/workspaces/test/stream`, {
      headers: {
        Authorization: `Bearer ${token}`,
        Origin: baseUrl,
      },
    });
    const rejection = await waitForUpgradeRejection(ws);
    expect(rejection.statusCode).toBe(404);
  });
});

// ── Extensions ──

describe("extensions API", () => {
  it("GET /extensions returns extension list", async () => {
    const res = await get("/extensions");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.extensions).toBeInstanceOf(Array);
  });
});

// ── Server-scoped Skills and Extensions ──

describe("server resource API", () => {
  it("uses the shared owner-auth shell and serves the global catalogs", async () => {
    const unauthorized = await get("/server/resources/extensions", false);
    expect(unauthorized.status).toBe(401);

    const skills = await get("/server/resources/skills");
    expect(skills.status).toBe(200);
    expect((await skills.json()).skills).toBeInstanceOf(Array);

    const extensions = await get("/server/resources/extensions");
    expect(extensions.status).toBe(200);
    const body = (await extensions.json()) as {
      extensions: Array<{ id: string; kind: string; path?: string }>;
    };
    expect(body.extensions.some((extension) => extension.id === "oppi")).toBe(false);
  });

  it("replaces the Mobile Output Guide setting and returns a stale-write conflict", async () => {
    const current = await get("/server/mobile-output-guide");
    expect(current.status).toBe(200);
    const before = (await current.json()) as { revision: number };

    const updated = await put("/server/mobile-output-guide", {
      enabled: true,
      baseRevision: before.revision,
    });
    expect(updated.status).toBe(200);
    expect(await updated.json()).toEqual({ enabled: true, revision: before.revision + 1 });

    const stale = await put("/server/mobile-output-guide", {
      enabled: false,
      baseRevision: before.revision,
    });
    expect(stale.status).toBe(409);
    expect(await stale.json()).toEqual({
      error: "Mobile Output Guide setting changed",
      code: "revision_conflict",
      current: { enabled: true, revision: before.revision + 1 },
    });
  });

  it("rejects cwd on the server-global catalog", async () => {
    const response = await get("/server/resources/skills?cwd=%2Ftmp");
    expect(response.status).toBe(400);
    expect((await response.json()).error).toBeTypeOf("string");
  });
});

// ── Host directories ──

describe("host directories API", () => {
  it("GET /host/directories returns directory list", async () => {
    const res = await get("/host/directories");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.directories).toBeInstanceOf(Array);
  });
});

// ── Themes ──

describe("themes API", () => {
  it("GET /themes returns theme list", async () => {
    const res = await get("/themes");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.themes).toBeInstanceOf(Array);
  });

  it("GET /themes/:name returns 404 for nonexistent theme", async () => {
    const res = await get("/themes/nonexistent-theme");
    expect(res.status).toBe(404);
  });

  it("PUT /themes/:name is not part of the HTTP API", async () => {
    const res = await put("/themes/test-dark", { theme: {} });
    expect(res.status).toBe(405);
  });
});

// ── Removed user skill routes ──

describe("removed user skills API", () => {
  it("GET /me/skills returns 404", async () => {
    const res = await get("/me/skills");
    expect(res.status).toBe(404);
  });

  it("POST /me/skills returns 404", async () => {
    const res = await post("/me/skills", {
      name: "new-skill",
      sessionId: "session-123",
    });
    expect(res.status).toBe(404);
  });

  it("PUT /me/skills/:name returns 404", async () => {
    const res = await put("/me/skills/search", {
      content: '---\nname: search\ndescription: "Updated"\n---\n# Updated',
    });
    expect(res.status).toBe(404);
  });

  it("DELETE /me/skills/:name returns 404", async () => {
    const res = await del("/me/skills/search");
    expect(res.status).toBe(404);
  });
});

// ── Push registration ──

describe("push registration API", () => {
  const relay = pushRelay;
  const pushVectors = JSON.parse(
    readFileSync(
      new URL("../../protocol/push/vectors/cryptokit-hpke.json", import.meta.url),
      "utf8",
    ),
  ) as {
    recipient: { publicKey: string; keyId: string };
    xwing: { recipient: { publicKey: string; keyId: string } };
  };

  function signedRegistration(
    overrides: { relay?: string; signer?: KeyObject; sendToken?: string } = {},
  ): Record<string, unknown> {
    const identity = ensureIdentityMaterial(identityConfigForDataDir(dataDir));
    const issuedAt = Date.now();
    const sendToken = overrides.sendToken ?? "osp1.r_test.p_test.secret";
    const message = pushRegistrationMessage({
      deviceId,
      serverFingerprint: identity.fingerprint,
      keyId: pushVectors.recipient.keyId,
      publicKey: Buffer.from(pushVectors.recipient.publicKey, "base64url"),
      sendToken,
      relay: overrides.relay ?? relay,
      issuedAt,
    });
    const signature = sign("sha256", message, {
      key: overrides.signer ?? deviceKeys.privateKey,
      dsaEncoding: "ieee-p1363",
    });
    return {
      keyId: pushVectors.recipient.keyId,
      publicKey: pushVectors.recipient.publicKey,
      sendToken,
      relay: overrides.relay ?? relay,
      issuedAt,
      signature: signature.toString("base64url"),
      events: ["blocked", "error", "notify", "pairing_approval", "device_enrolled"],
      suites: ["aes-256-gcm"],
    };
  }

  afterAll(() => {
    storage.removePushRegistration(deviceId);
  });

  it("advertises the relay the server started with", async () => {
    const info = (await (await get("/server/info")).json()) as {
      capabilities: { pushNotifications?: unknown };
    };
    expect(info.capabilities.pushNotifications).toEqual({ version: 1, relay });
  });

  it("stores the key signed by the calling device and returns the pinned server key", async () => {
    const res = await put("/me/push-registration", signedRegistration());
    expect(res.status).toBe(200);
    const body = (await res.json()) as { serverPublicKey: string; keyId: string };
    const identity = ensureIdentityMaterial(identityConfigForDataDir(dataDir));
    const fingerprint = `sha256:${createHash("sha256").update(Buffer.from(body.serverPublicKey, "base64url")).digest("base64url")}`;
    expect(fingerprint).toBe(identity.fingerprint);
    expect(storage.getPushRegistrations()).toContainEqual(
      expect.objectContaining({ deviceId, keyId: pushVectors.recipient.keyId }),
    );
  });

  it("rejects a registration the device key did not sign, or minted at another relay", async () => {
    storage.removePushRegistration(deviceId);
    const otherKey = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey;
    expect(
      (await put("/me/push-registration", signedRegistration({ signer: otherKey }))).status,
    ).toBe(401);
    expect(
      (
        await put(
          "/me/push-registration",
          signedRegistration({ relay: "https://other.example.test" }),
        )
      ).status,
    ).toBe(409);
    expect(storage.getPushRegistrations().some((entry) => entry.deviceId === deviceId)).toBe(false);
  });

  it("records whether the phone accepts Live Activity pushes, and rejects a non-boolean", async () => {
    const liveActivity = () =>
      storage.getPushRegistrations().find((entry) => entry.deviceId === deviceId)?.liveActivity;
    expect(
      (await put("/me/push-registration", { ...signedRegistration(), liveActivity: true })).status,
    ).toBe(200);
    expect(liveActivity()).toBe(true);
    expect((await put("/me/push-registration", signedRegistration())).status).toBe(200);
    expect(liveActivity()).toBeUndefined();
    expect(
      (await put("/me/push-registration", { ...signedRegistration(), liveActivity: "yes" })).status,
    ).toBe(400);
  });

  it("records the envelope suites the app opens, and rejects a non-array", async () => {
    const suites = () =>
      storage.getPushRegistrations().find((entry) => entry.deviceId === deviceId)?.suites;
    expect((await put("/me/push-registration", signedRegistration())).status).toBe(200);
    expect(suites()).toEqual(["aes-256-gcm"]);
    // An app that names none is stored: the server just sends it no alert.
    expect(
      (await put("/me/push-registration", { ...signedRegistration(), suites: [] })).status,
    ).toBe(200);
    expect(suites()).toEqual([]);
    expect(
      (await put("/me/push-registration", { ...signedRegistration(), suites: "aes-256-gcm" }))
        .status,
    ).toBe(400);
  });

  it("stores an X-Wing key under its own device signature, and forgets it when the phone sends none", async () => {
    const registration = signedRegistration();
    const { keyId, publicKey: xwing } = pushVectors.xwing.recipient;
    const pqMessage = pushRegistrationPqMessage({
      deviceId,
      serverFingerprint: ensureIdentityMaterial(identityConfigForDataDir(dataDir)).fingerprint,
      pqKeyId: keyId,
      pqPublicKey: Buffer.from(xwing, "base64url"),
      keyId: registration.keyId as string,
      sendToken: registration.sendToken as string,
      relay: registration.relay as string,
      issuedAt: registration.issuedAt as number,
    });
    const pq = {
      pqKeyId: keyId,
      pqPublicKey: xwing,
      pqSignature: sign("sha256", pqMessage, {
        key: deviceKeys.privateKey,
        dsaEncoding: "ieee-p1363",
      }).toString("base64url"),
      suites: ["aes-256-gcm", "xwing-aes-256-gcm"],
    };
    const stored = () =>
      storage.getPushRegistrations().find((entry) => entry.deviceId === deviceId);

    expect((await put("/me/push-registration", { ...registration, ...pq })).status).toBe(200);
    expect(stored()).toMatchObject({ pqKeyId: keyId, pqPublicKey: xwing, suites: pq.suites });
    // Signed by another device key: refused, and the stored key stays.
    const forged = sign("sha256", pqMessage, {
      key: generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey,
      dsaEncoding: "ieee-p1363",
    }).toString("base64url");
    expect(
      (await put("/me/push-registration", { ...registration, ...pq, pqSignature: forged })).status,
    ).toBe(401);
    expect(stored()).toMatchObject({ pqKeyId: keyId });
    // A registration replaces the last one whole.
    expect((await put("/me/push-registration", signedRegistration())).status).toBe(200);
    expect(stored()).not.toHaveProperty("pqPublicKey");
  });

  it("DELETE /me/push-registration forgets the calling device's registration", async () => {
    expect((await put("/me/push-registration", signedRegistration())).status).toBe(200);
    const res = await del("/me/push-registration");
    expect(res.status).toBe(200);
    expect(storage.getPushRegistrations().some((entry) => entry.deviceId === deviceId)).toBe(false);
  });

  it("POST /me/device-token is not part of the HTTP API", async () => {
    const res = await post("/me/device-token", { deviceToken: "abcdef0123456789" });
    expect(res.status).toBe(404);
  });
});

// ── Retired workspace routes ──

describe("retired workspace routes", () => {
  it("GET /workspaces/:id/policy returns 404", async () => {
    const createRes = await post("/workspaces", { name: "policy-check" });
    expect(createRes.status).toBe(201);
    const { workspace } = await createRes.json();

    const res = await get(`/workspaces/${workspace.id}/policy`);
    expect(res.status).toBe(404);
  });

  it("GET unused workspace git/changes and system-prompt/base routes return 404", async () => {
    const createRes = await post("/workspaces", { name: "unused-route-check" });
    expect(createRes.status).toBe(201);
    const { workspace } = await createRes.json();

    const changes = await get(`/workspaces/${workspace.id}/git/changes`);
    expect(changes.status).toBe(404);

    const prompt = await get(`/workspaces/${workspace.id}/system-prompt/base`);
    expect(prompt.status).toBe(404);
  });
});

// ── Workspace lifecycle (full CRUD flow) ──

describe("workspace lifecycle", () => {
  it("full CRUD: create → update → list → get → delete → 404", async () => {
    // Create
    const createRes = await post("/workspaces", { name: "lifecycle" });
    expect(createRes.status).toBe(201);
    const { workspace } = await createRes.json();
    const id = workspace.id;

    // Update
    const updateRes = await put(`/workspaces/${id}`, { name: "lifecycle-updated" });
    expect(updateRes.status).toBe(200);

    // List contains it
    const listRes = await get("/workspaces");
    const { workspaces } = await listRes.json();
    expect(workspaces.some((w: { id: string }) => w.id === id)).toBe(true);

    // Get by ID
    const getRes = await get(`/workspaces/${id}`);
    const getBody = await getRes.json();
    expect(getBody.workspace.name).toBe("lifecycle-updated");

    // Delete
    const delRes = await del(`/workspaces/${id}`);
    expect(delRes.status).toBe(200);

    // 404 after delete
    const afterRes = await get(`/workspaces/${id}`);
    expect(afterRes.status).toBe(404);
  });

  it("refuses the retired workspace skills field instead of ignoring it", async () => {
    const createRes = await post("/workspaces", {
      name: "skill-toggle-workspace",
      skills: ["fetch"],
    });
    expect(createRes.status).toBe(400);
    expect((await createRes.json()).error).toMatch(/Unknown Workspace field "skills"/);

    const okRes = await post("/workspaces", { name: "skill-toggle-workspace" });
    const { workspace } = await okRes.json();
    const updateRes = await put(`/workspaces/${workspace.id}`, { skills: ["fetch"] });
    expect(updateRes.status).toBe(400);
    expect((await updateRes.json()).error).toMatch(/Unknown Workspace field "skills"/);
  });
});

// ── Split session WebSocket ──

describe("split session WebSocket", () => {
  it("opens the URL-bound session stream", async () => {
    const wsRes = await post("/workspaces", { name: "session-stream" });
    const { workspace } = await wsRes.json();
    const sessRes = await post(`/workspaces/${workspace.id}/sessions`, {
      model: "anthropic/claude-sonnet-4-20250514",
    });
    const { session } = await sessRes.json();

    const ws = new WebSocket(
      `${baseUrl.replace("http", "ws")}/workspaces/${workspace.id}/sessions/${session.id}/stream`,
      { headers: { Authorization: `Bearer ${token}` } },
    );

    const firstMessage = await new Promise<Record<string, unknown>>((resolve, reject) => {
      const timeout = setTimeout(() => {
        ws.terminate();
        reject(new Error("session stream did not open after 30000ms"));
      }, 30_000);
      ws.once("error", (error) => {
        clearTimeout(timeout);
        reject(error);
      });
      ws.once("message", (data) => {
        clearTimeout(timeout);
        resolve(JSON.parse(data.toString()) as Record<string, unknown>);
      });
    });
    ws.close();

    expect(firstMessage.type).toBe("stream_connected");
  });
});

describe("Needs you after the app's stream ends", () => {
  type PushNotifier = {
    deviceLeft: (deviceId: string, leave: { heardAt: number; dropped: boolean }) => void;
  };

  async function openAppEvents(): Promise<WebSocket> {
    const ws = new WebSocket(`${baseUrl.replace("http", "ws")}/app/events/stream`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    await new Promise<void>((resolve, reject) => {
      ws.once("error", reject);
      ws.once("message", () => resolve());
    });
    return ws;
  }

  function watchDeviceLeft() {
    const notifier = (server as unknown as { sessionPushNotifier: PushNotifier })
      .sessionPushNotifier;
    return vi.spyOn(notifier, "deviceLeft").mockImplementation(() => {});
  }

  it.each([
    ["going away (1001)", 1001],
    ["normal (1000)", 1000],
    ["no status code", undefined],
  ])("reports a stream the app closed as not dropped, %s", async (_name, code) => {
    const ws = await openAppEvents();
    const deviceLeft = watchDeviceLeft();
    try {
      await new Promise<void>((resolve) => {
        ws.once("close", () => resolve());
        ws.close(code);
      });
      await vi.waitFor(() => expect(deviceLeft).toHaveBeenCalledTimes(1), { timeout: 5_000 });
      expect(deviceLeft).toHaveBeenCalledWith(
        deviceId,
        expect.objectContaining({ dropped: false }),
      );
    } finally {
      deviceLeft.mockRestore();
    }
  });

  it.each([
    ["message", (ws: WebSocket) => ws.send(JSON.stringify({ type: "ping" }))],
    ["WebSocket ping", (ws: WebSocket) => ws.ping()],
  ])("reports a dropped stream with when the device last sent a %s", async (_name, sendFrame) => {
    const ws = await openAppEvents();
    const deviceLeft = watchDeviceLeft();
    try {
      await new Promise((resolve) => setTimeout(resolve, 20));
      const sentAt = Date.now();
      sendFrame(ws);
      await new Promise((resolve) => setTimeout(resolve, 100));
      ws.terminate();
      await vi.waitFor(() => expect(deviceLeft).toHaveBeenCalledTimes(1), { timeout: 5_000 });
      const [leftDeviceId, leave] = deviceLeft.mock.calls[0] ?? [];
      expect(leftDeviceId).toBe(deviceId);
      expect(leave?.dropped).toBe(true);
      expect(leave?.heardAt).toBeGreaterThanOrEqual(sentAt);
    } finally {
      deviceLeft.mockRestore();
    }
  });
});

// ── Error handling ──

describe("error handling", () => {
  it("returns 404 for unknown routes", async () => {
    const res = await get("/nonexistent/route");
    expect(res.status).toBe(404);
  });

  it("GET /sessions lists generic app-control sessions", async () => {
    const res = await get("/sessions");
    expect(res.status).toBe(200);
    const body = (await res.json()) as { sessions?: unknown; serverNow?: unknown };
    expect(Array.isArray(body.sessions)).toBe(true);
    expect(body.serverNow).toBeTypeOf("number");
  });

  it("GET /sessions/search returns empty results for unmatched query", async () => {
    const res = await get("/sessions/search?q=test&limit=10");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.results).toEqual([]);
    expect(body.totalResults).toBe(0);
  });

  it("GET /sessions/search without query returns empty results", async () => {
    const res = await get("/sessions/search");
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.results).toEqual([]);
    expect(body.sort).toBe("relevance_then_recency");
  });

  it("GET /sessions/search rejects invalid date filters", async () => {
    const res = await get("/sessions/search?q=test&since=not-a-date");
    expect(res.status).toBe(400);
  });

  it("returns 404 for nonexistent workspace", async () => {
    const res = await get("/workspaces/NONEXISTENT");
    expect(res.status).toBe(404);
  });

  it("returns 404 for nonexistent session in workspace", async () => {
    const wsRes = await post("/workspaces", { name: "err-test" });
    const { workspace } = await wsRes.json();
    const res = await get(`/workspaces/${workspace.id}/sessions/NONEXISTENT`);
    expect(res.status).toBe(404);
  });
});

// ── Auth Token Separation ──

describe("auth token separation", () => {
  it("rejects leftover dt_ on ordinary HTTP routes", async () => {
    const res = await fetch(`${baseUrl}/me`, {
      headers: { Authorization: `Bearer ${authDeviceToken}` },
    });
    expect(res.status).toBe(401);
  });

  it("rejects push-only device token for API auth", async () => {
    const res = await fetch(`${baseUrl}/me`, {
      headers: { Authorization: `Bearer ${pushOnlyToken}` },
    });
    expect(res.status).toBe(401);
  });
});

// ── Pairing Token Flow ──

type PairingTestContext = {
  storage: Storage;
  baseUrl: string;
};

async function withIsolatedPairingServer(
  run: (ctx: PairingTestContext) => Promise<void>,
): Promise<void> {
  const pairingDataDir = mkdtempSync(join(tmpdir(), "oppi-pairing-integration-"));
  const pairingStorage = new Storage(pairingDataDir);
  pairingStorage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
  }));
  pairingStorage.ensurePaired();

  const pairingServer = new Server(pairingStorage);
  await pairingServer.start();
  const pairingBaseUrl = `https://127.0.0.1:${pairingServer.port}`;

  try {
    await run({
      storage: pairingStorage,
      baseUrl: pairingBaseUrl,
    });
  } finally {
    await pairingServer.stop().catch(() => {});
    await waitForServerShutdown(pairingBaseUrl);
    rmSync(pairingDataDir, { recursive: true, force: true });
  }
}

describe("pairing token flow", () => {
  it("enrolls a device key and rejects replay", async () => {
    await withIsolatedPairingServer(
      async ({ storage: pairingStorage, baseUrl: pairingBaseUrl }) => {
        const pt = pairingStorage.issuePairingToken(90_000);

        const first = await fetch(`${pairingBaseUrl}/pair`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            pairingToken: pt,
            deviceName: "test-iphone",
            devicePublicKey: devicePublicKey(),
          }),
        });
        expect(first.status).toBe(200);
        const firstBody = (await first.json()) as {
          deviceId: string;
          accessToken: string;
          expiresAt: number;
        };
        expect(firstBody.deviceId.startsWith("dev_")).toBe(true);
        expect(firstBody.accessToken.startsWith("at_")).toBe(true);
        expect(firstBody.expiresAt).toBeGreaterThan(Date.now());

        // Issued access token works for auth.
        const auth = await fetch(`${pairingBaseUrl}/me`, {
          headers: { Authorization: `Bearer ${firstBody.accessToken}` },
        });
        expect(auth.status).toBe(200);

        // Replay rejected (even if caller identity fields differ).
        const replay = await fetch(`${pairingBaseUrl}/pair`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            pairingToken: pt,
            deviceName: "different-device",
            devicePublicKey: devicePublicKey(),
          }),
        });
        expect(replay.status).toBe(401);
      },
    );
  }, 30_000);

  it("rejects expired pairing token", async () => {
    await withIsolatedPairingServer(
      async ({ storage: pairingStorage, baseUrl: pairingBaseUrl }) => {
        const pt = pairingStorage.issuePairingToken(1_000);
        pairingStorage.mutateConfig(() => ({ pairingTokenExpiresAt: Date.now() - 1 }));

        const res = await fetch(`${pairingBaseUrl}/pair`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pairingToken: pt, devicePublicKey: devicePublicKey() }),
        });
        expect(res.status).toBe(401);
      },
    );
  });

  it("rejects missing pairingToken", async () => {
    await withIsolatedPairingServer(async ({ baseUrl: pairingBaseUrl }) => {
      const res = await fetch(`${pairingBaseUrl}/pair`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ devicePublicKey: devicePublicKey() }),
      });
      expect(res.status).toBe(400);
    });
  });

  it("rate limits repeated invalid pairing attempts", async () => {
    await withIsolatedPairingServer(async ({ baseUrl: pairingBaseUrl }) => {
      let sawRateLimit = false;
      for (let i = 0; i < 8; i++) {
        const res = await fetch(`${pairingBaseUrl}/pair`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            pairingToken: `pt_invalid_${i}`,
            devicePublicKey: devicePublicKey(),
          }),
        });
        if (res.status === 429) {
          sawRateLimit = true;
          break;
        }
        expect(res.status).toBe(401);
      }
      expect(sawRateLimit).toBe(true);
    });
  });
});
