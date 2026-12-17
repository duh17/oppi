import { spawn } from "node:child_process";
import { rmSync } from "node:fs";
import { dirname, extname } from "node:path";
import { fileURLToPath } from "node:url";
import type { Credential } from "@earendil-works/pi-ai";
import type { VaultRestoreRequest } from "./restore-child.js";
import { readVaultStoreCredentials } from "./store.js";
import {
  readVaultInstalledConfig,
  vaultConfigFileTrusted,
  vaultMarkerPresent,
  type VaultPaths,
} from "./paths.js";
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

export interface DisableVaultOptions {
  paths: VaultPaths;
  authPath: string;
  restoreCredentials?: boolean;
  /** Called before reading/removing files in real custody (launchctl bootout). */
  stopBroker?: () => void | Promise<void>;
  /** Bun binary that runs the owner-side restore; the admin's own runtime by default. */
  restoreRuntime?: string;
}

export interface DisableVaultResult {
  restoredProviders: string[];
  removed: boolean;
}

/**
 * Explicit root-only opt-out. Stops the broker first so no concurrent refresh can race the
 * restore; without restoreCredentials the store is deleted and nothing is exported; with it,
 * credentials are written back to auth.json by a process running as ownerUid:ownerGroup.
 */
export async function disableVault(options: DisableVaultOptions): Promise<DisableVaultResult> {
  const { paths, authPath } = options;
  if (paths.mode === "production" && !vaultMarkerPresent(paths)) {
    throw new Error("The credential vault is not installed");
  }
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
  // Stop the broker BEFORE reading the encrypted store so a live refresh cannot leave stale tokens.
  await options.stopBroker?.();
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
  rmSync(paths.markerPath, { force: true });
  rmSync(paths.configPath, { force: true });
  rmSync(paths.routesPath, { force: true });
  rmSync(paths.runtimeRoot, { recursive: true, force: true });
  rmSync(paths.brokerHome, { recursive: true, force: true });
  rmSync(paths.appDir, { recursive: true, force: true });
  rmSync(dirname(paths.adminBinPath), { recursive: true, force: true });
  return { restoredProviders, removed: true };
}
