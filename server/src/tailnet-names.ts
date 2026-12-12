/**
 * This machine's tailnet MagicDNS names.
 *
 * A tailnet name ends in one of `suffixes`: the Tailscale SaaS suffixes always,
 * plus the MagicDNS suffix the local node reports in `tailscale status --json`
 * (`CurrentTailnet.MagicDNSSuffix`, e.g. a Headscale `dns.base_domain`). The
 * learned suffix counts only with MagicDNS on and at least two labels: with
 * MagicDNS off, Headscale names nodes `host.` and the suffix means nothing.
 */

import { execFileSync } from "node:child_process";

/**
 * Tailscale executable. Defaults to `tailscale` on PATH; OPPI_TAILSCALE_BIN
 * selects another binary (the macOS app CLI is often not on PATH, and tests
 * point it at a fake so no run can reach a real certificate authority).
 */
export function tailscaleBinary(): string {
  return process.env.OPPI_TAILSCALE_BIN?.trim() || "tailscale";
}

/** Tailscale SaaS MagicDNS suffixes: tailnet names whatever the local node reports. */
export const TAILSCALE_SAAS_SUFFIXES: readonly string[] = [".ts.net", ".beta.tailscale.net"];

export interface TailnetNames {
  /** This node's MagicDNS name when it ends in one of `suffixes`, else null. */
  selfDnsName: string | null;
  /** Dot-led suffixes: the SaaS ones, then the learned MagicDNS suffix when there is one. */
  suffixes: readonly string[];
  /**
   * `CertDomains` from `tailscale status --json`: MagicDNS names the tailnet may
   * certify for HTTPS. Empty when the tailnet has HTTPS certificates off; null
   * when the status is unavailable or an older `tailscale` does not say.
   */
  certDomains: readonly string[] | null;
}

const SAAS_ONLY: TailnetNames = {
  selfDnsName: null,
  suffixes: TAILSCALE_SAAS_SUFFIXES,
  certDomains: null,
};

const DNS_LABEL = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/;

function isDnsName(name: string): boolean {
  return (
    name.length > 0 &&
    name.length <= 253 &&
    name.split(".").every((label) => label.length <= 63 && DNS_LABEL.test(label))
  );
}

function normalizeDnsName(value: unknown): string {
  return typeof value === "string" ? value.trim().replace(/\.$/, "").toLowerCase() : "";
}

/** Whether `host` is a MagicDNS name under one of `suffixes` (case-insensitive). */
export function isTailnetHostname(host: string, suffixes: readonly string[]): boolean {
  const normalized = host.trim().toLowerCase();
  return (
    isDnsName(normalized) &&
    suffixes.some((suffix) => normalized.endsWith(suffix) && normalized.length > suffix.length)
  );
}

/** Whether `host` is a Tailscale SaaS MagicDNS name (`*.ts.net`, `*.beta.tailscale.net`). */
export function isTailscaleSaasHostname(host: string): boolean {
  return isTailnetHostname(host, TAILSCALE_SAAS_SUFFIXES);
}

/**
 * Whether `address` is a Tailscale node address: `100.64.0.0/10` (IPv4) or
 * `fd7a:115c:a1e0::/48` (IPv6). A bind to one serves the tailnet.
 */
export function isTailnetAddress(address: string): boolean {
  const value = address
    .trim()
    .toLowerCase()
    .replace(/^\[|\]$/g, "");
  if (value.includes(":")) {
    return value === "fd7a:115c:a1e0::" || value.startsWith("fd7a:115c:a1e0:");
  }
  const parts = value.split(".");
  if (parts.length !== 4) return false;
  const octets = parts.map((part) => (/^\d{1,3}$/.test(part) ? Number(part) : NaN));
  if (octets.some((octet) => !Number.isInteger(octet) || octet < 0 || octet > 255)) return false;
  return octets[0] === 100 && octets[1] >= 64 && octets[1] <= 127;
}

/**
 * Whether `tailscale status --json` says the tailnet can issue HTTPS
 * certificates (`CertDomains` non-empty). Null when it does not say, so the
 * caller can still probe `tailscale cert` as older releases did.
 */
export function tailnetHttpsCerts(tailnet: TailnetNames): boolean | null {
  return tailnet.certDomains === null ? null : tailnet.certDomains.length > 0;
}

/** Tailnet names from `tailscale status --json` output; the SaaS suffixes alone when it is unusable. */
export function tailnetNamesFromStatus(json: string): TailnetNames {
  let status: {
    Self?: { DNSName?: unknown; CertDomains?: unknown };
    CurrentTailnet?: { MagicDNSSuffix?: unknown; MagicDNSEnabled?: unknown };
    CertDomains?: unknown;
  };
  try {
    status = JSON.parse(json) as typeof status;
  } catch {
    return SAAS_ONLY;
  }
  if (!status || typeof status !== "object") return SAAS_ONLY;

  let suffixes = TAILSCALE_SAAS_SUFFIXES;
  const tailnet = status.CurrentTailnet;
  if (tailnet?.MagicDNSEnabled === true) {
    const learned = normalizeDnsName(tailnet.MagicDNSSuffix);
    if (learned.includes(".") && isDnsName(learned) && !isTailscaleSaasHostname(learned)) {
      suffixes = [...TAILSCALE_SAAS_SUFFIXES, `.${learned}`];
    }
  }

  const selfDnsName = normalizeDnsName(status.Self?.DNSName);
  // Current `tailscale` puts CertDomains at the top level; older output had it on Self.
  const reportedCertDomains = status.CertDomains ?? status.Self?.CertDomains;
  return {
    selfDnsName: isTailnetHostname(selfDnsName, suffixes) ? selfDnsName : null,
    suffixes,
    certDomains: Array.isArray(reportedCertDomains)
      ? reportedCertDomains
          .filter((name): name is string => typeof name === "string")
          .map(normalizeDnsName)
          .filter((name) => name.length > 0)
      : null,
  };
}

/** Tailnet names from the local node; the SaaS suffixes alone when `tailscale` is missing or fails. */
export function readTailnetNames(): TailnetNames {
  let output: string;
  try {
    output = execFileSync(tailscaleBinary(), ["status", "--json"], {
      encoding: "utf-8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 10_000,
    });
  } catch {
    return SAAS_ONLY;
  }
  return tailnetNamesFromStatus(output);
}
