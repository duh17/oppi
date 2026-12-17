import { describe, expect, it, vi } from "vitest";

import type {
  AuthInteraction,
  AuthType,
  Credential,
  CredentialInfo,
  Provider,
} from "@earendil-works/pi-ai";
import { CredentialSynchronizationError } from "@earendil-works/pi-coding-agent";
import { ProviderAuthManager } from "../src/provider-auth/provider-auth-manager.js";
import { ProviderAuthError } from "../src/provider-auth/types.js";

type LoginBehavior = (type: AuthType, interaction: AuthInteraction) => Promise<Credential>;

class FakeModelRuntime {
  private readonly credentials = new Map<string, Credential>();
  readonly loginOptions: Array<{ agentName?: string } | undefined> = [];

  constructor(
    private readonly providers: Provider[],
    private readonly loginBehaviors: Record<string, LoginBehavior> = {},
  ) {}

  getProviders(): readonly Provider[] {
    return this.providers;
  }

  getProvider(providerId: string): Provider | undefined {
    return this.providers.find((provider) => provider.id === providerId);
  }

  async login(
    providerId: string,
    type: AuthType,
    interaction: AuthInteraction,
    options?: { agentName?: string },
  ): Promise<Credential> {
    this.loginOptions.push(options);
    const behavior = this.loginBehaviors[providerId];
    if (!behavior) {
      throw new Error(`No login behavior for ${providerId}`);
    }
    const credential = await behavior(type, interaction);
    this.credentials.set(providerId, credential);
    return credential;
  }

  async logout(providerId: string): Promise<void> {
    this.credentials.delete(providerId);
  }

  async listCredentials(): Promise<readonly CredentialInfo[]> {
    return [...this.credentials].map(([providerId, credential]) => ({
      providerId,
      type: credential.type,
    }));
  }
}

function oauthCredential(): Credential {
  return {
    type: "oauth",
    refresh: "refresh-token",
    access: "access-token",
    expires: Date.now() + 3_600_000,
  };
}

function makeProvider(
  id: string,
  name: string,
  auth: { oauth?: boolean; apiKey?: boolean } = { oauth: true },
): Provider {
  return {
    id,
    name,
    auth: {
      ...(auth.oauth ? { oauth: {} as never } : {}),
      ...(auth.apiKey ? { apiKey: { login: vi.fn() } as never } : {}),
    },
  } as Provider;
}

function createCommitGate(): { promise: Promise<void>; resolve: () => void } {
  let resolve: () => void = () => {};
  const promise = new Promise<void>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}

async function waitFor(predicate: () => boolean, attempts = 20): Promise<void> {
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    if (predicate()) {
      return;
    }
    await Promise.resolve();
  }
  if (predicate()) {
    return;
  }
  throw new Error("Timed out waiting for condition");
}

describe("ProviderAuthManager", () => {
  it("lists DeepSeek as a known API-key provider", () => {
    const runtime = new FakeModelRuntime([]);
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      getKnownApiKeyProviderIds: () => ["deepseek"],
    });

    const providers = manager.listProviders();

    expect(providers).toHaveLength(1);
    expect(providers[0]).toMatchObject({
      id: "deepseek",
      name: "DeepSeek",
      supportsApiKey: true,
    });
  });

  it("formats google-ai-ultra display name as Google AI Ultra", () => {
    const runtime = new FakeModelRuntime([makeProvider("google-ai-ultra", "", { oauth: true })]);
    const manager = new ProviderAuthManager({ modelRuntime: runtime });

    const providers = manager.listProviders();

    expect(providers).toHaveLength(1);
    expect(providers[0]).toMatchObject({
      id: "google-ai-ultra",
      name: "Google AI Ultra",
      supportsApiKey: false,
    });
  });

  it("completes OAuth flow with manual code input", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        interaction.notify({
          type: "auth_url",
          url: "https://auth.openai.com/oauth/authorize?x=1",
          instructions: "Complete sign in",
        });

        const input = await interaction.prompt({
          type: "manual_code",
          message: "Paste the authorization code",
        });
        if (input !== "ok-code") {
          throw new Error("invalid code");
        }
        return oauthCredential();
      },
    });

    let refreshCount = 0;
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      onCredentialsChanged: () => {
        refreshCount += 1;
      },
    });

    const started = manager.startFlow("openai-codex", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");

    manager.submitManualCode(started.flowId, "ok-code");
    await waitFor(() => manager.getFlow(started.flowId).status === "completed");

    expect(refreshCount).toBe(1);
    // Remote servers show the same sign-in wording as This iPhone, so both introduce the app as Oppi.
    expect(runtime.loginOptions.map((options) => options?.agentName)).toEqual(["Oppi"]);
    const status = (await manager.getStatus()).find((provider) => provider.id === "openai-codex");
    expect(status?.authenticated).toBe(true);
    expect(status?.credentialType).toBe("oauth");
  });

  it("allows empty responses for optional text prompts", async () => {
    const providers = [makeProvider("github-copilot", "GitHub Copilot")];
    const runtime = new FakeModelRuntime(providers, {
      "github-copilot": async (_type, interaction) => {
        const domain = await interaction.prompt({
          type: "text",
          message: "GitHub Enterprise URL/domain (blank for github.com)",
          placeholder: "company.ghe.com",
        });
        interaction.notify({
          type: "auth_url",
          url: "https://github.com/login/device",
          instructions: `Enter the displayed code (${domain || "github.com"})`,
        });
        return oauthCredential();
      },
    });

    const manager = new ProviderAuthManager({ modelRuntime: runtime });
    const started = manager.startFlow("github-copilot", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_prompt");

    manager.submitPromptResponse(started.flowId, "");
    await waitFor(() => manager.getFlow(started.flowId).status === "completed");

    expect(manager.getFlow(started.flowId).auth?.url).toBe("https://github.com/login/device");
  });

  it("exposes device-code events as external auth instructions", async () => {
    const providers = [makeProvider("github-copilot", "GitHub Copilot")];
    const runtime = new FakeModelRuntime(providers, {
      "github-copilot": async (_type, interaction) => {
        interaction.notify({
          type: "device_code",
          verificationUri: "https://github.com/login/device",
          userCode: "ABCD-1234",
        });
        return oauthCredential();
      },
    });

    const manager = new ProviderAuthManager({ modelRuntime: runtime });
    const started = manager.startFlow("github-copilot", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "completed");

    expect(manager.getFlow(started.flowId).auth).toEqual({
      url: "https://github.com/login/device",
      instructions: "Enter code ABCD-1234",
    });
  });

  it("maps provider selection labels back to option ids", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        const selected = await interaction.prompt({
          type: "select",
          message: "Choose account",
          options: [
            { id: "personal", label: "Personal" },
            { id: "work", label: "Work" },
          ],
        });
        if (selected !== "work") {
          throw new Error(`unexpected selection: ${selected}`);
        }
        return oauthCredential();
      },
    });

    const manager = new ProviderAuthManager({ modelRuntime: runtime });
    const started = manager.startFlow("openai-codex", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_prompt");

    expect(manager.getFlow(started.flowId).prompt?.options).toEqual([
      { id: "personal", label: "Personal" },
      { id: "work", label: "Work" },
    ]);

    manager.submitPromptResponse(started.flowId, "Work");
    await waitFor(() => manager.getFlow(started.flowId).status === "completed");
  });

  it("stores API keys through ModelRuntime login", async () => {
    const providers = [makeProvider("deepseek", "DeepSeek", { apiKey: true })];
    const runtime = new FakeModelRuntime(providers, {
      deepseek: async (type, interaction) => {
        expect(type).toBe("api_key");
        return {
          type: "api_key",
          key: await interaction.prompt({ type: "secret", message: "key" }),
        };
      },
    });
    const manager = new ProviderAuthManager({ modelRuntime: runtime });

    await manager.setApiKey("deepseek", "secret-key");

    expect(await manager.getStatus()).toEqual([
      expect.objectContaining({
        id: "deepseek",
        authenticated: true,
        credentialType: "api_key",
      }),
    ]);
  });

  it("records browser launch failures without failing the auth flow", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        interaction.notify({
          type: "auth_url",
          url: "https://auth.openai.com/oauth/authorize",
        });
        await interaction.prompt({ type: "manual_code", message: "Paste code" });
        return oauthCredential();
      },
    });

    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      openBrowser: async () => {
        throw new Error("xdg-open missing");
      },
    });
    const started = manager.startFlow("openai-codex", "server_browser");

    await waitFor(() => {
      const flow = manager.getFlow(started.flowId);
      return (
        flow.status === "awaiting_manual_code" &&
        flow.lastProgress === "Could not open browser on server"
      );
    });

    expect(manager.getFlow(started.flowId).lastProgress).toBe("Could not open browser on server");
    manager.cancelFlow(started.flowId, "done");
  });

  it("aborts an idle login at its TTL without a store read and does not revive it on late completion", async () => {
    vi.useFakeTimers();
    try {
      const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
      const commit = createCommitGate();
      let signal: AbortSignal | undefined;
      const runtime = new FakeModelRuntime(providers, {
        "openai-codex": async (_type, interaction) => {
          signal = interaction.signal;
          await commit.promise;
          return oauthCredential();
        },
      });
      let refreshCount = 0;
      const manager = new ProviderAuthManager({
        modelRuntime: runtime,
        flowTtlMs: 1_000,
        onCredentialsChanged: () => {
          refreshCount += 1;
        },
      });

      const started = manager.startFlow("openai-codex", "none");
      expect(signal?.aborted).toBe(false);
      // No manager/store call may trigger prune between start and this assertion.
      await vi.advanceTimersByTimeAsync(1_000);
      expect(signal?.aborted).toBe(true);

      // A provider that ignores abort can still finish; the expired flow must not revive.
      commit.resolve();
      await waitFor(() => refreshCount === 1);
      expect(manager.getFlow(started.flowId)).toMatchObject({
        status: "expired",
        error: "Flow expired",
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it("prevents an abort-aware login from saving credentials after idle expiry", async () => {
    vi.useFakeTimers();
    try {
      const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
      const commit = createCommitGate();
      let signal: AbortSignal | undefined;
      const runtime = new FakeModelRuntime(providers, {
        "openai-codex": async (_type, interaction) => {
          signal = interaction.signal;
          await commit.promise;
          if (interaction.signal?.aborted) throw new Error("Login aborted");
          return oauthCredential();
        },
      });
      const manager = new ProviderAuthManager({ modelRuntime: runtime, flowTtlMs: 1_000 });

      const started = manager.startFlow("openai-codex", "none");
      await vi.advanceTimersByTimeAsync(1_000);
      expect(signal?.aborted).toBe(true);
      commit.resolve();
      await Promise.resolve();
      await Promise.resolve();

      expect(manager.getFlow(started.flowId).status).toBe("expired");
      expect(
        (await manager.getStatus()).find((provider) => provider.id === "openai-codex"),
      ).toMatchObject({ authenticated: false });
    } finally {
      vi.useRealTimers();
    }
  });

  it("keeps an expired flow expired without breaking later provider-auth calls", async () => {
    vi.useFakeTimers();
    try {
      const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
      const runtime = new FakeModelRuntime(providers, {
        "openai-codex": async (_type, interaction) => {
          await interaction.prompt({ type: "manual_code", message: "Paste code" });
          return oauthCredential();
        },
      });
      const manager = new ProviderAuthManager({ modelRuntime: runtime, flowTtlMs: 60_000 });

      const started = manager.startFlow("openai-codex", "none");
      await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");

      await vi.advanceTimersByTimeAsync(60_001);
      expect(manager.getFlow(started.flowId)).toMatchObject({
        status: "expired",
        error: "Flow expired",
      });
      expect(manager.getFlow(started.flowId).status).toBe("expired");
      expect(() => manager.submitManualCode(started.flowId, "late")).toThrowError(
        ProviderAuthError,
      );
      expect(manager.listProviders().map((provider) => provider.id)).toEqual(["openai-codex"]);
    } finally {
      vi.useRealTimers();
    }
  });

  it.each([
    { url: "javascript:alert(1)", accepted: false },
    { url: "http://auth.example.com/authorize", accepted: false },
    { url: "https://auth.example.com/authorize", accepted: true },
    { url: "http://localhost:1455/auth/callback", accepted: true },
    { url: "http://127.0.0.1:1455/auth/callback", accepted: true },
    { url: "http://[::1]:1455/auth/callback", accepted: true },
  ])("auth_url $url accepted=$accepted", async ({ url, accepted }) => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        interaction.notify({ type: "auth_url", url });
        await interaction.prompt({ type: "manual_code", message: "Paste code" });
        return oauthCredential();
      },
    });
    const openBrowser = vi.fn();
    const manager = new ProviderAuthManager({ modelRuntime: runtime, openBrowser });

    const started = manager.startFlow("openai-codex", "server_browser");
    await waitFor(
      () =>
        openBrowser.mock.calls.length > 0 || manager.getFlow(started.flowId).status === "failed",
    );
    const flow = manager.getFlow(started.flowId);

    if (accepted) {
      expect(flow.status).toBe("awaiting_manual_code");
      expect(flow.auth?.url).toBe(url);
      expect(openBrowser).toHaveBeenCalledWith(url);
      manager.cancelFlow(started.flowId);
    } else {
      expect(flow).toMatchObject({
        status: "failed",
        error: "Provider returned an unsafe sign-in URL",
      });
      expect(flow.auth).toBeUndefined();
      expect(openBrowser).not.toHaveBeenCalled();
    }
  });

  it("fails a device-code flow whose verification URL is unsafe", async () => {
    const providers = [makeProvider("github-copilot", "GitHub Copilot")];
    const runtime = new FakeModelRuntime(providers, {
      "github-copilot": async (_type, interaction) => {
        interaction.notify({
          type: "device_code",
          verificationUri: "javascript:alert(1)",
          userCode: "ABCD-1234",
        });
        await interaction.prompt({ type: "manual_code", message: "Paste code" });
        return oauthCredential();
      },
    });
    const manager = new ProviderAuthManager({ modelRuntime: runtime });

    const started = manager.startFlow("github-copilot", "phone_browser");
    await waitFor(() => manager.getFlow(started.flowId).status === "failed");

    expect(manager.getFlow(started.flowId).auth).toBeUndefined();
  });

  it("does not open the server browser for an auth_url that arrives after cancel", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    let notify: AuthInteraction["notify"] | undefined;
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        notify = interaction.notify;
        await interaction.prompt({ type: "manual_code", message: "Paste code" });
        return oauthCredential();
      },
    });
    const openBrowser = vi.fn();
    const manager = new ProviderAuthManager({ modelRuntime: runtime, openBrowser });

    const started = manager.startFlow("openai-codex", "server_browser");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");
    manager.cancelFlow(started.flowId);

    notify?.({ type: "auth_url", url: "https://auth.openai.com/oauth/authorize" });
    await Promise.resolve();

    expect(openBrowser).not.toHaveBeenCalled();
    expect(manager.getFlow(started.flowId)).toMatchObject({ status: "cancelled" });
    expect(manager.getFlow(started.flowId).auth).toBeUndefined();
  });

  it("lets a later auth_url launch the server browser after a failed launch", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    let notify: AuthInteraction["notify"] | undefined;
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        notify = interaction.notify;
        interaction.notify({ type: "auth_url", url: "https://auth.example.com/first" });
        await interaction.prompt({ type: "manual_code", message: "Paste code" });
        return oauthCredential();
      },
    });
    const openBrowser = vi
      .fn<(url: string) => Promise<void>>()
      .mockRejectedValueOnce(new Error("xdg-open exited with code 3"))
      .mockResolvedValue(undefined);
    const manager = new ProviderAuthManager({ modelRuntime: runtime, openBrowser });

    const started = manager.startFlow("openai-codex", "server_browser");
    await waitFor(
      () => manager.getFlow(started.flowId).lastProgress === "Could not open browser on server",
    );

    notify?.({ type: "auth_url", url: "https://auth.example.com/second" });
    await waitFor(() => openBrowser.mock.calls.length === 2);
    expect(openBrowser).toHaveBeenLastCalledWith("https://auth.example.com/second");

    // Once a launch succeeded, later auth URLs do not open another window.
    await Promise.resolve();
    notify?.({ type: "auth_url", url: "https://auth.example.com/third" });
    for (let tick = 0; tick < 10; tick += 1) await Promise.resolve();
    expect(openBrowser).toHaveBeenCalledTimes(2);
    manager.cancelFlow(started.flowId);
  });

  it("does not launch the server browser when the flow ends before the launch runs", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    let notify: AuthInteraction["notify"] | undefined;
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        notify = interaction.notify;
        await interaction.prompt({ type: "manual_code", message: "Paste code" });
        return oauthCredential();
      },
    });
    const openBrowser = vi.fn();
    const manager = new ProviderAuthManager({ modelRuntime: runtime, openBrowser });

    const started = manager.startFlow("openai-codex", "server_browser");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");

    notify?.({ type: "auth_url", url: "https://auth.example.com/authorize" });
    manager.cancelFlow(started.flowId);
    for (let tick = 0; tick < 10; tick += 1) await Promise.resolve();

    expect(openBrowser).not.toHaveBeenCalled();
    expect(manager.getFlow(started.flowId).status).toBe("cancelled");
  });

  it("completes and refreshes when the credential saved but local sync failed", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async () => {
        throw new CredentialSynchronizationError("openai-codex", "login", oauthCredential(), {
          cause: new Error("models.json locked"),
        });
      },
    });
    let refreshCount = 0;
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      onCredentialsChanged: () => {
        refreshCount += 1;
      },
    });

    const started = manager.startFlow("openai-codex", "none");
    await waitFor(() => refreshCount === 1);

    expect(manager.getFlow(started.flowId)).toMatchObject({ status: "completed" });
    expect(manager.getFlow(started.flowId).error).toBeUndefined();
  });

  it("refreshes a sync-failed login that commits after cancel without reviving the flow", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    const commit = createCommitGate();
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async () => {
        await commit.promise;
        throw new CredentialSynchronizationError("openai-codex", "login", oauthCredential(), {
          cause: new Error("models.json locked"),
        });
      },
    });
    let refreshCount = 0;
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      onCredentialsChanged: () => {
        refreshCount += 1;
      },
    });

    const started = manager.startFlow("openai-codex", "none");
    manager.cancelFlow(started.flowId);
    commit.resolve();
    await waitFor(() => refreshCount === 1);

    expect(manager.getFlow(started.flowId)).toMatchObject({ status: "cancelled" });
  });

  it("cancels active flow and rejects further manual input", async () => {
    const providers = [makeProvider("openai-codex", "ChatGPT (Codex)")];
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": async (_type, interaction) => {
        interaction.notify({
          type: "auth_url",
          url: "https://auth.openai.com/oauth/authorize",
        });
        await interaction.prompt({ type: "manual_code", message: "Paste code" });
        return oauthCredential();
      },
    });

    const manager = new ProviderAuthManager({ modelRuntime: runtime });
    const started = manager.startFlow("openai-codex", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");

    expect(manager.cancelFlow(started.flowId, "User cancelled").status).toBe("cancelled");
    expect(() => manager.submitManualCode(started.flowId, "unused")).toThrowError(
      ProviderAuthError,
    );
  });

  it("ends every running sign-in when Provider Sign-In turns off, saving no credential", async () => {
    const providers = [
      makeProvider("openai-codex", "ChatGPT (Codex)"),
      makeProvider("anthropic", "Anthropic"),
    ];
    const commit = createCommitGate();
    // Each sign-in waits for the person, then saves unless it was stopped meanwhile.
    const awaitingPerson: LoginBehavior = async (_type, interaction) => {
      interaction.notify({ type: "auth_url", url: "https://auth.example.com/authorize" });
      await commit.promise;
      if (interaction.signal?.aborted) throw new Error("Login aborted");
      return oauthCredential();
    };
    const runtime = new FakeModelRuntime(providers, {
      "openai-codex": awaitingPerson,
      anthropic: awaitingPerson,
    });
    const manager = new ProviderAuthManager({ modelRuntime: runtime });
    const first = manager.startFlow("openai-codex", "none");
    const second = manager.startFlow("anthropic", "phone_browser");
    await waitFor(() => manager.getFlow(second.flowId).status === "awaiting_external");

    manager.cancelActiveFlows("Provider sign-in was turned off on this server");
    commit.resolve();
    await Promise.resolve();
    await Promise.resolve();

    for (const flow of [first, second]) {
      expect(manager.getFlow(flow.flowId)).toMatchObject({
        status: "cancelled",
        error: "Provider sign-in was turned off on this server",
      });
    }
    expect((await manager.getStatus()).filter((provider) => provider.authenticated)).toEqual([]);
  });

  it("populates destination for loopback and cloud providers in status", async () => {
    const localProvider = {
      ...makeProvider("omlx", "oMLX", { apiKey: true }),
      baseUrl: "http://127.0.0.1:8444/v1",
    } as Provider;
    const openRouterProvider = {
      ...makeProvider("openrouter", "OpenRouter", { apiKey: true }),
      baseUrl: "https://openrouter.ai/api/v1",
    } as Provider;
    const anthropic = makeProvider("anthropic", "Anthropic", { apiKey: true, oauth: true });
    const runtime = new FakeModelRuntime([localProvider, openRouterProvider, anthropic]);
    const manager = new ProviderAuthManager({ modelRuntime: runtime });

    const byId = new Map((await manager.getStatus()).map((provider) => [provider.id, provider]));
    expect(byId.get("omlx")?.destination).toEqual({ kind: "host", name: "This server" });
    expect(byId.get("openrouter")?.destination).toEqual({
      kind: "cloud",
      name: "OpenRouter",
      forwardsTo: "modelHost",
    });
    expect(byId.get("anthropic")?.destination).toEqual({
      kind: "cloud",
      name: "Anthropic",
    });
  });
});
