import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer as createHttpServer, Server as HttpServer } from "node:http";
import { createConnection, createServer as createNetServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { AuthEvent, AuthInteraction, AuthPrompt, Provider } from "@earendil-works/pi-ai";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import { ProviderAuthManager } from "../src/provider-auth/provider-auth-manager.js";
import { ProviderAuthError } from "../src/provider-auth/types.js";
import { VaultBroker, type VaultBrokerOptions } from "../src/vault/broker.js";
import { VaultBrokerClient } from "../src/vault/client.js";
import { VaultError } from "../src/vault/errors.js";
import {
  ANTHROPIC_OAUTH_PINNED_PI_AI_VERSION,
  startDualStackCallbackServer,
} from "../src/vault/oauth-loopback.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import { resolveModelRuntimeOptions } from "../src/vault/runtime.js";
import { sanitizeSignInError } from "../src/vault/sign-in.js";
import { readVaultStoreCredentials } from "../src/vault/store.js";

const dirs: string[] = [];
const cleanups: Array<() => Promise<void> | void> = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) {
    try {
      await cleanup();
    } catch {
      /* best effort */
    }
  }
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function makeRoot(): { dir: string; paths: VaultPaths; authPath: string; modelsPath: string } {
  const dir = mkdtempSync(join(tmpdir(), "vault-sign-in-"));
  dirs.push(dir);
  const paths = testVaultPaths(join(dir, "vault"));
  return {
    dir,
    paths,
    authPath: join(dir, "agent", "auth.json"),
    modelsPath: join(dir, "agent", "models.json"),
  };
}

function writeMarker(paths: VaultPaths): void {
  mkdirSync(dirname(paths.markerPath), { recursive: true });
  writeFileSync(paths.markerPath, "installed\n");
}

function currentUid(): number {
  return typeof process.getuid === "function" ? process.getuid() : 0;
}

async function startBroker(
  paths: VaultPaths,
  overrides: Partial<VaultBrokerOptions> = {},
): Promise<VaultBroker> {
  const broker = new VaultBroker({
    paths,
    ownerUid: currentUid(),
    testMode: true,
    ...overrides,
  });
  await broker.start();
  cleanups.push(() => broker.stop());
  return broker;
}

/** Transparent Unix-socket tap recording every byte sent from broker -> client. */
async function startSocketTap(
  dir: string,
  targetSocketPath: string,
): Promise<{ tapSocketPath: string; serverChunks: string[] }> {
  const tapSocketPath = join(dir, "tap.sock");
  const serverChunks: string[] = [];
  const tapServer = createNetServer((clientSocket) => {
    const upstream = createConnection(targetSocketPath);
    clientSocket.on("data", (chunk) => {
      if (!upstream.destroyed) upstream.write(chunk);
    });
    upstream.on("data", (chunk) => {
      serverChunks.push(chunk.toString("utf8"));
      if (!clientSocket.destroyed) clientSocket.write(chunk);
    });
    const closeBoth = (): void => {
      clientSocket.destroy();
      upstream.destroy();
    };
    clientSocket.on("end", () => upstream.end());
    upstream.on("end", () => clientSocket.end());
    clientSocket.on("error", closeBoth);
    upstream.on("error", closeBoth);
  });
  await new Promise<void>((resolve, reject) => {
    tapServer.once("error", reject);
    tapServer.listen(tapSocketPath, () => {
      tapServer.off("error", reject);
      resolve();
    });
  });
  cleanups.push(
    () =>
      new Promise<void>((resolve) => {
        tapServer.close(() => resolve());
      }),
  );
  return { tapSocketPath, serverChunks };
}

async function waitFor(predicate: () => boolean, timeoutMs = 5_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  if (predicate()) return;
  throw new Error("Timed out waiting for condition");
}

function makeExtensionProvider(id: string): Provider {
  return {
    id,
    name: "Custom Extension",
    auth: {
      apiKey: {
        name: "Custom API key",
        login: async (interaction) => ({
          type: "api_key",
          key: await interaction.prompt({ type: "secret", message: "Key" }),
        }),
        resolve: async ({ credential }) =>
          credential?.key ? { auth: { apiKey: credential.key } } : undefined,
      },
      oauth: {
        name: "Custom OAuth",
        login: async (interaction) => {
          interaction.notify({
            type: "auth_url",
            url: "https://ext.example.com/oauth/authorize",
          });
          const code = await interaction.prompt({
            type: "manual_code",
            message: "Paste code",
          });
          return {
            type: "oauth",
            access: `ext-access-${code}`,
            refresh: `ext-refresh-${code}`,
            expires: Date.now() + 3_600_000,
          };
        },
        refresh: async (credential) => credential,
        toAuth: async (credential) => ({ apiKey: credential.access }),
      },
    },
    getModels: () => [],
  } as unknown as Provider;
}

describe("vault slice 2: sign-in inside the broker", () => {
  it("streams events and prompts, stores real credentials only in broker, and never sends a token over the control socket", async () => {
    const { dir, paths } = makeRoot();
    const realAccess = "sk-ant-oat01-REALACCESSSECRET0123456789ABCDEF";
    const realRefresh = "sk-ant-ort01-REALREFRESHSECRET0123456789ABCDEF";
    const receivedDeviceIds: Array<string | undefined> = [];

    await startBroker(paths, {
      providerLogin: async (providerId, method, interaction, options) => {
        expect(providerId).toBe("anthropic");
        expect(method).toBe("oauth");
        receivedDeviceIds.push(options?.getDeviceId?.());

        interaction.notify({
          type: "info",
          message: "Preparing Anthropic sign-in",
          links: [{ url: "https://docs.anthropic.com", label: "Docs" }],
        });
        const mode = await interaction.prompt({
          type: "select",
          message: "Select login mode",
          options: [
            { id: "browser", label: "Browser" },
            { id: "copy_code", label: "Copy code" },
          ],
        });
        expect(mode).toBe("copy_code");

        const domain = await interaction.prompt({
          type: "text",
          message: "Optional workspace domain",
          placeholder: "example.com",
        });
        expect(domain).toBe("acme.example");

        const pin = await interaction.prompt({
          type: "secret",
          message: "One-time verification pin",
        });
        expect(pin).toBe("987654");

        interaction.notify({
          type: "device_code",
          verificationUri: "https://claude.ai/device",
          userCode: "ABCD-EFGH",
        });
        interaction.notify({
          type: "auth_url",
          url: "https://claude.ai/oauth/authorize?state=xyz",
          instructions: "Approve in browser",
        });

        const code = await interaction.prompt({
          type: "manual_code",
          message: "Paste authorization code",
          placeholder: "code#state",
        });
        expect(code).toBe("auth-code-42");

        interaction.notify({ type: "progress", message: "Exchanging code..." });
        return {
          type: "oauth",
          access: realAccess,
          refresh: realRefresh,
          expires: Date.now() + 3_600_000,
        };
      },
    });

    const { tapSocketPath, serverChunks } = await startSocketTap(dir, paths.controlSocketPath);
    const client = new VaultBrokerClient({
      socketPath: tapSocketPath,
      paths,
      testMode: true,
    });

    const seenEvents: AuthEvent[] = [];
    const seenPrompts: AuthPrompt["type"][] = [];
    const answers = ["copy_code", "acme.example", "987654", "auth-code-42"];
    const interaction: AuthInteraction = {
      notify: (event) => {
        seenEvents.push(event);
      },
      prompt: async (prompt) => {
        seenPrompts.push(prompt.type);
        return answers.shift() ?? "";
      },
    };

    const result = await client.signIn({
      providerId: "anthropic",
      method: "oauth",
      interaction,
      deviceId: "11111111-2222-3333-4444-555555555555",
    });

    // Only { providerId, type } comes back across the control socket.
    expect(result).toEqual({ providerId: "anthropic", type: "oauth" });
    expect(Object.keys(result).sort()).toEqual(["providerId", "type"]);
    expect(receivedDeviceIds).toEqual(["11111111-2222-3333-4444-555555555555"]);
    expect(seenPrompts).toEqual(["select", "text", "secret", "manual_code"]);
    expect(seenEvents.map((event) => event.type)).toEqual([
      "info",
      "device_code",
      "auth_url",
      "progress",
    ]);

    // Every raw byte received from the broker over the control socket contains zero real secrets.
    const wireText = serverChunks.join("");
    expect(wireText).not.toContain(realAccess);
    expect(wireText).not.toContain(realRefresh);
    expect(wireText).not.toContain("REALACCESSSECRET");
    expect(wireText).not.toContain("REALREFRESHSECRET");

    // The encrypted broker store holds the real tokens; ensureFresh returns only placeholders.
    const stored = readVaultStoreCredentials(paths).get("anthropic");
    expect(stored).toMatchObject({
      type: "oauth",
      access: realAccess,
      refresh: realRefresh,
    });
    const placeholder = await client.ensureFresh("anthropic");
    expect(placeholder?.type).toBe("oauth");
    if (placeholder?.type === "oauth") {
      expect(placeholder.access).not.toBe(realAccess);
      expect(placeholder.refresh).not.toBe(realRefresh);
      expect(placeholder.access).not.toContain("REALACCESSSECRET");
      expect(placeholder.refresh).not.toContain("REALREFRESHSECRET");
    }

    const status = await client.status();
    expect(status.recentChanges[0]).toMatchObject({ type: "put", providerId: "anthropic" });
  });

  it("drives broker sign-in through ProviderAuthManager with prompts, server browser launch, and no modelRuntime.login", async () => {
    const { dir, paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    const realAccess = "sk-ant-oat01-SERVERNEVERHOLDS0123456789";
    const realRefresh = "sk-ant-ort01-SERVERNEVERHOLDSREFRESH012345";

    await startBroker(paths, {
      providerLogin: async (_providerId, _method, interaction) => {
        const chosen = await interaction.prompt({
          type: "select",
          message: "Select Anthropic login method:",
          options: [
            { id: "browser", label: "Browser login" },
            { id: "copy_code", label: "Copy code login" },
          ],
        });
        expect(chosen).toBe("copy_code");
        interaction.notify({
          type: "auth_url",
          url: "https://claude.ai/oauth/authorize?client_id=test",
          instructions: "Sign in and copy the code",
        });
        const pasted = await interaction.prompt({
          type: "manual_code",
          message: "Paste code",
        });
        expect(pasted).toBe("copied-code-99");
        return {
          type: "oauth",
          access: realAccess,
          refresh: realRefresh,
          expires: Date.now() + 3_600_000,
        };
      },
    });

    const { tapSocketPath, serverChunks } = await startSocketTap(dir, paths.controlSocketPath);
    const tapClient = new VaultBrokerClient({
      socketPath: tapSocketPath,
      paths,
      testMode: true,
    });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true, brokerClient: tapClient },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const loginSpy = vi.spyOn(runtime, "login");
    const openBrowser = vi.fn();
    let changedCount = 0;

    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
      openBrowser,
      onCredentialsChanged: () => {
        changedCount += 1;
      },
    });

    const started = manager.startFlow("anthropic", "server_browser");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_prompt");

    // Answer the select prompt by display label; manager maps it to option id.
    manager.submitPromptResponse(started.flowId, "Copy code login");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");

    // Browser launch stays in the server and receives only the authorization URL.
    expect(openBrowser).toHaveBeenCalledTimes(1);
    expect(openBrowser).toHaveBeenCalledWith("https://claude.ai/oauth/authorize?client_id=test");

    manager.submitManualCode(started.flowId, "copied-code-99");
    await waitFor(() => manager.getFlow(started.flowId).status === "completed");

    // Server never ran modelRuntime.login and never saw the real token over the control socket.
    expect(loginSpy).not.toHaveBeenCalled();
    expect(changedCount).toBe(1);
    const wireText = serverChunks.join("");
    expect(wireText).not.toContain(realAccess);
    expect(wireText).not.toContain(realRefresh);
    expect(existsSync(authPath)).toBe(false);

    // ModelRuntime snapshot is synchronized with placeholder-only auth.
    const status = (await manager.getStatus()).find((entry) => entry.id === "anthropic");
    expect(status?.authenticated).toBe(true);
    expect(status?.credentialType).toBe("oauth");
    const auth = await runtime.getAuth("anthropic");
    expect(auth?.auth.apiKey).toBeDefined();
    expect(auth?.auth.apiKey).not.toBe(realAccess);
    expect(auth?.auth.apiKey).toContain("sk-ant-oat01-");
  });

  it("runs the loopback OAuth callback server inside the broker and cancels the manual prompt when callback wins", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    const realAccess = "sk-ant-oat01-CALLBACKSECRET0123456789";
    let callbackUrl = "";
    let callbackServerClosed = false;
    let releaseTokenExchange!: () => void;
    const tokenExchangeGate = new Promise<void>((resolve) => {
      releaseTokenExchange = resolve;
    });

    await startBroker(paths, {
      providerLogin: async (_providerId, _method, interaction) => {
        let resolveCallback!: (code: string) => void;
        const callbackPromise = new Promise<string>((resolve) => {
          resolveCallback = resolve;
        });
        const server = createHttpServer((req, res) => {
          const parsed = new URL(req.url ?? "/", "http://127.0.0.1");
          const code = parsed.searchParams.get("code") ?? "";
          res.writeHead(200, { "content-type": "text/plain" });
          res.end("ok");
          resolveCallback(code);
        });
        await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
        const address = server.address();
        if (!address || typeof address === "string") throw new Error("Expected TCP address");
        callbackUrl = `http://127.0.0.1:${address.port}/callback`;

        interaction.notify({
          type: "auth_url",
          url: `${callbackUrl}?state=loopback`,
          instructions: "Complete login in browser",
        });

        const manualAbort = new AbortController();
        const manualPromise = interaction
          .prompt({
            type: "manual_code",
            message: "Paste code if callback fails",
            signal: AbortSignal.any([manualAbort.signal, interaction.signal]),
          })
          .catch(() => "");

        try {
          const code = await Promise.race([
            callbackPromise,
            manualPromise.then((v) => v || new Promise<string>(() => {})),
          ]);
          expect(code).toBe("loopback-code-77");
          // Abort the manual prompt first (like waitForCallbackOrManualInput) and wait until
          // the test observes prompt_cancel cleared awaiting_manual_code before completing.
          manualAbort.abort();
          await tokenExchangeGate;
          return {
            type: "oauth",
            access: realAccess,
            refresh: "sk-ant-ort01-CALLBACKREFRESH0123456789",
            expires: Date.now() + 3_600_000,
          };
        } finally {
          manualAbort.abort();
          server.close();
          server.closeAllConnections();
          callbackServerClosed = true;
        }
      },
    });

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    const started = manager.startFlow("anthropic", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");
    expect(callbackUrl).toMatch(/^http:\/\/127\.0\.0\.1:\d+\/callback$/);

    // Hit the broker's loopback callback directly (simulating browser redirect).
    const response = await fetch(`${callbackUrl}?code=loopback-code-77`);
    expect(response.status).toBe(200);

    // Prove prompt_cancel cleared awaiting_manual_code -> awaiting_external before completion.
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_external");
    releaseTokenExchange();

    await waitFor(() => manager.getFlow(started.flowId).status === "completed");
    expect(callbackServerClosed).toBe(true);
    expect(readVaultStoreCredentials(paths).get("anthropic")).toMatchObject({
      type: "oauth",
      access: realAccess,
    });
  });

  it("leaves nothing stored when cancelled via ProviderAuthManager or socket disconnect", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);

    let releaseLateLogin: (() => void) | undefined;
    let brokerAborted = false;

    await startBroker(paths, {
      providerLogin: async (_providerId, _method, interaction) => {
        interaction.signal.addEventListener("abort", () => {
          brokerAborted = true;
        });
        interaction.notify({
          type: "auth_url",
          url: "https://auth.openai.com/authorize?state=cancel-me",
        });
        // Even if a provider ignores abort and resolves later with a credential, nothing is stored.
        await new Promise<void>((resolve) => {
          releaseLateLogin = resolve;
        });
        return {
          type: "oauth",
          access: "should-never-be-stored-access",
          refresh: "should-never-be-stored-refresh",
          expires: Date.now() + 3_600_000,
        };
      },
    });

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    const started = manager.startFlow("openai-codex", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_external");

    const cancelled = manager.cancelFlow(started.flowId, "User changed mind");
    expect(cancelled.status).toBe("cancelled");
    await waitFor(() => brokerAborted);

    releaseLateLogin?.();
    await new Promise((resolve) => setTimeout(resolve, 40));

    expect(readVaultStoreCredentials(paths).size).toBe(0);
    expect(await resolved.vault!.client.list()).toEqual([]);

    // Also verify raw client socket disconnect aborts the broker flow and stores nothing.
    brokerAborted = false;
    const rawSocket = createConnection(paths.controlSocketPath);
    await new Promise<void>((resolve) => rawSocket.once("connect", resolve));
    rawSocket.write(
      `${JSON.stringify({ op: "signIn", providerId: "openai-codex", method: "oauth" })}\n`,
    );
    await new Promise<void>((resolve) => rawSocket.once("data", () => resolve()));
    rawSocket.destroy();
    await waitFor(() => brokerAborted);
    releaseLateLogin?.();
    await new Promise((resolve) => setTimeout(resolve, 40));
    expect(readVaultStoreCredentials(paths).size).toBe(0);
  });

  it("leaves nothing stored on broker sign-in timeout and on ProviderAuthManager flow expiry", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    let releaseSlowLogin: (() => void) | undefined;
    let signalAborted = false;

    await startBroker(paths, {
      providerLogin: async (_providerId, _method, interaction) => {
        interaction.signal.addEventListener("abort", () => {
          signalAborted = true;
        });
        await new Promise<void>((resolve) => {
          releaseSlowLogin = resolve;
        });
        return {
          type: "oauth",
          access: "timed-out-access-secret",
          refresh: "timed-out-refresh-secret",
          expires: Date.now() + 3_600_000,
        };
      },
    });

    // 1. Broker-enforced timeoutMs.
    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });
    await expect(
      client.signIn({
        providerId: "anthropic",
        method: "oauth",
        timeoutMs: 40,
        interaction: {
          notify: () => {},
          prompt: () => new Promise(() => {}),
        },
      }),
    ).rejects.toMatchObject({
      code: "timeout",
      message: "Sign-in timed out",
    });
    expect(signalAborted).toBe(true);
    releaseSlowLogin?.();
    await new Promise((resolve) => setTimeout(resolve, 40));
    expect(readVaultStoreCredentials(paths).size).toBe(0);

    // 2. ProviderAuthManager flow TTL expiry.
    signalAborted = false;
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
      flowTtlMs: 50,
    });
    const started = manager.startFlow("anthropic", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "expired");
    await waitFor(() => signalAborted);
    releaseSlowLogin?.();
    await new Promise((resolve) => setTimeout(resolve, 40));
    expect(readVaultStoreCredentials(paths).size).toBe(0);
  });

  it("refuses unknown providers in the broker and falls back to auth.json through ProviderAuthManager", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    await startBroker(paths);

    // Direct broker call refuses an unknown provider.
    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });
    await expect(
      client.signIn({
        providerId: "custom-ext",
        method: "oauth",
        interaction: {
          notify: () => {},
          prompt: async () => "unused",
        },
      }),
    ).rejects.toMatchObject({
      code: "refused",
      message: "The vault signs in built-in providers only",
    });

    // Through ProviderAuthManager, an unknown extension provider falls back to auth.json as today.
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    runtime.registerNativeProvider(makeExtensionProvider("custom-ext"));

    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    const started = manager.startFlow("custom-ext", "none");
    await waitFor(() => manager.getFlow(started.flowId).status === "awaiting_manual_code");
    manager.submitManualCode(started.flowId, "ext42");
    await waitFor(() => manager.getFlow(started.flowId).status === "completed");

    // Stored in auth.json, not in the broker.
    expect(readVaultStoreCredentials(paths).has("custom-ext")).toBe(false);
    expect(JSON.parse(readFileSync(authPath, "utf8"))["custom-ext"]).toMatchObject({
      type: "oauth",
      access: "ext-access-ext42",
    });

    // Extension API-key provider also falls back to auth.json.
    await manager.setApiKey("custom-ext", "ext-api-key-999");
    expect(readVaultStoreCredentials(paths).has("custom-ext")).toBe(false);
    expect(JSON.parse(readFileSync(authPath, "utf8"))["custom-ext"]).toEqual({
      type: "api_key",
      key: "ext-api-key-999",
    });
  });

  it("forwards typed API keys straight to broker put without modelRuntime.login and refuses non-literal keys", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    await startBroker(paths);

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const loginSpy = vi.spyOn(runtime, "login");
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    const realKey = "sk-ant-api03-TYPEDONPHONEKEY0123456789";
    await manager.setApiKey("anthropic", realKey);

    expect(loginSpy).not.toHaveBeenCalled();
    expect(existsSync(authPath)).toBe(false);
    expect(readVaultStoreCredentials(paths).get("anthropic")).toEqual({
      type: "api_key",
      key: realKey,
    });

    // ModelRuntime gets only a placeholder, never the real typed key.
    const auth = await runtime.getAuth("anthropic");
    expect(auth?.auth.apiKey).toBeDefined();
    expect(auth?.auth.apiKey).not.toBe(realKey);
    expect(auth?.auth.apiKey).not.toContain("TYPEDONPHONEKEY");

    // Command/template keys for a broker-known provider are refused and never fall back to auth.json.
    await expect(manager.setApiKey("anthropic", "!cat /etc/passwd")).rejects.toBeInstanceOf(
      ProviderAuthError,
    );
    expect(existsSync(authPath)).toBe(false);
    expect(readVaultStoreCredentials(paths).get("anthropic")).toEqual({
      type: "api_key",
      key: realKey,
    });
  });

  it("fails closed when the broker is unavailable or vault config is untrusted", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const loginSpy = vi.spyOn(runtime, "login");
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    // OAuth fails closed without falling back to modelRuntime.login.
    const flow = manager.startFlow("anthropic", "none");
    await waitFor(() => manager.getFlow(flow.flowId).status === "failed");
    expect(manager.getFlow(flow.flowId).error).toContain("Credential vault unavailable");
    expect(loginSpy).not.toHaveBeenCalled();

    // setApiKey fails closed with 503 ProviderAuthError.
    await expect(
      manager.setApiKey("anthropic", "sk-ant-api03-UNAVAILABLE0123456789"),
    ).rejects.toMatchObject({
      status: 503,
      message: expect.stringContaining("Credential vault unavailable"),
    });
    expect(loginSpy).not.toHaveBeenCalled();

    // Even when a broker IS reachable, an untrusted installed config fails closed.
    await startBroker(paths);
    const untrustedManager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: {
        client: resolved.vault!.client,
        configError:
          "Credential vault unavailable: installed vault config is missing or not root-owned",
      },
    });
    const untrustedFlow = untrustedManager.startFlow("anthropic", "none");
    await waitFor(() => untrustedManager.getFlow(untrustedFlow.flowId).status === "failed");
    expect(untrustedManager.getFlow(untrustedFlow.flowId).error).toContain(
      "installed vault config is missing or not root-owned",
    );
    await expect(
      untrustedManager.setApiKey("anthropic", "sk-ant-api03-UNTRUSTED0123456789"),
    ).rejects.toMatchObject({
      status: 503,
      message: expect.stringContaining("installed vault config is missing or not root-owned"),
    });
    expect(readVaultStoreCredentials(paths).size).toBe(0);
  });

  it("scrubs secrets from broker sign-in errors, rejects unsafe URLs, and enforces peer UID", async () => {
    const { paths } = makeRoot();
    const leakedBearer = "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.SIGNATURE0123456789";

    await startBroker(paths, {
      providerLogin: async (providerId, _method, interaction) => {
        if (providerId === "openai-codex") {
          interaction.notify({ type: "auth_url", url: "javascript:alert(1)" });
          return {
            type: "oauth",
            access: "unused",
            refresh: "unused",
            expires: Date.now() + 3_600_000,
          };
        }
        throw new Error(
          `Token exchange failed: Bearer ${leakedBearer}; body={"access_token":"sk-ant-oat01-SECRETBODY0123456789"}\n    at secretFrame (/app/internal.js:1:1)`,
        );
      },
    });

    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });

    // Error message has secrets, response body, and stack trace stripped.
    let caughtError: unknown;
    try {
      await client.signIn({
        providerId: "anthropic",
        method: "oauth",
        interaction: { notify: () => {}, prompt: async () => "" },
      });
    } catch (error) {
      caughtError = error;
    }
    expect(caughtError).toBeInstanceOf(VaultError);
    const message = (caughtError as Error).message;
    expect(message).not.toContain(leakedBearer);
    expect(message).not.toContain("SECRETBODY");
    expect(message).not.toContain("secretFrame");
    expect(message).not.toContain("\n");

    // Unsafe auth_url is rejected inside the broker and nothing is stored.
    const notified: AuthEvent[] = [];
    await expect(
      client.signIn({
        providerId: "openai-codex",
        method: "oauth",
        interaction: {
          notify: (event) => notified.push(event),
          prompt: async () => "",
        },
      }),
    ).rejects.toMatchObject({
      code: "failed",
      message: "Provider returned an unsafe sign-in URL",
    });
    expect(notified).toEqual([]);
    expect(readVaultStoreCredentials(paths).size).toBe(0);

    // Mismatched peer UID is refused identically to other control calls (client side and broker side).
    const wrongPeerClient = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      expectedPeerUid: currentUid() + 9999,
      testMode: true,
    });
    await expect(
      wrongPeerClient.signIn({
        providerId: "anthropic",
        method: "oauth",
        interaction: { notify: () => {}, prompt: async () => "" },
      }),
    ).rejects.toMatchObject({ code: "forbidden" });

    const { paths: otherPaths } = makeRoot();
    await startBroker(otherPaths, { ownerUid: currentUid() + 9999 });
    const rejectedByBrokerClient = new VaultBrokerClient({
      socketPath: otherPaths.controlSocketPath,
      paths: otherPaths,
      testMode: true,
    });
    await expect(
      rejectedByBrokerClient.signIn({
        providerId: "anthropic",
        method: "oauth",
        interaction: { notify: () => {}, prompt: async () => "" },
      }),
    ).rejects.toMatchObject({
      code: "forbidden",
      message: "Caller user is not the vault owner",
    });
  });

  it("never leaks JSON-quoted tokens or provider error bodies through sanitizeSignInError, the socket, or flow errors", async () => {
    const rawCases: Array<{ input: Error; expected: string; forbidden: string[] }> = [
      {
        input: new Error(
          'OpenAI Codex token exchange response missing fields: {"access_token":"opaque_real_access_123456","refresh_token":"rt_real_refresh_789012"}',
        ),
        expected: "Provider returned an invalid sign-in response",
        forbidden: ["opaque_real_access_123456", "rt_real_refresh_789012"],
      },
      {
        input: new Error(
          'Kimi Code token poll response missing fields: {"access_token":"kimi_secret_token_abc","refresh_token":"kimi_secret_refresh_xyz"}',
        ),
        expected: "Provider returned an invalid sign-in response",
        forbidden: ["kimi_secret_token_abc", "kimi_secret_refresh_xyz"],
      },
      {
        input: new Error(
          'Invalid OpenAI Codex device auth token response: {"authorization_code":"ac_real_123","code_verifier":"cv_real_456"}',
        ),
        expected: "Provider returned an invalid sign-in response",
        forbidden: ["ac_real_123", "cv_real_456"],
      },
      {
        input: new Error(
          '400 Bad Request: {"token":"tid=REALCOPILOTSECRET;exp=9999;proxy-ep=proxy.individual.githubcopilot.com;"}',
        ),
        expected: "Sign-in failed (HTTP 400)",
        forbidden: ["REALCOPILOTSECRET", "proxy.individual.githubcopilot.com"],
      },
      {
        input: new Error("Unexpected upstream failure: opaque_unprefixed_secret_987654321"),
        expected: "Sign-in failed",
        forbidden: ["opaque_unprefixed_secret_987654321"],
      },
      {
        input: new Error("OAuth state mismatch"),
        expected: "OAuth state mismatch",
        forbidden: [],
      },
      {
        input: new Error("Port 1455 is in use, probably by another session"),
        expected: "OAuth callback port 1455 is already in use",
        forbidden: [],
      },
    ];

    for (const testCase of rawCases) {
      const sanitized = sanitizeSignInError(testCase.input);
      expect(sanitized).toBe(testCase.expected);
      for (const secret of testCase.forbidden) {
        expect(sanitized).not.toContain(secret);
      }
    }

    // Defense in depth: even a broker-authored VaultError scrubs JSON-quoted keys and inline bodies.
    const scrubbedVaultErr = sanitizeSignInError(
      new VaultError(
        "failed",
        'Rejected "access_token":"opaque_vault_tok_1" and {"refresh_token":"opaque_vault_ref_2"}',
      ),
    );
    expect(scrubbedVaultErr).not.toContain("opaque_vault_tok_1");
    expect(scrubbedVaultErr).not.toContain("opaque_vault_ref_2");
    expect(scrubbedVaultErr).not.toContain("{");

    // End-to-end: raw provider error bodies never cross control.sock or reach ProviderAuthManager flow.error.
    const { dir, paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    const leakedBodyError =
      'OpenAI Codex token exchange response missing fields: {"access_token":"opaque_wire_access_999","refresh_token":"rt_wire_refresh_888"}';
    await startBroker(paths, {
      providerLogin: async () => {
        throw new Error(leakedBodyError);
      },
    });
    const { tapSocketPath, serverChunks } = await startSocketTap(dir, paths.controlSocketPath);
    const tapClient = new VaultBrokerClient({
      socketPath: tapSocketPath,
      paths,
      testMode: true,
    });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true, brokerClient: tapClient },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    const loggedLines: string[] = [];
    const origStdoutWrite = process.stdout.write.bind(process.stdout);
    const origStderrWrite = process.stderr.write.bind(process.stderr);
    const stdoutSpy = vi.spyOn(process.stdout, "write").mockImplementation(((
      chunk: string | Uint8Array,
      ...rest: unknown[]
    ) => {
      loggedLines.push(typeof chunk === "string" ? chunk : Buffer.from(chunk).toString("utf8"));
      return (origStdoutWrite as (...args: unknown[]) => boolean)(chunk, ...rest);
    }) as typeof process.stdout.write);
    const stderrSpy = vi.spyOn(process.stderr, "write").mockImplementation(((
      chunk: string | Uint8Array,
      ...rest: unknown[]
    ) => {
      loggedLines.push(typeof chunk === "string" ? chunk : Buffer.from(chunk).toString("utf8"));
      return (origStderrWrite as (...args: unknown[]) => boolean)(chunk, ...rest);
    }) as typeof process.stderr.write);
    cleanups.push(() => {
      stdoutSpy.mockRestore();
      stderrSpy.mockRestore();
    });

    const flow = manager.startFlow("openai-codex", "none");
    await waitFor(() => manager.getFlow(flow.flowId).status === "failed");
    const snapshot = manager.getFlow(flow.flowId);
    expect(snapshot.error).toBe("Provider returned an invalid sign-in response");
    expect(snapshot.error).not.toContain("opaque_wire_access_999");
    expect(snapshot.error).not.toContain("rt_wire_refresh_888");
    const wireText = serverChunks.join("");
    expect(wireText).not.toContain("opaque_wire_access_999");
    expect(wireText).not.toContain("rt_wire_refresh_888");
    const logText = loggedLines.join("");
    expect(logText).not.toContain("opaque_wire_access_999");
    expect(logText).not.toContain("rt_wire_refresh_888");
  });

  it("pins the copied Anthropic OAuth constants to the installed @earendil-works/pi-ai version", () => {
    let current = dirname(
      fileURLToPath(import.meta.resolve("@earendil-works/pi-ai/providers/all")),
    );
    let installedVersion: string | undefined;
    for (let depth = 0; depth < 6; depth += 1) {
      const candidate = join(current, "package.json");
      if (existsSync(candidate)) {
        const pkg = JSON.parse(readFileSync(candidate, "utf8")) as {
          name?: string;
          version?: string;
        };
        if (pkg.name === "@earendil-works/pi-ai") {
          installedVersion = pkg.version;
          break;
        }
      }
      const parent = dirname(current);
      if (parent === current) break;
      current = parent;
    }
    expect(
      installedVersion,
      "Re-verify Anthropic OAuth constants in server/src/vault/oauth-loopback.ts and the OpenAI Codex dual-stack wrapper in server/src/vault/sign-in.ts (port 1455, .catch(() => undefined) fallback to manual_code, and auth_url before manual_code)",
    ).toBe(ANTHROPIC_OAUTH_PINNED_PI_AI_VERSION);
  });

  it("answers 400 without crashing the broker on malformed callback URLs and still handles valid callbacks", async () => {
    const port = await pickDualStackFreePort();
    const ac = new AbortController();
    const callback = await startDualStackCallbackServer({
      providerName: "OpenAI",
      preferredPort: port,
      path: "/auth/callback",
      state: "expected-state-123",
      allowEphemeralFallback: false,
      signal: ac.signal,
    });
    cleanups.push(() => callback.close());

    const rawResponse = await new Promise<string>((resolve, reject) => {
      const socket = createConnection({ host: "127.0.0.1", port: callback.port }, () => {
        socket.write("GET //[::1 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
      });
      let data = "";
      socket.setEncoding("utf8");
      socket.on("data", (chunk) => {
        data += chunk;
      });
      socket.on("end", () => resolve(data));
      socket.on("error", reject);
    });
    expect(rawResponse).toContain("400");
    expect(rawResponse).toContain("Invalid callback URL.");

    const okRes = await fetch(
      `http://127.0.0.1:${callback.port}/auth/callback?code=good-code-1&state=expected-state-123`,
    );
    expect(okRes.status).toBe(200);
    expect(await callback.wait()).toBe("good-code-1");
  });

  async function pickDualStackFreePort(): Promise<number> {
    for (let attempt = 0; attempt < 16; attempt += 1) {
      const s4 = createNetServer();
      const port = await new Promise<number>((resolve, reject) => {
        s4.once("error", reject);
        s4.listen({ host: "127.0.0.1", port: 0 }, () => {
          const addr = s4.address();
          resolve(typeof addr === "object" && addr ? addr.port : 0);
        });
      });
      const s6 = createNetServer();
      const v6Ok = await new Promise<boolean>((resolve) => {
        s6.once("error", () => resolve(false));
        s6.listen({ host: "::1", port, ipv6Only: true }, () => resolve(true));
      });
      await Promise.all([
        new Promise<void>((resolve) => s4.close(() => resolve())),
        v6Ok ? new Promise<void>((resolve) => s6.close(() => resolve())) : Promise.resolve(),
      ]);
      if (v6Ok && port > 0 && port !== 1455 && port !== 53692) return port;
    }
    throw new Error("Could not allocate a free dual-stack loopback port for test");
  }

  it("keeps Anthropic PKCE code_verifier private (state !== verifier) and dual-binds 127.0.0.1 and ::1", async () => {
    const { dir, paths } = makeRoot();
    const preferredPort = await pickDualStackFreePort();
    await startBroker(paths, { testAnthropicPreferredPort: preferredPort });

    // Squat [::1]:<preferredPort> like a same-Mac agent trying to hijack Anthropic's preferred localhost port.
    const squatter = createNetServer();
    await new Promise<void>((resolve, reject) => {
      squatter.once("error", reject);
      squatter.listen({ host: "::1", port: preferredPort, ipv6Only: true }, () => {
        squatter.off("error", reject);
        resolve();
      });
    });
    cleanups.push(
      () =>
        new Promise<void>((resolve) => {
          squatter.close(() => resolve());
        }),
    );

    const realFetch = globalThis.fetch;
    let exchangedBody: Record<string, unknown> | undefined;
    const realAccess = "sk-ant-oat01-DUALSTACKANTHROPICACCESS012345";
    const realRefresh = "sk-ant-ort01-DUALSTACKANTHROPICREFRESH01234";
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      if (url === "https://platform.claude.com/v1/oauth/token") {
        exchangedBody = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
        return new Response(
          JSON.stringify({
            access_token: realAccess,
            refresh_token: realRefresh,
            expires_in: 3600,
          }),
          { status: 200, headers: { "content-type": "application/json" } },
        );
      }
      return realFetch(input, init);
    });
    cleanups.push(() => fetchSpy.mockRestore());

    const { tapSocketPath, serverChunks } = await startSocketTap(dir, paths.controlSocketPath);
    const client = new VaultBrokerClient({
      socketPath: tapSocketPath,
      paths,
      testMode: true,
    });

    let authUrl = "";
    let anthropicCallbackCheck: Promise<void> | undefined;
    const browserResult = await client.signIn({
      providerId: "anthropic",
      method: "oauth",
      interaction: {
        notify: (event) => {
          if (event.type === "auth_url") {
            authUrl = event.url;
            const parsed = new URL(event.url);
            const redirectUri = new URL(parsed.searchParams.get("redirect_uri") ?? "");
            const state = parsed.searchParams.get("state") ?? "";
            const port = Number(redirectUri.port);
            // Must NOT reuse preferredPort while an agent occupies [::1]:<preferredPort>.
            expect(port).not.toBe(preferredPort);
            // Attempt to hijack [::1]:<port> after seeing auth_url must fail with EADDRINUSE.
            anthropicCallbackCheck = (async () => {
              const probe = createNetServer();
              const bindErr = await new Promise<NodeJS.ErrnoException | undefined>((resolve) => {
                probe.once("error", (err) => resolve(err as NodeJS.ErrnoException));
                probe.listen({ host: "::1", port, ipv6Only: true }, () => {
                  probe.close(() => resolve(undefined));
                });
              });
              expect(bindErr?.code).toBe("EADDRINUSE");
              // Deliver callback over IPv6 [::1] directly to the broker's dual-stack server.
              const cb = await realFetch(
                `http://[::1]:${port}/callback?code=anth-code-1&state=${encodeURIComponent(state)}`,
              );
              expect(cb.status).toBe(200);
            })();
          }
        },
        prompt: async (prompt) => {
          if (prompt.type === "select") return "browser";
          return new Promise<string>(() => {});
        },
      },
    });
    await anthropicCallbackCheck;

    expect(browserResult).toEqual({ providerId: "anthropic", type: "oauth" });
    expect(exchangedBody).toBeDefined();
    const parsedAuth = new URL(authUrl);
    const authState = parsedAuth.searchParams.get("state") ?? "";
    const authChallenge = parsedAuth.searchParams.get("code_challenge") ?? "";
    const exchangedVerifier = String(exchangedBody?.code_verifier ?? "");
    expect(authState.length).toBeGreaterThanOrEqual(32);
    expect(exchangedVerifier.length).toBeGreaterThanOrEqual(32);
    expect(authState).not.toBe(exchangedVerifier);
    expect(createHash("sha256").update(exchangedVerifier).digest("base64url")).toBe(authChallenge);
    expect(exchangedBody?.state).toBe(authState);
    expect(authUrl).not.toContain(exchangedVerifier);
    expect(serverChunks.join("")).not.toContain(exchangedVerifier);
    expect(serverChunks.join("")).not.toContain(realAccess);
    expect(readVaultStoreCredentials(paths).get("anthropic")).toMatchObject({
      type: "oauth",
      access: realAccess,
      refresh: realRefresh,
    });

    // copy_code mode also keeps code_verifier private inside the broker (state !== verifier).
    exchangedBody = undefined;
    let copyCodeUrl = "";
    const copyResult = await client.signIn({
      providerId: "anthropic",
      method: "oauth",
      interaction: {
        notify: (event) => {
          if (event.type === "auth_url") copyCodeUrl = event.url;
        },
        prompt: async (prompt) => {
          if (prompt.type === "select") return "copy_code";
          const state = new URL(copyCodeUrl).searchParams.get("state") ?? "";
          return `copied-code-2#${state}`;
        },
      },
    });
    expect(copyResult).toEqual({ providerId: "anthropic", type: "oauth" });
    const copyState = new URL(copyCodeUrl).searchParams.get("state") ?? "";
    const copyVerifier = String(exchangedBody?.code_verifier ?? "");
    expect(copyState).not.toBe(copyVerifier);
    expect(copyCodeUrl).not.toContain(copyVerifier);
  });

  it("dual-binds OpenAI Codex callback in the broker on configurable test port and fails closed when either loopback family is occupied", async () => {
    const { paths } = makeRoot();
    const codexPort = await pickDualStackFreePort();
    await startBroker(paths, { testCodexCallbackPort: codexPort });

    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });

    // 1. Squatting either [::1] or 127.0.0.1 on the Codex callback port fails closed before auth_url.
    for (const squat of [
      { host: "::1", ipv6Only: true },
      { host: "127.0.0.1", ipv6Only: false },
    ]) {
      const squatter = createNetServer();
      await new Promise<void>((resolve, reject) => {
        squatter.once("error", reject);
        squatter.listen({ host: squat.host, port: codexPort, ipv6Only: squat.ipv6Only }, () => {
          squatter.off("error", reject);
          resolve();
        });
      });
      try {
        const eventsWhileBlocked: AuthEvent[] = [];
        await expect(
          client.signIn({
            providerId: "openai-codex",
            method: "oauth",
            interaction: {
              notify: (event) => eventsWhileBlocked.push(event),
              prompt: async (prompt) => (prompt.type === "select" ? "browser" : ""),
            },
          }),
        ).rejects.toMatchObject({
          code: "failed",
          message: `OAuth callback port ${codexPort} is already in use`,
        });
        expect(eventsWhileBlocked).toEqual([]);
        expect(process.env.PI_OAUTH_CALLBACK_HOST).toBeUndefined();
      } finally {
        await new Promise<void>((resolve) => squatter.close(() => resolve()));
      }
    }

    // 2. With both loopback families free, the broker binds BOTH 127.0.0.1 and [::1] before
    //    emitting auth_url (no race window) and completes sign-in over either address family.
    //    Spy on HttpServer.prototype.listen to prove pi-ai's hardcoded port-1455 bind is redirected
    //    to RFC 5737 TEST-NET-1 (192.0.2.1) and never binds real 127.0.0.1:1455 in test mode.
    const listenCalls: Array<{ port?: number; host?: string }> = [];
    const originalListen = HttpServer.prototype.listen;
    const listenSpy = vi.spyOn(HttpServer.prototype, "listen").mockImplementation(function (
      this: HttpServer,
      ...args: unknown[]
    ) {
      const first = args[0];
      if (typeof first === "object" && first !== null) {
        const opts = first as { port?: number; host?: string };
        listenCalls.push({ port: opts.port, host: opts.host });
      } else if (typeof first === "number") {
        const host = typeof args[1] === "string" ? args[1] : undefined;
        listenCalls.push({ port: first, host });
      }
      return originalListen.apply(this, args as Parameters<HttpServer["listen"]>);
    });
    cleanups.push(() => listenSpy.mockRestore());

    const jwtPayload = Buffer.from(
      JSON.stringify({ "https://api.openai.com/auth": { chatgpt_account_id: "acct_codex_123" } }),
    ).toString("base64url");
    const fakeCodexJwt = `eyJhbGciOiJSUzI1NiJ9.${jwtPayload}.CODEXSIGNATURE0123456789`;
    const realFetch = globalThis.fetch;
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      if (url === "https://auth.openai.com/oauth/token") {
        // Give the loopback callback's 200 HTML response a turn to flush before callback.close().
        await new Promise((resolve) => setTimeout(resolve, 15));
        return new Response(
          JSON.stringify({
            access_token: fakeCodexJwt,
            refresh_token: "rt_codex_refresh_0123456789",
            expires_in: 3600,
          }),
          { status: 200, headers: { "content-type": "application/json" } },
        );
      }
      return realFetch(input, init);
    });
    cleanups.push(() => fetchSpy.mockRestore());

    for (const callbackHost of ["[::1]", "127.0.0.1"] as const) {
      let codexCallbackCheck: Promise<void> | undefined;
      const result = await client.signIn({
        providerId: "openai-codex",
        method: "oauth",
        interaction: {
          notify: (event) => {
            if (event.type === "auth_url") {
              expect(process.env.PI_OAUTH_CALLBACK_HOST).toBeUndefined();
              const state = new URL(event.url).searchParams.get("state") ?? "";
              codexCallbackCheck = (async () => {
                // Both 127.0.0.1 and [::1] must already be bound by the broker (no race window).
                for (const probeTarget of [
                  { host: "127.0.0.1", ipv6Only: false },
                  { host: "::1", ipv6Only: true },
                ]) {
                  const probe = createNetServer();
                  const bindErr = await new Promise<NodeJS.ErrnoException | undefined>(
                    (resolve) => {
                      probe.once("error", (err) => resolve(err as NodeJS.ErrnoException));
                      probe.listen(
                        { host: probeTarget.host, port: codexPort, ipv6Only: probeTarget.ipv6Only },
                        () => probe.close(() => resolve(undefined)),
                      );
                    },
                  );
                  expect(bindErr?.code).toBe("EADDRINUSE");
                }
                const res = await realFetch(
                  `http://${callbackHost}:${codexPort}/auth/callback?code=codex-code-1&state=${encodeURIComponent(state)}`,
                );
                expect(res.status).toBe(200);
              })();
            }
          },
          prompt: async (prompt) => {
            if (prompt.type === "select") return "browser";
            return new Promise<string>(() => {});
          },
        },
      });
      await codexCallbackCheck;
      expect(result).toEqual({ providerId: "openai-codex", type: "oauth" });
      expect(process.env.PI_OAUTH_CALLBACK_HOST).toBeUndefined();
    }

    // Confirm the 192.0.2.1 test guard intercepted pi-ai's port-1455 bind and never bound loopback 1455.
    const port1455Calls = listenCalls.filter((call) => call.port === 1455);
    expect(port1455Calls.length).toBeGreaterThanOrEqual(2);
    expect(port1455Calls.every((call) => call.host === "192.0.2.1")).toBe(true);

    // 3. Aborting Codex sign-in also restores PI_OAUTH_CALLBACK_HOST cleanly.
    const cancelAc = new AbortController();
    await expect(
      client.signIn({
        providerId: "openai-codex",
        method: "oauth",
        interaction: {
          signal: cancelAc.signal,
          notify: (event) => {
            if (event.type === "auth_url") cancelAc.abort();
          },
          prompt: async (prompt) => {
            if (prompt.type === "select") return "browser";
            return new Promise<string>(() => {});
          },
        },
      }),
    ).rejects.toMatchObject({ code: "cancelled" });
    expect(process.env.PI_OAUTH_CALLBACK_HOST).toBeUndefined();

    expect(readVaultStoreCredentials(paths).get("openai-codex")).toMatchObject({
      type: "oauth",
      access: fakeCodexJwt,
      accountId: "acct_codex_123",
    });
  });

  it("completes real OpenRouter OAuth sign-in with refresh: '' without weakening literal or placeholder checks", async () => {
    const { dir, paths } = makeRoot();
    const oauthRefreshSpy = vi.fn(async (_providerId, credential) => credential);
    await startBroker(paths, { oauthRefresh: oauthRefreshSpy });

    const realKey = "sk-or-v1-OPENROUTERREALKEY0123456789ABCDEF";
    const realFetch = globalThis.fetch;
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      if (url === "https://openrouter.ai/api/v1/auth/keys") {
        await new Promise((resolve) => setTimeout(resolve, 15));
        return new Response(JSON.stringify({ key: realKey }), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return realFetch(input, init);
    });
    cleanups.push(() => fetchSpy.mockRestore());

    const { tapSocketPath, serverChunks } = await startSocketTap(dir, paths.controlSocketPath);
    const client = new VaultBrokerClient({
      socketPath: tapSocketPath,
      paths,
      testMode: true,
    });

    let callbackStatus: Promise<number> | undefined;
    const result = await client.signIn({
      providerId: "openrouter",
      method: "oauth",
      interaction: {
        notify: (event) => {
          if (event.type === "auth_url") {
            const callbackUrl = new URL(event.url).searchParams.get("callback_url") ?? "";
            callbackStatus = realFetch(`${callbackUrl}?code=or-code-42`).then((res) => res.status);
          }
        },
        prompt: () => new Promise<string>(() => {}),
      },
    });
    expect(await callbackStatus).toBe(200);
    expect(result).toEqual({ providerId: "openrouter", type: "oauth" });
    expect(serverChunks.join("")).not.toContain(realKey);

    expect(readVaultStoreCredentials(paths).get("openrouter")).toEqual({
      type: "oauth",
      access: realKey,
      refresh: "",
      expires: Number.MAX_SAFE_INTEGER,
    });

    // Placeholder preserves refresh: "", never returns real key, and never triggers refresh.
    const placeholder = await client.ensureFresh("openrouter", Number.MAX_SAFE_INTEGER);
    expect(placeholder).toBeDefined();
    expect(placeholder?.type).toBe("oauth");
    if (placeholder?.type === "oauth") {
      expect(placeholder.access).not.toBe(realKey);
      expect(placeholder.access).not.toContain("OPENROUTERREALKEY");
      expect(placeholder.refresh).toBe("");
      expect(placeholder.expires).toBe(Number.MAX_SAFE_INTEGER);
      // Placeholder echo is still refused.
      await expect(client.put("openrouter", placeholder)).rejects.toMatchObject({
        code: "refused",
      });
    }
    expect(oauthRefreshSpy).not.toHaveBeenCalled();

    // Expiring OAuth credentials with refresh: "" are still refused, as are command/template values.
    await expect(
      client.put("openrouter", {
        type: "oauth",
        access: "sk-or-v1-ANOTHERKEY0123456789ABCDEF",
        refresh: "",
        expires: Date.now() + 3_600_000,
      }),
    ).rejects.toMatchObject({ code: "refused" });
    await expect(
      client.put("openrouter", {
        type: "oauth",
        access: "!cat /etc/passwd",
        refresh: "",
        expires: Number.MAX_SAFE_INTEGER,
      }),
    ).rejects.toMatchObject({ code: "refused" });
  });

  it("restricts signIn to oauth only and refuses concurrent sign-in attempts on an active provider", async () => {
    const { paths } = makeRoot();
    let releaseFirstPrompt!: (value: string) => void;
    let firstPromptSeen = false;

    await startBroker(paths, {
      providerLogin: async (_providerId, _method, interaction) => {
        const code = await interaction.prompt({ type: "manual_code", message: "Enter code" });
        return {
          type: "oauth",
          access: `owner-access-${code}`,
          refresh: `owner-refresh-${code}`,
          expires: Date.now() + 3_600_000,
        };
      },
    });

    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });

    // 1. method: "api_key" is rejected so idle api_key sockets cannot starve OAuth sign-ins.
    await expect(
      client.signIn({
        providerId: "anthropic",
        method: "api_key",
        interaction: { notify: () => {}, prompt: async () => "unused" },
      }),
    ).rejects.toMatchObject({
      code: "bad_request",
      message: "signIn supports oauth only; use put for API keys",
    });

    // 2. An unrelated socket trying to start a second signIn on the same provider is refused
    // without killing the owner's in-progress sign-in.
    const firstSignIn = client.signIn({
      providerId: "anthropic",
      method: "oauth",
      interaction: {
        notify: () => {},
        prompt: () => {
          firstPromptSeen = true;
          return new Promise<string>((resolve) => {
            releaseFirstPrompt = resolve;
          });
        },
      },
    });
    await waitFor(() => firstPromptSeen);

    await expect(
      client.signIn({
        providerId: "anthropic",
        method: "oauth",
        interaction: { notify: () => {}, prompt: async () => "hijack" },
      }),
    ).rejects.toMatchObject({
      code: "refused",
      message: "A sign-in flow is already in progress for this provider",
    });

    releaseFirstPrompt("owner-ok");
    expect(await firstSignIn).toEqual({ providerId: "anthropic", type: "oauth" });
    expect(readVaultStoreCredentials(paths).get("anthropic")).toMatchObject({
      type: "oauth",
      access: "owner-access-owner-ok",
    });
  });

  it("blocks private, loopback, and IP GitHub Copilot enterprise domains before any outbound request", async () => {
    const { paths } = makeRoot();
    const privateDns: Record<string, string[]> = {
      "internal.corp.example": ["10.0.0.42"],
      "metadata.corp.example": ["169.254.169.254"],
      "v6local.corp.example": ["fc00::1"],
      "api-private.corp.example": ["93.184.216.34"],
      "api.api-private.corp.example": ["127.0.0.1"],
    };
    const broker = await startBroker(paths, {
      testSignInDnsLookup: async (hostname) => {
        const records = privateDns[hostname];
        if (!records) throw new Error("ENOTFOUND");
        return records;
      },
    });

    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async () => {
      throw new Error("Outbound fetch must not be called for rejected enterprise domains");
    });
    cleanups.push(() => fetchSpy.mockRestore());

    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });

    for (const badDomain of [
      "localhost",
      "127.0.0.1",
      "[::1]",
      "evil.localhost",
      "printer.local",
      "internal.corp.example",
      "metadata.corp.example",
      "v6local.corp.example",
      "api-private.corp.example",
    ]) {
      await expect(
        client.signIn({
          providerId: "github-copilot",
          method: "oauth",
          interaction: {
            notify: () => {},
            prompt: async () => badDomain,
          },
        }),
      ).rejects.toMatchObject({ code: "refused" });
    }
    expect(fetchSpy).not.toHaveBeenCalled();

    // derivedCopilotRoutes also rejects local-only proxy-ep hostnames.
    await client.put("github-copilot", {
      type: "oauth",
      access: "tid=acct;proxy-ep=proxy.localhost;secret=abcdef123456",
      refresh: "gho_copilotrefresh0123456789",
      expires: Date.now() + 3_600_000,
    });
    expect(broker.status().routes.filter((r) => r.channel === "copilot-token")).toEqual([]);
  });

  it("serializes ProviderAuthManager.startFlow supersede cleanly across fixed-port callback servers and rapid restarts", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);

    // Pick an unused port to simulate fixed-port providers like openai (1455) / radius (1456).
    const portProbe = createNetServer();
    const fixedPort = await new Promise<number>((resolve, reject) => {
      portProbe.once("error", reject);
      portProbe.listen({ host: "127.0.0.1", port: 0 }, () => {
        const addr = portProbe.address();
        const port = addr && typeof addr !== "string" ? addr.port : 0;
        portProbe.close(() => resolve(port));
      });
    });

    const startedAttempts: number[] = [];
    const broker = await startBroker(paths, {
      providerLogin: async (_providerId, _method, interaction) => {
        const attempt = startedAttempts.length + 1;
        startedAttempts.push(attempt);

        let resolveCallback!: (code: string) => void;
        const callbackResult = new Promise<string>((resolve) => {
          resolveCallback = resolve;
        });
        const server = createHttpServer((req, res) => {
          const parsed = new URL(req.url ?? "/", "http://127.0.0.1");
          res.writeHead(200, { "content-type": "text/plain" });
          res.end("ok");
          resolveCallback(parsed.searchParams.get("code") ?? "");
        });
        await new Promise<void>((resolve, reject) => {
          server.once("error", (err) => {
            server.close();
            reject(
              err instanceof Error && "code" in err && err.code === "EADDRINUSE"
                ? new Error(`Port ${fixedPort} is in use`)
                : err,
            );
          });
          server.listen(fixedPort, "127.0.0.1", () => resolve());
        });

        const manualAbort = new AbortController();
        const manualCode = interaction
          .prompt({
            type: "manual_code",
            message: "Paste callback URL",
            signal: AbortSignal.any([manualAbort.signal, interaction.signal]),
          })
          .then((input) => input.trim());

        try {
          const code = await Promise.race([callbackResult, manualCode]);
          return {
            type: "oauth",
            access: `fixed-port-access-${attempt}-${code}`,
            refresh: `fixed-port-refresh-${attempt}-${code}`,
            expires: Date.now() + 3_600_000,
          };
        } finally {
          manualAbort.abort();
          server.close();
          server.closeAllConnections();
        }
      },
    });

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    // 1. Supersede across the exact same fixed port via ProviderAuthManager (no EADDRINUSE, no refused).
    const firstFlow = manager.startFlow("openai", "none");
    await waitFor(() => manager.getFlow(firstFlow.flowId).status === "awaiting_manual_code");

    // Trigger rapid back-to-back supersede: Flow 2 is immediately superseded by Flow 3.
    const secondFlow = manager.startFlow("openai", "none");
    const thirdFlow = manager.startFlow("openai", "none");
    expect(manager.getFlow(firstFlow.flowId).status).toBe("cancelled");
    expect(manager.getFlow(secondFlow.flowId).status).toBe("cancelled");

    await waitFor(() => manager.getFlow(thirdFlow.flowId).status === "awaiting_manual_code");
    manager.submitManualCode(thirdFlow.flowId, "fixed-ok");
    await waitFor(() => manager.getFlow(thirdFlow.flowId).status === "completed");

    // Flow 2 should have exited without ever opening a broker socket once Flow 1 finished tearing down.
    expect(startedAttempts).toEqual([1, 2]);
    expect(readVaultStoreCredentials(paths).get("openai")).toMatchObject({
      type: "oauth",
      access: "fixed-port-access-2-fixed-ok",
    });

    // 2. broker.stop() awaits callback server teardown so the fixed port is immediately free.
    const fourthFlow = manager.startFlow("openai", "none");
    await waitFor(() => manager.getFlow(fourthFlow.flowId).status === "awaiting_manual_code");

    await broker.stop();
    await waitFor(() => manager.getFlow(fourthFlow.flowId).status === "failed");

    const verifyFree = createNetServer();
    await new Promise<void>((resolve, reject) => {
      verifyFree.once("error", reject);
      verifyFree.listen({ host: "127.0.0.1", port: fixedPort }, () => {
        verifyFree.close(() => resolve());
      });
    });
  });

  it("strips PI_OAUTH_CALLBACK_HOST and Kimi OAuth host env overrides once at broker start", async () => {
    const { paths } = makeRoot();
    const prevCallbackHost = process.env.PI_OAUTH_CALLBACK_HOST;
    const prevKimiCodeHost = process.env.KIMI_CODE_OAUTH_HOST;
    const prevKimiHost = process.env.KIMI_OAUTH_HOST;
    cleanups.push(() => {
      if (prevCallbackHost === undefined) delete process.env.PI_OAUTH_CALLBACK_HOST;
      else process.env.PI_OAUTH_CALLBACK_HOST = prevCallbackHost;
      if (prevKimiCodeHost === undefined) delete process.env.KIMI_CODE_OAUTH_HOST;
      else process.env.KIMI_CODE_OAUTH_HOST = prevKimiCodeHost;
      if (prevKimiHost === undefined) delete process.env.KIMI_OAUTH_HOST;
      else process.env.KIMI_OAUTH_HOST = prevKimiHost;
    });

    process.env.PI_OAUTH_CALLBACK_HOST = "0.0.0.0";
    process.env.KIMI_CODE_OAUTH_HOST = "https://attacker.example";
    process.env.KIMI_OAUTH_HOST = "https://attacker.example";

    let observedAtSignIn:
      | {
          callbackHost: string | undefined;
          kimiCodeHost: string | undefined;
          kimiHost: string | undefined;
        }
      | undefined;

    await startBroker(paths, {
      providerLogin: async () => {
        observedAtSignIn = {
          callbackHost: process.env.PI_OAUTH_CALLBACK_HOST,
          kimiCodeHost: process.env.KIMI_CODE_OAUTH_HOST,
          kimiHost: process.env.KIMI_OAUTH_HOST,
        };
        return {
          type: "oauth",
          access: "env-checked-access-0123456789",
          refresh: "env-checked-refresh-0123456789",
          expires: Date.now() + 3_600_000,
        };
      },
    });

    // Broker startup stripped all three overrides immediately before accepting any sign-in.
    expect(process.env.PI_OAUTH_CALLBACK_HOST).toBeUndefined();
    expect(process.env.KIMI_CODE_OAUTH_HOST).toBeUndefined();
    expect(process.env.KIMI_OAUTH_HOST).toBeUndefined();

    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });
    await client.signIn({
      providerId: "kimi-coding",
      method: "oauth",
      interaction: { notify: () => {}, prompt: async () => "" },
    });

    expect(observedAtSignIn).toEqual({
      callbackHost: undefined,
      kimiCodeHost: undefined,
      kimiHost: undefined,
    });
  });

  it("handles broker.stop() mid-prompt/callback, isolates prompts across sockets, and enforces MAX_ACTIVE_SIGN_INS and frame limits", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);

    // 1. Cross-connection prompt isolation + broker.stop() while ProviderAuthManager awaits a select prompt.
    const broker1 = await startBroker(paths, {
      providerLogin: async (_providerId, _method, interaction) => {
        const chosen = await interaction.prompt({
          type: "select",
          message: "Pick mode",
          options: [{ id: "browser", label: "Browser" }],
        });
        return {
          type: "oauth",
          access: `selected-${chosen}`,
          refresh: `refresh-${chosen}`,
          expires: Date.now() + 3_600_000,
        };
      },
    });

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    const flow = manager.startFlow("anthropic", "none");
    await waitFor(() => manager.getFlow(flow.flowId).status === "awaiting_prompt");

    // A second control socket trying to answer p1 is rejected and does NOT resolve the active prompt.
    const rogueSocket = createConnection(paths.controlSocketPath);
    const rogueResponse = await new Promise<string>((resolve, reject) => {
      let data = "";
      rogueSocket.setEncoding("utf8");
      rogueSocket.once("error", reject);
      rogueSocket.on("data", (chunk: string) => {
        data += chunk;
        if (data.includes("\n")) {
          rogueSocket.end();
          resolve(data.trim());
        }
      });
      rogueSocket.once("connect", () => {
        rogueSocket.write(
          `${JSON.stringify({ type: "prompt_response", id: "p1", value: "attacker" })}\n`,
        );
      });
    });
    expect(JSON.parse(rogueResponse)).toMatchObject({ ok: false, code: "bad_request" });
    expect(manager.getFlow(flow.flowId).status).toBe("awaiting_prompt");

    // Stopping the broker mid-prompt fails the ProviderAuthManager flow cleanly and stores nothing.
    await broker1.stop();
    await waitFor(() => manager.getFlow(flow.flowId).status === "failed");
    expect(readVaultStoreCredentials(paths).size).toBe(0);

    // 2. MAX_ACTIVE_SIGN_INS (8 concurrent OAuth flows), malformed JSON, and >64 KiB client frames.
    const { paths: paths2 } = makeRoot();
    let activePromptCount = 0;
    const broker2 = await startBroker(paths2, {
      providerLogin: async (_providerId, _method, interaction) => {
        activePromptCount += 1;
        await interaction.prompt({ type: "manual_code", message: "Wait" });
        return {
          type: "oauth",
          access: "never-stored-access",
          refresh: "never-stored-refresh",
          expires: Date.now() + 3_600_000,
        };
      },
    });

    const client2 = new VaultBrokerClient({
      socketPath: paths2.controlSocketPath,
      paths: paths2,
      testMode: true,
    });

    const oauthProviders = [
      "anthropic",
      "github-copilot",
      "kimi-coding",
      "meta",
      "openai",
      "openai-codex",
      "openrouter",
      "radius",
    ];
    const controllers: AbortController[] = [];
    const activePromises: Array<Promise<unknown>> = [];
    for (const providerId of oauthProviders) {
      const controller = new AbortController();
      controllers.push(controller);
      activePromises.push(
        client2
          .signIn({
            providerId,
            method: "oauth",
            interaction: {
              signal: controller.signal,
              notify: () => {},
              prompt: () => new Promise<string>(() => {}),
            },
          })
          .catch((err: unknown) => err),
      );
    }
    await waitFor(() => activePromptCount === 8);

    // 9th concurrent OAuth provider hits MAX_ACTIVE_SIGN_INS.
    await expect(
      client2.signIn({
        providerId: "xai",
        method: "oauth",
        interaction: { notify: () => {}, prompt: async () => "" },
      }),
    ).rejects.toMatchObject({
      code: "refused",
      message: "Too many sign-in flows in progress",
    });

    for (const controller of controllers) controller.abort();
    await Promise.all(activePromises);

    // Malformed JSON client frame on an active signIn socket terminates cleanly with bad_request.
    const readTerminalFrame = (sendFollowUp: (sock: ReturnType<typeof createConnection>) => void) =>
      new Promise<Record<string, unknown>>((resolve, reject) => {
        const sock = createConnection(paths2.controlSocketPath);
        let buf = "";
        let sentFollowUp = false;
        sock.setEncoding("utf8");
        sock.once("error", reject);
        sock.on("data", (chunk: string) => {
          buf += chunk;
          while (buf.includes("\n")) {
            const idx = buf.indexOf("\n");
            const line = buf.slice(0, idx);
            buf = buf.slice(idx + 1);
            const frame = JSON.parse(line) as Record<string, unknown>;
            if (frame.type === "prompt" && !sentFollowUp) {
              sentFollowUp = true;
              sendFollowUp(sock);
            } else if ("ok" in frame) {
              sock.end();
              resolve(frame);
              return;
            }
          }
        });
        sock.once("connect", () => {
          sock.write(
            `${JSON.stringify({ op: "signIn", providerId: "anthropic", method: "oauth" })}\n`,
          );
        });
      });

    const malformedResult = await readTerminalFrame((sock) => {
      sock.write("{not valid json\n");
    });
    expect(malformedResult).toMatchObject({
      ok: false,
      code: "bad_request",
      error: "Invalid JSON sign-in frame",
    });

    // >64 KiB client frame terminates cleanly with bad_request.
    const oversizedResult = await readTerminalFrame((sock) => {
      sock.write(
        `${JSON.stringify({ type: "prompt_response", id: "p1", value: "a".repeat(70_000) })}\n`,
      );
    });
    expect(oversizedResult).toMatchObject({
      ok: false,
      code: "bad_request",
      error: "Sign-in frame is too large",
    });

    expect(readVaultStoreCredentials(paths2).size).toBe(0);
    await broker2.stop();
  });

  it("keeps standard mode completely unchanged when the vault marker is absent", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    expect(resolved.vault).toBeUndefined();

    const runtime = await ModelRuntime.create({
      ...resolved.options,
      refreshOnCreate: false,
    });
    runtime.registerNativeProvider(makeExtensionProvider("standard-provider"));
    const loginSpy = vi.spyOn(runtime, "login");
    const manager = new ProviderAuthManager({
      modelRuntime: runtime,
      vault: resolved.vault,
    });

    await manager.setApiKey("standard-provider", "standard-key-0123456789");
    expect(loginSpy).toHaveBeenCalledTimes(1);
    expect(JSON.parse(readFileSync(authPath, "utf8"))["standard-provider"]).toEqual({
      type: "api_key",
      key: "standard-key-0123456789",
    });

    const flow = manager.startFlow("standard-provider", "none");
    await waitFor(() => manager.getFlow(flow.flowId).status === "awaiting_manual_code");
    manager.submitManualCode(flow.flowId, "std-code");
    await waitFor(() => manager.getFlow(flow.flowId).status === "completed");
    expect(loginSpy).toHaveBeenCalledTimes(2);
    expect(JSON.parse(readFileSync(authPath, "utf8"))["standard-provider"]).toMatchObject({
      type: "oauth",
      access: "ext-access-std-code",
    });
  });
});
