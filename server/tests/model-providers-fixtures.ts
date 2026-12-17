import resolvePath from "node:path";

import type { ProviderAuthProviderStatus } from "../src/provider-auth/types.js";
import type { ModelInfo } from "../src/types/protocol.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/model-providers.json`: the shapes `GET /models` and
 * `GET /provider-auth/status` answer, including `destination { kind, name, forwardsTo? }`.
 *
 * Only this serializer defines the bytes. The server test rebuilds it in memory
 * and compares against the committed file; `npm run protocol:fixtures:update`
 * is what writes it. Apple `ModelCodableTests` decodes every example.
 */

export const MODEL_PROVIDERS_SNAPSHOT_FILE = resolvePath.join(PROTOCOL_DIR, "model-providers.json");

export const MODEL_PROVIDERS_FIXTURE_DESCRIPTION =
  "Canonical GET /models and GET /provider-auth/status payloads including destination { kind: host | network | cloud, name, forwardsTo?: modelHost }. Built by server/tests/model-providers-fixtures.ts; server/tests/model-providers-fixtures.test.ts fails when the committed bytes differ, and Apple ModelCodableTests decodes every example.";

export interface ModelProvidersFixturePayload {
  models: ModelInfo[];
  providers: ProviderAuthProviderStatus[];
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
      },
      {
        id: "omlx",
        name: "oMLX",
        supportsApiKey: true,
        authenticated: true,
        credentialType: "api_key",
        destination: { kind: "host", name: "This server" },
      },
      {
        id: "studio-lan",
        name: "Mac Studio",
        supportsApiKey: true,
        authenticated: true,
        credentialType: "api_key",
        destination: { kind: "network", name: "mac-studio.local" },
      },
    ],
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
        },
        ...payload,
      },
      null,
      2,
    ) + "\n"
  );
}
