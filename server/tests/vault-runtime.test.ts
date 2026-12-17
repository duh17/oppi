import {
  chmodSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import type { Credential, OAuthCredential } from "@earendil-works/pi-ai";
import { VaultBroker } from "../src/vault/broker.js";
import { VaultBrokerClient } from "../src/vault/client.js";
import { VaultCredentialStore } from "../src/vault/combined-store.js";
import { AuthJsonCredentialStore } from "../src/vault/auth-json-store.js";
import { VaultError, VaultUnavailableError } from "../src/vault/errors.js";
import { connectViaVaultProxy } from "../src/vault/gateway.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import { peerUidOfSocket, verifyVaultSocketPath } from "../src/vault/peer-credentials.js";
import { resolveModelRuntimeOptions } from "../src/vault/runtime.js";
import { readVaultStatus } from "../src/vault/status.js";
import type { VaultBrokerStatus } from "../src/vault/types.js";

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
  const dir = mkdtempSync(join(tmpdir(), "vault-runtime-"));
  dirs.push(dir);
  const paths = testVaultPaths(join(dir, "vault"));
  return {
    dir,
    paths,
    authPath: join(dir, "agent", "auth.json"),
    modelsPath: join(dir, "agent", "models.json"),
  };
}

function statusWith(knownProviders: string[]): VaultBrokerStatus {
  return {
    brokerStartId: "test-start-1",
    knownProviders,
    credentials: [],
    routes: [],
    waitingRoutes: [],
    recentChanges: [],
    changeCount: 0,
    migratedProviders: [],
    approverCount: 0,
    approvalsGated: false,
    pendingApprovalCount: 0,
  };
}

function writeMarker(paths: VaultPaths): void {
  mkdirSync(dirname(paths.markerPath), { recursive: true });
  writeFileSync(paths.markerPath, "installed\n");
}

function writeAuthJson(authPath: string, data: Record<string, unknown>): void {
  mkdirSync(dirname(authPath), { recursive: true });
  writeFileSync(authPath, `${JSON.stringify(data, null, 2)}\n`);
}

async function startBroker(
  paths: VaultPaths,
  oauthRefresh?: (providerId: string, credential: Credential) => Promise<Credential>,
): Promise<VaultBroker> {
  const broker = new VaultBroker({
    paths,
    ownerUid: typeof process.getuid === "function" ? process.getuid() : 0,
    testMode: true,
    ...(oauthRefresh ? { oauthRefresh } : {}),
  });
  await broker.start();
  cleanups.push(() => broker.stop());
  return broker;
}

describe("vault mode factory and combined store", () => {
  it("leaves standard mode exactly as auth.json when the marker is absent", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeAuthJson(authPath, {
      anthropic: { type: "api_key", key: "sk-ant-api03-STANDARDKEY0123456789" },
    });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    expect(resolved.vault).toBeUndefined();
    expect(resolved.options).toEqual({ authPath, modelsPath });
    expect(resolved.options.credentials).toBeUndefined();

    const runtime = await ModelRuntime.create(resolved.options);
    const auth = await runtime.getAuth("anthropic");
    expect(auth?.auth.apiKey).toBe("sk-ant-api03-STANDARDKEY0123456789");
  });

  it("fails closed with the marker present and no broker", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    writeAuthJson(authPath, {
      anthropic: { type: "api_key", key: "sk-ant-api03-REALKEY0123456789" },
      "extension-provider": { type: "api_key", key: "ext-literal-key" },
    });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    expect(resolved.vault?.mode).toBe("vault");
    expect(resolved.options.credentials).toBeDefined();
    const credentials = resolved.options.credentials!;

    await expect(credentials.read("anthropic")).rejects.toBeInstanceOf(VaultUnavailableError);
    await expect(credentials.read("anthropic")).rejects.toThrow("Credential vault unavailable");
    await expect(credentials.read("extension-provider")).rejects.toBeInstanceOf(
      VaultUnavailableError,
    );
    await expect(credentials.list()).rejects.toBeInstanceOf(VaultUnavailableError);
    await expect(
      credentials.modify("extension-provider", async () => ({ type: "api_key", key: "new-key" })),
    ).rejects.toBeInstanceOf(VaultUnavailableError);
    await expect(credentials.delete("extension-provider")).rejects.toBeInstanceOf(
      VaultUnavailableError,
    );

    const runtime = await ModelRuntime.create(resolved.options);
    await expect(runtime.getAuth("anthropic")).rejects.toThrow(/Credential store read failed/);
  });

  it("records Credential vault unavailable in the model registry error when the broker is down", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    writeMarker(paths);
    writeAuthJson(authPath, {
      anthropic: { type: "api_key", key: "sk-ant-api03-REALKEY0123456789" },
    });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const runtime = await ModelRuntime.create(resolved.options);
    await runtime.refresh({ allowNetwork: false });
    expect(runtime.getError()).toContain("Credential vault unavailable");
  });

  it("fails closed when vault config is untrusted or missing", async () => {
    const { authPath } = makeRoot();
    const authJson = new AuthJsonCredentialStore(authPath);
    const store = new VaultCredentialStore({
      broker: {
        request: async () => ({ ok: true }),
        put: async () => undefined,
        delete: async () => undefined,
        list: async () => [],
        ensureFresh: async () => undefined,
        status: async () => statusWith(["anthropic"]),
      },
      authJson,
      configError:
        "Credential vault unavailable: installed vault config is missing or not root-owned",
    });
    await expect(store.read("anthropic")).rejects.toThrow("Credential vault unavailable");
    await expect(store.list()).rejects.toThrow("Credential vault unavailable");
  });

  it("keeps a provider the broker's pi-ai does not know in auth.json, shown as not protected", async () => {
    // The server updated to a pi-ai with a new provider; the installed broker predates it.
    const { paths, authPath } = makeRoot();
    const newer = { type: "api_key" as const, key: "newer-provider-key-0123456789" };
    writeAuthJson(authPath, { openai: newer });
    const brokerPuts: string[] = [];
    const client = {
      request: async () => ({ ok: true }),
      put: async (providerId: string) => {
        brokerPuts.push(providerId);
      },
      delete: async () => undefined,
      list: async () => [],
      ensureFresh: async () => undefined,
      status: async () => statusWith(["anthropic"]),
    };
    const store = new VaultCredentialStore({
      broker: client,
      authJson: new AuthJsonCredentialStore(authPath),
    });

    expect(await store.read("openai")).toEqual(newer);
    expect((await store.list()).map((entry) => entry.providerId)).toEqual(["openai"]);
    const relogin = { type: "api_key" as const, key: "newer-provider-relogin-0123456789" };
    await store.modify("openai", async () => relogin);
    expect(brokerPuts).toEqual([]);
    expect(JSON.parse(readFileSync(authPath, "utf8")).openai).toEqual(relogin);

    const status = await readVaultStatus({
      vault: {
        mode: "vault",
        paths,
        authPath,
        client: client as unknown as VaultBrokerClient,
        credentials: store,
      },
      providerIds: () => ["anthropic", "openai"],
    });
    expect(status.providers.find((entry) => entry.providerId === "openai")).toEqual({
      providerId: "openai",
      state: "not_protected",
      detail: "Provider the vault does not hold; its credential stays in auth.json",
    });
  });

  it("refreshes broker known providers on modify/delete and drops the cache after a broker failure", async () => {
    const { authPath } = makeRoot();
    const newer = { type: "api_key" as const, key: "sk-proj-NEWBROKERPROVIDER0123456789" };
    writeAuthJson(authPath, { openai: newer });
    let known = ["anthropic"];
    let failNextRead = false;
    const brokerPuts: string[] = [];
    const brokerDeletes: string[] = [];
    const brokerStored = new Map<string, { type: "api_key"; key: string }>();
    const client = {
      request: async () => ({ ok: true }),
      put: async (providerId: string, cred: { type: "api_key"; key: string }) => {
        brokerPuts.push(providerId);
        brokerStored.set(providerId, cred);
      },
      delete: async (providerId: string) => {
        brokerDeletes.push(providerId);
        brokerStored.delete(providerId);
      },
      list: async () =>
        [...brokerStored.keys()].map((providerId) => ({ providerId, type: "api_key" as const })),
      ensureFresh: async (providerId: string) => {
        if (failNextRead) {
          failNextRead = false;
          throw new Error("broker restarted");
        }
        return brokerStored.get(providerId);
      },
      status: async () => statusWith(known),
    };
    const store = new VaultCredentialStore({
      broker: client as unknown as VaultBrokerClient,
      authJson: new AuthJsonCredentialStore(authPath),
    });

    // Prime the cached known-provider list before the broker upgrades.
    expect(await store.read("openai")).toEqual(newer);

    // Broker upgrades to know `openai`: modify() and delete() must fetch the list fresh.
    known = ["anthropic", "openai"];
    const updated = { type: "api_key" as const, key: "sk-proj-UPGRADEDKEY0123456789" };
    await store.modify("openai", async () => updated);
    expect(brokerPuts).toEqual(["openai"]);
    expect(JSON.parse(readFileSync(authPath, "utf8")).openai).toEqual(newer);

    await store.delete("openai");
    expect(brokerDeletes).toEqual(["openai"]);
    expect(JSON.parse(readFileSync(authPath, "utf8")).openai).toBeUndefined();

    // Prime cache with ["anthropic"], then upgrade and fail a broker call: cache must drop.
    known = ["anthropic"];
    await store.modify("anthropic", async () => ({
      type: "api_key",
      key: "sk-ant-api03-CACHECHECK0123456789",
    }));
    known = ["anthropic", "openai"];
    brokerStored.set("openai", updated);
    failNextRead = true;
    await expect(store.read("anthropic")).rejects.toThrow("Credential vault unavailable");
    expect(await store.read("openai")).toEqual(updated);
  });

  it("routes known providers to the broker with placeholders and adds unknown providers to auth.json", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    writeMarker(paths);
    writeAuthJson(authPath, {
      "extension-provider": { type: "api_key", key: "ext-literal-key" },
      // A literal known-provider entry is never a fallback once the vault owns the provider.
      openai: { type: "api_key", key: "sk-openai-OLDKEY0123456789" },
    });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const vault = resolved.vault!;
    const credentials = resolved.options.credentials!;
    const realSecret = "sk-ant-api03-BROKERREALKEY0123456789";
    await vault.client.put("anthropic", { type: "api_key", key: realSecret });

    const read = await credentials.read("anthropic");
    expect(read?.type).toBe("api_key");
    if (read?.type === "api_key") {
      expect(read.key).toContain("sk-ant-");
      expect(read.key).not.toBe(realSecret);
      expect(read.key).not.toContain("BROKERREALKEY");
    }
    const ext = await credentials.read("extension-provider");
    expect(ext).toEqual({ type: "api_key", key: "ext-literal-key" });
    // openai has only a literal entry in auth.json for a broker-known provider: not used.
    expect(await credentials.read("openai")).toBeUndefined();

    const listed = await credentials.list();
    expect(listed.map((entry) => entry.providerId)).toContain("anthropic");
    expect(listed.map((entry) => entry.providerId)).toContain("extension-provider");
    expect(listed.map((entry) => entry.providerId)).not.toContain("openai");

    await credentials.modify("extension-provider", async () => ({
      type: "api_key",
      key: "ext-new-literal-key",
    }));
    expect(JSON.parse(readFileSync(authPath, "utf8"))["extension-provider"]).toEqual({
      type: "api_key",
      key: "ext-new-literal-key",
    });
    expect(await vault.client.list()).toEqual([{ providerId: "anthropic", type: "api_key" }]);

    await credentials.modify("openai", async () => ({
      type: "api_key",
      key: "sk-openai-NEWREALKEY0123456789",
    }));
    expect((await vault.client.list()).map((entry) => entry.providerId)).toContain("openai");
    const openaiPlaceholder = await credentials.read("openai");
    expect(JSON.stringify(openaiPlaceholder)).not.toContain("NEWREALKEY");
    await expect(
      credentials.modify("openai", async () => openaiPlaceholder!),
    ).rejects.toMatchObject({ code: "refused" });

    await credentials.delete("openai");
    expect((await vault.client.list()).map((entry) => entry.providerId)).not.toContain("openai");
    await credentials.delete("extension-provider");
    expect(await credentials.read("extension-provider")).toBeUndefined();
  });

  it("keeps command and template keys in auth.json as managed elsewhere", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    writeMarker(paths);
    writeAuthJson(authPath, {
      anthropic: { type: "api_key", key: "!printf managed-command-key" },
      openai: { type: "api_key", key: "$VAULT_TEST_OPENAI_KEY" },
    });
    process.env.VAULT_TEST_OPENAI_KEY = "managed-template-key";
    cleanups.push(() => {
      delete process.env.VAULT_TEST_OPENAI_KEY;
    });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const credentials = resolved.options.credentials!;
    expect(await credentials.read("anthropic")).toEqual({
      type: "api_key",
      key: "managed-command-key",
    });
    expect(await credentials.read("openai")).toEqual({
      type: "api_key",
      key: "managed-template-key",
    });
    const listed = await credentials.list();
    expect(listed.map((entry) => entry.providerId)).toEqual(["anthropic", "openai"]);
  });

  it("keeps API keys with env settings in auth.json, env intact, and shows them not protected", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    writeMarker(paths);
    const cloudflare = {
      type: "api_key",
      key: "cf-REALCLOUDFLAREKEY0123456789",
      env: { CLOUDFLARE_ACCOUNT_ID: "acct-1", CLOUDFLARE_GATEWAY_ID: "gw-1" },
    };
    writeAuthJson(authPath, { "cloudflare-ai-gateway": cloudflare });
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const vault = resolved.vault!;
    expect(await vault.credentials.read("cloudflare-ai-gateway")).toEqual(cloudflare);

    // A Bedrock sign-in with a stored AWS_PROFILE also stays in auth.json, replacing any vault copy.
    await vault.client.put("amazon-bedrock", { type: "api_key", key: "bedrock-OLDKEY0123456789" });
    const bedrock = {
      type: "api_key",
      key: "bedrock-NEWKEY0123456789",
      env: { AWS_PROFILE: "work" },
    };
    await vault.credentials.modify("amazon-bedrock", async () => bedrock as Credential);
    expect(await vault.credentials.read("amazon-bedrock")).toEqual(bedrock);
    expect(await vault.client.list()).toEqual([]);
    await expect(vault.client.put("amazon-bedrock", bedrock as Credential)).rejects.toMatchObject({
      code: "refused",
    });

    const status = await readVaultStatus({ vault });
    const byId = new Map(status.providers.map((entry) => [entry.providerId, entry]));
    for (const providerId of ["cloudflare-ai-gateway", "amazon-bedrock"]) {
      expect(byId.get(providerId)).toEqual({
        providerId,
        state: "not_protected",
        detail: "API key with environment settings stays in auth.json",
      });
    }
  });

  it("never refreshes OAuth locally through pi-ai, even with a 30-minute minimum", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    let brokerRefreshes = 0;
    await startBroker(paths, async () => {
      brokerRefreshes += 1;
      return {
        type: "oauth",
        access: "sk-ant-oat01-BROKERNEWTOKEN0123456789",
        refresh: "broker-new-refresh-token",
        expires: Date.now() + 3_600_000,
      };
    });
    writeMarker(paths);
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const vault = resolved.vault!;
    const original: OAuthCredential = {
      type: "oauth",
      access: "sk-ant-oat01-OLDREALTOKEN0123456789",
      refresh: "old-refresh-token-0123456789",
      expires: Date.now() + 1_000,
    };
    await vault.client.put("anthropic", original);

    const runtime = await ModelRuntime.create(resolved.options);
    const auth = await runtime.getAuth("anthropic", {
      minOAuthValidityMs: 30 * 60_000,
    });
    expect(auth?.auth.apiKey).toBeTruthy();
    expect(auth?.auth.apiKey).not.toContain("OLDREALTOKEN");
    expect(auth?.auth.apiKey).not.toContain("BROKERNEWTOKEN");
    expect(brokerRefreshes).toBe(1);

    const again = await runtime.getAuth("anthropic", {
      minOAuthValidityMs: 30 * 60_000,
    });
    expect(again?.auth.apiKey).toBe(auth?.auth.apiKey);
    expect(brokerRefreshes).toBe(1);
  });

  it("allows re-login via VaultCredentialStore.modify after sign_in_again", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    let allowRefresh = false;
    await startBroker(paths, async () => {
      if (!allowRefresh) {
        throw new VaultError("sign_in_again", "Sign in again: OAuth refresh failed");
      }
      return {
        type: "oauth",
        access: "sk-ant-oat01-RELOGINREFRESH0123456789",
        refresh: "relogin-refresh-0123456789",
        expires: Date.now() + 3_600_000,
      };
    });
    writeMarker(paths);
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const vault = resolved.vault!;
    await vault.client.put("anthropic", {
      type: "oauth",
      access: "sk-ant-oat01-REVOKEDTOKEN0123456789",
      refresh: "revoked-refresh-0123456789",
      expires: Date.now() - 60_000,
    });

    await expect(vault.credentials.read("anthropic")).rejects.toMatchObject({
      code: "sign_in_again",
    });

    const replacement: OAuthCredential = {
      type: "oauth",
      access: "sk-ant-oat01-FRESHLOGIN0123456789",
      refresh: "fresh-login-refresh-0123456789",
      expires: Date.now() + 3_600_000,
    };
    // Even while refresh is still failing with sign_in_again, modify() allows re-login
    const updated = (await vault.credentials.modify("anthropic", async (current) => {
      expect(current).toBeUndefined();
      return replacement;
    })) as OAuthCredential;
    allowRefresh = true;
    expect(updated.access).toContain("sk-ant-oat01-");
    expect(updated.access).not.toContain("FRESHLOGIN");
    const reread = (await vault.credentials.read("anthropic")) as OAuthCredential;
    expect(reread.access).toBe(updated.access);
  });

  it("fails closed in VaultBrokerClient when production mode has no expectedPeerUid", async () => {
    const { paths } = makeRoot();
    await startBroker(paths);
    const productionPaths: VaultPaths = { ...paths, mode: "production" };
    const client = new VaultBrokerClient({
      socketPath: productionPaths.controlSocketPath,
      paths: productionPaths,
    });
    await expect(client.status()).rejects.toBeInstanceOf(VaultUnavailableError);
    await expect(client.health()).resolves.toBe(false);
  });

  it("verifies broker control socket path ownership and refuses squatted sockets under Node and Bun", async () => {
    const { paths } = makeRoot();
    const broker = await startBroker(paths);
    if (typeof process.getuid !== "function") return;
    const uid = process.getuid();
    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      expectedPeerUid: uid,
      testMode: true,
    });
    expect((await client.status()).knownProviders.length).toBeGreaterThan(0);
    expect(verifyVaultSocketPath(paths, paths.controlSocketPath, uid)).toEqual({
      trusted: true,
    });

    // A socket owned by a uid other than the expected role user is refused.
    const wrongOwner = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      expectedPeerUid: uid + 1,
      testMode: true,
    });
    await expect(wrongOwner.status()).rejects.toMatchObject({ code: "forbidden" });
    const wrongOwnerCheck = verifyVaultSocketPath(paths, paths.controlSocketPath, uid + 1);
    expect(wrongOwnerCheck.trusted).toBe(false);

    // A symlinked socket path is refused without following the link.
    const linkPath = join(paths.runDir, "control-link.sock");
    symlinkSync(paths.controlSocketPath, linkPath);
    const symlinkClient = new VaultBrokerClient({
      socketPath: linkPath,
      paths,
      expectedPeerUid: uid,
      testMode: true,
    });
    await expect(symlinkClient.status()).rejects.toMatchObject({ code: "forbidden" });
    expect(verifyVaultSocketPath(paths, linkPath, uid)).toMatchObject({
      trusted: false,
    });

    // A run directory writable by group/others is refused.
    chmodSync(paths.runDir, 0o770);
    try {
      await expect(client.status()).rejects.toMatchObject({ code: "forbidden" });
    } finally {
      chmodSync(paths.runDir, 0o700);
    }

    // A symlinked run directory is refused without traversing it.
    const symlinkRunDir = join(dirname(paths.runDir), "run-link");
    symlinkSync(paths.runDir, symlinkRunDir);
    const symlinkRunPaths: VaultPaths = {
      ...paths,
      runDir: symlinkRunDir,
      controlSocketPath: join(symlinkRunDir, "control.sock"),
      proxySocketPath: join(symlinkRunDir, "proxy.sock"),
    };
    const symlinkRunClient = new VaultBrokerClient({
      socketPath: symlinkRunPaths.controlSocketPath,
      paths: symlinkRunPaths,
      expectedPeerUid: uid,
      testMode: true,
    });
    await expect(symlinkRunClient.status()).rejects.toMatchObject({ code: "forbidden" });
    expect(
      verifyVaultSocketPath(symlinkRunPaths, symlinkRunPaths.controlSocketPath, uid),
    ).toMatchObject({ trusted: false, missing: false });

    // A missing socket fails closed as unavailable without connecting.
    const missingClient = new VaultBrokerClient({
      socketPath: join(paths.runDir, "missing.sock"),
      paths,
      expectedPeerUid: uid,
      testMode: true,
    });
    await expect(missingClient.status()).rejects.toBeInstanceOf(VaultUnavailableError);

    // Proxy socket ownership checks refuse wrong owner, symlink, and group-writable runDir too.
    const connectProxy = (targetPaths: VaultPaths, expectedPeerUid: number): Promise<void> =>
      new Promise((resolve, reject) => {
        connectViaVaultProxy(
          { paths: targetPaths, expectedPeerUid, testMode: true },
          "anthropic",
          { hostname: "api.anthropic.com", port: "443", protocol: "https:" },
          (error, socket) => {
            socket?.destroy();
            if (error) reject(error);
            else resolve();
          },
        );
      });
    await expect(connectProxy(paths, uid + 1)).rejects.toThrow(/ownership check failed/);
    const proxyLink = join(paths.runDir, "proxy-link.sock");
    symlinkSync(paths.proxySocketPath, proxyLink);
    await expect(connectProxy({ ...paths, proxySocketPath: proxyLink }, uid)).rejects.toThrow(
      /ownership check failed/,
    );
    chmodSync(paths.runDir, 0o770);
    try {
      await expect(connectProxy(paths, uid)).rejects.toThrow(/ownership check failed/);
    } finally {
      chmodSync(paths.runDir, 0o700);
    }
    await broker.status();
  });

  it("production socket path verification rejects a non-root-owned writable parent chain", () => {
    const { paths } = makeRoot();
    if (typeof process.getuid !== "function") return;
    const productionPaths: VaultPaths = { ...paths, mode: "production" };
    const check = verifyVaultSocketPath(
      productionPaths,
      productionPaths.controlSocketPath,
      process.getuid(),
    );
    expect(check.trusted).toBe(false);
    if (!check.trusted) expect(check.missing).toBe(false);
  });

  it("verifies real getpeereid peer UID on Bun with testMode: false", async () => {
    if (!process.versions.bun || typeof process.getuid !== "function") return;
    const dir = mkdtempSync(join(tmpdir(), "vault-peercred-"));
    dirs.push(dir);
    const socketPath = join(dir, "peer.sock");
    let serverPeerUid: number | undefined;
    const server = createServer((socket) => {
      void peerUidOfSocket(socket, undefined, { testMode: false }).then((uid) => {
        serverPeerUid = uid;
        socket.end("ok");
      });
    });
    await new Promise<void>((resolve) => server.listen(socketPath, resolve));
    cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
    const client = createConnection(socketPath);
    await new Promise<void>((resolve, reject) => {
      client.once("connect", resolve);
      client.once("error", reject);
    });
    const clientPeerUid = await peerUidOfSocket(client, undefined, { testMode: false });
    await new Promise<void>((resolve) => {
      client.once("close", resolve);
      client.resume();
    });
    expect(clientPeerUid).toBe(process.getuid());
    expect(serverPeerUid).toBe(process.getuid());
  });
});
