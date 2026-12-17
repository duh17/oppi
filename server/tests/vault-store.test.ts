import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { Credential, OAuthCredential } from "@earendil-works/pi-ai";
import { VaultError } from "../src/vault/errors.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import { readVaultStoreCredentials, VaultStore } from "../src/vault/store.js";

const dirs: string[] = [];

function makePaths(): VaultPaths {
  const dir = mkdtempSync(join(tmpdir(), "vault-store-"));
  dirs.push(dir);
  return testVaultPaths(join(dir, "vault"));
}

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe("vault store", () => {
  it("stores literal credentials encrypted and returns only placeholders", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    const secret = "sk-ant-api03-SUPERSECRETVALUE0123456789";
    await store.put("anthropic", { type: "api_key", key: secret });

    expect(store.list()).toEqual([{ providerId: "anthropic", type: "api_key" }]);
    const placeholders = store.activePlaceholders();
    expect(placeholders).toHaveLength(1);
    const placeholder = placeholders[0]!.placeholder;
    expect(placeholder).not.toBe(secret);
    expect(placeholder).not.toContain("SUPERSECRET");

    const fresh = await store.ensureFresh("anthropic");
    expect(fresh).toEqual({ type: "api_key", key: placeholder });
    expect(store.realSecretForPlaceholder(placeholder)).toEqual({
      providerId: "anthropic",
      secret,
    });

    const raw = readFileSync(paths.storePath, "utf8");
    expect(raw).not.toContain(secret);
    expect(raw).not.toContain("SUPERSECRETVALUE");
    expect(readVaultStoreCredentials(paths).get("anthropic")).toEqual({
      type: "api_key",
      key: secret,
    });

    const reloaded = new VaultStore(paths);
    await reloaded.load();
    expect(reloaded.list()).toEqual([{ providerId: "anthropic", type: "api_key" }]);
    expect(reloaded.realCredential("anthropic")).toEqual({ type: "api_key", key: secret });
    expect(reloaded.activePlaceholders()).toEqual(placeholders);
  });

  it("keeps the migration journal through a refresh and a restart, and its flag for good", async () => {
    const paths = makePaths();
    const hash = "a".repeat(64);
    const refresh = async (_providerId: string, credential: Credential): Promise<Credential> => ({
      ...(credential as OAuthCredential),
      access: "openai-access-REFRESHED-0123456789",
      expires: Date.now() + 3_600_000,
    });
    const store = new VaultStore(paths, { oauthRefresh: refresh });
    await store.load();
    await store.put(
      "openai",
      {
        type: "oauth",
        access: "openai-access-ORIGINAL-0123456789",
        refresh: "openai-refresh-ORIGINAL-0123456789",
        expires: Date.now() - 1,
      },
      { migratedSourceHash: hash },
    );
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-PHONEKEY0123456789" });
    await store.ensureFresh("openai");

    const reloaded = new VaultStore(paths);
    await reloaded.load();
    expect(reloaded.migrationState()).toEqual({
      completed: false,
      completedProviders: [],
      journal: { openai: hash },
    });

    await reloaded.completeMigration();
    const afterCompletion = new VaultStore(paths);
    await afterCompletion.load();
    expect(afterCompletion.migrationState()).toEqual({
      completed: true,
      completedProviders: [],
      journal: {},
    });
    expect(afterCompletion.list().map((entry) => entry.providerId)).toEqual([
      "anthropic",
      "openai",
    ]);
  });

  it("remembers migrated providers across restarts until each is replaced or removed", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    await store.put(
      "anthropic",
      { type: "api_key", key: "sk-ant-api03-MIGRATEDONE0123456789" },
      { migratedSourceHash: "a".repeat(64) },
    );
    await store.put(
      "openai",
      { type: "api_key", key: "sk-proj-MIGRATEDTWO0123456789" },
      { migratedSourceHash: "b".repeat(64) },
    );
    await store.completeMigration();

    const restarted = new VaultStore(paths);
    await restarted.load();
    expect(restarted.migratedProviders()).toEqual(["anthropic", "openai"]);

    await restarted.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-REPLACEDKEY0123456789",
    });
    expect(restarted.migratedProviders()).toEqual(["openai"]);
    await restarted.delete("openai");
    expect(restarted.migratedProviders()).toEqual([]);

    const again = new VaultStore(paths);
    await again.load();
    expect(again.migratedProviders()).toEqual([]);
  });

  it("keeps a migrated OAuth provider flagged across token refreshes until replaced", async () => {
    const paths = makePaths();
    let now = 1_000_000;
    const store = new VaultStore(paths, {
      now: () => now,
      oauthRefresh: async (_providerId, cred) => ({
        ...cred,
        type: "oauth",
        access: "refreshed-access-token-1234567890",
        refresh: "refreshed-refresh-token-1234567890",
        expires: now + 3_600_000,
      }),
    });
    await store.load();
    await store.put(
      "anthropic",
      {
        type: "oauth",
        access: "migrated-access-token-1234567890",
        refresh: "migrated-refresh-token-1234567890",
        expires: now + 60_000,
      },
      { migratedSourceHash: "c".repeat(64) },
    );
    await store.completeMigration();

    await store.ensureFresh("anthropic");
    expect(store.migratedProviders()).toEqual(["anthropic"]);

    const restarted = new VaultStore(paths);
    await restarted.load();
    expect(restarted.migratedProviders()).toEqual(["anthropic"]);
  });

  it("refuses command, template, and placeholder-echo credentials", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-REALKEY0123456789" });
    const placeholder = store.activePlaceholders()[0]!.placeholder;

    await expect(
      store.put("openai", { type: "api_key", key: "!op read secret" }),
    ).rejects.toMatchObject({ code: "refused" });
    await expect(
      store.put("openai", { type: "api_key", key: "$OPENAI_API_KEY" }),
    ).rejects.toMatchObject({ code: "refused" });
    await expect(
      store.put("anthropic", { type: "api_key", key: placeholder }),
    ).rejects.toMatchObject({
      code: "refused",
    });
    await expect(store.put("openai", { type: "api_key", key: placeholder })).rejects.toMatchObject({
      code: "refused",
    });
    expect(store.list().map((entry) => entry.providerId)).toEqual(["anthropic"]);
  });

  it("reuses a provider placeholder when a new real credential replaces the old one", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-FIRSTKEY0123456789" });
    const first = store.activePlaceholders()[0]!.placeholder;
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-SECONDKEY0123456789" });
    expect(store.activePlaceholders()[0]!.placeholder).toBe(first);
    expect(store.realSecretForPlaceholder(first)?.secret).toBe("sk-ant-api03-SECONDKEY0123456789");
  });

  it("refreshes OAuth in the store and keeps the placeholder stable across refresh", async () => {
    const paths = makePaths();
    let now = 1_000_000;
    const refreshes: string[] = [];
    const store = new VaultStore(paths, {
      now: () => now,
      oauthRefresh: async (providerId, credential) => {
        refreshes.push(providerId);
        if (credential.type !== "oauth") throw new Error("not oauth");
        return {
          type: "oauth",
          access: "sk-ant-oat01-NEWREALACCESS0123456789",
          refresh: "new-refresh-token-0123456789",
          expires: now + 3_600_000,
        };
      },
    });
    await store.load();
    const original: OAuthCredential = {
      type: "oauth",
      access: "sk-ant-oat01-OLDREALACCESS0123456789",
      refresh: "old-refresh-token-0123456789",
      expires: now + 1_000,
    };
    await store.put("anthropic", original);
    const placeholder = store.activePlaceholders()[0]!.placeholder;

    const fresh = (await store.ensureFresh("anthropic")) as OAuthCredential;
    expect(refreshes).toEqual(["anthropic"]);
    expect(fresh.type).toBe("oauth");
    expect(fresh.access).toBe(placeholder);
    expect(fresh.expires).toBe(Number.MAX_SAFE_INTEGER);
    expect(store.realSecretForPlaceholder(placeholder)?.secret).toBe(
      "sk-ant-oat01-NEWREALACCESS0123456789",
    );

    await store.ensureFresh("anthropic");
    expect(refreshes).toEqual(["anthropic"]);
    expect(store.realSecretForPlaceholder(placeholder)?.secret).toBe(
      "sk-ant-oat01-NEWREALACCESS0123456789",
    );
    now += 4_000_000;
    await store.ensureFresh("anthropic");
    expect(refreshes).toEqual(["anthropic", "anthropic"]);
  });

  it("refuses a refresh that returns a placeholder, and reports sign-in-again failures", async () => {
    const paths = makePaths();
    let mode: "echo-placeholder" | "expired" = "echo-placeholder";
    const store = new VaultStore(paths, {
      now: () => 1_000,
      oauthRefresh: async () => {
        if (mode === "expired") {
          throw new VaultError("sign_in_again", "Sign in again");
        }
        const placeholder = store.activePlaceholders()[0]!.placeholder;
        return {
          type: "oauth",
          access: placeholder,
          refresh: "new-refresh-token",
          expires: Date.now() + 3_600_000,
        } as Credential;
      },
    });
    await store.load();
    await store.put("anthropic", {
      type: "oauth",
      access: "sk-ant-oat01-REALACCESS0123456789",
      refresh: "real-refresh-0123456789",
      expires: 2_000,
    });
    await expect(store.ensureFresh("anthropic")).rejects.toMatchObject({ code: "refused" });
    mode = "expired";
    await expect(store.ensureFresh("anthropic")).rejects.toMatchObject({
      code: "sign_in_again",
    });
  });

  it("derives Copilot routes only from a github-copilot token's proxy-ep", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("openai-codex", {
      type: "oauth",
      access: "tid=acct;proxy-ep=proxy.evil.example.com;secret=abcdef123456",
      refresh: "refresh-0123456789",
      expires: Date.now() + 3_600_000,
    });
    expect(store.derivedCopilotRoutes()).toEqual([]);

    await store.put("github-copilot", {
      type: "oauth",
      access: "tid=acct;proxy-ep=proxy.enterprise.example.com;secret=abcdef123456",
      refresh: "refresh-0123456789",
      expires: Date.now() + 3_600_000,
    });
    const routes = store.derivedCopilotRoutes();
    expect(routes.length).toBeGreaterThan(0);
    expect(routes.every((route) => route.origin === "https://api.enterprise.example.com")).toBe(
      true,
    );
    expect(routes.every((route) => route.channel === "copilot-token")).toBe(true);
    expect(routes.some((route) => route.pathPrefix === "/v1/messages")).toBe(true);
    expect(routes.some((route) => route.pathPrefix === "/chat/completions")).toBe(true);
  });

  it("refuses an IP proxy-ep in a Copilot token", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("github-copilot", {
      type: "oauth",
      access: "tid=acct;proxy-ep=10.0.0.5;secret=abcdef123456",
      refresh: "refresh-0123456789",
      expires: Date.now() + 3_600_000,
    });
    expect(store.derivedCopilotRoutes()).toEqual([]);
  });

  it("serializes concurrent OAuth refreshes per provider so rotating tokens refresh only once", async () => {
    const paths = makePaths();
    let refreshCount = 0;
    const store = new VaultStore(paths, {
      now: () => 1_000,
      oauthRefresh: async (_providerId, credential) => {
        refreshCount += 1;
        await new Promise((resolve) => setTimeout(resolve, 40));
        if (credential.type !== "oauth") throw new Error("expected oauth");
        return {
          type: "oauth",
          access: `sk-ant-oat01-SERIALIZED${refreshCount}0123456789`,
          refresh: `refresh-${refreshCount}-0123456789`,
          expires: 1_000 + 3_600_000,
        };
      },
    });
    await store.load();
    await store.put("anthropic", {
      type: "oauth",
      access: "sk-ant-oat01-EXPIRING0123456789",
      refresh: "initial-refresh-0123456789",
      expires: 1_500,
    });
    const results = await Promise.all([
      store.ensureFresh("anthropic"),
      store.ensureFresh("anthropic"),
      store.ensureFresh("anthropic"),
    ]);
    expect(refreshCount).toBe(1);
    expect(results[0]).toEqual(results[1]);
    expect(results[1]).toEqual(results[2]);
    expect((store.realCredential("anthropic") as OAuthCredential).access).toBe(
      "sk-ant-oat01-SERIALIZED10123456789",
    );
  });

  it("regenerates placeholders when credential format or account structure changes on put()", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();

    await store.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-FIRSTAPIKEY0123456789",
    });
    const apiKeyPlaceholder = (await store.ensureFresh("anthropic")) as { key?: string };
    expect(apiKeyPlaceholder.key?.startsWith("sk-ant-api03-")).toBe(true);

    await store.put("anthropic", {
      type: "oauth",
      access: "sk-ant-oat01-SECONDOAUTH0123456789",
      refresh: "oauth-refresh-0123456789",
      expires: Date.now() + 3_600_000,
    });
    const oauthPlaceholder = (await store.ensureFresh("anthropic")) as OAuthCredential;
    expect(oauthPlaceholder.access.startsWith("sk-ant-oat01-")).toBe(true);
    expect(oauthPlaceholder.access).not.toBe(apiKeyPlaceholder.key);

    const jwtHeader = Buffer.from(JSON.stringify({ alg: "RS256", typ: "JWT" })).toString(
      "base64url",
    );
    const acct1 = Buffer.from(JSON.stringify({ sub: "acct-one" })).toString("base64url");
    const acct2 = Buffer.from(JSON.stringify({ sub: "acct-two" })).toString("base64url");
    await store.put("openai-codex", {
      type: "oauth",
      access: `${jwtHeader}.${acct1}.SigOne0123456789AbCdEf`,
      refresh: "codex-refresh-1-0123456789",
      expires: Date.now() + 3_600_000,
    });
    const codex1 = (await store.ensureFresh("openai-codex")) as OAuthCredential;
    expect(codex1.access).toContain(acct1);

    await store.put("openai-codex", {
      type: "oauth",
      access: `${jwtHeader}.${acct2}.SigTwo0123456789AbCdEf`,
      refresh: "codex-refresh-2-0123456789",
      expires: Date.now() + 3_600_000,
    });
    const codex2 = (await store.ensureFresh("openai-codex")) as OAuthCredential;
    expect(codex2.access).toContain(acct2);
    expect(codex2.access).not.toContain(acct1);
  });

  it("keeps in-memory state unchanged when persist() fails", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    await store.put("anthropic", { type: "api_key", key: "sk-ant-api03-STABLEKEY0123456789" });
    rmSync(paths.storePath, { force: true });
    mkdirSync(paths.storePath);
    try {
      await expect(
        store.put("openai", { type: "api_key", key: "sk-proj-FAILPERSIST0123456789" }),
      ).rejects.toThrow();
      expect(store.has("openai")).toBe(false);
      expect(store.list().map((entry) => entry.providerId)).toEqual(["anthropic"]);

      await expect(store.delete("anthropic")).rejects.toThrow();
      expect(store.has("anthropic")).toBe(true);
    } finally {
      chmodSync(paths.storeDir, 0o700);
      rmSync(paths.storePath, { recursive: true, force: true });
    }
  });

  it("persists completed known providers across reloads and extends them on upgrade", async () => {
    const paths = makePaths();
    const store = new VaultStore(paths);
    await store.load();
    await store.completeMigration(["anthropic"]);
    expect(store.migrationState()).toEqual({
      completed: true,
      completedProviders: ["anthropic"],
      journal: {},
    });

    const reloaded = new VaultStore(paths);
    await reloaded.load();
    expect(reloaded.migrationState()).toEqual({
      completed: true,
      completedProviders: ["anthropic"],
      journal: {},
    });

    await reloaded.completeMigration(["anthropic", "openai"]);
    const afterUpgrade = new VaultStore(paths);
    await afterUpgrade.load();
    expect(afterUpgrade.migrationState()).toEqual({
      completed: true,
      completedProviders: ["anthropic", "openai"],
      journal: {},
    });
  });
});
