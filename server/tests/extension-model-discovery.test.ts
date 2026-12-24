import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  readdirSync,
  utimesSync,
  writeFileSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, describe, expect, it, vi } from "vitest";
import {
  ModelRegistry,
  ModelRuntime,
  type LoadExtensionsResult,
  type ProviderConfig,
} from "@earendil-works/pi-coding-agent";
import type { Provider } from "@earendil-works/pi-ai";

import {
  defaultProviderQuotaAdapters,
  fetchProviderQuotas,
  quotaAdaptersForProviders,
} from "../src/provider-quota/index.js";
import { providerPromptSections } from "../src/prompt-sections.js";
import {
  applyPendingProviderRegistrations,
  ExtensionProviderCatalog,
  extensionDiscoveryFingerprint,
  type ProviderRegistrationTarget,
} from "../src/extension-model-discovery.js";

// ─── applyPendingProviderRegistrations (unit) ───

function makeExtensionsResult(
  pending: Array<{ name: string; config: ProviderConfig; extensionPath: string }> = [],
  native: Array<{ provider: Provider; extensionPath: string }> = [],
): LoadExtensionsResult {
  return {
    extensions: [],
    errors: [],
    runtime: {
      pendingProviderRegistrations: pending,
      pendingNativeProviderRegistrations: native,
    },
  } as unknown as LoadExtensionsResult;
}

function makeTarget(
  overrides: Partial<ProviderRegistrationTarget> = {},
): ProviderRegistrationTarget & {
  registerProvider: ReturnType<typeof vi.fn>;
  registerNativeProvider: ReturnType<typeof vi.fn>;
} {
  return {
    registerProvider: vi.fn(),
    registerNativeProvider: vi.fn(),
    ...overrides,
  };
}

const CONFIG = { models: [] } as unknown as ProviderConfig;

describe("applyPendingProviderRegistrations", () => {
  it("registers queued providers and clears the queue", () => {
    const target = makeTarget();
    const result = makeExtensionsResult([
      { name: "kiro", config: CONFIG, extensionPath: "kiro.ts" },
      { name: "antigravity", config: CONFIG, extensionPath: "antigravity.ts" },
    ]);

    const applied = applyPendingProviderRegistrations(target, result);

    expect(target.registerProvider).toHaveBeenCalledTimes(2);
    expect(target.registerProvider).toHaveBeenCalledWith("kiro", CONFIG);
    expect(target.registerProvider).toHaveBeenCalledWith("antigravity", CONFIG);
    expect(applied.registeredProviderIds).toEqual(["kiro", "antigravity"]);
    expect(applied.diagnostics).toEqual([]);
    // Queue cleared so a later runner bind does not re-apply.
    expect(result.runtime.pendingProviderRegistrations).toEqual([]);
  });

  it("registers native providers by their provider id", () => {
    const target = makeTarget();
    const provider = { id: "native-prov" } as unknown as Provider;
    const result = makeExtensionsResult([], [{ provider, extensionPath: "native.ts" }]);

    const applied = applyPendingProviderRegistrations(target, result);

    expect(target.registerNativeProvider).toHaveBeenCalledWith(provider);
    expect(applied.registeredProviderIds).toEqual(["native-prov"]);
    expect(result.runtime.pendingNativeProviderRegistrations).toEqual([]);
  });

  it("isolates a throwing registration and continues with the rest", () => {
    const target = makeTarget({
      registerProvider: vi.fn().mockImplementation((name: string) => {
        if (name === "broken") throw new Error("bad provider");
      }),
    });
    const result = makeExtensionsResult([
      { name: "broken", config: CONFIG, extensionPath: "broken.ts" },
      { name: "good", config: CONFIG, extensionPath: "good.ts" },
    ]);

    const applied = applyPendingProviderRegistrations(target, result);

    expect(applied.registeredProviderIds).toEqual(["good"]);
    expect(applied.diagnostics).toEqual([{ extensionPath: "broken.ts", message: "bad provider" }]);
    // Both entries are still drained from the queue.
    expect(result.runtime.pendingProviderRegistrations).toEqual([]);
  });

  it("returns empty results when nothing is pending", () => {
    const target = makeTarget();
    const applied = applyPendingProviderRegistrations(target, makeExtensionsResult());

    expect(applied.registeredProviderIds).toEqual([]);
    expect(applied.diagnostics).toEqual([]);
    expect(target.registerProvider).not.toHaveBeenCalled();
    expect(target.registerNativeProvider).not.toHaveBeenCalled();
  });
});

/** One-shot catalog sync: nothing outlives the call, so the discovery root goes with it. */
async function discoverExtensionProviders(
  runtime: ConstructorParameters<typeof ExtensionProviderCatalog>[0],
  options: ConstructorParameters<typeof ExtensionProviderCatalog>[1],
) {
  const catalog = new ExtensionProviderCatalog(runtime, options);
  return await catalog.sync({ force: true }).finally(() => catalog.dispose());
}

// ─── ExtensionProviderCatalog one-shot sync (integration with a real fixture extension) ───

describe("ExtensionProviderCatalog one-shot sync", () => {
  const tempDirs: string[] = [];

  function makeTempDir(prefix: string): string {
    const dir = mkdtempSync(join(tmpdir(), prefix));
    tempDirs.push(dir);
    return dir;
  }

  afterEach(() => {
    for (const dir of tempDirs.splice(0)) {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  function setupAgentDir(extensionSource: string): { cwd: string; agentDir: string } {
    const cwd = makeTempDir("oppi-ext-disc-cwd-");
    const agentDir = makeTempDir("oppi-ext-disc-agent-");
    mkdirSync(join(agentDir, "extensions"), { recursive: true });
    writeFileSync(join(agentDir, "auth.json"), "{}", "utf-8");
    writeFileSync(join(agentDir, "models.json"), "{}", "utf-8");
    writeFileSync(join(agentDir, "extensions", "test-provider.ts"), extensionSource, "utf-8");
    return { cwd, agentDir };
  }

  const STATIC_PROVIDER_EXTENSION = `
export default function (pi) {
  pi.registerProvider("testprov", {
    name: "Test Provider",
    api: "openai-completions",
    baseUrl: "https://api.test.local/v1",
    apiKey: "test-key",
    models: [
      {
        id: "test-model",
        name: "Test Model",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 100000,
        maxTokens: 8000,
      },
    ],
  });
}
`;

  it("registers a global extension's static provider onto the model runtime", async () => {
    const { cwd, agentDir } = setupAgentDir(STATIC_PROVIDER_EXTENSION);
    const modelRuntime = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });

    const result = await discoverExtensionProviders(modelRuntime, { cwd, agentDir });

    expect(result.registeredProviderIds).toContain("testprov");
    const registry = new ModelRegistry(modelRuntime);
    const ids = registry.getAll().map((model) => `${model.provider}/${model.id}`);
    expect(ids).toContain("testprov/test-model");
    // apiKey-backed extension provider passes checkAuth, so it is also
    // surfaced to the auth-gated picker catalog.
    const available = registry.getAvailable().map((model) => `${model.provider}/${model.id}`);
    expect(available).toContain("testprov/test-model");
  });

  it("registers an OAuth-only provider but keeps it out of the auth-gated picker until credentialed", async () => {
    // Pins the known limitation both reviewers flagged: an OAuth-only extension
    // provider with no stored credential is registered (getAll) but excluded from
    // getAvailable(), so it does not reach the picker until the user authenticates.
    const oauthExtension = `
export default function (pi) {
  pi.registerProvider("oauthprov", {
    name: "OAuth Provider",
    api: "openai-completions",
    baseUrl: "https://api.test.local/v1",
    oauth: {
      name: "oauthprov",
      login: async () => ({ accessToken: "token" }),
      refreshToken: async (creds) => creds,
      getApiKey: (creds) => creds.accessToken,
    },
    models: [
      {
        id: "oauth-model",
        name: "OAuth Model",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 100000,
        maxTokens: 8000,
      },
    ],
  });
}
`;
    const { cwd, agentDir } = setupAgentDir(oauthExtension);
    const modelRuntime = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });

    const result = await discoverExtensionProviders(modelRuntime, { cwd, agentDir });

    expect(result.registeredProviderIds).toContain("oauthprov");
    const registry = new ModelRegistry(modelRuntime);
    const all = registry.getAll().map((model) => `${model.provider}/${model.id}`);
    expect(all).toContain("oauthprov/oauth-model");
    // No stored credential -> not configured -> hidden from the auth-gated picker.
    const available = registry.getAvailable().map((model) => `${model.provider}/${model.id}`);
    expect(available).not.toContain("oauthprov/oauth-model");
  });

  it("survives an extension that throws during registration", async () => {
    const throwing = `
export default function (pi) {
  pi.registerProvider("broken", {
    models: "not-an-array",
  });
}
`;
    const { cwd, agentDir } = setupAgentDir(throwing);
    const modelRuntime = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });

    // Must not throw; the broken extension is reported, not fatal.
    const result = await discoverExtensionProviders(modelRuntime, { cwd, agentDir });
    expect(result.registeredProviderIds).not.toContain("broken");
  });

  it("returns no providers when there are no extensions", async () => {
    const cwd = makeTempDir("oppi-ext-disc-cwd-");
    const agentDir = makeTempDir("oppi-ext-disc-agent-");
    writeFileSync(join(agentDir, "auth.json"), "{}", "utf-8");
    writeFileSync(join(agentDir, "models.json"), "{}", "utf-8");
    const modelRuntime = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });

    const result = await discoverExtensionProviders(modelRuntime, { cwd, agentDir });

    expect(result.registeredProviderIds).toEqual([]);
  });
});

function staticProviderExtension(
  providerId: string,
  modelId: string,
  quotaDeclaration = "",
): string {
  return `
export default function (pi) {
  pi.registerProvider(${JSON.stringify(providerId)}, {
    name: ${JSON.stringify(providerId)},
    api: "openai-completions",
    baseUrl: "https://api.test.local/v1",
    apiKey: "test-key",
    models: [
      {
        id: ${JSON.stringify(modelId)},
        name: ${JSON.stringify(modelId)},
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 100000,
        maxTokens: 8000,
      },
    ],
  });
  ${quotaDeclaration}
}
`;
}

function modelIds(runtime: ModelRuntime): string[] {
  return new ModelRegistry(runtime).getAll().map((model) => `${model.provider}/${model.id}`);
}

describe("ExtensionProviderCatalog", () => {
  const tempDirs: string[] = [];
  const catalogs: ExtensionProviderCatalog[] = [];

  function makeTempDir(prefix: string): string {
    const dir = mkdtempSync(join(tmpdir(), prefix));
    tempDirs.push(dir);
    return dir;
  }

  afterEach(async () => {
    await Promise.all(catalogs.splice(0).map((catalog) => catalog.dispose()));
    for (const dir of tempDirs.splice(0)) {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  async function setupCatalog(
    extensionSource?: string,
    auth: Record<string, unknown> = {},
  ): Promise<{
    cwd: string;
    agentDir: string;
    runtime: ModelRuntime;
    catalog: ExtensionProviderCatalog;
    extensionsDir: string;
  }> {
    const cwd = makeTempDir("oppi-ext-cat-cwd-");
    const agentDir = makeTempDir("oppi-ext-cat-agent-");
    const extensionsDir = join(agentDir, "extensions");
    mkdirSync(extensionsDir, { recursive: true });
    writeFileSync(join(agentDir, "auth.json"), JSON.stringify(auth), "utf-8");
    writeFileSync(join(agentDir, "models.json"), "{}", "utf-8");
    writeFileSync(join(agentDir, "settings.json"), "{}", "utf-8");
    if (extensionSource) {
      writeFileSync(join(extensionsDir, "test-provider.ts"), extensionSource, "utf-8");
    }
    const runtime = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });
    const catalog = new ExtensionProviderCatalog(runtime, { cwd, agentDir });
    catalogs.push(catalog);
    return { cwd, agentDir, runtime, catalog, extensionsDir };
  }

  const catalogRoots = (): string[] =>
    readdirSync(tmpdir()).filter((name) => name.startsWith("oppi-provider-catalog-"));

  it("keeps the discovery root as an extension's working directory until the catalog is disposed", async () => {
    const key = "__oppiCatalogExecCwd";
    const extension = staticProviderExtension(
      "execext",
      "exec-model",
      `
      pi.events.emit("oppi:provider-quota:v1", {
        providerId: "execext",
        async fetch() {
          const result = await pi.exec(process.execPath, ["-e", "process.stdout.write(process.cwd())"]);
          globalThis.${key} = result.stdout;
          return { authenticated: true, windows: [] };
        },
      });`,
    );
    const { catalog, runtime } = await setupCatalog(extension);
    await catalog.sync();
    expect(catalogRoots()).toHaveLength(1);

    // The quota callback runs after sync() returned and execs without a cwd.
    await fetchProviderQuotas({
      modelRuntime: runtime,
      adapters: catalog.getQuotaAdapters(runtime),
      now: () => 1000,
    });
    const execCwd = (globalThis as Record<string, unknown>)[key];
    delete (globalThis as Record<string, unknown>)[key];
    expect(typeof execCwd === "string" && existsSync(execCwd)).toBe(true);

    await catalog.dispose();
    expect(catalogRoots()).toEqual([]);
    // A late sync after dispose neither reloads nor recreates the root.
    expect((await catalog.sync({ force: true })).skipped).toBe(true);
    expect(catalogRoots()).toEqual([]);
  });

  it("removes the discovery root of a one-shot discovery", async () => {
    const { cwd, agentDir } = await setupCatalog(staticProviderExtension("oneshot", "m"));
    const runtime = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });
    const result = await discoverExtensionProviders(runtime, { cwd, agentDir });
    expect(result.registeredProviderIds).toContain("oneshot");
    expect(catalogRoots()).toEqual([]);
  });

  it("loads a provider-owned quota callback without fetching until the native quota route asks", async () => {
    const extension = staticProviderExtension(
      "quotaext",
      "quota-model",
      `
      pi.events.emit("oppi:provider-quota:v1", {
        providerId: "quotaext",
        displayName: "Quota Example",
        async fetch({ getAuth, signal }) {
          const auth = await getAuth();
          const response = await fetch("https://example.invalid/usage", {
            headers: { Authorization: "Bearer " + auth.apiKey }, signal,
          });
          return response.json();
        },
      });`,
    );
    const { catalog, runtime } = await setupCatalog(extension);
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(
      new Response(
        JSON.stringify({
          authenticated: true,
          planType: "sample",
          windows: [
            {
              key: "five_hour",
              shortLabel: "5h",
              title: "5-hour",
              usedPercent: 25,
              limitWindowSeconds: 18000,
              resetAt: 1_800_000_000,
              includeWeekdayInReset: false,
            },
          ],
          credits: null,
          prepaidBalanceCents: null,
        }),
      ),
    );
    try {
      await catalog.sync();
      expect(fetchSpy).not.toHaveBeenCalled();
      const status = await fetchProviderQuotas({
        modelRuntime: runtime,
        adapters: catalog.getQuotaAdapters(runtime),
        now: () => 1000,
      });
      expect(status.providers).toMatchObject([
        {
          providerId: "quotaext",
          displayName: "Quota Example",
          authenticated: true,
          planType: "sample",
          windows: [{ usedPercent: 25, remainingPercent: 75 }],
        },
      ]);
      expect(fetchSpy).toHaveBeenCalledOnce();
      expect(fetchSpy.mock.calls[0]?.[1]).toMatchObject({
        headers: { Authorization: "Bearer test-key" },
      });
    } finally {
      fetchSpy.mockRestore();
    }
  });

  it("rejects duplicate claims and drops a quota-only claim for an unknown provider", async () => {
    const extension = staticProviderExtension(
      "claimext",
      "model",
      `
      pi.events.emit("oppi:provider-quota:v1", { providerId: "other", fetch: async () => ({}) });
      pi.events.emit("oppi:provider-quota:v1", { providerId: "claimext", fetch: async () => ({}) });
      pi.events.emit("oppi:provider-quota:v1", { providerId: "claimext", fetch: async () => ({}) });`,
    );
    const { catalog, runtime } = await setupCatalog(extension);
    const result = await catalog.sync();
    expect(result.diagnostics.map((d) => d.message)).toEqual([
      "Duplicate quota source for claimext",
    ]);
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  it("accepts a quota-only source for a known provider from an extension that does not register it", async () => {
    const extension = `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "typesafe",
    displayName: "TypeSafe CLI",
    async fetch({ getAuth }) {
      if ((await getAuth()) !== undefined) throw new Error("unexpected provider credentials");
      return {
        authenticated: true,
        planType: "cli",
        windows: [{
          key: "weekly", shortLabel: "7d", title: "Weekly", usedPercent: 20,
          limitWindowSeconds: 604800, resetAt: 1800000000, includeWeekdayInReset: true,
        }],
        credits: null,
        prepaidBalanceCents: null,
      };
    },
  });
}
`;
    const { catalog, runtime } = await setupCatalog(extension, {
      typesafe: { type: "api_key", key: "test-key" },
    });
    const result = await catalog.sync();
    expect(result.diagnostics).toEqual([]);
    expect(result.registeredProviderIds).toEqual([]);
    const status = await fetchProviderQuotas({
      modelRuntime: runtime,
      adapters: catalog.getQuotaAdapters(runtime),
      now: () => 1000,
    });
    expect(status.providers).toMatchObject([
      {
        providerId: "typesafe",
        displayName: "TypeSafe CLI",
        authenticated: true,
        planType: "cli",
        windows: [{ usedPercent: 20, remainingPercent: 80 }],
      },
    ]);
  });

  it("drops a quota-only source for a provider the runtime does not know when building adapters", async () => {
    const extension = `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "not-a-provider", displayName: "Unknown",
    fetch: async () => ({ authenticated: true, windows: [] }),
  });
}
`;
    const { catalog, runtime } = await setupCatalog(extension);
    const result = await catalog.sync();
    expect(result.diagnostics).toEqual([]);
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  const MODELS_JSON_QUOTA_PROVIDER = JSON.stringify({
    providers: {
      modelsquota: {
        baseUrl: "https://models-quota.test/v1",
        api: "openai-completions",
        apiKey: "models-key",
        models: [{ id: "models-model", input: ["text"], contextWindow: 32000, maxTokens: 1024 }],
      },
    },
  });
  const MODELS_JSON_QUOTA_EXTENSION = `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "modelsquota", displayName: "Models quota",
    fetch: async () => ({ authenticated: true, windows: [] }),
  });
}
`;

  // The discovery fingerprint ignores models.json, so the catalog must not need a re-sync:
  // the runtime's own reload is what adds or removes the provider.
  it("starts using a kept quota-only source when models.json adds its provider", async () => {
    const { catalog, runtime, agentDir } = await setupCatalog(MODELS_JSON_QUOTA_EXTENSION);
    expect((await catalog.sync()).diagnostics).toEqual([]);
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);

    writeFileSync(join(agentDir, "models.json"), MODELS_JSON_QUOTA_PROVIDER, "utf-8");
    await runtime.refresh({ allowNetwork: false });
    expect((await catalog.sync()).skipped).toBe(true);
    expect(catalog.getQuotaAdapters(runtime).map((adapter) => adapter.displayName)).toEqual([
      "Models quota",
    ]);
  });

  it("drops a quota-only source when models.json removes its provider", async () => {
    const { catalog, runtime, agentDir } = await setupCatalog(MODELS_JSON_QUOTA_EXTENSION);
    writeFileSync(join(agentDir, "models.json"), MODELS_JSON_QUOTA_PROVIDER, "utf-8");
    await runtime.refresh({ allowNetwork: false });
    expect((await catalog.sync()).diagnostics).toEqual([]);
    expect(catalog.getQuotaAdapters(runtime).map((adapter) => adapter.displayName)).toEqual([
      "Models quota",
    ]);

    writeFileSync(join(agentDir, "models.json"), "{}", "utf-8");
    await runtime.refresh({ allowNetwork: false });
    expect((await catalog.sync()).skipped).toBe(true);
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  it("keeps the built-in adapter instead of a quota-only source for the same provider", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog();
    // The runtime knows the provider, so only the built-in guard keeps the source out.
    const builtin = defaultProviderQuotaAdapters.find((adapter) =>
      runtime.getProvider(adapter.providerId),
    );
    if (!builtin) throw new Error("expected a built-in quota adapter for a known provider");
    writeFileSync(
      join(extensionsDir, "quota-only.ts"),
      `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: ${JSON.stringify(builtin.providerId)}, displayName: "Quota-only",
    fetch: async () => ({ authenticated: true, windows: [] }),
  });
}
`,
      "utf-8",
    );
    const result = await catalog.sync();
    expect(result.diagnostics).toEqual([]);
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
    expect(
      quotaAdaptersForProviders(
        catalog.getRegisteredProviderIds(),
        catalog.getQuotaAdapters(runtime),
        runtime,
      ).filter((adapter) => adapter.providerId === builtin.providerId),
    ).toEqual([builtin]);
  });

  it("rejects a quota-only claim from a load with several extensions", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog();
    const packageDir = join(extensionsDir, "quota-package");
    const entriesDir = join(packageDir, "entries");
    mkdirSync(entriesDir, { recursive: true });
    writeFileSync(
      join(packageDir, "package.json"),
      JSON.stringify({ pi: { extensions: ["entries"] } }),
      "utf-8",
    );
    writeFileSync(
      join(entriesDir, "package.json"),
      JSON.stringify({ pi: { extensions: ["claim.ts", "other.ts"] } }),
      "utf-8",
    );
    writeFileSync(
      join(entriesDir, "claim.ts"),
      `export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "typesafe", displayName: "Bundled",
    fetch: async () => ({ authenticated: true, windows: [] }),
  });
}
`,
      "utf-8",
    );
    writeFileSync(join(entriesDir, "other.ts"), "export default function (pi) {}\n", "utf-8");

    const result = await catalog.sync();
    expect(result.diagnostics.map((d) => d.message)).toContain(
      "Invalid or unregistered quota source",
    );
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  it("prefers the registering extension's quota source over duplicate quota-only ones", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog(
      staticProviderExtension(
        "sharedquota",
        "model",
        `
        pi.events.emit("oppi:provider-quota:v1", {
          providerId: "sharedquota", displayName: "Owner source",
          fetch: async () => ({ authenticated: true, windows: [] }),
        });`,
      ),
    );
    for (const name of ["a-quota-only", "z-quota-only"]) {
      writeFileSync(
        join(extensionsDir, `${name}.ts`),
        `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "sharedquota", displayName: ${JSON.stringify(name)},
    fetch: async () => ({ authenticated: true, windows: [] }),
  });
}
`,
      );
    }
    const result = await catalog.sync();
    expect(result.diagnostics.map((d) => d.message)).toEqual([
      "Duplicate quota source for sharedquota",
    ]);
    expect(catalog.getQuotaAdapters(runtime).map((adapter) => adapter.displayName)).toEqual([
      "Owner source",
    ]);
  });

  it("rejects two quota-only sources for the same provider", async () => {
    const source = (name: string): string => `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "typesafe", displayName: ${JSON.stringify(name)},
    fetch: async () => ({ authenticated: true, windows: [] }),
  });
}
`;
    const { catalog, runtime, extensionsDir } = await setupCatalog();
    writeFileSync(join(extensionsDir, "a-quota.ts"), source("First"), "utf-8");
    writeFileSync(join(extensionsDir, "b-quota.ts"), source("Second"), "utf-8");
    const result = await catalog.sync();
    expect(result.diagnostics.map((d) => d.message)).toContain(
      "Duplicate quota source for typesafe",
    );
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  it("does not fetch a quota-only source when its provider is not signed in", async () => {
    const previous = process.env.TYPESAFE_API_KEY;
    delete process.env.TYPESAFE_API_KEY;
    try {
      const extension = `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "typesafe", displayName: "TypeSafe CLI",
    async fetch() { throw new Error("fetch must not run without sign-in"); },
  });
}
`;
      const { catalog, runtime } = await setupCatalog(extension);
      await catalog.sync();
      const status = await fetchProviderQuotas({
        modelRuntime: runtime,
        adapters: catalog.getQuotaAdapters(runtime),
        now: () => 1000,
      });
      expect(status.providers).toMatchObject([
        {
          providerId: "typesafe",
          displayName: "TypeSafe CLI",
          authenticated: false,
          windows: [],
        },
      ]);
      expect(status.providers[0]?.error).toBeUndefined();
    } finally {
      if (previous === undefined) delete process.env.TYPESAFE_API_KEY;
      else process.env.TYPESAFE_API_KEY = previous;
    }
  });

  it("declares a provider's prompt report for the durable sessions that reach it through this catalog", async () => {
    const sent = "Sent by the extension.";
    const { catalog, runtime } = await setupCatalog(`
export default function (pi) {
  pi.registerProvider("promptext", {
    name: "Prompt Example",
    api: "openai-completions",
    baseUrl: "https://api.test.local/v1",
    apiKey: "test-key",
    models: [{
      id: "model", name: "model", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 100000, maxTokens: 8000,
    }],
    streamSimple() { throw new Error("this test sends no request"); },
  });
  pi.events.emit("oppi:provider-prompt:v1", {
    providerId: "promptext",
    name: "Prompt Example",
    sections: () => [{ key: "base", source: "Base prompt", text: ${JSON.stringify(sent)} }],
  });
}
`);
    await catalog.sync();
    // What a durable session on this provider reads in the Context panel.
    expect(
      providerPromptSections({ models: runtime, provider: "promptext", sessionId: "c1" }),
    ).toEqual({
      sections: [
        {
          key: "base",
          chars: sent.length,
          group: "base",
          source: { kind: "provider", name: "Base prompt" },
          text: sent,
        },
      ],
      replacesPrompt: true,
      chars: sent.length,
    });
  });

  it("ignores a prompt report for a provider the extension did not register", async () => {
    const { catalog } = await setupCatalog(`
export default function (pi) {
  pi.events.emit("oppi:provider-prompt:v1", {
    providerId: "notmine", sections: () => [{ key: "base", text: "never shown" }],
  });
}
`);
    const result = await catalog.sync();
    expect(result.diagnostics.map((d) => d.message)).toEqual(
      expect.arrayContaining(["Invalid or unregistered provider prompt reporter"]),
    );
  });

  it("rejects a claim emitted by another resource or a failing factory", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog(
      staticProviderExtension("ownedprov", "model"),
    );
    writeFileSync(
      join(extensionsDir, "other.ts"),
      `
export default function (pi) {
  pi.events.emit("oppi:provider-quota:v1", {
    providerId: "ownedprov", fetch: async () => ({ authenticated: true, windows: [] }),
  });
  throw new Error("failed quota factory");
}
`,
    );
    const result = await catalog.sync();
    expect(result.registeredProviderIds).toContain("ownedprov");
    expect(result.diagnostics.map((d) => d.message)).toEqual(
      expect.arrayContaining([
        "Failed to load extension: failed quota factory",
        "Invalid or unregistered quota source",
      ]),
    );
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  it("does not run an earlier owner's quota callback after another resource overrides its ID", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog(
      staticProviderExtension(
        "sharedprov",
        "first-model",
        `
        pi.events.emit("oppi:provider-quota:v1", {
          providerId: "sharedprov", fetch: async () => ({ authenticated: true, windows: [] }),
        });`,
      ),
    );
    writeFileSync(
      join(extensionsDir, "z-provider.ts"),
      staticProviderExtension("sharedprov", "last-model"),
    );
    await catalog.sync();
    expect(modelIds(runtime)).toContain("sharedprov/last-model");
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  it("isolates a throwing quota declaration without breaking provider discovery", async () => {
    const { catalog, runtime } = await setupCatalog(
      staticProviderExtension(
        "getterprov",
        "model",
        `
      pi.events.emit("oppi:provider-quota:v1", {
        get providerId() { throw new Error("bad getter") },
      });`,
      ),
    );
    const result = await catalog.sync();
    expect(result.registeredProviderIds).toContain("getterprov");
    expect(result.diagnostics.map((d) => d.message)).toContain(
      "Invalid or unregistered quota source",
    );
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });

  it("drops a quota source when its extension is removed and suppresses old built-in adapters", async () => {
    const extension = staticProviderExtension(
      "xai",
      "override",
      `
      pi.events.emit("oppi:provider-quota:v1", { providerId: "xai", fetch: async () => ({
        authenticated: false, windows: [],
      }) });`,
    );
    const { catalog, runtime, extensionsDir } = await setupCatalog(extension);
    await catalog.sync();
    expect(
      quotaAdaptersForProviders(
        catalog.getRegisteredProviderIds(),
        catalog.getQuotaAdapters(runtime),
      ).filter((adapter) => adapter.providerId === "xai"),
    ).toHaveLength(1);
    rmSync(join(extensionsDir, "test-provider.ts"));
    await catalog.sync();
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
    expect(
      quotaAdaptersForProviders(
        catalog.getRegisteredProviderIds(),
        catalog.getQuotaAdapters(runtime),
      ).filter((adapter) => adapter.providerId === "xai"),
    ).toHaveLength(1);
  });

  describe("built-in quota ownership of registered providers", () => {
    const stream = "streamSimple: () => { throw new Error('unused'); }";
    const model = `{ id: "m", name: "m", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 1000, maxTokens: 100 }`;
    const oauth = `{ name: "Other", login: async () => ({}), refreshToken: async (c) => c,
      getApiKey: () => "k" }`;
    const register = (config: string): string =>
      `export default function (pi) { pi.registerProvider("xai", ${config}); }`;

    async function builtinXaiRows(extension: string): Promise<number> {
      const { catalog, runtime } = await setupCatalog(extension);
      const result = await catalog.sync();
      expect(result.diagnostics).toEqual([]);
      expect(result.registeredProviderIds).toContain("xai");
      return quotaAdaptersForProviders(
        catalog.getRegisteredProviderIds(),
        catalog.getQuotaAdapters(runtime),
        runtime,
      ).filter((adapter) => adapter.providerId === "xai").length;
    }

    it.each([
      ["api and streamSimple", `{ api: "openai-responses", ${stream} }`],
      ["name, api and streamSimple", `{ name: "Wrapped", api: "openai-responses", ${stream} }`],
    ])("keeps the built-in adapter for a stream-only registration (%s)", async (_label, config) => {
      expect(await builtinXaiRows(register(config))).toBe(1);
    });

    it.each([
      ["a custom endpoint", `{ api: "openai-responses", ${stream}, baseUrl: "https://x.test/v1" }`],
      ["an API key", `{ api: "openai-responses", ${stream}, apiKey: "k" }`],
      ["custom headers", `{ api: "openai-responses", ${stream}, headers: { "x-a": "b" } }`],
      ["custom OAuth", `{ api: "openai-responses", ${stream}, oauth: ${oauth} }`],
      ["a model list", `{ api: "openai-responses", ${stream}, models: [${model}] }`],
      [
        "a model refresh hook",
        `{ api: "openai-responses", ${stream}, refreshModels: async () => [] }`,
      ],
      ["a media override", `{ api: "openai-responses", ${stream}, images: {} }`],
      ["no stream implementation", `{ name: "Renamed" }`],
    ])("keeps the extension as quota owner with %s", async (_label, config) => {
      expect(await builtinXaiRows(register(config))).toBe(0);
    });

    it("keeps a native provider as quota owner", async () => {
      const native = `export default function (pi) {
        pi.registerProvider({ id: "xai", name: "Native", getModels: () => [],
          auth: { apiKey: { name: "k", resolve: async () => undefined } } });
      }`;
      expect(await builtinXaiRows(native)).toBe(0);
    });

    it("stays conservative without registration metadata", async () => {
      const { catalog, runtime } = await setupCatalog(
        register(`{ api: "openai-responses", ${stream} }`),
      );
      await catalog.sync();
      expect(
        quotaAdaptersForProviders(
          catalog.getRegisteredProviderIds(),
          catalog.getQuotaAdapters(runtime),
        ).some((adapter) => adapter.providerId === "xai"),
      ).toBe(false);
    });

    it("replaces the built-in adapter when a stream wrapper declares its own quota source", async () => {
      const { catalog, runtime } = await setupCatalog(
        `export default function (pi) {
          pi.registerProvider("xai", { api: "openai-responses", ${stream} });
          pi.events.emit("oppi:provider-quota:v1", {
            providerId: "xai", displayName: "Extension xAI",
            fetch: async () => ({ authenticated: false, windows: [] }),
          });
        }`,
      );
      await catalog.sync();
      expect(
        quotaAdaptersForProviders(
          catalog.getRegisteredProviderIds(),
          catalog.getQuotaAdapters(runtime),
          runtime,
        )
          .filter((adapter) => adapter.providerId === "xai")
          .map((adapter) => adapter.displayName),
      ).toEqual(["Extension xAI"]);
    });
  });

  it("skips a second sync when provider sources are unchanged", async () => {
    const { catalog } = await setupCatalog(staticProviderExtension("hotprov", "hot-model"));

    const first = await catalog.sync();
    const second = await catalog.sync();

    expect(first.skipped).toBe(false);
    expect(first.registeredProviderIds).toContain("hotprov");
    expect(second.skipped).toBe(true);
    expect(second.registeredProviderIds).toContain("hotprov");
  });

  it("registers a provider extension added after the first sync", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog();

    expect((await catalog.sync()).registeredProviderIds).toEqual([]);
    writeFileSync(
      join(extensionsDir, "late-provider.ts"),
      staticProviderExtension("lateprov", "late-model"),
      "utf-8",
    );

    const second = await catalog.sync();
    expect(second.skipped).toBe(false);
    expect(second.registeredProviderIds).toContain("lateprov");
    expect(modelIds(runtime)).toContain("lateprov/late-model");
  });

  it("unregisters a provider extension removed after the first sync", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog(
      staticProviderExtension("goneprov", "gone-model"),
    );

    expect((await catalog.sync()).registeredProviderIds).toContain("goneprov");
    rmSync(join(extensionsDir, "test-provider.ts"));

    const second = await catalog.sync();
    expect(second.skipped).toBe(false);
    expect(second.registeredProviderIds).not.toContain("goneprov");
    expect(second.unregisteredProviderIds).toContain("goneprov");
    expect(modelIds(runtime)).not.toContain("goneprov/gone-model");
  });

  it("picks up an edited provider model list without a new ModelRuntime", async () => {
    const { catalog, runtime, extensionsDir } = await setupCatalog(
      staticProviderExtension("editprov", "model-a"),
    );

    expect(modelIds(runtime)).not.toContain("editprov/model-a");
    await catalog.sync();
    expect(modelIds(runtime)).toContain("editprov/model-a");

    const editedPath = join(extensionsDir, "test-provider.ts");
    writeFileSync(editedPath, staticProviderExtension("editprov", "model-b"), "utf-8");
    const later = new Date(Date.now() + 2_000);
    utimesSync(editedPath, later, later);
    const second = await catalog.sync();

    expect(second.skipped).toBe(false);
    expect(modelIds(runtime)).toContain("editprov/model-b");
    expect(modelIds(runtime)).not.toContain("editprov/model-a");
  });

  it("force sync reloads even when the fingerprint is unchanged", async () => {
    const { catalog } = await setupCatalog(staticProviderExtension("forceprov", "force-model"));

    await catalog.sync();
    const forced = await catalog.sync({ force: true });

    expect(forced.skipped).toBe(false);
    expect(forced.registeredProviderIds).toContain("forceprov");
  });

  it("replaces a re-registered provider instead of merging leftover fields", async () => {
    const withHeaders = `
export default function (pi) {
  pi.registerProvider("hdrprov", {
    name: "hdrprov",
    api: "openai-completions",
    baseUrl: "https://api.test.local/v1",
    apiKey: "test-key",
    headers: { "X-Test": "1" },
    models: [
      {
        id: "hdr-model",
        name: "hdr-model",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 100000,
        maxTokens: 8000,
      },
    ],
  });
}
`;
    const { catalog, runtime, extensionsDir } = await setupCatalog(withHeaders);
    await catalog.sync();
    expect(runtime.getRegisteredProviderConfig("hdrprov")?.headers).toEqual({ "X-Test": "1" });

    writeFileSync(
      join(extensionsDir, "test-provider.ts"),
      staticProviderExtension("hdrprov", "hdr-model"),
      "utf-8",
    );
    await catalog.sync();
    expect(runtime.getRegisteredProviderConfig("hdrprov")?.headers).toBeUndefined();
  });

  it("does not install a missing settings package during catalog sync", async () => {
    const { catalog, agentDir } = await setupCatalog();
    writeFileSync(
      join(agentDir, "settings.json"),
      JSON.stringify({
        packages: [{ source: "npm:oppi-not-installed-provider@1.0.0" }],
      }),
      "utf-8",
    );

    const result = await catalog.sync();

    expect(existsSync(join(agentDir, "npm", "node_modules", "oppi-not-installed-provider"))).toBe(
      false,
    );
    expect(
      result.diagnostics.some(
        (diagnostic) =>
          diagnostic.extensionPath.includes("oppi-not-installed-provider") &&
          diagnostic.message.includes("will not install"),
      ),
    ).toBe(true);
  });

  it("does not reload on every call after a failed sync of unchanged sources", async () => {
    const { runtime, cwd, agentDir } = await setupCatalog(
      staticProviderExtension(
        "keepprov",
        "keep-model",
        `
        pi.events.emit("oppi:provider-quota:v1", { providerId: "keepprov",
          fetch: async () => ({ authenticated: true, windows: [] }) });`,
      ),
    );
    let failRefresh = false;
    const catalog = new ExtensionProviderCatalog(
      {
        registerProvider: runtime.registerProvider.bind(runtime),
        registerNativeProvider: runtime.registerNativeProvider.bind(runtime),
        unregisterProvider: runtime.unregisterProvider.bind(runtime),
        refresh: async (options) => {
          if (failRefresh) throw new Error("forced catalog refresh failure");
          return runtime.refresh(options);
        },
      },
      { cwd, agentDir },
    );
    catalogs.push(catalog);

    expect((await catalog.sync()).registeredProviderIds).toContain("keepprov");
    expect(catalog.getQuotaAdapters(runtime)).toHaveLength(1);
    failRefresh = true;
    const failed = await catalog.sync({ force: true });
    expect(failed.skipped).toBe(false);
    expect(
      failed.diagnostics.some((diagnostic) =>
        diagnostic.message.includes("forced catalog refresh failure"),
      ),
    ).toBe(true);

    const skipped = await catalog.sync();
    expect(skipped.skipped).toBe(true);
    expect(skipped.registeredProviderIds).toContain("keepprov");
    expect(catalog.getQuotaAdapters(runtime)).toEqual([]);
  });
});

describe("extensionDiscoveryFingerprint", () => {
  const tempDirs: string[] = [];

  afterEach(() => {
    for (const dir of tempDirs.splice(0)) {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("changes when settings or an extension file changes", () => {
    const agentDir = mkdtempSync(join(tmpdir(), "oppi-ext-fp-"));
    tempDirs.push(agentDir);
    mkdirSync(join(agentDir, "extensions"), { recursive: true });
    writeFileSync(join(agentDir, "settings.json"), "{}", "utf-8");

    const initial = extensionDiscoveryFingerprint(agentDir);
    writeFileSync(join(agentDir, "settings.json"), '{"extensions":[]}', "utf-8");
    const afterSettings = extensionDiscoveryFingerprint(agentDir);
    writeFileSync(join(agentDir, "extensions", "foo.ts"), "export default () => {}", "utf-8");
    const afterFile = extensionDiscoveryFingerprint(agentDir);

    expect(afterSettings).not.toBe(initial);
    expect(afterFile).not.toBe(afterSettings);
  });

  it("changes when a nested directory extension file changes", () => {
    const agentDir = mkdtempSync(join(tmpdir(), "oppi-ext-fp-dir-"));
    tempDirs.push(agentDir);
    const extensionDir = join(agentDir, "extensions", "dirprov");
    mkdirSync(extensionDir, { recursive: true });
    writeFileSync(join(extensionDir, "index.ts"), "export default () => {}", "utf-8");

    const before = extensionDiscoveryFingerprint(agentDir);
    writeFileSync(join(extensionDir, "index.ts"), "export default function () {}", "utf-8");
    const after = extensionDiscoveryFingerprint(agentDir);

    expect(after).not.toBe(before);
  });
});
