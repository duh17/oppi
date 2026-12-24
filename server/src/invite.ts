/** Invite generation — reusable by CLI (QR rendering, --json) and future Mac app. */

import { sign } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";
import type {
  InviteData,
  InvitePayloadV3,
  PairingCodeSlot,
  PairingTokenOrigin,
  ServerConfig,
  SignedInviteEnvelopeV3,
} from "./types.js";
import {
  DEFAULT_PAIRING_CODE_TTL_MS,
  formatPairingCode,
  generatePairingCode,
  hashPairingCode,
  MAX_PAIRING_CODE_USES,
} from "./pairing-code.js";
import { generateId } from "./shared/id.js";
import { generatePairingToken } from "./storage/auth-store.js";
import {
  MAX_DEVICE_NAME_CODE_POINTS,
  MAX_PAIRING_TOKEN_TTL_MS,
  sanitizeDisplayText,
} from "./shared/storage/device-auth.js";
import { getLocalHostname, getLocalIp, getTailscaleIp, lookUpHostNames } from "./cli/status.js";
import { parsePublicUrl } from "./proxy-config.js";
import { ensureIdentityMaterial, identityConfigForDataDir } from "./shared/security.js";
import {
  isTailnetHostname,
  isTailscaleSaasHostname,
  readTailnetNames,
  tailnetHttpsCerts,
  type TailnetNames,
} from "./tailnet-names.js";
import {
  prepareTlsForServer,
  readCertificateFingerprint,
  readValidTailnetDnsName,
  resolveTlsConfig,
  validateTailscaleMaterial,
} from "./tls.js";

/**
 * The recovery step for Tailscale TLS without a certificate: shared by doctor's
 * reachability check and the invite that cannot name a host.
 */
export const TAILSCALE_CERTIFICATE_STEPS =
  "Start Tailscale to obtain a certificate, or pass --host <this machine's MagicDNS name>";

/**
 * The exact commands that give this host an address the Oppi app can pair with,
 * for `oppi pair`, `oppi doctor`, and the installer. Tailscale first, then the
 * same Wi-Fi. `tailnetUp` is whether this machine is on a tailnet now;
 * `tailnetHttps` is whether the tailnet reports HTTPS certificate domains.
 * With paired devices, switching TLS changes the address they paired with, so
 * the steps say they must pair again and offer the Tailscale VPN app, which
 * keeps the current address.
 */
export function pairingHostSteps(opts: {
  tailnetUp: boolean;
  tailnetHttps: boolean;
  paired?: boolean;
  /** This machine's Tailscale IP, for an invite through the Tailscale VPN app. */
  tailscaleIp?: string | null;
}): string {
  const tailscale = "oppi config set tls.mode tailscale && oppi server restart, then oppi pair";
  const sameWifi = "oppi config set host 0.0.0.0 && oppi server restart, then oppi pair";
  // A foreground `oppi serve` owns the listener; `oppi server restart` cannot move it.
  const foreground =
    "If you run oppi serve in a terminal, restart it instead of oppi server restart.";
  const vpnHost = opts.tailscaleIp?.trim() || "<tailscale-ip>";
  const paired = opts.paired
    ? `Switching to Tailscale HTTPS means every paired device must pair again. ` +
      `To keep the current address, pair through the Tailscale VPN app: oppi pair --host ${vpnHost}. `
    : "";
  const sameWifiStep = `${paired}Or pair over the same Wi-Fi: ${sameWifi}. ${foreground}`;
  if (!opts.tailnetUp) {
    return (
      "Tailscale is not connected on this computer. Start Tailscale and turn on HTTPS " +
      "Certificates in the Tailscale admin console (https://login.tailscale.com/admin/dns), " +
      `then run: ${tailscale}. ${sameWifiStep}`
    );
  }
  if (!opts.tailnetHttps) {
    return (
      "Turn on HTTPS Certificates in the Tailscale admin console " +
      `(https://login.tailscale.com/admin/dns), then run: ${tailscale}. ${sameWifiStep}`
    );
  }
  return `Tailscale HTTPS certificates are available. Run: ${tailscale}. ${sameWifiStep}`;
}

/** This machine's names, each looked up only when the rules below need it. */
interface HostNames {
  tailscaleHostname(): string | null;
  tailscaleIp(): string | null;
  localHostname(): string | null;
  localIp(): string | null;
}

/** The host phones reach this server at, by `publicUrl`, TLS mode and bind, from `names`. */
function deviceHostFrom(config: ServerConfig, names: HostNames): string | null {
  const publicHost = publicUrlHost(config);
  if (publicHost) return publicHost;

  if (config.tls?.mode === "tailscale") {
    return names.tailscaleHostname();
  }

  // Outside tailscale TLS mode a *.ts.net name cannot carry the leaf pin (see
  // generateInvite), so phones get the Tailscale IP. The default listeners never
  // serve the local network; only an explicit host does, and then it comes first.
  if (config.host === undefined) return names.tailscaleIp();
  return names.localHostname() || names.localIp() || names.tailscaleIp();
}

/** `publicUrl`'s host, when one is set and valid: what devices reach first. */
function publicUrlHost(config: ServerConfig): string | undefined {
  if (!config.publicUrl) return undefined;
  const parsed = parsePublicUrl(config.publicUrl);
  return parsed.ok ? parsed.value.host : undefined;
}

/**
 * The host phones reach this server at: an override, `publicUrl`, else by TLS mode and bind.
 * `tailnet` is this machine's tailnet names when the caller already read them.
 */
export function resolveInviteHost(
  config: ServerConfig,
  hostOverride?: string,
  tailnet?: TailnetNames,
): string | null {
  if (hostOverride?.trim()) return hostOverride.trim();
  const names = {
    tailscaleHostname: () => (tailnet ?? readTailnetNames()).selfDnsName,
    tailscaleIp: getTailscaleIp,
    localHostname: getLocalHostname,
    localIp: getLocalIp,
  };
  const publicHost = publicUrlHost(config);
  if (publicHost) return publicHost;
  // Outside tailscale TLS mode a default bind has only loopback and the
  // Tailscale IP. The app routes tailnet names, never IP literals, through its
  // in-app node, so an implicit 100.x invite cannot pair; `generateInvite`
  // names the fix instead. An explicit host (above) still names an address.
  if (config.tls?.mode !== "tailscale" && config.host === undefined) return null;
  return deviceHostFrom(config, names);
}

/** How long a lookup of this machine's names serves `deviceHostForPlugins`. */
const HOST_NAMES_TTL_MS = 60_000;
/** How long a draw waits for that lookup. */
const HOST_NAMES_WAIT_MS = 2_000;
let servedConfig: (() => ServerConfig) | undefined;
let cachedNames: { at: number; names: Promise<HostNames> } | undefined;

/** Serves the running server's config to `deviceHostForPlugins`. */
export function serveDeviceHostToPlugins(config: (() => ServerConfig) | undefined): void {
  servedConfig = config;
  cachedNames = undefined;
}

/**
 * The host paired devices reach this server at, for a plugin that links a device to another port
 * on this machine. Unlike an automatic invite, a default bind names the Tailscale IP here: a
 * plugin port link carries no invite and the app opens it directly. The `tailscale` and `scutil`
 * lookups run without blocking and are kept a minute; the config is read each time. Undefined
 * outside a server, or when no such host can be named.
 */
export async function deviceHostForPlugins(): Promise<string | undefined> {
  const config = servedConfig?.();
  if (!config) return undefined;
  const publicHost = publicUrlHost(config);
  if (publicHost) return publicHost;
  if (!cachedNames || Date.now() - cachedNames.at > HOST_NAMES_TTL_MS)
    cachedNames = {
      at: Date.now(),
      names: lookUpHostNames().then((found) => ({
        tailscaleHostname: () => found.tailscaleHostname,
        tailscaleIp: () => found.tailscaleIp,
        localHostname: () => found.localHostname,
        localIp: getLocalIp,
      })),
    };
  // A slow `tailscale` must not hold a page: past the wait it draws without a host, and the
  // lookup, still running, serves the next draw.
  const names = await Promise.race([
    cachedNames.names,
    delay(HOST_NAMES_WAIT_MS, undefined, { ref: false }),
  ]);
  return names ? (deviceHostFrom(config, names) ?? undefined) : undefined;
}

export interface GeneratedInvite {
  name: string;
  pairingToken: string;
  fingerprint: string;
  tlsCertFingerprint?: string;
  host: string;
  port: number;
  scheme: "http" | "https";
  inviteURL: string;
  /** ISO time after which the single-use pairing token is rejected. */
  expiresAt: string;
}

export interface GenerateInviteOptions {
  hostOverride?: string;
  requestedName?: string;
  /** Pairing token TTL in ms. Defaults to 90 000 (90 seconds). */
  pairingTokenTtlMs?: number;
  /** How the invite was minted. Defaults to an owner invite. */
  pairingOrigin?: Omit<PairingTokenOrigin, "ttlMs">;
  /** Advertise hostOverride even when publicUrl is configured. */
  ignorePublicUrl?: boolean;
  /** Sign over this token instead of issuing one into the invite slot. */
  pairingToken?: { token: string; expiresAt: number };
  /**
   * When true and tls.mode=tailscale, validate on-disk certs only.
   * Skips prepareTlsForServer (no renewal lock, no `tailscale cert`).
   */
  skipRenewal?: boolean;
  /**
   * This machine's tailnet suffixes when the caller already read them. With tls.mode=tailscale
   * and none given, `tailscale status` runs once here.
   */
  tailnetSuffixes?: readonly string[];
}

export interface InviteStorage {
  getConfig(): ServerConfig;
  getDataDir(): string;
  /** Whether a device has enrolled (the owner token alone is not pairing). */
  isPaired(): boolean;
  ensurePaired(): string;
  issuePairingToken(ttlMs?: number, origin?: Omit<PairingTokenOrigin, "ttlMs">): string;
}

/**
 * Generate a signed HTTPS/HTTP pairing invite. Authentication is rejected on
 * plaintext network listeners; HTTPS is the supported remote route.
 */
export function generateInvite(
  storage: InviteStorage,
  resolveInviteHost: (hostOverride?: string, tailnet?: TailnetNames) => string | null,
  shortHostLabel: (host: string) => string,
  opts: GenerateInviteOptions = {},
): GeneratedInvite {
  const config = storage.getConfig();
  storage.ensurePaired();

  const publicOrigin = config.publicUrl ? parsePublicUrl(config.publicUrl) : undefined;
  if (config.publicUrl && publicOrigin && !publicOrigin.ok) {
    throw new Error(`Invalid publicUrl: ${publicOrigin.error}`);
  }
  const publicUrl = publicOrigin?.ok ? publicOrigin.value : undefined;
  if (publicUrl && !opts.ignorePublicUrl) {
    if (opts.hostOverride?.trim()) {
      const override = opts.hostOverride.trim();
      if (override.toLowerCase() !== publicUrl.host.toLowerCase()) {
        throw new Error(
          `--host ${override} conflicts with publicUrl ${publicUrl.href}. Omit --host to advertise the public origin, or change publicUrl.`,
        );
      }
    }
    return signInvite(storage, {
      host: publicUrl.host,
      port: publicUrl.port,
      scheme: "https",
      name: opts.requestedName?.trim() || shortHostLabel(publicUrl.host),
      pairingTokenTtlMs: opts.pairingTokenTtlMs,
      pairingOrigin: opts.pairingOrigin,
      pairingToken: opts.pairingToken,
    });
  }

  const tailscaleMode = config.tls?.mode === "tailscale";
  const tailnet = tailscaleMode && !opts.tailnetSuffixes ? readTailnetNames() : undefined;
  const tailnetSuffixes = tailscaleMode ? (opts.tailnetSuffixes ?? tailnet?.suffixes) : undefined;
  let inviteHost = resolveInviteHost(opts.hostOverride, tailnet);
  if (!inviteHost && tailnetSuffixes) {
    const resolved = resolveTlsConfig(config, storage.getDataDir());
    if (resolved.certPath) {
      try {
        inviteHost = readValidTailnetDnsName(resolved.certPath, tailnetSuffixes);
      } catch (error: unknown) {
        const detail = error instanceof Error ? error.message : String(error);
        throw new Error(
          `Could not determine pairing host from live Tailscale or existing certificate: ${detail}. ` +
            "Start Tailscale to obtain or renew the certificate, or pass --host <this machine's MagicDNS name>.",
          { cause: error },
        );
      }
    }
  }
  if (!inviteHost) {
    if (config.tls?.mode === "tailscale") {
      throw new Error(`Could not determine pairing host. ${TAILSCALE_CERTIFICATE_STEPS}`);
    }
    const liveTailnet = readTailnetNames();
    const paired = storage.isPaired();
    throw new Error(
      `Could not determine pairing host. ${pairingHostSteps({
        tailnetUp: liveTailnet.selfDnsName !== null,
        tailnetHttps: tailnetHttpsCerts(liveTailnet) === true,
        paired,
        ...(paired ? { tailscaleIp: getTailscaleIp() } : {}),
      })}`,
    );
  }

  if (tailnetSuffixes && !isTailnetHostname(inviteHost, tailnetSuffixes)) {
    throw new Error(
      "Tailscale TLS mode requires this machine's MagicDNS name as the pairing host " +
        "(a *.ts.net name, or a name under your Headscale base domain). " +
        "Pass it with --host or disable tls.mode=tailscale",
    );
  }
  // iOS App Transport Security applies default CA trust to *.ts.net names and
  // the app has no exception for them, so a pinned self-signed or manual leaf
  // cannot connect there. Tailnet names use Tailscale-issued certificates; the
  // other modes reach a tailnet peer by IP, which ATS treats as local. A
  // learned (e.g. Headscale) suffix stays allowed here: pinned invites keep
  // their rules for every name outside the Tailscale SaaS domains.
  if (config.tls?.mode !== "tailscale" && isTailscaleSaasHostname(inviteHost)) {
    throw new Error(
      `A *.ts.net pairing host requires tls.mode=tailscale (current: ${config.tls?.mode ?? "disabled"}). ` +
        "Enable HTTPS certificates for the tailnet, run `oppi config set tls.mode tailscale`, and restart, " +
        "or pass --host <lan-host-or-tailscale-ip>.",
    );
  }

  const dataDir = storage.getDataDir();
  if (opts.skipRenewal && tailnetSuffixes) {
    const resolved = resolveTlsConfig(config, dataDir);
    validateTailscaleMaterial(resolved, tailnetSuffixes, inviteHost);
    const name = opts.requestedName?.trim() || shortHostLabel(inviteHost);
    return signInvite(storage, {
      host: inviteHost,
      port: config.port,
      scheme: "https",
      name,
      pairingTokenTtlMs: opts.pairingTokenTtlMs,
      pairingOrigin: opts.pairingOrigin,
      pairingToken: opts.pairingToken,
    });
  }

  const tls = prepareTlsForServer(config, dataDir, {
    additionalHosts: config.host ? [inviteHost, config.host] : [inviteHost],
    ensureSelfSigned: true,
  });
  const scheme = tls.enabled ? "https" : "http";
  const tlsCertFingerprint =
    tls.enabled && tls.certPath && tls.mode !== "tailscale"
      ? readCertificateFingerprint(tls.certPath)
      : undefined;
  const name = opts.requestedName?.trim() || shortHostLabel(inviteHost);
  return signInvite(storage, {
    host: inviteHost,
    port: config.port,
    scheme,
    name,
    tlsCertFingerprint,
    pairingTokenTtlMs: opts.pairingTokenTtlMs,
    pairingOrigin: opts.pairingOrigin,
    pairingToken: opts.pairingToken,
  });
}

export interface MintedPairingCode {
  /** Grouped `XXXX-XXXX-XXXX`. */
  code: string;
  /** What the person types as the server: the host, with `:port` unless HTTPS on 443. */
  address: string;
  /** ISO time after which the code is refused. */
  expiresAt: string;
  preapproved: boolean;
  /** How many devices the code pairs before it is used up. */
  maxUses: number;
}

export interface PairingCodeStorage extends InviteStorage {
  setPairingCode(slot: PairingCodeSlot): void;
}

/**
 * Mint a pairing code into the code slot, replacing an outstanding code and leaving the invite
 * slot alone. The slot keeps the code's hash and the invite `POST /pair/code` hands out: the
 * same signed envelope an `oppi://connect` link carries, over the slot's own pairing token.
 */
export function mintPairingCode(
  storage: PairingCodeStorage,
  resolveInviteHost: (hostOverride?: string, tailnet?: TailnetNames) => string | null,
  shortHostLabel: (host: string) => string,
  opts: {
    ttlMs?: number;
    preapproved?: boolean;
    label?: string;
    /** Devices the code may pair, 1 (the default) to `MAX_PAIRING_CODE_USES`. */
    maxUses?: number;
    hostOverride?: string;
    requestedName?: string;
  } = {},
): MintedPairingCode {
  // A typed address carries no certificate pin, so the device must trust the origin on its own.
  const config = storage.getConfig();
  if (!config.publicUrl && config.tls?.mode === "self-signed") {
    throw new Error(
      "Pairing by code needs a CA-trusted HTTPS origin (publicUrl or tls.mode=tailscale); use `oppi pair` for a pinned invite.",
    );
  }
  const ttlMs = Math.max(1_000, opts.ttlMs ?? DEFAULT_PAIRING_CODE_TTL_MS);
  if (!Number.isFinite(ttlMs) || ttlMs > MAX_PAIRING_TOKEN_TTL_MS) {
    throw new Error("Pairing code ttl must be finite and at most 30d");
  }
  const maxUses = opts.maxUses ?? 1;
  if (!Number.isInteger(maxUses) || maxUses < 1 || maxUses > MAX_PAIRING_CODE_USES) {
    throw new Error(`Pairing code uses must be a whole number from 1 to ${MAX_PAIRING_CODE_USES}`);
  }
  const token = generatePairingToken();
  const expiresAt = Date.now() + ttlMs;
  const invite = generateInvite(storage, resolveInviteHost, shortHostLabel, {
    hostOverride: opts.hostOverride,
    requestedName: opts.requestedName,
    pairingToken: { token, expiresAt },
  });
  // `/pair/code` is an HTTPS-only bootstrap route: a code for a plaintext server cannot pair.
  if (invite.scheme !== "https") {
    throw new Error("Pairing by code needs HTTPS. Set tls.mode or publicUrl first.");
  }
  const envelope = new URL(invite.inviteURL).searchParams.get("invite");
  if (!envelope) throw new Error("Invite has no envelope");
  const code = generatePairingCode();
  const preapproved = opts.preapproved === true;
  // The label becomes a device name, shown on lock screens: one short line.
  const label =
    opts.label === undefined
      ? undefined
      : sanitizeDisplayText(opts.label, MAX_DEVICE_NAME_CODE_POINTS) || undefined;
  storage.setPairingCode({
    codeHash: hashPairingCode(code),
    pairingToken: token,
    inviteToken: envelope,
    expiresAt,
    usesLeft: maxUses,
    origin: {
      method: "code",
      ttlMs,
      codeId: `pc_${generateId(16)}`,
      ...(preapproved ? { preapproved } : {}),
      ...(label ? { label } : {}),
      ...(maxUses > 1 ? { maxUses } : {}),
    },
  });
  return {
    code: formatPairingCode(code),
    address: invite.port === 443 ? invite.host : `${hostForAddress(invite.host)}:${invite.port}`,
    expiresAt: new Date(expiresAt).toISOString(),
    preapproved,
    maxUses,
  };
}

/** An IPv6 literal takes brackets before a port. */
function hostForAddress(host: string): string {
  return host.includes(":") ? `[${host}]` : host;
}

function signInvite(
  storage: InviteStorage,
  invite: {
    host: string;
    port: number;
    scheme: "http" | "https";
    name: string;
    tlsCertFingerprint?: string;
    pairingTokenTtlMs?: number;
    pairingOrigin?: Omit<PairingTokenOrigin, "ttlMs">;
    pairingToken?: { token: string; expiresAt: number };
  },
): GeneratedInvite {
  const pairingToken =
    invite.pairingToken?.token ??
    storage.issuePairingToken(invite.pairingTokenTtlMs ?? 90_000, invite.pairingOrigin);
  // Read back the stored deadline so output matches what pairing enforces.
  const expiresAtMs = invite.pairingToken?.expiresAt ?? storage.getConfig().pairingTokenExpiresAt;
  if (expiresAtMs === undefined) {
    throw new Error("Pairing token was issued without an expiry");
  }
  const identity = ensureIdentityMaterial(identityConfigForDataDir(storage.getDataDir()));
  const inviteData: InviteData = {
    host: invite.host,
    port: invite.port,
    scheme: invite.scheme,
    token: "",
    pairingToken,
    name: invite.name,
    tlsCertFingerprint: invite.tlsCertFingerprint,
  };
  const signedPayload: InvitePayloadV3 = {
    v: 3,
    ...inviteData,
    fingerprint: identity.fingerprint,
  };
  const signedPayloadJson = JSON.stringify(signedPayload);
  const signature = sign(
    null,
    Buffer.from(signedPayloadJson, "utf8"),
    identity.privateKeyPem,
  ).toString("base64url");
  const envelope: SignedInviteEnvelopeV3 = {
    v: 3,
    signedPayload: Buffer.from(signedPayloadJson, "utf8").toString("base64url"),
    publicKey: identity.publicKeyRaw,
    signature,
  };
  const inviteURL = `oppi://connect?${new URLSearchParams({
    v: "3",
    invite: Buffer.from(JSON.stringify(envelope), "utf8").toString("base64url"),
  }).toString()}`;

  return {
    name: invite.name,
    pairingToken,
    fingerprint: identity.fingerprint,
    tlsCertFingerprint: invite.tlsCertFingerprint,
    host: invite.host,
    port: invite.port,
    scheme: invite.scheme,
    inviteURL,
    expiresAt: new Date(expiresAtMs).toISOString(),
  };
}
