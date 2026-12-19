import { Readable } from "node:stream";

import { describe, expect, it, vi } from "vitest";

import { RouteHandler, type RouteContext } from "../src/routes/index.js";
import { makeResponse, makeRouteSessions } from "./harness/route-test-helpers.js";

function makeRequest(body?: unknown): Readable {
  const payload = body === undefined ? "" : JSON.stringify(body);
  return Readable.from(payload ? [payload] : []);
}

describe("provider auth routes", () => {
  it("adds capability tags, suggestions and local voice services to the Providers page's read only", async () => {
    const status = (id: string, authenticated: boolean) => ({
      id,
      name: id,
      supportsApiKey: true,
      authenticated,
    });
    const providerAuth = {
      getStatus: vi.fn(async () => [
        status("anthropic", true),
        status("openrouter", true),
        status("xai", false),
        status("omlx", true),
        status("typesafe", true),
        status("groq", false),
        // Signed in with ChatGPT: chat works, but Pi lists none of OpenAI's classifiers as available.
        status("openai", true),
      ]),
    } as unknown as RouteContext["providerAuth"];
    const modelCatalog = {
      getConnected: () => [
        { provider: "anthropic" },
        { provider: "openrouter" },
        { provider: "omlx" },
        { provider: "openai" },
      ],
      // Only what Pi lists as available: openai's classifiers are known but not reachable.
      getAvailableOfType: async (type: string) =>
        type === "image" ? [{ provider: "openrouter" }] : [{ provider: "typesafe" }],
    };
    const voice = { asr: { provider: "http", sttEndpoint: "http://127.0.0.1:7936" } };
    const voiceBackendHealth = {
      entries: vi.fn(async () => [
        {
          feature: "dictation",
          label: "Dictation",
          state: "ready",
          target: "http://127.0.0.1:7936",
        },
        { feature: "speech", label: "Read aloud", state: "ready", target: "xAI" },
        {
          feature: "liveVoice",
          label: "Live Voice",
          state: "unreachable",
          target: "http://127.0.0.1:7936",
          detail: "This Yuwp has no Live Voice endpoint (/v1/realtime). Update Yuwp.",
        },
      ]),
    };

    const refreshModelCatalog = vi.fn(async () => undefined);
    const routes = new RouteHandler({
      sessions: makeRouteSessions(),
      providerAuth,
      refreshModelCatalog,
      modelCatalog,
      voiceBackendHealth,
      storage: {
        getConfig: () => ({ ...voice, tts: { provider: "openai", modelProvider: "anthropic" } }),
        readVoiceConfig: () => voice,
      },
    } as unknown as RouteContext);
    // Every other caller (the model picker, the setup check) gets the bare status.
    const plain = makeResponse();
    await routes.dispatch(
      "GET",
      "/provider-auth/status",
      new URL("http://localhost/provider-auth/status"),
      makeRequest() as never,
      plain as never,
    );
    expect(plain.statusCode).toBe(200);
    const plainBody = JSON.parse(plain.body) as { providers: object[]; local?: unknown };
    expect(plainBody.local).toBeUndefined();
    expect(plainBody.providers.some((p) => "capabilities" in p || "suggested" in p)).toBe(false);
    expect(voiceBackendHealth.entries).not.toHaveBeenCalled();

    const res = makeResponse();
    await routes.dispatch(
      "GET",
      "/provider-auth/status",
      new URL("http://localhost/provider-auth/status?endpoints=1"),
      makeRequest() as never,
      res as never,
    );

    expect(res.statusCode).toBe(200);
    expect(refreshModelCatalog).toHaveBeenCalledTimes(2);
    expect(providerAuth.getStatus).toHaveBeenLastCalledWith({ endpoints: true });

    const body = JSON.parse(res.body) as {
      providers: Array<{ id: string; capabilities?: Array<{ kind: string }>; suggested?: boolean }>;
      local?: { title: string; services: unknown[] };
    };
    const kinds = Object.fromEntries(
      body.providers.map((p) => [p.id, p.capabilities?.map((tag) => tag.kind)]),
    );
    expect(kinds).toEqual({
      // tts.modelProvider names it, so it serves voice too.
      anthropic: ["chat", "voice"],
      openrouter: ["chat", "image", "voice"],
      // Not connected: it offers nothing here yet.
      xai: undefined,
      omlx: ["chat"],
      typesafe: ["classifier"],
      groq: undefined,
      openai: ["chat"],
    });
    expect(body.providers.filter((p) => p.suggested).map((p) => p.id)).toEqual([
      "anthropic",
      "openrouter",
      "openai",
    ]);
    // One service per loopback origin, named by the backend its config picks, at its worst state.
    expect(body.local?.services).toEqual([
      {
        id: "http://127.0.0.1:7936",
        name: "Yuwp",
        state: "unreachable",
        serves: ["Dictation", "Live Voice"],
        detail: "This Yuwp has no Live Voice endpoint (/v1/realtime). Update Yuwp.",
        capabilities: [{ kind: "voice", label: "Voice" }],
      },
    ]);
  });

  it("still answers the Providers page's read, without extras, when describing providers fails", async () => {
    const routes = new RouteHandler({
      sessions: makeRouteSessions(),
      providerAuth: {
        getStatus: vi.fn(async () => [
          { id: "anthropic", name: "Anthropic", supportsApiKey: true, authenticated: true },
        ]),
      } as unknown as RouteContext["providerAuth"],
      refreshModelCatalog: vi.fn(async () => undefined),
      modelCatalog: { getConnected: () => [], getAvailableOfType: async () => [] },
      voiceBackendHealth: {
        entries: async () => {
          throw new Error("health read failed");
        },
      },
      storage: configured({}),
    } as unknown as RouteContext);
    const res = makeResponse();

    await routes.dispatch(
      "GET",
      "/provider-auth/status",
      new URL("http://localhost/provider-auth/status?endpoints=1"),
      makeRequest() as never,
      res as never,
    );

    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.body)).toEqual({
      providers: [{ id: "anthropic", name: "Anthropic", supportsApiKey: true, authenticated: true }],
    });
  });

  it("validates launchMode on POST /provider-auth/flows", async () => {
    const providerAuth = {
      listProviders: vi.fn(() => []),
      getStatus: vi.fn(() => []),
      startFlow: vi.fn(),
    } as unknown as RouteContext["providerAuth"];

    const routes = new RouteHandler({
      providerAuth,
      sessions: makeRouteSessions(),
      storage: configured({}),
    } as unknown as RouteContext);
    const res = makeResponse();

    await routes.dispatch(
      "POST",
      "/provider-auth/flows",
      new URL("http://localhost/provider-auth/flows"),
      makeRequest({ providerId: "openai-codex", launchMode: "bogus" }) as never,
      res as never,
    );

    expect(res.statusCode).toBe(400);
    expect(providerAuth.startFlow).not.toHaveBeenCalled();
  });

  it("forwards manual-code submission to manager", async () => {
    const providerAuth = {
      listProviders: vi.fn(() => []),
      getStatus: vi.fn(() => []),
      submitManualCode: vi.fn(() => ({
        flowId: "flow-1",
        providerId: "openai-codex",
        flowType: "oauth_callback",
        launchMode: "phone_browser",
        status: "awaiting_external",
        createdAt: Date.now(),
        updatedAt: Date.now(),
        expiresAt: Date.now() + 10_000,
      })),
    } as unknown as RouteContext["providerAuth"];

    const routes = new RouteHandler({
      providerAuth,
      sessions: makeRouteSessions(),
      storage: configured({}),
    } as unknown as RouteContext);
    const res = makeResponse();

    await routes.dispatch(
      "POST",
      "/provider-auth/flows/flow-1/manual-code",
      new URL("http://localhost/provider-auth/flows/flow-1/manual-code"),
      makeRequest({ input: "code=abc" }) as never,
      res as never,
    );

    expect(res.statusCode).toBe(200);
    expect(providerAuth.submitManualCode).toHaveBeenCalledWith("flow-1", "code=abc");
  });

  it("refuses every credential change while Provider Sign-In is off, and still lists providers and cancels a sign-in", async () => {
    const providerAuth = {
      getStatus: vi.fn(async () => [{ id: "openai", name: "OpenAI", supportsApiKey: true }]),
      cancelFlow: vi.fn(() => ({ flowId: "flow-1", status: "cancelled" })),
      startFlow: vi.fn(),
      setApiKey: vi.fn(async () => undefined),
      removeCredential: vi.fn(async () => undefined),
    } as unknown as RouteContext["providerAuth"];
    const routes = new RouteHandler({
      providerAuth,
      sessions: makeRouteSessions(),
      storage: configured({ features: { providerAuth: false } }),
      refreshModelCatalog: vi.fn(async () => undefined),
      modelCatalog: { getConnected: () => [], getAvailableOfType: async () => [] },
      voiceBackendHealth: { entries: async () => [] },
    } as unknown as RouteContext);

    const writes: Array<[string, string, unknown]> = [
      ["POST", "/provider-auth/flows", { providerId: "openai", launchMode: "phone_browser" }],
      ["PUT", "/provider-auth/api-key", { providerId: "openai", key: "sk-test" }],
      ["DELETE", "/provider-auth/openai", undefined],
    ];
    for (const [method, path, body] of writes) {
      const res = makeResponse();
      await routes.dispatch(
        method,
        path,
        new URL(`http://localhost${path}`),
        makeRequest(body) as never,
        res as never,
      );
      expect(res.statusCode, `${method} ${path}`).toBe(409);
      expect(JSON.parse(res.body)).toMatchObject({
        error: expect.stringContaining("Provider sign-in is turned off"),
      });
    }
    expect(providerAuth.startFlow).not.toHaveBeenCalled();
    expect(providerAuth.setApiKey).not.toHaveBeenCalled();
    expect(providerAuth.removeCredential).not.toHaveBeenCalled();

    const status = makeResponse();
    await routes.dispatch(
      "GET",
      "/provider-auth/status",
      new URL("http://localhost/provider-auth/status"),
      makeRequest() as never,
      status as never,
    );
    expect(status.statusCode).toBe(200);

    const cancel = makeResponse();
    await routes.dispatch(
      "POST",
      "/provider-auth/flows/flow-1/cancel",
      new URL("http://localhost/provider-auth/flows/flow-1/cancel"),
      makeRequest({}) as never,
      cancel as never,
    );
    expect(cancel.statusCode).toBe(200);
    expect(providerAuth.cancelFlow).toHaveBeenCalledWith("flow-1", undefined);
  });
});

function configured(config: Record<string, unknown>): RouteContext["storage"] {
  return {
    getConfig: () => config,
    readVoiceConfig: () => ({}),
  } as unknown as RouteContext["storage"];
}
