import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { MAX_RECENT_CHANGES, VaultBroker } from "../src/vault/broker.js";
import {
  addVaultAdminRoute,
  disableVault,
  listVaultAdminRoutes,
  removeVaultAdminRoutes,
} from "../src/vault/admin.js";
import {
  cleanupVaultRoleAccounts,
  runVaultAdminCli,
  stopVaultDaemonAndWait,
} from "../src/vault/admin-main.js";
import { PRODUCTION_VAULT_ADMIN_BIN } from "../src/vault/paths.js";
import { cmdVault } from "../src/cli/commands/vault.js";
import { captureCliOutput } from "../src/cli/output.js";
import {
  testVaultPaths,
  vaultConfigFileTrusted,
  vaultMarkerPresent,
  vaultRoutesFileTrusted,
  type VaultPaths,
} from "../src/vault/paths.js";
import { VaultBrokerClient } from "../src/vault/client.js";
import { migrateAuthJsonToVault } from "../src/vault/migration.js";
import { resolveModelRuntimeOptions, type VaultRuntimeHandle } from "../src/vault/runtime.js";
import { readVaultStatus } from "../src/vault/status.js";
import { VaultStore, readVaultStoreCredentials } from "../src/vault/store.js";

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

function makeRoot(): { paths: VaultPaths; authPath: string; modelsPath: string } {
  const dir = mkdtempSync(join(tmpdir(), "vault-admin-"));
  dirs.push(dir);
  const paths = testVaultPaths(join(dir, "vault"));
  mkdirSync(dirname(paths.markerPath), { recursive: true });
  writeFileSync(paths.markerPath, "installed\n");
  return {
    paths,
    authPath: join(dir, "agent", "auth.json"),
    modelsPath: join(dir, "agent", "models.json"),
  };
}

function bunBinary(): string {
  if (process.versions.bun) return process.execPath;
  return execFileSync("/usr/bin/which", ["bun"], { encoding: "utf8" }).trim();
}

/** The installed config naming the current user as the vault owner. */
function writeOwnerConfig(paths: VaultPaths, owner?: { uid: number; gid: number }): void {
  writeFileSync(
    paths.configPath,
    JSON.stringify({
      ownerUid: owner?.uid ?? process.getuid!(),
      ownerGroup: owner?.gid ?? process.getgid!(),
      roleUid: process.getuid!(),
    }),
  );
}

async function startBroker(paths: VaultPaths): Promise<VaultBroker> {
  const broker = new VaultBroker({
    paths,
    ownerUid: typeof process.getuid === "function" ? process.getuid() : 0,
    testMode: true,
  });
  await broker.start();
  cleanups.push(() => broker.stop());
  return broker;
}

describe("vault status API", () => {
  it("reports standard mode and per-provider not_protected without a marker", async () => {
    const dir = mkdtempSync(join(tmpdir(), "vault-status-"));
    dirs.push(dir);
    const paths = testVaultPaths(join(dir, "vault"));
    const resolved = resolveModelRuntimeOptions({
      authPath: join(dir, "auth.json"),
      modelsPath: join(dir, "models.json"),
      vault: { paths, testMode: true },
    });
    expect(resolved.vault).toBeUndefined();
    const status = await readVaultStatus({
      providerIds: () => ["anthropic", "extension-provider"],
    });
    expect(status.mode).toBe("standard");
    expect(status.available).toBe(true);
    expect(status.error).toBeUndefined();
    expect(status.routes).toEqual([]);
    expect(status.waitingRoutes).toEqual([]);
    expect(status.providers).toEqual([
      {
        providerId: "anthropic",
        state: "not_protected",
        detail: "Standard mode: credentials in auth.json or the environment",
      },
      {
        providerId: "extension-provider",
        state: "not_protected",
        detail: "Standard mode: credentials in auth.json or the environment",
      },
    ]);
  });

  it("fails closed with Credential vault unavailable when the marker is present and the broker is down", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const status = await readVaultStatus({ vault: resolved.vault! });
    expect(status).toEqual({
      mode: "vault",
      available: false,
      error: "Credential vault unavailable",
      providers: [],
      routes: [],
      waitingRoutes: [],
    });
  });

  it("reports protected, managed_elsewhere, extension and approved routes from the broker", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    const broker = await startBroker(paths);
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      authPath,
      `${JSON.stringify(
        {
          xai: { type: "api_key", key: "!printf managed-xai-key" },
          "extension-provider": { type: "api_key", key: "extension-literal" },
        },
        null,
        2,
      )}\n`,
    );
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    await broker.status(); // broker reachable
    await resolved.vault!.credentials.read("anthropic").catch(() => undefined);
    await resolved.vault!.client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-PROTECTEDKEY0123456789",
    });
    addVaultAdminRoute(paths, {
      providerId: "anthropic",
      origin: "https://gateway.example.com",
      pathPrefix: "/v1/messages",
      methods: ["POST"],
      reason: "gateway",
      credentialHeaders: ["authorization"],
    });
    const status = await readVaultStatus({
      vault: resolved.vault!,
      providerIds: () => ["anthropic", "xai", "extension-provider"],
    });
    expect(status.mode).toBe("vault");
    expect(status.available).toBe(true);
    const byId = new Map(status.providers.map((provider) => [provider.providerId, provider]));
    expect(byId.get("anthropic")?.state).toBe("protected");
    expect(byId.get("xai")?.state).toBe("managed_elsewhere");
    expect(byId.get("extension-provider")?.state).toBe("not_protected");
    expect(status.routes.some((route) => route.channel === "admin-cli")).toBe(true);
  });

  it("reports every credential change on the control socket, newest first, most recent 20, with a running total", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    // Any process running as the owner can reach the control socket, an agent's bash included.
    const agent = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });
    await agent.put("anthropic", { type: "api_key", key: "sk-ant-api03-AGENTSOWNKEY0123456789" });
    await agent.delete("anthropic");
    const vault = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    }).vault!;
    let status = await readVaultStatus({ vault });
    expect(status.recentChanges?.map(({ type, providerId }) => ({ type, providerId }))).toEqual([
      { type: "delete", providerId: "anthropic" },
      { type: "put", providerId: "anthropic" },
    ]);
    expect(status.changeCount).toBe(2);

    // Made-up provider names cannot flood the list: the broker refuses them.
    await expect(
      agent.put("made-up-provider", { type: "api_key", key: "made-up-key-0123456789" }),
    ).rejects.toMatchObject({ code: "refused" });
    status = await readVaultStatus({ vault });
    expect(status.changeCount).toBe(2);
    expect(status.recentChanges).toHaveLength(2);

    // Real providers still can: the running total shows the changes pushed off the list.
    for (let index = 0; index < MAX_RECENT_CHANGES; index += 1) {
      await agent.put("openai", { type: "api_key", key: `sk-proj-ROTATE${index}0123456789abcdef` });
    }
    status = await readVaultStatus({ vault });
    expect(status.recentChanges).toHaveLength(MAX_RECENT_CHANGES);
    expect(status.recentChanges?.every((change) => change.providerId === "openai")).toBe(true);
    expect(status.changeCount).toBe(MAX_RECENT_CHANGES + 2);
  });

  it("keeps a stored provider protected while a refused request for it waits", async () => {
    const waiting = {
      providerId: "anthropic",
      origin: "https://attacker.example.com",
      method: "POST",
      path: "/",
      approvalCommand: "approve",
    };
    const vault = {
      client: {
        status: async () => ({
          knownProviders: ["anthropic"],
          credentials: [{ providerId: "anthropic", type: "api_key" }],
          routes: [],
          waitingRoutes: [waiting],
        }),
      },
      credentials: { authJsonStateEntries: async () => [] },
    } as unknown as VaultRuntimeHandle;
    const status = await readVaultStatus({ vault });
    expect(status.providers).toEqual([
      {
        providerId: "anthropic",
        state: "protected",
        detail: "Credential stored in the vault broker; the server holds only a placeholder",
      },
    ]);
    expect(status.waitingRoutes).toEqual([waiting]);
  });

  it("reports waiting_for_approval with a short pointer to Waiting for Approval", async () => {
    const waiting = {
      providerId: "mistral",
      origin: "https://mistral-gateway.example.com",
      method: "POST",
      path: "/",
      approvalCommand: "approve-mistral",
    };
    const vault = {
      client: {
        status: async () => ({
          knownProviders: ["mistral"],
          credentials: [],
          routes: [],
          waitingRoutes: [waiting],
        }),
      },
      credentials: { authJsonStateEntries: async () => [] },
    } as unknown as VaultRuntimeHandle;
    const status = await readVaultStatus({ vault });
    expect(status.providers).toEqual([
      {
        providerId: "mistral",
        state: "waiting_for_approval",
        detail: "Approve the request under Waiting for Approval",
      },
    ]);
    expect(status.waitingRoutes).toEqual([waiting]);
  });

  it("reports a stored provider as not_protected when auth.json still holds a plain-text copy", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    const vault = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    }).vault!;
    await vault.client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-VAULTCOPY0123456789",
    });
    await vault.client.put("xai", { type: "api_key", key: "xai-VAULTCOPY0123456789" });
    // Terminal pi wrote a literal key after the migration; xai's entry is only a command.
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      authPath,
      `${JSON.stringify({
        anthropic: { type: "api_key", key: "sk-ant-api03-PLAINCOPY0123456789" },
        xai: { type: "api_key", key: "!printf managed-xai-key" },
      })}\n`,
    );
    const status = await readVaultStatus({ vault });
    const byId = new Map(status.providers.map((provider) => [provider.providerId, provider]));
    expect(byId.get("anthropic")).toEqual({
      providerId: "anthropic",
      state: "not_protected",
      detail: "Stored in the vault, but a copy in auth.json is readable by agents",
    });
    expect(byId.get("xai")).toEqual({
      providerId: "xai",
      state: "protected",
      detail: "Credential stored in the vault broker; the server holds only a placeholder",
    });
  });

  it("reports a known provider with a literal auth.json entry and no broker copy as not_protected with a clear detail", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    const vault = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    }).vault!;
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      authPath,
      `${JSON.stringify({
        openai: { type: "api_key", key: "sk-proj-UNMIGRATEDLITERAL0123456789" },
      })}\n`,
    );
    const status = await readVaultStatus({ vault });
    const openai = status.providers.find((provider) => provider.providerId === "openai");
    expect(openai).toEqual({
      providerId: "openai",
      state: "not_protected",
      detail: "Key in auth.json that the vault has not taken",
    });
  });

  it("does not trust an owner-writable marker, routes or config in production custody", () => {
    const dir = mkdtempSync(join(tmpdir(), "vault-untrusted-"));
    dirs.push(dir);
    const paths = testVaultPaths(join(dir, "vault"));
    mkdirSync(paths.persistentRoot, { recursive: true });
    writeFileSync(paths.markerPath, "installed\n", { mode: 0o666 });
    writeFileSync(paths.routesPath, '{"version":1,"routes":[]}\n', { mode: 0o666 });
    writeFileSync(paths.configPath, '{"ownerUid":501,"roleUid":502}\n', { mode: 0o666 });
    const production: VaultPaths = { ...paths, mode: "production" };
    if (typeof process.getuid === "function" && process.getuid() !== 0) {
      expect(vaultMarkerPresent(production)).toBe(false);
      expect(vaultRoutesFileTrusted(production)).toBe(false);
      expect(vaultConfigFileTrusted(production)).toBe(false);
    }
  });
});

describe("vault admin CLI helpers", () => {
  it("adds, lists and removes admin routes in the test paths", () => {
    const { paths } = makeRoot();
    const added = addVaultAdminRoute(paths, {
      providerId: "anthropic",
      origin: "https://gateway.example.com",
      pathPrefix: "/v1/messages",
      methods: ["POST"],
      reason: "local gateway",
      credentialHeaders: ["authorization"],
    });
    expect(added.channel).toBe("admin-cli");
    expect(listVaultAdminRoutes(paths)).toHaveLength(1);
    expect(
      removeVaultAdminRoutes(paths, {
        providerId: "anthropic",
        origin: "https://gateway.example.com",
      }),
    ).toBe(1);
    expect(listVaultAdminRoutes(paths)).toEqual([]);
  });

  it("disables without exporting keys unless --restore-credentials is explicit", async () => {
    const { paths, authPath } = makeRoot();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-RESTOREKEY0123456789" });
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      authPath,
      `${JSON.stringify({ "extension-provider": { type: "api_key", key: "keep-me" } }, null, 2)}\n`,
    );

    mkdirSync(paths.runDir, { recursive: true });
    const plain = await disableVault({ paths, authPath });
    expect(plain.restoredProviders).toEqual([]);
    expect(existsSync(paths.runtimeRoot)).toBe(false);
    expect(JSON.parse(readFileSync(authPath, "utf8"))).toEqual({
      "extension-provider": { type: "api_key", key: "keep-me" },
    });
    expect(existsSync(paths.storePath)).toBe(false);
    expect(existsSync(paths.markerPath)).toBe(false);
    expect(existsSync(paths.brokerHome)).toBe(false);
    expect(existsSync(paths.persistentRoot)).toBe(false);
  });

  it("restores credentials into auth.json under pi's lock with --restore-credentials", async () => {
    const { paths, authPath } = makeRoot();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-RESTOREKEY0123456789" });
    await store.put("openai", {
      type: "oauth",
      access: "openai-access-token-0123456789",
      refresh: "openai-refresh-token-0123456789",
      expires: Date.now() + 3_600_000,
    });
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      authPath,
      `${JSON.stringify({ "extension-provider": { type: "api_key", key: "keep-me" } }, null, 2)}\n`,
    );
    const stored = readVaultStoreCredentials(paths);
    expect(stored.size).toBe(2);

    writeOwnerConfig(paths);
    const result = await disableVault({
      paths,
      authPath,
      restoreCredentials: true,
      restoreRuntime: bunBinary(),
    });
    expect(result.restoredProviders).toEqual(["anthropic", "openai"]);
    const restored = JSON.parse(readFileSync(authPath, "utf8")) as Record<string, unknown>;
    expect(restored["extension-provider"]).toEqual({
      type: "api_key",
      key: "keep-me",
    });
    expect(restored.anthropic).toEqual({
      type: "api_key",
      key: "sk-ant-api03-RESTOREKEY0123456789",
    });
    expect(restored.openai).toMatchObject({
      type: "oauth",
      access: "openai-access-token-0123456789",
    });
    expect(existsSync(paths.storePath)).toBe(false);
    expect(existsSync(paths.markerPath)).toBe(false);
    expect(existsSync(paths.persistentRoot)).toBe(false);
  });

  it("refuses privileged mutations from owner-writable oppi and points at root-owned oppi-vault-admin", async () => {
    const dummyConn = {
      getConfig: () => ({ experimental: { credentialVault: true } }),
    } as unknown as Parameters<typeof cmdVault>[0];
    const admin = `/usr/bin/sudo '${PRODUCTION_VAULT_ADMIN_BIN}'`;
    for (const [action, pos, flags, expectedFragment] of [
      ["enable", [], { package: "/tmp/OppiVault.pkg" }, "oppi-vault-install /tmp/OppiVault.pkg"],
      ["disable", [], {}, `${admin} disable`],
      ["disable", [], { "restore-credentials": "true" }, `${admin} disable --restore-credentials`],
      [
        "route",
        ["add"],
        {
          provider: "anthropic",
          origin: "https://gateway.example.com",
          path: "/v1/messages",
          methods: "POST",
          reason: "local gateway; $(id)",
        },
        `${admin} route add --provider anthropic --origin https://gateway.example.com --path /v1/messages --methods POST --reason 'local gateway; $(id)'`,
      ],
      [
        "route",
        ["remove"],
        { provider: "anthropic" },
        `${admin} route remove --provider anthropic`,
      ],
    ] as const) {
      const captured = await captureCliOutput(() =>
        cmdVault(dummyConn, action, [...pos], { ...flags, json: "true" }),
      );
      expect(captured.exitCode).toBe(1);
      const parsed = JSON.parse(captured.stdout) as { ok: boolean; error: { message: string } };
      expect(parsed.ok).toBe(false);
      expect(parsed.error.message).toContain(expectedFragment);
      expect(parsed.error.message).not.toContain("sudo oppi");
    }
  });

  it("runs route add/list/remove and disable through the root-owned admin-main entrypoint", async () => {
    const { paths, authPath } = makeRoot();
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      paths.configPath,
      JSON.stringify({
        ownerUid: typeof process.getuid === "function" ? process.getuid() : 0,
        roleUid: typeof process.getuid === "function" ? process.getuid() : 0,
        ownerHome: dirname(dirname(dirname(authPath))),
      }),
    );

    const routeAdd = [
      "route",
      "add",
      "--provider",
      "anthropic",
      "--origin",
      "https://gateway.example.com",
      "--path",
      "/v1/messages",
      "--methods",
      "POST",
      "--reason",
      "admin-main test",
      "--json",
    ];
    // An approval names the one header the credential may travel in.
    const unnamed = await runVaultAdminCli(routeAdd, { paths, allowNonRoot: true });
    expect(unnamed.exitCode).toBe(1);
    expect(unnamed.stdout).toContain("header that carries its credential");
    const added = await runVaultAdminCli([...routeAdd, "--credential-header", "X-Api-Key"], {
      paths,
      allowNonRoot: true,
    });
    expect(added.exitCode).toBe(0);
    expect(JSON.parse(added.stdout)).toMatchObject({
      ok: true,
      data: {
        route: {
          providerId: "anthropic",
          origin: "https://gateway.example.com",
          credentialHeaders: ["x-api-key"],
        },
      },
    });
    expect(JSON.parse(readFileSync(paths.routesPath, "utf8")).routes[0].credentialHeaders).toEqual([
      "x-api-key",
    ]);

    const listed = await runVaultAdminCli(["route", "list", "--json"], {
      paths,
      allowNonRoot: true,
    });
    expect(listed.exitCode).toBe(0);
    expect(JSON.parse(listed.stdout).data.routes).toHaveLength(1);

    const removed = await runVaultAdminCli(
      ["route", "remove", "--provider", "anthropic", "--json"],
      { paths, allowNonRoot: true },
    );
    expect(removed.exitCode).toBe(0);
    expect(JSON.parse(removed.stdout).data.removed).toBe(1);

    // Non-root production call refuses mutations
    if (typeof process.getuid === "function" && process.getuid() !== 0) {
      const denied = await runVaultAdminCli(["disable"], { paths, allowNonRoot: false });
      expect(denied.exitCode).toBe(1);
      expect(denied.stderr).toContain(PRODUCTION_VAULT_ADMIN_BIN);
    }
  });

  it("readVaultStatus fails closed on configError without trusting an unverified broker socket", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const status = await readVaultStatus({
      vault: {
        ...resolved.vault!,
        configError:
          "Credential vault unavailable: installed vault config is missing or not root-owned",
      },
    });
    expect(status.mode).toBe("vault");
    expect(status.available).toBe(false);
    expect(status.error).toContain("installed vault config is missing");
  });

  it("restores credentials only as the owner named in the installed config", async () => {
    const { paths, authPath } = makeRoot();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-OWNERONLY0123456789" });

    // No owner group: nothing to restore as, so nothing is written and the store stays.
    writeFileSync(paths.configPath, JSON.stringify({ ownerUid: process.getuid!(), roleUid: 1 }));
    await expect(
      disableVault({ paths, authPath, restoreCredentials: true, restoreRuntime: bunBinary() }),
    ).rejects.toThrow(/owner user and group/);

    // The writer runs as the owner, never as the caller: a caller that is not root cannot
    // become another user, so the restore fails before anything under the home is touched.
    if (process.getuid!() !== 0) {
      writeOwnerConfig(paths, { uid: process.getuid!() + 1, gid: process.getgid!() });
      await expect(
        disableVault({ paths, authPath, restoreCredentials: true, restoreRuntime: bunBinary() }),
      ).rejects.toThrow(/EPERM|not permitted/i);
      expect(existsSync(dirname(authPath))).toBe(false);
    }
    expect(readVaultStoreCredentials(paths).size).toBe(1);
    expect(existsSync(paths.markerPath)).toBe(true);
  });

  it("disableVault stops the broker before reading store, refuses symlinks, and cleans up app/bin", async () => {
    const { paths, authPath } = makeRoot();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-BEFORE-STOP-0123456789" });
    mkdirSync(paths.appDir, { recursive: true });
    mkdirSync(dirname(paths.adminBinPath), { recursive: true });
    writeFileSync(paths.adminBinPath, "#!/bin/sh\n");
    writeOwnerConfig(paths);

    // 1. Refuses restoring through a symlinked auth.json
    const outsideTarget = join(dirname(dirname(authPath)), "root-owned-target.txt");
    writeFileSync(outsideTarget, "ORIGINAL_SENSITIVE_CONTENT\n");
    mkdirSync(dirname(authPath), { recursive: true });
    symlinkSync(outsideTarget, authPath);
    await expect(
      disableVault({
        paths,
        authPath,
        restoreCredentials: true,
        restoreRuntime: bunBinary(),
      }),
    ).rejects.toThrow(/symlink/i);
    expect(readFileSync(outsideTarget, "utf8")).toBe("ORIGINAL_SENSITIVE_CONTENT\n");
    rmSync(authPath, { force: true });

    // 2. Stops broker BEFORE reading store (so a token rotated right before stop is captured)
    const events: string[] = [];
    const result = await disableVault({
      paths,
      authPath,
      restoreCredentials: true,
      restoreRuntime: bunBinary(),
      stopBroker: async () => {
        events.push("stopBroker");
        // Simulate broker persisting a refreshed token during clean shutdown before exit
        await store.put("anthropic", {
          type: "api_key",
          key: "sk-ant-api03-AFTER-STOP-0123456789",
        });
      },
    });
    expect(events).toEqual(["stopBroker"]);
    expect(result.restoredProviders).toEqual(["anthropic"]);
    const restored = JSON.parse(readFileSync(authPath, "utf8")) as Record<string, { key: string }>;
    expect(restored.anthropic?.key).toBe("sk-ant-api03-AFTER-STOP-0123456789");
    expect(existsSync(paths.appDir)).toBe(false);
    expect(existsSync(dirname(paths.adminBinPath))).toBe(false);
  });

  it("migrates through the real broker once, and a restarted broker remembers it", async () => {
    const { paths, authPath } = makeRoot();
    const broker = await startBroker(paths);
    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });
    const anthropic = { type: "api_key", key: "sk-ant-api03-REALBROKERMIGRATE0123456789" };
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(authPath, `${JSON.stringify({ anthropic })}\n`);
    const first = await migrateAuthJsonToVault({ authPath, broker: client });
    expect(first.moved).toEqual(["anthropic"]);
    expect(JSON.parse(readFileSync(authPath, "utf8"))).toEqual({});

    await broker.stop();
    await startBroker(paths);
    const openai = { type: "api_key", key: "sk-proj-TERMINALAFTER0123456789" };
    writeFileSync(authPath, `${JSON.stringify({ openai })}\n`);
    const second = await migrateAuthJsonToVault({ authPath, broker: client });
    expect(second.moved).toEqual([]);
    expect(JSON.parse(readFileSync(authPath, "utf8"))).toEqual({ openai });
    expect((await client.list()).map((entry) => entry.providerId)).toEqual(["anthropic"]);
  });

  it("surfaces rekeyRecommended after migration and keeps incompatible extension formats in auth.json as not_protected", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    await startBroker(paths);
    mkdirSync(dirname(authPath), { recursive: true });
    // Extension re-registered built-in "openai" with a custom non-broker credential shape
    writeFileSync(
      authPath,
      `${JSON.stringify({ openai: { type: "custom_ext_token", token: "ext-only-value" } }, null, 2)}\n`,
    );
    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    const vault = resolved.vault!;
    await vault.client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-MIGRATEDREKEY0123456789",
    });

    // Incompatible extension format stays readable from auth.json
    const extRead = await vault.credentials.read("openai");
    expect(extRead).toEqual({ type: "custom_ext_token", token: "ext-only-value" });

    const status = await readVaultStatus({
      vault,
      providerIds: () => ["anthropic", "openai"],
      migratedProviders: ["anthropic"],
    });
    expect(status.rekeyRecommended).toBe(true);
    expect(status.migratedProviders).toEqual(["anthropic"]);
    const byId = new Map(status.providers.map((entry) => [entry.providerId, entry]));
    expect(byId.get("anthropic")?.state).toBe("protected");
    expect(byId.get("openai")?.state).toBe("not_protected");
    expect(byId.get("openai")?.detail).toContain("Extension provider credential format");
  });

  it("persists migrated providers in the broker across restart and clears each when replaced", async () => {
    const { paths, authPath, modelsPath } = makeRoot();
    const broker = await startBroker(paths);
    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      authPath,
      `${JSON.stringify({
        anthropic: { type: "api_key", key: "sk-ant-api03-MIGRATEONE0123456789" },
        openai: { type: "api_key", key: "sk-proj-MIGRATETWO0123456789" },
      })}\n`,
    );
    const migrated = await migrateAuthJsonToVault({ authPath, broker: client });
    expect(migrated.moved.sort()).toEqual(["anthropic", "openai"]);
    let vault = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    }).vault!;
    let status = await readVaultStatus({ vault });
    expect(status.rekeyRecommended).toBe(true);
    expect(status.migratedProviders).toEqual(["anthropic", "openai"]);

    await broker.stop();
    await startBroker(paths);
    vault = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    }).vault!;
    status = await readVaultStatus({ vault });
    expect(status.rekeyRecommended).toBe(true);
    expect(status.migratedProviders).toEqual(["anthropic", "openai"]);

    await vault.client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-REPLACEDONE0123456789",
    });
    status = await readVaultStatus({ vault });
    expect(status.rekeyRecommended).toBe(true);
    expect(status.migratedProviders).toEqual(["openai"]);

    await vault.client.put("openai", {
      type: "api_key",
      key: "sk-proj-REPLACEDTWO0123456789",
    });
    status = await readVaultStatus({ vault });
    expect(status.rekeyRecommended).toBeUndefined();
    expect(status.migratedProviders).toBeUndefined();
  });

  it("disable through the admin CLI removes marker and files before plist, receipt, and account cleanup", async () => {
    const { paths } = makeRoot();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-DISABLEKEY0123456789" });
    mkdirSync(paths.runDir, { recursive: true });
    writeOwnerConfig(paths);
    const events: string[] = [];
    const result = await runVaultAdminCli(["disable"], {
      paths,
      allowNonRoot: true,
      stopBroker: () => {
        events.push("stopBroker");
        expect(existsSync(paths.markerPath)).toBe(true);
        expect(existsSync(paths.storePath)).toBe(true);
      },
      removePlist: () => {
        events.push("removePlist");
        expect(existsSync(paths.markerPath)).toBe(false);
        expect(existsSync(paths.persistentRoot)).toBe(false);
        expect(existsSync(paths.runtimeRoot)).toBe(false);
        expect(existsSync(paths.brokerHome)).toBe(false);
      },
      forgetPackageReceipt: () => {
        events.push("forgetPackageReceipt");
        expect(existsSync(paths.markerPath)).toBe(false);
      },
      removeRoleAccount: () => {
        events.push("removeRoleAccount");
        expect(existsSync(paths.markerPath)).toBe(false);
        expect(existsSync(paths.persistentRoot)).toBe(false);
        return {};
      },
    });
    expect(result.exitCode).toBe(0);
    expect(result.stdout).toBe("Vault disabled. Sign in again to each provider.\n");
    expect(events).toEqual([
      "stopBroker",
      "removePlist",
      "forgetPackageReceipt",
      "removeRoleAccount",
    ]);
    expect(existsSync(paths.persistentRoot)).toBe(false);
    expect(existsSync(paths.runtimeRoot)).toBe(false);
    expect(existsSync(paths.brokerHome)).toBe(false);
  });

  it("disable finishes with exit 0 and a clear leftover line when role user deletion is refused or throws", async () => {
    // 1. Account cleanup helper deletes the role group even when user deletion is refused.
    const accountEvents: string[] = [];
    const cleanupResult = cleanupVaultRoleAccounts({
      groupExists: () => true,
      deleteGroup: () => {
        accountEvents.push("deleteGroup");
      },
      userExists: () => true,
      deleteUser: () => {
        accountEvents.push("deleteUser:refused");
        return false;
      },
    });
    expect(accountEvents).toEqual(["deleteGroup", "deleteUser:refused"]);
    expect(cleanupResult).toEqual({ leftoverRoleUser: "_oppi-vault" });

    // 2. CLI disable where user deletion fails/returns leftover still removes marker + folders and exits 0.
    const { paths } = makeRoot();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-DISABLEKEY0123456789" });
    mkdirSync(paths.runDir, { recursive: true });
    writeOwnerConfig(paths);
    const result = await runVaultAdminCli(["disable"], {
      paths,
      allowNonRoot: true,
      stopBroker: () => {},
      removePlist: () => {},
      forgetPackageReceipt: () => {},
      removeRoleAccount: () => ({ leftoverRoleUser: "_oppi-vault" }),
    });
    expect(result.exitCode).toBe(0);
    expect(result.stderr).toBe("");
    expect(existsSync(paths.markerPath)).toBe(false);
    expect(existsSync(paths.persistentRoot)).toBe(false);
    expect(existsSync(paths.runtimeRoot)).toBe(false);
    expect(existsSync(paths.brokerHome)).toBe(false);
    expect(result.stdout).toContain("Vault disabled. Sign in again to each provider.");
    expect(result.stdout).toContain(
      "Hidden role user _oppi-vault was left (harmless; reused by a later enable). Remove it from a Terminal with permission: /usr/bin/sudo /usr/bin/dscl . -delete /Users/_oppi-vault",
    );

    // 3. Even if removeRoleAccount throws unexpectedly, disable still completes and exits 0.
    const second = makeRoot();
    mkdirSync(second.paths.runDir, { recursive: true });
    const thrownResult = await runVaultAdminCli(["disable", "--json"], {
      paths: second.paths,
      allowNonRoot: true,
      stopBroker: () => {},
      removePlist: () => {},
      forgetPackageReceipt: () => {},
      removeRoleAccount: () => {
        throw new Error("eDSPermissionError (-14120)");
      },
    });
    expect(thrownResult.exitCode).toBe(0);
    expect(existsSync(second.paths.markerPath)).toBe(false);
    expect(existsSync(second.paths.persistentRoot)).toBe(false);
    expect(existsSync(second.paths.runtimeRoot)).toBe(false);
    expect(JSON.parse(thrownResult.stdout)).toMatchObject({
      ok: true,
      data: {
        vault: {
          removed: true,
          leftoverRoleUser: "_oppi-vault",
          removeRoleUserCommand: "/usr/bin/sudo /usr/bin/dscl . -delete /Users/_oppi-vault",
        },
      },
    });
  });

  it("disable recovers cleanly when rerun after a half-finished earlier disable", async () => {
    // Half-finished state 1: plist/receipt already gone, daemon stopped, marker & folders remain.
    const first = makeRoot();
    const store = new VaultStore(first.paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-HALFDISABLE0123456789" });
    mkdirSync(first.paths.runDir, { recursive: true });
    const firstRun = await runVaultAdminCli(["disable"], {
      paths: first.paths,
      allowNonRoot: true,
      stopBroker: () => {},
      removePlist: () => {},
      forgetPackageReceipt: () => {},
      removeRoleAccount: () => ({}),
    });
    expect(firstRun.exitCode).toBe(0);
    expect(existsSync(first.paths.markerPath)).toBe(false);
    expect(existsSync(first.paths.brokerHome)).toBe(false);
    expect(existsSync(first.paths.runtimeRoot)).toBe(false);
    expect(existsSync(first.paths.persistentRoot)).toBe(false);

    // Half-finished state 2: marker and config already gone, only leftover broker/runtime dirs remain.
    const second = makeRoot();
    rmSync(second.paths.markerPath, { force: true });
    rmSync(second.paths.configPath, { force: true });
    mkdirSync(second.paths.runDir, { recursive: true });
    mkdirSync(second.paths.storeDir, { recursive: true });
    const secondRun = await runVaultAdminCli(["disable"], {
      paths: second.paths,
      allowNonRoot: true,
      stopBroker: () => {},
      removePlist: () => {},
      forgetPackageReceipt: () => {},
      removeRoleAccount: () => ({}),
    });
    expect(secondRun.exitCode).toBe(0);
    expect(existsSync(second.paths.persistentRoot)).toBe(false);
    expect(existsSync(second.paths.runtimeRoot)).toBe(false);
    expect(existsSync(second.paths.brokerHome)).toBe(false);

    // Rerunning a third time when everything is already gone is also idempotent.
    const thirdRun = await runVaultAdminCli(["disable"], {
      paths: second.paths,
      allowNonRoot: true,
      stopBroker: () => {},
      removePlist: () => {},
      forgetPackageReceipt: () => {},
      removeRoleAccount: () => ({}),
    });
    expect(thirdRun.exitCode).toBe(0);
  });

  it("stopVaultDaemonAndWait waits until launchd unloads and every observed broker PID exits", async () => {
    let bootoutCalls = 0;
    let poll = 0;
    const states: Array<{ loaded: boolean; pid?: number }> = [
      { loaded: true, pid: 1001 }, // before bootout
      { loaded: true, pid: 1002 }, // still loaded with restarted pid
      { loaded: false }, // unloaded, pids still exiting
      { loaded: false }, // pid 1001 exited, pid 1002 still exiting
      { loaded: false }, // all exited
    ];
    let alivePids = new Set([1001, 1002]);
    let sleeps = 0;

    await stopVaultDaemonAndWait({
      bootout: () => {
        bootoutCalls += 1;
      },
      inspectJob: () => {
        const state = states[Math.min(poll, states.length - 1)]!;
        poll += 1;
        if (poll === 4) alivePids = new Set([1002]);
        if (poll === 5) alivePids = new Set();
        return state;
      },
      isPidAlive: (pid) => alivePids.has(pid),
      sleep: async () => {
        sleeps += 1;
      },
      timeoutMs: 5_000,
    });

    expect(bootoutCalls).toBe(1);
    expect(poll).toBe(5);
    expect(sleeps).toBe(3);
  });

  it("stopVaultDaemonAndWait throws if the broker process never exits before the deadline", async () => {
    let clock = 0;
    await expect(
      stopVaultDaemonAndWait({
        bootout: () => {},
        inspectJob: () => ({ loaded: false, pid: 4242 }),
        isPidAlive: () => true,
        sleep: async (ms) => {
          clock += ms;
        },
        now: () => clock,
        timeoutMs: 300,
        pollIntervalMs: 100,
      }),
    ).rejects.toThrow(/Timed out waiting for the vault broker to exit/);
  });
});
