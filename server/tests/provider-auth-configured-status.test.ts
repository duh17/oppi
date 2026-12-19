import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import { afterEach, describe, expect, it, vi } from "vitest";

import { ProviderEndpointProbe } from "../src/provider-auth/endpoint-probe.js";
import { handleProviderAuthRoute } from "../src/provider-auth/http-routes.js";
import { ProviderAuthManager } from "../src/provider-auth/provider-auth-manager.js";
import type { ProviderAuthProviderStatus } from "../src/provider-auth/types.js";

// Model Providers reads a models.json provider the way Pi resolves it: a key in models.json
// (literal or $ENV) counts as configured, and a custom OpenAI-compatible endpoint is probed with
// that key, at its own base URL only.

const dirs: string[] = [];
const servers: Server[] = [];

afterEach(async () => {
  vi.unstubAllEnvs();
  await Promise.all(
    servers.splice(0).map(
      (server) =>
        new Promise<void>((resolve) => {
          server.closeAllConnections();
          server.close(() => resolve());
        }),
    ),
  );
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

interface FakeEndpoint {
  baseUrl: string;
  authorizations: (string | undefined)[];
}

async function listen(
  handler: (req: IncomingMessage, res: ServerResponse) => void,
): Promise<string> {
  const server = createServer(handler);
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`;
}

/**
 * An OpenAI-compatible server listing `modelIds` at `/v1/models`, recording what it was sent; with
 * `accepts`, it refuses (401) any other key.
 */
async function fakeEndpoint(modelIds: string[], accepts?: string): Promise<FakeEndpoint> {
  const authorizations: (string | undefined)[] = [];
  const baseUrl = await listen((req, res) => {
    authorizations.push(req.headers.authorization);
    if (req.url !== "/v1/models") {
      res.writeHead(404).end();
      return;
    }
    if (accepts !== undefined && req.headers.authorization !== `Bearer ${accepts}`) {
      res.writeHead(401).end();
      return;
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(
      JSON.stringify({ object: "list", data: modelIds.map((id) => ({ id, object: "model" })) }),
    );
  });
  return { baseUrl, authorizations };
}

/** A base URL whose server accepts the connection and never answers. */
async function silentEndpoint(): Promise<string> {
  return listen(() => {});
}

/** A loopback base URL with nothing listening. */
async function closedEndpoint(): Promise<string> {
  const server = createServer();
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  await new Promise<void>((resolve) => server.close(() => resolve()));
  return `http://127.0.0.1:${port}/v1`;
}

function provider(
  baseUrl: string,
  apiKey: string | undefined,
  models = ["model-a", "model-b"],
  extra: Record<string, unknown> = {},
) {
  return {
    baseUrl,
    api: "openai-completions",
    ...(apiKey === undefined ? {} : { apiKey }),
    models: models.map((id) => ({ id })),
    ...extra,
  };
}

function tempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), "provider-configured-status-"));
  dirs.push(dir);
  return dir;
}

async function statuses(
  providers: Record<string, unknown>,
  options: { auth?: Record<string, unknown>; waitMs?: number; timeoutMs?: number } = {},
): Promise<{
  manager: ProviderAuthManager;
  list: () => Promise<Map<string, ProviderAuthProviderStatus>>;
}> {
  const dir = tempDir();
  writeFileSync(join(dir, "models.json"), JSON.stringify({ providers }));
  writeFileSync(join(dir, "auth.json"), JSON.stringify(options.auth ?? {}));
  const runtime = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: join(dir, "models.json"),
  });
  const endpointProbe = new ProviderEndpointProbe(runtime, {
    modelsPath: join(dir, "models.json"),
    waitMs: options.waitMs ?? 1_000,
    timeoutMs: options.timeoutMs ?? 1_500,
  });
  const manager = new ProviderAuthManager({ modelRuntime: runtime, endpointProbe });
  return {
    manager,
    list: async () =>
      new Map((await manager.getStatus({ endpoints: true })).map((status) => [status.id, status])),
  };
}

describe("Model Providers status for models.json providers", () => {
  it("counts a literal models.json key as configured and reports the running endpoint", async () => {
    const endpoint = await fakeEndpoint(["model-a", "model-b", "model-c"]);
    const other = await fakeEndpoint(["other-model"]);
    const { list } = await statuses({
      local: provider(endpoint.baseUrl, "sk-local-literal"),
      other: provider(other.baseUrl, "sk-other-literal", ["other-model"]),
    });

    const all = await list();
    expect(all.get("local")).toMatchObject({
      authenticated: true,
      configuredAuth: { source: "models_json" },
      endpointStatus: { state: "running", modelCount: 3, unlistedModelIds: ["model-c"] },
    });
    expect(all.get("local")?.credentialType).toBeUndefined();
    expect(all.get("other")?.endpointStatus).toMatchObject({ state: "running", modelCount: 1 });

    // Each key went to its own endpoint only, and no key is in the answer.
    expect(endpoint.authorizations).toEqual(["Bearer sk-local-literal"]);
    expect(other.authorizations).toEqual(["Bearer sk-other-literal"]);
    const wire = JSON.stringify([...all.values()]);
    expect(wire).not.toContain("sk-local-literal");
    expect(wire).not.toContain("sk-other-literal");

    // A fresh result is served from the cache: no second request.
    await list();
    expect(endpoint.authorizations).toHaveLength(1);
  });

  it("counts a key from an environment variable named in models.json only while it is set", async () => {
    const endpoint = await fakeEndpoint(["model-a"]);
    vi.stubEnv("OPPI_TEST_LOCAL_KEY", "sk-from-env");
    const set = await statuses({ local: provider(endpoint.baseUrl, "$OPPI_TEST_LOCAL_KEY") });
    expect((await set.list()).get("local")).toMatchObject({
      authenticated: true,
      configuredAuth: { source: "environment", label: "OPPI_TEST_LOCAL_KEY" },
      endpointStatus: { state: "running", modelCount: 1 },
    });
    expect(endpoint.authorizations).toEqual(["Bearer sk-from-env"]);

    vi.unstubAllEnvs();
    delete process.env.OPPI_TEST_LOCAL_KEY;
    const unset = await statuses({ local: provider(endpoint.baseUrl, "$OPPI_TEST_LOCAL_KEY") });
    const local = (await unset.list()).get("local");
    expect(local?.authenticated).toBe(false);
    expect(local?.configuredAuth).toBeUndefined();
    expect(local?.endpointStatus).toBeUndefined();
    expect(endpoint.authorizations).toHaveLength(1);
  });

  it("needs a key for a provider configured without one", async () => {
    const endpoint = await fakeEndpoint(["model-a"]);
    const { list } = await statuses({ local: provider(endpoint.baseUrl, undefined) });
    const local = (await list()).get("local");
    expect(local).toMatchObject({ authenticated: false, supportsApiKey: true });
    expect(local?.configuredAuth).toBeUndefined();
    expect(local?.endpointStatus).toBeUndefined();
    expect(endpoint.authorizations).toEqual([]);
  });

  it("lets a stored key override the models.json key", async () => {
    const endpoint = await fakeEndpoint(["model-a"]);
    const { list } = await statuses(
      { local: provider(endpoint.baseUrl, "sk-local-literal") },
      { auth: { local: { type: "api_key", key: "sk-stored" } } },
    );
    const local = (await list()).get("local");
    expect(local).toMatchObject({ authenticated: true, credentialType: "api_key" });
    expect(local?.configuredAuth).toBeUndefined();
    expect(endpoint.authorizations).toEqual(["Bearer sk-stored"]);
  });

  it("reports an endpoint with nothing listening as not reachable", async () => {
    const { list } = await statuses({
      local: provider(await closedEndpoint(), "sk-local-literal"),
    });
    expect((await list()).get("local")?.endpointStatus).toMatchObject({ state: "unreachable" });
  });

  it("answers checking for an endpoint that never answers instead of waiting for it", async () => {
    const { list } = await statuses(
      { local: provider(await silentEndpoint(), "sk-local-literal") },
      { waitMs: 50, timeoutMs: 300 },
    );
    const started = Date.now();
    const first = await list();
    expect(Date.now() - started).toBeLessThan(250);
    expect(first.get("local")).toMatchObject({
      authenticated: true,
      endpointStatus: { state: "checking" },
    });

    await new Promise((resolve) => setTimeout(resolve, 400));
    expect((await list()).get("local")?.endpointStatus).toMatchObject({ state: "unreachable" });
  });

  it("does not probe built-in providers at their own base URL", async () => {
    vi.stubEnv("OPENAI_API_KEY", "sk-openai-env");
    const fetchFn = vi.fn<typeof fetch>();
    const dir = tempDir();
    const runtime = await ModelRuntime.create({
      authPath: join(dir, "auth.json"),
      modelsPath: join(dir, "models.json"),
    });
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      endpointProbe: new ProviderEndpointProbe(runtime, { fetchFn }),
    });
    const openai = (await manager.getStatus({ endpoints: true })).find(
      (status) => status.id === "openai",
    );
    expect(openai).toMatchObject({
      authenticated: true,
      configuredAuth: { source: "environment", label: "OPENAI_API_KEY" },
    });
    expect(openai?.endpointStatus).toBeUndefined();
    expect(fetchFn).not.toHaveBeenCalled();
  });

  it("probes only when the status read asks for endpoints", async () => {
    const endpoint = await fakeEndpoint(["model-a"]);
    const { manager } = await statuses({ local: provider(endpoint.baseUrl, "sk-local-literal") });
    const read = async (query?: string) => {
      const answer = await handleProviderAuthRoute(
        manager,
        "GET",
        "/provider-auth/status",
        async () => ({}),
        query === undefined ? undefined : new URLSearchParams(query),
      );
      const { providers } = answer?.body as { providers: ProviderAuthProviderStatus[] };
      return providers.find((status) => status.id === "local");
    };

    // The inbox setup check and Server Settings read status without asking.
    for (const plain of [await read(), await read("")]) {
      expect(plain).toMatchObject({
        authenticated: true,
        configuredAuth: { source: "models_json" },
      });
      expect(plain?.endpointStatus).toBeUndefined();
    }
    expect(endpoint.authorizations).toEqual([]);

    expect((await read("endpoints=1"))?.endpointStatus).toMatchObject({ state: "running" });
    expect(endpoint.authorizations).toEqual(["Bearer sk-local-literal"]);
  });

  it("never runs a !command key or header on a status read, and keeps the configured status", async () => {
    const endpoint = await fakeEndpoint(["model-a"]);
    const dir = tempDir();
    const keyMarker = join(dir, "key-command-ran");
    const headerMarker = join(dir, "header-command-ran");
    const overrideMarker = join(dir, "override-command-ran");
    const { list } = await statuses({
      keyed: provider(endpoint.baseUrl, `!touch '${keyMarker}'; echo sk-from-command`),
      headed: provider(endpoint.baseUrl, "sk-literal", ["model-a"], {
        headers: { "x-token": `!touch '${headerMarker}'; echo token` },
      }),
      overridden: provider(endpoint.baseUrl, "sk-literal", ["model-a"], {
        modelOverrides: {
          "model-a": { headers: { "x-token": `!touch '${overrideMarker}'; echo token` } },
        },
      }),
    });

    const all = await list();
    expect(all.get("keyed")).toMatchObject({
      authenticated: true,
      configuredAuth: { source: "models_json_command" },
    });
    expect(all.get("headed")).toMatchObject({
      authenticated: true,
      configuredAuth: { source: "models_json" },
    });
    expect(all.get("overridden")).toMatchObject({ authenticated: true });
    for (const id of ["keyed", "headed", "overridden"]) {
      expect(all.get(id)?.endpointStatus).toBeUndefined();
    }
    expect(existsSync(keyMarker)).toBe(false);
    expect(existsSync(headerMarker)).toBe(false);
    expect(existsSync(overrideMarker)).toBe(false);
    expect(endpoint.authorizations).toEqual([]);
  });

  it("sends one Authorization: Pi's authHeader bearer, or the provider's own header in its place", async () => {
    const bearer = await fakeEndpoint(["model-a"]);
    const custom = await fakeEndpoint(["model-a"]);
    const { list } = await statuses({
      bearer: provider(bearer.baseUrl, "sk-bearer", ["model-a"], { authHeader: true }),
      custom: provider(custom.baseUrl, "sk-custom", ["model-a"], {
        headers: { Authorization: "Token custom-scheme" },
      }),
    });

    const all = await list();
    expect(all.get("bearer")?.endpointStatus).toMatchObject({ state: "running" });
    expect(all.get("custom")?.endpointStatus).toMatchObject({ state: "running" });
    // Node joins repeated headers with ", ", so one value here means one header was sent.
    expect(bearer.authorizations).toEqual(["Bearer sk-bearer"]);
    expect(custom.authorizations).toEqual(["Token custom-scheme"]);
  });

  it("re-probes with the new key right after a key is saved instead of showing the old refusal", async () => {
    const endpoint = await fakeEndpoint(["model-a"], "sk-good");
    const { manager, list } = await statuses({ local: provider(endpoint.baseUrl, "sk-bad") });

    expect((await list()).get("local")?.endpointStatus).toMatchObject({
      state: "error",
      httpStatus: 401,
    });
    await manager.setApiKey("local", "sk-good");
    expect((await list()).get("local")?.endpointStatus).toMatchObject({
      state: "running",
      modelCount: 1,
    });
    expect(endpoint.authorizations).toEqual(["Bearer sk-bad", "Bearer sk-good"]);
  });

  it("keeps no result from a probe that was running when the credentials changed", async () => {
    const endpoint = await fakeEndpoint(["model-a"]);
    const dir = tempDir();
    writeFileSync(
      join(dir, "models.json"),
      JSON.stringify({ providers: { local: provider(endpoint.baseUrl, "sk-local-literal") } }),
    );
    const runtime = await ModelRuntime.create({
      authPath: join(dir, "auth.json"),
      modelsPath: join(dir, "models.json"),
    });
    const answers: ((response: Response) => void)[] = [];
    const fetchFn = vi.fn<typeof fetch>(
      () => new Promise<Response>((resolve) => answers.push(resolve)),
    );
    const probe = new ProviderEndpointProbe(runtime, { fetchFn, waitMs: 10 });

    expect(await probe.status("local")).toEqual({ state: "checking" });
    await vi.waitFor(() => expect(answers).toHaveLength(1));
    probe.invalidate();
    answers[0](new Response(null, { status: 401 }));

    // The old answer is not served: the next read starts a probe of its own.
    expect(await probe.status("local")).toEqual({ state: "checking" });
    await vi.waitFor(() => expect(answers).toHaveLength(2));
    answers[1](Response.json({ data: [{ id: "model-a" }] }));
    await vi.waitFor(async () =>
      expect(await probe.status("local")).toMatchObject({ state: "running", modelCount: 1 }),
    );
    expect(fetchFn).toHaveBeenCalledTimes(2);
  });
});
