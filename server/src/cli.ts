#!/usr/bin/env node
/* eslint-disable local/structured-log-format */
/**
 * oppi CLI
 *
 * Command definitions and user-facing usage live in server/src/cli/help.ts.
 */

import * as c from "./ansi.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { renderTerminal as renderQR } from "./qr.js";
import { isLoopbackHostname } from "./request-trust.js";
import { listenerHostLabel } from "./network-listeners.js";
import { existsSync, statSync } from "node:fs";
import { createInterface } from "node:readline";
import { basename, dirname, join, resolve } from "node:path";
import { printServeListeners, getTailscaleIp } from "./cli/status.js";
import type { Storage } from "./storage.js";
import { guardPluginCrashes, printAutoDisabledPluginNotices } from "./cli/plugin-crash-guard.js";
import { MAX_PAIRING_TOKEN_TTL_MS } from "./storage/auth-store.js";
import { SHORT_INVITE_MAX_TTL_MS } from "./device-pairing.js";
import type { Server } from "./server.js";
import type { StateMirror } from "./state-store/state-mirror.js";
import {
  applyHostEnv,
  prependPathEntry,
  resolveExecutableOnPath,
  resolveHostEnv,
} from "./host-env.js";
import { ensureIdentityMaterial, identityConfigForDataDir } from "./security.js";
import { isTailnetAddress, readTailnetNames, tailnetHttpsCerts } from "./tailnet-names.js";
import {
  prepareTlsForServer,
  readCertificateExpiryMs,
  readCertificateFingerprint,
  resolveTlsConfig,
  TailscaleRemoteUnavailableError,
  validateTailscaleMaterial,
} from "./tls.js";
import type { ServerConfig } from "./types.js";
import {
  generateInvite,
  pairingHostSteps,
  resolveInviteHost,
  TAILSCALE_CERTIFICATE_STEPS,
  type GeneratedInvite,
} from "./invite.js";
import {
  clearPairCode,
  cmdPairCode,
  pairCodeRequest,
  type PairCodeFlags,
} from "./cli/commands/pair-code.js";
import { activePushRelays, releasePushPermissions } from "./push/push-sender.js";
import { parsePublicUrl } from "./proxy-config.js";
import { getPackageInfo } from "./version.js";
import { stabilizePiPackageDir } from "./pi-package-dir.js";
import { startServerLogRotation } from "./server-log-rotation.js";
import { requestServerStop } from "./server-stop-marker.js";
import {
  getServiceStatus,
  installService,
  readInstalledPlist,
  restartService,
  stopService,
  uninstallService,
} from "./launchd.js";
import * as systemd from "./systemd.js";
import { doctorServiceManager, inspectService } from "./cli/doctor-service.js";
import { CliUsageError, parseCliArgs, RUNNER_COMMANDS } from "./cli/args.js";
import { applyFirstRunTlsMode, applyTlsChoice, tlsUndecided } from "./cli/first-run-tls.js";
import { hasPendingPairingInvite } from "./cli/pairing-invite.js";
import {
  createCliConfigStorage,
  createCliConnectionConfig,
  type CliConfigStorage,
  type CliConnectionConfig,
} from "./cli/connection-config.js";
import {
  helpPathFor,
  isNestedHelpRequest,
  rejectUnsupportedFlags,
  resolveHelpTopic,
  usageExitCodeForArgs,
  writeCliHelpOutput,
} from "./cli/help.js";
import { localApiRequest } from "./cli/local-api-client.js";
import { isNpmVersionNewer } from "./cli/npm-version.js";
import { resolveInstallKind } from "./install-kind.js";
import {
  fetchLatestPublishedVersion,
  installGlobalPackage,
  serveUpdatedProcess,
} from "./server-update.js";
import type { ServerRestartMode } from "./types/server-update.js";
import { parseDurationMs } from "./cli/commands/wait.js";
import { setCapturedCliExitCode, writeHumanLine, writeJsonEnvelope } from "./cli/output.js";

// Startup cost is dominated by module loading, so the server, storage, and model-provider
// graphs (~1,800 modules between them) and the runner commands are imported inside the
// commands that need them. `oppi --version`, `help`, and the other light commands never load them.

const cliLog = createLogger({ base: { component: "cli" } });

function shortHostLabel(host: string): string {
  // Keep IPs as-is, trim FQDNs to first label.
  if (/^\d{1,3}(\.\d{1,3}){3}$/.test(host)) return host;
  return host.split(".")[0] || host;
}

/**
 * Apply the configured host environment, then keep the npm bin directory that
 * supplied this `oppi` executable first for managed host-session tools. `serve`,
 * `pair`, and `init` all resolve `tailscale` through this same PATH, so they
 * reach the same first-run TLS decision.
 */
function applyManagedHostEnv(config: ServerConfig): void {
  applyHostEnv(config);
  const invokedCli = process.argv[1];
  if (invokedCli && basename(invokedCli) === "oppi") {
    process.env.PATH = prependPathEntry(process.env.PATH, dirname(invokedCli));
  }
}

// ─── Commands ───

async function cmdServe(
  storage: Storage,
  pairHost?: string,
  stateMirror?: StateMirror,
): Promise<void> {
  const { Server: ServerClass } = await import("./server.js");
  // An owner token only means first-run setup ran; "paired" needs an enrolled device.
  const hasOwnerToken = storage.hasOwnerToken();
  const wasPaired = storage.isPaired();

  applyManagedHostEnv(storage.getConfig());
  // Before any session renders a prompt: Pi names its own package directory in the prompt it
  // builds (its docs section, codemode's), and a versioned build path changes at each restart.
  stabilizePiPackageDir();

  // Auto-init: generate owner token + identity keys if this is a fresh install.
  // A true first run chooses TLS; later starts only upgrade the self-signed mode
  // its first run chose, while no device is paired. A user-set mode stays, and
  // paired devices are never moved to another address.
  // Store the mode before new Server: Server.start validates TLS first.
  const choice = applyTlsChoice(storage, pairHost, (line) => console.log(line));
  if (choice) {
    console.log(
      c.green(`  ✓ ${choice.firstRun ? "First run — " : ""}TLS mode set to ${choice.mode}`),
    );
  }
  if (!hasOwnerToken) {
    storage.rotateToken();
    console.log(c.green("  ✓ First run — owner token generated"));
  }
  ensureIdentityMaterial(identityConfigForDataDir(storage.getDataDir()));

  const config = storage.getConfig();

  let shuttingDown = false;

  async function stopServing(target: Server, reason?: string): Promise<void> {
    if (shuttingDown) {
      return;
    }
    shuttingDown = true;

    if (reason) {
      console.log(`\n${reason}`);
    }

    await target.stop().catch((err: unknown) => {
      console.error(c.red("Shutdown error:"), safeErrorMessage(err));
    });
    // After the server stopped writing: the last sync takes what it wrote at shutdown.
    await stateMirror?.stop().catch((err: unknown) => {
      console.error(c.red("State store sync failed:"), safeErrorMessage(err));
    });
  }

  // Stop, then re-exec this process. A failed exec brings up a fresh Server instead.
  const restartProcess = (mode: ServerRestartMode, restartNeededVersion?: string): void => {
    void serveUpdatedProcess(
      mode,
      () => stopServing(server),
      async () => {
        // stop() is terminal for a Server; replace it rather than calling start twice.
        server = new ServerClass(storage, {
          onRestartAfterUpdate,
          onDrainedRestart,
          ...(restartNeededVersion ? { restartNeededVersion } : {}),
        });
        await server.start();
        stateMirror?.start();
        shuttingDown = false;
      },
    ).catch((err: unknown) => {
      console.error(c.red("Restart recovery failed:"), safeErrorMessage(err));
      process.exit(1);
    });
  };
  const onRestartAfterUpdate = (mode: ServerRestartMode, targetVersion: string): void => {
    console.log("");
    console.log(
      mode === "manual"
        ? c.yellow("  Installed. Restart this Oppi server to use the new version.")
        : c.dim("  Restarting with the updated Oppi server..."),
    );
    restartProcess(mode, targetVersion);
  };
  const onDrainedRestart = (mode: ServerRestartMode): void => {
    console.log("");
    console.log(c.dim("  Running turns finished; restarting the Oppi server..."));
    restartProcess(mode);
  };
  let server = new ServerClass(storage, { onRestartAfterUpdate, onDrainedRestart });

  async function shutdown(code: number, reason?: string): Promise<void> {
    await stopServing(server, reason);
    process.exit(code);
  }

  process.on("SIGINT", () => {
    // Ctrl-C in a foreground `oppi serve` is an explicit stop: it ends away phones' cards.
    requestServerStop(storage.getDataDir());
    void shutdown(0, "\nShutting down...");
  });

  process.on("SIGTERM", () => {
    void shutdown(0);
  });

  // Names an owner plugin that crashed the server, and keeps it out of the next start.
  guardPluginCrashes(storage, () => void shutdown(1));

  process.on("unhandledRejection", (reason) => {
    // A stray rejection (e.g. a plugin timer) must not take the server down.
    // Uncaught synchronous exceptions still shut down above.
    console.error(c.red("Unhandled rejection:"), safeErrorMessage(reason));
    cliLog.error("server.unhandled_rejection", { error: safeErrorMessage(reason) });
  });

  // The log is this process's stdout and stderr under launchd, so it outlives in-process restarts.
  startServerLogRotation(storage.getDataDir());
  await server.start();
  printAutoDisabledPluginNotices(await server.getAutoDisabledPlugins());
  stateMirror?.start();

  await printServeListeners(server, config);
  console.log(`  Data:      ${c.dim(storage.getDataDir())}`);
  console.log("");

  if (wasPaired) {
    console.log(c.green("  ✓ Paired"));
    console.log("");
    console.log(c.green("  Waiting for connections..."));
    console.log(c.dim("  Press Ctrl+C to stop"));
    console.log(c.dim("  Run 'oppi pair' to re-pair or add devices."));
    console.log("");
  } else {
    // No device has enrolled yet (first run, or an earlier invite expired unused).
    // Invites have one slot, so a start must not replace one that is still pending (a
    // `oppi pair --ttl 14d` hand-off, or a QR someone is about to scan), and a service
    // restart must not write a usable invite into its log. Only a terminal gets a new one.
    const latest = storage.getConfig();
    const invitePending = hasPendingPairingInvite(latest);
    console.log("");
    if (!process.stdout.isTTY) {
      console.log(c.yellow("  No device is paired yet."));
      console.log(c.dim("  Run 'oppi pair' in a terminal for a pairing code."));
    } else if (invitePending) {
      const expires =
        latest.pairingTokenExpiresAt === undefined
          ? "no expiry recorded"
          : `expires ${new Date(latest.pairingTokenExpiresAt).toLocaleString()}`;
      console.log(c.yellow(`  A pairing invite is still pending (${expires}).`));
      console.log(c.dim("  Run 'oppi pair' for a new code; it replaces the pending one."));
    } else {
      const shown = showPairingQR(storage, undefined, pairHost);
      if (shown) {
        console.log(c.green("  Server is running. Keep this terminal open while you pair."));
        console.log(c.dim("  Code expired? Run 'oppi pair' in another terminal for a new one."));
      } else {
        // The error above already names the exact next steps; do not promise a QR.
        console.log(
          c.dim("  The server is running. Follow the steps above, then run 'oppi pair'."),
        );
      }
      console.log(c.dim("  Ctrl+C stops this server, including for the device you just paired."));
      console.log(c.dim("  To keep it running in the background, run 'oppi server install'."));
    }
    console.log("");
  }
}

function inviteHasHttpTransport(invite: GeneratedInvite): boolean {
  return invite.host.length > 0;
}

function generatePairInvite(
  storage: CliConfigStorage,
  hostOverride?: string,
  requestedName?: string,
  pairingTokenTtlMs?: number,
  checkOnly = false,
): GeneratedInvite {
  return generateInvite(
    storage,
    (override, tailnet) => resolveInviteHost(storage.getConfig(), override, tailnet),
    shortHostLabel,
    {
      hostOverride,
      requestedName,
      pairingTokenTtlMs,
      // A rehearsal signs over a throwaway token so nothing is issued or stored.
      ...(checkOnly ? { pairingToken: { token: "check", expiresAt: Date.now() + 60_000 } } : {}),
    },
  );
}

function parsePairTtlMs(value: string | undefined): number | undefined {
  if (value === undefined) return undefined;
  const range = `--ttl must be a duration from 1s to 30d, like 90s, 15m, or 14d (got "${value}")`;
  let ttlMs: number;
  try {
    ttlMs = parseDurationMs(value);
  } catch {
    throw new Error(range);
  }
  if (ttlMs < 1_000 || ttlMs > MAX_PAIRING_TOKEN_TTL_MS) throw new Error(range);
  return ttlMs;
}

/**
 * Show the pairing QR code + deep link. Reusable by both `pair` and `serve`.
 * Returns true if QR was shown, false if host detection failed.
 */
function showPairingQR(
  storage: CliConfigStorage,
  requestedName?: string,
  hostOverride?: string,
  pairingTokenTtlMs?: number,
): boolean {
  let invite;
  try {
    invite = generatePairInvite(storage, hostOverride, requestedName, pairingTokenTtlMs);
  } catch (err: unknown) {
    const message = err instanceof Error ? err.message : String(err);
    console.log(c.red(`  Error: ${message}`));
    console.log("");
    return false;
  }

  if (inviteHasHttpTransport(invite)) {
    if (storage.getConfig().publicUrl) {
      console.log(c.dim(`  (public origin: ${invite.scheme}://${invite.host}:${invite.port})`));
    } else if (hostOverride?.trim()) {
      console.log(c.dim(`  (using host override: ${invite.host})`));
    } else {
      console.log(c.dim(`  (auto-detected host: ${invite.host})`));
    }

    console.log(`  📱 Pair with ${c.bold(shortHostLabel(invite.host))}`);
    console.log(
      c.dim(`  Transport: ${invite.scheme.toUpperCase()} (${invite.host}:${invite.port})`),
    );
    if (invite.tlsCertFingerprint) {
      console.log(c.dim(`  Cert pin:  ${invite.tlsCertFingerprint}`));
    }
  }
  console.log("");
  console.log("  Scan this QR code in Oppi:");
  console.log("");

  // Render the same signed deep link that we print below so scan + share paths match.
  const qr = renderQR(invite.inviteURL);
  console.log(
    qr
      .split("\n")
      .map((line) => "     " + line)
      .join("\n"),
  );

  console.log("");
  console.log("  Or share this link:");
  console.log(`  ${c.cyan(invite.inviteURL)}`);
  console.log(c.dim(`  Single use. Expires ${new Date(invite.expiresAt).toLocaleString()}.`));
  if (storage.isPaired() && (pairingTokenTtlMs ?? 90_000) > SHORT_INVITE_MAX_TTL_MS) {
    console.log(
      c.yellow("  A paired device must approve the new device within 2 minutes of it scanning."),
    );
  }
  console.log("");

  return true;
}

async function cmdPair(
  storage: CliConfigStorage,
  requestedName: string | undefined,
  hostOverride?: string,
  jsonOutput = false,
  ttl?: string,
  codeFlags: PairCodeFlags = {},
): Promise<void> {
  applyManagedHostEnv(storage.getConfig());

  let ttlMs: number | undefined;
  try {
    ttlMs = parsePairTtlMs(ttl);
  } catch (err: unknown) {
    const message = err instanceof Error ? err.message : String(err);
    process.stderr.write(`Error: ${message}\n`);
    process.exit(1);
  }

  const codeRequest = pairCodeRequest(codeFlags);
  if (codeRequest?.revoke) {
    clearPairCode(storage, jsonOutput);
    return;
  }
  const checkOnly = codeFlags.check === "true";
  if (checkOnly && codeRequest) {
    process.stderr.write(
      "Error: --check checks whether an invite can be minted; it does not combine with --code\n",
    );
    process.exit(1);
  }

  // Pairing before the first serve decides TLS now, so the invite scheme and
  // host match the listener that serve starts later.
  if (!storage.hasOwnerToken()) {
    const log = jsonOutput
      ? (line: string) => process.stderr.write(`${line}\n`)
      : (line: string) => console.log(line);
    const mode = applyFirstRunTlsMode(storage, hostOverride, log);
    if (mode) {
      log(c.green(`  ✓ First run — TLS mode set to ${mode}`));
    }
  }

  if (codeRequest) {
    cmdPairCode(storage, codeRequest, {
      requestedName,
      hostOverride,
      jsonOutput,
      ttlMs,
      shortHostLabel,
    });
    return;
  }

  if (checkOnly) {
    try {
      generatePairInvite(storage, hostOverride, requestedName, ttlMs, true);
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      process.stderr.write(`Error: ${message}\n`);
      process.exit(1);
    }
    return;
  }

  if (jsonOutput) {
    try {
      const invite = generatePairInvite(storage, hostOverride, requestedName, ttlMs);
      process.stdout.write(JSON.stringify(invite, null, 2) + "\n");
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      process.stderr.write(`Error: ${message}\n`);
      process.exit(1);
    }
    return;
  }

  if (!showPairingQR(storage, requestedName, hostOverride, ttlMs)) {
    process.exit(1);
  }
}

/**
 * A bind that serves the tailnet: the default listeners (loopback plus this
 * machine's Tailscale addresses), a wildcard, or a Tailscale address. A
 * loopback or LAN-only bind does not serve a `*.ts.net` name.
 */
function hostServesTailnet(host: string | undefined): boolean {
  if (host === undefined) return true;
  const value = host.trim().toLowerCase();
  return value === "0.0.0.0" || value === "::" || value === "[::]" || isTailnetAddress(value);
}

async function cmdDoctor(storage: CliConnectionConfig): Promise<void> {
  type CheckLevel = "pass" | "warn" | "fail";
  type Check = { level: CheckLevel; message: string };
  const checks: Check[] = [];

  const config = storage.getConfig();
  const host = listenerHostLabel(config);
  const loopback = config.host !== undefined && isLoopbackHostname(config.host);

  if (!loopback && !config.token) {
    checks.push({
      level: "fail",
      message: `non-loopback bind (${host}) without token configured`,
    });
  } else if (config.token) {
    checks.push({ level: "pass", message: "auth token configured" });
  } else {
    checks.push({ level: "warn", message: "no token configured (loopback-only bind)" });
  }

  try {
    const mode = statSync(storage.getConfigPath()).mode & 0o777;
    if ((mode & 0o077) !== 0) {
      checks.push({
        level: "warn",
        message: `config file permissions are ${mode.toString(8)} (recommend 600)`,
      });
    } else {
      checks.push({ level: "pass", message: "config file permissions are private" });
    }
  } catch {
    checks.push({ level: "warn", message: "could not inspect config file permissions" });
  }

  try {
    const mode = statSync(storage.getDataDir()).mode & 0o777;
    if ((mode & 0o077) !== 0) {
      checks.push({
        level: "warn",
        message: `data dir permissions are ${mode.toString(8)} (recommend 700)`,
      });
    } else {
      checks.push({ level: "pass", message: "data dir permissions are private" });
    }
  } catch {
    checks.push({ level: "warn", message: "could not inspect data directory permissions" });
  }

  const runtimeEnv = resolveHostEnv(config);
  const runtimePath = runtimeEnv.env.PATH || "";
  const runtimePathEntries = runtimePath.split(":").filter(Boolean).length;
  checks.push({
    level: runtimePathEntries > 0 ? "pass" : "warn",
    message:
      runtimePathEntries > 0
        ? `runtime PATH has ${runtimePathEntries} configured entries`
        : "runtime PATH is empty (configure runtimePathEntries in config)",
  });

  // The `pi` CLI is optional: the server embeds the Pi SDK and only reads the installed CLI's version.
  const piPath = resolveExecutableOnPath("pi", runtimePath);
  if (piPath) {
    checks.push({ level: "pass", message: `pi executable found (${piPath})` });
  }

  // The service `oppi server install` manages here (LaunchAgent or systemd user service).
  const service = inspectService(doctorServiceManager(process.platform));
  const serviceInstalled = service?.installed === true;

  try {
    const { listAuthenticatedModelProviders } = await import("./cli/model-providers.js");
    const providers = await listAuthenticatedModelProviders(config, serviceInstalled);
    const unchecked = "extension-registered providers are not checked";
    if (providers.length > 0) {
      checks.push({
        level: "pass",
        message: serviceInstalled
          ? `model providers the background service can use: ${providers.join(", ")}`
          : `model providers with credentials: ${providers.join(", ")}`,
      });
    } else if (serviceInstalled) {
      checks.push({
        level: "warn",
        message: `the background service sees no built-in model provider credentials (${unchecked}). Environment variables from your shell do not reach the service. Connect a provider in the Oppi app (server menu \u2192 Model Providers).`,
      });
    } else {
      checks.push({
        level: "warn",
        message: `no built-in model provider credentials found (${unchecked}). Connect one in the Oppi app (server menu \u2192 Model Providers), or set a provider API key such as ANTHROPIC_API_KEY in the environment of a foreground \`oppi serve\`.`,
      });
    }
  } catch (err: unknown) {
    checks.push({
      level: "warn",
      message: `could not check model providers (${safeErrorMessage(err)})`,
    });
  }

  if (config.publicUrl) {
    const parsed = parsePublicUrl(config.publicUrl);
    if (!parsed.ok) {
      checks.push({ level: "fail", message: `publicUrl is invalid (${parsed.error})` });
    } else {
      checks.push({
        level: "pass",
        message: `public origin ${parsed.value.href} (phone); listener ${host}:${config.port}`,
      });
      if (config.tls?.mode === "disabled" && !(config.proxy?.trustedPeers?.length ?? 0)) {
        checks.push({
          level: "fail",
          message:
            "publicUrl with tls.mode=disabled requires proxy.trustedPeers for the immediate reverse proxy",
        });
      }
    }
  }
  const peers = config.proxy?.trustedPeers ?? [];
  if (peers.length > 0) {
    checks.push({
      level: "pass",
      message: `trusted proxy peers: ${peers.join(", ")}`,
    });
  }

  const tls = resolveTlsConfig(config, storage.getDataDir());
  if (!tls.enabled) {
    // A never-served host still has the new-config default (`disabled`); the
    // first serve/pair/init chooses Tailscale or self-signed, so say that
    // instead of implying an operator turned TLS off.
    const undecided = !loopback && !config.token && tlsUndecided(config);
    checks.push({
      level: loopback ? "pass" : "warn",
      message: loopback
        ? "TLS disabled (loopback-only bind)"
        : undecided
          ? "TLS not chosen yet (the first `oppi serve`, `oppi pair`, or `oppi init` picks Tailscale or self-signed)"
          : `TLS disabled while binding to ${host}`,
    });
  } else {
    checks.push({ level: "pass", message: `TLS mode configured (${tls.mode})` });

    if (tls.mode === "tailscale") {
      const tailnet = readTailnetNames();
      const tailscaleHostname = tailnet.selfDnsName ?? undefined;
      let validatedTailnetName: string | undefined;
      try {
        validatedTailnetName = validateTailscaleMaterial(tls, tailnet.suffixes, tailscaleHostname);
        checks.push({
          level: "pass",
          message: `Tailscale cert/key are locally valid for ${validatedTailnetName}`,
        });
        checks.push({
          level: "warn",
          message:
            "Tailscale certificate provenance/public chain is not checked by doctor; public trust is enforced by TLS clients",
        });
      } catch (err: unknown) {
        const message = err instanceof Error ? err.message : String(err);
        checks.push({
          level: "fail",
          message: `Tailscale TLS material is unusable (${message})`,
        });
      }

      if (tailscaleHostname) {
        checks.push({
          level: "pass",
          message: `Tailscale hostname detected (${tailscaleHostname})`,
        });
      } else if (validatedTailnetName) {
        checks.push({
          level: "warn",
          message:
            "Tailscale is not connected; locally valid certificate material still supports local operation on the configured bind address",
        });
      }
    }

    if (!tls.certPath) {
      checks.push({ level: "fail", message: "tls.certPath is not configured" });
    } else if (!existsSync(tls.certPath)) {
      checks.push({ level: "fail", message: `TLS cert missing: ${tls.certPath}` });
    } else {
      checks.push({ level: "pass", message: `TLS cert found (${tls.certPath})` });

      try {
        const expiresAt = readCertificateExpiryMs(tls.certPath);
        const msRemaining = expiresAt - Date.now();
        const daysRemaining = Math.floor(msRemaining / (24 * 60 * 60 * 1000));

        if (msRemaining <= 0) {
          checks.push({ level: "fail", message: "TLS certificate is expired" });
        } else if (daysRemaining <= 14) {
          checks.push({
            level: "warn",
            message: `TLS certificate expires in ${daysRemaining} day(s)`,
          });
        } else {
          checks.push({
            level: "pass",
            message: `TLS certificate valid for ${daysRemaining} more day(s)`,
          });
        }
      } catch (err: unknown) {
        const message = err instanceof Error ? err.message : String(err);
        checks.push({
          level: "warn",
          message: `could not read TLS certificate expiry (${message})`,
        });
      }

      try {
        const fingerprint = readCertificateFingerprint(tls.certPath);
        checks.push({ level: "pass", message: `TLS cert fingerprint ${fingerprint}` });
      } catch (err: unknown) {
        const message = err instanceof Error ? err.message : String(err);
        checks.push({ level: "warn", message: `could not read TLS cert fingerprint (${message})` });
      }
    }

    if (!tls.keyPath) {
      checks.push({ level: "fail", message: "tls.keyPath is not configured" });
    } else if (!existsSync(tls.keyPath)) {
      checks.push({ level: "fail", message: `TLS key missing: ${tls.keyPath}` });
    } else {
      checks.push({ level: "pass", message: `TLS key found (${tls.keyPath})` });
    }

    if (tls.mode === "self-signed") {
      if (!tls.caPath) {
        checks.push({
          level: "fail",
          message: "tls.caPath is not configured for self-signed mode",
        });
      } else if (!existsSync(tls.caPath)) {
        checks.push({ level: "fail", message: `TLS CA missing: ${tls.caPath}` });
      } else {
        checks.push({ level: "pass", message: `TLS CA found (${tls.caPath})` });
      }
    }
  }

  // A phone pairs with an address the app can route: a public origin, a
  // non-loopback bind, or this machine's Tailscale TLS name on a bind that
  // serves the tailnet. Without one, every `oppi pair` refuses, so doctor says
  // so and names the same fix. Paired devices keep their address; that is a
  // warning, not a failure.
  const paired = storage.isPaired();
  const publicOrigin = config.publicUrl ? parsePublicUrl(config.publicUrl) : undefined;
  const lanBind = config.host !== undefined && !isLoopbackHostname(config.host);
  if (lanBind) {
    checks.push({
      level: "pass",
      message: `phones on the same network reach this server at ${host}:${config.port}`,
    });
  } else if (!publicOrigin?.ok) {
    const tailnet = readTailnetNames();
    let tailscaleHost: string | undefined;
    if (tls.mode === "tailscale" && tailnet.selfDnsName && hostServesTailnet(config.host)) {
      try {
        tailscaleHost = validateTailscaleMaterial(tls, tailnet.suffixes, tailnet.selfDnsName);
      } catch {
        // The TLS checks above already fail with the certificate's own reason.
      }
    }
    if (tailscaleHost) {
      checks.push({
        level: "pass",
        message: `phones reach this server at https://${tailscaleHost}:${config.port}`,
      });
    } else {
      let steps: string;
      if (tls.mode === "tailscale" && tailnet.selfDnsName !== null) {
        // The mode is already right: name the bind or the certificate, never the
        // config command that set it.
        steps = hostServesTailnet(config.host)
          ? "the Tailscale certificate above is unusable; fix the TLS check above"
          : `remove host or set it to 0.0.0.0, then oppi server restart; or oppi pair --host ${tailnet.selfDnsName}`;
      } else if (tls.mode === "tailscale") {
        steps = TAILSCALE_CERTIFICATE_STEPS;
      } else {
        steps = pairingHostSteps({
          tailnetUp: tailnet.selfDnsName !== null,
          tailnetHttps: tailnetHttpsCerts(tailnet) === true,
          paired,
          ...(paired ? { tailscaleIp: getTailscaleIp() } : {}),
        });
      }
      checks.push({
        level: paired ? "warn" : "fail",
        message: paired
          ? `paired devices keep their address; pairing a new device needs one step: ${steps}`
          : `no address a phone can use: ${steps}`,
      });
    }
  }

  const packageInfo = getPackageInfo();
  checks.push({
    level: "pass",
    message: `Oppi CLI: ${packageInfo.name}@${packageInfo.version}`,
  });

  checks.push(...(service?.checks ?? []));

  let criticalFailures = 0;
  for (const check of checks) {
    if (check.level === "pass") {
      console.log(`  ${c.green("✓")} ${check.message}`);
    } else if (check.level === "warn") {
      console.log(`  ${c.yellow("!")} ${check.message}`);
    } else {
      criticalFailures++;
      console.log(`  ${c.red("✗")} ${check.message}`);
    }
  }

  console.log("");
  if (criticalFailures > 0) {
    console.log(c.red(`  Doctor failed: ${criticalFailures} critical issue(s)`));
    console.log("");
    process.exit(1);
  }

  console.log(c.green("  Doctor passed (no critical issues)"));
  console.log("");
}

async function cmdToken(
  connection: CliConnectionConfig,
  action: string | undefined,
): Promise<void> {
  const mode = action || "help";

  if (mode === "rotate") {
    if (!connection.hasOwnerToken()) {
      console.log(c.red("  Error: server has no owner credentials yet."));
      console.log(c.dim("  Run 'oppi pair' first to generate owner credentials."));
      console.log("");
      process.exit(1);
    }

    try {
      await localApiRequest(connection, "/auth/rotate", { method: "POST" });
    } catch (error) {
      console.log(c.red(`  Error: could not rotate live credentials: ${safeErrorMessage(error)}`));
      console.log(c.dim("  Is the Oppi server running? Rotation now applies immediately."));
      console.log("");
      process.exit(1);
    }

    console.log(c.green("  ✓ Bearer token rotated live."));
    console.log("");
    console.log(c.yellow("  Existing clients are now unauthorized until re-paired."));
    console.log(c.dim("  Next step: run 'oppi pair' to issue a fresh invite."));
    console.log("");
    return;
  }

  console.log(c.red(`  Unknown token action: ${mode}`));
  console.log(c.dim("  Usage: oppi token rotate"));
  console.log("");
  process.exit(1);
}

async function cmdDevices(
  connection: CliConnectionConfig,
  action: string | undefined,
  id: string | undefined,
): Promise<void> {
  const mode = action || "list";

  if (mode === "list") {
    try {
      const data = await localApiRequest<{
        devices: Array<{
          id: string;
          name: string;
          scope: string;
          createdAt: number;
          lastUsedAt?: number;
          revokedAt?: number;
        }>;
      }>(connection, "/auth/devices");
      const devices = data.devices ?? [];
      console.log(c.bold(`  Devices (${devices.length})`));
      for (const device of devices) {
        const state = device.revokedAt !== undefined ? "revoked" : "active";
        const lastUsed = device.lastUsedAt ? new Date(device.lastUsedAt).toISOString() : "never";
        console.log(
          `  - ${device.id}  ${device.name}  [${state}, device-key]  lastUsed=${lastUsed}`,
        );
      }
      console.log("");
      return;
    } catch (error) {
      console.log(c.red(`  Error: could not list devices: ${safeErrorMessage(error)}`));
      console.log("");
      process.exit(1);
    }
  }

  if (mode === "revoke") {
    if (!id) {
      console.log(c.red("  Error: missing device id."));
      console.log(c.dim("  Usage: oppi devices revoke <id>"));
      console.log("");
      process.exit(1);
    }
    const path = `/auth/devices/${encodeURIComponent(id)}`;
    let revoked: { pairingCodeRevoked?: boolean };
    try {
      revoked = await localApiRequest<typeof revoked>(connection, path, { method: "DELETE" });
    } catch (error) {
      console.log(c.red(`  Error: could not revoke device ${id}: ${safeErrorMessage(error)}`));
      console.log("");
      process.exit(1);
    }
    console.log(
      c.green(`  ✓ Revoked device ${id}. Its access tokens are invalidated immediately.`),
    );
    if (revoked.pairingCodeRevoked) {
      console.log(c.green("  ✓ Also revoked the pairing code that paired it."));
    }
    console.log("");
    return;
  }

  console.log(c.red(`  Unknown devices action: ${mode}`));
  console.log(c.dim("  Usage: oppi devices list | oppi devices revoke <id>"));
  console.log("");
  process.exit(1);
}

// ─── Prompt Helper ───

function prompt(question: string, defaultValue?: string): Promise<string> {
  const rl = createInterface({ input: process.stdin, output: process.stdout });
  const suffix = defaultValue ? c.dim(` [${defaultValue}]`) : "";
  return new Promise((resolve) => {
    rl.question(`  ${question}${suffix}: `, (answer) => {
      rl.close();
      resolve(answer.trim() || defaultValue || "");
    });
  });
}

// ─── Init Command ───

async function cmdInit(flags: Record<string, string>): Promise<void> {
  console.log(c.bold("  First-time setup"));
  console.log("");

  const { homedir } = await import("node:os");
  const dataDir = flags["data-dir"] || join(homedir(), ".config", "oppi");
  const alreadyExists = existsSync(join(dataDir, "config.json"));
  const nonInteractive = flags.yes === "true" || !process.stdin.isTTY;

  if (alreadyExists && flags.force !== "true") {
    console.log(c.yellow(`  Config already exists at ${dataDir}/config.json`));
    console.log(c.dim("  Use --force to re-initialize (keeps existing data)."));
    console.log("");
    if (nonInteractive) {
      process.exit(1);
    }
    const answer = await prompt("Continue anyway? (y/N)", "n");
    if (answer.toLowerCase() !== "y") {
      console.log("");
      return;
    }
    console.log("");
  }

  let port: number;
  let maxSessionsGlobal: number;

  if (nonInteractive) {
    // Non-interactive: use flags or defaults
    port = parseInt(flags.port || "7749") || 7749;
    maxSessionsGlobal = parseInt(flags["max-sessions"] || "200") || 200;

    console.log(c.dim(`  Port:         ${port}`));
    console.log(c.dim("  Model:        Pi settings (~/.pi/agent/settings.json)"));
    console.log(c.dim(`  Max sessions: ${maxSessionsGlobal}`));
    console.log("");
  } else {
    // Interactive prompts
    const portStr = await prompt("Port", "7749");
    port = parseInt(portStr) || 7749;

    console.log("");
    console.log(c.dim("  Model defaults are read from Pi settings:"));
    console.log(c.dim("    ~/.pi/agent/settings.json"));
    console.log(c.dim("    <workspace>/.pi/settings.json"));
    console.log("");

    const maxSessionsStr = await prompt("Max concurrent sessions", "200");
    maxSessionsGlobal = parseInt(maxSessionsStr) || 200;
  }

  // Create config storage (auto-creates dirs + default config)
  const storage = createCliConfigStorage(dataDir);
  applyManagedHostEnv(storage.getConfig());

  // Apply user choices + generate owner token so `oppi serve` can bind to 0.0.0.0.
  // A true first run (no owner token) owns the TLS choice; an existing server
  // keeps whatever mode is configured, including disabled.
  storage.mutateConfig(() => ({ port, maxSessionsGlobal }));
  console.log("");
  const tlsMode = storage.hasOwnerToken()
    ? undefined
    : applyFirstRunTlsMode(storage, undefined, (line) => console.log(line));
  // Rotation revokes every device and drops their push registrations, so release those
  // relay permissions too, as `POST /auth/rotate` does.
  const pushRelays = activePushRelays(storage.getConfig());
  const pushRegistrations = pushRelays ? (storage.getConfig().pushRegistrations ?? []) : [];
  storage.rotateToken();

  console.log(c.green("  ✓ Config written to ") + c.dim(storage.getConfigPath()));
  console.log(c.green("  ✓ Owner token generated"));
  if (pushRelays && pushRegistrations.length > 0) {
    console.log(
      c.dim(`  Releasing ${pushRegistrations.length} push permission(s) at the relay...`),
    );
    const failed = await releasePushPermissions(pushRelays, pushRegistrations);
    const released = pushRegistrations.length - failed.length;
    if (released > 0) console.log(c.green(`  ✓ Released ${released} push permission(s)`));
    if (failed.length > 0) {
      console.log(
        c.yellow(
          `  ! The relay did not release the push permission of device(s) ${failed.map((entry) => entry.deviceId).join(", ")}; it stays usable until that app turns push off`,
        ),
      );
    }
  }
  if (tlsMode) {
    console.log(c.green(`  ✓ TLS mode set to ${tlsMode}`));
  }

  // 4. Generate identity keys
  ensureIdentityMaterial(identityConfigForDataDir(storage.getDataDir()));
  console.log(c.green("  ✓ Identity keys generated"));

  // 5. Summary
  console.log("");
  console.log(c.bold("  Next steps:"));
  console.log("");
  console.log(
    `    ${c.cyan("1.")} oppi serve              ${c.dim("Start the server (HTTPS/WSS)")}`,
  );
  console.log(
    `    ${c.cyan("2.")} oppi pair ${c.dim('"YourName"')}     ${c.dim("Generate pairing QR")}`,
  );
  console.log(`    ${c.cyan("3.")} Scan QR in Oppi app     ${c.dim("Connect your phone")}`);
  console.log("");
}

/**
 * The server that holds this data directory's owner socket: its pid, version,
 * and whether its HTTPS listener is bound to `port` yet. Null when nothing
 * answers the socket, or the server predates the owner-only `process` field.
 */
async function ownerSocketServer(): Promise<{
  pid: number;
  version: string;
  port: number | null;
  listening: boolean;
} | null> {
  try {
    const connection = createCliConnectionConfig(process.env.OPPI_DATA_DIR || undefined);
    const info = await localApiRequest<{
      version?: string;
      process?: { pid?: number; port?: number; listening?: boolean };
    }>(connection, "/server/info", { signal: AbortSignal.timeout(5_000) });
    const pid = info.process?.pid;
    if (typeof pid !== "number" || typeof info.version !== "string") return null;
    return {
      pid,
      version: info.version,
      port: typeof info.process?.port === "number" ? info.process.port : null,
      listening: info.process?.listening === true,
    };
  } catch {
    return null;
  }
}

async function cmdServer(action: string | undefined, flags: Record<string, string>): Promise<void> {
  const mode = action || "status";
  // Drain restarts go to the server that owns this data directory, whatever runs it.
  if (mode === "restart") {
    const drain = await import("./cli/server-restart-drain.js");
    if (drain.usesDrainRestartFlags(flags)) {
      await drain.cmdServerRestartDrain(flags);
      return;
    }
  }
  // macOS: per-user LaunchAgent. Linux: systemd user service. Same verbs on both.
  const linux = process.platform === "linux";
  if (process.platform !== "darwin" && !linux) {
    console.error(
      "  oppi server manages a macOS LaunchAgent or a Linux systemd user service. On this platform, run `oppi serve` under your own service manager.",
    );
    process.exitCode = 1;
    return;
  }
  const lifecycle = linux
    ? systemd
    : { installService, uninstallService, restartService, stopService };

  if (mode === "install") {
    const dataDir = flags["data-dir"] || undefined;
    console.log(
      c.bold(linux ? "  Installing systemd user service..." : "  Installing LaunchAgent..."),
    );
    console.log("");

    // Choose and prepare TLS before the service starts. A missing openssl, or a
    // certificate the chosen mode cannot produce, then fails here with its
    // reason instead of after the installer's 90 s start timeout.
    const configStorage = createCliConfigStorage(dataDir);
    applyManagedHostEnv(configStorage.getConfig());
    try {
      const selected = applyTlsChoice(configStorage, undefined, (line) => console.log(line));
      if (selected) {
        console.log(c.green(`  ✓ TLS mode set to ${selected.mode}`));
      }
      const config = configStorage.getConfig();
      try {
        prepareTlsForServer(config, configStorage.getDataDir(), {
          additionalHosts: config.host ? [config.host] : [],
          ensureSelfSigned: true,
        });
      } catch (error: unknown) {
        // The server tolerates a tailnet that is down and starts without its
        // network listener; an install must not abort and roll back for it.
        if (!(error instanceof TailscaleRemoteUnavailableError)) throw error;
        const reason = safeErrorMessage(error).split("\n")[0]?.trim() ?? "";
        console.log(c.yellow(`  ! ${reason}`));
        console.log(
          c.dim("    Start Tailscale and run 'oppi server restart' to serve the network."),
        );
      }
    } catch (error: unknown) {
      console.log(c.red(`  \u2717 ${safeErrorMessage(error)}`));
      console.log("");
      process.exit(1);
    }

    const result = lifecycle.installService(dataDir);
    if (!result.ok) {
      console.log(c.red(`  \u2717 ${result.message}`));
      console.log("");
      process.exit(1);
    }

    console.log(c.green(`  \u2713 ${result.message}`));
    if (result.runtimePath) {
      console.log(c.dim(`    Runtime: ${result.runtimePath}`));
    }
    if (result.cliPath) {
      console.log(c.dim(`    CLI:     ${result.cliPath}`));
    }
    console.log("");
    if (linux) {
      const lingerNote = "lingerNote" in result ? result.lingerNote : undefined;
      if (lingerNote) {
        console.log(c.yellow(`  ! ${lingerNote}`));
      } else {
        console.log(c.dim("  The server starts at boot and keeps running after you log out."));
      }
      console.log(c.dim("  It will restart if it crashes. Logs: journalctl --user -u oppi"));
    } else {
      console.log(c.dim("  The server will start automatically on login."));
      console.log(c.dim("  It will restart if it crashes."));
    }
    console.log("");
    return;
  }

  if (mode === "uninstall") {
    const result = lifecycle.uninstallService();
    if (!result.ok) {
      console.log(c.red(`  \u2717 ${result.message}`));
      console.log("");
      process.exit(1);
    }

    console.log(c.green(`  \u2713 ${result.message}`));
    console.log("");
    return;
  }

  if (mode === "restart") {
    const result = lifecycle.restartService();
    if (!result.ok) {
      console.log(c.red(`  \u2717 ${result.message}`));
      console.log("");
      process.exit(1);
    }

    console.log(c.green(`  \u2713 ${result.message}`));
    console.log("");
    return;
  }

  if (mode === "stop") {
    const result = lifecycle.stopService();
    if (!result.ok) {
      console.log(c.red(`  \u2717 ${result.message}`));
      console.log("");
      process.exit(1);
    }

    console.log(c.green(`  \u2713 ${result.message}`));
    console.log("");
    return;
  }

  if (mode === "status" && flags.json === "true") {
    // install.sh compares the service pid with the owner-socket server to tell the
    // server it started from another one holding the port.
    const status = linux ? systemd.getServiceStatus() : getServiceStatus();
    writeJsonEnvelope({
      ok: true,
      data: {
        service: {
          manager: linux ? "systemd" : "launchd",
          ...("label" in status ? { label: status.label } : {}),
          installed: status.installed,
          running: status.running,
          pid: status.pid,
        },
        server: await ownerSocketServer(),
      },
    });
    return;
  }

  if (mode === "status" && linux) {
    const status = systemd.getServiceStatus();
    console.log("  " + c.bold("systemd User Service"));
    console.log("");
    console.log(`  Unit:      ${c.dim(status.unitPath)}`);
    console.log(`  Installed: ${status.installed ? c.green("yes") : c.dim("no")}`);
    console.log(
      `  Running:   ${status.running ? c.green(`yes (PID ${status.pid ?? "unknown"})`) : c.dim("no")}`,
    );
    if (status.linger !== null) {
      console.log(
        `  Linger:    ${status.linger ? c.green("yes") : c.yellow("no (stops when you log out)")}`,
      );
    }
    const paths = status.installed ? systemd.readInstalledUnit() : null;
    if (paths) {
      console.log("");
      console.log(`  Runtime:   ${c.dim(paths.runtimePath)}`);
      console.log(`  CLI:       ${c.dim(paths.cliPath)}`);
      console.log(`  Data dir:  ${c.dim(paths.dataDir)}`);
    } else if (!status.installed) {
      console.log("");
      console.log(c.dim("  Run 'oppi server install' to set up the background service."));
    }
    console.log("");
    return;
  }

  if (mode === "status") {
    const status = getServiceStatus();
    console.log("  " + c.bold("LaunchAgent Service"));
    console.log("");

    console.log(`  Label:     ${c.dim(status.label)}`);
    console.log(`  Plist:     ${c.dim(status.plistPath || "unknown")}`);
    console.log(`  Installed: ${status.installed ? c.green("yes") : c.dim("no")}`);
    console.log(
      `  Running:   ${status.running ? c.green(`yes (PID ${status.pid})`) : c.dim("no")}`,
    );

    if (status.owner === "app") {
      console.log("");
      console.log(
        c.dim("  The Oppi app manages this server (System Settings → General → Login Items)."),
      );
      console.log(c.dim("  'oppi server restart' restarts it."));
    } else if (status.installed) {
      const paths = readInstalledPlist();
      if (paths) {
        console.log("");
        console.log(`  Runtime:   ${c.dim(paths.runtimePath)}`);
        console.log(`  CLI:       ${c.dim(paths.cliPath)}`);
        console.log(`  Data dir:  ${c.dim(paths.dataDir)}`);
      }
    } else {
      console.log("");
      console.log(c.dim("  Run 'oppi server install' to set up the LaunchAgent."));
    }
    console.log("");
    return;
  }

  console.log(c.red(`  Unknown server action: ${mode}`));
  console.log(c.dim("  Usage: oppi server [install|uninstall|status|restart|stop]"));
  console.log("");
  process.exit(1);
}

async function cmdSelfUpdate(flags: Record<string, string>): Promise<void> {
  const info = getPackageInfo();
  const install = resolveInstallKind(info.name);
  console.log("  " + c.bold("Updating Oppi server"));
  console.log("");
  console.log(`  Current: ${c.dim(`${info.name}@${info.version}`)}`);

  if (install.kind === "source-link") {
    // npm install -g would replace the npm link to this checkout.
    console.log(c.yellow("  This Oppi CLI is linked to a source checkout; npm update refused."));
    console.log(c.dim(`  Rebuild:  ${install.manualCommand}`));
    console.log(c.dim("  Then restart the server, or use Rebuild & Restart in the app."));
    console.log("");
    process.exit(1);
  }

  let latest: string | null;
  try {
    latest = await fetchLatestPublishedVersion(info.name);
    if (!latest) throw new Error("npm returned an empty version");

    const newer = isNpmVersionNewer(latest, info.version);
    const currentAhead = isNpmVersionNewer(info.version, latest);
    const label = newer
      ? `${c.green(latest)} ${c.yellow("(update available)")}`
      : currentAhead
        ? `${c.dim(latest)} ${c.yellow("(registry is behind this install)")}`
        : c.dim(`${latest} (current)`);
    console.log(`  Latest:  ${label}`);
  } catch {
    console.log(c.red("  Could not determine the latest npm version; update refused."));
    process.exitCode = 1;
    return;
  }
  console.log("");

  if (!latest || !isNpmVersionNewer(latest, info.version)) {
    console.log(c.green("  Oppi server is already current or ahead of the registry."));
    if (flags.check !== "true" && flags.dry !== "true") process.exitCode = 1;
    return;
  }
  const target = latest;
  if (flags.check === "true" || flags.dry === "true") {
    console.log(c.yellow("  Update available."));
    const command =
      install.kind === "managed" ? install.manualCommand : `npm install -g ${info.name}@${target}`;
    console.log(c.dim(`  Command: ${command}`));
    console.log("");
    return;
  }

  if (install.kind === "managed") {
    // Not run from here: the installer restarts the service, and an `oppi update` started
    // inside an Oppi session would be killed with the old server partway through that.
    console.log(
      c.yellow("  This Oppi was installed by install.sh; rerun the installer to update it:"),
    );
    console.log(c.dim(`  ${install.manualCommand}`));
    console.log("");
    process.exit(1);
  }

  if (!install.updatable) {
    console.log(c.yellow("  This Oppi CLI does not look like a global npm install."));
    console.log(c.dim(`  npm global:   ${install.manualCommand}`));
    console.log(c.dim("  git checkout: git pull && npm install && npm run build"));
    console.log("");
    process.exit(1);
  }

  const result = await installGlobalPackage(info.name, target, { inheritStdio: true });
  if (!result.ok) {
    console.log("");
    console.log(c.red("  Update failed."));
    if (result.output.trim()) {
      console.log(c.dim(result.output.trim()));
    }
    console.log("");
    process.exit(1);
  }
  console.log("");
  console.log(c.green("  Updated Oppi server."));
  console.log(c.dim("  Restart any running Oppi server process to use the new version."));
  console.log("");
}

async function cmdUpdate(flags: Record<string, string>): Promise<void> {
  await cmdSelfUpdate(flags);
}

function cmdHelp(path: string[] = [], jsonOutput = false): void {
  const topic = resolveHelpTopic(path);
  if (!topic) {
    const label = path.length > 0 ? path.join(" ") : "help";
    if (jsonOutput) {
      writeJsonEnvelope({ ok: false, error: { message: `No help topic for ${label}` } });
      setCapturedCliExitCode(1);
      return;
    }
    console.log(c.red(`No help topic for ${label}`));
    console.log(c.dim("Run 'oppi help' for top-level usage."));
    setCapturedCliExitCode(1);
    return;
  }

  writeCliHelpOutput(topic, jsonOutput);
}

// ─── Main ───

/**
 * `--data-dir` with no value parses as "true" (`--data-dir --host x` too), which serve, init,
 * and server install would take as the relative path ./true and set up fresh credentials in.
 */
function rejectValuelessDataDir(command: string, flags: Record<string, string>): boolean {
  const value = flags["data-dir"];
  if (value === undefined || (value !== "true" && value.trim() !== "")) return false;
  writeHumanLine(c.red("  Error: --data-dir needs a path, like --data-dir ~/.config/oppi"));
  // Under `server`, only install declares --data-dir; the allow-list refused the others.
  const path = command === "server" ? "server install" : command;
  writeHumanLine(c.dim(`  Run 'oppi ${path} --help' for usage.`));
  setCapturedCliExitCode(1);
  return true;
}

export async function runCliMain(args: readonly string[] = process.argv.slice(2)): Promise<void> {
  const invocationArgs = [...args];
  const parsed = parseCliArgs(invocationArgs);
  const { command, flags, positional } = parsed;

  if (isNestedHelpRequest(command, positional, flags)) {
    cmdHelp(helpPathFor(command, positional), flags.json === "true");
    return;
  }
  // `runCli` checks the flags of the commands it runs.
  if (RUNNER_COMMANDS.has(command)) {
    const { runCli } = await import("./cli/runner.js");
    await runCli(invocationArgs);
    return;
  }
  if (rejectUnsupportedFlags(parsed)) return;
  if (rejectValuelessDataDir(command, flags)) return;

  if (command === "layout") {
    const { cmdLayout } = await import("./cli/commands/layout.js");
    cmdLayout(positional[0], positional.slice(1), flags, process.cwd());
    return;
  }
  // These commands run before Storage to avoid creating default config prematurely
  if (command === "init") {
    await cmdInit(flags);
    return;
  }
  if (command === "update") {
    await cmdUpdate(flags);
    return;
  }
  if (command === "server") {
    await cmdServer(positional[0], flags);
    return;
  }
  if (command === "uninstall") {
    const { cmdUninstall } = await import("./cli/commands/uninstall.js");
    await cmdUninstall(flags);
    return;
  }
  if (command === "version" || command === "--version" || command === "-v") {
    const info = getPackageInfo();
    if (flags.json === "true") {
      writeJsonEnvelope({ ok: true, data: { name: info.name, version: info.version } });
      return;
    }
    console.log(`${info.name} ${info.version}`);
    return;
  }
  const dataDir = process.env.OPPI_DATA_DIR || undefined;
  const connection = createCliConnectionConfig(dataDir);

  switch (command) {
    case "serve":
    case "start":
      {
        // Service managers pass --data-dir and OPPI_DATA_DIR. The flag wins, and the env takes
        // its value so every reader in this process and the sessions it starts agrees.
        const dataDirFlag = flags["data-dir"];
        if (dataDirFlag) process.env.OPPI_DATA_DIR = resolve(dataDirFlag);
        const [{ Storage: StorageClass }, { setUpAutoNamePackage }, { openStateMirror }] =
          await Promise.all([
            import("./storage.js"),
            import("./auto-name-package.js"),
            import("./state-store/state-mirror.js"),
          ]);
        // Before Storage opens the files it restores; a store it cannot read stops the start.
        const stateMirror = await openStateMirror(process.env.OPPI_DATA_DIR || undefined);
        const storage = new StorageClass(process.env.OPPI_DATA_DIR || undefined, {
          migrateWorkspaceFolders: true,
        });
        await setUpAutoNamePackage({ dataDir: storage.getDataDir() });
        await cmdServe(storage, flags.host, stateMirror);
      }
      break;

    case "pair": {
      await cmdPair(
        createCliConfigStorage(dataDir),
        positional[0],
        flags.host,
        flags.json === "true",
        flags.ttl,
        flags,
      );
      break;
    }

    case "doctor":
      await cmdDoctor(connection);
      break;

    case "token":
      await cmdToken(connection, positional[0]);
      break;

    case "devices":
      await cmdDevices(connection, positional[0], positional[1]);
      break;

    default:
      console.log(c.red(`Unknown command: ${command}`));
      console.log(c.dim("Run 'oppi help' for usage."));
      process.exit(1);
  }
}

if (import.meta.main) {
  runCliMain().catch((err) => {
    console.error(c.red("Fatal error:"), safeErrorMessage(err));
    process.exit(err instanceof CliUsageError ? usageExitCodeForArgs(process.argv.slice(2)) : 1);
  });
}
