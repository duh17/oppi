import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import {
  MODEL_PROVIDERS_SNAPSHOT_FILE,
  serializeModelProvidersFixture,
} from "./model-providers-fixtures.js";

interface Fixture {
  _meta: { modelCount: number; providerCount: number; endpointCount: number };
  models: Array<{ id: string; destination?: { kind: string; name: string; forwardsTo?: string } }>;
  providers: Array<{
    id: string;
    destination?: { kind: string; name: string; forwardsTo?: string };
  }>;
  customEndpointsCapability: { version: number; apis: string[] };
  credentialVaultCapability: { version: number };
  endpoints: Array<{
    id: string;
    api: string;
    baseUrl: string;
    destination?: { kind: string; name: string };
  }>;
  probeResponse: { modelIds: string[]; destination: { kind: string; name: string } };
}

function committed(): Fixture {
  return JSON.parse(readFileSync(MODEL_PROVIDERS_SNAPSHOT_FILE, "utf8")) as Fixture;
}

const VALID_DESTINATION_KINDS = new Set(["host", "network", "cloud"]);

describe("model-providers protocol fixture", () => {
  it("matches the committed protocol/model-providers.json", () => {
    // Never writes: a deliberate regeneration runs `npm run protocol:fixtures:update`.
    expect(serializeModelProvidersFixture()).toBe(
      readFileSync(MODEL_PROVIDERS_SNAPSHOT_FILE, "utf8"),
    );
  });

  it("covers host, network, and cloud destinations across models, providers, and endpoints", () => {
    const fixture = committed();
    expect(fixture._meta.modelCount).toBe(fixture.models.length);
    expect(fixture._meta.providerCount).toBe(fixture.providers.length);
    expect(fixture._meta.endpointCount).toBe(fixture.endpoints.length);

    const modelKinds = new Set(fixture.models.map((model) => model.destination?.kind));
    const providerKinds = new Set(fixture.providers.map((provider) => provider.destination?.kind));
    expect(modelKinds).toEqual(VALID_DESTINATION_KINDS);
    expect(providerKinds).toEqual(VALID_DESTINATION_KINDS);

    expect(fixture.customEndpointsCapability).toEqual({
      version: 1,
      apis: ["openai-completions", "anthropic-messages"],
    });
    expect(fixture.credentialVaultCapability).toEqual({ version: 1 });
    expect(new Set(fixture.endpoints.map((ep) => ep.api))).toEqual(
      new Set(["openai-completions", "anthropic-messages"]),
    );
    expect(fixture.probeResponse.modelIds.length).toBeGreaterThan(0);
    expect(fixture.probeResponse.destination.kind).toBe("network");
  });
});
