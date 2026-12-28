import resolvePath from "node:path";

import { signInPresentationForProvider } from "../src/shared/provider-sign-in-presentation.js";
import type {
  ProviderAdding,
  ProviderAuthProviderStatus,
  ProviderLocalSection,
} from "../src/provider-auth/types.js";
import type { ModelInfo, SideModel } from "../src/shared/types/protocol.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/model-providers.json`: the shapes `GET /models`, `GET /provider-auth/status` (with
 * `?endpoints=1`, its `providers` with capability tags and suggestions, `local`, and what a host with
 * `capabilities.providerSignIn` adds) answer,
 * including `destination { kind, name, forwardsTo? }` a model's `endpointHost`, and the `sideModels` plugins are set to use.
 *
 * Only this serializer defines the bytes. The server test rebuilds it in memory
 * and compares against the committed file; `npm run protocol:fixtures:update`
 * is what writes it. Apple `ModelCodableTests` decodes every example.
 */

export const MODEL_PROVIDERS_SNAPSHOT_FILE = resolvePath.join(PROTOCOL_DIR, "model-providers.json");

export const MODEL_PROVIDERS_FIXTURE_DESCRIPTION =
  "Canonical GET /models and GET /provider-auth/status (?endpoints=1 adds providers' capabilities and suggested, and local; a host with capabilities.providerSignIn adds signIn, needsSignIn, signInNote and adding) payloads including destination { kind: host | network | cloud, name, forwardsTo?: modelHost } each model's endpointHost, and sideModels. Built by server/tests/model-providers-fixtures.ts; server/tests/model-providers-fixtures.test.ts fails when the committed bytes differ, and Apple ModelCodableTests decodes every example.";

export interface ModelProvidersFixturePayload {
  models: ModelInfo[];
  sideModels: SideModel[];
  providers: ProviderAuthProviderStatus[];
  local: ProviderLocalSection;
  /** Only a host with `capabilities.providerSignIn` sends it, with `signIn` on what it offers. */
  adding: ProviderAdding;
}

export function buildModelProvidersFixture(): ModelProvidersFixturePayload {
  return {
    models: [
      {
        id: "anthropic/claude-sonnet-5-5",
        name: "Claude Sonnet 5.5",
        provider: "anthropic",
        contextWindow: 200_000,
        authKind: "apiKey",
        thinkingLevels: ["off", "low", "medium", "high"],
        isDefault: true,
        destination: { kind: "cloud", name: "Anthropic" },
        endpointHost: "api.anthropic.com",
      },
      {
        id: "openrouter/anthropic/claude-sonnet-4.6",
        name: "Anthropic: Claude Sonnet 4.6",
        provider: "openrouter",
        contextWindow: 200_000,
        authKind: "apiKey",
        thinkingLevels: ["off", "low", "medium", "high"],
        destination: {
          kind: "cloud",
          name: "OpenRouter",
          forwardsTo: "modelHost",
        },
        endpointHost: "openrouter.ai",
      },
      {
        id: "omlx/qwen4-35b-a3b",
        name: "Qwen4 35B A3B",
        provider: "omlx",
        contextWindow: 131_072,
        authKind: "local",
        destination: { kind: "host", name: "This server" },
        endpointHost: "localhost",
      },
      {
        id: "studio-lan/qwen4-35b-a3b",
        name: "Qwen4 35B A3B",
        provider: "studio-lan",
        contextWindow: 131_072,
        authKind: "apiKey",
        shown: false,
        formerIds: ["compatible-endpoint/qwen4-35b-a3b"],
        destination: { kind: "network", name: "mac-studio.local" },
        endpointHost: "mac-studio.local",
      },
    ],
    sideModels: [
      {
        use: "titles",
        provider: "anthropic",
        name: "Anthropic",
        host: "api.anthropic.com",
        destination: { kind: "cloud", name: "Anthropic" },
      },
      {
        use: "suggestions",
        provider: "omlx",
        name: "Omlx",
        host: "localhost",
        destination: { kind: "host", name: "This server" },
      },
    ],
    providers: [
      {
        id: "anthropic",
        name: "Anthropic",
        supportsApiKey: true,
        authenticated: true,
        credentialType: "api_key",
        destination: { kind: "cloud", name: "Anthropic" },
        capabilities: [{ kind: "chat", label: "Chat" }],
        suggested: true,
      },
      {
        // Sign in with ChatGPT: the wording OpenAI's terms require.
        id: "openai",
        name: "OpenAI",
        supportsApiKey: true,
        oauth: {
          flowType: "oauth",
          supportsServerBrowserLaunch: false,
          supportsPhoneBrowserLaunch: true,
          supportsManualCodeInput: true,
          mayPromptForInput: true,
          presentation: signInPresentationForProvider("openai"),
        },
        authenticated: true,
        credentialType: "oauth",
        destination: { kind: "cloud", name: "OpenAI" },
        capabilities: [
          { kind: "chat", label: "Chat" },
          { kind: "image", label: "Image" },
          { kind: "classifier", label: "Classifier" },
          { kind: "voice", label: "Voice" },
        ],
        suggested: true,
      },
      {
        id: "openrouter",
        name: "OpenRouter",
        supportsApiKey: true,
        authenticated: false,
        destination: {
          kind: "cloud",
          name: "OpenRouter",
          forwardsTo: "modelHost",
        },
        suggested: true,
      },
      {
        // A models.json provider whose key is in models.json, its endpoint answering.
        id: "omlx",
        name: "oMLX",
        supportsApiKey: true,
        authenticated: true,
        configuredAuth: { source: "models_json" },
        endpointStatus: {
          state: "running",
          modelCount: 4,
          unlistedModelIds: ["gemma-4-12b"],
          checkedAt: 1_765_000_000_000,
        },
        destination: { kind: "host", name: "This server" },
        capabilities: [{ kind: "chat", label: "Chat" }],
      },
      {
        // A models.json provider keyed by an environment variable, its endpoint down.
        id: "studio-lan",
        name: "Mac Studio",
        supportsApiKey: true,
        authenticated: true,
        configuredAuth: { source: "environment", label: "STUDIO_LAN_API_KEY" },
        endpointStatus: { state: "unreachable", checkedAt: 1_765_000_000_000 },
        destination: { kind: "network", name: "mac-studio.local" },
      },
      {
        // A key run by a models.json command: never probed, since Pi runs the command synchronously.
        id: "lan-proxy",
        name: "Lan Proxy",
        supportsApiKey: true,
        authenticated: true,
        configuredAuth: { source: "models_json_command" },
        // From a host with `capabilities.providerSignIn`: why there is no `signIn`.
        signInNote: "Sign in to it on the computer: one of its models has another address.",
        destination: { kind: "network", name: "proxy.lan" },
      },
      {
        // A models.json provider whose endpoint's first probe is still running.
        id: "lab-box",
        name: "Lab Box",
        supportsApiKey: true,
        authenticated: true,
        configuredAuth: { source: "models_json" },
        endpointStatus: { state: "checking" },
        destination: { kind: "network", name: "lab.lan" },
      },
      {
        // An endpoint that answered without a model list (the key was refused).
        id: "gateway",
        name: "Gateway",
        supportsApiKey: true,
        authenticated: true,
        credentialType: "api_key",
        endpointStatus: { state: "error", httpStatus: 401, checkedAt: 1_765_000_000_000 },
        destination: { kind: "cloud", name: "gateway.example.com" },
        // From a host with `capabilities.providerSignIn`: what to sign in to again, and where its key goes.
        needsSignIn: true,
        signIn: {
          place: { id: "p_garden", title: "Garden" },
          kind: "acme.providers.gateway",
          thing: "t_gateway",
          address: "https://gateway.example.com/v1",
        },
      },
    ],
    local: {
      title: "On this Mac",
      services: [
        {
          id: "http://127.0.0.1:7936",
          name: "Yuwp",
          state: "ready",
          serves: ["Dictation", "Read aloud", "Live Voice"],
          capabilities: [{ kind: "voice", label: "Voice" }],
        },
        {
          id: "http://127.0.0.1:7939",
          name: "Fish Realtime",
          state: "unreachable",
          serves: ["Live Voice"],
          detail: "Fish Realtime is not running at http://127.0.0.1:7939 (connect ECONNREFUSED).",
          capabilities: [{ kind: "voice", label: "Voice" }],
        },
      ],
    },
    adding: {
      place: { id: "p_garden", title: "Garden" },
      providers: [
        {
          id: "openrouter",
          name: "OpenRouter",
          supportsApiKey: true,
          oauth: {
            flowType: "oauth",
            supportsServerBrowserLaunch: false,
            supportsPhoneBrowserLaunch: true,
            supportsManualCodeInput: true,
            mayPromptForInput: true,
          },
          authenticated: false,
          suggested: true,
          signIn: { place: { id: "p_garden", title: "Garden" }, kind: "acme.providers.openrouter" },
        },
      ],
    },
  };
}

export function serializeModelProvidersFixture(): string {
  const payload = buildModelProvidersFixture();
  return (
    JSON.stringify(
      {
        _meta: {
          description: MODEL_PROVIDERS_FIXTURE_DESCRIPTION,
          source: "server/src/shared/types/protocol.ts, server/src/provider-auth/types.ts",
          modelCount: payload.models.length,
          providerCount: payload.providers.length,
        },
        ...payload,
      },
      null,
      2,
    ) + "\n"
  );
}
