#!/usr/bin/env bun
import { execFileSync, spawnSync } from "node:child_process";
import { realpathSync, rmSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  addVaultAdminRoute,
  addVaultApprover,
  disableVault,
  listVaultAdminRoutes,
  listVaultApprovers,
  removeVaultAdminRoutes,
  removeVaultApprover,
  type VaultAccountCleanupResult,
} from "./admin.js";
import { vaultAdminCommand } from "./admin-command.js";
import {
  productionVaultPaths,
  readVaultInstalledConfig,
  vaultConfigFileTrusted,
  type VaultPaths,
} from "./paths.js";

export interface VaultAdminCliResult {
  exitCode: number;
  stdout: string;
  stderr: string;
}

const VAULT_PLIST_PATH = "/Library/LaunchDaemons/com.oppi.vault.plist";
const VAULT_PACKAGE_ID = "com.oppi.vault";
const ROLE_USER = "_oppi-vault";
const ROLE_GROUP = "oppi-vault";
/**
 * Short timeout for deleting the hidden role user record: OpenDirectory responds in <100ms when
 * allowed or refused (eDSPermissionError over SSH); on macOS 27.3 without TCC approval in
 * Terminal.app it stalls on a modal dialog, so cap the wait instead of hanging for 10s.
 */
const ROLE_USER_DELETE_TIMEOUT_MS = 2_000;

function removeRoleUserCommand(roleUser: string): string {
  return `/usr/bin/sudo /usr/bin/dscl . -delete /Users/${roleUser}`;
}

function sleepMs(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function launchdJob(): { loaded: boolean; pid?: number } {
  const result = spawnSync("/bin/launchctl", ["print", "system/com.oppi.vault"], {
    encoding: "utf8",
    timeout: 5_000,
  });
  if (result.status !== 0) return { loaded: false };
  const match = /^\s*pid = (\d+)\s*$/m.exec(result.stdout ?? "");
  return {
    loaded: true,
    ...(match?.[1] ? { pid: Number(match[1]) } : {}),
  };
}

function processAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

export interface StopVaultDaemonHooks {
  bootout?: () => void;
  inspectJob?: () => { loaded: boolean; pid?: number };
  isPidAlive?: (pid: number) => boolean;
  sleep?: (ms: number) => Promise<void>;
  now?: () => number;
  timeoutMs?: number;
  pollIntervalMs?: number;
}

/** Stop the broker daemon and wait until launchd has unloaded it and the process has exited. */
export async function stopVaultDaemonAndWait(hooks: StopVaultDaemonHooks = {}): Promise<void> {
  const inspectJob = hooks.inspectJob ?? launchdJob;
  const isPidAlive = hooks.isPidAlive ?? processAlive;
  const sleep = hooks.sleep ?? sleepMs;
  const now = hooks.now ?? Date.now;
  const timeoutMs = hooks.timeoutMs ?? 10_000;
  const pollIntervalMs = hooks.pollIntervalMs ?? 100;
  const bootout =
    hooks.bootout ??
    (() => {
      try {
        execFileSync("/bin/launchctl", ["bootout", "system/com.oppi.vault"], {
          stdio: "ignore",
          timeout: 10_000,
        });
      } catch {
        /* daemon was not loaded */
      }
    });

  const seenPids = new Set<number>();
  const before = inspectJob();
  if (before.pid !== undefined) seenPids.add(before.pid);
  bootout();
  const deadline = now() + timeoutMs;
  while (true) {
    const current = inspectJob();
    if (current.pid !== undefined) seenPids.add(current.pid);
    const anyAlive = [...seenPids].some((pid) => isPidAlive(pid));
    if (!current.loaded && !anyAlive) return;
    if (now() >= deadline) {
      throw new Error("Timed out waiting for the vault broker to exit");
    }
    await sleep(pollIntervalMs);
  }
}

function dsclRecordExists(kind: "Users" | "Groups", name: string): boolean {
  return (
    spawnSync("/usr/bin/dscl", [".", "-read", `/${kind}/${name}`], {
      stdio: "ignore",
      timeout: 5_000,
    }).status === 0
  );
}

export interface CleanupRoleAccountHooks {
  groupExists?: () => boolean;
  deleteGroup?: () => void;
  userExists?: () => boolean;
  deleteUser?: () => boolean;
}

/**
 * Best-effort account cleanup: delete the role group first (which also drops its memberships,
 * and macOS allows this over SSH), then try deleting the hidden role user with a short timeout.
 * Never throws; if macOS refuses or stalls on TCC approval, leaves `_oppi-vault` (harmless,
 * reused on later enable) and reports it so the CLI prints one clear removal command.
 */
export function cleanupVaultRoleAccounts(
  hooks: CleanupRoleAccountHooks = {},
): VaultAccountCleanupResult {
  const groupExists = hooks.groupExists ?? (() => dsclRecordExists("Groups", ROLE_GROUP));
  const deleteGroup =
    hooks.deleteGroup ??
    (() => {
      spawnSync("/usr/bin/dscl", [".", "-delete", `/Groups/${ROLE_GROUP}`], {
        stdio: "ignore",
        timeout: 5_000,
      });
    });
  const userExists = hooks.userExists ?? (() => dsclRecordExists("Users", ROLE_USER));
  const deleteUser =
    hooks.deleteUser ??
    (() => {
      const result = spawnSync("/usr/bin/dscl", [".", "-delete", `/Users/${ROLE_USER}`], {
        encoding: "utf8",
        timeout: ROLE_USER_DELETE_TIMEOUT_MS,
      });
      return result.status === 0 && !result.error;
    });

  try {
    if (groupExists()) {
      deleteGroup();
    }
  } catch {
    /* best effort */
  }

  try {
    if (!userExists()) return {};
    const deleted = deleteUser();
    if (deleted || !userExists()) return {};
    return { leftoverRoleUser: ROLE_USER };
  } catch {
    try {
      return userExists() ? { leftoverRoleUser: ROLE_USER } : {};
    } catch {
      return { leftoverRoleUser: ROLE_USER };
    }
  }
}

/** Forget the installer package receipt so a later enable is a clean install. */
function forgetVaultPackageReceipt(): void {
  spawnSync("/usr/sbin/pkgutil", ["--forget", VAULT_PACKAGE_ID], {
    stdio: "ignore",
    timeout: 10_000,
  });
}

function parseFlags(argv: readonly string[]): {
  positional: string[];
  flags: Record<string, string>;
} {
  const positional: string[] = [];
  const flags: Record<string, string> = {};
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === undefined) continue;
    if (!arg.startsWith("--")) {
      positional.push(arg);
      continue;
    }
    const eq = arg.indexOf("=");
    if (eq > 2) {
      flags[arg.slice(2, eq)] = arg.slice(eq + 1);
      continue;
    }
    const name = arg.slice(2);
    if (name === "json" || name === "restore-credentials" || name === "allow-private") {
      flags[name] = "true";
    } else {
      const value = argv[index + 1];
      if (value !== undefined && !value.startsWith("--")) {
        flags[name] = value;
        index += 1;
      } else {
        flags[name] = "true";
      }
    }
  }
  return { positional, flags };
}

function requireRoot(action: string, allowNonRoot: boolean): void {
  if (allowNonRoot) return;
  if (typeof process.getuid === "function" && process.getuid() === 0) return;
  throw new Error(
    `'oppi-vault-admin ${action}' requires root; run: ${vaultAdminCommand(action.split(" "))}`,
  );
}

export async function runVaultAdminCli(
  argv: readonly string[],
  options: {
    paths?: VaultPaths;
    allowNonRoot?: boolean;
    stopBroker?: () => void | Promise<void>;
    removePlist?: () => void;
    forgetPackageReceipt?: () => void;
    removeRoleAccount?: () => VaultAccountCleanupResult | void;
  } = {},
): Promise<VaultAdminCliResult> {
  const { positional, flags } = parseFlags(argv);
  const json = flags.json === "true";
  const paths = options.paths ?? productionVaultPaths();
  const allowNonRoot = options.allowNonRoot === true && paths.mode === "test";

  const ok = (human: string, data: unknown): VaultAdminCliResult => ({
    exitCode: 0,
    stdout: json ? `${JSON.stringify({ ok: true, data })}\n` : `${human}\n`,
    stderr: "",
  });
  const fail = (message: string): VaultAdminCliResult => ({
    exitCode: 1,
    stdout: json ? `${JSON.stringify({ ok: false, error: { message } })}\n` : "",
    stderr: json ? "" : `Error: ${message}\n`,
  });

  const command = positional[0];
  try {
    if (command === "route") {
      const sub = positional[1];
      if (sub === "list") {
        const routes = listVaultAdminRoutes(paths);
        const human =
          routes.length === 0
            ? "No admin-approved vault routes."
            : routes
                .map(
                  (route) =>
                    `${route.providerId} ${route.methods.join(",")} ${route.origin}${route.pathPrefix} · ${route.credentialHeaders.join(",")} · ${route.reason}`,
                )
                .join("\n");
        return ok(human, { routes });
      }
      if (sub === "add") {
        requireRoot("route add", allowNonRoot);
        const methods = (flags.methods ?? "POST")
          .split(",")
          .map((method) => method.trim())
          .filter(Boolean);
        const route = addVaultAdminRoute(paths, {
          providerId: flags.provider ?? "",
          origin: flags.origin ?? "",
          pathPrefix: flags.path ?? "/",
          methods,
          reason: flags.reason ?? "",
          credentialHeaders: flags["credential-header"] ? [flags["credential-header"]] : [],
          ...(flags["allow-private"] === "true" ? { allowPrivate: true } : {}),
        });
        return ok(
          `Route approved: ${route.providerId} ${route.methods.join(",")} ${route.origin}${route.pathPrefix}`,
          { route },
        );
      }
      if (sub === "remove") {
        requireRoot("route remove", allowNonRoot);
        const removed = removeVaultAdminRoutes(paths, {
          ...(flags.provider ? { providerId: flags.provider } : {}),
          ...(flags.origin ? { origin: flags.origin } : {}),
          ...(flags.path ? { pathPrefix: flags.path } : {}),
        });
        return ok(`Removed ${removed} route${removed === 1 ? "" : "s"}.`, { removed });
      }
      return fail("Usage: oppi-vault-admin route <add|remove|list> [flags]");
    }

    if (command === "approver") {
      const sub = positional[1];
      if (sub === "list") {
        const state = listVaultApprovers(paths);
        if (state.status === "untrusted") {
          return fail(
            `Approvers file is untrusted or corrupt (${state.error}); approvals fail closed.`,
          );
        }
        const human =
          state.approvers.length === 0
            ? "No enrolled vault approvers."
            : state.approvers
                .map(
                  (approver) =>
                    `${approver.id}  ${approver.label}  enrolled ${new Date(approver.enrolledAt).toISOString()}`,
                )
                .join("\n");
        return ok(human, { approvers: state.approvers });
      }
      if (sub === "add") {
        requireRoot("approver add", allowNonRoot);
        const code = positional[2] ?? "";
        if (!code) {
          return fail("Usage: oppi-vault-admin approver add <code>");
        }
        const approver = addVaultApprover(paths, code);
        return ok(`Approver enrolled: ${approver.id} (${approver.label})`, { approver });
      }
      if (sub === "remove") {
        requireRoot("approver remove", allowNonRoot);
        const id = positional[2] ?? "";
        if (!id) {
          return fail("Usage: oppi-vault-admin approver remove <id>");
        }
        const result = removeVaultApprover(paths, id);
        const suffix = result.remainingCount === 0 ? " approvals off" : "";
        return ok(
          `Removed approver ${result.removed.id} (${result.removed.label}).${suffix}`,
          result,
        );
      }
      return fail("Usage: oppi-vault-admin approver <add <code>|list|remove <id>>");
    }

    if (command === "disable") {
      requireRoot("disable", allowNonRoot);
      const restore = flags["restore-credentials"] === "true";
      const configTrusted = paths.mode === "test" || vaultConfigFileTrusted(paths);
      if (restore && !configTrusted) {
        return fail("Installed vault config is missing or not root-owned.");
      }
      const config = configTrusted ? readVaultInstalledConfig(paths) : undefined;
      if (restore && !config?.ownerHome) {
        return fail("Vault config has no owner home; cannot restore credentials to auth.json.");
      }
      const authPath = config?.ownerHome ? join(config.ownerHome, ".pi", "agent", "auth.json") : "";
      const removePlist =
        options.removePlist ??
        (() => {
          if (paths.mode === "production") rmSync(VAULT_PLIST_PATH, { force: true });
        });
      const forgetPackageReceipt =
        options.forgetPackageReceipt ??
        (() => {
          if (paths.mode === "production") forgetVaultPackageReceipt();
        });
      const removeRoleAccount =
        options.removeRoleAccount ??
        (() => {
          if (paths.mode !== "production") return {};
          return cleanupVaultRoleAccounts();
        });
      const result = await disableVault({
        paths,
        authPath,
        restoreCredentials: restore,
        stopBroker:
          options.stopBroker ??
          (async () => {
            if (paths.mode !== "production") return;
            await stopVaultDaemonAndWait();
          }),
        cleanupDaemon: () => {
          removePlist();
          forgetPackageReceipt();
        },
        cleanupAccounts: () => {
          try {
            return removeRoleAccount() ?? {};
          } catch {
            return { leftoverRoleUser: ROLE_USER };
          }
        },
      });
      const summary =
        result.restoredProviders.length > 0
          ? `Vault disabled. Restored credentials to auth.json: ${result.restoredProviders.join(", ")}`
          : "Vault disabled. Sign in again to each provider.";
      const removeCommand = result.leftoverRoleUser
        ? removeRoleUserCommand(result.leftoverRoleUser)
        : undefined;
      const human = result.leftoverRoleUser
        ? `${summary}\nHidden role user ${result.leftoverRoleUser} was left (harmless; reused by a later enable). Remove it from a Terminal with permission: ${removeCommand}`
        : summary;
      return ok(human, {
        vault: {
          ...result,
          ...(removeCommand ? { removeRoleUserCommand: removeCommand } : {}),
        },
      });
    }

    return fail(
      "Usage: oppi-vault-admin <route <add|remove|list> | approver <add <code>|list|remove <id>> | disable [--restore-credentials]>",
    );
  } catch (error) {
    return fail(error instanceof Error ? error.message : String(error));
  }
}

function isMainModule(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(entry);
  } catch {
    return false;
  }
}

if (isMainModule()) {
  runVaultAdminCli(process.argv.slice(2))
    .then((result) => {
      if (result.stdout) process.stdout.write(result.stdout);
      if (result.stderr) process.stderr.write(result.stderr);
      process.exit(result.exitCode);
    })
    .catch((error: unknown) => {
      process.stderr.write(`Error: ${error instanceof Error ? error.message : String(error)}\n`);
      process.exit(1);
    });
}
