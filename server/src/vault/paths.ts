import { lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";

export interface VaultPaths {
  mode: "production" | "test";
  persistentRoot: string;
  markerPath: string;
  routesPath: string;
  approversPath: string;
  configPath: string;
  brokerHome: string;
  storeDir: string;
  storePath: string;
  keyPath: string;
  brokerPublicKeyPath: string;
  candidatesPath: string;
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
    approversPath: join(persistentRoot, "approvers.json"),
    configPath: join(persistentRoot, "config.json"),
    brokerHome,
    storeDir: join(brokerHome, "store"),
    storePath: join(brokerHome, "store", "vault.enc"),
    keyPath: join(brokerHome, "store", "vault.key"),
    brokerPublicKeyPath: join(brokerHome, "store", "broker-public-key.json"),
    candidatesPath: join(brokerHome, "store", "approver-candidates.json"),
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

/** Root-owned approvers file: real custody rejects a file the owner can write (fail closed). */
export function vaultApproversFileTrusted(paths: VaultPaths): boolean {
  return vaultRootFileTrusted(paths, paths.approversPath);
}

/**
 * Broker-owned file inside `paths.storeDir` (`broker-public-key.json`, `approver-candidates.json`):
 * must be a regular file (never a symlink) with no group or world bits, inside a non-group/world
 * `storeDir`, and in production (or when `expectedRoleUid` is supplied) owned by `roleUid` from
 * the root-owned installed config.
 */
export function vaultBrokerFileTrusted(
  paths: VaultPaths,
  filePath: string,
  expectedRoleUid?: number,
): { trusted: true } | { trusted: false; error: string } {
  let stat;
  try {
    stat = lstatSync(filePath);
  } catch {
    return { trusted: false, error: "file could not be inspected" };
  }
  if (!stat.isFile()) {
    return { trusted: false, error: "not a regular file" };
  }
  if ((stat.mode & 0o077) !== 0) {
    return { trusted: false, error: "accessible by group or world" };
  }

  let dirStat;
  try {
    dirStat = lstatSync(paths.storeDir);
  } catch {
    return { trusted: false, error: "broker store directory could not be inspected" };
  }
  if (!dirStat.isDirectory()) {
    return { trusted: false, error: "broker store directory is not a directory" };
  }
  if ((dirStat.mode & 0o077) !== 0) {
    return { trusted: false, error: "broker store directory is accessible by group or world" };
  }

  let roleUid = expectedRoleUid;
  if (roleUid === undefined && paths.mode === "production") {
    if (!vaultConfigFileTrusted(paths)) {
      return { trusted: false, error: "installed vault config is missing or not root-owned" };
    }
    const config = readVaultInstalledConfig(paths);
    if (!config) {
      return { trusted: false, error: "installed vault config is unreadable or invalid" };
    }
    roleUid = config.roleUid;
  }

  if (roleUid !== undefined) {
    if (stat.uid !== roleUid) {
      return { trusted: false, error: "not owned by vault broker user" };
    }
    if (dirStat.uid !== roleUid) {
      return { trusted: false, error: "broker store directory is not owned by vault broker user" };
    }
  }

  return { trusted: true };
}
