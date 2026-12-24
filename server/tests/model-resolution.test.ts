import { describe, expect, it } from "vitest";

import { modelCandidatesFromRegistry, stripModelThinkingLevel } from "../src/model-resolution.js";
import { destinationForProvider, endpointHost } from "../src/shared/provider-destination.js";

describe("local model candidates", () => {
  // Models without credentials are not "available", but a model served from this machine
  // needs none, so it is still offered as a local candidate.
  function registryWith(baseUrl: string) {
    const model = { provider: "lab", id: "tiny", name: "Tiny", baseUrl };
    return { getAvailable: () => [], getAll: () => [model] } as unknown as Parameters<
      typeof modelCandidatesFromRegistry
    >[0];
  }

  it.each(["http://localhost:8080/v1", "http://127.0.0.1:8080/v1", "http://[::1]:8080/v1"])(
    "offers an unavailable model served from loopback as local: %s",
    (baseUrl) => {
      const candidates = modelCandidatesFromRegistry(registryWith(baseUrl));
      expect(candidates.map((c) => [c.canonicalId, c.authKind])).toEqual([["lab/tiny", "local"]]);
    },
  );

  it("does not offer an unavailable model served from another host", () => {
    expect(modelCandidatesFromRegistry(registryWith("http://models.example.com/v1"))).toEqual([]);
  });
});

describe("model candidates", () => {
  const SONNET = { provider: "anthropic", id: "claude-sonnet-4", name: "Claude Sonnet 4" };
  const OPUS = { provider: "anthropic", id: "claude-opus-4", name: "Claude Opus 4" };
  const GPT = { provider: "openai", id: "gpt-5.3-codex", name: "GPT-5.3 Codex" };
  const MINI = { provider: "openai", id: "gpt-5.3-mini", name: "GPT-5.3 Mini" };
  const registryWith = (...models: object[]) =>
    ({
      getAvailable: () => models,
      getAll: () => models,
    }) as unknown as Parameters<typeof modelCandidatesFromRegistry>[0];
  const ids = (patterns?: string[]) =>
    modelCandidatesFromRegistry(registryWith(SONNET, OPUS, GPT, MINI), patterns).map(
      (candidate) => candidate.canonicalId,
    );

  it("scopes only the providers enabledModels patterns name", () => {
    expect(ids(["anthropic/*sonnet*"])).toEqual([
      "anthropic/claude-sonnet-4",
      "openai/gpt-5.3-codex",
      "openai/gpt-5.3-mini",
    ]);
  });

  it("names a provider by a bare pattern that matches one of its models", () => {
    expect(ids(["claude-sonnet-4"])).toEqual([
      "anthropic/claude-sonnet-4",
      "openai/gpt-5.3-codex",
      "openai/gpt-5.3-mini",
    ]);
  });

  it("names a provider by its prefix even when no model matches", () => {
    expect(ids(["openai/retired-*"])).toEqual([
      "anthropic/claude-sonnet-4",
      "anthropic/claude-opus-4",
    ]);
  });

  it("shows every model of a provider no pattern names", () => {
    expect(ids(["anthropic/*"])).toEqual([
      "anthropic/claude-sonnet-4",
      "anthropic/claude-opus-4",
      "openai/gpt-5.3-codex",
      "openai/gpt-5.3-mini",
    ]);
  });
});

describe("model thinking-level suffixes", () => {
  it("round-trips max without treating it as part of the model id", () => {
    expect(stripModelThinkingLevel("ds4/deepseek-v4-flash:max")).toEqual({
      model: "ds4/deepseek-v4-flash",
      thinkingLevel: "max",
    });
  });

  it("keeps unsupported suffixes in the model query", () => {
    expect(stripModelThinkingLevel("ds4/deepseek-v4-flash:turbo")).toEqual({
      model: "ds4/deepseek-v4-flash:turbo",
    });
  });
});

describe("endpoint host", () => {
  // Apps ask again when this changes, so a path, port or scheme on the same host must not.
  it.each([
    ["https://api.acme.example/v1", "api.acme.example"],
    ["http://API.acme.example:8443/v2/chat", "api.acme.example"],
    ["http://192.168.1.20:8000/v1", "192.168.1.20"],
    ["http://127.0.0.1:8444/v1", "localhost"],
    ["http://localhost:11434", "localhost"],
    ["http://[::1]:11434/v1", "localhost"],
    ["https://127.example.com", "127.example.com"],
    ["wss://proxy.example.com/v1/stt", "proxy.example.com"],
    ["https://bedrock-runtime.us-east-1.amazonaws.com", "bedrock-runtime.amazonaws.com"],
    ["https://bedrock-runtime-fips.us-gov-west-1.amazonaws.com", "bedrock-runtime.amazonaws.com"],
    ["https://{location}-aiplatform.googleapis.com", undefined],
    ["", undefined],
    [undefined, undefined],
    ["not a url", undefined],
  ])("%s is served from %s", (baseUrl, host) => {
    expect(endpointHost(baseUrl)).toBe(host);
  });
});

describe("destination classification", () => {
  it.each(["http://127.0.0.1:8444/v1", "http://localhost:8080/v1", "http://[::1]:11434/v1"])(
    "classifies loopback endpoints as host: %s",
    (baseUrl) => {
      expect(destinationForProvider("omlx", { providerName: "oMLX", baseUrl })).toEqual({
        kind: "host",
        name: "This server",
      });
    },
  );

  it("classifies OpenRouter as a cloud service that forwards to the model host", () => {
    expect(destinationForProvider("openrouter", { providerName: "OpenRouter" })).toEqual({
      kind: "cloud",
      name: "OpenRouter",
      forwardsTo: "modelHost",
    });
  });

  it("classifies other cloud providers with their display name", () => {
    expect(destinationForProvider("anthropic")).toEqual({
      kind: "cloud",
      name: "Anthropic",
    });
    expect(
      destinationForProvider("custom-cloud", {
        providerName: "Acme AI",
        baseUrl: "https://api.acme.example/v1",
      }),
    ).toEqual({
      kind: "cloud",
      name: "Acme AI",
    });
  });
});
