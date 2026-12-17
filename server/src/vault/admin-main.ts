#!/usr/bin/env bun
import { execFileSync } from "node:child_process";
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
} from "./admin.js";
import { vaultAdminCommand } from "./admin-command.js";
import {
  productionVaultPaths,
  readVaultInstalledConfig,
  vaultConfigFileTrusted,
  vaultMarkerPresent,
  type VaultPaths,
} from "./paths.js";

export interface VaultAdminCliResult {
  exitCode: number;
  stdout: string;
  stderr: string;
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
    stopBroker?: () => void;
    removePlist?: () => void;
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
      if (!vaultMarkerPresent(paths)) {
        return fail("The credential vault is not installed.");
      }
      const restore = flags["restore-credentials"] === "true";
      if (paths.mode === "production" && !vaultConfigFileTrusted(paths)) {
        return fail("Installed vault config is missing or not root-owned.");
      }
      const config = readVaultInstalledConfig(paths);
      if (restore && !config?.ownerHome) {
        return fail("Vault config has no owner home; cannot restore credentials to auth.json.");
      }
      const authPath = config?.ownerHome ? join(config.ownerHome, ".pi", "agent", "auth.json") : "";
      const result = await disableVault({
        paths,
        authPath,
        restoreCredentials: restore,
        stopBroker:
          options.stopBroker ??
          (() => {
            try {
              execFileSync("/bin/launchctl", ["bootout", "system/com.oppi.vault"], {
                stdio: "ignore",
                timeout: 10_000,
              });
            } catch {
              /* daemon was not loaded */
            }
          }),
      });
      if (options.removePlist) {
        options.removePlist();
      } else if (paths.mode === "production") {
        rmSync("/Library/LaunchDaemons/com.oppi.vault.plist", { force: true });
      }
      return ok(
        result.restoredProviders.length > 0
          ? `Vault disabled. Restored credentials to auth.json: ${result.restoredProviders.join(", ")}`
          : "Vault disabled. Sign in again to each provider.",
        { vault: result },
      );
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
