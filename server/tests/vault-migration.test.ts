import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { Credential } from "@earendil-works/pi-ai";
import { properLockfile } from "../src/pi-lockfile.js";
import { migrateAuthJsonToVault, type VaultMigrationTarget } from "../src/vault/migration.js";
import type { VaultMigrationState } from "../src/vault/types.js";

const dirs: string[] = [];

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function makeAuthPath(data?: Record<string, unknown>): string {
  const dir = mkdtempSync(join(tmpdir(), "vault-migration-"));
  dirs.push(dir);
  const authPath = join(dir, "agent", "auth.json");
  if (data) {
    mkdirSync(join(dir, "agent"), { recursive: true });
    writeFileSync(authPath, `${JSON.stringify(data, null, 2)}\n`);
  }
  return authPath;
}

const KNOWN = ["anthropic", "openai", "xai", "openrouter", "google", "cloudflare-ai-gateway"];

/** The broker's side of the migration, as VaultStore keeps it: credentials, journal, flag. */
class MemoryBroker implements VaultMigrationTarget {
  /** The providers the broker's own pi-ai copy knows. */
  knownProviders = KNOWN;
  readonly credentials = new Map<string, Credential>();
  readonly journal = new Map<string, string>();
  completed = false;
  completedProviders: string[] = [];
  putCalls = 0;
  /** A put from anywhere but the migration (phone sign-in, refresh-free re-login). */
  put(providerId: string, credential: Credential): void {
    this.credentials.set(providerId, credential);
    this.journal.delete(providerId);
  }
  async migrationPut(providerId: string, credential: Credential, hash: string): Promise<void> {
    this.putCalls += 1;
    this.credentials.set(providerId, credential);
    this.journal.set(providerId, hash);
  }
  async status(): Promise<{ knownProviders: string[] }> {
    return { knownProviders: this.knownProviders };
  }
  async list(): Promise<readonly { providerId: string }[]> {
    return [...this.credentials.keys()].sort().map((providerId) => ({ providerId }));
  }
  async migrationState(): Promise<VaultMigrationState> {
    return {
      completed: this.completed,
      completedProviders: [...this.completedProviders],
      journal: Object.fromEntries(this.journal),
    };
  }
  async completeMigration(): Promise<void> {
    this.completed = true;
    this.completedProviders = [
      ...new Set([...this.completedProviders, ...this.knownProviders]),
    ].sort();
    this.journal.clear();
  }
}

function readAuth(authPath: string): Record<string, unknown> {
  return JSON.parse(readFileSync(authPath, "utf8")) as Record<string, unknown>;
}

describe("auth.json to vault migration", () => {
  it("moves literal known-provider entries, leaving managed-elsewhere, env-carrying and unknown entries", async () => {
    // Placeholders carry no env, so these ids would be lost if the key moved.
    const cloudflare = {
      type: "api_key",
      key: "cf-REALCLOUDFLAREKEY0123456789",
      env: { CLOUDFLARE_ACCOUNT_ID: "acct-1", CLOUDFLARE_GATEWAY_ID: "gw-1" },
    };
    const anthropic: Credential = {
      type: "api_key",
      key: "sk-ant-api03-MIGRATEDKEY0123456789",
    };
    const openai: Credential = {
      type: "oauth",
      access: "openai-access-token-0123456789",
      refresh: "openai-refresh-token-0123456789",
      expires: Date.now() + 3_600_000,
    };
    const authPath = makeAuthPath({
      anthropic,
      openai,
      xai: { type: "api_key", key: "!op read xai-key" },
      openrouter: { type: "api_key", key: "$OPENROUTER_API_KEY" },
      "extension-provider": { type: "api_key", key: "extension-key-value" },
      google: { type: "bogus" },
      "cloudflare-ai-gateway": cloudflare,
    });
    const broker = new MemoryBroker();
    const result = await migrateAuthJsonToVault({ authPath, broker });
    expect(result.moved.sort()).toEqual(["anthropic", "openai"]);
    expect(result.managedElsewhere.sort()).toEqual(["openrouter", "xai"]);
    expect(result.unknown).toEqual(["extension-provider"]);
    expect(result.notProtected.sort()).toEqual(["cloudflare-ai-gateway", "google"]);
    expect(result.failed).toEqual([]);
    expect(broker.completed).toBe(true);
    expect([...broker.credentials.keys()].sort()).toEqual(["anthropic", "openai"]);
    expect(broker.credentials.get("anthropic")).toEqual(anthropic);
    expect(broker.credentials.get("openai")).toEqual(openai);

    const remaining = JSON.parse(readFileSync(authPath, "utf8")) as Record<string, unknown>;
    expect(remaining["cloudflare-ai-gateway"]).toEqual(cloudflare);
    expect(Object.keys(remaining).sort()).toEqual([
      "cloudflare-ai-gateway",
      "extension-provider",
      "google",
      "openrouter",
      "xai",
    ]);
    expect(remaining.xai).toEqual({ type: "api_key", key: "!op read xai-key" });
    expect(remaining.openrouter).toEqual({ type: "api_key", key: "$OPENROUTER_API_KEY" });
    expect(remaining["extension-provider"]).toEqual({
      type: "api_key",
      key: "extension-key-value",
    });
  });

  it("holds pi's auth.json lock and survives a crash between put and removal", async () => {
    const anthropic: Credential = {
      type: "api_key",
      key: "sk-ant-api03-CRASHKEY0123456789",
    };
    const gmail = { type: "api_key", key: "extension-only-key" };
    const authPath = makeAuthPath({
      anthropic,
      "extension-provider": gmail,
    });
    const broker = new MemoryBroker();
    const resolved = realpathSync(authPath);
    const lockPath = `${resolved}.lock`;

    let lockHeldDuringMigration = false;
    let conflictRejected = false;
    await expect(
      migrateAuthJsonToVault({
        authPath,
        broker,
        beforeRemove: async () => {
          lockHeldDuringMigration = existsSync(lockPath);
          try {
            await properLockfile.lock(resolved, { retries: 0 });
          } catch (error) {
            conflictRejected = error instanceof Error && /already being held/i.test(error.message);
          }
          throw new Error("simulated crash between put and removal");
        },
      }),
    ).rejects.toThrow("simulated crash");
    expect(lockHeldDuringMigration).toBe(true);
    expect(conflictRejected).toBe(true);
    expect(existsSync(lockPath)).toBe(false);
    expect([...broker.credentials.keys()]).toEqual(["anthropic"]);

    expect(broker.completed).toBe(false);
    // The crash left auth.json untouched, and suppose the broker refreshed/rotated the token
    // before migration runs again (a refresh keeps the journal): the second run MUST skip the
    // put so it never clobbers the newer broker token, and still remove the journaled entry.
    const refreshedInBroker: Credential = {
      type: "api_key",
      key: "sk-ant-api03-NEWERBROKERKEY0123456789",
    };
    broker.credentials.set("anthropic", refreshedInBroker);
    const afterCrash = JSON.parse(readFileSync(authPath, "utf8")) as Record<string, unknown>;
    expect(afterCrash.anthropic).toEqual(anthropic);
    expect(afterCrash["extension-provider"]).toEqual(gmail);

    const second = await migrateAuthJsonToVault({ authPath, broker });
    expect(second.moved).toEqual(["anthropic"]);
    expect(second.unknown).toEqual(["extension-provider"]);
    expect(broker.putCalls).toBe(1);
    expect(broker.credentials.get("anthropic")).toEqual(refreshedInBroker);
    const remaining = JSON.parse(readFileSync(authPath, "utf8")) as Record<string, unknown>;
    expect(Object.keys(remaining)).toEqual(["extension-provider"]);
    expect(remaining["extension-provider"]).toEqual(gmail);
  });

  it("does not remove an entry that changed while migration held the lock", async () => {
    const anthropic: Credential = {
      type: "api_key",
      key: "sk-ant-api03-ORIGINALKEY0123456789",
    };
    const authPath = makeAuthPath({ anthropic });
    const broker = new MemoryBroker();
    const updated = { type: "api_key", key: "sk-ant-api03-CONCURRENTKEY0123456789" };
    const result = await migrateAuthJsonToVault({
      authPath,
      broker,
      beforeRemove: () => {
        writeFileSync(authPath, `${JSON.stringify({ anthropic: updated }, null, 2)}\n`);
      },
    });
    expect(result.moved).toEqual([]);
    expect(result.failed).toEqual([
      {
        providerId: "anthropic",
        error: "Credential changed during migration; left in auth.json",
      },
    ]);
    const remaining = JSON.parse(readFileSync(authPath, "utf8")) as Record<string, unknown>;
    expect(remaining.anthropic).toEqual(updated);
  });

  it("creates an empty auth.json when missing and reports nothing to move", async () => {
    const authPath = makeAuthPath();
    const broker = new MemoryBroker();
    const result = await migrateAuthJsonToVault({ authPath, broker });
    expect(result).toEqual({
      moved: [],
      managedElsewhere: [],
      unknown: [],
      kept: [],
      notProtected: [],
      failed: [],
    });
    expect(JSON.parse(readFileSync(authPath, "utf8"))).toEqual({});
  });

  it("never deletes an auth.json entry for a provider the vault held before this migration", async () => {
    // The phone stored one account's key; the terminal `pi` signed in with another.
    const terminal: Credential = { type: "api_key", key: "sk-ant-api03-TERMINALPIKEY0123456789" };
    const phone: Credential = { type: "api_key", key: "sk-ant-api03-PHONEACCOUNT0123456789" };
    const authPath = makeAuthPath({ anthropic: terminal });
    const broker = new MemoryBroker();
    broker.put("anthropic", phone);

    const result = await migrateAuthJsonToVault({ authPath, broker });
    expect(result.moved).toEqual([]);
    expect(result.kept).toEqual(["anthropic"]);
    expect(readAuth(authPath)).toEqual({ anthropic: terminal });
    expect(broker.credentials.get("anthropic")).toEqual(phone);
    expect(broker.putCalls).toBe(0);
  });

  it("keeps an entry rewritten after a crash, even for a provider it had put", async () => {
    const first: Credential = { type: "api_key", key: "sk-ant-api03-FIRSTRUNKEY0123456789" };
    const authPath = makeAuthPath({ anthropic: first });
    const broker = new MemoryBroker();
    await expect(
      migrateAuthJsonToVault({
        authPath,
        broker,
        beforeRemove: () => {
          throw new Error("crash");
        },
      }),
    ).rejects.toThrow("crash");
    // Before the next start, the terminal `pi` signs in again with a different key.
    const relogin: Credential = { type: "api_key", key: "sk-ant-api03-RELOGINKEY0123456789" };
    writeFileSync(authPath, `${JSON.stringify({ anthropic: relogin }, null, 2)}\n`);

    const second = await migrateAuthJsonToVault({ authPath, broker });
    expect(second.moved).toEqual([]);
    expect(second.kept).toEqual(["anthropic"]);
    expect(readAuth(authPath)).toEqual({ anthropic: relogin });
  });

  it("runs once: later auth.json entries stay where the terminal pi put them", async () => {
    const anthropic: Credential = { type: "api_key", key: "sk-ant-api03-ONCEKEY0123456789" };
    const authPath = makeAuthPath({ anthropic });
    const broker = new MemoryBroker();
    const first = await migrateAuthJsonToVault({ authPath, broker });
    expect(first.moved).toEqual(["anthropic"]);
    expect(broker.completed).toBe(true);

    const openai: Credential = { type: "api_key", key: "sk-proj-LATERTERMINALKEY0123456789" };
    writeFileSync(authPath, `${JSON.stringify({ openai, anthropic }, null, 2)}\n`);
    const second = await migrateAuthJsonToVault({ authPath, broker });
    expect(second.moved).toEqual([]);
    expect(readAuth(authPath)).toEqual({ openai, anthropic });
    expect(broker.putCalls).toBe(1);
  });

  it("leaves a provider the broker's pi-ai does not know in auth.json and still completes", async () => {
    // The server updated to a pi-ai with a new provider; the installed broker predates it.
    const anthropic: Credential = { type: "api_key", key: "sk-ant-api03-OLDBROKERKEY0123456789" };
    const newer = { type: "api_key", key: "newer-provider-key-0123456789" };
    const authPath = makeAuthPath({ anthropic, openai: newer });
    const broker = new MemoryBroker();
    broker.knownProviders = ["anthropic"];

    const result = await migrateAuthJsonToVault({ authPath, broker });
    expect(result.moved).toEqual(["anthropic"]);
    expect(result.unknown).toEqual(["openai"]);
    expect(result.failed).toEqual([]);
    expect(broker.completed).toBe(true);
    expect([...broker.credentials.keys()]).toEqual(["anthropic"]);
    expect(readAuth(authPath)).toEqual({ openai: newer });
  });

  it("re-runs migration only for newly added known providers after a broker upgrade", async () => {
    const anthropic: Credential = { type: "api_key", key: "sk-ant-api03-OLDBROKERKEY0123456789" };
    const newer: Credential = { type: "api_key", key: "sk-proj-NEWPROVIDERKEY0123456789" };
    const authPath = makeAuthPath({ anthropic, openai: newer });
    const broker = new MemoryBroker();
    broker.knownProviders = ["anthropic"];

    const first = await migrateAuthJsonToVault({ authPath, broker });
    expect(first.moved).toEqual(["anthropic"]);
    expect(first.unknown).toEqual(["openai"]);
    expect(broker.completedProviders).toEqual(["anthropic"]);

    // Terminal `pi` writes an anthropic key later; then the broker upgrades to also know `openai`.
    const terminalAnthropic: Credential = {
      type: "api_key",
      key: "sk-ant-api03-TERMINALAFTER0123456789",
    };
    writeFileSync(
      authPath,
      `${JSON.stringify({ anthropic: terminalAnthropic, openai: newer }, null, 2)}\n`,
    );
    broker.knownProviders = ["anthropic", "openai"];

    // Crash once between put and removal to verify incremental migration uses the same journal.
    await expect(
      migrateAuthJsonToVault({
        authPath,
        broker,
        beforeRemove: () => {
          throw new Error("upgrade crash");
        },
      }),
    ).rejects.toThrow("upgrade crash");
    expect(broker.completedProviders).toEqual(["anthropic"]);
    expect(broker.credentials.get("openai")).toEqual(newer);
    expect(broker.credentials.get("anthropic")).toEqual(anthropic);
    expect(broker.putCalls).toBe(2);

    const retry = await migrateAuthJsonToVault({ authPath, broker });
    expect(retry.moved).toEqual(["openai"]);
    expect(retry.failed).toEqual([]);
    expect(broker.putCalls).toBe(2);
    expect(broker.completedProviders).toEqual(["anthropic", "openai"]);
    expect(broker.credentials.get("anthropic")).toEqual(anthropic);
    expect(readAuth(authPath)).toEqual({ anthropic: terminalAnthropic });

    // A later start with the same provider list does nothing.
    const third = await migrateAuthJsonToVault({ authPath, broker });
    expect(third.moved).toEqual([]);
    expect(readAuth(authPath)).toEqual({ anthropic: terminalAnthropic });
  });
});
