import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { Readable } from "node:stream";
import { ModelRegistry, ModelRuntime } from "@earendil-works/pi-coding-agent";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ModelCatalog } from "../src/model-catalog.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import type { Storage } from "../src/storage.js";
import { VaultBroker } from "../src/vault/broker.js";
import { ensureVaultModelsFresh, VaultBrokerHealthWatcher } from "../src/vault/broker-health.js";
import { testVaultPaths } from "../src/vault/paths.js";
import { resolveModelRuntimeOptions } from "../src/vault/runtime.js";
import { VaultStore } from "../src/vault/store.js";

async function waitUntil(predicate: () => boolean, timeoutMs = 2_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() >= deadline) throw new Error("timed out waiting for condition");
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

const cleanupDirs: string[] = [];
const activeBrokers: VaultBroker[] = [];

// A model refresh with a stored credential otherwise fetches the provider's catalog from pi.dev
// (three 4 s attempts), so recovery would wait on the network instead of the broker.
beforeEach(() => {
  vi.stubEnv("PI_OFFLINE", "1");
});

afterEach(async () => {
  vi.unstubAllEnvs();
  while (activeBrokers.length > 0) {
    await activeBrokers.pop()?.stop();
  }
  while (cleanupDirs.length > 0) {
    rmSync(cleanupDirs.pop()!, { recursive: true, force: true });
  }
});

describe("VaultBrokerHealthWatcher", () => {
  it("triggers recovery once when a down broker becomes healthy, not on later healthy polls", async () => {
    let healthy = false;
    let recoveries = 0;
    const watcher = new VaultBrokerHealthWatcher(
      { health: async () => healthy },
      () => {
        recoveries += 1;
      },
      { pollIntervalMs: 50 },
    );
    await watcher.start();
    expect(recoveries).toBe(0);

    healthy = true;
    await waitUntil(() => recoveries === 1);
    await new Promise((resolve) => setTimeout(resolve, 120));
    expect(recoveries).toBe(1);

    healthy = false;
    await new Promise((resolve) => setTimeout(resolve, 90));
    healthy = true;
    await waitUntil(() => recoveries === 2);
    await watcher.stop();
  });

  it("treats health errors as unavailable and stops polling after stop", async () => {
    let mode: "error" | "healthy" = "error";
    let recoveries = 0;
    const watcher = new VaultBrokerHealthWatcher(
      {
        health: async () => {
          if (mode === "error") throw new Error("no broker");
          return true;
        },
      },
      () => {
        recoveries += 1;
      },
      { pollIntervalMs: 50 },
    );
    await watcher.poll();
    expect(recoveries).toBe(0);
    mode = "healthy";
    await watcher.poll();
    expect(recoveries).toBe(1);
    watcher.stop();
    mode = "error";
    await watcher.poll();
    mode = "healthy";
    await watcher.poll();
    expect(recoveries).toBe(1);
  });

  it("recovers on the first healthy poll when seeded with initialHealthy=false from startup", async () => {
    let recoveries = 0;
    const watcher = new VaultBrokerHealthWatcher(
      { health: async () => true },
      () => {
        recoveries += 1;
      },
      { pollIntervalMs: 50, initialHealthy: false },
    );
    await watcher.start();
    expect(recoveries).toBe(1);
    await watcher.poll();
    expect(recoveries).toBe(1);
    watcher.stop();
  });

  it("recovers the model catalog without restarting once a delayed vault broker starts after boot", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-vault-boot-recover-"));
    cleanupDirs.push(root);
    const paths = testVaultPaths(root);
    const authPath = join(root, "agent", "auth.json");
    const modelsPath = join(root, "agent", "models.json");
    mkdirSync(paths.persistentRoot, { recursive: true });
    writeFileSync(paths.markerPath, "installed\n");

    // Pre-populate the vault store (simulating an already-migrated Mac rebooting),
    // with the broker NOT running yet when the server boots.
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-BOOTRECOVER0123456789" });

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    expect(resolved.vault).toBeDefined();
    const runtime = await ModelRuntime.create(resolved.options);
    const registry = new ModelRegistry(runtime);
    const catalog = new ModelCatalog(registry, {} as Storage);

    // Boot refresh runs before the broker is up -> fails closed with no enabled models.
    await catalog.refresh();
    await catalog.settled();
    expect(catalog.getAll()).toEqual([]);
    expect(runtime.getError()).toContain("Credential vault unavailable");

    let recovered = false;
    const watcher = new VaultBrokerHealthWatcher(
      resolved.vault!.client,
      async () => {
        await catalog.settled();
        await catalog.refresh();
        await catalog.settled();
        recovered = true;
      },
      { pollIntervalMs: 50, initialHealthy: false },
    );
    await watcher.start();
    expect(recovered).toBe(false);

    // Broker starts after boot -> watcher notices and refreshes the model catalog.
    const broker = new VaultBroker({
      paths,
      ownerUid: process.getuid?.() ?? 0,
      testMode: true,
    });
    await broker.start();
    activeBrokers.push(broker);

    await waitUntil(() => recovered, 5_000);
    watcher.stop();
    expect(catalog.getAll().some((model) => model.provider === "anthropic")).toBe(true);
    expect(runtime.getError()).toBeUndefined();
    expect(dirname(authPath)).toBe(join(root, "agent"));
  });

  it("refreshes models on demand right after broker_ready before the 5s poll tick and reports Credential vault unavailable while down without falling back to auth.json", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-vault-ondemand-"));
    cleanupDirs.push(root);
    const paths = testVaultPaths(root);
    const authPath = join(root, "agent", "auth.json");
    const modelsPath = join(root, "agent", "models.json");
    mkdirSync(paths.persistentRoot, { recursive: true });
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(paths.markerPath, "installed\n");
    // Even if a stray literal anthropic key sits in auth.json, vault mode must NEVER fall back
    // to auth.json for a broker-held provider while the broker is down.
    writeFileSync(
      authPath,
      `${JSON.stringify({ anthropic: { type: "api_key", key: "sk-ant-api03-STRAYAUTHJSON012345" } })}\n`,
    );

    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-VAULTONDEMAND012345" });

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create(resolved.options);
    const registry = new ModelRegistry(runtime);
    const catalog = new ModelCatalog(registry, {} as Storage);

    // Startup refresh while broker is down -> empty catalog + vault unavailable error.
    await catalog.refresh();
    await catalog.settled();
    expect(catalog.getAll()).toEqual([]);
    expect(runtime.getError()).toContain("Credential vault unavailable");

    // Watcher with a long 60s poll interval so the background tick CANNOT save us.
    const watcher = new VaultBrokerHealthWatcher(
      resolved.vault!.client,
      async () => {
        await catalog.settled();
        await catalog.refresh();
        await catalog.settled();
      },
      { pollIntervalMs: 60_000, initialHealthy: false },
    );
    await watcher.start();

    const makeFreshnessCheck = () => (options?: { requestedModel?: string }) =>
      ensureVaultModelsFresh(
        {
          checkHealth: () => watcher.poll(),
          lastHealthy: () => watcher.lastHealthyState,
          getCatalog: () => catalog.getAll(),
          getRuntimeError: () => runtime.getError(),
          settled: () => catalog.settled(),
          refreshCatalog: () => catalog.refresh(),
        },
        options,
      );

    const mockRes = () => {
      let status = 200;
      let raw = "";
      const res = {
        req: { method: "GET", headers: {} },
        writeHead(code: number) {
          status = code;
          return this;
        },
        end(chunk?: string | Buffer) {
          if (chunk) raw += chunk.toString();
        },
      } as unknown as ServerResponse;
      return {
        res,
        status: () => status,
        body: () => (raw ? (JSON.parse(raw) as Record<string, unknown>) : {}),
      };
    };

    const jsonReq = (method: string, body?: unknown) =>
      Object.assign(Readable.from(body === undefined ? [] : [JSON.stringify(body)]), {
        method,
        headers: { "content-type": "application/json" },
        socket: { remoteAddress: "127.0.0.1" },
      }) as unknown as IncomingMessage;

    const createSessionCalls: string[] = [];
    const ctx = {
      storage: {
        getWorkspace: (id: string) =>
          id === "ws-1"
            ? {
                id: "ws-1",
                name: "Test",
                hostMount: root,
                skills: [],
                createdAt: 1,
                updatedAt: 1,
              }
            : undefined,
        getDataDir: () => root,
        getConfig: () => ({}),
        findSessionByLaunchIdempotencyKey: () => undefined,
        saveSession: () => {},
        createSession: () => {
          throw new Error("should not reach createSession while broker is down");
        },
      },
      sessions: {
        durableOnly: false,
        durableSessionsAvailable: () => false,
        startSession: async () => {
          createSessionCalls.push("startSession");
          throw new Error("not expected");
        },
      },
      sessionRuntimes: {},
      ensureSessionContextWindow: (session: unknown) => session,
      refreshModelCatalog: () => catalog.refresh(),
      ensureVaultModelsFresh: makeFreshnessCheck(),
      getModelCatalog: () => catalog.getAll(),
    } as unknown as RouteContext;
    const helpers = createRouteHelpers();
    const identityRoutes = createIdentityRoutes(ctx, helpers);
    const sessionRoutes = createSessionRoutes(ctx, helpers);

    // 1. Broker is STILL down: GET /models returns 503 Credential vault unavailable (never auth.json).
    const downModels = mockRes();
    await identityRoutes({
      method: "GET",
      path: "/models",
      url: new URL("http://localhost/models"),
      req: jsonReq("GET"),
      res: downModels.res,
      principal: { kind: "owner" },
    });
    expect(downModels.status()).toBe(503);
    expect(downModels.body()).toEqual({ error: "Credential vault unavailable" });
    expect(catalog.getAll()).toEqual([]);

    // 2. Broker is STILL down: POST /workspaces/ws-1/sessions returns 409 Credential vault unavailable.
    const downCreate = mockRes();
    await sessionRoutes({
      method: "POST",
      path: "/workspaces/ws-1/sessions",
      url: new URL("http://localhost/workspaces/ws-1/sessions"),
      req: jsonReq("POST", { model: "anthropic/claude-sonnet-4-20250514", prompt: "hi" }),
      res: downCreate.res,
      principal: { kind: "owner" },
    });
    expect(downCreate.status()).toBe(409);
    expect(downCreate.body()).toEqual({ error: "Credential vault unavailable" });
    expect(createSessionCalls).toEqual([]);

    // 3. Broker starts up; BEFORE the 60s watcher tick, an immediate GET /models recovers on demand.
    const broker = new VaultBroker({
      paths,
      ownerUid: process.getuid?.() ?? 0,
      testMode: true,
    });
    await broker.start();
    activeBrokers.push(broker);

    const upModels = mockRes();
    await identityRoutes({
      method: "GET",
      path: "/models",
      url: new URL("http://localhost/models"),
      req: jsonReq("GET"),
      res: upModels.res,
      principal: { kind: "owner" },
    });
    expect(upModels.status()).toBe(200);
    const listed = upModels.body().models as Array<{ provider: string }>;
    expect(Array.isArray(listed)).toBe(true);
    expect(listed.some((model) => model.provider === "anthropic")).toBe(true);
    expect(runtime.getError()).toBeUndefined();
    watcher.stop();
  });

  it("refreshes models on demand during direct POST /workspaces/:id/sessions right after broker_ready before the poll tick", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-vault-create-ondemand-"));
    cleanupDirs.push(root);
    const paths = testVaultPaths(root);
    const authPath = join(root, "agent", "auth.json");
    const modelsPath = join(root, "agent", "models.json");
    mkdirSync(paths.persistentRoot, { recursive: true });
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(paths.markerPath, "installed\n");

    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-CREATEONDEMAND012345" });

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create(resolved.options);
    const registry = new ModelRegistry(runtime);
    const catalog = new ModelCatalog(registry, {} as Storage);

    // Startup refresh while broker is down -> empty catalog.
    await catalog.refresh();
    await catalog.settled();
    expect(catalog.getAll()).toEqual([]);

    const watcher = new VaultBrokerHealthWatcher(
      resolved.vault!.client,
      async () => {
        await catalog.settled();
        await catalog.refresh();
        await catalog.settled();
      },
      { pollIntervalMs: 60_000, initialHealthy: false },
    );
    await watcher.start();

    // Broker starts up; before the 60s poll tick, direct POST /workspaces/ws-1/sessions runs.
    const broker = new VaultBroker({
      paths,
      ownerUid: process.getuid?.() ?? 0,
      testMode: true,
    });
    await broker.start();
    activeBrokers.push(broker);

    let startSessionSawAnthropic = false;
    let savedSession: Record<string, unknown> | undefined;
    const ctx = {
      storage: {
        getWorkspace: (id: string) =>
          id === "ws-1"
            ? {
                id: "ws-1",
                name: "Test",
                hostMount: root,
                skills: [],
                createdAt: 1,
                updatedAt: 1,
              }
            : undefined,
        getDataDir: () => root,
        getConfig: () => ({}),
        findSessionByLaunchIdempotencyKey: () => undefined,
        saveSession: (session: Record<string, unknown>) => {
          savedSession = session;
        },
        getSession: () => savedSession,
        createSession: (name?: string, model?: string) => ({
          id: "sess-1",
          workspaceId: "ws-1",
          status: "starting",
          createdAt: 1,
          lastActivity: 1,
          messageCount: 0,
          tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
          cost: 0,
          ...(name ? { name } : {}),
          ...(model ? { model } : {}),
        }),
      },
      sessions: {
        durableOnly: false,
        durableSessionsAvailable: () => false,
        startSession: async () => {
          startSessionSawAnthropic = catalog
            .getAll()
            .some((model) => model.provider === "anthropic");
          return savedSession;
        },
        sendPrompt: async () => {},
      },
      sessionRuntimes: {},
      ensureSessionContextWindow: (session: unknown) => session,
      refreshModelCatalog: () => catalog.refresh(),
      ensureVaultModelsFresh: (options?: { requestedModel?: string }) =>
        ensureVaultModelsFresh(
          {
            checkHealth: () => watcher.poll(),
            lastHealthy: () => watcher.lastHealthyState,
            getCatalog: () => catalog.getAll(),
            getRuntimeError: () => runtime.getError(),
            settled: () => catalog.settled(),
            refreshCatalog: () => catalog.refresh(),
          },
          options,
        ),
      getModelCatalog: () => catalog.getAll(),
    } as unknown as RouteContext;

    let status = 200;
    let raw = "";
    const res = {
      req: { method: "POST", headers: {} },
      writeHead(code: number) {
        status = code;
        return this;
      },
      end(chunk?: string | Buffer) {
        if (chunk) raw += chunk.toString();
      },
    } as unknown as ServerResponse;

    const sessionRoutes = createSessionRoutes(ctx, createRouteHelpers());
    await sessionRoutes({
      method: "POST",
      path: "/workspaces/ws-1/sessions",
      url: new URL("http://localhost/workspaces/ws-1/sessions"),
      req: Object.assign(
        Readable.from([
          JSON.stringify({ model: "anthropic/claude-sonnet-4-20250514", prompt: "hi" }),
        ]),
        {
          method: "POST",
          headers: { "content-type": "application/json" },
          socket: { remoteAddress: "127.0.0.1" },
        },
      ) as unknown as IncomingMessage,
      res,
      principal: { kind: "owner" },
    });

    expect(status).toBe(201);
    expect(startSessionSawAnthropic).toBe(true);
    expect(JSON.parse(raw)).toMatchObject({ session: { id: "sess-1" }, prompted: true });
    watcher.stop();
  });

  it("reports vaultUnavailable on GET /models when broker is down but managed_elsewhere models remain", async () => {
    const mockRes = () => {
      let status = 200;
      let raw = "";
      const res = {
        req: { method: "GET", headers: {} },
        writeHead(code: number) {
          status = code;
          return this;
        },
        end(chunk?: string | Buffer) {
          if (chunk) raw += chunk.toString();
        },
      } as unknown as ServerResponse;
      return {
        res,
        status: () => status,
        body: () => (raw ? (JSON.parse(raw) as Record<string, unknown>) : {}),
      };
    };

    const groqModels = [
      { id: "groq/llama-3.3-70b-versatile", name: "Llama 3.3", provider: "groq" },
    ];
    let healthChecks = 0;
    const ctx = {
      refreshModelCatalog: async () => {},
      ensureVaultModelsFresh: (options?: { requestedModel?: string }) =>
        ensureVaultModelsFresh(
          {
            checkHealth: async () => {
              healthChecks += 1;
              return false;
            },
            lastHealthy: () => false,
            getCatalog: () => groqModels,
            getRuntimeError: () =>
              "Credential store read failed for anthropic: Credential vault unavailable",
            settled: async () => {},
            refreshCatalog: async () => {},
          },
          options,
        ),
      getModelCatalog: () => groqModels,
    } as unknown as RouteContext;

    const identityRoutes = createIdentityRoutes(ctx, createRouteHelpers());
    const response = mockRes();
    await identityRoutes({
      method: "GET",
      path: "/models",
      url: new URL("http://localhost/models"),
      req: Object.assign(Readable.from([]), {
        method: "GET",
        headers: {},
        socket: { remoteAddress: "127.0.0.1" },
      }) as unknown as IncomingMessage,
      res: response.res,
      principal: { kind: "owner" },
    });
    expect(healthChecks).toBe(1);
    expect(response.status()).toBe(200);
    expect(response.body()).toEqual({
      models: groqModels,
      vaultUnavailable: true,
      vaultError: "Credential vault unavailable",
    });
  });

  it("does not probe health or refresh models when the broker is healthy even with an unknown model or empty catalog", async () => {
    let healthChecks = 0;
    let settledCalls = 0;
    let refreshCalls = 0;
    const healthyCatalog = [
      { id: "anthropic/claude-sonnet-4-20250514", name: "Claude Sonnet 4", provider: "anthropic" },
    ];

    const unknownModelResult = await ensureVaultModelsFresh(
      {
        checkHealth: async () => {
          healthChecks += 1;
          return true;
        },
        lastHealthy: () => true,
        getCatalog: () => healthyCatalog,
        getRuntimeError: () => undefined,
        settled: async () => {
          settledCalls += 1;
        },
        refreshCatalog: async () => {
          refreshCalls += 1;
        },
      },
      { requestedModel: "anthropic/does-not-exist" },
    );
    expect(unknownModelResult).toEqual({ vaultUnavailable: false, refreshed: false });

    const emptyCatalogResult = await ensureVaultModelsFresh({
      checkHealth: async () => {
        healthChecks += 1;
        return true;
      },
      lastHealthy: () => true,
      getCatalog: () => [],
      getRuntimeError: () => undefined,
      settled: async () => {
        settledCalls += 1;
      },
      refreshCatalog: async () => {
        refreshCalls += 1;
      },
    });
    expect(emptyCatalogResult).toEqual({ vaultUnavailable: false, refreshed: false });
    expect(healthChecks).toBe(0);
    expect(settledCalls).toBe(0);
    expect(refreshCalls).toBe(0);
  });
});
