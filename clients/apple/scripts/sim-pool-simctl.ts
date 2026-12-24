export type SimulatorDevice = {
  udid: string;
  name: string;
  state: string;
  isAvailable: boolean;
  deviceTypeIdentifier: string;
  runtime: string;
  /** CoreSimulator's last boot or shutdown (`lastUsedAt`), as ISO 8601; absent until the device is used once. */
  lastUsedAt?: string;
  /** Bytes in the device's `data` directory (`dataPathSize`); 0 when simctl did not report one. */
  dataPathSize: number;
};

export type SimulatorRuntime = {
  identifier: string;
  platform: string;
  isAvailable: boolean;
  version: string;
  buildversion: string;
  name: string;
  bundlePath: string;
  runtimeRoot: string;
  isInternal?: boolean;
};

export function parseDevicesJson(raw: string): SimulatorDevice[] {
  const data = JSON.parse(raw) as { devices?: Record<string, Array<Record<string, unknown>>> };
  const devices: SimulatorDevice[] = [];
  for (const [runtime, list] of Object.entries(data.devices ?? {})) {
    for (const device of list) {
      const lastUsedAt = typeof device.lastUsedAt === "string" ? device.lastUsedAt.trim() : "";
      const dataPathSize = Number(device.dataPathSize);
      devices.push({
        udid: String(device.udid ?? ""),
        name: String(device.name ?? ""),
        state: String(device.state ?? ""),
        isAvailable: Boolean(device.isAvailable),
        deviceTypeIdentifier: String(device.deviceTypeIdentifier ?? ""),
        runtime,
        ...(lastUsedAt ? { lastUsedAt } : {}),
        dataPathSize: Number.isFinite(dataPathSize) && dataPathSize > 0 ? dataPathSize : 0,
      });
    }
  }
  return devices;
}

export function parseRuntimesJson(raw: string): SimulatorRuntime[] {
  const data = JSON.parse(raw) as { runtimes?: Array<Record<string, unknown>> };
  return (data.runtimes ?? []).map((runtime) => ({
    identifier: String(runtime.identifier ?? ""),
    platform: String(runtime.platform ?? ""),
    isAvailable: Boolean(runtime.isAvailable),
    version: String(runtime.version ?? "0"),
    buildversion: String(runtime.buildversion ?? ""),
    name: String(runtime.name ?? ""),
    bundlePath: String(runtime.bundlePath ?? ""),
    runtimeRoot: String(runtime.runtimeRoot ?? ""),
    isInternal: Boolean(runtime.isInternal),
  }));
}

function versionKey(runtime: SimulatorRuntime): [number, number, number, string] {
  const parts = runtime.version.split(".").map((part) => {
    const value = Number(part);
    return Number.isFinite(value) ? value : 0;
  });
  return [parts[0] ?? 0, parts[1] ?? 0, parts[2] ?? 0, runtime.buildversion];
}

export function isBetaRuntime(runtime: SimulatorRuntime): boolean {
  const build = runtime.buildversion.trim();
  if (/[a-z]$/.test(build)) {
    return true;
  }
  if (runtime.isInternal) {
    return true;
  }
  const text = `${runtime.name} ${runtime.bundlePath} ${runtime.runtimeRoot}`;
  return /(?:\bbeta\b|\bseed\b|release candidate|\brc\b)/i.test(text);
}

export function selectIosRuntime(
  runtimes: SimulatorRuntime[],
  policy: "latest" | "latest-stable",
): string | { error: string } {
  const ios = runtimes.filter((runtime) => runtime.platform === "iOS" && runtime.isAvailable);
  if (ios.length === 0) {
    return { error: `no available iOS runtime found for OPPI_SIM_RUNTIME_POLICY=${policy}` };
  }
  const candidates = policy === "latest-stable" ? ios.filter((runtime) => !isBetaRuntime(runtime)) : ios;
  if (candidates.length === 0) {
    return { error: `no available iOS runtime found for OPPI_SIM_RUNTIME_POLICY=${policy}` };
  }
  candidates.sort((left, right) => {
    const a = versionKey(left);
    const b = versionKey(right);
    if (a[0] !== b[0]) return a[0] - b[0];
    if (a[1] !== b[1]) return a[1] - b[1];
    if (a[2] !== b[2]) return a[2] - b[2];
    return a[3] < b[3] ? -1 : a[3] > b[3] ? 1 : 0;
  });
  return candidates[candidates.length - 1].identifier;
}

/**
 * Starts the line sim-pool prints when a run ends for want of a working simulator: none was free, one did not boot
 * (at first, or again after a hang), or xcodebuild stalled on it before it opened the project.
 */
export const NO_SIMULATOR_LINE = "[sim-pool] no working simulator: ";

/** OPPI_SIM_POOL_NAME gives a run simulators of its own beside the machine's pool (scripts/app-run-job.sh). */
export function poolDeviceName(slot: number): string {
  return `${process.env.OPPI_SIM_POOL_NAME ?? "Oppi-Pool"}-${slot}`;
}

export function findMatchingPoolDevice(
  devices: SimulatorDevice[],
  slot: number,
  runtime: string,
  deviceType: string,
): { match?: SimulatorDevice; mismatches: SimulatorDevice[] } {
  const name = poolDeviceName(slot);
  const mismatches: SimulatorDevice[] = [];
  for (const device of devices) {
    if (device.name !== name || !device.isAvailable) {
      continue;
    }
    if (device.runtime === runtime && device.deviceTypeIdentifier === deviceType) {
      return { match: device, mismatches };
    }
    mismatches.push(device);
  }
  return { mismatches };
}

export function shouldSkipPoolSlot(found: {
  match?: SimulatorDevice;
  mismatches: SimulatorDevice[];
}): boolean {
  return found.match == null && found.mismatches.length > 0;
}

// Order in which to try slots: a matching simulator that is already booted, then a
// matching one that is shut down, then the rest. Each group keeps the caller's slot
// order. Booted first because the booted ceiling (OPPI_SIM_POOL_MAX_BOOTED) is below
// the slot count: taking a cold low slot while a higher one idles booted would shut
// one simulator down only to boot another. Only the order changes: the slot lock
// still decides whether a run may use a slot.
export function preferredAcquireSlots(
  slots: number[],
  devices: SimulatorDevice[],
  runtime: string,
  deviceType: string,
): number[] {
  const booted: number[] = [];
  const matching: number[] = [];
  const fallback: number[] = [];
  for (const slot of slots) {
    const match = findMatchingPoolDevice(devices, slot, runtime, deviceType).match;
    if (match && (match.state === "Booted" || match.state === "Booting")) {
      booted.push(slot);
    } else if (match) {
      matching.push(slot);
    } else {
      fallback.push(slot);
    }
  }
  return [...booted, ...matching, ...fallback];
}

export function deviceState(devices: SimulatorDevice[], udid: string): string | undefined {
  return devices.find((device) => device.udid === udid)?.state;
}

export function resultBundlePathForAttempt(path: string, attemptIndex: number): string {
  if (attemptIndex === 0) {
    return path;
  }
  if (path.endsWith(".xcresult")) {
    return `${path.slice(0, -".xcresult".length)}-retry${attemptIndex}.xcresult`;
  }
  return `${path}-retry${attemptIndex}`;
}

export function buildAttemptCommand(attemptIndex: number, args: string[]): string[] {
  const output: string[] = [];
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === "-resultBundlePath") {
      const original = args[i + 1];
      if (original == null) {
        throw new Error("-resultBundlePath requires a path");
      }
      output.push("-resultBundlePath", resultBundlePathForAttempt(original, attemptIndex));
      i += 1;
      continue;
    }
    if (arg.startsWith("-resultBundlePath=")) {
      const original = arg.slice("-resultBundlePath=".length);
      output.push(`-resultBundlePath=${resultBundlePathForAttempt(original, attemptIndex)}`);
      continue;
    }
    output.push(arg);
  }
  return output;
}

/**
 * `simctl boot` (and `spawn`) turn the caller's `SIMCTL_CHILD_*` variables into
 * device-level launchd environment that survives until the next shutdown. E2E
 * lanes export `SIMCTL_CHILD_PI_E2E_INVITE_URL` and friends for the app they
 * launch; if such a lane is the one that boots the pooled device, every later
 * run on that slot, unit tests included, inherits them and the app starts in
 * E2E mode. Pool-managed simctl processes never receive the caller's
 * `SIMCTL_CHILD_*`; xcodebuild still gets them through the run command itself.
 */
export function simctlDeviceEnv(env: NodeJS.ProcessEnv): NodeJS.ProcessEnv {
  const clean: NodeJS.ProcessEnv = {};
  for (const [key, value] of Object.entries(env)) {
    if (!key.startsWith("SIMCTL_CHILD_")) {
      clean[key] = value;
    }
  }
  return clean;
}

const E2E_ENV_NAME = /^(?:PI_E2E_|OPPI_E2E_|E2E_|SECOND_E2E_)/;

/**
 * Names in `env` output (one `NAME=value` per line, as printed by
 * `simctl spawn <udid> /usr/bin/env`) that only an E2E lane sets. Values are
 * not returned: invite URLs and device tokens are secrets.
 */
export function leakedE2EEnvNames(envOutput: string): string[] {
  const names = new Set<string>();
  for (const line of envOutput.split("\n")) {
    const name = line.split("=", 1)[0] ?? "";
    if (line.includes("=") && E2E_ENV_NAME.test(name)) {
      names.add(name);
    }
  }
  return [...names].sort();
}
