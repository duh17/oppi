import { lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";

export interface VaultPaths {
  mode: "production" | "test";
  persistentRoot: string;
  markerPath: string;
  routesPath: string;
  configPath: string;
  brokerHome: string;
  storeDir: string;
  storePath: string;
  keyPath: string;
  caKeyPath: string;
  caDir: string;
  runtimeRoot: string;
  runDir: string;
  controlSocketPath: string;
  proxySocketPath: string;
  caCertPath: string;
  appDir: string;
  adminBinPath: string;
}

export const PRODUCTION_VAULT_CONFIG = {
  persistentRoot: "/Library/Application Support/OppiVault",
  brokerHome: "/var/oppi-vault",
  // Not under /var/run: macOS empties it at every boot, and the role user cannot recreate a
  // folder there, so the broker would fail closed until a reinstall.
  runtimeRoot: "/private/var/oppi-vault-run",
} as const;

export const PRODUCTION_VAULT_ADMIN_BIN = `${PRODUCTION_VAULT_CONFIG.persistentRoot}/bin/oppi-vault-admin`;

function makePaths(
  mode: VaultPaths["mode"],
  persistentRoot: string,
  runtimeRoot: string,
  brokerHome: string,
): VaultPaths {
  const runDir = join(runtimeRoot, "run");
  return {
    mode,
    persistentRoot,
    markerPath: join(persistentRoot, "installed"),
    routesPath: join(persistentRoot, "routes.json"),
    configPath: join(persistentRoot, "config.json"),
    brokerHome,
    storeDir: join(brokerHome, "store"),
    storePath: join(brokerHome, "store", "vault.enc"),
    keyPath: join(brokerHome, "store", "vault.key"),
    caKeyPath: join(brokerHome, "store", "ca.key"),
    caDir: join(brokerHome, "store", "ca"),
    runtimeRoot,
    runDir,
    controlSocketPath: join(runDir, "control.sock"),
    proxySocketPath: join(runDir, "proxy.sock"),
    caCertPath: join(runDir, "ca.pem"),
    appDir: join(persistentRoot, "app"),
    adminBinPath: join(persistentRoot, "bin", "oppi-vault-admin"),
  };
}

export function productionVaultPaths(): VaultPaths {
  return makePaths(
    "production",
    PRODUCTION_VAULT_CONFIG.persistentRoot,
    PRODUCTION_VAULT_CONFIG.runtimeRoot,
    PRODUCTION_VAULT_CONFIG.brokerHome,
  );
}

/** Explicit test-only layout: every file lives under a caller-owned temp folder. */
export function testVaultPaths(root: string): VaultPaths {
  return makePaths("test", join(root, "persistent"), join(root, "runtime"), join(root, "broker"));
}

export interface VaultInstalledConfig {
  ownerUid: number;
  roleUid: number;
  ownerGroup?: number;
  ownerHome?: string;
}

/** Read the root-owned installed config (owner uid, role uid, optional owner group). */
export function readVaultInstalledConfig(paths: VaultPaths): VaultInstalledConfig | undefined {
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(paths.configPath, "utf8"));
  } catch {
    return undefined;
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return undefined;
  const record = parsed as Record<string, unknown>;
  const ownerUid = record.ownerUid;
  const roleUid = record.roleUid;
  const ownerGroup = record.ownerGroup;
  const ownerHome = record.ownerHome;
  if (typeof ownerUid !== "number" || !Number.isInteger(ownerUid) || ownerUid < 0) return undefined;
  if (typeof roleUid !== "number" || !Number.isInteger(roleUid) || roleUid < 0) return undefined;
  if (
    ownerGroup !== undefined &&
    (typeof ownerGroup !== "number" || !Number.isInteger(ownerGroup) || ownerGroup < 0)
  ) {
    return undefined;
  }
  return {
    ownerUid,
    roleUid,
    ...(ownerGroup !== undefined ? { ownerGroup } : {}),
    ...(typeof ownerHome === "string" && ownerHome.startsWith("/") ? { ownerHome } : {}),
  };
}

/**
 * The root-owned installed marker keeps the vault on. Real custody accepts only a root-owned,
 * non-group/world-writable regular file; the test layout explicitly opts out of the ownership
 * check because it runs as the current user in a temp folder.
 */
export function vaultMarkerPresent(paths: VaultPaths): boolean {
  let stat;
  try {
    stat = lstatSync(paths.markerPath);
  } catch {
    return false;
  }
  if (!stat.isFile()) return false;
  if (paths.mode === "test") return true;
  if (typeof process.getuid === "function" && stat.uid !== 0) return false;
  return (stat.mode & 0o022) === 0;
}

function vaultRootFileTrusted(paths: VaultPaths, path: string): boolean {
  let stat;
  try {
    stat = lstatSync(path);
  } catch {
    return false;
  }
  if (!stat.isFile()) return false;
  if (paths.mode === "test") return true;
  if (typeof process.getuid === "function" && stat.uid !== 0) return false;
  return (stat.mode & 0o022) === 0;
}

/** Root-owned routes file: real custody ignores a file the owner can write. */
export function vaultRoutesFileTrusted(paths: VaultPaths): boolean {
  return vaultRootFileTrusted(paths, paths.routesPath);
}

/** Root-owned installed config: the broker refuses real custody with an owner-writable config. */
export function vaultConfigFileTrusted(paths: VaultPaths): boolean {
  return vaultRootFileTrusted(paths, paths.configPath);
}
