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
}

const SAAS_ONLY: TailnetNames = { selfDnsName: null, suffixes: TAILSCALE_SAAS_SUFFIXES };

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

/** Tailnet names from `tailscale status --json` output; the SaaS suffixes alone when it is unusable. */
export function tailnetNamesFromStatus(json: string): TailnetNames {
  let status: {
    Self?: { DNSName?: unknown };
    CurrentTailnet?: { MagicDNSSuffix?: unknown; MagicDNSEnabled?: unknown };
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
  return {
    selfDnsName: isTailnetHostname(selfDnsName, suffixes) ? selfDnsName : null,
    suffixes,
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
