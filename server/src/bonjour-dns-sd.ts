import { spawn, spawnSync } from "node:child_process";
import { networkInterfaces, type NetworkInterfaceInfo } from "node:os";
import {
  BonjourAdvertiser,
  buildBonjourServiceName,
  buildBonjourTxtRecord,
  isBonjourEnabled,
  OPPI_BONJOUR_SERVICE_TYPE,
  type BonjourAdvertisementHandle,
  type BonjourAdvertiseInput,
  type BonjourPublisher,
} from "./bonjour-advertiser.js";
import { createLogger } from "./logger.js";
import { isWildcardBindHost, normalizeBindHost } from "./network-listeners.js";
import { isLoopbackHostname } from "./shared/loopback-host.js";
import { readCertificateFingerprint } from "./tls.js";

const log = createLogger({ base: { component: "server" } });

function isIPv4Address(host: string): boolean {
  return /^\d{1,3}(\.\d{1,3}){3}$/.test(host);
}

function firstLanIPv4Address(
  interfaces: NodeJS.Dict<NetworkInterfaceInfo[]> = networkInterfaces(),
): string | null {
  for (const entries of Object.values(interfaces)) {
    if (!entries) continue;
    for (const entry of entries) {
      if (entry.family !== "IPv4") continue;
      if (entry.internal) continue;
      if (entry.address.startsWith("169.254.")) continue;
      return entry.address;
    }
  }
  return null;
}

export function resolveBonjourLanHost(
  bindHost: string,
  interfaces: NodeJS.Dict<NetworkInterfaceInfo[]> = networkInterfaces(),
): string | null {
  const normalizedHost = normalizeBindHost(bindHost);
  if (!normalizedHost || isLoopbackHostname(normalizedHost)) {
    return null;
  }

  if (!isWildcardBindHost(normalizedHost) && isIPv4Address(normalizedHost)) {
    return normalizedHost;
  }

  return firstLanIPv4Address(interfaces);
}

export function buildDnsSdAdvertiseArgs(input: BonjourAdvertiseInput): string[] {
  const txtEntries = Object.entries(input.txt)
    .filter(([, value]) => typeof value === "string" && value.length > 0)
    .map(([key, value]) => `${key}=${value}`);

  return ["-R", input.serviceName, input.serviceType, "local", String(input.port), ...txtEntries];
}

export function isDnsSdAvailable(): boolean {
  const result = spawnSync("dns-sd", ["-h"], {
    stdio: ["ignore", "ignore", "ignore"],
  });

  if (result.error) {
    const error = result.error as NodeJS.ErrnoException;
    if (error.code === "ENOENT") {
      return false;
    }
  }

  return true;
}

class DnsSdAdvertisementHandle implements BonjourAdvertisementHandle {
  constructor(private readonly stopFn: () => void) {}

  stop(): void {
    this.stopFn();
  }
}

export class DnsSdBonjourPublisher implements BonjourPublisher {
  advertise(input: BonjourAdvertiseInput): BonjourAdvertisementHandle {
    const args = buildDnsSdAdvertiseArgs(input);
    const child = spawn("dns-sd", args, {
      stdio: ["ignore", "ignore", "pipe"],
    });

    child.stderr?.on("data", () => {
      // Intentionally ignore noisy stderr from dns-sd. The server already
      // logs explicit start/stop lifecycle events.
    });

    return new DnsSdAdvertisementHandle(() => {
      if (!child.killed) {
        child.kill("SIGTERM");
      }
    });
  }
}

export interface StartBonjourAdvertisementInput {
  host: string | undefined;
  port: number;
  identityFingerprint: string;
  transportCertPath?: string;
}

export class BonjourAdvertisement {
  private advertiser: BonjourAdvertiser | null = null;

  start(input: StartBonjourAdvertisementInput): void {
    if (!isBonjourEnabled()) {
      return;
    }

    if (!isDnsSdAvailable()) {
      log.warn("bonjour.skipped", {
        reason: "dns_sd_unavailable",
      });
      return;
    }

    // Bonjour advertises a local-network address, which only an explicit host serves.
    if (input.host === undefined) {
      log.info("bonjour.skipped", { reason: "no_lan_listener" });
      return;
    }
    const normalizedBindHost = normalizeBindHost(input.host);
    if (isLoopbackHostname(normalizedBindHost)) {
      log.warn("bonjour.skipped", {
        reason: "loopback_bind_host",
        host: input.host,
      });
      return;
    }

    const lanHost = resolveBonjourLanHost(input.host);
    if (!lanHost) {
      log.warn("bonjour.skipped", {
        reason: "no_lan_ipv4",
      });
      return;
    }

    const serviceName = buildBonjourServiceName(input.identityFingerprint);

    const tlsCertFingerprint = input.transportCertPath
      ? readCertificateFingerprint(input.transportCertPath)
      : undefined;

    const txt = buildBonjourTxtRecord({
      serverFingerprint: input.identityFingerprint,
      tlsCertFingerprint,
      lanHost,
      port: input.port,
    });

    if (!this.advertiser) {
      this.advertiser = new BonjourAdvertiser(new DnsSdBonjourPublisher());
    }

    this.advertiser.start({
      serviceType: OPPI_BONJOUR_SERVICE_TYPE,
      serviceName,
      port: input.port,
      txt,
    });

    log.info("bonjour.advertising", {
      serviceName,
      host: lanHost,
      port: input.port,
    });
  }

  stop(): void {
    this.advertiser?.stop();
    this.advertiser = null;
  }
}
