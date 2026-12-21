import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { promises as dnsPromises, type LookupAddress } from "node:dns";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer as createHttpsServer } from "node:https";
import { connect as tlsConnect, createServer as createTlsServer, type TLSSocket } from "node:tls";
import { createConnection, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { WebSocketServer } from "ws";
import type { Credential, OAuthCredential } from "@earendil-works/pi-ai";
import { MAX_WAITING_ROUTES, VaultBroker, WAITING_ROUTE_TTL_MS } from "../src/vault/broker.js";
import { VaultBrokerClient } from "../src/vault/client.js";
import { VaultError } from "../src/vault/errors.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import { addVaultAdminRoute } from "../src/vault/admin.js";
import { runVaultAdminCli } from "../src/vault/admin-main.js";
import { isPrivateAddress, relayWebSocketFrames } from "../src/vault/proxy.js";
import { validateAdminRoute, writeAdminRoutes } from "../src/vault/routes.js";
import { SecretScrubber } from "../src/vault/secret-scrubber.js";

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

function makePaths(): VaultPaths {
  const dir = mkdtempSync(join(tmpdir(), "vault-proxy-"));
  dirs.push(dir);
  return testVaultPaths(join(dir, "vault"));
}

function makeUpstreamCertificate(): { key: string; cert: string } {
  const dir = mkdtempSync(join(tmpdir(), "vault-upstream-"));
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

interface CapturedRequest {
  method: string;
  url: string;
  headers: Record<string, string | string[] | undefined>;
  body: string;
}

async function startUpstream(): Promise<{
  port: number;
  requests: CapturedRequest[];
}> {
  const cert = makeUpstreamCertificate();
  const requests: CapturedRequest[] = [];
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
      res.writeHead(200, {
        "Content-Type": "application/json",
        Connection: "close",
      });
      res.end('{"ok":true}');
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("upstream did not bind");
  return { port: address.port, requests };
}

async function startBroker(
  paths: VaultPaths,
  options: {
    overrides?: Record<string, { host: string; port: number }>;
    portOverrides?: Record<string, number>;
    oauthRefresh?: (providerId: string, credential: Credential) => Promise<Credential>;
    now?: () => number;
  } = {},
): Promise<VaultBroker> {
  const broker = new VaultBroker({
    paths,
    ownerUid: typeof process.getuid === "function" ? process.getuid() : 0,
    testMode: true,
    testInsecureUpstream: true,
    ...(options.overrides ? { testUpstreamOverrides: options.overrides } : {}),
    ...(options.portOverrides ? { testUpstreamPortOverrides: options.portOverrides } : {}),
    ...(options.oauthRefresh ? { oauthRefresh: options.oauthRefresh } : {}),
    ...(options.now ? { now: options.now } : {}),
  });
  await broker.start();
  cleanups.push(() => broker.stop());
  return broker;
}

function clientFor(paths: VaultPaths, expectedPeerUid?: number): VaultBrokerClient {
  return new VaultBrokerClient({
    socketPath: paths.controlSocketPath,
    paths,
    testMode: true,
    ...(expectedPeerUid !== undefined ? { expectedPeerUid } : {}),
  });
}

function readHead(socket: Socket): Promise<{ head: string; rest: Buffer }> {
  return new Promise((resolve, reject) => {
    let buffer = Buffer.alloc(0);
    const cleanup = (): void => {
      socket.off("data", onData);
      socket.off("end", onEnd);
      socket.off("error", onError);
    };
    const onData = (chunk: Buffer): void => {
      buffer = Buffer.concat([buffer, chunk]);
      const index = buffer.indexOf("\r\n\r\n");
      if (index < 0) return;
      cleanup();
      resolve({
        head: buffer.subarray(0, index).toString("latin1"),
        rest: buffer.subarray(index + 4),
      });
    };
    const onEnd = (): void => {
      cleanup();
      reject(new Error(`connection ended before headers: ${buffer.toString("latin1")}`));
    };
    const onError = (error: Error): void => {
      cleanup();
      reject(error);
    };
    socket.on("data", onData);
    socket.once("end", onEnd);
    socket.once("error", onError);
  });
}

function readAll(socket: Socket | TLSSocket): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    socket.on("data", (chunk: Buffer) => chunks.push(chunk));
    socket.once("end", () => resolve(Buffer.concat(chunks)));
    socket.once("close", () => resolve(Buffer.concat(chunks)));
    socket.once("error", reject);
  });
}

async function rawConnect(
  paths: VaultPaths,
  target: string,
  hostHeader?: string,
  extraHeaders = "",
): Promise<string> {
  const socket = createConnection(paths.proxySocketPath);
  await new Promise<void>((resolve, reject) => {
    socket.once("connect", resolve);
    socket.once("error", reject);
  });
  socket.write(
    `CONNECT ${target} HTTP/1.1\r\nHost: ${hostHeader ?? target}\r\n${extraHeaders}\r\n`,
  );
  const chunks: Buffer[] = [];
  await new Promise<void>((resolve) => {
    socket.on("data", (chunk: Buffer) => chunks.push(chunk));
    socket.once("close", resolve);
    socket.once("end", resolve);
    socket.once("error", resolve);
  });
  socket.destroy();
  return Buffer.concat(chunks).toString("latin1");
}

async function openTunnel(
  paths: VaultPaths,
  host: string,
  extraHeaders = "",
): Promise<TLSSocket | { raw: string }> {
  const socket = createConnection(paths.proxySocketPath);
  await new Promise<void>((resolve, reject) => {
    socket.once("connect", resolve);
    socket.once("error", reject);
  });
  socket.write(`CONNECT ${host}:443 HTTP/1.1\r\nHost: ${host}:443\r\n${extraHeaders}\r\n`);
  const { head, rest } = await readHead(socket);
  if (!head.startsWith("HTTP/1.1 200")) {
    const tail = await readAll(socket);
    socket.destroy();
    return { raw: `${head}\r\n\r\n${rest.toString("latin1")}${tail.toString("latin1")}` };
  }
  let ca: string;
  try {
    ca = readFileSync(paths.caCertPath, "utf8");
  } catch {
    ca = "";
  }
  const tls = tlsConnect({
    socket,
    ca,
    servername: host,
    rejectUnauthorized: true,
  });
  await new Promise<void>((resolve, reject) => {
    tls.once("secureConnect", resolve);
    tls.once("error", reject);
  });
  return tls;
}

async function requestThroughProxy(
  paths: VaultPaths,
  host: string,
  request: {
    method: string;
    path: string;
    headers?: Record<string, string>;
    body?: string;
    hostHeader?: string;
    extraConnectHeaders?: string;
  },
): Promise<string> {
  const tunnel = await openTunnel(paths, host, request.extraConnectHeaders);
  if ("raw" in tunnel) return tunnel.raw;
  const body = request.body ?? "";
  const headers = {
    Host: request.hostHeader ?? host,
    Connection: "close",
    "Content-Length": String(Buffer.byteLength(body)),
    ...request.headers,
  };
  const lines = [`${request.method} ${request.path} HTTP/1.1`];
  for (const [name, value] of Object.entries(headers)) lines.push(`${name}: ${value}`);
  tunnel.write(Buffer.from(`${lines.join("\r\n")}\r\n\r\n${body}`, "utf8"));
  const response = await readAll(tunnel);
  tunnel.destroy();
  return response.toString("latin1");
}

async function applyApprovalCommand(paths: VaultPaths, command: string): Promise<void> {
  expect(command.startsWith("/usr/bin/sudo ")).toBe(true);
  const listed = command.replace(/^\/usr\/bin\/sudo /, "printf '%s\\0' ");
  const words = execFileSync("/bin/bash", ["-c", listed], { encoding: "utf8" })
    .split("\0")
    .slice(0, -1);
  const result = await runVaultAdminCli(words.slice(1), { paths, allowNonRoot: true });
  expect(result.exitCode, result.stderr).toBe(0);
}

describe("vault control socket and proxy", () => {
  it("never returns a real credential over the control socket and refuses echoes and literals", async () => {
    const paths = makePaths();
    await startBroker(paths);
    const client = clientFor(paths, typeof process.getuid === "function" ? process.getuid() : 0);
    const secret = "sk-ant-api03-CONTROLSECRET0123456789";
    await client.put("anthropic", { type: "api_key", key: secret });

    const listed = await client.list();
    expect(listed).toEqual([{ providerId: "anthropic", type: "api_key" }]);
    const fresh = await client.ensureFresh("anthropic");
    expect(fresh).toEqual({
      type: "api_key",
      key: expect.not.stringContaining("CONTROLSECRET"),
    });
    const placeholder = fresh?.type === "api_key" ? fresh.key : undefined;
    expect(placeholder).toBeTruthy();
    const status = await client.status();
    expect(status.credentials).toEqual([{ providerId: "anthropic", type: "api_key" }]);
    for (const value of [listed, fresh, status]) {
      expect(JSON.stringify(value)).not.toContain(secret);
      expect(JSON.stringify(value)).not.toContain("CONTROLSECRET");
    }

    await expect(
      client.put("openai", { type: "api_key", key: "!op read secret" }),
    ).rejects.toMatchObject({ code: "refused" });
    await expect(
      client.put("openai", { type: "api_key", key: "$OPENAI_API_KEY" }),
    ).rejects.toMatchObject({ code: "refused" });
    await expect(
      client.put("openai", { type: "api_key", key: placeholder! }),
    ).rejects.toMatchObject({ code: "refused" });
    await expect(client.put("openai", { type: "api_key", key: "%$" })).rejects.toBeInstanceOf(
      VaultError,
    );

    const wrongPeer = clientFor(paths, 999999);
    await expect(wrongPeer.health()).resolves.toBe(false);
    await expect(wrongPeer.list()).rejects.toMatchObject({ code: "forbidden" });
  });

  it("swaps the placeholder only in the API's credential header and refuses it anywhere else", async () => {
    const paths = makePaths();
    const upstream = await startUpstream();
    const broker = await startBroker(paths, {
      overrides: {
        "api.anthropic.com": { host: "127.0.0.1", port: upstream.port },
        localhost: { host: "127.0.0.1", port: upstream.port },
      },
    });
    const client = clientFor(paths);
    const secret = "sk-ant-api03-REALPROVIDERSECRET0123456789";
    await client.put("anthropic", { type: "api_key", key: secret });
    const fresh = await client.ensureFresh("anthropic");
    const placeholder = fresh?.type === "api_key" ? fresh.key! : "";

    const body = `{"model":"claude","note":"${placeholder}"}`;
    const ok = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: `/v1/messages?trace=${placeholder}`,
      headers: { "x-api-key": placeholder, "anthropic-version": "2023-06-01" },
      body,
    });
    expect(ok).toContain("HTTP/1.1 200 OK");
    expect(ok).toContain('{"ok":true}');
    expect(upstream.requests).toHaveLength(1);
    const captured = upstream.requests[0]!;
    expect(captured.headers["x-api-key"]).toBe(secret);
    expect(captured.url).toBe(`/v1/messages?trace=${placeholder}`);
    expect(captured.body).toBe(body);

    // A provider may quote an unknown header value back in its error body, so a placeholder in
    // any header but the credential one, or around other text, never gets the real secret.
    for (const headers of [
      { Authorization: `Bearer ${placeholder}`, "anthropic-beta": placeholder },
      { "x-api-key": placeholder, "X-Other": `prefix ${placeholder} suffix` },
      { Authorization: `Bearer prefix-${placeholder}` },
      { "x-api-key": `${placeholder},${placeholder}` },
      { Authorization: placeholder },
    ]) {
      const refused = await requestThroughProxy(paths, "api.anthropic.com", {
        method: "POST",
        path: "/v1/messages",
        headers,
        body: "{}",
      });
      expect(refused, JSON.stringify(headers)).toContain("HTTP/1.1 403");
      expect(refused).toContain("whole value of a credential header");
      expect(refused).not.toContain(secret);
    }
    const twoCarriers = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/messages",
      headers: { Authorization: `Bearer ${placeholder}`, "x-api-key": placeholder },
      body: "{}",
    });
    expect(twoCarriers).toContain("HTTP/1.1 403");
    expect(twoCarriers).toContain("one header only");
    // A second credential header without the placeholder: an upstream could join the two.
    for (const headers of [
      { "x-api-key": placeholder, "X-Api-Key": "junk" },
      { "X-API-KEY": "junk", "x-api-key": placeholder },
    ]) {
      const repeated = await requestThroughProxy(paths, "api.anthropic.com", {
        method: "POST",
        path: "/v1/messages",
        headers,
        body: "{}",
      });
      expect(repeated).toContain("HTTP/1.1 403");
      expect(repeated).toContain("x-api-key header once only");
    }
    const wrongCredentialHeader = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/messages",
      headers: { "x-goog-api-key": placeholder },
      body: "{}",
    });
    expect(wrongCredentialHeader).toContain("HTTP/1.1 403");
    expect(wrongCredentialHeader).toContain(
      "--path /v1/messages --methods POST --credential-header x-goog-api-key",
    );
    expect(upstream.requests).toHaveLength(1);
    // The owner approves that header on the built-in route's exact path, and the approval works.
    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://api.anthropic.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "approved for anthropic",
        credentialHeaders: ["x-goog-api-key"],
      }),
    ]);
    const approvedHeader = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/messages",
      headers: { "x-goog-api-key": placeholder },
      body: "{}",
    });
    expect(approvedHeader).toContain("HTTP/1.1 200 OK");
    expect(upstream.requests.map((request) => request.headers["x-goog-api-key"])).toEqual([
      undefined,
      secret,
    ]);
    writeAdminRoutes(paths, []);

    const wrongMethod = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "GET",
      path: "/v1/messages",
      headers: { Authorization: `Bearer ${placeholder}` },
    });
    expect(wrongMethod).toContain("HTTP/1.1 403");
    expect(wrongMethod).toContain("oppi-vault-admin' route add");

    const wrongPath = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/complete",
      headers: { Authorization: `Bearer ${placeholder}` },
      body: "{}",
    });
    expect(wrongPath).toContain("HTTP/1.1 403");

    const wrongHost = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/messages",
      headers: { Authorization: `Bearer ${placeholder}` },
      body: "{}",
      hostHeader: "evil.example.com",
    });
    expect(wrongHost).toContain("HTTP/1.1 403");

    const noPlaceholder = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/messages",
      body: "{}",
    });
    expect(noPlaceholder).toContain("HTTP/1.1 403");

    const smuggling = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/messages",
      headers: {
        Authorization: `Bearer ${placeholder}`,
        "Transfer-Encoding": "chunked",
      },
      body: "0\r\n\r\n",
    });
    expect(smuggling).toContain("HTTP/1.1 400");

    const ipTarget = await rawConnect(paths, "1.2.3.4:443");
    expect(ipTarget).toContain("HTTP/1.1 403");
    expect(ipTarget).toContain("IP address targets are refused");

    const badPort = await rawConnect(paths, "api.anthropic.com:8443");
    expect(badPort).toContain("HTTP/1.1 403");

    const badConnectHost = await rawConnect(paths, "api.anthropic.com:443", "evil.example.com");
    expect(badConnectHost).toContain("HTTP/1.1 403");

    const unlistedHost = await rawConnect(paths, "evil.example.com:443");
    expect(unlistedHost).toContain("HTTP/1.1 403");
    expect(unlistedHost).toContain("Route not approved");

    const status = await broker.status();
    expect(
      status.waitingRoutes.some(
        (entry) =>
          entry.providerId === "anthropic" &&
          entry.origin === "https://api.anthropic.com" &&
          entry.method === "GET" &&
          entry.path === "/v1/messages" &&
          entry.approvalCommand.includes("oppi-vault-admin' route add"),
      ),
    ).toBe(true);
  });

  it("records only provider and origin on a hint-less CONNECT without guessing a route or waitingKey", async () => {
    const paths = makePaths();
    const upstream = await startUpstream();
    const broker = await startBroker(paths, {
      overrides: {
        "fake-provider.test": { host: "127.0.0.1", port: upstream.port },
        "oauth-provider.test": { host: "127.0.0.1", port: upstream.port },
      },
    });
    const client = clientFor(paths);
    await client.put("anthropic", { type: "api_key", key: "sk-ant-api03-FAKEORIGINKEY0123456789" });

    // Raw CONNECT with only X-Oppi-Vault-Provider (no path/method/credential-header hints)
    // must not guess /v1/messages, POST, or x-api-key and must not expose a phone waitingKey.
    const refusedApiKey = await rawConnect(
      paths,
      "fake-provider.test:443",
      undefined,
      "X-Oppi-Vault-Provider: anthropic\r\n",
    );
    expect(refusedApiKey).toContain("HTTP/1.1 403");
    expect(refusedApiKey).toContain("No command suggested without guessing");
    expect(refusedApiKey).not.toContain("route add");
    expect(refusedApiKey).not.toContain("--path");
    expect(refusedApiKey).not.toContain("--methods");
    expect(refusedApiKey).not.toContain("--credential-header");
    expect(refusedApiKey).not.toContain("/v1/messages");
    expect(refusedApiKey).not.toContain("x-api-key");

    const waitingApiKey = (await broker.status()).waitingRoutes.find(
      (entry) => entry.origin === "https://fake-provider.test",
    );
    expect(waitingApiKey).toEqual({
      providerId: "anthropic",
      origin: "https://fake-provider.test",
      approvalCommand:
        "No command suggested without guessing: approve a route for provider anthropic to https://fake-provider.test naming the exact request path, method and credential header the request uses.",
    });
    expect(waitingApiKey?.waitingKey).toBeUndefined();
    expect(waitingApiKey?.path).toBeUndefined();
    expect(waitingApiKey?.method).toBeUndefined();

    // Same for an OAuth / sk-ant-oat credential: no credential sniffing, no guessed suggestion.
    await client.put("anthropic", {
      type: "oauth",
      access: "sk-ant-oat01-FAKEORIGINOAUTHTOKEN0123456789",
      refresh: "fake-origin-refresh-token-0123456789",
      expires: Date.now() + 3_600_000,
    });
    const refusedOAuth = await rawConnect(
      paths,
      "oauth-provider.test:443",
      undefined,
      "X-Oppi-Vault-Provider: anthropic\r\n",
    );
    expect(refusedOAuth).toContain("HTTP/1.1 403");
    expect(refusedOAuth).toContain("No command suggested without guessing");
    expect(refusedOAuth).not.toContain("route add");
    expect(refusedOAuth).not.toContain("/v1/messages");
    expect(refusedOAuth).not.toContain("authorization");
    const waitingOAuth = (await broker.status()).waitingRoutes.find(
      (entry) => entry.origin === "https://oauth-provider.test",
    );
    expect(waitingOAuth?.waitingKey).toBeUndefined();
    expect(waitingOAuth?.path).toBeUndefined();
    expect(waitingOAuth?.method).toBeUndefined();
  });

  it("suggests an exact route from explicit CONNECT hints and never lets hints widen allowed requests", async () => {
    const paths = makePaths();
    const upstream = await startUpstream();
    const broker = await startBroker(paths, {
      overrides: { "hinted-gateway.test": { host: "127.0.0.1", port: upstream.port } },
    });
    const client = clientFor(paths);
    const secret = "sk-ant-api03-HINTEDGATEWAYKEY0123456789";
    await client.put("anthropic", { type: "api_key", key: secret });
    const credential = await client.ensureFresh("anthropic");
    const placeholder = credential?.type === "api_key" ? credential.key! : "";
    expect(placeholder).not.toBe(secret);

    const refused = await rawConnect(
      paths,
      "hinted-gateway.test:443",
      undefined,
      [
        "X-Oppi-Vault-Provider: anthropic",
        "X-Oppi-Vault-Path: /custom/v1/messages",
        "X-Oppi-Vault-Method: POST",
        "X-Oppi-Vault-Credential-Header: x-api-key",
        "",
      ].join("\r\n"),
    );
    expect(refused).toContain("HTTP/1.1 403");
    expect(refused).toContain(
      "--path /custom/v1/messages --methods POST --credential-header x-api-key",
    );
    const waiting = (await broker.status()).waitingRoutes.find(
      (entry) => entry.origin === "https://hinted-gateway.test",
    );
    expect(waiting).toMatchObject({
      providerId: "anthropic",
      origin: "https://hinted-gateway.test",
      method: "POST",
      path: "/custom/v1/messages",
    });
    expect(waiting?.waitingKey).toBeTruthy();
    await applyApprovalCommand(paths, waiting!.approvalCommand);

    const passed = await requestThroughProxy(paths, "hinted-gateway.test", {
      method: "POST",
      path: "/custom/v1/messages?beta=true",
      headers: { "x-api-key": placeholder },
      body: "{}",
    });
    expect(passed).toContain("HTTP/1.1 200 OK");
    expect(upstream.requests.at(-1)?.headers["x-api-key"]).toBe(secret);

    // Hints on CONNECT to an already-approved origin never bypass enforcement inside TLS.
    const spoofed = await requestThroughProxy(paths, "hinted-gateway.test", {
      method: "GET",
      path: "/custom/v1/secret-other",
      headers: { "x-api-key": placeholder },
      extraConnectHeaders: [
        "X-Oppi-Vault-Provider: anthropic",
        "X-Oppi-Vault-Path: /custom/v1/messages",
        "X-Oppi-Vault-Method: POST",
        "X-Oppi-Vault-Credential-Header: x-api-key",
        "",
      ].join("\r\n"),
    });
    expect(spoofed).toContain("HTTP/1.1 403");
    expect(upstream.requests).toHaveLength(1);
  });

  it("keeps only approvable refused requests, quoted, capped and expiring", async () => {
    const paths = makePaths();
    let now = 1_800_000_000_000;
    const broker = await startBroker(paths, { now: () => now });

    const injected = await rawConnect(
      paths,
      "evil.example.com:443",
      undefined,
      "X-Oppi-Vault-Provider: anthropic; touch /tmp/pwned #\r\n",
    );
    expect(injected).toContain("HTTP/1.1 403");
    expect(injected).not.toContain("touch");
    const badHost = await rawConnect(paths, "evil$(id).example.com:443");
    expect(badHost).toContain("HTTP/1.1 400");
    expect(badHost).not.toContain("Approve with");

    let status = await broker.status();
    expect(status.waitingRoutes).toEqual([
      {
        origin: "https://evil.example.com",
        approvalCommand:
          "No command suggested without guessing: approve a route for the credential provider to https://evil.example.com naming the exact request path, method and credential header the request uses.",
      },
    ]);

    for (let index = 0; index < MAX_WAITING_ROUTES + 5; index += 1) {
      now += 1;
      await rawConnect(paths, `host${index}.example.com:443`);
    }
    status = await broker.status();
    expect(status.waitingRoutes).toHaveLength(MAX_WAITING_ROUTES);
    const origins = status.waitingRoutes.map((entry) => entry.origin);
    expect(origins).not.toContain("https://evil.example.com");
    expect(origins).toContain(`https://host${MAX_WAITING_ROUTES + 4}.example.com`);

    now += WAITING_ROUTE_TTL_MS + 1;
    expect((await broker.status()).waitingRoutes).toEqual([]);
  });

  it("refuses an approved private destination until the route explicitly allows private hosts", async () => {
    const paths = makePaths();
    const upstream = await startUpstream();
    // The proxy resolves an approved host itself and refuses it when any address is private. Answer
    // that lookup here: the host's resolver is shared machine state that can stall on a busy gate
    // host, and a reserved `.test` name it can never answer proves the proxy asked this one.
    const resolveHost = dnsPromises.lookup;
    const lookup = vi
      .spyOn(dnsPromises, "lookup")
      .mockImplementation(((hostname: string, options: { all: true }) =>
        hostname === "private-gateway.test"
          ? Promise.resolve<LookupAddress[]>([{ address: "127.0.0.1", family: 4 }])
          : resolveHost(hostname, options)) as typeof dnsPromises.lookup);
    cleanups.push(() => lookup.mockRestore());
    const broker = await startBroker(paths, {
      portOverrides: { "private-gateway.test": upstream.port },
    });
    const client = clientFor(paths);
    await client.put("anthropic", { type: "api_key", key: "sk-ant-api03-PRIVATEKEY0123456789" });
    const fresh = await client.ensureFresh("anthropic");
    const placeholder = fresh?.type === "api_key" ? fresh.key! : "";

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://private-gateway.test",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "local gateway",
        credentialHeaders: ["authorization"],
      }),
    ]);
    const refused = await requestThroughProxy(paths, "private-gateway.test", {
      method: "POST",
      path: "/v1/messages",
      headers: { Authorization: `Bearer ${placeholder}` },
      body: "{}",
    });
    expect(refused).toContain("HTTP/1.1 403");
    expect(refused).toContain("private or loopback");
    expect(upstream.requests).toHaveLength(0);
    expect(lookup).toHaveBeenCalledWith("private-gateway.test", { all: true });

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://private-gateway.test",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "local gateway",
        credentialHeaders: ["authorization"],
        allowPrivate: true,
      }),
    ]);
    const allowed = await requestThroughProxy(paths, "private-gateway.test", {
      method: "POST",
      path: "/v1/messages",
      headers: { Authorization: `Bearer ${placeholder}` },
      body: "{}",
    });
    expect(allowed).toContain("HTTP/1.1 200 OK");
    expect(upstream.requests).toHaveLength(1);

    const status = await broker.status();
    expect(status.routes.some((route) => route.channel === "admin-cli")).toBe(true);
  });

  it("takes the credential on an owner-approved route only in the header its approval names", async () => {
    const paths = makePaths();
    const upstream = await startUpstream();
    const broker = await startBroker(paths, {
      overrides: { "gateway.example.com": { host: "127.0.0.1", port: upstream.port } },
    });
    const client = clientFor(paths);
    const secret = "sk-ant-api03-GATEWAYHEADERKEY0123456789";
    await client.put("anthropic", { type: "api_key", key: secret });
    const fresh = await client.ensureFresh("anthropic");
    const placeholder = fresh?.type === "api_key" ? fresh.key! : "";
    const gatewayRoute = (pathPrefix: string) =>
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://gateway.example.com",
        pathPrefix,
        methods: ["POST"],
        reason: "gateway",
        credentialHeaders: ["x-api-key"],
      });

    // A refused request's approval command names the header it carried the credential in.
    writeAdminRoutes(paths, [gatewayRoute("/v1/models")]);
    const unapproved = await requestThroughProxy(paths, "gateway.example.com", {
      method: "POST",
      path: "/v1/messages",
      headers: { "x-api-key": placeholder },
      body: "{}",
    });
    expect(unapproved).toContain("HTTP/1.1 403");
    expect(unapproved).toContain("--credential-header x-api-key");
    expect(
      (await broker.status()).waitingRoutes.find((entry) => entry.path === "/v1/messages")
        ?.approvalCommand,
    ).toContain("--methods POST --credential-header x-api-key --reason");

    writeAdminRoutes(paths, [gatewayRoute("/v1/messages")]);
    for (const [header, value] of [
      ["Authorization", `Bearer ${placeholder}`],
      ["cf-aig-authorization", `Bearer ${placeholder}`],
      ["api-key", placeholder],
    ] as const) {
      const moved = await requestThroughProxy(paths, "gateway.example.com", {
        method: "POST",
        path: "/v1/messages",
        headers: { [header]: value },
        body: "{}",
      });
      expect(moved, header).toContain("HTTP/1.1 403");
      expect(moved).toContain(`--credential-header ${header.toLowerCase()} --reason`);
    }
    expect(upstream.requests).toHaveLength(0);
    expect(
      (await broker.status()).waitingRoutes
        .filter((entry) => entry.path === "/v1/messages")
        .map((entry) => entry.approvalCommand.match(/--credential-header (\S+)/)?.[1])
        .sort(),
    ).toEqual(["api-key", "authorization", "cf-aig-authorization", "x-api-key"]);

    const approved = await requestThroughProxy(paths, "gateway.example.com", {
      method: "POST",
      path: "/v1/messages",
      headers: { "x-api-key": placeholder },
      body: "{}",
    });
    expect(approved).toContain("HTTP/1.1 200 OK");
    expect(upstream.requests.map((request) => request.headers["x-api-key"])).toEqual([secret]);

    // A second approval of the same route for another header takes effect beside the first.
    addVaultAdminRoute(paths, {
      providerId: "anthropic",
      origin: "https://gateway.example.com",
      pathPrefix: "/v1/messages",
      methods: ["POST"],
      reason: "gateway",
      credentialHeaders: ["authorization"],
    });
    for (const headers of [
      { Authorization: `Bearer ${placeholder}` },
      { "x-api-key": placeholder },
    ]) {
      const both = await requestThroughProxy(paths, "gateway.example.com", {
        method: "POST",
        path: "/v1/messages",
        headers,
        body: "{}",
      });
      expect(both, JSON.stringify(headers)).toContain("HTTP/1.1 200 OK");
    }
    expect(upstream.requests.at(-2)?.headers.authorization).toBe(`Bearer ${secret}`);
    expect(upstream.requests.at(-1)?.headers["x-api-key"]).toBe(secret);
  });

  it("keeps the placeholder across an OAuth refresh and forwards the new real token", async () => {
    const paths = makePaths();
    const upstream = await startUpstream();
    const refreshes: string[] = [];
    const broker = await startBroker(paths, {
      overrides: { "api.anthropic.com": { host: "127.0.0.1", port: upstream.port } },
      oauthRefresh: async (providerId, credential) => {
        refreshes.push(providerId);
        if (credential.type !== "oauth") throw new Error("not oauth");
        return {
          type: "oauth",
          access: "sk-ant-oat01-NEWREALTOKEN0123456789",
          refresh: "new-refresh-token-0123456789",
          expires: Date.now() + 3_600_000,
        };
      },
    });
    const client = clientFor(paths);
    await client.put("anthropic", {
      type: "oauth",
      access: "sk-ant-oat01-OLDREALTOKEN0123456789",
      refresh: "old-refresh-token-0123456789",
      expires: Date.now() + 1_000,
    });
    const fresh = (await client.ensureFresh("anthropic")) as OAuthCredential;
    expect(fresh.expires).toBe(Number.MAX_SAFE_INTEGER);
    expect(fresh.access).toContain("sk-ant-oat01-");
    const placeholder = fresh.access;
    expect(placeholder).not.toContain("OLDREALTOKEN");
    expect(refreshes).toEqual(["anthropic"]);

    for (let index = 0; index < 2; index += 1) {
      const response = await requestThroughProxy(paths, "api.anthropic.com", {
        method: "POST",
        path: "/v1/messages",
        headers: { Authorization: `Bearer ${placeholder}` },
        body: "{}",
      });
      expect(response).toContain("HTTP/1.1 200 OK");
    }
    expect(refreshes).toEqual(["anthropic"]);
    expect(upstream.requests).toHaveLength(2);
    expect(upstream.requests[0]!.headers.authorization).toBe(
      "Bearer sk-ant-oat01-NEWREALTOKEN0123456789",
    );
    expect(upstream.requests[1]!.headers.authorization).toBe(
      "Bearer sk-ant-oat01-NEWREALTOKEN0123456789",
    );
    const status = await broker.status();
    expect(JSON.stringify(status)).not.toContain("NEWREALTOKEN");
    expect(JSON.stringify(status)).not.toContain("OLDREALTOKEN");
  });

  it("refuses path-traversal, encoded-traversal, subpath, and malformed paths on listed origins", async () => {
    const paths = makePaths();
    const upstream = await startUpstream();
    await startBroker(paths, {
      overrides: { "api.anthropic.com": { host: "127.0.0.1", port: upstream.port } },
    });
    const client = clientFor(paths);
    const secret = "sk-ant-oat01-TRAVERSALSECRET0123456789";
    await client.put("anthropic", { type: "api_key", key: secret });
    const fresh = await client.ensureFresh("anthropic");
    const placeholder = fresh?.type === "api_key" ? (fresh.key ?? "") : "";

    const attackPaths = [
      "/v1/messages/../organizations/api_keys",
      "/v1/messages/%2e%2e/organizations/api_keys",
      "/v1/messages/%2E%2E/organizations/api_keys",
      "/v1/messages/%252e%252e/organizations/api_keys",
      "/v1/messages/..%2forganizations/api_keys",
      "/v1/messages/%5c..%5corganizations/api_keys",
      "/v1/messages/./extra",
      "/v1/messages//extra",
      "/v1/messages\\..\\organizations",
      "/v1/messages#fragment",
      "/v1/messages\u007f",
      "/v1/messages/subpath",
    ];
    for (const attackPath of attackPaths) {
      const response = await requestThroughProxy(paths, "api.anthropic.com", {
        method: "POST",
        path: attackPath,
        headers: { Authorization: `Bearer ${placeholder}` },
        body: "{}",
      });
      expect(response, attackPath).toMatch(/^HTTP\/1\.1 (400|403)/);
    }
    expect(upstream.requests).toHaveLength(0);
  });

  it("classifies expanded IPv6 loopback, mapped/translated/NAT64, site-local, and scoped addresses as private", () => {
    for (const priv of [
      "127.0.0.1",
      "10.0.0.1",
      "169.254.169.254",
      "172.16.0.1",
      "192.168.1.1",
      "::",
      "::1",
      "0:0:0:0:0:0:0:1",
      "::1%lo0",
      "fe80::1%en0",
      "::ffff:127.0.0.1",
      "::ffff:7f00:1",
      "::ffff:0a00:0001",
      "::ffff:0:127.0.0.1",
      "::ffff:0:7f00:1",
      "64:ff9b::127.0.0.1",
      "64:ff9b::7f00:1",
      "64:ff9b:1::1",
      "fec0::1",
      "fc00::1",
      "fd12:3456::1",
      "ff02::1",
      "2001:db8::1",
      "2002:7f00:0001::1",
    ]) {
      expect(isPrivateAddress(priv), priv).toBe(true);
    }
    for (const pub of ["1.1.1.1", "8.8.8.8", "2606:4700:4700::1111", "::ffff:1.1.1.1"]) {
      expect(isPrivateAddress(pub), pub).toBe(false);
    }
  });

  it("keeps upgraded WebSocket connections open after 101 and refuses 101 on non-upgrade requests", async () => {
    const paths = makePaths();
    const cert = makeUpstreamCertificate();
    const upgradeAuthHeaders: string[] = [];
    const httpsServer = createHttpsServer(cert, (_req, res) => {
      // Simulate an upstream sending 101 Switching Protocols on a plain non-upgrade POST
      res.socket?.write(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
      );
      res.socket?.end();
    });
    const wss = new WebSocketServer({ server: httpsServer });
    const upgradeExtensions: string[] = [];
    wss.on("connection", (ws, req) => {
      upgradeAuthHeaders.push(String(req.headers.authorization ?? ""));
      upgradeExtensions.push(String(req.headers["sec-websocket-extensions"] ?? ""));
      ws.on("message", (data) => {
        if (data.toString() === "leak") {
          // The key echoed across the two fragments of one message.
          ws.send(`bad key ${secret.slice(0, 12)}`, { fin: false });
          ws.send(`${secret.slice(12)} end`, { fin: true });
          return;
        }
        ws.send(`echo:${data.toString()}`);
      });
    });
    await new Promise<void>((resolve) => httpsServer.listen(0, "127.0.0.1", resolve));
    cleanups.push(
      () => new Promise<void>((resolve) => wss.close(() => httpsServer.close(() => resolve()))),
    );
    const addr = httpsServer.address();
    if (!addr || typeof addr === "string") throw new Error("ws upstream did not bind");

    await startBroker(paths, {
      overrides: { "api.x.ai": { host: "127.0.0.1", port: addr.port } },
    });
    const client = clientFor(paths);
    const secret = "xai-WEBSOCKETREALKEY0123456789";
    await client.put("xai", { type: "api_key", key: secret });
    const fresh = await client.ensureFresh("xai");
    const placeholder = fresh?.type === "api_key" ? (fresh.key ?? "") : "";

    // 1. Non-upgrade POST receiving 101 from upstream must return 502, never pipe
    const bogus101 = await requestThroughProxy(paths, "api.x.ai", {
      method: "POST",
      path: "/v1/stt",
      headers: { Authorization: `Bearer ${placeholder}` },
      body: "{}",
    });
    expect(bogus101).toContain("HTTP/1.1 502");

    // 2. Real WebSocket upgrade over VaultProxy stays open and exchanges multiple frames
    const tunnel = await openTunnel(paths, "api.x.ai");
    if ("raw" in tunnel) throw new Error(`unexpected raw connect: ${tunnel.raw}`);
    const wsKey = Buffer.from("0123456789abcdef").toString("base64");
    tunnel.write(
      [
        "GET /v1/realtime HTTP/1.1",
        "Host: api.x.ai",
        `Authorization: Bearer ${placeholder}`,
        "Upgrade: websocket",
        "Connection: Upgrade",
        `Sec-WebSocket-Key: ${wsKey}`,
        "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits",
        "",
        "",
      ].join("\r\n"),
    );
    const { head } = await readHead(tunnel);
    expect(head).toContain("HTTP/1.1 101");
    expect(upgradeAuthHeaders).toEqual([`Bearer ${secret}`]);
    // Compression would hide the key from the scan, so it is never offered upstream.
    expect(upgradeExtensions).toEqual([""]);

    // Send two masked client text frames and read back both echoed server frames
    const sendMaskedText = (text: string): void => {
      const payload = Buffer.from(text, "utf8");
      const mask = Buffer.from([0x12, 0x34, 0x56, 0x78]);
      const masked = Buffer.alloc(payload.length);
      for (let i = 0; i < payload.length; i += 1) masked[i] = payload[i]! ^ mask[i % 4]!;
      tunnel.write(Buffer.concat([Buffer.from([0x81, 0x80 | payload.length]), mask, masked]));
    };
    const readFrame = (): Promise<string> =>
      new Promise((resolve, reject) => {
        const onData = (chunk: Buffer): void => {
          tunnel.off("data", onData);
          const len = chunk[1]! & 0x7f;
          resolve(chunk.subarray(2, 2 + len).toString("utf8"));
        };
        tunnel.on("data", onData);
        tunnel.once("error", reject);
        tunnel.once("close", () => reject(new Error("WebSocket closed before frame")));
      });

    sendMaskedText("ping-one");
    expect(await readFrame()).toBe("echo:ping-one");
    sendMaskedText("ping-two");
    expect(await readFrame()).toBe("echo:ping-two");

    // Every frame of one message, read until the final one.
    const readMessage = (): Promise<string> =>
      new Promise((resolve, reject) => {
        let buffer = Buffer.alloc(0);
        let text = "";
        const onData = (chunk: Buffer): void => {
          buffer = Buffer.concat([buffer, chunk]);
          while (buffer.length >= 2 && buffer.length >= 2 + (buffer[1]! & 0x7f)) {
            const length = buffer[1]! & 0x7f;
            text += buffer.subarray(2, 2 + length).toString("utf8");
            const final = (buffer[0]! & 0x80) !== 0;
            buffer = buffer.subarray(2 + length);
            if (final) {
              tunnel.off("data", onData);
              resolve(text);
              return;
            }
          }
        };
        tunnel.on("data", onData);
        tunnel.once("error", reject);
      });
    sendMaskedText("leak");
    const leaked = await readMessage();
    expect(leaked).toBe(`bad key ${"*".repeat(secret.length)} end`);
    tunnel.destroy();
  });

  it("stops reading upstream WebSocket frames while the client is not reading", async () => {
    const paths = makePaths();
    const cert = makeUpstreamCertificate();
    const httpsServer = createHttpsServer(cert);
    const frames = 32;
    const frameBytes = 1024 * 1024;
    const frameHead = Buffer.alloc(10);
    frameHead[0] = 0x82;
    frameHead[1] = 127;
    frameHead.writeBigUInt64BE(BigInt(frameBytes), 2);
    const frame = Buffer.concat([frameHead, Buffer.alloc(frameBytes, 0x61)]);
    // Frames the upstream socket took; it waits for `drain` as a well-behaved server does.
    let sent = 0;
    const upgraded: Array<{ destroy(): void }> = [];
    httpsServer.on("upgrade", (req, socket) => {
      upgraded.push(socket);
      const accept = createHash("sha1")
        .update(`${String(req.headers["sec-websocket-key"])}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
        .digest("base64");
      socket.write(
        `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`,
      );
      socket.on("error", () => socket.destroy());
      // Any client frame starts the flood.
      socket.once("data", () => {
        const pump = (): void => {
          while (sent < frames) {
            sent += 1;
            if (!socket.write(frame)) {
              socket.once("drain", pump);
              return;
            }
          }
        };
        pump();
      });
    });
    await new Promise<void>((resolve) => httpsServer.listen(0, "127.0.0.1", resolve));
    cleanups.push(
      () =>
        new Promise<void>((resolve) => {
          for (const socket of upgraded) socket.destroy();
          httpsServer.close(() => resolve());
        }),
    );
    const addr = httpsServer.address();
    if (!addr || typeof addr === "string") throw new Error("ws upstream did not bind");
    await startBroker(paths, {
      overrides: { "api.x.ai": { host: "127.0.0.1", port: addr.port } },
    });
    const client = clientFor(paths);
    await client.put("xai", { type: "api_key", key: "xai-BACKPRESSUREKEY0123456789" });
    const fresh = await client.ensureFresh("xai");
    const placeholder = fresh?.type === "api_key" ? (fresh.key ?? "") : "";

    const tunnel = await openTunnel(paths, "api.x.ai");
    if ("raw" in tunnel) throw new Error(`unexpected raw connect: ${tunnel.raw}`);
    tunnel.write(
      [
        "GET /v1/realtime HTTP/1.1",
        "Host: api.x.ai",
        `Authorization: Bearer ${placeholder}`,
        "Upgrade: websocket",
        "Connection: Upgrade",
        `Sec-WebSocket-Key: ${Buffer.from("0123456789abcdef").toString("base64")}`,
        "Sec-WebSocket-Version: 13",
        "",
        "",
      ].join("\r\n"),
    );
    const { head, rest } = await readHead(tunnel);
    expect(head).toContain("HTTP/1.1 101");
    tunnel.pause();
    // One masked text frame asks the upstream for the flood.
    tunnel.write(Buffer.from([0x81, 0x80, 0, 0, 0, 0]));

    // The upstream keeps writing until the socket buffers between it and the proxy are full.
    let steadyPolls = 0;
    for (let polls = 0; polls < 50 && steadyPolls < 3; polls += 1) {
      const before = sent;
      await new Promise((resolve) => setTimeout(resolve, 200));
      steadyPolls = sent > 0 && sent === before ? steadyPolls + 1 : 0;
    }
    expect(sent).toBeGreaterThan(0);
    expect(sent).toBeLessThan(frames);

    let buffer = rest;
    let received = 0;
    await new Promise<void>((resolve, reject) => {
      const onData = (chunk: Buffer): void => {
        buffer = Buffer.concat([buffer, chunk]);
        for (;;) {
          if (buffer.length < 2) return;
          const short = buffer[1]! & 0x7f;
          const headBytes = short === 127 ? 10 : short === 126 ? 4 : 2;
          if (buffer.length < headBytes) return;
          const length =
            short === 127
              ? Number(buffer.readBigUInt64BE(2))
              : short === 126
                ? buffer.readUInt16BE(2)
                : short;
          if (buffer.length < headBytes + length) return;
          received += length;
          buffer = buffer.subarray(headBytes + length);
          if (received === frames * frameBytes) {
            tunnel.off("data", onData);
            resolve();
            return;
          }
        }
      };
      tunnel.on("data", onData);
      tunnel.once("error", reject);
      tunnel.resume();
    });
    expect(sent).toBe(frames);
    tunnel.destroy();
  });

  it("reloads routes per request on keep-alive tunnels and refuses multi-provider or sensitive-header placeholders", async () => {
    const paths = makePaths();
    const cert = makeUpstreamCertificate();
    const upstreamRequests: CapturedRequest[] = [];
    const httpsServer = createHttpsServer(cert, (req, res) => {
      const chunks: Buffer[] = [];
      req.on("data", (chunk: Buffer) => chunks.push(chunk));
      req.on("end", () => {
        upstreamRequests.push({
          method: req.method ?? "",
          url: req.url ?? "",
          headers: req.headers,
          body: Buffer.concat(chunks).toString("utf8"),
        });
        const body = '{"ok":true}';
        res.writeHead(200, {
          "Content-Type": "application/json",
          "Content-Length": String(Buffer.byteLength(body)),
        });
        res.end(body);
      });
    });
    await new Promise<void>((resolve) => httpsServer.listen(0, "127.0.0.1", resolve));
    cleanups.push(() => new Promise<void>((resolve) => httpsServer.close(() => resolve())));
    const addr = httpsServer.address();
    if (!addr || typeof addr === "string") throw new Error("upstream did not bind");

    await startBroker(paths, {
      overrides: {
        "keepalive.example.com": { host: "127.0.0.1", port: addr.port },
      },
    });
    const client = clientFor(paths);
    await client.put("anthropic", { type: "api_key", key: "sk-ant-api03-KEEPALIVE0123456789" });
    await client.put("openai", { type: "api_key", key: "sk-proj-KEEPALIVEOPENAI0123456789" });
    const anthropicCred = await client.ensureFresh("anthropic");
    const openaiCred = await client.ensureFresh("openai");
    const anthropicPh = anthropicCred?.type === "api_key" ? (anthropicCred.key ?? "") : "";
    const openaiPh = openaiCred?.type === "api_key" ? (openaiCred.key ?? "") : "";

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://keepalive.example.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "keep-alive route test",
        credentialHeaders: ["authorization"],
      }),
      validateAdminRoute({
        providerId: "openai",
        origin: "https://keepalive.example.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "second provider",
        credentialHeaders: ["authorization"],
      }),
    ]);

    const tunnel = await openTunnel(paths, "keepalive.example.com");
    if ("raw" in tunnel) throw new Error(`unexpected raw connect: ${tunnel.raw}`);

    // Request 1 succeeds over keep-alive
    tunnel.write(
      [
        "POST /v1/messages HTTP/1.1",
        "Host: keepalive.example.com",
        `Authorization: Bearer ${anthropicPh}`,
        "Content-Length: 2",
        "",
        "{}",
      ].join("\r\n"),
    );
    const first = await readHead(tunnel);
    expect(first.head).toContain("HTTP/1.1 200 OK");
    expect(upstreamRequests).toHaveLength(1);

    // Revoke the admin route mid-connection!
    writeAdminRoutes(paths, []);

    // Request 2 on the SAME keep-alive tunnel must be refused with 403 immediately
    tunnel.write(
      [
        "POST /v1/messages HTTP/1.1",
        "Host: keepalive.example.com",
        `Authorization: Bearer ${anthropicPh}`,
        "Content-Length: 2",
        "",
        "{}",
      ].join("\r\n"),
    );
    const second = await readAll(tunnel);
    expect(second.toString("latin1")).toContain("HTTP/1.1 403");
    expect(upstreamRequests).toHaveLength(1);
    tunnel.destroy();

    // Restore routes to test multi-provider refusal and sensitive header refusal
    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "anthropic",
        origin: "https://keepalive.example.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "keep-alive route test",
        credentialHeaders: ["authorization"],
      }),
      validateAdminRoute({
        providerId: "openai",
        origin: "https://keepalive.example.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "second provider",
        credentialHeaders: ["authorization"],
      }),
    ]);

    const multiProvider = await requestThroughProxy(paths, "keepalive.example.com", {
      method: "POST",
      path: "/v1/messages",
      headers: {
        Authorization: `Bearer ${anthropicPh}`,
        "x-api-key": openaiPh,
      },
      body: "{}",
    });
    expect(multiProvider).toContain("HTTP/1.1 403");
    expect(multiProvider).toContain("one header only");

    const inUpgrade = await requestThroughProxy(paths, "keepalive.example.com", {
      method: "POST",
      path: "/v1/messages",
      headers: {
        Authorization: `Bearer ${anthropicPh}`,
        Upgrade: anthropicPh,
      },
      body: "{}",
    });
    expect(inUpgrade).toContain("HTTP/1.1 403");
    expect(inUpgrade).toContain("whole value of a credential header");
    expect(upstreamRequests).toHaveLength(1);
  });

  it("masks a provider's echo of the real key, split across reads, in headers, SSE and JSON", async () => {
    const paths = makePaths();
    const cert = makeUpstreamCertificate();
    const secret = "sk-ant-api03-ECHOFIRSTHALF/ECHOSECONDHALF0123456789";
    const [first, second] = [secret.slice(0, 26), secret.slice(26)];
    const escaped = secret.replace("/", "\\/");
    const pause = (): Promise<void> => new Promise((resolve) => setTimeout(resolve, 30));
    const requestHeads: string[] = [];
    // Each answer writes the key in pieces, with pauses so the proxy reads them separately.
    const answers: Array<(socket: TLSSocket) => Promise<void>> = [
      async (socket) => {
        socket.write(
          `HTTP/1.1 401 Unauthorized\r\nContent-Type: text/event-stream\r\nX-Echo: ${secret}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n`,
        );
        const event = (text: string): string =>
          `${Buffer.byteLength(text).toString(16)}\r\n${text}\r\n`;
        socket.write(event(`event: error\ndata: {"error":"bad key ${first}`));
        await pause();
        socket.write(event(`${second}"}\n\n`));
        await pause();
        socket.write(event(`event: ping\ndata: {"key":"${escaped}"}\n\n`));
        socket.end("0\r\n\r\n");
      },
      async (socket) => {
        socket.write(
          "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n",
        );
        socket.write(`{"error":{"message":"invalid x-api-key ${first}`);
        await pause();
        socket.end(`${second}"}}`);
      },
      async (socket) => {
        const body = `{"error":"invalid key ${secret}"}`;
        socket.end(
          `HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: ${Buffer.byteLength(body)}\r\nConnection: close\r\n\r\n${body}`,
        );
      },
      async (socket) => {
        // Compressed although identity was asked for: the proxy cannot scan it, so refuses it.
        socket.end(
          `HTTP/1.1 400 Bad Request\r\nContent-Encoding: gzip\r\nContent-Length: ${secret.length}\r\nConnection: close\r\n\r\n${secret}`,
        );
      },
    ];
    const tlsServer = createTlsServer(cert, (socket) => {
      let head = "";
      const onData = (chunk: Buffer): void => {
        head += chunk.toString("latin1");
        if (!head.includes("\r\n\r\n")) return;
        socket.off("data", onData);
        requestHeads.push(head);
        void answers[requestHeads.length - 1]!(socket);
      };
      socket.on("data", onData);
    });
    await new Promise<void>((resolve) => tlsServer.listen(0, "127.0.0.1", resolve));
    cleanups.push(() => new Promise<void>((resolve) => tlsServer.close(() => resolve())));
    const addr = tlsServer.address();
    if (!addr || typeof addr === "string") throw new Error("tls server did not bind");
    await startBroker(paths, {
      overrides: { "api.anthropic.com": { host: "127.0.0.1", port: addr.port } },
    });
    const client = clientFor(paths);
    await client.put("anthropic", { type: "api_key", key: secret });
    const fresh = await client.ensureFresh("anthropic");
    const placeholder = fresh?.type === "api_key" ? (fresh.key ?? "") : "";
    const send = (): Promise<string> =>
      requestThroughProxy(paths, "api.anthropic.com", {
        method: "POST",
        path: "/v1/messages",
        headers: { "x-api-key": placeholder, "Accept-Encoding": "gzip, br" },
        body: "{}",
      });
    const dechunk = (raw: string): string => {
      let rest = raw.slice(raw.indexOf("\r\n\r\n") + 4);
      let body = "";
      for (;;) {
        const line = rest.indexOf("\r\n");
        const size = Number.parseInt(rest.slice(0, line), 16);
        if (!size) return body;
        body += rest.slice(line + 2, line + 2 + size);
        rest = rest.slice(line + 2 + size + 2);
      }
    };
    const masked = "*".repeat(secret.length);
    const leaks = (text: string): boolean =>
      [secret, escaped, first, second].some((part) => text.includes(part));

    const sse = await send();
    expect(sse).toContain("HTTP/1.1 401");
    expect(sse).toContain(`X-Echo: ${masked}`);
    expect(dechunk(sse)).toBe(
      `event: error\ndata: {"error":"bad key ${masked}"}\n\nevent: ping\ndata: {"key":"${"*".repeat(escaped.length)}"}\n\n`,
    );
    expect(leaks(sse)).toBe(false);

    const json = await send();
    expect(json).toContain("HTTP/1.1 400");
    expect(json).toContain(`{"error":{"message":"invalid x-api-key ${masked}"}}`);
    expect(leaks(json)).toBe(false);

    const sized = await send();
    expect(sized).toContain(`{"error":"invalid key ${masked}"}`);
    expect(leaks(sized)).toBe(false);

    const compressed = await send();
    expect(compressed).toContain("HTTP/1.1 502");
    expect(compressed).toContain("encoded response");
    expect(leaks(compressed)).toBe(false);

    // Upstream was asked for an uncompressed answer, whatever the client asked for.
    for (const head of requestHeads) {
      expect(head).toContain("accept-encoding: identity\r\n");
      expect(head).not.toMatch(/gzip|br\r\n/i);
    }
  });

  it("relays 100 Continue interim responses and upstream RFC 9112 chunk extensions", async () => {
    const paths = makePaths();
    const cert = makeUpstreamCertificate();
    const tlsServer = createTlsServer(cert, (tlsSocket) => {
      tlsSocket.once("data", () => {
        tlsSocket.write(
          [
            "HTTP/1.1 100 Continue",
            "",
            "HTTP/1.1 200 OK",
            "Transfer-Encoding: chunked",
            "Connection: close",
            "",
            "5;ext=1",
            "hello",
            "0 ;final=true",
            "",
            "",
          ].join("\r\n"),
        );
        tlsSocket.end();
      });
    });
    await new Promise<void>((resolve) => tlsServer.listen(0, "127.0.0.1", resolve));
    cleanups.push(() => new Promise<void>((resolve) => tlsServer.close(() => resolve())));
    const addr = tlsServer.address();
    if (!addr || typeof addr === "string") throw new Error("tls server did not bind");

    await startBroker(paths, {
      overrides: { "api.anthropic.com": { host: "127.0.0.1", port: addr.port } },
    });
    const client = clientFor(paths);
    await client.put("anthropic", { type: "api_key", key: "sk-ant-api03-INTERIM100KEY0123456789" });
    const fresh = await client.ensureFresh("anthropic");
    const placeholder = fresh?.type === "api_key" ? (fresh.key ?? "") : "";

    const raw = await requestThroughProxy(paths, "api.anthropic.com", {
      method: "POST",
      path: "/v1/messages",
      headers: { Authorization: `Bearer ${placeholder}`, Expect: "100-continue" },
      body: "{}",
    });
    expect(raw).toContain("HTTP/1.1 100 Continue");
    expect(raw).toContain("HTTP/1.1 200 OK");
    expect(raw).toContain("hello");
  });

  it("returns from WebSocket frame relay when client is already destroyed without writing or hanging on drain", async () => {
    // One unmasked final text frame ("hi") from upstream.
    let buf = Buffer.from([0x81, 0x02, 0x68, 0x69]);
    const upstream = {
      get isEnded() {
        return buf.length === 0;
      },
      get bufferedBytes() {
        return buf.length;
      },
      async readExact(bytes: number): Promise<Buffer> {
        if (buf.length < bytes) throw new Error("unexpected EOF");
        const chunk = buf.subarray(0, bytes);
        buf = buf.subarray(bytes);
        return chunk;
      },
    };
    let writeCalls = 0;
    let listenerCalls = 0;
    const destroyedClient = {
      destroyed: true,
      write: () => {
        writeCalls += 1;
        return false;
      },
      once: () => {
        listenerCalls += 1;
        return destroyedClient as unknown as TLSSocket;
      },
      off: () => destroyedClient as unknown as TLSSocket,
    };

    const result = await Promise.race([
      relayWebSocketFrames(upstream, destroyedClient, new SecretScrubber("secret")).then(
        () => "returned",
      ),
      new Promise<string>((resolve) => setTimeout(() => resolve("timed_out"), 200)),
    ]);
    expect(result).toBe("returned");
    expect(writeCalls).toBe(0);
    expect(listenerCalls).toBe(0);
  });
});
