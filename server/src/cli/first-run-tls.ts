/**
 * The first-run TLS decision: use Tailscale HTTPS certificates when the tailnet
 * can issue them, otherwise self-signed. Shared by `serve`, `pair`, `init`, and
 * `server install`, so a host without a paired device decides once, before any
 * listener starts. Callers apply the managed host environment first.
 */

import { existsSync, rmdirSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import * as c from "../ansi.js";
import { safeErrorMessage } from "../log-utils.js";
import { allowsTrustedPrivateHttpBind } from "../proxy-config.js";
import { ConfigStore } from "../storage/config-store.js";
import {
  isTailnetHostname,
  readTailnetNames,
  TAILSCALE_SAAS_SUFFIXES,
  tailnetHttpsCerts,
} from "../tailnet-names.js";
import {
  ensureSelfSignedMaterialAvailable,
  prepareTlsForServer,
  resolveTlsConfig,
  TailscaleRemoteUnavailableError,
} from "../tls.js";
import type { ServerConfig } from "../types.js";
import type { CliConfigStorage } from "./connection-config.js";
import { hasPendingPairingInvite } from "./pairing-invite.js";

type FirstRunTlsMode = "tailscale" | "self-signed";

/**
 * Marker in the data directory: the stored self-signed mode is the one the
 * first run chose for itself, not the user's. `oppi config set tls...` removes
 * it, as does the later switch to Tailscale TLS, so a deliberate choice stays.
 */
export function autoChosenSelfSignedPath(dataDir: string): string {
  return join(dataDir, "tls-auto-self-signed");
}

/** Forget an automatic choice: the user set the mode, or a device paired on it. */
export function forgetAutoChosenTlsMode(dataDir: string): void {
  try {
    unlinkSync(autoChosenSelfSignedPath(dataDir));
  } catch {
    // Never recorded, or already gone.
  }
}

function rememberAutoChosenTlsMode(dataDir: string): void {
  try {
    writeFileSync(autoChosenSelfSignedPath(dataDir), `${new Date().toISOString()}\n`, {
      mode: 0o600,
    });
  } catch {
    // Without the marker the mode simply stays, as it did before this record existed.
  }
}

/**
 * TLS is still undecided: `disabled` (the new-config default), without an
 * explicit insecure-HTTP opt-in or a trusted private-HTTP reverse proxy whose
 * listener must stay plaintext. Any other mode is an explicit choice.
 */
export function tlsUndecided(config: ServerConfig): boolean {
  return (
    (config.tls?.mode ?? "disabled") === "disabled" &&
    config.tls?.allowInsecureNetworkHttp !== true &&
    !allowsTrustedPrivateHttpBind(config)
  );
}

function removeEmptyTailscaleTlsDirs(dataDir: string): void {
  for (const dir of [join(dataDir, "tls", "tailscale"), join(dataDir, "tls")]) {
    try {
      rmdirSync(dir);
    } catch {
      // Missing, or it holds material worth keeping.
    }
  }
}

/**
 * Whether `tailscale cert` (through the same renew/validate path the server
 * uses) yields usable certificate material. A detected tailnet name alone is
 * not enough: the command fails when tailnet HTTPS is off. Without a live node
 * or an earlier certificate there is nothing to probe, so stay silent and leave
 * no `tls/tailscale` directory behind.
 */
function probeTailscaleTls(
  dataDir: string,
  requestedHost: string | undefined,
  bindHost: string | undefined,
  log: (line: string) => void,
  tailnet: ReturnType<typeof readTailnetNames> = readTailnetNames(),
): boolean {
  if (requestedHost && !isTailnetHostname(requestedHost, tailnet.suffixes)) return false;
  const certPath = resolveTlsConfig({ tls: { mode: "tailscale" } }, dataDir).certPath;
  if (!tailnet.selfDnsName && !(certPath && existsSync(certPath))) {
    return false;
  }

  log(c.dim("  Checking Tailscale HTTPS certificate (can take up to a minute)..."));
  try {
    prepareTlsForServer({ tls: { mode: "tailscale" } }, dataDir, {
      additionalHosts: [requestedHost, bindHost].filter((host): host is string => !!host),
    });
    return true;
  } catch (error: unknown) {
    const reason =
      error instanceof TailscaleRemoteUnavailableError ? error.reason : safeErrorMessage(error);
    const firstLine = reason.split("\n")[0]?.trim() ?? "";
    const short = firstLine.length > 160 ? `${firstLine.slice(0, 157)}...` : firstLine;
    log(c.dim(`  Tailscale HTTPS not ready (${short}); using self-signed TLS`));
    removeEmptyTailscaleTlsDirs(dataDir);
    return false;
  }
}

/**
 * First-run TLS choice for a host whose TLS is still undecided and that has no
 * paired device. Returns the mode this call stored, or undefined when it stored
 * nothing: a mode set by anyone else stays, including one written while the
 * (slow) probe ran.
 *
 * Tailscale is skipped when the invite host cannot be a Tailnet name (publicUrl
 * or a non-Tailnet --host), since tailscale mode requires a tailnet invite
 * host. A Tailscale tailnet that reports no HTTPS certificate domains skips the
 * probe too: the probe could only fail. A learned suffix (Headscale, say) may
 * issue certificates without reporting domains, so it still probes. The probe
 * runs outside the config lock; the write re-checks the latest disk config under
 * it. Callers apply the managed host environment first.
 */
export function chooseFirstRunTlsMode(
  storage: CliConfigStorage,
  pairHost: string | undefined,
  log: (line: string) => void,
): FirstRunTlsMode | undefined {
  const snapshot = storage.getConfig();
  if (!tlsUndecided(snapshot)) {
    return undefined;
  }
  // An invalid tls block loads as `disabled`; leave it for startup to name the
  // error instead of replacing someone's typo with a guess.
  const tlsErrors = ConfigStore.validateConfigFile(
    storage.getConfigPath(),
    storage.getDataDir(),
    false,
  ).errors.filter((error) => error.includes("config.tls"));
  if (tlsErrors.length > 0) {
    return undefined;
  }

  let mode: FirstRunTlsMode = "self-signed";
  const requestedHost = pairHost?.trim();
  if (!snapshot.publicUrl) {
    const tailnet = readTailnetNames();
    const learnedSuffix = tailnet.suffixes.some(
      (suffix) => !TAILSCALE_SAAS_SUFFIXES.includes(suffix),
    );
    if (tailnetHttpsCerts(tailnet) !== false || learnedSuffix) {
      if (probeTailscaleTls(storage.getDataDir(), requestedHost, snapshot.host, log, tailnet)) {
        mode = "tailscale";
      }
    } else {
      log(
        c.dim(
          "  Tailscale HTTPS certificates are off (turn on HTTPS Certificates in the Tailscale admin console); using self-signed TLS",
        ),
      );
    }
  }
  // Check before choosing it: a missing openssl fails here, with its own
  // message, instead of after the service start has timed out.
  if (mode === "self-signed") {
    ensureSelfSignedMaterialAvailable({ tls: { mode: "self-signed" } }, storage.getDataDir());
  }

  const stored: { mode?: FirstRunTlsMode } = {};
  storage.mutateConfig((latest) => {
    if (!tlsUndecided(latest)) {
      return {};
    }
    // Record the automatic choice under the lock that writes the mode it describes,
    // so an `oppi config set tls...` landing in between cannot be marked automatic.
    if (mode === "self-signed") {
      rememberAutoChosenTlsMode(storage.getDataDir());
    } else {
      forgetAutoChosenTlsMode(storage.getDataDir());
    }
    stored.mode = mode;
    return { tls: { mode } };
  });
  return stored.mode;
}

/**
 * Switch a server whose first run chose self-signed for it to Tailscale TLS
 * once the tailnet reports HTTPS certificate domains and can issue one. Runs on
 * `serve` and `server install`, so rerunning the app's guided setup after
 * turning on HTTPS Certificates needs no terminal command.
 *
 * Only on the default bind (no `host`) and while no device is paired or pairing
 * invite pending: the switch changes the address devices reach, and an invite
 * minted before it is pinned to the old certificate. A mode the user set has no
 * marker, and neither has a `tls` block with keys beyond `mode`; their choice
 * stays. An explicit `host` keeps the marker, as does a `serve --host` whose
 * certificate check fails; only a failure for the default name stops offering
 * the switch.
 */
export function upgradeAutoChosenTlsMode(
  storage: CliConfigStorage,
  pairHost: string | undefined,
  log: (line: string) => void,
): FirstRunTlsMode | undefined {
  const dataDir = storage.getDataDir();
  if (!existsSync(autoChosenSelfSignedPath(dataDir))) {
    return undefined;
  }
  if (storage.isPaired()) {
    forgetAutoChosenTlsMode(dataDir);
    return undefined;
  }
  const snapshot = storage.getConfig();
  if ((snapshot.tls?.mode ?? "disabled") !== "self-signed" || snapshot.publicUrl) {
    forgetAutoChosenTlsMode(dataDir);
    return undefined;
  }
  if (snapshot.host !== undefined) {
    // The user set where this server listens; leave it, and keep the marker.
    return undefined;
  }
  // Check both before the slow probe: neither state can switch, and the probe
  // may drop the marker. The write rechecks them under the config lock.
  if ((snapshot.authDevices ?? []).some((device) => device.revokedAt === undefined)) {
    return undefined;
  }
  if (hasPendingPairingInvite(snapshot)) {
    return undefined;
  }
  const tailnet = readTailnetNames();
  if (tailnet.selfDnsName === null || tailnetHttpsCerts(tailnet) !== true) {
    return undefined;
  }
  const requestedHost = pairHost?.trim();
  if (requestedHost && !isTailnetHostname(requestedHost, tailnet.suffixes)) {
    // This `serve --host` keeps another address, so its invite stays self-signed.
    return undefined;
  }
  if (!probeTailscaleTls(dataDir, requestedHost, undefined, log, tailnet)) {
    // A default-name probe would fail the same way on every start, so stop
    // offering the switch instead of repeating the slow probe. A `serve --host`
    // naming another machine's tailnet name (or a transient failure) is not this
    // node's certificate; keep the marker so a later default start retries.
    if (requestedHost === undefined || requestedHost === tailnet.selfDnsName) {
      forgetAutoChosenTlsMode(dataDir);
    }
    return undefined;
  }

  const stored: { mode?: FirstRunTlsMode } = {};
  try {
    storage.mutateConfig((latest) => {
      const tls = latest.tls;
      if (tls?.mode !== "self-signed") return {};
      if (latest.publicUrl) {
        // A public origin decides the address itself; stop offering the switch.
        forgetAutoChosenTlsMode(dataDir);
        return {};
      }
      if (latest.host !== undefined) {
        // The user set where this server listens while the probe ran; keep the marker.
        return {};
      }
      if (Object.keys(tls).length !== 1) {
        // Hand-edited paths or flags: the probe checked the default Tailscale
        // material, not these, so leave the mode and stop offering.
        forgetAutoChosenTlsMode(dataDir);
        return {};
      }
      if ((latest.authDevices ?? []).some((device) => device.revokedAt === undefined)) return {};
      // An invite minted before the switch is pinned to the self-signed certificate.
      if (hasPendingPairingInvite(latest)) return {};
      forgetAutoChosenTlsMode(dataDir);
      stored.mode = "tailscale";
      return { tls: { mode: "tailscale" } };
    });
  } catch {
    // An optional improvement must not stop a server from starting; startup
    // reports a config it cannot load on its own.
    return undefined;
  }
  return stored.mode;
}

/** `chooseFirstRunTlsMode`, with its failure said as the command's error and exit. */
export function applyFirstRunTlsMode(
  storage: CliConfigStorage,
  pairHost: string | undefined,
  log: (line: string) => void,
): FirstRunTlsMode | undefined {
  try {
    return chooseFirstRunTlsMode(storage, pairHost, log);
  } catch (error: unknown) {
    log(c.red(`  Error: ${safeErrorMessage(error)}`));
    process.exit(1);
  }
}

/**
 * The one TLS decision a start makes: the first-run choice on a server without
 * an owner token, else the upgrade of a mode its first run chose for itself.
 * `firstRun` says which, for the command's own wording.
 */
export function applyTlsChoice(
  storage: CliConfigStorage,
  pairHost: string | undefined,
  log: (line: string) => void,
): { mode: FirstRunTlsMode; firstRun: boolean } | undefined {
  if (storage.isPaired()) {
    // A device is paired: forget the automatic choice now, so no later start moves
    // this server. A device revoked before any start leaves nothing to keep.
    upgradeAutoChosenTlsMode(storage, pairHost, log);
    return undefined;
  }
  if (!storage.hasOwnerToken()) {
    const mode = applyFirstRunTlsMode(storage, pairHost, log);
    return mode ? { mode, firstRun: true } : undefined;
  }
  const mode = upgradeAutoChosenTlsMode(storage, pairHost, log);
  return mode ? { mode, firstRun: false } : undefined;
}
