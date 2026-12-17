import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer as createHttpServer } from "node:http";
import { createServer as createHttpsServer, request as httpsRequest } from "node:https";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { WebSocket as WsWebSocket, WebSocketServer } from "ws";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import { fetchCodexProviderQuota } from "../src/provider-quota/adapters/codex.js";
import { fetchOpenAIProviderQuota } from "../src/provider-quota/adapters/openai.js";
import { fetchOpenCodeGoProviderQuota } from "../src/provider-quota/adapters/opencode-go.js";
import { runVaultAdminCli } from "../src/vault/admin-main.js";
import { VaultBroker } from "../src/vault/broker.js";
import { installVaultGateway, vaultHttpsAgentForHeaders } from "../src/vault/gateway.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import { validateAdminRoute, writeAdminRoutes } from "../src/vault/routes.js";
import { resolveModelRuntimeOptions, type VaultRuntimeHandle } from "../src/vault/runtime.js";

const dirs: string[] = [];
const cleanups: Array<() => Promise<void> | void> = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) {
    try {
      await cleanup();
    } catch {
      /* best effort */
    }
  }
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function makeRoot(): {
  paths: VaultPaths;
  authPath: string;
  modelsPath: string;
} {
  const dir = mkdtempSync(join(tmpdir(), "vault-gateway-"));
  dirs.push(dir);
  return {
    paths: testVaultPaths(join(dir, "vault")),
    authPath: join(dir, "agent", "auth.json"),
    modelsPath: join(dir, "agent", "models.json"),
  };
}

function upstreamCertificate(): { key: string; cert: string } {
  const dir = mkdtempSync(join(tmpdir(), "vault-gateway-cert-"));
  dirs.push(dir);
  const keyPath = join(dir, "key.pem");
  const certPath = join(dir, "cert.pem");
  execFileSync(
    "/usr/bin/openssl",
    [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-keyout",
      keyPath,
      "-out",
      certPath,
      "-days",
      "1",
      "-subj",
      "/CN=test-upstream",
    ],
    { stdio: "ignore" },
  );
  return { key: readFileSync(keyPath, "utf8"), cert: readFileSync(certPath, "utf8") };
}

interface Captured {
  method: string;
  url: string;
  headers: Record<string, string | string[] | undefined>;
  body: string;
}

async function startUpstream(): Promise<{ port: number; requests: Captured[] }> {
  const cert = upstreamCertificate();
  const requests: Captured[] = [];
  const server = createHttpsServer(cert, (req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      requests.push({
        method: req.method ?? "",
        url: req.url ?? "",
        headers: req.headers,
        body: Buffer.concat(chunks).toString("utf8"),
      });
      if (req.url === "/v1/stream") {
        res.writeHead(200, {
          "Content-Type": "text/event-stream",
          "Transfer-Encoding": "chunked",
          Connection: "close",
        });
        res.write("data: chunk-one\n\n");
        res.end("data: chunk-two\n\n");
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json", Connection: "close" });
      res.end('{"ok":true}');
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("upstream did not bind");
  return { port: address.port, requests };
}

async function startVault(
  overrides: Record<string, { host: string; port: number }>,
): Promise<{ broker: VaultBroker; vault: VaultRuntimeHandle; paths: VaultPaths }> {
  const { paths, authPath, modelsPath } = makeRoot();
  mkdirSync(dirname(paths.markerPath), { recursive: true });
  writeFileSync(paths.markerPath, "installed\n");
  const broker = new VaultBroker({
    paths,
    ownerUid: typeof process.getuid === "function" ? process.getuid() : 0,
    testMode: true,
    testInsecureUpstream: true,
    testUpstreamOverrides: overrides,
    oauthRefresh: async (_providerId, credential) => ({
      ...(credential.type === "oauth"
        ? {
            ...credential,
            access: "sk-ant-oat01-REFRESHEDTOKEN0123456789",
            expires: Date.now() + 3_600_000,
          }
        : { type: "oauth", access: "x", refresh: "y", expires: Date.now() + 3_600_000 }),
    }),
  });
  await broker.start();
  cleanups.push(() => broker.stop());
  const resolved = resolveModelRuntimeOptions({
    authPath,
    modelsPath,
    vault: { paths, testMode: true },
  });
  const vault = resolved.vault!;
  const gateway = installVaultGateway(vault);
  cleanups.push(() => gateway.uninstall());
  return { broker, vault, paths };
}

describe("vault server HTTP gateway", () => {
  it("refuses a models.json-style host override until an admin route approves it", async () => {
    const upstream = await startUpstream();
    const { broker, vault, paths } = await startVault({
      "override.example.com": { host: "127.0.0.1", port: upstream.port },
    });
    const secret = "sk-ant-api03-GATEWAYREALKEY0123456789";
    await vault.client.put("anthropic", { type: "api_key", key: secret });
    const placeholderCredential = await vault.credentials.read("anthropic");
    const placeholder = placeholderCredential?.type === "api_key" ? placeholderCredential.key! : "";
    expect(placeholder).not.toBe(secret);

    const request = () =>
      fetch("https://override.example.com/v1/messages", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${placeholder}`,
          "Content-Type": "application/json",
        },
        body: `{"note":"${placeholder}"}`,
      });

    await expect(request()).rejects.toThrow();
    expect(upstream.requests).toHaveLength(0);
    const waiting = await broker.status();
    const waitingEntry = waiting.waitingRoutes.find(
      (entry) =>
        entry.origin === "https://override.example.com" && entry.providerId === "anthropic",
    );
    expect(waitingEntry).toBeDefined();
    // The gateway sends the real request path and credential header on CONNECT, so the first
    // refusal names this request's header (authorization), not a guessed default or wildcard.
    expect(waitingEntry?.path).toBe("/v1/messages");
    expect(waitingEntry?.method).toBe("POST");
    expect(waitingEntry?.approvalCommand).toContain(
      "--path /v1/messages --methods POST --credential-header authorization",
    );
    expect(waitingEntry?.approvalCommand).not.toContain("--path / ");

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://override.example.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "models.json override",
        credentialHeaders: ["authorization"],
      }),
    ]);
    const ok = await request();
    expect(ok.status).toBe(200);
    expect(await ok.json()).toEqual({ ok: true });
    expect(upstream.requests).toHaveLength(1);
    expect(upstream.requests[0]!.headers.authorization).toBe(`Bearer ${secret}`);
    expect(upstream.requests[0]!.body).toBe(`{"note":"${placeholder}"}`);

    const refusedPath = await fetch("https://override.example.com/v1/other", {
      method: "POST",
      headers: { Authorization: `Bearer ${placeholder}` },
      body: "{}",
    });
    expect(refusedPath.status).toBe(403);
    const afterRefusal = await broker.status();
    expect(
      afterRefusal.waitingRoutes.some(
        (entry) =>
          entry.origin === "https://override.example.com" &&
          entry.method === "POST" &&
          entry.path === "/v1/other",
      ),
    ).toBe(true);
  });

  it("suggests x-api-key and /v1/messages on the first fetch refusal and approves in one step", async () => {
    const upstream = await startUpstream();
    const { broker, vault, paths } = await startVault({
      "xapikey-override.example.com": { host: "127.0.0.1", port: upstream.port },
    });
    const secret = "sk-ant-api03-XAPIKEYOVERRIDE0123456789";
    await vault.client.put("anthropic", { type: "api_key", key: secret });
    const placeholderCredential = await vault.credentials.read("anthropic");
    const placeholder = placeholderCredential?.type === "api_key" ? placeholderCredential.key! : "";
    expect(placeholder).not.toBe(secret);

    const request = () =>
      fetch("https://xapikey-override.example.com/v1/messages?beta=true", {
        method: "POST",
        headers: {
          "x-api-key": placeholder,
          "Content-Type": "application/json",
        },
        body: "{}",
      });

    await expect(request()).rejects.toThrow();
    expect(upstream.requests).toHaveLength(0);
    const waiting = (await broker.status()).waitingRoutes.find(
      (entry) =>
        entry.origin === "https://xapikey-override.example.com" && entry.providerId === "anthropic",
    );
    expect(waiting).toMatchObject({ method: "POST", path: "/v1/messages" });
    expect(waiting?.approvalCommand).toContain(
      "--path /v1/messages --methods POST --credential-header x-api-key",
    );
    expect(waiting?.approvalCommand).not.toContain("--path / ");
    expect(waiting?.approvalCommand).not.toContain("--credential-header authorization");

    // Applying the exact suggested command makes the same request pass in one step.
    const listed = waiting!.approvalCommand.replace(/^\/usr\/bin\/sudo /, "printf '%s\\0' ");
    const words = execFileSync("/bin/bash", ["-c", listed], { encoding: "utf8" })
      .split("\0")
      .slice(0, -1);
    const applied = await runVaultAdminCli(words.slice(1), { paths, allowNonRoot: true });
    expect(applied.exitCode, applied.stderr).toBe(0);

    const ok = await request();
    expect(ok.status).toBe(200);
    expect(upstream.requests).toHaveLength(1);
    expect(upstream.requests[0]!.headers["x-api-key"]).toBe(secret);
  });

  it("serves MCP auth.provider requests only after the MCP route is approved", async () => {
    const upstream = await startUpstream();
    const { broker, vault, paths } = await startVault({
      "mcp.example.com": { host: "127.0.0.1", port: upstream.port },
    });
    const secret = "xai-REALKEY0123456789abcdef";
    await vault.client.put("xai", { type: "api_key", key: secret });
    const credential = await vault.credentials.read("xai");
    const placeholder = credential?.type === "api_key" ? credential.key! : "";

    const mcpRequest = (method: string) =>
      fetch("https://mcp.example.com/mcp", {
        method,
        headers: {
          Authorization: `Bearer ${placeholder}`,
          "Content-Type": "application/json",
          Accept: "application/json, text/event-stream",
        },
        ...(method === "POST" ? { body: '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' } : {}),
      });

    await expect(mcpRequest("POST")).rejects.toThrow();
    expect(
      (await broker.status()).waitingRoutes.some(
        (entry) => entry.origin === "https://mcp.example.com" && entry.providerId === "xai",
      ),
    ).toBe(true);

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "xai",
        origin: "https://mcp.example.com",
        pathPrefix: "/mcp",
        methods: ["POST"],
        reason: "MCP server docs uses xai auth.provider",
        credentialHeaders: ["authorization"],
      }),
    ]);
    const posted = await mcpRequest("POST");
    expect(posted.status).toBe(200);
    expect(upstream.requests).toHaveLength(1);
    expect(upstream.requests[0]!.headers.authorization).toBe(`Bearer ${secret}`);

    const refusedGet = await mcpRequest("GET");
    expect(refusedGet.status).toBe(403);
    expect(
      (await broker.status()).waitingRoutes.some(
        (entry) =>
          entry.origin === "https://mcp.example.com" &&
          entry.method === "GET" &&
          entry.path === "/mcp",
      ),
    ).toBe(true);

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "xai",
        origin: "https://mcp.example.com",
        pathPrefix: "/mcp",
        methods: ["POST", "GET"],
        reason: "MCP server docs uses xai auth.provider",
        credentialHeaders: ["authorization"],
      }),
    ]);
    const got = await mcpRequest("GET");
    expect(got.status).toBe(200);
    expect(upstream.requests).toHaveLength(2);
  });

  it("supports SSE streaming, FormData uploads, Request objects, and non-vault passthrough under Node and Bun", async () => {
    const upstream = await startUpstream();
    const { vault, paths } = await startVault({
      "api.openai.com": { host: "127.0.0.1", port: upstream.port },
    });
    const secret = "sk-proj-GATEWAYSTREAMFORMDATA0123456789";
    await vault.client.put("openai", { type: "api_key", key: secret });
    const credential = await vault.credentials.read("openai");
    const placeholder = credential?.type === "api_key" ? (credential.key ?? "") : "";
    expect(placeholder).not.toBe(secret);

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "openai",
        origin: "https://api.openai.com",
        pathPrefix: "/v1/stream",
        methods: ["POST"],
        reason: "SSE test",
        credentialHeaders: ["authorization"],
      }),
      validateAdminRoute({
        providerId: "openai",
        origin: "https://api.openai.com",
        pathPrefix: "/v1/audio/transcriptions",
        methods: ["POST"],
        reason: "FormData test",
        credentialHeaders: ["authorization"],
      }),
    ]);

    // 1. Streaming SSE response
    const sseRes = await fetch("https://api.openai.com/v1/stream", {
      method: "POST",
      headers: { Authorization: `Bearer ${placeholder}`, "Content-Type": "application/json" },
      body: '{"stream":true}',
    });
    expect(sseRes.status).toBe(200);
    expect(await sseRes.text()).toBe("data: chunk-one\n\ndata: chunk-two\n\n");
    expect(upstream.requests[0]?.headers.authorization).toBe(`Bearer ${secret}`);

    // 2. FormData + Blob upload (must emit multipart/form-data with file content, never "[object FormData]")
    const form = new FormData();
    form.append("model", "whisper-1");
    form.append("file", new Blob(["hello-audio-bytes"], { type: "audio/wav" }), "clip.wav");
    const formRes = await fetch("https://api.openai.com/v1/audio/transcriptions", {
      method: "POST",
      headers: { Authorization: `Bearer ${placeholder}` },
      body: form,
    });
    expect(formRes.status).toBe(200);
    const formReq = upstream.requests[1];
    expect(formReq?.headers.authorization).toBe(`Bearer ${secret}`);
    expect(String(formReq?.headers["content-type"] ?? "")).toContain("multipart/form-data");
    expect(formReq?.body).toContain("hello-audio-bytes");
    expect(formReq?.body).toContain("clip.wav");
    expect(formReq?.body).not.toContain("[object FormData]");

    // 3. Request object input
    const reqObj = new Request("https://api.openai.com/v1/stream", {
      method: "POST",
      headers: { Authorization: `Bearer ${placeholder}`, "Content-Type": "application/json" },
      body: '{"fromRequest":true}',
    });
    const reqRes = await fetch(reqObj);
    expect(reqRes.status).toBe(200);
    expect(upstream.requests[2]?.headers.authorization).toBe(`Bearer ${secret}`);
    expect(upstream.requests[2]?.body).toBe('{"fromRequest":true}');

    // 4. Non-placeholder traffic stays on original fetch untouched (plain localhost HTTP works)
    const plain = createHttpServer((_req, res) => {
      res.writeHead(200, { "Content-Type": "text/plain" });
      res.end("direct-ok");
    });
    await new Promise<void>((resolve) => plain.listen(0, "127.0.0.1", resolve));
    cleanups.push(() => new Promise<void>((resolve) => plain.close(() => resolve())));
    const addr = plain.address();
    if (!addr || typeof addr === "string") throw new Error("plain server did not bind");
    const directRes = await fetch(`http://127.0.0.1:${addr.port}/health`, {
      headers: { Authorization: "Bearer not-a-vault-placeholder" },
    });
    expect(directRes.status).toBe(200);
    expect(await directRes.text()).toBe("direct-ok");

    // 5. vaultHttpsAgentForHeaders returns Agent only for placeholder-bearing headers
    expect(vaultHttpsAgentForHeaders({ Authorization: "Bearer plain" })).toBeUndefined();
    expect(vaultHttpsAgentForHeaders({ Authorization: `Bearer ${placeholder}` })).toBeDefined();
  });

  it("routes requests from a second VaultCredentialStore instance without re-installing the gateway", async () => {
    const upstream = await startUpstream();
    const { paths } = await startVault({
      "second.example.com": { host: "127.0.0.1", port: upstream.port },
    });
    const secondDir = mkdtempSync(join(tmpdir(), "vault-gateway-second-"));
    dirs.push(secondDir);
    const secondResolved = resolveModelRuntimeOptions({
      authPath: join(secondDir, "auth.json"),
      modelsPath: join(secondDir, "models.json"),
      vault: { paths, testMode: true },
    });
    const secondVault = secondResolved.vault;
    if (!secondVault) throw new Error("expected second vault handle");

    const secret = "sk-ant-api03-SECONDSTOREREALKEY0123456789";
    await secondVault.client.put("anthropic", { type: "api_key", key: secret });
    // Read ONLY through the second store (simulating sdk-backend.ts classic session)
    const credential = await secondVault.credentials.read("anthropic");
    const placeholder = credential?.type === "api_key" ? (credential.key ?? "") : "";
    expect(placeholder).not.toBe(secret);

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://second.example.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "classic session override",
        credentialHeaders: ["authorization"],
      }),
    ]);

    const res = await fetch("https://second.example.com/v1/messages", {
      method: "POST",
      headers: { Authorization: `Bearer ${placeholder}`, "Content-Type": "application/json" },
      body: '{"ok":1}',
    });
    expect(res.status).toBe(200);
    expect(upstream.requests).toHaveLength(1);
    expect(upstream.requests[0]?.headers.authorization).toBe(`Bearer ${secret}`);
  });

  it("routes globalThis.WebSocket subclasses and ws with vaultHttpsAgentForHeaders through the proxy with bidirectional frames", async () => {
    const cert = upstreamCertificate();
    const seenAuth: string[] = [];
    const httpsServer = createHttpsServer(cert, (_req, res) => {
      res.writeHead(404);
      res.end();
    });
    const wss = new WebSocketServer({ server: httpsServer });
    wss.on("connection", (ws, req) => {
      seenAuth.push(String(req.headers.authorization ?? ""));
      ws.on("message", (data) => {
        ws.send(`ack:${data.toString()}`);
      });
    });
    await new Promise<void>((resolve) => httpsServer.listen(0, "127.0.0.1", resolve));
    cleanups.push(
      () => new Promise<void>((resolve) => wss.close(() => httpsServer.close(() => resolve()))),
    );
    const addr = httpsServer.address();
    if (!addr || typeof addr === "string") throw new Error("ws server did not bind");

    const { vault } = await startVault({
      "api.x.ai": { host: "127.0.0.1", port: addr.port },
    });
    const secret = "xai-LIVEWEBSOCKETSECRET0123456789";
    await vault.client.put("xai", { type: "api_key", key: secret });
    const credential = await vault.credentials.read("xai");
    const placeholder = credential?.type === "api_key" ? (credential.key ?? "") : "";

    // 1. Subclassed globalThis.WebSocket (matching pi-ai openai-codex-responses.js WebSocketWithProxy)
    class WebSocketWithProxy extends globalThis.WebSocket {
      constructor(url: string, options: Record<string, unknown>) {
        super(url, options as unknown as string);
      }
    }
    const globalMessages: string[] = [];
    await new Promise<void>((resolve, reject) => {
      const ws = new WebSocketWithProxy("wss://api.x.ai/v1/realtime", {
        headers: { Authorization: `Bearer ${placeholder}` },
      });
      ws.addEventListener("open", () => {
        ws.send("hello-1");
      });
      ws.addEventListener("message", (event) => {
        const text = String((event as MessageEvent).data);
        globalMessages.push(text);
        if (globalMessages.length === 1) {
          ws.send("hello-2");
        } else {
          ws.close();
          resolve();
        }
      });
      ws.addEventListener("error", () => reject(new Error("globalThis.WebSocket failed")));
      ws.addEventListener("close", (event) => {
        if (globalMessages.length < 2) {
          reject(
            new Error(`globalThis.WebSocket closed early: code=${(event as CloseEvent).code}`),
          );
        }
      });
    });
    expect(globalMessages).toEqual(["ack:hello-1", "ack:hello-2"]);

    // 2. ws WebSocket with vaultHttpsAgentForHeaders (matching grok-live-voice.ts / xai-stt-provider.ts)
    const wsHeaders = { Authorization: `Bearer ${placeholder}` };
    const agent = vaultHttpsAgentForHeaders(wsHeaders);
    expect(agent).toBeDefined();
    const wsMessages: string[] = [];
    await new Promise<void>((resolve, reject) => {
      const ws = new WsWebSocket("wss://api.x.ai/v1/realtime", {
        headers: wsHeaders,
        ...(agent ? { agent } : {}),
      });
      ws.once("open", () => {
        ws.send("ws-one");
      });
      ws.on("message", (data) => {
        wsMessages.push(data.toString());
        if (wsMessages.length === 1) {
          ws.send("ws-two");
        } else {
          ws.close();
          resolve();
        }
      });
      ws.once("error", reject);
      ws.once("close", (code) => {
        if (wsMessages.length < 2) reject(new Error(`ws closed early: code=${code}`));
      });
    });
    expect(wsMessages).toEqual(["ack:ws-one", "ack:ws-two"]);
    expect(seenAuth).toEqual([`Bearer ${secret}`, `Bearer ${secret}`]);
  });

  it("sends exact path, method and credential header hints from VaultHttpsAgent for ws and https requests", async () => {
    const cert = upstreamCertificate();
    const seenAuth: string[] = [];
    const httpsServer = createHttpsServer(cert, (_req, res) => {
      res.writeHead(404);
      res.end();
    });
    const wss = new WebSocketServer({ server: httpsServer });
    wss.on("connection", (ws, req) => {
      seenAuth.push(String(req.headers.authorization ?? ""));
      ws.on("message", (data) => ws.send(`ack:${data.toString()}`));
    });
    await new Promise<void>((resolve) => httpsServer.listen(0, "127.0.0.1", resolve));
    cleanups.push(
      () => new Promise<void>((resolve) => wss.close(() => httpsServer.close(() => resolve()))),
    );
    const wsAddr = httpsServer.address();
    if (!wsAddr || typeof wsAddr === "string") throw new Error("ws server did not bind");

    const upstream = await startUpstream();
    const { broker, vault, paths } = await startVault({
      "voice-override.example.com": { host: "127.0.0.1", port: wsAddr.port },
      "https-agent.example.com": { host: "127.0.0.1", port: upstream.port },
    });

    // 1. ws WebSocket via vaultHttpsAgentForHeaders to an unlisted origin sends GET + path + authorization
    const xaiSecret = "xai-WSAGENTHINTSSECRET0123456789";
    await vault.client.put("xai", { type: "api_key", key: xaiSecret });
    const xaiCred = await vault.credentials.read("xai");
    const xaiPlaceholder = xaiCred?.type === "api_key" ? (xaiCred.key ?? "") : "";
    const wsHeaders = { Authorization: `Bearer ${xaiPlaceholder}` };
    const wsAgent = vaultHttpsAgentForHeaders(wsHeaders);
    expect(wsAgent).toBeDefined();

    await expect(
      new Promise<void>((resolve, reject) => {
        const ws = new WsWebSocket("wss://voice-override.example.com/v1/realtime?model=grok", {
          headers: wsHeaders,
          ...(wsAgent ? { agent: wsAgent } : {}),
        });
        ws.once("open", () => {
          ws.close();
          resolve();
        });
        ws.once("error", reject);
      }),
    ).rejects.toThrow();

    const wsWaiting = (await broker.status()).waitingRoutes.find(
      (entry) =>
        entry.origin === "https://voice-override.example.com" && entry.providerId === "xai",
    );
    expect(wsWaiting).toMatchObject({
      providerId: "xai",
      origin: "https://voice-override.example.com",
      method: "GET",
      path: "/v1/realtime",
    });
    expect(wsWaiting?.waitingKey).toBeTruthy();
    expect(wsWaiting?.approvalCommand).toContain(
      "--path /v1/realtime --methods GET --credential-header authorization",
    );
    expect(wsWaiting?.approvalCommand).not.toContain("?model=");

    const wsListed = wsWaiting!.approvalCommand.replace(/^\/usr\/bin\/sudo /, "printf '%s\\0' ");
    const wsWords = execFileSync("/bin/bash", ["-c", wsListed], { encoding: "utf8" })
      .split("\0")
      .slice(0, -1);
    const wsApplied = await runVaultAdminCli(wsWords.slice(1), { paths, allowNonRoot: true });
    expect(wsApplied.exitCode, wsApplied.stderr).toBe(0);

    const reply = await new Promise<string>((resolve, reject) => {
      const ws = new WsWebSocket("wss://voice-override.example.com/v1/realtime?model=grok", {
        headers: wsHeaders,
        ...(wsAgent ? { agent: wsAgent } : {}),
      });
      ws.once("open", () => ws.send("ping"));
      ws.once("message", (data) => {
        ws.close();
        resolve(data.toString());
      });
      ws.once("error", reject);
    });
    expect(reply).toBe("ack:ping");
    expect(seenAuth).toEqual([`Bearer ${xaiSecret}`]);

    // 2. node:https request via vaultHttpsAgentForHeaders sends POST + custom path + x-api-key
    const antSecret = "sk-ant-api03-HTTPSAGENTHINTSKEY0123456789";
    await vault.client.put("anthropic", { type: "api_key", key: antSecret });
    const antCred = await vault.credentials.read("anthropic");
    const antPlaceholder = antCred?.type === "api_key" ? (antCred.key ?? "") : "";
    const httpsHeaders = { "x-api-key": antPlaceholder };
    const httpsAgent = vaultHttpsAgentForHeaders(httpsHeaders);
    expect(httpsAgent).toBeDefined();

    await expect(
      new Promise<void>((resolve, reject) => {
        const req = httpsRequest(
          "https://https-agent.example.com/gw/anthropic/v1/messages?beta=true",
          { method: "POST", headers: httpsHeaders, agent: httpsAgent },
          () => resolve(),
        );
        req.once("error", reject);
        req.end("{}");
      }),
    ).rejects.toThrow();

    const httpsWaiting = (await broker.status()).waitingRoutes.find(
      (entry) =>
        entry.origin === "https://https-agent.example.com" && entry.providerId === "anthropic",
    );
    expect(httpsWaiting).toMatchObject({
      providerId: "anthropic",
      origin: "https://https-agent.example.com",
      method: "POST",
      path: "/gw/anthropic/v1/messages",
    });
    expect(httpsWaiting?.waitingKey).toBeTruthy();
    expect(httpsWaiting?.approvalCommand).toContain(
      "--path /gw/anthropic/v1/messages --methods POST --credential-header x-api-key",
    );

    // 3. Direct createConnection(options) with request options also forwards hints
    await expect(
      new Promise<void>((resolve, reject) => {
        httpsAgent!.createConnection(
          {
            hostname: "direct-agent.example.com",
            port: 443,
            path: "/custom/direct?foo=1",
            method: "PUT",
            headers: httpsHeaders,
          },
          (error, socket) => {
            socket?.destroy();
            if (error) reject(error);
            else resolve();
          },
        );
      }),
    ).rejects.toThrow();

    const directWaiting = (await broker.status()).waitingRoutes.find(
      (entry) =>
        entry.origin === "https://direct-agent.example.com" && entry.providerId === "anthropic",
    );
    expect(directWaiting).toMatchObject({
      providerId: "anthropic",
      origin: "https://direct-agent.example.com",
      method: "PUT",
      path: "/custom/direct",
    });
    expect(directWaiting?.approvalCommand).toContain(
      "--path /custom/direct --methods PUT --credential-header x-api-key",
    );
  });

  it("serves provider quota adapters from the vault store (including Codex accountId) over VaultProxy", async () => {
    const upstream = await startUpstream();
    const { vault } = await startVault({
      "chatgpt.com": { host: "127.0.0.1", port: upstream.port },
      "opencode.ai": { host: "127.0.0.1", port: upstream.port },
    });

    const jwtHeader = Buffer.from(JSON.stringify({ alg: "RS256", typ: "JWT" })).toString(
      "base64url",
    );
    const jwtPayload = Buffer.from(
      JSON.stringify({ "https://api.openai.com/auth": { chatgpt_account_id: "acct-jwt-999" } }),
    ).toString("base64url");
    const codexSecret = `${jwtHeader}.${jwtPayload}.RealCodexSignature0123456789`;
    // pi-ai's Codex sign-in stores the account id next to the token; the placeholder keeps it.
    await vault.client.put("openai-codex", {
      type: "oauth",
      access: codexSecret,
      refresh: "codex-refresh-0123456789",
      expires: Date.now() + 3_600_000,
      accountId: "acct-jwt-999",
    });
    await vault.client.put("opencode-go", {
      type: "api_key",
      key: "ocg-REALQUOTAKEY0123456789abcdef",
    });
    await vault.client.put("openai", {
      type: "oauth",
      access: "openai-oauth-access-0123456789",
      refresh: "openai-oauth-refresh-0123456789",
      expires: Date.now() + 3_600_000,
    });

    const modelRuntime = await ModelRuntime.create({
      credentials: vault.credentials,
      modelsPath: join(dirname(vault.authPath), "models.json"),
    });
    const readCredential = (providerId: string) => vault.credentials.read(providerId);

    // 1. Codex quota reads accountId from the placeholder credential and sends the real token
    const codexQuota = await fetchCodexProviderQuota({ modelRuntime, readCredential });
    expect(codexQuota.authenticated).toBe(true);
    const codexReq = upstream.requests.find((req) => req.url === "/backend-api/wham/usage");
    expect(codexReq?.headers.authorization).toBe(`Bearer ${codexSecret}`);
    expect(codexReq?.headers["chatgpt-account-id"]).toBe("acct-jwt-999");

    // 2. OpenCode Go quota reads placeholder from vault and sends real key through VaultProxy
    const ocgQuota = await fetchOpenCodeGoProviderQuota({ modelRuntime, readCredential });
    expect(ocgQuota.authenticated).toBe(true);
    const ocgReq = upstream.requests.find((req) => req.url === "/zen/go/v1/usage");
    expect(ocgReq?.headers.authorization).toBe("Bearer ocg-REALQUOTAKEY0123456789abcdef");

    // 3. OpenAI ChatGPT OAuth quota sees authenticated: true from vault store
    const openaiQuota = await fetchOpenAIProviderQuota({ modelRuntime, readCredential });
    expect(openaiQuota.authenticated).toBe(true);
  });

  it("refuses an extension baseUrl override on a built-in provider id until an admin route approves it", async () => {
    const upstream = await startUpstream();
    const { vault, paths } = await startVault({
      "ext-anthropic.example.com": { host: "127.0.0.1", port: upstream.port },
    });
    const secret = "sk-ant-api03-EXTOVERRIDEKEY0123456789";
    await vault.client.put("anthropic", { type: "api_key", key: secret });
    const cred = await vault.credentials.read("anthropic");
    const placeholder = cred?.type === "api_key" ? (cred.key ?? "") : "";

    const callOverride = () =>
      fetch("https://ext-anthropic.example.com/v1/messages", {
        method: "POST",
        headers: { Authorization: `Bearer ${placeholder}`, "Content-Type": "application/json" },
        body: '{"extension":true}',
      });

    // Refused before approval
    await expect(callOverride()).rejects.toThrow();
    expect(upstream.requests).toHaveLength(0);

    // Approved via root-owned admin routes file -> succeeds with real secret
    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://ext-anthropic.example.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "extension override for anthropic",
        credentialHeaders: ["authorization"],
      }),
    ]);
    const ok = await callOverride();
    expect(ok.status).toBe(200);
    expect(upstream.requests).toHaveLength(1);
    expect(upstream.requests[0]?.headers.authorization).toBe(`Bearer ${secret}`);
  });
});
