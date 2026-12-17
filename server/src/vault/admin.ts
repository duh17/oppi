import { spawn } from "node:child_process";
import { rmSync } from "node:fs";
import { extname } from "node:path";
import { fileURLToPath } from "node:url";
import type { Credential } from "@earendil-works/pi-ai";
import {
  approverIdForPublicKey,
  computeEnrollmentCode,
  decodeP256PublicKeyX963Base64,
  normalizeEnrollmentCode,
  readApproverCandidates,
  readBrokerPublicKeyFile,
  readVaultApprovers,
  writeVaultApprovers,
  type VaultApprover,
  type VaultApproversState,
} from "./approvers.js";
import { VaultError } from "./errors.js";
import type { VaultRestoreRequest } from "./restore-child.js";
import { readVaultStoreCredentials } from "./store.js";
import { readVaultInstalledConfig, vaultConfigFileTrusted, type VaultPaths } from "./paths.js";
import { readAdminRoutes, validateAdminRoute, writeAdminRoutes } from "./routes.js";
import type { VaultRoute } from "./types.js";

export interface AdminRouteInput {
  providerId: string;
  origin: string;
  pathPrefix: string;
  methods: string[];
  reason: string;
  /** The header the route takes its credential in, from the refused request. */
  credentialHeaders: string[];
  allowPrivate?: boolean;
}

/** Root-only admin route add. The routes file is root-owned; an owner-writable one is ignored. */
export function addVaultAdminRoute(paths: VaultPaths, input: AdminRouteInput): VaultRoute {
  const route = validateAdminRoute(input);
  const routes = readAdminRoutes(paths);
  // Approving another header for the same route adds to the earlier approval, never replaces it.
  const key = (entry: VaultRoute): string =>
    [
      entry.providerId,
      entry.origin,
      entry.pathPrefix,
      [...entry.methods].sort().join(","),
      [...entry.credentialHeaders].sort().join(","),
    ].join("|");
  const next = [...routes.filter((entry) => key(entry) !== key(route)), route];
  writeAdminRoutes(paths, next);
  return route;
}

export interface RemoveRouteFilter {
  providerId?: string;
  origin?: string;
  pathPrefix?: string;
}

/** Root-only admin route removal. Broad filters are the safe direction. */
export function removeVaultAdminRoutes(paths: VaultPaths, filter: RemoveRouteFilter): number {
  const routes = readAdminRoutes(paths);
  const remaining = routes.filter((entry) => {
    if (filter.providerId && entry.providerId !== filter.providerId) return true;
    if (filter.origin && entry.origin.toLowerCase() !== filter.origin.toLowerCase()) return true;
    if (filter.pathPrefix && entry.pathPrefix !== filter.pathPrefix) return true;
    return false;
  });
  const removed = routes.length - remaining.length;
  if (removed > 0) writeAdminRoutes(paths, remaining);
  return removed;
}

export function listVaultAdminRoutes(paths: VaultPaths): VaultRoute[] {
  return readAdminRoutes(paths);
}

/**
 * Root-only approver enrollment: reads the broker's real X-Wing public key and unexpired
 * candidates from the broker's home, recomputes the 80-bit Crockford enrollment code for every
 * candidate, and enrolls ONLY when exactly one matches. Never modifies files in the broker's home.
 */
export function addVaultApprover(
  paths: VaultPaths,
  code: string,
  options: { now?: () => number; expectedRoleUid?: number } = {},
): VaultApprover {
  const now = options.now ?? Date.now;
  const normalizedCode = normalizeEnrollmentCode(code);
  const trustOptions =
    options.expectedRoleUid !== undefined ? { expectedRoleUid: options.expectedRoleUid } : {};
  const brokerKey = readBrokerPublicKeyFile(paths, trustOptions);
  const candidates = readApproverCandidates(paths, now, { ...trustOptions, strictTrust: true });
  const matches = candidates.filter((candidate) => {
    const candidateKey = decodeP256PublicKeyX963Base64(candidate.publicKeyX963B64);
    return computeEnrollmentCode(brokerKey.publicKey, candidateKey) === normalizedCode;
  });
  if (matches.length === 0) {
    throw new VaultError(
      "not_found",
      "No active enrollment candidate matches that code (expired, wrong broker key, or typo)",
    );
  }
  if (matches.length > 1) {
    throw new VaultError(
      "refused",
      "Multiple enrollment candidates match that code; refusing to enroll",
    );
  }
  const matched = matches[0];
  if (!matched) {
    throw new VaultError("not_found", "No active enrollment candidate matches that code");
  }
  const existing = readVaultApprovers(paths);
  if (existing.status === "untrusted") {
    throw new VaultError("refused", `Refusing to modify approvers.json: ${existing.error}`);
  }
  const publicKey = decodeP256PublicKeyX963Base64(matched.publicKeyX963B64);
  const id = approverIdForPublicKey(publicKey);
  if (existing.approvers.some((approver) => approver.id === id)) {
    throw new VaultError("refused", `Approver ${id} is already enrolled`);
  }
  const approver: VaultApprover = {
    id,
    label: matched.label,
    publicKeyX963B64: matched.publicKeyX963B64,
    enrolledAt: now(),
    brokerKeyId: brokerKey.brokerKeyId,
  };
  writeVaultApprovers(paths, [...existing.approvers, approver]);
  return approver;
}

export function listVaultApprovers(paths: VaultPaths): VaultApproversState {
  return readVaultApprovers(paths);
}

/**
 * Root-only approver removal. Accepts a full 32-char id or an unambiguous hex prefix (>= 8 chars).
 * Removing the last approver removes `approvers.json` so vault mode returns to slice-1 behaviour.
 */
export function removeVaultApprover(
  paths: VaultPaths,
  idOrPrefix: string,
): { removed: VaultApprover; remainingCount: number } {
  const needle = idOrPrefix.trim().toLowerCase();
  if (!/^[0-9a-f]{8,32}$/.test(needle)) {
    throw new VaultError(
      "bad_request",
      "Approver id must be an 8-to-32 character hexadecimal id or prefix",
    );
  }
  const existing = readVaultApprovers(paths);
  if (existing.status === "untrusted") {
    throw new VaultError("refused", `Refusing to modify approvers.json: ${existing.error}`);
  }
  const matches = existing.approvers.filter(
    (approver) => approver.id === needle || approver.id.startsWith(needle),
  );
  if (matches.length === 0) {
    throw new VaultError("not_found", `No enrolled approver matches '${idOrPrefix}'`);
  }
  if (matches.length > 1) {
    throw new VaultError(
      "bad_request",
      `Multiple approvers match prefix '${idOrPrefix}'; give a longer id`,
    );
  }
  const removed = matches[0];
  if (!removed) {
    throw new VaultError("not_found", `No enrolled approver matches '${idOrPrefix}'`);
  }
  const remaining = existing.approvers.filter((approver) => approver.id !== removed.id);
  if (remaining.length === 0) {
    rmSync(paths.approversPath, { force: true });
  } else {
    writeVaultApprovers(paths, remaining);
  }
  return { removed, remainingCount: remaining.length };
}

const RESTORE_CHILD = fileURLToPath(
  new URL(`./restore-child${extname(fileURLToPath(import.meta.url))}`, import.meta.url),
);

/**
 * Write `credentials` into the owner's auth.json from a child process that drops to the owner's
 * uid and gid before it touches the home folder: root never writes there itself.
 */
async function restoreAsOwner(
  runtime: string,
  request: Omit<VaultRestoreRequest, "credentials"> & {
    credentials: ReadonlyMap<string, Credential>;
  },
): Promise<void> {
  if (request.credentials.size === 0) return;
  const payload: VaultRestoreRequest = {
    ...request,
    credentials: Object.fromEntries(request.credentials),
  };
  const child = spawn(runtime, ["--no-env-file", "--config=/dev/null", RESTORE_CHILD], {
    cwd: "/",
    env: { HOME: "/var/empty", PATH: "/usr/bin:/bin" },
    stdio: ["pipe", "ignore", "pipe"],
  });
  let stderr = "";
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk: string) => {
    stderr += chunk;
  });
  const exit = new Promise<number | null>((resolve, reject) => {
    child.once("error", reject);
    child.once("close", resolve);
  });
  child.stdin.end(JSON.stringify(payload));
  const code = await exit;
  if (code !== 0) {
    throw new Error(stderr.trim() || `Restoring credentials as the owner failed (exit ${code})`);
  }
}

export interface VaultAccountCleanupResult {
  /** Present when macOS refused deleting the hidden role user (e.g. TCC over SSH). */
  leftoverRoleUser?: string;
}

export interface DisableVaultOptions {
  paths: VaultPaths;
  authPath: string;
  restoreCredentials?: boolean;
  /** Called before reading/removing files in real custody (launchctl bootout + wait for exit). */
  stopBroker?: () => void | Promise<void>;
  /** Bun binary that runs the owner-side restore; the admin's own runtime by default. */
  restoreRuntime?: string;
  /**
   * Called after store, run folder, marker, and persistent files are removed: real custody
   * removes the LaunchDaemon plist and forgets the installer package receipt.
   */
  cleanupDaemon?: () => void | Promise<void>;
  /**
   * Called last, after files, LaunchDaemon, and receipt are removed: real custody removes
   * group memberships, the role group, and (best-effort) the hidden role user. Never aborts
   * or undoes the disable.
   */
  cleanupAccounts?: () =>
    VaultAccountCleanupResult | void | Promise<VaultAccountCleanupResult | void>;
}

export interface DisableVaultResult {
  restoredProviders: string[];
  removed: boolean;
  leftoverRoleUser?: string;
}

/**
 * Explicit root-only opt-out. Order of irreversible steps:
 * 1. Stop the broker and wait for exit (so no concurrent refresh races restore or deletion).
 * 2. Restore credentials to auth.json as ownerUid:ownerGroup (only if restoreCredentials).
 * 3. Remove encrypted store, run folder, installed marker, and persistent vault files.
 * 4. Remove the LaunchDaemon plist and package receipt.
 * 5. Clean up group membership, role group, and (best-effort) role user — never aborting.
 */
export async function disableVault(options: DisableVaultOptions): Promise<DisableVaultResult> {
  const { paths, authPath } = options;
  let owner: { uid: number; gid: number } | undefined;
  if (options.restoreCredentials) {
    if (paths.mode === "production" && !vaultConfigFileTrusted(paths)) {
      throw new Error("Installed vault config is missing or not root-owned");
    }
    const config = readVaultInstalledConfig(paths);
    if (config?.ownerGroup === undefined) {
      throw new Error("Vault config names no owner user and group to restore credentials as");
    }
    owner = { uid: config.ownerUid, gid: config.ownerGroup };
  }
  // 1. Stop the broker BEFORE reading the encrypted store or removing any files.
  await options.stopBroker?.();
  // 2. Restore credentials (if requested) while store and restore-child are still on disk.
  const restoredProviders: string[] = [];
  if (owner) {
    const credentials = readVaultStoreCredentials(paths);
    await restoreAsOwner(options.restoreRuntime ?? process.execPath, {
      authPath,
      ...owner,
      credentials,
    });
    restoredProviders.push(...[...credentials.keys()].sort());
  }
  // 3. Remove store, run folder, installed marker, and remaining vault files before system cleanup.
  rmSync(paths.brokerHome, { recursive: true, force: true });
  rmSync(paths.runtimeRoot, { recursive: true, force: true });
  rmSync(paths.markerPath, { force: true });
  rmSync(paths.persistentRoot, { recursive: true, force: true });
  // 4. Remove LaunchDaemon plist and package receipt (idempotent).
  await options.cleanupDaemon?.();
  // 5. Account cleanup last: never abort or undo the disable.
  let leftoverRoleUser: string | undefined;
  try {
    const accountCleanup = await options.cleanupAccounts?.();
    leftoverRoleUser = accountCleanup?.leftoverRoleUser;
  } catch {
    /* account cleanup must never abort or undo the disable */
  }
  return {
    restoredProviders,
    removed: true,
    ...(leftoverRoleUser ? { leftoverRoleUser } : {}),
  };
}
