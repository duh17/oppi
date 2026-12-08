/**
 * What this server's host offers beside Oppi, for `/server/info` `capabilities.host`: QEMU, which a
 * sandbox workspace boots its VM with, and whether a paired device can reach a login shell there
 * (`terminal.hostShell`).
 *
 * QEMU is probed, never configured; the shell comes from the owner's config because a probe cannot
 * answer whether a device reaches it. `/server/info` never waits for the probe: it answers with the
 * last read (no `host` before the first one) and starts the next, so a change on the host shows at
 * the next read. A probe that cannot tell counts as having the facility, so a slow or broken probe
 * never hides a surface that works.
 */
import { execFile } from "node:child_process";

import { createLogger } from "./logger.js";

const log = createLogger({ base: { component: "host_facilities" } });

export interface HostFacilities {
  sandbox: boolean;
}

/**
 * `capabilities.host` as `/server/info` sends it: the probed facilities and the shell a paired
 * device's folder terminal may reach (`terminal.hostShell`). `sandbox` comes from the probe;
 * `shell` from the owner's config, which a probe cannot answer.
 */
export interface HostCapabilities extends HostFacilities {
  version: 1;
  /** A login shell on this host a device's folder terminal can reach. */
  shell: boolean;
}

/** One probe spawn's limit: a QEMU that hangs on `--version` is not waited on. */
const PROBE_TIMEOUT_MS = 5_000;

/** The QEMU binaries a sandbox VM boots with: Apple Silicon first, then Intel. */
const QEMU_BINARIES = ["qemu-system-aarch64", "qemu-system-x86_64"];

/** Whether `command --version` runs: `missing` only when no such command exists. */
function runs(command: string): Promise<"installed" | "missing" | "unknown"> {
  return new Promise((resolve) => {
    execFile(command, ["--version"], { timeout: PROBE_TIMEOUT_MS }, (error) => {
      if (!error) resolve("installed");
      else resolve((error as NodeJS.ErrnoException).code === "ENOENT" ? "missing" : "unknown");
    });
  });
}

/** QEMU on this host: `missing` only when no QEMU binary is on PATH; a failed run is `unknown`. */
export async function probeQemu(): Promise<"installed" | "missing" | "unknown"> {
  let answer: "missing" | "unknown" = "missing";
  for (const binary of QEMU_BINARIES) {
    const result = await runs(binary);
    if (result === "installed") return result;
    if (result === "unknown") answer = result;
  }
  return answer;
}

export type HostFacilityProbes = { [K in keyof HostFacilities]: () => Promise<boolean> };

/** The probes of this host. A QEMU that does not answer counts as present. */
export function hostFacilityProbes(): HostFacilityProbes {
  return { sandbox: async () => (await probeQemu()) !== "missing" };
}

/**
 * The host's facilities as last read. `current()` answers at once and starts a read unless one is
 * running; a probe that throws counts as having the facility.
 */
export class HostFacilityReader {
  private last: HostFacilities | undefined;
  private reading: Promise<void> | undefined;

  constructor(private readonly probes: HostFacilityProbes = hostFacilityProbes()) {}

  current(): HostFacilities | undefined {
    void this.refresh();
    return this.last;
  }

  /** Reads the host now, joining a read already running. */
  refresh(): Promise<void> {
    this.reading ??= this.read().finally(() => {
      this.reading = undefined;
    });
    return this.reading;
  }

  private async read(): Promise<void> {
    const sandbox = await this.probes.sandbox().catch((error: unknown) => {
      log.warn("host_facilities.probe_failed", { facility: "sandbox", error: String(error) });
      return true;
    });
    this.last = { sandbox };
  }
}
