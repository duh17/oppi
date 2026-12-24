import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { rmSync } from "node:fs";
import type { AddressInfo } from "node:net";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { ReadAloudLiveVoiceTts } from "../src/continuous-voice-media.js";
import { YUWP_DEFAULT_STT_ENDPOINT } from "../src/dictation-types.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import { createSpeechRoutes } from "../src/routes/speech.js";
import type { RouteContext } from "../src/routes/types.js";
import { ConfigStore } from "../src/storage/config-store.js";
import type { ServerConfig } from "../src/types.js";
import {
  VoiceBackendHealth,
  type VoiceBackendHealthDeps,
  type VoiceBackendHealthEntry,
  type VoiceFeature,
} from "../src/voice-backend-health.js";
import { makeResponse } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

// The route context opens the data dir (ssh identity files); keep that out of the shared tmpdir.
const sharedDataDir = makeTempDir("oppi-voice-backend-health-data-");

type VoiceConfig = Pick<ServerConfig, "asr" | "tts">;
type Handler = (req: IncomingMessage, res: ServerResponse) => void;

const servers = new Set<Server>();
const tempDirs: string[] = [];
// A refused connect names ECONNREFUSED; Node and Bun word the rest of the reason differently.
const REFUSED = expect.stringContaining("ECONNREFUSED");

beforeEach(() => vi.stubEnv("XAI_API_KEY", ""));
afterEach(async () => {
  vi.unstubAllEnvs();
  await Promise.all([...servers].map((server) => stop(server)));
  for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

/** A fake backend on 127.0.0.1 that counts the requests it receives. */
async function backend(
  handler: Handler = (_req, res) => res.end("ok"),
  port = 0,
): Promise<{ url: string; port: number; server: Server; requests: () => number }> {
  let requests = 0;
  const server = createServer((req, res) => {
    requests += 1;
    handler(req, res);
  });
  servers.add(server);
  await new Promise<void>((resolve) => server.listen(port, "127.0.0.1", resolve));
  const bound = (server.address() as AddressInfo).port;
  return { url: `http://127.0.0.1:${bound}`, port: bound, server, requests: () => requests };
}

async function stop(server: Server): Promise<void> {
  servers.delete(server);
  server.closeAllConnections();
  await new Promise<void>((resolve) => server.close(() => resolve()));
}

/** A port nothing listens on. */
async function deadEndpoint(): Promise<{ url: string; port: number }> {
  const { url, port, server } = await backend();
  await stop(server);
  return { url, port };
}

/** Real fetch, except that no default Yuwp install answers, whatever runs on this machine. */
const fetchWithoutDefaultYuwp: typeof fetch = (input, init) =>
  String(input).startsWith(`${YUWP_DEFAULT_STT_ENDPOINT}/`)
    ? Promise.reject(new TypeError("fetch failed"))
    : fetch(input, init);

function health(
  config: { loaded?: VoiceConfig; voice?: VoiceConfig },
  deps: Partial<VoiceBackendHealthDeps> = {},
): VoiceBackendHealth {
  return new VoiceBackendHealth({
    loadedConfig: () => config.loaded ?? {},
    voiceConfig: () => config.voice ?? config.loaded ?? {},
    fetchFn: fetchWithoutDefaultYuwp,
    ...deps,
  });
}

function routeContext(
  voiceBackendHealth: VoiceBackendHealth,
  tts?: VoiceConfig["tts"],
): RouteContext {
  return {
    voiceBackendHealth,
    storage: {
      getConfig: () => ({ configVersion: 2, tts }),
      listWorkspaces: () => [],
      listSessions: () => [],
      getDataDir: () => sharedDataDir,
    },
    sessions: { durableSessionsAvailable: () => false },
    sessionRuntimes: { getActiveSessionIds: () => new Set() },
    skillRegistry: { list: () => [] },
    getModelCatalog: () => [],
    serverStartedAt: Date.now(),
    serverVersion: "test",
    piVersion: "test",
  } as unknown as RouteContext;
}

interface ServerInfoVoice {
  capabilities: Partial<Record<"dictationStream" | "speech" | "liveVoice", { version: number }>>;
  voiceBackends: VoiceBackendHealthEntry[];
}

async function serverInfo(owner: VoiceBackendHealth): Promise<ServerInfoVoice> {
  const res = makeResponse();
  await createIdentityRoutes(
    routeContext(owner),
    createRouteHelpers(),
  )({
    method: "GET",
    path: "/server/info",
    url: new URL("http://localhost/server/info"),
    req: {} as never,
    res: res as never,
  });
  expect(res.statusCode).toBe(200);
  const body = JSON.parse(res.body) as ServerInfoVoice;
  // Only the voice capabilities; the rest of /server/info is not this owner's.
  const { dictationStream, speech, liveVoice } = body.capabilities;
  return {
    voiceBackends: body.voiceBackends,
    capabilities: JSON.parse(
      JSON.stringify({ dictationStream, speech, liveVoice }),
    ) as ServerInfoVoice["capabilities"],
  };
}

function feature(info: ServerInfoVoice, name: VoiceFeature): VoiceBackendHealthEntry {
  const found = info.voiceBackends.find((entry) => entry.feature === name);
  if (!found) throw new Error(`no ${name} entry`);
  return found;
}

const signedIn = async () => ({ auth: { apiKey: "xai-test-key" } });
const signedOut = async () => undefined;

describe("voice backend health in GET /server/info", () => {
  it("advertises a feature exactly when its backend is ready", async () => {
    const asr = await backend();
    const tts = await deadEndpoint();
    const owner = health(
      {
        loaded: { asr: { sttEndpoint: asr.url }, tts: { provider: "openai", endpoint: tts.url } },
        voice: { asr: { liveVoiceBackend: "grok-voice" } },
      },
      { getAuth: signedOut },
    );

    // Nothing probed yet: HTTP backends read `checking` and are not advertised.
    const cold = await serverInfo(owner);
    expect(
      cold.voiceBackends.map(({ feature, label, state, target }) => ({
        feature,
        label,
        state,
        target,
      })),
    ).toEqual([
      { feature: "dictation", label: "Dictation", state: "checking", target: asr.url },
      { feature: "speech", label: "Read aloud", state: "checking", target: tts.url },
      { feature: "liveVoice", label: "Live Voice", state: "needs_credentials", target: "xAI" },
    ]);
    expect(cold.capabilities).toEqual({});

    await owner.refresh();
    const warm = await serverInfo(owner);
    expect(feature(warm, "dictation")).toMatchObject({
      state: "ready",
      checkedAt: expect.any(Number),
    });
    expect(feature(warm, "dictation").detail).toBeUndefined();
    expect(feature(warm, "speech")).toMatchObject({ state: "unreachable", detail: REFUSED });
    expect(warm.capabilities).toEqual({ dictationStream: { version: 1 } });
  });

  it("reports features without a backend as not configured", async () => {
    const info = await serverInfo(
      health({
        loaded: {
          // Leftover pi-extension keys and removed OpenAI providers name no backend.
          asr: { backend: "pi-extension", extension: "x" } as unknown as VoiceConfig["asr"],
          tts: { provider: "openai" },
        },
        // A blank endpoint is no Yuwp; only `liveVoiceBackend: "yuwp"` looks for a default one.
        voice: { asr: { sttEndpoint: "  " } },
      }),
    );
    expect(info.voiceBackends.map((entry) => entry.state)).toEqual([
      "not_configured",
      "not_configured",
      "not_configured",
    ]);
    expect(info.capabilities).toEqual({});
    const removed = await serverInfo(
      health({ loaded: { asr: { provider: "openai" } as unknown as VoiceConfig["asr"] } }),
    );
    expect(feature(removed, "dictation").state).toBe("not_configured");
  });

  it("never waits on a probe: a hanging backend reads checking, then unreachable", async () => {
    const hanging = await backend(() => {
      // Accept the request and never answer.
    });
    const owner = health(
      { loaded: { tts: { provider: "openai", endpoint: hanging.url } } },
      { timeoutMs: 400 },
    );

    const started = performance.now();
    const first = await serverInfo(owner);
    expect(performance.now() - started).toBeLessThan(200);
    expect(feature(first, "speech").state).toBe("checking");
    expect(first.capabilities.speech).toBeUndefined();

    await owner.refresh();
    const later = await serverInfo(owner);
    expect(feature(later, "speech")).toMatchObject({
      state: "unreachable",
      detail: "No answer within 400 ms",
    });
    expect(hanging.requests()).toBe(1);
  });

  it("goes down, stays cached within the TTL, and comes back after it", async () => {
    let now = 1_000_000;
    const dead = await deadEndpoint();
    const owner = health(
      { loaded: { tts: { provider: "openai", endpoint: dead.url } } },
      { now: () => now, ttlMs: 15_000 },
    );
    await owner.refresh();
    expect(feature(await serverInfo(owner), "speech")).toMatchObject({
      state: "unreachable",
      checkedAt: 1_000_000,
    });

    const revived = await backend(undefined, dead.port);
    now += 14_999;
    await owner.refresh();
    // Within the TTL the cached result stands and nothing is probed.
    expect(feature(await serverInfo(owner), "speech").state).toBe("unreachable");
    expect(revived.requests()).toBe(0);

    now += 1;
    // Stale: this read still serves the cached result and starts a probe in the background,
    // so the app reads once more after the probe timeout (its voice backend follow-up).
    expect(feature(await serverInfo(owner), "speech").state).toBe("unreachable");
    await vi.waitFor(() => expect(revived.requests()).toBe(1));
    await vi.waitFor(async () => {
      expect(feature(await serverInfo(owner), "speech").state).toBe("ready");
    });
    const back = await serverInfo(owner);
    expect(feature(back, "speech")).toMatchObject({ state: "ready", checkedAt: now });
    expect(back.capabilities.speech).toEqual({ version: 1 });
    expect(revived.requests()).toBe(1);
  });

  it("never echoes an endpoint that is not an http(s) URL", async () => {
    const info = await serverInfo(
      health({
        loaded: { tts: { provider: "openai", endpoint: "ws://user:token@voice.lan:7938" } },
      }),
    );
    expect(feature(info, "speech")).toEqual({
      feature: "speech",
      label: "Read aloud",
      state: "unreachable",
      detail: "Endpoint is not a valid http(s) URL",
    });
    expect(JSON.stringify(info)).not.toContain("token");
  });

  it("caches a ready backend for the TTL and reprobes once stale", async () => {
    let now = 0;
    const tts = await backend((_req, res) => {
      // Any HTTP status means the backend answered.
      res.writeHead(404);
      res.end();
    });
    const owner = health(
      { loaded: { tts: { provider: "openai", endpoint: `${tts.url}/some/path` } } },
      { now: () => now, ttlMs: 15_000 },
    );
    await owner.refresh();
    for (let i = 0; i < 3; i++) {
      expect(feature(await serverInfo(owner), "speech").state).toBe("ready");
    }
    expect(tts.requests()).toBe(1);

    now = 15_000;
    await serverInfo(owner);
    await owner.refresh();
    expect(tts.requests()).toBe(2);
  });

  it("shares one in-flight probe per probed URL across readers and refreshes", async () => {
    const probed: string[] = [];
    const asr = await backend((req, res) => {
      probed.push(req.url ?? "");
      setTimeout(() => res.end("ok"), 50);
    });
    const owner = health({
      loaded: { asr: { sttEndpoint: asr.url } },
      voice: { asr: { liveVoiceBackend: "yuwp", sttEndpoint: `${asr.url}/` } },
    });

    const infos = await Promise.all([serverInfo(owner), serverInfo(owner), serverInfo(owner)]);
    for (const info of infos) {
      expect(feature(info, "dictation").state).toBe("checking");
      expect(feature(info, "liveVoice").state).toBe("checking");
    }
    await Promise.all([owner.refresh(), owner.refresh()]);
    // Dictation probes the origin, Live Voice its realtime route: one probe each.
    expect(probed.sort()).toEqual(["/", "/v1/realtime?intent=transcription"]);

    const settled = await serverInfo(owner);
    expect(settled.capabilities).toEqual({
      dictationStream: { version: 1 },
      liveVoice: { version: 1 },
    });
  });

  it("names the host of an xAI-compatible endpoint that is not xAI's own", async () => {
    const targets = async (endpoint?: string) => {
      const owner = health(
        {
          loaded: {
            asr: { provider: "xai", sttEndpoint: endpoint },
            tts: { provider: "xai", voice: "eve", endpoint },
          },
          voice: { asr: { liveVoiceBackend: "grok-voice", sttEndpoint: endpoint } },
        },
        { getAuth: signedIn },
      );
      return (await serverInfo(owner)).voiceBackends.map((entry) => entry.target);
    };
    expect(await targets()).toEqual(["xAI", "xAI", "xAI"]);
    expect(await targets("https://api.x.ai/v1")).toEqual(["xAI", "xAI", "xAI"]);
    expect(await targets("wss://user:secret@proxy.example.com:8443/v1/stt")).toEqual([
      "wss://proxy.example.com:8443",
      "wss://proxy.example.com:8443",
      "xAI",
    ]);
    // Live Voice always calls xAI itself.
    expect(await targets("https://proxy.example.com/v1")).toEqual([
      "https://proxy.example.com",
      "https://proxy.example.com",
      "xAI",
    ]);
  });

  it("follows xAI credentials without touching the network", async () => {
    let auth: VoiceBackendHealthDeps["getAuth"] = signedOut;
    const fetchFn = vi.fn<typeof fetch>(() => Promise.reject(new Error("no network")));
    const owner = health(
      {
        loaded: { asr: { provider: "xai" }, tts: { provider: "xai", voice: "eve" } },
        voice: { asr: { liveVoiceBackend: "grok-voice", sttEndpoint: "http://127.0.0.1:1" } },
      },
      { getAuth: (id) => auth!(id), fetchFn },
    );

    const out = await serverInfo(owner);
    expect(out.voiceBackends.map((entry) => entry.state)).toEqual([
      "needs_credentials",
      "needs_credentials",
      "needs_credentials",
    ]);
    expect(out.capabilities).toEqual({});

    auth = signedIn;
    const signedInInfo = await serverInfo(owner);
    expect(signedInInfo.voiceBackends.map(({ state, target }) => ({ state, target }))).toEqual([
      { state: "ready", target: "xAI" },
      { state: "ready", target: "xAI" },
      { state: "ready", target: "xAI" },
    ]);
    expect(signedInInfo.capabilities).toEqual({
      dictationStream: { version: 1 },
      speech: { version: 1 },
      liveVoice: { version: 1 },
    });

    auth = signedOut;
    vi.stubEnv("XAI_API_KEY", "xai-env-key");
    expect((await serverInfo(owner)).capabilities.liveVoice).toEqual({ version: 1 });

    vi.stubEnv("XAI_API_KEY", "");
    expect((await serverInfo(owner)).capabilities).toEqual({});
    await owner.refresh();
    expect(fetchFn).not.toHaveBeenCalled();
  });

  it("offers Fish Realtime only while its local socket answers, and says how to start it", async () => {
    const dead = await deadEndpoint();
    const fishAt = (port: number): VoiceConfig => ({
      asr: {
        liveVoiceBackend: "fish-realtime",
        fishRealtimeEndpoint: `ws://127.0.0.1:${port}/v1/realtime`,
      },
    });
    const down = health({ loaded: {}, voice: fishAt(dead.port) });
    await down.refresh();
    const downInfo = await serverInfo(down);
    expect(feature(downInfo, "liveVoice")).toMatchObject({
      state: "unreachable",
      target: dead.url,
      detail: expect.stringMatching(
        new RegExp(
          `^Fish Realtime is not running at ${dead.url} \\(.*ECONNREFUSED.*\\)\\. Start it with \`yuwp-tts serve --realtime --port 7939\`\\.$`,
        ),
      ),
    });
    expect(downInfo.capabilities).toEqual({});

    // No credential is involved: a running server is enough.
    const fish = await backend((_req, res) => {
      res.statusCode = 426;
      res.end();
    });
    const up = health({ loaded: {}, voice: fishAt(fish.port) }, { getAuth: signedOut });
    await up.refresh();
    const upInfo = await serverInfo(up);
    expect(feature(upInfo, "liveVoice")).toMatchObject({ state: "ready", target: fish.url });
    expect(upInfo.capabilities).toEqual({ liveVoice: { version: 1 } });
  });

  it("offers OpenAI dictation and speech exactly while their model provider has a credential", async () => {
    vi.stubEnv("OPENROUTER_API_KEY", "");
    let auth: VoiceBackendHealthDeps["getAuth"] = signedOut;
    const fetchFn = vi.fn<typeof fetch>(() => Promise.reject(new Error("no network")));
    const owner = health(
      {
        loaded: {
          asr: {
            provider: "openai",
            modelProvider: "openrouter",
          },
          tts: {
            provider: "openai",
            modelProvider: "openrouter",
            model: "microsoft/mai-voice-2.1-flash",
            voice: "en-US-Harper:MAI-Voice-2.1-Flash",
          },
        },
      },
      {
        getAuth: (id) => auth!(id),
        providerBaseUrl: (id) => (id === "openrouter" ? "https://openrouter.ai/api/v1" : undefined),
        fetchFn,
      },
    );

    const out = await serverInfo(owner);
    expect(feature(out, "dictation")).toMatchObject({
      state: "needs_credentials",
      target: "https://openrouter.ai",
    });
    expect(feature(out, "speech")).toMatchObject({
      state: "needs_credentials",
      target: "https://openrouter.ai",
    });
    expect(out.capabilities).toEqual({});

    auth = async () => ({ auth: { apiKey: "sk-or-test" } });
    const ready = await serverInfo(owner);
    expect(ready.voiceBackends.map((entry) => entry.state)).toEqual([
      "ready",
      "ready",
      "not_configured",
    ]);
    expect(ready.capabilities).toEqual({
      dictationStream: { version: 1 },
      speech: { version: 1 },
    });
    await owner.refresh();
    expect(fetchFn).not.toHaveBeenCalled();
  });

  it("does not offer a backend whose model provider the runtime does not know", async () => {
    vi.stubEnv("MYHOST_API_KEY", "sk-would-be-found");
    const owner = health(
      {
        loaded: {
          asr: { provider: "openai", modelProvider: "myhost", sttModel: "whisper-test" },
          tts: {
            provider: "openai",
            modelProvider: "myhost",
            voice: "v",
          },
        },
      },
      {
        // A credential without a base URL cannot serve a request.
        getAuth: async () => ({ auth: { apiKey: "sk-myhost" } }),
        providerBaseUrl: () => undefined,
      },
    );

    const info = await serverInfo(owner);
    expect(feature(info, "dictation")).toMatchObject({
      state: "not_configured",
      target: "myhost",
      detail: "Unknown model provider myhost",
    });
    expect(feature(info, "speech")).toMatchObject({
      state: "not_configured",
      target: "myhost",
      detail: "Unknown model provider myhost",
    });
    expect(info.capabilities).toEqual({});
  });

  it("does not offer cloud read aloud without a model", async () => {
    vi.stubEnv("OPENROUTER_API_KEY", "");
    const owner = health(
      {
        loaded: {
          tts: {
            provider: "openai",
            modelProvider: "openrouter",
            voice: "en-US-Harper:MAI-Voice-2.1-Flash",
          },
        },
      },
      {
        getAuth: async () => ({ auth: { apiKey: "sk-or-test" } }),
        providerBaseUrl: () => "https://openrouter.ai/api/v1",
      },
    );

    const info = await serverInfo(owner);
    expect(feature(info, "speech")).toMatchObject({
      state: "not_configured",
      target: "https://openrouter.ai",
      detail: "Set tts.model for openrouter read aloud",
    });
    expect(info.capabilities).toEqual({});
  });

  // The app reads `target` as a URL to tell a speech service on the server's own machine
  // from a third party, and keys AI-sharing consent on it.
  it("names an OpenAI-compatible backend by its origin, never its model", async () => {
    const asr = await backend();
    const tts = await backend();
    const owner = health(
      {
        loaded: {
          asr: { provider: "openai", sttEndpoint: `${asr.url}/v1`, sttModel: "whisper-1" },
          tts: { provider: "openai", endpoint: `${tts.url}/v1`, model: "kokoro" },
        },
      },
      { getAuth: async () => ({ auth: { apiKey: "sk-test" } }) },
    );
    const local = await serverInfo(owner);
    expect(feature(local, "dictation").target).toBe(asr.url);
    expect(feature(local, "speech").target).toBe(tts.url);

    const loopbackProvider = health(
      {
        loaded: {
          asr: { provider: "openai", modelProvider: "lmstudio", sttModel: "whisper-1" },
          tts: { provider: "openai", modelProvider: "lmstudio", model: "kokoro" },
        },
      },
      {
        getAuth: async () => ({ auth: { apiKey: "sk-test" } }),
        providerBaseUrl: () => "http://user:secret@127.0.0.1:1234/v1",
      },
    );
    const provided = await serverInfo(loopbackProvider);
    expect(feature(provided, "dictation").target).toBe("http://127.0.0.1:1234");
    expect(feature(provided, "speech").target).toBe("http://127.0.0.1:1234");
  });

  it("does not offer a model provider whose base URL is not http(s)", async () => {
    const owner = health(
      {
        loaded: {
          asr: { provider: "openai", modelProvider: "myhost", sttModel: "whisper-1" },
          tts: { provider: "openai", modelProvider: "myhost", model: "kokoro" },
        },
      },
      {
        getAuth: async () => ({ auth: { apiKey: "sk-test" } }),
        providerBaseUrl: () => "myhost.example/v1",
      },
    );

    const info = await serverInfo(owner);
    for (const name of ["dictation", "speech"] as const) {
      expect(feature(info, name)).toMatchObject({
        state: "not_configured",
        target: "myhost",
        detail: "Model provider myhost has no http(s) base URL",
      });
    }
    expect(info.capabilities).toEqual({});
  });

  it("offers OpenRouter Live Voice exactly while an OpenRouter credential exists", async () => {
    vi.stubEnv("OPENROUTER_API_KEY", "");
    const requested: string[] = [];
    let auth: VoiceBackendHealthDeps["getAuth"] = signedOut;
    const fetchFn = vi.fn<typeof fetch>(() => Promise.reject(new Error("no network")));
    // The App Review box: an OpenRouter model credential and nothing else voice-related, so
    // Live Voice hears and speaks with OpenRouter's default models.
    const voice: VoiceConfig = { asr: { liveVoiceBackend: "openrouter" } };
    const owner = health(
      { loaded: {}, voice },
      {
        getAuth: (id) => {
          requested.push(id);
          return auth!(id);
        },
        fetchFn,
      },
    );

    const out = await serverInfo(owner);
    expect(feature(out, "liveVoice")).toMatchObject({
      state: "needs_credentials",
      target: "OpenRouter",
    });
    expect(out.capabilities).toEqual({});

    auth = async () => ({ auth: { apiKey: "sk-or-test" } });
    const ready = await serverInfo(owner);
    expect(feature(ready, "liveVoice")).toMatchObject({ state: "ready", target: "OpenRouter" });
    // Dictation and read aloud stay off: Live Voice alone uses OpenRouter.
    expect(ready.capabilities).toEqual({ liveVoice: { version: 1 } });
    expect(new Set(requested)).toEqual(new Set(["openrouter"]));

    auth = signedOut;
    vi.stubEnv("OPENROUTER_API_KEY", "sk-or-env");
    expect((await serverInfo(owner)).capabilities).toEqual({ liveVoice: { version: 1 } });
    // An xAI key is not an OpenRouter one.
    vi.stubEnv("OPENROUTER_API_KEY", "");
    vi.stubEnv("XAI_API_KEY", "xai-env-key");
    expect((await serverInfo(owner)).capabilities).toEqual({});
    await owner.refresh();
    expect(fetchFn).not.toHaveBeenCalled();

    // Speech to Text and Read Aloud on other services: the call uses OpenRouter's defaults.
    vi.stubEnv("OPENROUTER_API_KEY", "sk-or-env");
    voice.asr = { ...voice.asr, provider: "xai" };
    voice.tts = { provider: "yuwp", endpoint: "http://127.0.0.1:7938" };
    expect(feature(await serverInfo(owner), "liveVoice")).toEqual({
      feature: "liveVoice",
      label: "Live Voice",
      state: "ready",
      target: "OpenRouter",
    });
  });

  it("never looks for a default Yuwp install unless Live Voice is set to Yuwp", async () => {
    const fetchFn = vi.fn<typeof fetch>(async () => new Response(null, { status: 426 }));
    const getAuth: VoiceBackendHealthDeps["getAuth"] = async () => ({ auth: { apiKey: "k" } });
    // Dictation on xAI, Live Voice left at its default: no Yuwp is set up anywhere.
    const voice: VoiceConfig = { asr: { provider: "xai" } };
    const owner = health({ loaded: voice, voice }, { getAuth, fetchFn });
    await owner.refresh();
    const info = await serverInfo(owner);
    expect(feature(info, "liveVoice")).toEqual({
      feature: "liveVoice",
      label: "Live Voice",
      state: "not_configured",
    });
    expect(info.capabilities.liveVoice).toBeUndefined();
    expect(fetchFn).not.toHaveBeenCalled();
  });

  it("keeps Yuwp Live Voice on a default Yuwp install while dictation and read aloud use xAI", async () => {
    const voice: VoiceConfig = {
      asr: { provider: "xai", sttModel: "grok-stt", liveVoiceBackend: "yuwp" },
      tts: { provider: "xai", voice: "rex" },
    };
    const getAuth: VoiceBackendHealthDeps["getAuth"] = async (id) =>
      id === "xai" ? { auth: { apiKey: "xai-test" } } : undefined;
    const probed: string[] = [];
    const running = health(
      { loaded: voice, voice },
      {
        getAuth,
        fetchFn: async (input) => {
          probed.push(String(input));
          // Yuwp's Live Voice route answers 426 Upgrade Required to a plain GET.
          return new Response(null, { status: 426 });
        },
      },
    );
    await running.refresh();
    const info = await serverInfo(running);
    expect(feature(info, "liveVoice")).toMatchObject({
      state: "ready",
      target: "http://localhost:7936",
    });
    expect(info.capabilities).toEqual({
      dictationStream: { version: 1 },
      speech: { version: 1 },
      liveVoice: { version: 1 },
    });
    expect(probed).toEqual(["http://localhost:7936/v1/realtime?intent=transcription"]);

    // Chosen explicitly, a default install that is not running reads down, not unset.
    const stopped = health({ loaded: voice, voice }, { getAuth });
    await stopped.refresh();
    const off = await serverInfo(stopped);
    expect(feature(off, "liveVoice")).toMatchObject({
      state: "unreachable",
      target: "http://localhost:7936",
    });
    expect(off.capabilities.liveVoice).toBeUndefined();
  });

  it("keeps local Live Voice unavailable while its configured voice is down", async () => {
    const asr = await backend();
    const voice = await deadEndpoint();
    const voiceConfig: VoiceConfig = {
      asr: { liveVoiceBackend: "yuwp", sttEndpoint: asr.url },
      tts: { provider: "openai", endpoint: voice.url },
    };
    const owner = health({ voice: voiceConfig });
    await owner.refresh();

    const down = feature(await serverInfo(owner), "liveVoice");
    expect(down).toMatchObject({ state: "unreachable", target: asr.url });
    expect(down.detail?.startsWith(`Voice at ${voice.url}: `)).toBe(true);
    expect(down.detail).toEqual(REFUSED);

    // Without `tts` a local call runs silent, so listening alone is enough.
    delete voiceConfig.tts;
    expect(feature(await serverInfo(owner), "liveVoice").state).toBe("ready");
  });

  it("listens on a keyless OpenAI-compatible dictation server, as before Voice jobs", async () => {
    const probed: string[] = [];
    const speaches = await backend((req, res) => {
      probed.push(req.url ?? "");
      res.writeHead(req.url?.startsWith("/v1/realtime") ? 426 : 200);
      res.end();
    });
    // Live Voice left at its default, dictation on a local server that takes no key.
    const voice: VoiceConfig = {
      asr: { provider: "openai", sttEndpoint: `${speaches.url}/v1`, sttModel: "whisper-1" },
    };
    const owner = health({ loaded: voice, voice });
    await owner.refresh();
    const info = await serverInfo(owner);
    expect(feature(info, "liveVoice")).toMatchObject({ state: "ready", target: speaches.url });
    expect(info.capabilities.liveVoice).toEqual({ version: 1 });
    expect(probed).toContain("/v1/realtime?intent=transcription");
  });

  it("does not offer local Live Voice on a Yuwp without the realtime route", async () => {
    let hasRealtime = false;
    const yuwp = await backend((req, res) => {
      // A Yuwp with the route answers a plain GET with 426 (upgrade required); one from
      // before it 404s the route and still serves dictation.
      if (req.url?.startsWith("/v1/realtime") && hasRealtime) res.writeHead(426);
      else res.writeHead(404);
      res.end();
    });
    let now = 0;
    const owner = health(
      {
        loaded: { asr: { sttEndpoint: yuwp.url } },
        // A `/v1` suffix and credentials in the endpoint still probe the one route.
        voice: {
          asr: {
            liveVoiceBackend: "yuwp",
            sttEndpoint: `http://user:secret@127.0.0.1:${yuwp.port}/v1`,
          },
        },
      },
      { now: () => now, ttlMs: 15_000 },
    );
    await owner.refresh();

    const old = await serverInfo(owner);
    expect(feature(old, "liveVoice")).toMatchObject({
      state: "unreachable",
      target: yuwp.url,
      detail: expect.stringContaining("Update Yuwp"),
    });
    expect(old.capabilities).toEqual({ dictationStream: { version: 1 } });
    expect(JSON.stringify(old)).not.toContain("secret");

    hasRealtime = true;
    now = 15_000;
    await serverInfo(owner);
    await owner.refresh();
    const updated = await serverInfo(owner);
    expect(feature(updated, "liveVoice")).toMatchObject({ state: "ready", target: yuwp.url });
    expect(feature(updated, "liveVoice").detail).toBeUndefined();
    expect(updated.capabilities).toEqual({
      dictationStream: { version: 1 },
      liveVoice: { version: 1 },
    });
  });

  it("follows Live Voice settings saved after the server loaded its config", async () => {
    const asr = await backend();
    const dataDir = makeTempDir("oppi-live-voice-health-");
    tempDirs.push(dataDir);
    const store = new ConfigStore(dataDir);
    store.updateConfig({ asr: { language: "en" } });
    const owner = new VoiceBackendHealth({
      loadedConfig: () => store.getConfig(),
      voiceConfig: () => store.readVoiceConfig(),
    });
    expect(feature(await serverInfo(owner), "liveVoice").state).toBe("not_configured");

    // `oppi config set` runs in its own process with its own store; no server restart.
    new ConfigStore(dataDir).updateConfig({
      asr: { liveVoiceBackend: "yuwp", sttEndpoint: asr.url },
    });
    await serverInfo(owner);
    await owner.refresh();
    expect((await serverInfo(owner)).capabilities.liveVoice).toEqual({ version: 1 });
  });
});

describe("voice backend health from real read-aloud requests", () => {
  function wav(): Buffer {
    const header = Buffer.alloc(44);
    header.write("RIFF", 0);
    header.writeUInt32LE(36 + 4, 4);
    header.write("WAVE", 8);
    header.write("fmt ", 12);
    header.writeUInt32LE(16, 16);
    header.writeUInt16LE(1, 20);
    header.writeUInt16LE(1, 22);
    header.writeUInt32LE(24_000, 24);
    header.writeUInt32LE(48_000, 28);
    header.writeUInt16LE(2, 32);
    header.writeUInt16LE(16, 34);
    header.write("data", 36);
    header.writeUInt32LE(4, 40);
    return Buffer.concat([header, Buffer.alloc(4)]);
  }

  async function readAloud(owner: VoiceBackendHealth, endpoint: string) {
    const route = createSpeechRoutes(
      routeContext(owner, { provider: "openai", endpoint }),
      createRouteHelpers(),
    );
    const speech = await backend((req, res) => {
      const url = new URL(req.url ?? "/", "http://localhost");
      void route({ method: req.method ?? "GET", path: url.pathname, url, req, res });
    });
    const response = await fetch(`${speech.url}/speech`, {
      method: "POST",
      body: JSON.stringify({ text: "Hello there." }),
    });
    const body = response.ok ? undefined : ((await response.json()) as { error: string }).error;
    if (response.ok) await response.arrayBuffer();
    await stop(speech.server);
    return { status: response.status, error: body };
  }

  it("marks the voice unreachable on a failed connect and ready again on success", async () => {
    let now = 0;
    let reply: Handler = (_req, res) => {
      res.writeHead(200, { "Content-Type": "audio/wav" });
      res.end(wav());
    };
    const tts = await backend((req, res) => reply(req, res));
    const owner = health(
      { loaded: { tts: { provider: "openai", endpoint: tts.url } } },
      { now: () => now },
    );
    await owner.refresh();
    expect(feature(await serverInfo(owner), "speech").state).toBe("ready");

    await stop(tts.server);
    now = 1;
    expect(await readAloud(owner, tts.url)).toEqual({
      status: 503,
      error: `Read aloud backend at ${tts.url} is not reachable`,
    });
    // Within the TTL, with no probe: the failed request alone flips it.
    const down = await serverInfo(owner);
    expect(feature(down, "speech")).toMatchObject({
      state: "unreachable",
      detail: REFUSED,
      checkedAt: 1,
    });
    expect(down.capabilities.speech).toBeUndefined();

    // Back, but the wrong path: the backend answers, so it is ready with the failure noted.
    reply = (_req, res) => {
      res.writeHead(404);
      res.end("not found");
    };
    const revived = await backend((req, res) => reply(req, res), tts.port);
    now = 2;
    expect((await readAloud(owner, tts.url)).status).toBe(502);
    const answered = await serverInfo(owner);
    expect(feature(answered, "speech")).toMatchObject({
      state: "ready",
      // Status only: a backend's error body can echo the text being read.
      detail: "Last request failed: TTS backend returned 404",
    });
    expect(answered.capabilities.speech).toEqual({ version: 1 });

    reply = (_req, res) => {
      res.writeHead(200, { "Content-Type": "audio/wav" });
      res.end(wav());
    };
    // A 200 with no audio is a failed read aloud, not a success that clears the last failure.
    reply = (_req, res) => {
      res.writeHead(200, { "Content-Type": "audio/wav" });
      res.end();
    };
    expect((await readAloud(owner, tts.url)).status).toBe(502);
    expect(feature(await serverInfo(owner), "speech")).toMatchObject({
      state: "ready",
      detail: "Last request failed: TTS backend returned no audio",
    });

    reply = (_req, res) => {
      res.writeHead(200, { "Content-Type": "audio/wav" });
      res.end(wav());
    };
    expect((await readAloud(owner, tts.url)).status).toBe(200);
    const recovered = feature(await serverInfo(owner), "speech");
    expect(recovered.state).toBe("ready");
    expect(recovered.detail).toBeUndefined();
    // Every flip came from a real request; nothing was probed after the first refresh.
    expect(revived.requests()).toBe(3);
  });

  it("never echoes an endpoint's credentials in a read-aloud error", async () => {
    const dead = await deadEndpoint();
    const owner = health({});
    const endpoint = `http://user:secret@127.0.0.1:${dead.port}/v1`;
    expect(await readAloud(owner, endpoint)).toEqual({
      status: 503,
      error: `Read aloud backend at ${dead.url} is not reachable`,
    });
  });

  it("keeps a failed connect over a probe that was in flight when it happened", async () => {
    let answerProbe!: () => void;
    const tts = await backend((_req, res) => {
      answerProbe = () => res.end("ok");
    });
    const probes: Promise<Response>[] = [];
    const owner = health(
      { loaded: { tts: { provider: "openai", endpoint: tts.url } } },
      {
        fetchFn: (input, init) => {
          const probe = fetch(input, init);
          probes.push(probe);
          return probe;
        },
      },
    );

    expect(feature(await serverInfo(owner), "speech").state).toBe("checking");
    await vi.waitFor(() => expect(tts.requests()).toBe(1));

    // A read aloud fails to connect while the probe waits for its answer.
    owner.connectFailed(
      tts.url,
      new TypeError("fetch failed", { cause: new Error("connect ECONNRESET") }),
    );
    answerProbe();
    await probes[0];
    await new Promise((resolve) => setTimeout(resolve, 20));

    // The probe started first; the request is the newer evidence.
    expect(feature(await serverInfo(owner), "speech")).toMatchObject({
      state: "unreachable",
      detail: "connect ECONNRESET",
    });
    expect(probes).toHaveLength(1);
  });

  it("marks Live Voice unavailable when a call's reply cannot reach the voice", async () => {
    const asr = await backend();
    const voice = await backend();
    const tts = { provider: "openai" as const, endpoint: voice.url };
    const owner = health({
      voice: { asr: { liveVoiceBackend: "yuwp", sttEndpoint: asr.url }, tts },
    });
    await owner.refresh();
    expect(feature(await serverInfo(owner), "liveVoice").state).toBe("ready");

    await stop(voice.server);
    const speaker = new ReadAloudLiveVoiceTts(tts, { observer: owner });
    const speak = async () => {
      for await (const pcm of speaker.speak("Hi.", new AbortController().signal)) {
        expect(pcm).toBeUndefined();
      }
    };
    await expect(speak()).rejects.toThrow(`Read aloud backend at ${voice.url} is not reachable`);

    const info = await serverInfo(owner);
    expect(feature(info, "liveVoice")).toMatchObject({ state: "unreachable", target: asr.url });
    expect(info.capabilities.liveVoice).toBeUndefined();
  });
});
