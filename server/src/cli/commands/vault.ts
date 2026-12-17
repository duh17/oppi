import * as c from "../../ansi.js";
import type { VaultStatus } from "../../types/vault.js";
import { listVaultAdminRoutes, listVaultApprovers } from "../../vault/admin.js";
import { vaultAdminCommand, vaultInstallCommand } from "../../vault/admin-command.js";
import { productionVaultPaths } from "../../vault/paths.js";
import {
  CREDENTIAL_VAULT_FLAG_OFF_MESSAGE,
  credentialVaultServerEnabled,
} from "../../vault/feature.js";
import { createLocalApiCommandContext } from "../command-support.js";
import type { LocalApiConnection } from "../local-api-client.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
} from "../output.js";
import { apiStatus } from "../resources.js";

const MODE_LABEL: Record<VaultStatus["mode"], string> = {
  standard: "Standard (auth.json)",
  vault: "Vault",
};

/** "3 since the vault started", or "25 since the vault started, latest 20 shown". */
function changeCountText(total: number, shown: number): string {
  const since = `${total} since the vault started`;
  return total > shown ? `${since}, latest ${shown} shown` : since;
}

function renderVaultStatus(status: VaultStatus): void {
  writeHumanLine(`  ${c.bold("Credential vault")}  ${MODE_LABEL[status.mode]}`);
  if (!status.available && status.error) {
    writeHumanLine(`  ${c.red(status.error)}`);
    writeHumanLine("");
    return;
  }
  if (status.rekeyRecommended) {
    writeHumanLine(
      `  ${c.yellow("Action recommended:")} Replace migrated API keys at their providers and sign in again to migrated OAuth providers.`,
    );
  }
  writeHumanLine("");
  for (const provider of status.providers) {
    writeHumanLine(
      `  ${provider.providerId.padEnd(28)} ${provider.state}${provider.detail ? c.dim(` · ${provider.detail}`) : ""}`,
    );
  }
  if (status.routes.length > 0) {
    writeHumanLine("");
    writeHumanLine(`  ${c.bold("Approved routes")}`);
    for (const route of status.routes) {
      writeHumanLine(
        `  ${route.providerId} ${route.methods.join(",")} ${route.origin}${route.pathPrefix} ${c.dim(`· ${route.channel} · ${route.reason}`)}`,
      );
    }
  }
  if (status.waitingRoutes.length > 0) {
    writeHumanLine("");
    writeHumanLine(`  ${c.bold("Waiting for approval")}`);
    for (const waiting of status.waitingRoutes) {
      const method = waiting.method ? ` ${waiting.method}` : "";
      writeHumanLine(
        `  ${waiting.providerId ?? "unknown"}${method} ${waiting.origin}${waiting.path ?? ""}`,
      );
      writeHumanLine(`    ${c.dim(waiting.approvalCommand)}`);
    }
  }
  if (status.recentChanges && status.recentChanges.length > 0) {
    writeHumanLine("");
    writeHumanLine(
      `  ${c.bold("Recent credential changes")}${c.dim(` · ${changeCountText(status.changeCount ?? status.recentChanges.length, status.recentChanges.length)}`)}`,
    );
    for (const change of status.recentChanges) {
      writeHumanLine(
        `  ${new Date(change.at).toLocaleString()}  ${change.type === "put" ? "stored" : "removed"} ${change.providerId}`,
      );
    }
  }
  writeHumanLine("");
}

function cliFailure(message: string, json: boolean, status?: number): void {
  if (json) {
    writeJsonEnvelope({
      ok: false,
      error: { message, ...(status !== undefined ? { status } : {}) },
    });
  } else {
    writeHumanLine(c.red(`  Error: ${message}`));
  }
  captureHumanCliOutput(() => writeHumanLine(c.red(`  Error: ${message}`)));
  setCapturedCliExitCode(1);
}

function refuseOwnerWritableMutation(command: string, json: boolean): void {
  cliFailure(
    `Refusing to run privileged vault mutations from an owner-writable oppi install. Run the root-owned command instead:\n  ${command}`,
    json,
  );
}

async function runStatus(
  call: <T>(path: string, options?: { method?: string }) => Promise<T>,
  json: boolean,
): Promise<void> {
  try {
    const status = await call<VaultStatus>("/vault/status");
    if (json) {
      writeJsonEnvelope({ ok: true, data: { vault: status } });
      captureHumanCliOutput(() => renderVaultStatus(status));
    } else {
      renderVaultStatus(status);
    }
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    const status = apiStatus(error);
    if (json) {
      writeJsonEnvelope({
        ok: false,
        error: { message, ...(status ? { status } : {}) },
      });
      setCapturedCliExitCode(1);
      return;
    }
    writeHumanLine(c.red(`  Error: ${message}`));
    setCapturedCliExitCode(1);
  }
}

function runEnable(flags: Record<string, string>, json: boolean): void {
  const pkg = flags.package ?? "/path/to/OppiVault.pkg";
  refuseOwnerWritableMutation(vaultInstallCommand(pkg), json);
}

function runDisable(flags: Record<string, string>, json: boolean): void {
  const args = ["disable"];
  if (flags["restore-credentials"] === "true") args.push("--restore-credentials");
  refuseOwnerWritableMutation(vaultAdminCommand(args), json);
}

function runRoute(
  subcommand: string | undefined,
  flags: Record<string, string>,
  json: boolean,
): void {
  const paths = productionVaultPaths();
  try {
    if (subcommand === "list") {
      const routes = listVaultAdminRoutes(paths);
      if (json) writeJsonEnvelope({ ok: true, data: { routes } });
      else if (routes.length === 0) writeHumanLine("  No admin-approved vault routes.");
      else {
        for (const route of routes) {
          writeHumanLine(
            `  ${route.providerId} ${route.methods.join(",")} ${route.origin}${route.pathPrefix} ${c.dim(`· ${route.reason}`)}`,
          );
        }
      }
      return;
    }
    if (subcommand === "add") {
      const args = ["route", "add"];
      if (flags.provider) args.push("--provider", flags.provider);
      if (flags.origin) args.push("--origin", flags.origin);
      if (flags.path) args.push("--path", flags.path);
      if (flags.methods) args.push("--methods", flags.methods);
      if (flags["credential-header"]) {
        args.push("--credential-header", flags["credential-header"]);
      }
      if (flags.reason) args.push("--reason", flags.reason);
      if (flags["allow-private"] === "true") args.push("--allow-private");
      refuseOwnerWritableMutation(vaultAdminCommand(args), json);
      return;
    }
    if (subcommand === "remove") {
      const args = ["route", "remove"];
      if (flags.provider) args.push("--provider", flags.provider);
      if (flags.origin) args.push("--origin", flags.origin);
      if (flags.path) args.push("--path", flags.path);
      refuseOwnerWritableMutation(vaultAdminCommand(args), json);
      return;
    }
    cliFailure("Usage: oppi vault route <add|remove|list> [flags]", json);
  } catch (error) {
    cliFailure(error instanceof Error ? error.message : String(error), json);
  }
}

function runApprover(subcommand: string | undefined, arg: string | undefined, json: boolean): void {
  const paths = productionVaultPaths();
  try {
    if (subcommand === "list") {
      const state = listVaultApprovers(paths);
      if (state.status === "untrusted") {
        cliFailure(
          `Approvers file is untrusted or corrupt (${state.error}); approvals fail closed.`,
          json,
        );
        return;
      }
      if (json) writeJsonEnvelope({ ok: true, data: { approvers: state.approvers } });
      else if (state.approvers.length === 0) writeHumanLine("  No enrolled vault approvers.");
      else {
        for (const approver of state.approvers) {
          writeHumanLine(`  ${approver.id}  ${approver.label}`);
        }
      }
      return;
    }
    if (subcommand === "add") {
      const args = ["approver", "add", arg ?? "<code>"];
      refuseOwnerWritableMutation(vaultAdminCommand(args), json);
      return;
    }
    if (subcommand === "remove") {
      const args = ["approver", "remove", arg ?? "<id>"];
      refuseOwnerWritableMutation(vaultAdminCommand(args), json);
      return;
    }
    cliFailure("Usage: oppi vault approver <add <code>|list|remove <id>>", json);
  } catch (error) {
    cliFailure(error instanceof Error ? error.message : String(error), json);
  }
}

export async function cmdVault(
  connection: LocalApiConnection,
  action: string | undefined,
  positional: string[],
  flags: Record<string, string>,
  signal?: AbortSignal,
): Promise<void> {
  const json = flags.json === "true";
  if (!credentialVaultServerEnabled(connection.getConfig())) {
    cliFailure(CREDENTIAL_VAULT_FLAG_OFF_MESSAGE, json);
    return;
  }
  const { call } = createLocalApiCommandContext(connection, json, signal);
  switch (action) {
    case "status":
    case undefined:
      await runStatus((path, options) => call(path, options), json);
      return;
    case "enable":
      runEnable(flags, json);
      return;
    case "disable":
      runDisable(flags, json);
      return;
    case "route":
      runRoute(positional[0], flags, json);
      return;
    case "approver":
      runApprover(positional[0], positional[1], json);
      return;
    default:
      cliFailure(
        `Unknown vault action: ${action}. Use status, enable, disable, route, or approver.`,
        json,
      );
  }
}
