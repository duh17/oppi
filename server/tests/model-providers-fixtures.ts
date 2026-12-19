import resolvePath from "node:path";

import { signInPresentationForProvider } from "../src/provider-auth/sign-in-presentation.js";
import type {
  ProviderAuthProviderStatus,
  ProviderLocalSection,
} from "../src/provider-auth/types.js";
import type {
  CredentialVaultCapability,
  CustomEndpointsCapability,
  ModelEndpoint,
  ModelInfo,
  ProbeModelEndpointResponse,
} from "../src/types/protocol.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/model-providers.json`: the shapes `GET /models`, `GET /provider-auth/status` (with
 * `?endpoints=1`, its `providers` with capability tags and suggestions, and `local`), `capabilities.customEndpoints`, `capabilities.credentialVault`, `GET /model-endpoints`, and
 * `POST /model-endpoints/probe` answer, including `destination { kind, name, forwardsTo? }`.
 *
 * Only this serializer defines the bytes. The server test rebuilds it in memory
 * and compares against the committed file; `npm run protocol:fixtures:update`
 * is what writes it. Apple `ModelCodableTests` decodes every example.
 */

export const MODEL_PROVIDERS_SNAPSHOT_FILE = resolvePath.join(PROTOCOL_DIR, "model-providers.json");

export const MODEL_PROVIDERS_FIXTURE_DESCRIPTION =
  "Canonical GET /models, GET /provider-auth/status (?endpoints=1 adds providers' capabilities and suggested, and local), capabilities.customEndpoints, capabilities.credentialVault, GET /model-endpoints, and POST /model-endpoints/probe payloads including destination { kind: host | network | cloud, name, forwardsTo?: modelHost }. Built by server/tests/model-providers-fixtures.ts; server/tests/model-providers-fixtures.test.ts fails when the committed bytes differ, and Apple ModelCodableTests decodes every example.";

export interface ModelProvidersFixturePayload {
  models: ModelInfo[];
  providers: ProviderAuthProviderStatus[];
  local: ProviderLocalSection;
  customEndpointsCapability: CustomEndpointsCapability;
  credentialVaultCapability: CredentialVaultCapability;
  endpoints: ModelEndpoint[];
  probeResponse: ProbeModelEndpointResponse;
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
      },
      {
        id: "omlx/qwen4-35b-a3b",
        name: "Qwen4 35B A3B",
        provider: "omlx",
        contextWindow: 131_072,
        authKind: "local",
        destination: { kind: "host", name: "This server" },
      },
      {
        id: "studio-lan/qwen4-35b-a3b",
        name: "Qwen4 35B A3B",
        provider: "studio-lan",
        contextWindow: 131_072,
        authKind: "apiKey",
        destination: { kind: "network", name: "mac-studio.local" },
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
        // Sign in with ChatGPT as a host on the phone offers it: no server browser, the loopback
        // redirect answered on the phone, and the wording OpenAI's terms require.
        id: "openai",
        name: "OpenAI",
        supportsApiKey: true,
        oauth: {
          flowType: "oauth",
          supportsServerBrowserLaunch: false,
          supportsPhoneBrowserLaunch: true,
          supportsManualCodeInput: true,
          mayPromptForInput: true,
          phoneLoopbackCallback: true,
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
    customEndpointsCapability: {
      version: 1,
      apis: ["openai-completions", "anthropic-messages"],
    },
    credentialVaultCapability: { version: 1 },
    endpoints: [
      {
        id: "mac-studio-omlx",
        name: "Mac Studio oMLX",
        api: "openai-completions",
        baseUrl: "https://mac-studio.example.ts.net:8444/v1",
        models: [
          {
            id: "qwen4-35b-a3b",
            name: "Qwen4 35B A3B",
            contextWindow: 131_072,
            maxTokens: 16_384,
            reasoning: true,
          },
        ],
        compat: {
          thinkingFormat: "chat-template",
          maxTokensField: "max_tokens",
        },
        hasApiKey: false,
        destination: { kind: "network", name: "mac-studio.example.ts.net" },
      },
      {
        id: "anthropic-gateway",
        name: "Anthropic Gateway",
        api: "anthropic-messages",
        baseUrl: "https://gateway.example.com/v1",
        models: [{ id: "claude-custom-1" }],
        hasApiKey: true,
        destination: { kind: "cloud", name: "gateway.example.com" },
      },
    ],
    probeResponse: {
      modelIds: ["qwen4-35b-a3b", "llama-4-8b"],
      destination: { kind: "network", name: "mac-studio.example.ts.net" },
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
          source: "server/src/types/protocol.ts, server/src/provider-auth/types.ts",
          modelCount: payload.models.length,
          providerCount: payload.providers.length,
          endpointCount: payload.endpoints.length,
        },
        ...payload,
      },
      null,
      2,
    ) + "\n"
  );
}
