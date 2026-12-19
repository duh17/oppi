import {
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { RouteHandler, type RouteContext } from "../src/routes/index.js";
import { prettifyProviderName } from "../src/provider-destination.js";
import { ServerResourceService } from "../src/server-resource-service.js";
import { Storage } from "../src/storage.js";
import type { ServerConfig } from "../src/types.js";
import type { ModelInfo, ModelJob, ModelJobsResponse } from "../src/types/protocol.js";
import { VoiceBackendHealth } from "../src/voice-backend-health.js";
import { makeRequest, makeResponse, makeRouteSessions } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

const SONNET: ModelInfo = {
  id: "anthropic/claude-sonnet-5-5",
  name: "Claude Sonnet 5.5",
  provider: "anthropic",
  destination: { kind: "cloud", name: "Anthropic" },
};
const HAIKU: ModelInfo = {
  id: "anthropic/claude-haiku-5-5",
  name: "Claude Haiku 5.5",
  provider: "anthropic",
  destination: { kind: "cloud", name: "Anthropic" },
};
const GEMINI: ModelInfo = {
  id: "openrouter/google/gemini-3-flash",
  name: "Google: Gemini 3 Flash",
  provider: "openrouter",
  destination: { kind: "cloud", name: "OpenRouter", forwardsTo: "modelHost" },
};
const QWEN: ModelInfo = {
  id: "omlx/qwen4-35b-a3b",
  name: "Qwen4 35B A3B",
  provider: "omlx",
  destination: { kind: "host", name: "This server" },
};
/** Connected, but Shown in Picker leaves it out of the picker. */
const OPUS: ModelInfo = {
  id: "anthropic/claude-opus-5-5",
  name: "Claude Opus 5.5",
  provider: "anthropic",
  destination: { kind: "cloud", name: "Anthropic" },
};

let root: string;
let agentDir: string;
let routes: RouteHandler;
let refreshModelCatalog: ReturnType<typeof vi.fn>;
let storage: Storage;
/** Voice providers with a credential. */
let voiceCredentials: Set<string>;
/** Whether a Yuwp answers on this host: dictation, speech, and its Live Voice route. */
let yuwpRunning: boolean;

function settingsFile(): Record<string, unknown> {
  return JSON.parse(readFileSync(join(agentDir, "settings.json"), "utf8")) as Record<
    string,
    unknown
  >;
}

function pluginFile(file: string): Record<string, unknown> {
  return JSON.parse(readFileSync(join(agentDir, file), "utf8")) as Record<string, unknown>;
}

async function call(
  method: string,
  path: string,
  body?: unknown,
): Promise<{ status: number; body: unknown }> {
  const res = makeResponse();
  await routes.dispatch(
    method,
    path,
    new URL(`http://localhost${path}`),
    makeRequest(body) as never,
    res as never,
  );
  return { status: res.statusCode, body: JSON.parse(res.body) as unknown };
}

function put(id: string, value: unknown) {
  return call("PUT", `/model-jobs/${id}`, { value });
}

function makeRoutes(
  overrides: {
    ensureVaultModelsFresh?: RouteContext["ensureVaultModelsFresh"];
    getAvailableOfType?: (type: string) => Promise<unknown[]>;
  } = {},
): RouteHandler {
  const dataDir = join(root, "data");
  const serverResources = new ServerResourceService({ dataDir, agentDir });
  const voiceBackendHealth = new VoiceBackendHealth({
    loadedConfig: () => storage.getConfig(),
    voiceConfig: () => storage.readVoiceConfig(),
    getAuth: async (id) => (voiceCredentials.has(id) ? { auth: { apiKey: "k" } } : undefined),
    fetchFn: async (url) => {
      if (!yuwpRunning) throw new TypeError("fetch failed");
      // Yuwp's Live Voice route answers 426 Upgrade Required to a plain GET.
      return new Response(null, { status: String(url).endsWith("/v1/realtime") ? 426 : 200 });
    },
  });
  return new RouteHandler({
    sessions: makeRouteSessions(),
    serverResources,
    storage,
    voiceBackendHealth,
    refreshModelCatalog,
    ensureVaultModelsFresh: overrides.ensureVaultModelsFresh,
    getModelCatalog: () => [SONNET, HAIKU, GEMINI, QWEN],
    modelCatalog: {
      // Pi's runtime names oMLX itself; the others fall back to the readable id.
      getProviderName: (id: string) => (id === "omlx" ? "oMLX" : prettifyProviderName(id)),
      getConnected: () => [SONNET, HAIKU, OPUS, GEMINI, QWEN],
      getAvailableOfType:
        overrides.getAvailableOfType ??
        (async (type: string) =>
          type === "image" ? [{ id: "gpt-image-2", name: "GPT Image 2", provider: "openai" }] : []),
    },
  } as unknown as RouteContext);
}

function writeSettings(settings: Record<string, unknown>): void {
  writeFileSync(join(agentDir, "settings.json"), JSON.stringify(settings));
}

async function getJob(id: string): Promise<ModelJob | undefined> {
  const { body } = await call("GET", "/model-jobs");
  return (body as ModelJobsResponse).sections
    .flatMap((section) => section.jobs)
    .find((job) => job.id === id);
}

beforeEach(() => {
  root = makeTempDir("oppi-model-jobs-");
  agentDir = join(root, "agent");
  mkdirSync(agentDir);
  refreshModelCatalog = vi.fn(async () => undefined);
  storage = new Storage(join(root, "oppi"));
  voiceCredentials = new Set();
  yuwpRunning = false;
  // Only the credentials a test grants: no environment key counts.
  vi.stubEnv("XAI_API_KEY", "");
  vi.stubEnv("OPENROUTER_API_KEY", "");
  routes = makeRoutes();
});

afterEach(() => {
  vi.unstubAllEnvs();
});

describe("GET /model-jobs", () => {
  it("answers each section's jobs from the files that hold them", async () => {
    writeFileSync(
      join(agentDir, "settings.json"),
      JSON.stringify({
        defaultProvider: "anthropic",
        defaultModel: "claude-sonnet-5-5",
        enabledModels: ["anthropic/claude-sonnet-*"],
      }),
    );
    writeFileSync(join(agentDir, "auto-name.json"), JSON.stringify({ model: HAIKU.id }));

    const { status, body } = await call("GET", "/model-jobs");

    expect(status).toBe(200);
    expect(refreshModelCatalog).toHaveBeenCalled();
    const sections = (body as ModelJobsResponse).sections;
    expect(sections.map((section) => section.id)).toEqual([
      "sessions",
      "background",
      "voice",
      "agentTools",
    ]);
    const jobs = new Map(sections.flatMap((section) => section.jobs).map((job) => [job.id, job]));

    const defaultModel = jobs.get("defaultModel");
    expect(defaultModel).toMatchObject({
      kind: "single",
      value: SONNET.id,
      valueLabel: "Claude Sonnet 5.5",
      destination: "Anthropic",
      writable: true,
    });
    // Picker models only: Opus is connected but not shown in the picker.
    expect(defaultModel?.options.map((option) => option.value)).not.toContain(OPUS.id);
    expect(defaultModel?.options.find((option) => option.value === GEMINI.id)?.destination).toBe(
      "OpenRouter → Google",
    );
    // Pi's own provider name, as Model Providers shows it.
    expect(defaultModel?.options.find((option) => option.value === QWEN.id)).toMatchObject({
      group: "oMLX",
      destination: "On this Mac",
    });
    expect(jobs.get("defaultThinking")).toMatchObject({ value: null, valueLabel: "Pi's default" });

    // A glob pattern reads as the connected models it matches.
    const picker = jobs.get("pickerModels");
    expect(picker).toMatchObject({ kind: "multi", value: [SONNET.id], valueLabel: "1 model" });
    expect(picker?.options.map((option) => option.value)).toContain(OPUS.id);

    expect(jobs.get("titlesAndSuggestions")).toMatchObject({ value: null, valueLabel: "Mixed" });
    expect(jobs.get("imageGeneration")).toMatchObject({
      kind: "info",
      writable: false,
      value: null,
      valueLabel: "1 model",
      options: [
        {
          value: "openai/gpt-image-2",
          title: "GPT Image 2",
          group: "OpenAI",
          destination: "OpenAI",
        },
      ],
    });
    expect(jobs.get("classifier")).toMatchObject({ valueLabel: "None available", options: [] });
  });

  it("labels a connected default model the picker hides from the connected list", async () => {
    writeSettings({
      defaultProvider: "anthropic",
      defaultModel: "claude-opus-5-5",
      enabledModels: [SONNET.id],
    });

    const job = await getJob("defaultModel");

    expect(job).toMatchObject({
      value: OPUS.id,
      valueLabel: "Claude Opus 5.5",
      destination: "Anthropic",
      note: "Shown in Picker leaves this model out of the session picker.",
    });
    expect(job?.options.map((option) => option.value)).not.toContain(OPUS.id);
  });

  it("names saved picker entries that match no connected model", async () => {
    writeSettings({ enabledModels: ["openai/gpt-4-retired"] });

    expect(await getJob("pickerModels")).toMatchObject({
      value: [],
      valueLabel: "No connected models",
      note: "1 saved entry matches no connected model: openai/gpt-4-retired.",
    });
  });

  it("degrades an agent tool row whose models cannot be listed", async () => {
    routes = makeRoutes({
      getAvailableOfType: async () => {
        throw new Error("credential read failed");
      },
    });

    const { status, body } = await call("GET", "/model-jobs");

    expect(status).toBe(200);
    const jobs = (body as ModelJobsResponse).sections.flatMap((section) => section.jobs);
    expect(jobs.find((job) => job.id === "imageGeneration")).toMatchObject({
      valueLabel: "Unavailable",
      options: [],
    });
    expect(jobs.find((job) => job.id === "pickerModels")).toBeDefined();
  });

  it("answers 503 while the credential vault is unavailable", async () => {
    routes = makeRoutes({
      ensureVaultModelsFresh: async () => ({
        vaultUnavailable: true,
        refreshed: false,
        error: "Vault locked",
      }),
    });

    expect(await call("GET", "/model-jobs")).toEqual({
      status: 503,
      body: { error: "Vault locked" },
    });
    expect((await put("defaultThinking", "high")).status).toBe(503);
    expect(existsSync(join(agentDir, "settings.json"))).toBe(false);
  });

  it("maps unreadable Pi settings to the Pi configuration error", async () => {
    writeFileSync(join(agentDir, "settings.json"), "{ not json");

    expect(await call("GET", "/model-jobs")).toEqual({
      status: 500,
      body: { error: "Unable to load Pi configuration" },
    });
    expect(await put("defaultThinking", "high")).toEqual({
      status: 500,
      body: { error: "Unable to update Pi configuration" },
    });
  });
});

describe("PUT /model-jobs/{id}", () => {
  it("writes the default model to Pi's settings, keeping its other keys", async () => {
    writeFileSync(join(agentDir, "settings.json"), JSON.stringify({ theme: "dark" }));

    const { status, body } = await put("defaultModel", HAIKU.id);

    expect(status).toBe(200);
    expect(body as ModelJob).toMatchObject({ id: "defaultModel", value: HAIKU.id });
    expect(settingsFile()).toEqual({
      theme: "dark",
      defaultProvider: "anthropic",
      defaultModel: "claude-haiku-5-5",
    });
  });

  it("refuses a default model that is unknown or outside the picker, and writes nothing", async () => {
    for (const value of ["anthropic/claude-nonexistent", OPUS.id]) {
      const { status, body } = await put("defaultModel", value);
      expect(status).toBe(409);
      expect((body as { error: string }).error).toContain(value);
    }
    expect(existsSync(join(agentDir, "settings.json"))).toBe(false);
  });

  it("writes the default thinking level and refuses one Pi does not have", async () => {
    expect((await put("defaultThinking", "turbo")).status).toBe(409);
    expect(existsSync(join(agentDir, "settings.json"))).toBe(false);

    const { status, body } = await put("defaultThinking", "xhigh");

    expect(status).toBe(200);
    expect(body).toMatchObject({ value: "xhigh", valueLabel: "Extra High" });
    expect(settingsFile()).toEqual({ defaultThinkingLevel: "xhigh" });
  });

  it("writes the picker list from connected models, and an empty list removes it", async () => {
    expect((await put("pickerModels", [SONNET.id, "nope/missing"])).status).toBe(409);
    expect(existsSync(join(agentDir, "settings.json"))).toBe(false);

    // Saving what the owner's glob already selects writes nothing, so the glob survives.
    const globbed = JSON.stringify({ enabledModels: ["anthropic/claude-sonnet-*"] });
    writeFileSync(join(agentDir, "settings.json"), globbed);
    const unchanged = await put("pickerModels", [SONNET.id]);
    expect(unchanged.status).toBe(200);
    expect(unchanged.body).toMatchObject({ value: [SONNET.id], valueLabel: "1 model" });
    expect(readFileSync(join(agentDir, "settings.json"), "utf8")).toBe(globbed);

    const written = await put("pickerModels", [OPUS.id, SONNET.id, OPUS.id]);
    expect(written.status).toBe(200);
    expect(settingsFile().enabledModels).toEqual(["anthropic/claude-sonnet-*", OPUS.id]);
    expect(written.body).toMatchObject({ valueLabel: "2 models" });

    const cleared = await put("pickerModels", []);
    expect(cleared.status).toBe(200);
    expect(settingsFile()).not.toHaveProperty("enabledModels");
    expect(cleared.body).toMatchObject({ value: [], valueLabel: "All models" });
  });

  it("keeps saved entries that match no connected model", async () => {
    writeSettings({ enabledModels: ["xai/grok-9:high", SONNET.id] });

    expect((await put("pickerModels", [SONNET.id, HAIKU.id])).status).toBe(200);

    expect(settingsFile().enabledModels).toEqual(["xai/grok-9:high", SONNET.id, HAIKU.id]);
  });

  it("keeps a pattern and its thinking suffix while every model it matches stays chosen", async () => {
    writeSettings({ enabledModels: ["anthropic/claude-sonnet-*:high"] });

    expect((await put("pickerModels", [SONNET.id, QWEN.id])).status).toBe(200);

    expect(settingsFile().enabledModels).toEqual(["anthropic/claude-sonnet-*:high", QWEN.id]);
  });

  it("replaces a pattern that matches an unchosen model with the chosen models it covered", async () => {
    writeSettings({ enabledModels: ["anthropic/*:high", GEMINI.id] });

    const { status, body } = await put("pickerModels", [SONNET.id, HAIKU.id, GEMINI.id]);

    expect(status).toBe(200);
    expect(settingsFile().enabledModels).toEqual([
      `${SONNET.id}:high`,
      `${HAIKU.id}:high`,
      GEMINI.id,
    ]);
    expect(body).toMatchObject({ value: [SONNET.id, HAIKU.id, GEMINI.id] });
  });

  it("keeps a replaced pattern's thinking level for models a later entry also names", async () => {
    writeSettings({ enabledModels: ["anthropic/*:high", SONNET.id] });

    expect((await put("pickerModels", [SONNET.id, HAIKU.id])).status).toBe(200);

    // Pi takes the first matching entry's thinking level, so Sonnet keeps the glob's :high.
    expect(settingsFile().enabledModels).toEqual([
      `${SONNET.id}:high`,
      `${HAIKU.id}:high`,
      SONNET.id,
    ]);
  });

  it("clears entries that match no connected model when nothing is chosen", async () => {
    writeSettings({ theme: "dark", enabledModels: ["openai/gpt-4-retired"] });

    const { status, body } = await put("pickerModels", []);

    expect(status).toBe(200);
    expect(settingsFile()).toEqual({ theme: "dark" });
    expect(body).toMatchObject({ value: [], valueLabel: "All models" });
    expect(body).not.toHaveProperty("note");
  });

  it("answers 404 for a job id that does not decode", async () => {
    expect(await call("PUT", "/model-jobs/%E0%A4%A", { value: "x" })).toEqual({
      status: 404,
      body: { error: "Model job not found" },
    });
  });

  it("writes a symlinked titles file through its link, keeping its mode", async () => {
    const target = join(root, "dotfiles-auto-name.json");
    writeFileSync(target, JSON.stringify({ note: "keep" }), { mode: 0o644 });
    symlinkSync(target, join(agentDir, "auto-name.json"));

    expect((await put("titlesAndSuggestions", HAIKU.id)).status).toBe(200);

    expect(lstatSync(join(agentDir, "auto-name.json")).isSymbolicLink()).toBe(true);
    expect(JSON.parse(readFileSync(target, "utf8"))).toEqual({ note: "keep", model: HAIKU.id });
    expect(statSync(target).mode & 0o777).toBe(0o644);
  });

  it("writes titles and suggestions together, keeping each file's other keys", async () => {
    writeFileSync(
      join(agentDir, "auto-name.json"),
      JSON.stringify({ model: HAIKU.id, note: "keep" }),
    );

    const chosen = await put("titlesAndSuggestions", OPUS.id);
    expect(chosen.status).toBe(200);
    expect(chosen.body).toMatchObject({ value: OPUS.id, valueLabel: "Claude Opus 5.5" });
    expect(pluginFile("auto-name.json")).toEqual({ model: OPUS.id, note: "keep" });
    expect(pluginFile("composer-suggestions.json")).toEqual({ model: OPUS.id });

    const automatic = await put("titlesAndSuggestions", "automatic");
    expect(automatic.status).toBe(200);
    expect(automatic.body).toMatchObject({ value: "automatic", valueLabel: "Automatic" });
    expect(pluginFile("auto-name.json")).toEqual({ note: "keep" });
    expect(pluginFile("composer-suggestions.json")).toEqual({});
  });

  it("refuses an unconnected titles model, and a file it would lose, without writing", async () => {
    expect((await put("titlesAndSuggestions", "xai/grok-9")).status).toBe(409);
    expect(existsSync(join(agentDir, "auto-name.json"))).toBe(false);

    writeFileSync(join(agentDir, "composer-suggestions.json"), "{ not json");
    const { status, body } = await put("titlesAndSuggestions", HAIKU.id);
    expect(status).toBe(409);
    expect((body as { error: string }).error).toContain("composer-suggestions.json");
    expect(existsSync(join(agentDir, "auto-name.json"))).toBe(false);
  });

  it("refuses read-only and unknown jobs and malformed bodies", async () => {
    expect((await put("imageGeneration", "openai/gpt-image-2")).status).toBe(409);
    expect((await put("nope", "x")).status).toBe(404);
    expect((await put("defaultModel", [SONNET.id])).status).toBe(400);
    expect((await call("PUT", "/model-jobs/defaultModel", { model: SONNET.id })).status).toBe(400);
  });
});

describe("Voice jobs", () => {
  const OPENROUTER_TTS =
    "openrouter/microsoft/mai-voice-2.1-flash|en-US-Harper:MAI-Voice-2.1-Flash";

  function voiceConfig(): Pick<ServerConfig, "asr" | "tts"> {
    return storage.readVoiceConfig();
  }

  function values(job: ModelJob | undefined): string[] {
    return job?.options.map((option) => option.value) ?? [];
  }

  it("offers nothing and writes nothing while no voice provider is connected or running", async () => {
    for (const id of ["speechToText", "readAloud", "liveVoice"]) {
      expect(await getJob(id)).toMatchObject({ value: null, valueLabel: "Off", options: [] });
    }
    expect((await put("speechToText", "xai")).status).toBe(409);
    expect((await put("readAloud", "xai/eve")).status).toBe(409);
    expect((await put("liveVoice", "grok-voice")).status).toBe(409);
    expect(voiceConfig()).toEqual({ asr: undefined, tts: undefined });
  });

  it("saves Speech to Text to asr, keeping Live Voice's settings and Yuwp's endpoint", async () => {
    storage.mutateConfig(() => ({
      asr: {
        provider: "http",
        sttEndpoint: "http://127.0.0.1:7936",
        sttModel: "yuwp-asr",
        language: "en",
        liveVoiceBackend: "yuwp",
      },
    }));
    voiceCredentials = new Set(["xai", "openrouter"]);

    const job = await getJob("speechToText");
    expect(job).toMatchObject({ value: "yuwp", valueLabel: "Yuwp", destination: "On this Mac" });
    expect(values(job)).toEqual([
      "yuwp",
      "xai",
      "openrouter/openai/whisper-large-v3-turbo",
      "openrouter/openai/whisper-large-v3",
    ]);
    expect(job?.options.at(-1)?.destination).toBe("OpenRouter → OpenAI");

    const saved = await put("speechToText", "openrouter/openai/whisper-large-v3-turbo");
    expect(saved).toMatchObject({
      status: 200,
      body: {
        value: "openrouter/openai/whisper-large-v3-turbo",
        valueLabel: "Whisper Large V3 Turbo",
      },
    });
    expect(voiceConfig().asr).toEqual({
      provider: "openai",
      modelProvider: "openrouter",
      sttModel: "openai/whisper-large-v3-turbo",
      sttEndpoint: "http://127.0.0.1:7936",
      language: "en",
      liveVoiceBackend: "yuwp",
    });
    // The server's loaded config, which dictation reads per socket, has the save too.
    expect(storage.getConfig().asr?.modelProvider).toBe("openrouter");

    expect((await put("speechToText", "xai")).status).toBe(200);
    // xAI reads sttEndpoint as its own endpoint.
    expect(voiceConfig().asr).toEqual({
      provider: "xai",
      sttModel: "grok-stt",
      language: "en",
      liveVoiceBackend: "yuwp",
    });
  });

  it("offers a running default Yuwp for dictation and refuses a disconnected provider", async () => {
    yuwpRunning = true;
    voiceCredentials = new Set(["openrouter"]);

    expect(values(await getJob("speechToText"))).toContain("yuwp");
    expect((await put("speechToText", "xai")).status).toBe(409);
    expect((await put("speechToText", "yuwp")).status).toBe(200);
    expect(voiceConfig().asr).toEqual({ provider: "http", sttEndpoint: "http://localhost:7936" });
  });

  it("keeps a current choice outside the options visible with a note", async () => {
    storage.mutateConfig(() => ({ tts: { provider: "xai", voice: "Ara" } }));

    expect(await getJob("readAloud")).toMatchObject({
      value: "xai/ara",
      valueLabel: "Ara",
      note: expect.stringContaining("not available"),
      options: [],
    });
  });

  it("says a working choice set outside the page works and would be replaced", async () => {
    // A keyless local speech server set with `oppi config set`, which answers.
    storage.mutateConfig(() => ({
      tts: { provider: "openai", endpoint: "http://127.0.0.1:9000/v1", model: "kokoro" },
    }));
    yuwpRunning = true;

    expect(await getJob("readAloud")).toMatchObject({
      value: "endpoint",
      valueLabel: "kokoro at http://127.0.0.1:9000",
      note: "This was set outside this page; choosing another replaces it.",
    });
  });

  it("saves Read Aloud to tts, replacing the old provider's keys", async () => {
    storage.mutateConfig(() => ({
      tts: {
        provider: "openai",
        endpoint: "http://127.0.0.1:9000/v1",
        model: "kokoro",
        sampleRate: 22_050,
        language: "en",
      },
    }));
    voiceCredentials = new Set(["xai", "openrouter"]);

    const job = await getJob("readAloud");
    expect(job).toMatchObject({ value: "endpoint", valueLabel: "kokoro at http://127.0.0.1:9000" });
    expect(values(job)).toEqual([
      "xai/eve",
      "xai/ara",
      "xai/leo",
      "xai/rex",
      "xai/sal",
      OPENROUTER_TTS,
    ]);

    expect(await put("readAloud", "xai/rex")).toMatchObject({
      status: 200,
      body: { value: "xai/rex", valueLabel: "Rex", destination: "xAI" },
    });
    expect(voiceConfig().tts).toEqual({ provider: "xai", voice: "rex", language: "en" });
    // Another xAI voice keeps a custom xAI endpoint.
    storage.mutateConfig((latest) => ({
      tts: { ...latest.tts, endpoint: "https://xai.example.com/v1" },
    }));
    expect((await put("readAloud", "xai/eve")).status).toBe(200);
    expect(voiceConfig().tts).toEqual({
      provider: "xai",
      endpoint: "https://xai.example.com/v1",
      voice: "eve",
      language: "en",
    });

    expect((await put("readAloud", OPENROUTER_TTS)).status).toBe(200);
    expect(voiceConfig().tts).toEqual({
      provider: "openai",
      modelProvider: "openrouter",
      model: "microsoft/mai-voice-2.1-flash",
      voice: "en-US-Harper:MAI-Voice-2.1-Flash",
      language: "en",
    });
    // Read aloud reads the server's loaded config per request.
    expect(storage.getConfig().tts?.model).toBe("microsoft/mai-voice-2.1-flash");
  });

  it("offers OpenRouter Live Voice while OpenRouter is connected, naming each default half", async () => {
    // The App Review server: an OpenRouter key and `liveVoiceBackend: openrouter`, no asr/tts.
    storage.mutateConfig(() => ({ asr: { liveVoiceBackend: "openrouter" } }));
    voiceCredentials = new Set(["openrouter"]);
    const OPENROUTER_OPTION = {
      value: "openrouter",
      title: "OpenRouter",
      subtitle: "Uses Speech to Text and Read Aloud when they are on OpenRouter",
      destination: "OpenRouter",
    };

    const appReview = await getJob("liveVoice");
    expect(appReview).toMatchObject({
      value: "openrouter",
      valueLabel: "OpenRouter",
      note: "Speech to Text is off, so Live Voice listens with OpenRouter's default. Read Aloud is off, so Live Voice speaks with OpenRouter's default.",
    });
    expect(appReview?.options).toEqual([OPENROUTER_OPTION]);

    expect((await put("speechToText", "openrouter/openai/whisper-large-v3")).status).toBe(200);
    expect((await put("readAloud", OPENROUTER_TTS)).status).toBe(200);
    const both = await getJob("liveVoice");
    expect(both?.options).toEqual([OPENROUTER_OPTION]);
    expect(both?.note).toBeUndefined();

    // A job on another service leaves OpenRouter offered, on its default for that half.
    voiceCredentials.add("xai");
    expect((await put("speechToText", "xai")).status).toBe(200);
    const elsewhere = await getJob("liveVoice");
    expect(values(elsewhere)).toEqual(["grok-voice", "openrouter"]);
    expect(elsewhere).toMatchObject({
      value: "openrouter",
      note: "Speech to Text is on xAI, so Live Voice listens with OpenRouter's default.",
    });

    expect((await put("liveVoice", "grok-voice")).status).toBe(200);
    expect((await getJob("liveVoice"))?.note).toBeUndefined();
  });

  it("keeps Yuwp Live Voice when Speech to Text moves to xAI and Yuwp still runs", async () => {
    // Live Voice on Yuwp only by default, through Speech to Text's Yuwp.
    storage.mutateConfig(() => ({
      asr: { provider: "http", sttEndpoint: "http://localhost:7936" },
    }));
    voiceCredentials = new Set(["xai"]);
    yuwpRunning = true;

    expect((await put("speechToText", "xai")).status).toBe(200);
    expect((await put("readAloud", "xai/rex")).status).toBe(200);
    // The default backend alone would no longer find a Yuwp, so the save names it.
    expect(voiceConfig().asr).toEqual({
      provider: "xai",
      sttModel: "grok-stt",
      liveVoiceBackend: "yuwp",
    });
    const job = await getJob("liveVoice");
    expect(job).toMatchObject({
      value: "yuwp",
      valueLabel: "Yuwp",
      destination: "On this Mac · speaks via xAI",
    });
    expect(job?.note).toBeUndefined();
    expect(values(job)).toEqual(["yuwp", "fish-realtime", "grok-voice"]);
  });

  it("refuses Grok STT while it would drop the Yuwp address Live Voice listens on", async () => {
    const asr = { provider: "http" as const, sttEndpoint: "http://studio.example:7936" };
    storage.mutateConfig(() => ({ asr }));
    voiceCredentials = new Set(["xai", "openrouter"]);
    const why =
      "Live Voice listens on Yuwp at http://studio.example:7936, which Grok STT would replace: change Live Voice first.";

    expect(await getJob("speechToText")).toMatchObject({ value: "yuwp", note: why });
    expect(await put("speechToText", "xai")).toMatchObject({
      status: 409,
      body: { error: why },
    });
    expect(voiceConfig().asr).toEqual(asr);

    // OpenRouter keeps the address, and names Yuwp for Live Voice.
    expect((await put("speechToText", "openrouter/openai/whisper-large-v3")).status).toBe(200);
    expect(voiceConfig().asr).toEqual({
      provider: "openai",
      modelProvider: "openrouter",
      sttModel: "openai/whisper-large-v3",
      sttEndpoint: "http://studio.example:7936",
      liveVoiceBackend: "yuwp",
    });

    // With Live Voice elsewhere, the address is no longer in use.
    expect((await put("liveVoice", "grok-voice")).status).toBe(200);
    expect((await getJob("speechToText"))?.note).toBeUndefined();
    expect((await put("speechToText", "xai")).status).toBe(200);
  });

  it("offers only the Live Voice backends that are ready, and names why the saved one is not", async () => {
    storage.mutateConfig(() => ({
      asr: { sttEndpoint: "http://127.0.0.1:7936", liveVoiceBackend: "fish-realtime" },
      tts: { provider: "yuwp", endpoint: "http://127.0.0.1:7938", voice: "elena" },
    }));
    voiceCredentials = new Set(["xai"]);

    const down = await getJob("liveVoice");
    expect(values(down)).toEqual(["grok-voice"]);
    expect(down).toMatchObject({
      value: "fish-realtime",
      valueLabel: "Fish Realtime",
      note: expect.stringContaining("Fish Realtime is not ready: Fish Realtime is not running"),
    });
    expect(await getJob("readAloud")).toMatchObject({
      value: "yuwp",
      options: expect.arrayContaining([expect.objectContaining({ subtitle: "Voice: elena" })]),
    });

    yuwpRunning = true;
    routes = makeRoutes();
    const up = await getJob("liveVoice");
    expect(values(up)).toEqual(["yuwp", "fish-realtime", "grok-voice"]);
    expect(up?.options[0]).toMatchObject({
      subtitle: "Listens with Yuwp; speaks with Read Aloud",
      destination: "On this Mac",
    });
    expect((await put("liveVoice", "yuwp")).status).toBe(200);
    expect(voiceConfig().asr).toEqual({
      sttEndpoint: "http://127.0.0.1:7936",
      liveVoiceBackend: "yuwp",
    });
  });
});
