import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import { describe, expect, it, vi } from "vitest";
import {
  createSttProvider,
  resolveSttBearerToken,
  resolveSttProviderApiKey,
} from "../src/create-stt-provider.js";
import { DictationManager } from "../src/dictation-manager.js";
import type { DictationServerMessage } from "../src/dictation-types.js";
import {
  defaultSttModel,
  resolveAsrProvider,
  type DictationConfig,
} from "../src/dictation-types.js";
import { OpenAiSttProvider } from "../src/openai-stt-provider.js";
import { SttSessionCreateError, StreamingSttProvider } from "../src/stt-provider.js";
import { XaiSttProvider } from "../src/xai-stt-provider.js";
import { waitForCondition } from "./harness/async.js";
import { makeTempDir } from "./harness/temp-dir.js";

describe("createSttProvider", () => {
  it("keeps Yuwp session STT for http endpoints", () => {
    const provider = createSttProvider({
      sttEndpoint: "http://127.0.0.1:7936",
      sttModel: "test-model",
    });
    expect(provider).toBeInstanceOf(StreamingSttProvider);
    expect(provider.name).toBe("streaming");
  });

  it("rejects a removed provider without auth or HTTP fallback", () => {
    let authCalls = 0;
    expect(() =>
      createSttProvider(
        {
          provider: "openai-codex",
          sttEndpoint: "https://api.openai.com",
          sttModel: "test",
        } as DictationConfig,
        {
          resolveApiKey: () => {
            authCalls++;
            return "unused";
          },
        },
      ),
    ).toThrow("STT provider must be http, openai, or xai");
    expect(authCalls).toBe(0);
  });

  it("selects the OpenAI-compatible adapter for asr.provider openai", () => {
    const provider = createSttProvider(
      { provider: "openai", modelProvider: "openrouter", sttModel: "whisper-turbo" },
      {
        resolveApiKey: () => "openrouter-key",
        providerBaseUrl: () => "https://openrouter.ai/api/v1",
      },
    );
    expect(provider).toBeInstanceOf(OpenAiSttProvider);
    expect(provider.name).toBe("openai");
    expect(provider.model).toBe("whisper-turbo");
  });

  it("defers an unknown model provider to start, where it is a normal dictation error", async () => {
    const provider = createSttProvider(
      { provider: "openai", modelProvider: "missing", sttModel: "whisper-turbo" },
      { providerBaseUrl: () => undefined },
    );
    expect(provider).toBeInstanceOf(OpenAiSttProvider);
    const error = await provider.start().catch((caught: unknown) => caught);
    expect(error).toBeInstanceOf(SttSessionCreateError);
    expect(error).toMatchObject({
      category: "config",
      message: "Dictation is not set up on this server. Check its voice settings, then try again.",
    });
  });

  it("turns an unknown model provider into a fatal dictation error", async () => {
    const manager = new DictationManager(
      createSttProvider(
        { provider: "openai", modelProvider: "missing", sttModel: "whisper-turbo" },
        { providerBaseUrl: () => undefined },
      ),
    );
    const sent: DictationServerMessage[] = [];
    manager.handleControlMessage({ type: "dictation_start" }, (message) => sent.push(message));
    await waitForCondition(() => sent.length > 0, { description: "dictation_error" });
    expect(sent).toEqual([
      {
        type: "dictation_error",
        error: "Dictation is not set up on this server. Check its voice settings, then try again.",
        fatal: true,
      },
    ]);
  });

  it("reads only the fixed xai and openrouter env keys, not a derived name", () => {
    vi.stubEnv("MYHOST_API_KEY", "sk-derived");
    vi.stubEnv("OPENROUTER_API_KEY", "sk-or-env");
    try {
      expect(resolveSttProviderApiKey("myhost")).toBeUndefined();
      expect(resolveSttProviderApiKey("openrouter")).toBe("sk-or-env");
    } finally {
      vi.unstubAllEnvs();
    }
  });

  it("reads a provider's base URL from Pi: models.json override first, else its default", async () => {
    const dir = makeTempDir("oppi-stt-models-");
    const authPath = join(dir, "auth.json");
    const modelsPath = join(dir, "models.json");
    const builtin = await ModelRuntime.create({ authPath, modelsPath, refreshOnCreate: false });
    expect(builtin.getProvider("openrouter")?.baseUrl).toBe("https://openrouter.ai/api/v1");

    writeFileSync(
      modelsPath,
      JSON.stringify({
        providers: { openrouter: { baseUrl: "http://openrouter.oppi.internal/api/v1" } },
      }),
    );
    const overridden = await ModelRuntime.create({ authPath, modelsPath, refreshOnCreate: false });
    expect(overridden.getProvider("openrouter")?.baseUrl).toBe(
      "http://openrouter.oppi.internal/api/v1",
    );
    expect(
      createSttProvider(
        { provider: "openai", modelProvider: "openrouter", sttModel: "whisper-turbo" },
        {
          resolveApiKey: () => "openrouter-key",
          providerBaseUrl: (id) => overridden.getProvider(id)?.baseUrl,
        },
      ),
    ).toBeInstanceOf(OpenAiSttProvider);
  });

  it("selects xAI for asr.provider xai", () => {
    const provider = createSttProvider(
      { provider: "xai", sttModel: "grok-stt" },
      { resolveApiKey: () => "xai-test" },
    );
    expect(provider).toBeInstanceOf(XaiSttProvider);
    expect(provider.name).toBe("xai");
  });

  it("prefers ModelRuntime.getAuth bearers, including OAuth access tokens", async () => {
    const seen: string[] = [];
    await expect(
      resolveSttBearerToken("xai", {
        getAuth: async (providerId) => {
          seen.push(providerId);
          return { auth: { apiKey: "oauth-access" } };
        },
        fallback: () => "should-not-use",
      }),
    ).resolves.toBe("oauth-access");
    expect(seen).toEqual(["xai"]);
  });

  it("uses the credential fallback when Pi auth is unavailable", async () => {
    await expect(
      resolveSttBearerToken("xai", {
        getAuth: async () => {
          throw new Error("unavailable");
        },
        fallback: () => "xai-key",
      }),
    ).resolves.toBe("xai-key");
  });

  it("only infers xAI from a vendor hostname; other endpoints use the HTTP session contract", () => {
    expect(resolveAsrProvider({ sttEndpoint: "https://api.x.ai" })).toBe("xai");
    expect(resolveAsrProvider({ sttEndpoint: "https://api.openai.com" })).toBe("http");
    expect(resolveAsrProvider({ provider: "http", sttEndpoint: "https://api.x.ai" })).toBe("http");
  });

  it("defaults an openai model per host and leaves Yuwp its own", () => {
    expect(defaultSttModel("openai", "openrouter")).toBe("openai/whisper-large-v3-turbo");
    expect(defaultSttModel("openai", "openai")).toBe("whisper-1");
    expect(defaultSttModel("http", undefined)).toBe("mlx-community/Qwen3-ASR-1.7B-bf16");
  });
});
