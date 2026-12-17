import { createHash, randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { dirname } from "node:path";
import type { Credential } from "@earendil-works/pi-ai";
import { properLockfile } from "../pi-lockfile.js";
import {
  assertLiteralCredential,
  carriesEnvironment,
  findNonLiteralField,
} from "./placeholders.js";
import type { VaultBrokerStatus, VaultMigrationState, VaultWriteGateResult } from "./types.js";

export interface VaultMigrationResult {
  moved: string[];
  managedElsewhere: string[];
  unknown: string[];
  /** Left in auth.json because the vault already held a credential this migration did not put. */
  kept: string[];
  /** Left in auth.json in a shape the vault does not hold; shown as not protected. */
  notProtected: string[];
  /** Not moved this time; the next start retries them. */
  failed: Array<{ providerId: string; error: string }>;
}

export interface VaultMigrationTarget {
  status(): Promise<Pick<VaultBrokerStatus, "knownProviders">>;
  list(): Promise<readonly { providerId: string }[]>;
  migrationState(): Promise<VaultMigrationState>;
  migrationPut(
    providerId: string,
    credential: Credential,
    sourceHash: string,
  ): Promise<VaultWriteGateResult | void>;
  completeMigration(): Promise<void>;
}

export interface VaultMigrationOptions {
  authPath: string;
  broker: VaultMigrationTarget;
  /** Explicit test seam to simulate a crash between put and removal. */
  beforeRemove?: () => void | Promise<void>;
}

function readAuthFile(authPath: string): Record<string, unknown> {
  if (!existsSync(authPath)) return {};
  const parsed: unknown = JSON.parse(readFileSync(authPath, "utf8"));
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new Error("Invalid auth.json: expected an object");
  }
  return parsed as Record<string, unknown>;
}

function writeAuthFile(authPath: string, data: Record<string, unknown>): void {
  const temp = `${authPath}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600 });
  try {
    chmodSync(temp, 0o600);
  } catch {
    /* keep the created mode */
  }
  renameSync(temp, authPath);
}

function entryHash(value: unknown): string {
  return createHash("sha256").update(JSON.stringify(value), "utf8").digest("hex");
}

/**
 * Move literal credentials of the providers the broker knows (from its own pi-ai copy, which may
 * be older than the server's) from auth.json into the vault inside one hold of pi's
 * auth.json lock, once: the broker keeps a completion flag. Each put is journaled in the broker
 * with the hash of the auth.json entry it came from, and an entry is removed only when it is
 * still that entry, so a crash between put and removal is finished on the next start while a
 * credential the vault already held, or one the terminal `pi` wrote since, stays in auth.json.
 */
export async function migrateAuthJsonToVault(
  options: VaultMigrationOptions,
): Promise<VaultMigrationResult> {
  const { broker } = options;
  const state = await broker.migrationState();
  // The broker refuses any other provider, so another one stays in auth.json, not protected.
  const currentKnown = (await broker.status()).knownProviders;
  const knownProviders = new Set(currentKnown);
  const completedProviders = new Set(state.completedProviders);
  const targetProviders = state.completed
    ? new Set(currentKnown.filter((providerId) => !completedProviders.has(providerId)))
    : knownProviders;
  if (state.completed && targetProviders.size === 0) {
    return { moved: [], managedElsewhere: [], unknown: [], kept: [], notProtected: [], failed: [] };
  }
  mkdirSync(dirname(options.authPath), { recursive: true, mode: 0o700 });
  if (!existsSync(options.authPath)) writeFileSync(options.authPath, "{}\n", { mode: 0o600 });
  const authPath = realpathSync(options.authPath);
  const release = await properLockfile.lock(authPath, { retries: 5, stale: 30_000 });
  try {
    const original = readAuthFile(authPath);
    const alreadyInBroker = new Set((await broker.list()).map((entry) => entry.providerId));
    /** Provider id -> hash of the auth.json entry the vault now holds from this migration. */
    const hashes = new Map<string, string>();
    const moved: string[] = [];
    const managedElsewhere: string[] = [];
    const unknown: string[] = [];
    const kept: string[] = [];
    const notProtected: string[] = [];
    const failed: Array<{ providerId: string; error: string }> = [];
    for (const [providerId, rawCredential] of Object.entries(original)) {
      if (!knownProviders.has(providerId)) {
        unknown.push(providerId);
        continue;
      }
      // Providers already covered by an earlier completed migration stay where terminal `pi` put them.
      if (!targetProviders.has(providerId)) continue;
      if (
        typeof rawCredential !== "object" ||
        rawCredential === null ||
        Array.isArray(rawCredential)
      ) {
        managedElsewhere.push(providerId);
        continue;
      }
      const credential = rawCredential as Credential;
      if (findNonLiteralField(credential) !== undefined) {
        managedElsewhere.push(providerId);
        continue;
      }
      try {
        assertLiteralCredential(credential);
      } catch {
        // A shape the broker cannot hold (an extension's format) stays usable from auth.json.
        notProtected.push(providerId);
        continue;
      }
      if (carriesEnvironment(credential)) {
        // Placeholders carry no `env` (Cloudflare account ids, Bedrock's AWS_PROFILE).
        notProtected.push(providerId);
        continue;
      }
      const hash = entryHash(rawCredential);
      if (state.journal[providerId] === hash) {
        // An earlier run put this very entry and stopped before removing it. Never put it again:
        // the broker may have refreshed a rotating token since.
        hashes.set(providerId, hash);
        moved.push(providerId);
        continue;
      }
      if (alreadyInBroker.has(providerId)) {
        kept.push(providerId);
        continue;
      }
      try {
        const result = await broker.migrationPut(providerId, credential, hash);
        if (result && typeof result === "object" && result.pendingApproval) {
          failed.push({
            providerId,
            error: `Pending phone approval (${result.pendingApproval})`,
          });
          continue;
        }
        hashes.set(providerId, hash);
        moved.push(providerId);
      } catch (error) {
        failed.push({
          providerId,
          error: error instanceof Error ? error.message : String(error),
        });
      }
    }
    const listed = new Set((await broker.list()).map((entry) => entry.providerId));
    const confirmed = moved.filter((providerId) => listed.has(providerId));
    for (const providerId of moved) {
      if (!listed.has(providerId)) {
        failed.push({ providerId, error: "Broker did not confirm the stored credential" });
      }
    }
    const removed: string[] = [];
    if (confirmed.length > 0) {
      if (options.beforeRemove) await options.beforeRemove();
      const latest = readAuthFile(authPath);
      let changed = false;
      for (const providerId of confirmed) {
        if (!(providerId in latest)) {
          removed.push(providerId);
          continue;
        }
        if (entryHash(latest[providerId]) !== hashes.get(providerId)) {
          failed.push({
            providerId,
            error: "Credential changed during migration; left in auth.json",
          });
          continue;
        }
        delete latest[providerId];
        removed.push(providerId);
        changed = true;
      }
      if (changed) writeAuthFile(authPath, latest);
    }
    // A failed entry is retried on the next start; otherwise the migration never runs again.
    if (failed.length === 0) await broker.completeMigration();
    return { moved: removed, managedElsewhere, unknown, kept, notProtected, failed };
  } finally {
    await release().catch(() => undefined);
  }
}
