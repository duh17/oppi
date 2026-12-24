import { spawnSync } from "node:child_process";
import {
  closeSync,
  existsSync,
  lstatSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import {
  checkoutDerivedData,
  cloneProducts,
  selectsOnlyUiTests,
  stripUnitTestBundles,
  acquireHeavySlot,
  buildIsCurrent,
  buildKey,
  compilationCache,
  completionArgvForXctestrun,
  beginIncrementalBuild,
  forgetBuild,
  markPackagesResolved,
  packagesResolvedMarker,
  findXctestrun,
  isXcodebuild,
  planRun,
  pruneRunDirectories,
  recordBuild,
  settleIncrementalBuild,
  runDirectory,
  SLOTLESS_BUILD_DESTINATION,
  slotlessBuildSettings,
  waitForFlock,
  type HeldLock,
  type RunPlan,
} from "./sim-pool-build";
import { buildVolumeLost, buildVolumeMissing, buildVolumeOf, ensureBuildLink, isManagedBuildLink } from "./build-root";
import {
  lockPath,
  beginPublishing,
  INTERRUPTED_NOTE,
  needsCleanBoot,
  recordOwnedPgid,
  releaseReusable,
  releaseUncertain,
  tryAcquireSlot,
  type OwnedSlot,
} from "./sim-pool-lock";
import {
  buildAttemptCommand,
  deviceState,
  findMatchingPoolDevice,
  leakedE2EEnvNames,
  parseDevicesJson,
  parseRuntimesJson,
  NO_SIMULATOR_LINE,
  poolDeviceName,
  preferredAcquireSlots,
  selectIosRuntime,
  simctlDeviceEnv,
  type SimulatorDevice,
} from "./sim-pool-simctl";
import { hostCrashLine, redInLog } from "../../../scripts/gate-report";
import {
  CommandSession,
  waitExitStatus,
  type StopResult,
  type Supervised,
} from "./sim-pool-supervise";
import { readTestResults, unmatchedSelectors, untangledRunLines, xcresultTestIds, type RecordedResults } from "./unit-shards";
import {
  floatingKeyboardRemembered,
  forgetFloatingKeyboard,
  forgetPersistedWindow,
  frontBoardStorePath,
  isCompactWindow,
  isPadDeviceType,
  keyboardPreferencesPath,
  type PersistedWindow,
  readPersistedWindow,
} from "./sim-pool-window";

export class PoolError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "PoolError";
  }
}

export type VideoPolicy = "off" | "on-failure" | "always";
export type RuntimePolicy = "latest" | "latest-stable";

export type PoolConfig = {
  count: number;
  slotStart: number;
  deviceType: string;
  runtime: string;
  runtimePolicy: RuntimePolicy;
  waitSeconds: number;
  /** The wait for a machine-wide ui-suite token: OPPI_SIM_POOL_WAIT when set, else the gate wait. */
  testSlotWaitSeconds: number;
  bootTimeout: number;
  bootRetries: number;
  silenceTimeout: number;
  completionTimeout: number;
  /** Seconds after a test summary that a lingering xcodebuild may keep writing its result bundle; see bundleStillWriting. */
  resultTimeout: number;
  heartbeatInterval: number;
  hangRetries: number;
  keepBooted: boolean;
  forceCleanBoot: boolean;
  slim: boolean;
  indexStore: boolean;
  lockDir: string;
  videoPolicy: VideoPolicy;
  videoReadyTimeout: number;
  videoDir: string;
  videoName: string;
  allowSlowUnitTestScheme: boolean;
  progressPollSeconds: number;
  oppiRoot: string;
  oppiRootFromEnv: boolean;
  appleDir: string;
  buildBase: string;
  slimScript: string;
  homeDir: string;
  /** Selected device profile name, or "" for the default iPhone pool. */
  profileName: string;
  /** Slots `claim` hands out for the selected profile. */
  claimSlotStart: number;
  claimCount: number;
  /** Shut down idle pool simulators after this many minutes; 0 disables the reaper. */
  idleMinutes: number;
  /** Most recently used idle pool simulators the reaper leaves booted. */
  keepWarm: number;
  /** Booted-simulator ceiling enforced before the pool boots one; 0 disables it. */
  maxBooted: number;
  /** Highest slot number a lane may occupy; see MAX_SLOT. */
  maxSlot: number;
  /** Days a shut-down, unclaimed pool simulator may sit unused before retirement deletes it; 0 disables it. */
  retireDays: number;
  /**
   * GiB a shut-down pool simulator's data may hold before its caches are cleared; 0 disables the cap.
   * 24 leaves room for a busy slot, which holds 13-16 GiB without the caches clearing frees.
   */
  deviceCapGb: number;
};

export function die(message: string): never {
  throw new PoolError(message);
}

function parsePositiveInt(raw: string, name: string, minimum = 1): number {
  if (!/^[0-9]+$/.test(raw)) {
    die(`invalid ${name} '${raw}' (expected ${minimum === 0 ? "non-negative" : "positive"} integer)`);
  }
  const value = Number(raw);
  if (value < minimum) {
    die(`invalid ${name} '${raw}' (expected ${minimum === 0 ? "non-negative" : "positive"} integer)`);
  }
  return value;
}

/** Days and GiB take fractions, so a test can retire a device that has existed for seconds. */
function parseNonNegativeNumber(raw: string, name: string): number {
  const value = Number(raw);
  if (raw.trim() === "" || !Number.isFinite(value) || value < 0) {
    die(`invalid ${name} '${raw}' (expected a non-negative number)`);
  }
  return value;
}

/**
 * The last slot the map knows: 0-7 iPhone runs, 8-11 iPad, 12 Duo, 13 large iPad,
 * 14-19 free, and 20-57 the four claim ranges. A lane above it used to be the
 * documented trick (`OPPI_SIM_POOL_SLOT_START=71`), and each one leaves a
 * 7-13 GiB device behind that nothing retires, so it is refused: a lane of your
 * own takes a free slot inside 0-57, or claims a simulator.
 */
export const MAX_SLOT = 57;

export function normalizeVideoPolicy(raw: string): VideoPolicy {
  switch (raw) {
    case "1":
    case "true":
    case "TRUE":
    case "yes":
    case "YES":
    case "always":
      return "always";
    case "on-failure":
    case "on_failure":
    case "failure":
    case "fail":
    case "failed":
      return "on-failure";
    case "0":
    case "false":
    case "FALSE":
    case "no":
    case "NO":
    case "off":
    case "":
      return "off";
    default:
      die(`invalid simulator video policy '${raw}' (expected off, on-failure, or always)`);
  }
}

export function normalizeRuntimePolicy(raw: string): RuntimePolicy {
  switch (raw) {
    case "latest-stable":
    case "stable":
    case "latest-non-beta":
    case "non-beta":
      return "latest-stable";
    case "latest":
    case "latest-any":
    case "any":
    case "":
      return "latest";
    default:
      die(`invalid OPPI_SIM_RUNTIME_POLICY '${raw}' (expected latest-stable or latest)`);
  }
}

function gitTopLevel(cwd: string): string | null {
  const result = spawnSync("git", ["rev-parse", "--show-toplevel"], {
    cwd,
    encoding: "utf8",
  });
  if (result.status !== 0) {
    return null;
  }
  return result.stdout.trim();
}

/**
 * Named device lanes. A profile supplies defaults for device type, runtime,
 * and the dedicated slot range; explicit OPPI_SIM_DEVICE_TYPE, OPPI_SIM_RUNTIME,
 * OPPI_SIM_POOL_SLOT_START, and OPPI_SIM_POOL_COUNT still win.
 *
 * Slot map: 0-7 iPhone runs, 8-11 iPad runs, 12 Duo runs, 13 large-iPad runs.
 * `claim` hands out session-owned simulators from a separate range per profile
 * (20-27 iPhone, 30-37 Duo, 40-47 iPad, 50-57 large iPad) so a long-lived
 * claim never blocks a run lane.
 */
export type DeviceProfile = {
  deviceType: string;
  runtime: string;
  slotStart: number;
  count: number;
  claimSlotStart: number;
  claimCount: number;
};

const DEFAULT_DEVICE_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro";

export const DEVICE_PROFILES: Record<string, DeviceProfile> = {
  iphone: {
    deviceType: DEFAULT_DEVICE_TYPE,
    runtime: "",
    slotStart: 0,
    count: 8,
    claimSlotStart: 20,
    claimCount: 8,
  },
  ipad: {
    // Stands in for the iPad mini (A20 Pro) (756x1158 pt) until Xcode ships that device type; the A17 Pro is 744x1133 pt.
    deviceType: "com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro",
    runtime: "",
    slotStart: 8,
    count: 4,
    claimSlotStart: 40,
    claimCount: 8,
  },
  duo: {
    deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
    runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-1",
    slotStart: 12,
    count: 1,
    claimSlotStart: 30,
    claimCount: 8,
  },
  // The 13-inch iPad Pro (1032x1376 pt) checks the widest iPad window. iPad work otherwise targets the mini (`ipad`).
  "ipad-large": {
    deviceType: "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB",
    runtime: "",
    slotStart: 13,
    count: 1,
    claimSlotStart: 50,
    claimCount: 8,
  },
};

function lookupDeviceProfile(name: string): DeviceProfile | undefined {
  if (!name) {
    return undefined;
  }
  const profile = Object.hasOwn(DEVICE_PROFILES, name) ? DEVICE_PROFILES[name] : undefined;
  if (!profile) {
    die(`unknown device profile '${name}' (expected ${Object.keys(DEVICE_PROFILES).join(", ")})`);
  }
  return profile;
}

export function extractPoolFlags(args: string[]): { root?: string; profile?: string; rest: string[] } {
  const rest: string[] = [];
  let root: string | undefined;
  let profile: string | undefined;
  const value = (flag: string, index: number): string => {
    const next = args[index + 1];
    if (!next || next.startsWith("-")) {
      die(`${flag} requires a value`);
    }
    return next;
  };
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === "--") {
      rest.push(...args.slice(i));
      return { root, profile, rest };
    }
    if (arg === "--root" || arg === "--device-profile") {
      const parsed = value(arg, i);
      if (arg === "--root") root = parsed;
      else profile = parsed;
      i += 1;
      continue;
    }
    if (arg.startsWith("--root=") || arg.startsWith("--device-profile=")) {
      const eq = arg.indexOf("=");
      const flag = arg.slice(0, eq);
      const parsed = arg.slice(eq + 1);
      if (!parsed) {
        die(`${flag} requires a value`);
      }
      if (flag === "--root") root = parsed;
      else profile = parsed;
      continue;
    }
    rest.push(arg);
  }
  return { root, profile, rest };
}

export function normalizeOppiRoot(raw: string, cwd = process.cwd()): string {
  const resolved = resolve(cwd, raw);
  if (existsSync(join(resolved, "clients", "apple"))) {
    return resolved;
  }
  if (basename(resolved) === "apple" && existsSync(join(resolved, "project.yml"))) {
    const clients = dirname(resolved);
    if (basename(clients) === "clients") {
      return dirname(clients);
    }
  }
  return resolved;
}

const OPPI_TESTS_INFO_PLIST = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>$(DEVELOPMENT_LANGUAGE)</string>
	<key>CFBundleExecutable</key>
	<string>$(EXECUTABLE_NAME)</string>
	<key>CFBundleIdentifier</key>
	<string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$(PRODUCT_NAME)</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
</dict>
</plist>
`;

export function ensureOppiTestsInfoPlist(appleDir: string): string {
  const buildDir = join(appleDir, ".build");
  const plist = join(buildDir, "OppiTestsInfo.plist");
  if (!existsSync(plist)) {
    mkdirSync(buildDir, { recursive: true });
    writeFileSync(plist, OPPI_TESTS_INFO_PLIST);
  }
  return plist;
}

export function applyRunCheckout(config: PoolConfig): string {
  generateProject(config.appleDir);
  let current = process.cwd();
  let target = config.appleDir;
  try {
    current = canonical(current);
    target = canonical(config.appleDir);
  } catch {
    current = resolve(current);
    target = resolve(config.appleDir);
  }
  if (current !== target) {
    process.chdir(config.appleDir);
  }
  log(`[sim-pool] Apple checkout ${process.cwd()}`);
  ensureOppiTestsInfoPlist(config.appleDir);
  ensurePrebuiltFrameworks(config.appleDir);
  ensureServerDeps(config.oppiRoot);
  return process.cwd();
}

// Oppi.xcodeproj is generated, not tracked: every run regenerates it (a no-op while project.yml
// and the file list are unchanged). A --root checkout based before the script existed tracks it.
function generateProject(appleDir: string): void {
  const script = join(appleDir, "scripts", "generate-project.sh");
  if (!existsSync(script)) {
    if (!existsSync(join(appleDir, "Oppi.xcodeproj", "project.pbxproj"))) die(`Apple checkout is missing Oppi.xcodeproj: ${appleDir}`);
    return;
  }
  const result = spawnSync("/bin/bash", [script], { cwd: appleDir, stdio: ["ignore", 2, 2] });
  if (result.status !== 0) {
    die(`Oppi.xcodeproj could not be generated (${script} ${result.error?.message ?? `exited ${result.status ?? result.signal}`}); see its output above`);
  }
}

// The Oppi target's architecture-check build phase runs server/ tooling, so a fresh worktree
// without server/node_modules fails every build. The script is a ~0.1 s no-op once installed.
function ensureServerDeps(oppiRoot: string): void {
  const script = join(oppiRoot, "server", "scripts", "ensure-installed-deps.mjs");
  if (!existsSync(script)) return;
  const result = spawnSync("node", [script], { cwd: oppiRoot, stdio: ["ignore", 2, 2] });
  if (result.status !== 0) {
    die(`server dependencies are not ready (${script} ${result.error?.message ?? `exited ${result.status ?? result.signal}`}); see its output above`);
  }
}

// Xcode rejects a missing linked XCFramework while planning, before Run Script
// phases, and Vendor/ is untracked, so a fresh worktree must be hydrated before
// xcodebuild. This runs before slot acquisition so a cache miss without the
// build toolchain fails without holding a simulator. A --root checkout based
// before this script existed keeps its own Vendor/ handling.
export function ensurePrebuiltFrameworks(appleDir: string): void {
  const script = join(appleDir, "scripts", "ensure-prebuilt-frameworks.sh");
  if (!existsSync(script)) {
    log(`[sim-pool] ${script} not in this checkout; not preparing Vendor/`);
    return;
  }
  const result = spawnSync(script, [], { cwd: appleDir, stdio: ["ignore", 2, 2] });
  if (result.status !== 0) {
    const reason = result.error?.message ?? `exited ${result.status ?? result.signal}`;
    die(`prebuilt frameworks are not ready (${script} ${reason}); see its output above`);
  }
}

// Xcode caches each build description in DerivedData, diagnostics included,
// and reuses it without re-checking XCFrameworks. A pool that planned while
// Vendor/ was missing keeps failing with "There is no XCFramework found" after
// Vendor/ is filled. Drop only those descriptions, in the slot this run owns;
// Xcode re-plans and keeps compiled outputs (build.db sits outside them).
// appleDir is the physical cwd xcodebuild runs from, which its diagnostics use.
export function dropBuildDescriptionsMissingVendor(appleDir: string, derivedData: string): void {
  const descriptions = join(derivedData, "Build", "Intermediates.noindex", "XCBuildData");
  if (!existsSync(descriptions)) return;
  const diagnostic = `There is no XCFramework found at '${join(appleDir, "Vendor")}/`;
  for (const name of readdirSync(descriptions)) {
    const description = join(descriptions, name, "description.msgpack");
    if (!name.endsWith(".xcbuilddata") || !existsSync(description)) continue;
    if (!readFileSync(description).includes(diagnostic)) continue;
    rmSync(join(descriptions, name), { recursive: true, force: true });
    log(`[sim-pool] Dropped build description planned without Vendor/: ${join(descriptions, name)}`);
  }
}

/**
 * Seconds a run waits for a slot, a first-boot slot, or booted-simulator capacity when
 * OPPI_SIM_POOL_WAIT is unset. A developer's own run gives up after a minute; a gate run
 * (OPPI_SIM_POOL_GATE=1, which the pre-push hook and batch-gate.ts set for everything they
 * start) has no caller to retry it and a busy pool is not a test failure, so it queues.
 * This is the one place the gate wait is defined.
 */
export const GATE_POOL_WAIT_SECONDS = 1800;
const PLAIN_POOL_WAIT_SECONDS = 60;

function defaultWaitSeconds(env: NodeJS.ProcessEnv): string {
  return String(env.OPPI_SIM_POOL_GATE === "1" ? GATE_POOL_WAIT_SECONDS : PLAIN_POOL_WAIT_SECONDS);
}

export function loadConfig(env: NodeJS.ProcessEnv, cwd: string, scriptDir: string): PoolConfig {
  let oppiRootFromEnv = false;
  let oppiRoot = env.OPPI_ROOT ?? "";
  if (oppiRoot) {
    oppiRootFromEnv = true;
    oppiRoot = normalizeOppiRoot(oppiRoot, cwd);
  } else {
    const gitRoot = gitTopLevel(cwd);
    if (gitRoot && existsSync(join(gitRoot, "clients", "apple"))) {
      oppiRoot = gitRoot;
    } else {
      oppiRoot = join(homedir(), "workspace", "oppi");
    }
  }
  const appleDir = join(oppiRoot, "clients", "apple");
  ensureBuildLink(appleDir, env);
  const buildBase = join(appleDir, ".build");
  const profileName = env.OPPI_SIM_DEVICE_PROFILE ?? "";
  const profile = lookupDeviceProfile(profileName);
  const count = parsePositiveInt(env.OPPI_SIM_POOL_COUNT ?? String(profile?.count ?? 8), "OPPI_SIM_POOL_COUNT", 1);
  const slotStart = parsePositiveInt(
    env.OPPI_SIM_POOL_SLOT_START ?? env.OPPI_SIM_POOL_SLOT_OFFSET ?? String(profile?.slotStart ?? 0),
    "OPPI_SIM_POOL_SLOT_START",
    0,
  );
  const maxSlot = parsePositiveInt(env.OPPI_SIM_POOL_MAX_SLOT ?? String(MAX_SLOT), "OPPI_SIM_POOL_MAX_SLOT", 0);
  if (slotStart + count - 1 > maxSlot) {
    die(
      `slot range ${slotStart}-${slotStart + count - 1} exceeds OPPI_SIM_POOL_MAX_SLOT (${maxSlot}): every slot outside the map leaves another simulator behind, so a lane of its own takes a free slot inside it (14-19) or claims one with 'sim-pool.sh claim'`,
    );
  }
  return {
    count,
    slotStart,
    deviceType: env.OPPI_SIM_DEVICE_TYPE ?? profile?.deviceType ?? DEFAULT_DEVICE_TYPE,
    runtime: env.OPPI_SIM_RUNTIME ?? profile?.runtime ?? "",
    runtimePolicy: normalizeRuntimePolicy(env.OPPI_SIM_RUNTIME_POLICY ?? ""),
    waitSeconds: parsePositiveInt(env.OPPI_SIM_POOL_WAIT ?? defaultWaitSeconds(env), "OPPI_SIM_POOL_WAIT", 0),
    // A busy ui-suite token is the machine being throttled on purpose, not a full pool: every
    // holder is a running test phase that ends, so a plain run queues like a gate run instead of
    // failing after a minute and being retried into the same queue (xcode-build waits unbounded).
    testSlotWaitSeconds: parsePositiveInt(env.OPPI_SIM_POOL_WAIT ?? String(GATE_POOL_WAIT_SECONDS), "OPPI_SIM_POOL_WAIT", 0),
    bootTimeout: parsePositiveInt(env.OPPI_SIM_POOL_BOOT_TIMEOUT ?? "120", "OPPI_SIM_POOL_BOOT_TIMEOUT", 1),
    bootRetries: parsePositiveInt(env.OPPI_SIM_POOL_BOOT_RETRIES ?? "1", "OPPI_SIM_POOL_BOOT_RETRIES", 0),
    silenceTimeout: parsePositiveInt(
      env.OPPI_SIM_POOL_SILENCE_TIMEOUT ?? "180",
      "OPPI_SIM_POOL_SILENCE_TIMEOUT",
      0,
    ),
    completionTimeout: parsePositiveInt(
      env.OPPI_SIM_POOL_COMPLETION_TIMEOUT ?? "30",
      "OPPI_SIM_POOL_COMPLETION_TIMEOUT",
      0,
    ),
    resultTimeout: parsePositiveInt(
      env.OPPI_SIM_POOL_RESULT_TIMEOUT ?? String(RESULT_TIMEOUT_SECONDS),
      "OPPI_SIM_POOL_RESULT_TIMEOUT",
      1,
    ),
    heartbeatInterval: parsePositiveInt(
      env.OPPI_SIM_POOL_HEARTBEAT_INTERVAL ?? "60",
      "OPPI_SIM_POOL_HEARTBEAT_INTERVAL",
      0,
    ),
    hangRetries: parsePositiveInt(env.OPPI_SIM_POOL_HANG_RETRIES ?? "1", "OPPI_SIM_POOL_HANG_RETRIES", 0),
    keepBooted: (env.OPPI_SIM_POOL_KEEP_BOOTED ?? "1") === "1",
    forceCleanBoot: env.OPPI_SIM_POOL_FORCE_CLEAN_BOOT === "1",
    slim: (env.OPPI_SIM_SLIM ?? env.OPPI_SIM_POOL_SLIM ?? "1") === "1",
    indexStore: env.OPPI_SIM_POOL_INDEX_STORE === "1",
    lockDir: env.OPPI_SIM_POOL_LOCK_DIR ?? "/tmp/oppi-sim-pool",
    videoPolicy: normalizeVideoPolicy(env.OPPI_SIM_POOL_VIDEO_POLICY ?? env.OPPI_SIM_POOL_RECORD_VIDEO ?? "off"),
    videoReadyTimeout: parsePositiveInt(
      env.OPPI_SIM_POOL_VIDEO_READY_TIMEOUT ?? "10",
      "OPPI_SIM_POOL_VIDEO_READY_TIMEOUT",
      0,
    ),
    videoDir: env.OPPI_SIM_POOL_VIDEO_DIR ?? join(buildBase, "videos"),
    videoName: env.OPPI_SIM_POOL_VIDEO_NAME ?? "",
    allowSlowUnitTestScheme: env.OPPI_SIM_POOL_ALLOW_SLOW_UNIT_TEST_SCHEME === "1",
    progressPollSeconds: Number(env.OPPI_SIM_POOL_PROGRESS_POLL ?? "5"),
    oppiRoot,
    oppiRootFromEnv,
    appleDir,
    buildBase,
    slimScript: join(scriptDir, "sim-slim.sh"),
    homeDir: env.HOME ?? homedir(),
    profileName,
    claimSlotStart: profile?.claimSlotStart ?? 0,
    claimCount: profile?.claimCount ?? 0,
    idleMinutes: parsePositiveInt(env.OPPI_SIM_POOL_IDLE_MINUTES ?? "15", "OPPI_SIM_POOL_IDLE_MINUTES", 0),
    keepWarm: parsePositiveInt(env.OPPI_SIM_POOL_KEEP_WARM ?? "2", "OPPI_SIM_POOL_KEEP_WARM", 0),
    // Matches the 8 ui-suite slots and the default iPhone pool: a gate's 6 unit shards can run
    // beside two other test phases.
    maxBooted: parsePositiveInt(env.OPPI_SIM_POOL_MAX_BOOTED ?? "8", "OPPI_SIM_POOL_MAX_BOOTED", 0),
    maxSlot,
    retireDays: parseNonNegativeNumber(env.OPPI_SIM_POOL_RETIRE_DAYS ?? "14", "OPPI_SIM_POOL_RETIRE_DAYS"),
    // Above what a busy slot holds once its caches are cleared (13-16 GiB, most of it uuidtext,
    // which retirement keeps), so the cap catches runaway growth instead of the slots that run
    // most: a slot deleted here pays its first boot again, serialized under sim-first-boot.
    deviceCapGb: parseNonNegativeNumber(env.OPPI_SIM_POOL_DEVICE_CAP_GB ?? "24", "OPPI_SIM_POOL_DEVICE_CAP_GB"),
  };
}

export function poolSlotEnd(config: PoolConfig): number {
  return config.slotStart + config.count - 1;
}

export function poolSlotRange(config: PoolConfig): string {
  const end = poolSlotEnd(config);
  return config.slotStart === end ? String(config.slotStart) : `${config.slotStart}-${end}`;
}

export function slotNumbers(config: PoolConfig): number[] {
  const slots: number[] = [];
  for (let slot = config.slotStart; slot <= poolSlotEnd(config); slot += 1) {
    slots.push(slot);
  }
  return slots;
}

export function splitRunCommand(args: string[]): { command: string; argv: string[] } {
  if (args.length === 0) {
    die("run requires a command after --");
  }
  return { command: args[0], argv: args.slice(1) };
}

export function extractFlagValue(flag: string, args: string[]): string | undefined {
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === flag) {
      return args[i + 1];
    }
  }
  return undefined;
}

export function commandHasBuildSetting(key: string, args: string[]): boolean {
  const prefix = `${key}=`;
  return args.some((arg) => arg.startsWith(prefix));
}

export function applyPoolBuildSettings(config: PoolConfig, args: string[]): string[] {
  if (config.indexStore) {
    return [];
  }
  if (commandHasBuildSetting("COMPILER_INDEX_STORE_ENABLE", args)) {
    return [];
  }
  return ["COMPILER_INDEX_STORE_ENABLE=NO"];
}

function isTestAction(args: string[]): boolean {
  return args.some((arg) => arg === "test" || arg === "build-for-testing" || arg === "test-without-building");
}

export function hasOnlyTestingTarget(bundle: string, args: string[]): boolean {
  return args.some((arg) => arg === `-only-testing:${bundle}` || arg.startsWith(`-only-testing:${bundle}/`));
}

export function onlyTestingTargetsAre(bundle: string, args: string[]): boolean {
  let saw = false;
  for (const arg of args) {
    if (arg === `-only-testing:${bundle}` || arg.startsWith(`-only-testing:${bundle}/`)) {
      saw = true;
      continue;
    }
    if (arg.startsWith("-only-testing:")) {
      return false;
    }
  }
  return saw;
}

export function rewriteSchemeInArgs(oldScheme: string, newScheme: string, args: string[]): string[] {
  const rewritten: string[] = [];
  let previous = "";
  for (const arg of args) {
    rewritten.push(previous === "-scheme" && arg === oldScheme ? newScheme : arg);
    previous = arg;
  }
  return rewritten;
}

export function normalizeCommandArgs(config: PoolConfig, args: string[]): { args: string[]; log?: string } {
  const scheme = extractFlagValue("-scheme", args);
  if (
    !config.allowSlowUnitTestScheme &&
    isTestAction(args) &&
    scheme === "Oppi" &&
    onlyTestingTargetsAre("OppiTests", args)
  ) {
    return {
      args: rewriteSchemeInArgs("Oppi", "OppiUnitTests", args),
      log: "[sim-pool] Rewriting -scheme Oppi -> OppiUnitTests for OppiTests-only run",
    };
  }
  return { args };
}

export function validateCommandGuardrails(config: PoolConfig, args: string[]): void {
  for (const arg of args) {
    if (arg === "-destination" || arg === "-derivedDataPath") {
      die(`do not pass ${arg} — sim-pool.sh auto-injects it`);
    }
  }
  const scheme = extractFlagValue("-scheme", args);
  if (
    !config.allowSlowUnitTestScheme &&
    isTestAction(args) &&
    scheme === "Oppi" &&
    onlyTestingTargetsAre("OppiTests", args)
  ) {
    die(
      "slow unit-test invocation detected: '-scheme Oppi' still builds OppiPerfTests/OppiUITests/OppiE2ETests. Use '-scheme OppiUnitTests' for OppiTests (override with OPPI_SIM_POOL_ALLOW_SLOW_UNIT_TEST_SCHEME=1).",
    );
  }
}

export function extractCompilerLinkerErrors(logText: string): string[] {
  const lines = logText.split("\n").filter((line) =>
    /^([^:]+:[0-9]+:[0-9]+: (fatal )?error:|[ \t]*(error:|clang: error:|swiftc: error:|ld: ))/.test(line),
  );
  return [...new Set(lines)];
}

function openedXcodeProject(logText: string): boolean {
  return logText.includes("Resolve Package Graph");
}

/** `sample <pid> 3` while xcodebuild is still alive; PATH is the test stub seam. */
function sampleHungXcodebuild(pid: number): string {
  const sampled = spawnSync("sample", [String(pid), "3"], {
    encoding: "utf8",
    timeout: 15_000,
    killSignal: "SIGKILL",
  });
  const output = `${sampled.stdout ?? ""}${sampled.stderr ?? ""}`;
  if (sampled.error) {
    return `sample ${pid} 3 failed: ${sampled.error.message}\n${output}`;
  }
  if (sampled.status !== 0) {
    const why = sampled.signal ? `signal ${sampled.signal}` : `exit ${sampled.status}`;
    return `sample ${pid} 3 ${why}\n${output}`;
  }
  return output;
}

export function extractBuildTimingSummary(logText: string): string[] {
  const lines = logText.split("\n");
  const output: string[] = [];
  let capturing = false;
  let sawRow = false;
  for (const line of lines) {
    if (/^Build Timing Summary$/.test(line)) {
      capturing = true;
      output.push(line);
      continue;
    }
    if (capturing && line.trim() !== "") {
      output.push(line);
      sawRow = true;
      continue;
    }
    if (capturing && sawRow) {
      break;
    }
  }
  return output;
}

/** Newest mtime among the progress paths, in milliseconds since the epoch (0 if none exist). */
export function progressMtime(logFile: string, derivedData?: string): number {
  const paths = [logFile];
  if (derivedData) {
    paths.push(join(derivedData, "Build"), join(derivedData, "Index.noindex"), join(derivedData, "ModuleCache.noindex"));
  }
  let latest = 0;
  for (const path of paths) {
    if (!existsSync(path)) {
      continue;
    }
    const mtime = statSync(path).mtimeMs;
    if (mtime > latest) {
      latest = mtime;
    }
  }
  return latest;
}

/** `ps -o time` CPU time (`[dd-][hh:]mm:ss[.cc]`) in seconds. */
export function parseCpuTime(text: string): number {
  const [days, clock] = text.includes("-") ? text.split("-") : ["0", text];
  const parts = clock.split(":").map(Number);
  const seconds = parts.reduce((total, part) => total * 60 + part, 0);
  return Number(days) * 86400 + seconds;
}

/**
 * CPU seconds per process in the tree under rootPid, from `ps -axo pid=,ppid=,time=` text.
 * The compilers live here: SWBBuildService and swift-frontend are xcodebuild's
 * descendants, but in their own process groups.
 */
export function treeCpu(rootPid: number, psText: string): Map<number, number> {
  const rows = psText.trim().split("\n").map((line) => line.trim().split(/\s+/));
  const children = new Map<number, number[]>();
  const cpu = new Map<number, number>();
  for (const [pid, ppid, time] of rows) {
    if (!time) continue;
    cpu.set(Number(pid), parseCpuTime(time));
    children.set(Number(ppid), [...(children.get(Number(ppid)) ?? []), Number(pid)]);
  }
  const tree = new Map<number, number>();
  const queue = [rootPid];
  while (queue.length > 0) {
    const pid = queue.pop()!;
    if (tree.has(pid) || !cpu.has(pid)) continue;
    tree.set(pid, cpu.get(pid)!);
    queue.push(...(children.get(pid) ?? []));
  }
  return tree;
}

/** Share of one core the tree used between samples; exited processes drop out instead of going negative. */
export function treeCpuRate(previous: Map<number, number>, current: Map<number, number>, elapsedSeconds: number): number {
  if (elapsedSeconds <= 0) return 0;
  let used = 0;
  for (const [pid, seconds] of current) {
    used += Math.max(0, seconds - (previous.get(pid) ?? 0));
  }
  return used / elapsedSeconds;
}

/** A silent compile keeps at least this share of a core busy; a hung run sits near zero. */
export const BUILD_CPU_PROGRESS_RATE = 0.25;
/**
 * CPU alone extends a run for at most this many silence windows without log or
 * DerivedData progress (15 minutes at the 180-second default), so a spinning
 * process cannot keep a slot forever.
 */
export const CPU_ONLY_SILENCE_WINDOWS = 5;

/**
 * Undefined when ps fails or stalls; the caller keeps its previous sample instead of charging all CPU to one window.
 *
 * `OPPI_SIM_POOL_PS` replaces `/bin/ps` (same seam as `OPPI_SIM_POOL_PGREP`): the CLI tests feed
 * a CPU curve tied to the wall clock, so the detector's decisions do not depend on how much real
 * CPU a starved test host grants a spinner.
 */
function sampleTreeCpu(rootPid: number): Map<number, number> | undefined {
  const ps = spawnSync(process.env.OPPI_SIM_POOL_PS ?? "/bin/ps", ["-axo", "pid=,ppid=,time="], {
    encoding: "utf8",
    timeout: 5_000,
    killSignal: "SIGKILL",
  });
  return ps.status === 0 ? treeCpu(rootPid, ps.stdout) : undefined;
}

export function log(message: string): void {
  process.stderr.write(`${message}\n`);
}

function nowEpoch(): number {
  return Math.floor(Date.now() / 1000);
}

/**
 * True once the build has shown no progress for `timeoutSeconds`.
 *
 * Compared in milliseconds on purpose: with whole-second timestamps a
 * 1s timeout fires as soon as a second boundary passes, i.e. anywhere from one
 * poll tick to 1s after the last progress instead of after a full second.
 */
export function silenceTimedOut(nowMs: number, lastProgressMs: number, timeoutSeconds: number): boolean {
  return timeoutSeconds > 0 && nowMs - lastProgressMs >= timeoutSeconds * 1000;
}

function iso8601(epoch: number): string {
  return new Date(epoch * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function fileSize(path: string): number {
  try {
    return statSync(path).size;
  } catch {
    return 0;
  }
}

/** A running build's log, or "" once it is gone: the next poll's buildVolumeLost says why. */
function readLogText(path: string): string {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return "";
  }
}

function fileMtime(path: string): number {
  try {
    return Math.floor(statSync(path).mtimeMs / 1000);
  } catch {
    return 0;
  }
}

function requireQuiescent<T extends { stop: StopResult }>(result: T, action: string): T {
  if (!result.stop.quiescent) {
    die(`${action}: ${result.stop.note ?? "owned process group still running"}`);
  }
  return result;
}

export async function runXcrun(
  session: CommandSession,
  args: string[],
  options: { cwd?: string; env?: NodeJS.ProcessEnv } = {},
): Promise<{ code: number; stdout: string; stderr: string; stop: StopResult }> {
  const completed = await session.run("xcrun", args, {
    cwd: options.cwd,
    env: options.env,
  });
  return {
    code: completed.code,
    stdout: completed.stdout,
    stderr: completed.stderr,
    stop: completed.stop,
  };
}

export async function listDevices(session: CommandSession): Promise<SimulatorDevice[]> {
  const result = requireQuiescent(await runXcrun(session, ["simctl", "list", "devices", "-j"]), "simctl list");
  if (session.canceled) {
    die("canceled while listing simulators");
  }
  if (result.code !== 0) {
    die("failed to list simulators");
  }
  return parseDevicesJson(result.stdout);
}

export async function resolveRuntime(session: CommandSession, config: PoolConfig): Promise<string> {
  if (config.runtime) {
    return config.runtime;
  }
  const result = requireQuiescent(await runXcrun(session, ["simctl", "list", "runtimes", "-j"]), "simctl list runtimes");
  if (session.canceled) {
    die("canceled while listing simulator runtimes");
  }
  if (result.code !== 0) {
    die("failed to list simulator runtimes");
  }
  const selected = selectIosRuntime(parseRuntimesJson(result.stdout), config.runtimePolicy);
  if (typeof selected !== "string") {
    die(selected.error);
  }
  return selected;
}

/**
 * The slot's simulator, created (or replaced when its runtime or device type differs) when missing.
 * `created` means the device has never booted: its first boot migrates data for about two minutes,
 * which `prepareSimulator` does under the machine-wide `sim-first-boot` slot.
 */
export async function ensureSim(
  session: CommandSession,
  config: PoolConfig,
  slot: number,
): Promise<{ udid: string; created: boolean }> {
  const runtime = await resolveRuntime(session, config);
  const devices = await listDevices(session);
  const found = findMatchingPoolDevice(devices, slot, runtime, config.deviceType);
  if (found.match) {
    return { udid: found.match.udid, created: false };
  }
  for (const device of found.mismatches) {
    log(
      `[sim-pool] Replacing ${poolDeviceName(slot)} ${device.udid} (runtime=${device.runtime} device=${device.deviceTypeIdentifier}) to match runtime=${runtime} device=${config.deviceType}`,
    );
    await runSimctl(session, ["shutdown", device.udid], "simctl shutdown");
    await runSimctl(session, ["delete", device.udid], "simctl delete");
  }
  log(`[sim-pool] Creating simulator: ${poolDeviceName(slot)}`);
  const created = requireQuiescent(
    await runXcrun(session, ["simctl", "create", poolDeviceName(slot), config.deviceType, runtime]),
    "simctl create",
  );
  if (session.canceled) {
    die("canceled while creating simulator");
  }
  if (created.code !== 0) {
    die(`failed to create simulator: ${created.stderr.trim()}`);
  }
  return { udid: created.stdout.trim(), created: true };
}

/**
 * Names of E2E-only variables in the booted device's launchd environment.
 * `simctl getenv` cannot enumerate, so run `env` inside the device. Fail
 * closed: if the probe itself fails the slot is treated as contaminated and
 * recycled rather than trusted.
 */
async function leakedDeviceE2EEnv(session: CommandSession, udid: string): Promise<string[]> {
  const result = requireQuiescent(
    await runXcrun(session, ["simctl", "spawn", udid, "/usr/bin/env"], { env: simctlDeviceEnv(process.env) }),
    "simctl spawn env",
  );
  if (session.canceled) {
    die("canceled while probing simulator environment");
  }
  if (result.code !== 0) {
    return ["<env probe failed>"];
  }
  return leakedE2EEnvNames(result.stdout);
}

async function waitForBootReady(
  session: CommandSession,
  config: PoolConfig,
  udid: string,
): Promise<{ status: number; stop: StopResult }> {
  const spawned = await session.spawn("xcrun", ["simctl", "bootstatus", udid, "-b"]);
  if (!spawned.ok) {
    return {
      status: 127,
      stop: spawned.stop ?? { quiescent: true, note: spawned.reason },
    };
  }
  const completed = await session.complete(spawned.owned, { timeoutMs: config.bootTimeout * 1000 });
  if (!completed.stop.quiescent) {
    return { status: 1, stop: completed.stop };
  }
  if (completed.timedOut) {
    return { status: 124, stop: completed.stop };
  }
  return { status: waitExitStatus(completed.wait), stop: completed.stop };
}

async function waitForBootReadyWithRetries(session: CommandSession, config: PoolConfig, udid: string): Promise<boolean> {
  let attempt = 0;
  while (true) {
    if (session.canceled) {
      return false;
    }
    const result = await waitForBootReady(session, config, udid);
    if (!result.stop.quiescent) {
      die(result.stop.note ?? "bootstatus did not prove process-group quiescence");
    }
    if (result.status === 0) {
      return true;
    }
    if (attempt >= config.bootRetries) {
      return false;
    }
    attempt += 1;
    log(
      `[sim-pool] Simulator is still starting after ${config.bootTimeout}s; continuing readiness wait ${attempt + 1}/${config.bootRetries + 1}`,
    );
  }
}

async function slimSimulator(session: CommandSession, config: PoolConfig, udid: string): Promise<StopResult> {
  if (!config.slim) {
    return { quiescent: true };
  }
  const spawned = await session.spawn("bash", [
    config.slimScript,
    "apply",
    udid,
  ], {
    // sim-slim.sh reboots the device; keep the caller's SIMCTL_CHILD_* out of it.
    env: {
      ...simctlDeviceEnv(process.env),
      OPPI_SIM_POOL_BOOT_TIMEOUT: String(config.bootTimeout),
      OPPI_SIM_POOL_BOOT_RETRIES: String(config.bootRetries),
    },
  });
  if (!spawned.ok) {
    if (spawned.stop && !spawned.stop.quiescent) {
      return spawned.stop;
    }
    die(spawned.reason);
  }
  const completed = await session.complete(spawned.owned);
  if (completed.stderr) {
    process.stderr.write(completed.stderr);
  }
  if (!completed.stop.quiescent) {
    return completed.stop;
  }
  if (waitExitStatus(completed.wait) !== 0) {
    die(`sim-slim apply failed for ${udid}`);
  }
  return completed.stop;
}

function simctlAlreadyInRequestedState(args: string[], stderr: string): boolean {
  const verb = args[0];
  if (verb === "shutdown" && /current state:\s*Shutdown/i.test(stderr)) {
    return true;
  }
  if (verb === "boot" && /current state:\s*Booted/i.test(stderr)) {
    return true;
  }
  return false;
}

async function runSimctl(session: CommandSession, args: string[], action: string): Promise<void> {
  if (session.canceled) {
    die(`canceled before ${action}`);
  }
  const result = requireQuiescent(
    await runXcrun(session, ["simctl", ...args], { env: simctlDeviceEnv(process.env) }),
    action,
  );
  if (session.canceled) {
    die(`canceled during ${action}`);
  }
  if (result.code === 0 || simctlAlreadyInRequestedState(args, result.stderr)) {
    return;
  }
  die(`${action} failed: ${result.stderr.trim() || result.stdout.trim() || `exit ${result.code}`}`);
}

/** The compact window an iPad slot remembers for the app, if it does (see sim-pool-window.ts). */
function compactRememberedWindow(config: PoolConfig, udid: string): PersistedWindow | undefined {
  if (!isPadDeviceType(config.deviceType)) {
    return undefined;
  }
  const window = readPersistedWindow(frontBoardStorePath(config.homeDir, udid), APP_BUNDLE_ID);
  return window && isCompactWindow(window) ? window : undefined;
}

/** Whether an iPad slot's keyboard preferences remember a floating keyboard (see sim-pool-window.ts). */
function remembersFloatingKeyboard(config: PoolConfig, udid: string): boolean {
  return isPadDeviceType(config.deviceType) && floatingKeyboardRemembered(keyboardPreferencesPath(config.homeDir, udid));
}

/** Run on a shut-down iPad slot just before its boot, so the app opens at full size with a docked keyboard whatever the last run left. */
function forgetPersistedSlotState(config: PoolConfig, udid: string): void {
  if (!isPadDeviceType(config.deviceType)) {
    return;
  }
  if (forgetPersistedWindow(frontBoardStorePath(config.homeDir, udid), APP_BUNDLE_ID)) {
    log(`[sim-pool] Forgot the app's remembered window on ${udid}; it opens full size`);
  }
  if (forgetFloatingKeyboard(keyboardPreferencesPath(config.homeDir, udid))) {
    log(`[sim-pool] Forgot the floating keyboard on ${udid}; it opens docked`);
  }
}

/**
 * `beforeBoot(wait)` runs right before a non-recovery `simctl boot` (recovery reboots
 * a device that was already booted). The lifecycle uses it to stay under the
 * booted-simulator ceiling: `wait` true blocks until a simulator may boot (or fails);
 * false only reports whether one may boot now.
 *
 * A first boot (`firstBoot`: a newly created device; always true for `recovery`, whose erase makes
 * the next boot a first boot again) takes the machine-wide `sim-first-boot` slot for the boot, the
 * readiness wait, and slimming: a new device migrates its data for about two minutes and pushes
 * the load average past 100, so those run one at a time. The slot is taken after the capacity wait
 * (a run waiting for capacity does not block other first boots), and capacity is re-checked
 * without waiting once the slot is held, since a slot wait can outlast free capacity.
 * The wait for the slot is bounded by OPPI_SIM_POOL_WAIT.
 */
export async function prepareSimulator(
  session: CommandSession,
  config: PoolConfig,
  udid: string,
  mode: "normal" | "recovery",
  beforeBoot?: (wait: boolean) => Promise<boolean>,
  /** The slot's last run was interrupted (see INTERRUPTED_NOTE): boot the device fresh. */
  cleanBoot = false,
  firstBoot = false,
): Promise<void> {
  if (mode === "recovery") {
    // Erase is for a device that hung or is corrupt, never a way to reclaim disk or reset state
    // (delete the symbolication cache instead, see shutdownPoolSlot in sim-pool-lifecycle.ts). It costs a lot: the device
    // loses sim-slim's launchd overrides, so PosterBoard and the other disabled daemons come back, and
    // its next boot is a first boot (about two minutes of migration, machine load past 100).
    // Template-clone recovery would replace this block: `simctl delete` this device, then
    // `simctl clone <slimmed, booted-once, shut-down golden device for this profile> <pool name>`.
    log(
      `[sim-pool] WARNING: Recovery is ERASING simulator ${udid}: all its data is lost, sim-slim's disabled daemons come back, ` +
        "and its next boot is a first boot (about two minutes of load). Erase is for a hung or corrupt device only.",
    );
    await runSimctl(session, ["shutdown", udid], "simctl shutdown");
    await runSimctl(session, ["erase", udid], "simctl erase");
  } else if (config.forceCleanBoot || cleanBoot) {
    log(`[sim-pool] Preparing clean simulator boot for ${udid}${cleanBoot ? " (its last run was interrupted)" : ""}`);
    await runSimctl(session, ["shutdown", udid], "simctl shutdown");
  } else {
    const devices = await listDevices(session);
    if (deviceState(devices, udid) === "Booted") {
      log(`[sim-pool] Reusing already-booted simulator ${udid}`);
      if (await waitForBootReadyWithRetries(session, config, udid)) {
        const leaked = await leakedDeviceE2EEnv(session, udid);
        const compact = compactRememberedWindow(config, udid);
        const floatingKeyboard = remembersFloatingKeyboard(config, udid);
        if (leaked.length === 0 && !compact && !floatingKeyboard) {
          const slim = await slimSimulator(session, config, udid);
          if (!slim.quiescent) {
            die(slim.note ?? "slim did not reach quiescence");
          }
          return;
        }
        if (compact) {
          log(
            `[sim-pool] Simulator ${udid} remembers a ${compact.width}x${compact.height} floating window for the app (display ${compact.displayWidth}x${compact.displayHeight}); recycling it so this run opens full size`,
          );
        } else if (floatingKeyboard) {
          log(`[sim-pool] Simulator ${udid} remembers a floating keyboard; recycling it so this run finds a docked one`);
        } else {
          log(
            `[sim-pool] Simulator ${udid} carries leaked E2E device environment (${leaked.join(", ")}); recycling it so this run does not start the app in E2E mode`,
          );
        }
      } else {
        log(`[sim-pool] Booted simulator was not ready; recycling ${udid}`);
      }
      await runSimctl(session, ["shutdown", udid], "simctl shutdown");
    } else {
      log(`[sim-pool] Preparing simulator boot for ${udid}`);
      await runSimctl(session, ["shutdown", udid], "simctl shutdown");
    }
  }
  let gate: HeldLock | undefined;
  try {
    while (true) {
      if (mode === "normal" && beforeBoot) {
        await beforeBoot(true);
      }
      if (mode !== "recovery" && !firstBoot) {
        break;
      }
      gate ??= await takeFirstBootGate(session, config);
      if (mode !== "normal" || !beforeBoot || (await beforeBoot(false))) {
        break;
      }
      // Capacity filled while this run waited for the slot: give the slot back and wait for capacity.
      gate.release();
      gate = undefined;
    }
    forgetPersistedSlotState(config, udid);
    await runSimctl(session, ["boot", udid], "simctl boot");
    if (!(await waitForBootReadyWithRetries(session, config, udid))) {
      die(
        session.canceled
          ? "canceled while waiting for boot-ready"
          : `simulator ${udid} failed to reach boot-ready state after ${config.bootRetries + 1} readiness waits of ${config.bootTimeout}s`,
      );
    }
    const slim = await slimSimulator(session, config, udid);
    if (!slim.quiescent) {
      die(slim.note ?? "slim did not reach quiescence");
    }
  } finally {
    gate?.release();
  }
}

/**
 * Take a machine-wide heavy.sh slot of `heavyClass`, waiting at most `waitSeconds` and logging the wait. Dies when the wait times out, the run is canceled, or the caller is gone.
 * `heldEnv` is what a child must carry so a nested heavy.sh of the class does not wait on us; an
 * ancestor that already holds the class (OPPI_HEAVY_HELD) leaves no lock of ours to release.
 */
async function takeHeavyGate(
  session: CommandSession,
  config: PoolConfig,
  heavyClass: Parameters<typeof acquireHeavySlot>[0],
  purpose: string,
  waitSeconds: number,
  skipLoadAdmission = false,
): Promise<{ lock: HeldLock; heldEnv: string; waitedSeconds: number }> {
  let heavy: Awaited<ReturnType<typeof acquireHeavySlot>>;
  try {
    heavy = await acquireHeavySlot(heavyClass, process.env, session, log, waitSeconds * 1000, skipLoadAdmission);
  } catch (error) {
    return die(`${error instanceof Error ? error.message : String(error)} (OPPI_SIM_POOL_WAIT=${waitSeconds})`);
  }
  if (!heavy) {
    return die(session.canceled ? `canceled while waiting for the ${heavyClass} slot` : `caller is gone; not ${purpose}`);
  }
  if (heavy.waitedSeconds > 0) {
    log(`[sim-pool] waited ${heavy.waitedSeconds}s for the machine-wide ${heavyClass} slot`);
  }
  return { lock: heavy.lock ?? { path: "", release: () => {} }, heldEnv: heavy.heldEnv, waitedSeconds: heavy.waitedSeconds };
}

async function takeFirstBootGate(session: CommandSession, config: PoolConfig): Promise<HeldLock> {
  // Taken while holding a simulator slot (and, for a test run, its ui-suite token, where load
  // admission happened): waiting for the load here would hold both idle.
  return (await takeHeavyGate(session, config, "sim-first-boot", "booting a new simulator", config.waitSeconds, true)).lock;
}

/** The app the pool resets between runs (project.yml `Oppi` target; sim-pool-ops.test.ts checks they agree). */
export const APP_BUNDLE_ID = "dev.chenda.Oppi";

/**
 * Drops everything a previous run left in a leased slot: the app, its data container (defaults, drafts,
 * `lastSeenVersion`, app-group data), its privacy decisions, and the simulator keychain (paired servers and
 * tokens). Uninstalling forgets the microphone decision, so a fresh install would put the system
 * "Oppi Would Like to Access the Microphone" alert over whatever the run shows first (UIValidate dumps
 * and the UI fixtures that touch dictation). The UI tests that meet that alert answer "Don't Allow", so
 * the reset records that same answer: microphone denied, no prompt. Notification and speech prompts
 * cannot be preset through `simctl privacy`; the tests that reach them dismiss them. A
 * killed or older run's state must not reach this run (the app dials stored servers at launch, and a stale
 * `lastSeenVersion` puts a What's New sheet over the UI). `xcodebuild test-without-building` installs the
 * app again; the booted simulator, its installed runtime and the other apps stay. Uninstalling an app that is
 * not installed succeeds.
 */
export async function resetSlotAppState(session: CommandSession, udid: string): Promise<void> {
  await runSimctl(session, ["uninstall", udid, APP_BUNDLE_ID], "simctl uninstall");
  await runSimctl(session, ["keychain", udid, "reset"], "simctl keychain reset");
  await runSimctl(session, ["privacy", udid, "revoke", "microphone", APP_BUNDLE_ID], "simctl privacy revoke microphone");
}

async function acquireRunSlot(
  config: PoolConfig,
  argv: string[],
  session: CommandSession,
): Promise<{ owned: OwnedSlot; cleanBoot: boolean }> {
  const deadline = Date.now() + config.waitSeconds * 1000;
  let announced = false;
  const runtime = await resolveRuntime(session, config);
  while (true) {
    if (session.canceled) {
      die("canceled while waiting for a simulator slot");
    }
    const devices = await listDevices(session);
    for (const slot of preferredAcquireSlots(slotNumbers(config), devices, runtime, config.deviceType)) {
      if (session.canceled) {
        die("canceled while waiting for a simulator slot");
      }
      const result = tryAcquireSlot({ lockDir: config.lockDir, slot, argv });
      if (result.ok) {
        return { owned: result.owned, cleanBoot: needsCleanBoot(result.previous) };
      }
    }
    if (Date.now() >= deadline) {
      die(
        `all ${config.count} simulator slots (slots ${poolSlotRange(config)}) are busy or quarantined (waited ${config.waitSeconds}s)`,
      );
    }
    if (!announced) {
      log(
        `[sim-pool] All ${config.count} slots (slots ${poolSlotRange(config)}) busy, waiting up to ${config.waitSeconds}s...`,
      );
      announced = true;
    }
    await session.waitWhileIdle(3000);
  }
}

type ArtifactInput = {
  artifactPath: string;
  scope: "attempt" | "final";
  startedAt: number;
  endedAt: number;
  attemptNumber: number;
  attemptCount: number;
  hangDetected: boolean;
  /** null for a slotless build. */
  slot: number | null;
  udid: string | null;
  derivedData: string;
  logFile: string;
  exitCode: number;
  extra?: Record<string, unknown>;
};

function writeJsonArtifact(input: ArtifactInput): void {
  const payload: Record<string, unknown> = {
    scope: input.scope,
    started_at: iso8601(input.startedAt),
    ended_at: iso8601(input.endedAt),
    started_at_epoch: input.startedAt,
    ended_at_epoch: input.endedAt,
    elapsed_seconds: input.endedAt - input.startedAt,
    attempt_number: input.attemptNumber,
    attempt_count: input.attemptCount,
    hang_detected: input.hangDetected,
    simulator_slot: input.slot,
    simulator_udid: input.udid,
    derived_data_path: input.derivedData,
    log_path: input.logFile,
    last_log_update_age_seconds: input.endedAt - fileMtime(input.logFile),
    exit_code: input.exitCode,
  };
  if (input.extra) {
    Object.assign(payload, input.extra);
  }
  writeFileSync(input.artifactPath, `${JSON.stringify(payload, null, 2)}\n`);
}

export type TestCompletion = {
  outcome: "passed" | "failed";
  tests: number;
  suites: number;
  issues: number;
  summary: string;
};

/**
 * Test summaries are per test process, not per xcodebuild invocation. Only
 * trust a single-bundle, non-repeating, non-parallel run of this repository's
 * project. Swift Testing (the unit lane) must finish after XCTest's zero-test
 * prelude; an XCTest-only bundle (UI/E2E lanes) must print exactly one
 * top-level suite result with at least one test, and nothing test-related after it.
 */
function isParallelTesting(argv: string[]): boolean {
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "-parallel-testing-enabled") {
      if (argv[i + 1] !== "NO") return true;
    } else if (arg.startsWith("-parallel-testing-enabled=")) {
      if (arg.slice("-parallel-testing-enabled=".length) !== "NO") return true;
    }
  }
  return false;
}

/**
 * Whether `argv` is a known-serial, non-repeating test run of this repository's `Oppi` or
 * `OppiUnitTests` scheme (both keep every test bundle `parallelizable = NO`).
 */
export function isKnownSerialTestRun(argv: string[]): boolean {
  const project = extractFlagValue("-project", argv);
  const scheme = extractFlagValue("-scheme", argv);
  return (
    (project == null || resolve(project) === resolve("Oppi.xcodeproj")) &&
    (scheme === "Oppi" || scheme === "OppiUnitTests") &&
    argv.some((arg) => arg === "test" || arg === "test-without-building") &&
    !argv.some((arg) =>
      /^(?:-test-iterations|-retry-tests-on-failure|-run-tests-until-failure|-test-repetition-relaunch-enabled|-testPlan|-xctestrun|-testProductsPath|-workspace)(?:=|$)/.test(
        arg,
      ),
    ) &&
    !isParallelTesting(argv)
  );
}

export function finishedTests(argv: string[], rawLog: string): TestCompletion | undefined {
  const logText = untangledRunLines(rawLog);
  if (!isKnownSerialTestRun(argv)) {
    return undefined;
  }
  if (extractFlagValue("-scheme", argv) === "OppiUnitTests" && onlyTestingTargetsAre("OppiTests", argv)) {
    return finishedSwiftTesting(logText);
  }
  const bundles = new Set(argv.filter((arg) => arg.startsWith("-only-testing:")).map((arg) => arg.slice(14).split("/")[0]));
  if (bundles.size !== 1 || /^◇ Test run started\./m.test(logText)) {
    return undefined;
  }
  return finishedXCTest(logText);
}

/** XCTest's top-level result: the run is over, though xcodebuild may keep logging SDK records. */
function finishedXCTest(logText: string): TestCompletion | undefined {
  // XCTSkip adds "with N tests skipped and" before the failure count.
  const ends = [...logText.matchAll(/^Test Suite '(?:All tests|Selected tests)' (passed|failed) at .+\r?\n[ \t]+(Executed ([1-9][0-9]*) tests?, with (?:[0-9]+ tests? skipped and )?([0-9]+) failures? \(([0-9]+) unexpected\) in .+ seconds)\r?$/gm)];
  if (ends.length !== 1) {
    return undefined;
  }
  const end = ends[0];
  const after = logText.slice(end.index! + end[0].length);
  const failures = Number(end[4]);
  const outcome = end[1] as TestCompletion["outcome"];
  if (
    /^Test (?:Suite|Case) /m.test(after) ||
    extractCompilerLinkerErrors(logText).length > 0 ||
    (outcome === "passed") !== (failures === 0) ||
    (outcome === "passed" && (/^Testing failed:|^\*\* TEST FAILED \*\*/m.test(logText) || testRunnerCrashesInLog(logText, { knownSerial: true }).length > 0))
  ) {
    return undefined;
  }
  const suites = [...logText.matchAll(/^Test Suite '([^']+)' (?:passed|failed) at /gm)]
    .filter((m) => m[1] !== "All tests" && m[1] !== "Selected tests" && !m[1].endsWith(".xctest")).length;
  return { outcome, tests: Number(end[3]), suites, issues: failures, summary: end[2].trim() };
}

function finishedSwiftTesting(logText: string): TestCompletion | undefined {
  const starts = [...logText.matchAll(/^◇ Test run started\.\r?$/gm)];
  const ends = [...logText.matchAll(/^(✔|✘) Test run with ([1-9][0-9]*) tests? in ([1-9][0-9]*) suites? (passed|failed) after [0-9]+(?:\.[0-9]+)? seconds(?: with ([1-9][0-9]*) issues?)?\.\r?$/gm)];
  if (starts.length !== 1 || ends.length !== 1 || ends[0].index! < starts[0].index!) {
    return undefined;
  }
  const end = ends[0];
  const prelude = logText.slice(0, starts[0].index);
  if (
    !/^Test Suite '(?:All tests|Selected tests)' passed at .+\r?\n[ \t]+Executed [0-9]+ tests?, with 0 failures \(0 unexpected\) in .+ seconds\r?$/m.test(prelude) ||
    /^Test Suite .+ failed at /m.test(logText) ||
    extractCompilerLinkerErrors(logText).length > 0 ||
    (end[4] === "passed" && (/^Testing failed:|^\*\* TEST FAILED \*\*/m.test(logText) || testRunnerCrashesInLog(logText, { knownSerial: true }).length > 0)) ||
    /^[◇✔✘] (?:Test |Suite )/m.test(logText.slice(end.index! + end[0].length))
  ) {
    return undefined;
  }
  const outcome = end[4] as TestCompletion["outcome"];
  const issues = Number(end[5] ?? 0);
  if ((outcome === "passed" && (end[1] !== "✔" || issues !== 0)) ||
      (outcome === "failed" && (end[1] !== "✘" || issues === 0))) {
    return undefined;
  }
  return { outcome, tests: Number(end[2]), suites: Number(end[3]), issues, summary: end[0].trim() };
}

export type TestRunnerCrash = {
  /** The xcodebuild / XCTest / Swift Testing line showing the crash or restart. */
  line: string;
  /** The test named by the crash line or still in flight when the runner died, if any. */
  test?: string;
};

const MAX_IN_FLIGHT_TESTS = 5;

function describeInFlightTests(openTests: string[], lastCaseByTest: Map<string, string>): string | undefined {
  if (openTests.length === 0) return undefined;
  const shown = openTests.slice(-MAX_IN_FLIGHT_TESTS).map((name) => {
    const args = lastCaseByTest.get(name);
    return args ? `${name} (${args})` : name;
  });
  const extra = openTests.length > MAX_IN_FLIGHT_TESTS ? ` (+${openTests.length - MAX_IN_FLIGHT_TESTS} more)` : "";
  return `${shown.join(", ")}${extra}`;
}

export function formatTestRunnerCrash(crash: TestRunnerCrash): string {
  if (!crash.test || crash.line.includes(crash.test)) return crash.line;
  return `${crash.line} (crashed test: ${crash.test})`;
}

/**
 * Untangle only Swift Testing run-closing lines glued behind an unfinished stderr chunk; never
 * split mid-line `◇ Test run started.` text (for example inside an os_log message) onto its own line.
 */
function untangleRunClosingLines(log: string): string {
  return log.replace(/([^\n\u200b])(\u200b*[✔✘] Test run with )/g, "$1\n$2");
}

function parseSwiftCaseStart(line: string, openTests: string[]): { args: string; testName: string } | undefined {
  const prefix = /^\u200b*◇ Test case passing [0-9]+ arguments? (.+) started\.$/.exec(line);
  if (!prefix) return undefined;
  const body = prefix[1];
  for (let i = openTests.length - 1; i >= 0; i -= 1) {
    const suffix = ` to ${openTests[i]}`;
    if (body.endsWith(suffix) && body.length > suffix.length) {
      return { args: body.slice(0, -suffix.length), testName: openTests[i] };
    }
  }
  const fallback = /^(.+) to ("(?:[^"\\]|\\.)+"|\S+)$/.exec(body);
  return fallback ? { args: fallback[1], testName: fallback[2] } : undefined;
}

/**
 * Test-runner crashes and restarts reported in an xcodebuild test log, naming the crashed test
 * when the crash line or the in-flight test before it names one.
 *
 * Xcode 27.1 can restart the test host after a trap (for example an Int overflow in a parameterized
 * Swift Testing case), run the remaining tests, record xcresult Passed, and exit 0; the only trace
 * of the crash is the restart line (or, on a known-serial run, an unclosed Swift Testing run before
 * a new launch) in the pool log. Only anchored xcodebuild/XCTest/Swift Testing lines match so app
 * logs and test names that mention a crash never trigger a false failure.
 */
export function testRunnerCrashesInLog(logText: string, options?: { knownSerial?: boolean }): TestRunnerCrash[] {
  const lines = untangleRunClosingLines(logText).split("\n").map((line) => line.replace(/\r$/, ""));
  const crashes: TestRunnerCrash[] = [];
  const openTests: string[] = [];
  const lastCaseByTest = new Map<string, string>();
  let swiftTestingRunOpen = false;
  let crashInCurrentLaunch = false;

  const removeOpenTest = (name: string) => {
    const index = openTests.indexOf(name);
    if (index >= 0) openTests.splice(index, 1);
    lastCaseByTest.delete(name);
  };
  const resetLaunch = () => {
    openTests.length = 0;
    lastCaseByTest.clear();
    crashInCurrentLaunch = false;
  };
  const recordCrash = (line: string, namedTest?: string) => {
    const test = namedTest?.trim() || describeInFlightTests(openTests, lastCaseByTest);
    crashes.push(test ? { line: line.trim(), test } : { line: line.trim() });
    crashInCurrentLaunch = true;
  };

  for (const line of lines) {
    if (/^\u200b*◇ Test run started\.$/.test(line)) {
      if (swiftTestingRunOpen && !crashInCurrentLaunch && options?.knownSerial) {
        recordCrash("Test runner restarted mid-run (previous Swift Testing run never finished)");
      }
      resetLaunch();
      swiftTestingRunOpen = true;
      continue;
    }
    if (/^\u200b*[✔✘] Test run with [0-9]+ tests? in [0-9]+ suites? (?:passed|failed) after [0-9]/.test(line)) {
      swiftTestingRunOpen = false;
      openTests.length = 0;
      lastCaseByTest.clear();
      continue;
    }
    const swiftCaseStart = parseSwiftCaseStart(line, openTests);
    if (swiftCaseStart) {
      const { testName, args } = swiftCaseStart;
      if (!openTests.includes(testName)) openTests.push(testName);
      lastCaseByTest.set(testName, args);
      continue;
    }
    const swiftTestStart = /^\u200b*◇ Test (.+) started\.$/.exec(line);
    if (swiftTestStart) {
      if (!openTests.includes(swiftTestStart[1])) openTests.push(swiftTestStart[1]);
      continue;
    }
    const swiftTestEnd = /^\u200b*[✔✘] Test (.+?)(?: with [0-9]+ test cases?)? (?:passed|failed) after [0-9]/.exec(line);
    if (swiftTestEnd) {
      removeOpenTest(swiftTestEnd[1]);
      continue;
    }
    const xcTestStart = /^Test Case '([^']+)' started\.$/.exec(line);
    if (xcTestStart) {
      if (!openTests.includes(xcTestStart[1])) openTests.push(xcTestStart[1]);
      continue;
    }
    const xcTestEnd = /^Test Case '([^']+)' (?:passed|failed|skipped) /.exec(line);
    if (xcTestEnd) {
      removeOpenTest(xcTestEnd[1]);
      continue;
    }

    const restart = /^Restarting after unexpected exit, crash, or test timeout(?: in (.+?))?(?:;.*|\.)?$/.exec(line);
    if (restart) {
      recordCrash(line, restart[1]);
      openTests.length = 0;
      lastCaseByTest.clear();
      swiftTestingRunOpen = false;
      continue;
    }
    const signalWithLocation = /^[^:]+:[0-9]+(?::[0-9]+)?: error: ([^\n]+?) : Test crashed with signal [A-Za-z0-9_]+\b.*$/.exec(line);
    if (signalWithLocation) {
      recordCrash(line, signalWithLocation[1]);
      continue;
    }
    if (/^\t?Test crashed with signal [A-Za-z0-9_]+\b.*$/.test(line)) {
      recordCrash(line);
      continue;
    }
    if (/^\t?The test runner (?:crashed\b|exited with code -?[0-9]+\b).*$/.test(line)) {
      recordCrash(line);
      continue;
    }
  }
  return crashes;
}

/**
 * The log verdicts kept beside the xcresult — they can only fail an exit-0 run, never pass one.
 *
 * Counts and every other verdict come from the xcresult, but Xcode 27.1's xcresult and exit status
 * miss two real failures:
 * 1. A Swift Testing run that records an issue after its test returned (a request or detached task
 *    that outlived the test) fails its summary while every test case passed, xcresult says Passed,
 *    and xcodebuild exits 0 ("No test reporter for test ..." in the log).
 * 2. A test-runner crash or restart mid-run (e.g. a trap in a parameterized Swift Testing case),
 *    after which xcodebuild restarts the host, runs the remaining tests, records xcresult Passed,
 *    and exits 0.
 * Sim-pool never reports either run as a pass.
 */
export function failedSwiftTestingRun(logText: string): string | undefined {
  return [...untangledRunLines(logText).matchAll(/^✘ Test run with [1-9][0-9]* tests? in [1-9][0-9]* suites? failed after [0-9]+(?:\.[0-9]+)? seconds(?: with [1-9][0-9]* issues?)?\.\r?$/gm)]
    .at(-1)?.[0].trim();
}

export function failedTestRunFromLog(logText: string, options?: { knownSerial?: boolean }): string | undefined {
  const crash = testRunnerCrashesInLog(logText, options)[0];
  if (crash) return formatTestRunnerCrash(crash);
  return failedSwiftTestingRun(logText);
}

/**
 * A Swift Testing run summary is final (one start, one end, nothing test-related after it; see
 * finishedSwiftTesting) and unit runs collect no diagnostics, so its xcodebuild has nothing left to
 * do: every passing unit run exits within about a second of it. XCTest UI runs keep failure
 * diagnostics, which xcodebuild collects after the summary, so they keep the full wait, and so does a
 * unit run whose caller asked for diagnostics (`-collect-test-diagnostics` other than `never`).
 */
export const SWIFT_TESTING_COMPLETION_WAIT_SECONDS = 5;

export function completionWaitSeconds(config: Pick<PoolConfig, "completionTimeout">, completion: Pick<TestCompletion, "summary">, argv: string[]): number {
  const diagnostics = extractFlagValue("-collect-test-diagnostics", argv);
  return /^[\u2714\u2718] Test run with /.test(completion.summary) && (diagnostics === undefined || diagnostics === "never")
    ? Math.min(SWIFT_TESTING_COMPLETION_WAIT_SECONDS, config.completionTimeout)
    : config.completionTimeout;
}

/**
 * A unit (`-scheme OppiUnitTests`) test run with no `-collect-test-diagnostics` of its own collects
 * none: xcodebuild's default, on-failure, spends 15-35 s after a failing run's summary collecting
 * diagnostics nobody reads, and unit failures are read from the xcresult.
 */
export function withUnitDiagnosticsOff(callerArgv: string[], testArgv: string[]): string[] {
  if (extractFlagValue("-scheme", callerArgv) !== "OppiUnitTests" || !isTestAction(callerArgv)) return testArgv;
  if ([...callerArgv, ...testArgv].some((arg) => arg === "-collect-test-diagnostics")) return testArgv;
  return [...testArgv, "-collect-test-diagnostics", "never"];
}

/**
 * This attempt's xcresult, or why there is none. The bundle is the attempt's own
 * `-resultBundlePath`; without one, the newest .xcresult in `derivedData` written after the attempt
 * started, so a bundle an earlier attempt left in a reused directory is never read.
 */
function attemptBundle(argv: string[], derivedData: string, startedMs: number): { path: string } | { reason: string } {
  const explicit = extractFlagValue("-resultBundlePath", argv);
  if (explicit) return existsSync(resolve(explicit)) ? { path: resolve(explicit) } : { reason: `no .xcresult at ${resolve(explicit)}` };
  const testLogs = join(derivedData, "Logs", "Test");
  const fresh = existsSync(testLogs)
    ? readdirSync(testLogs)
        .filter((name) => name.endsWith(".xcresult"))
        .map((name) => ({ path: join(testLogs, name), mtimeMs: statSync(join(testLogs, name)).mtimeMs }))
        .filter((bundle) => bundle.mtimeMs > startedMs)
        .sort((a, b) => b.mtimeMs - a.mtimeMs)
    : [];
  return fresh.length > 0 ? { path: fresh[0].path } : { reason: `no .xcresult in ${testLogs} written by this run` };
}

/**
 * After a failing XCTest run's summary, xcodebuild collects test diagnostics (`simctl diagnose`)
 * into the bundle's Staging directory and writes the bundle's Info.plist only once that returns;
 * a stopped xcodebuild leaves a bundle xcresulttool cannot read. Normally that takes 10-20 s, but
 * `simctl diagnose` can stall gathering a device (stuck at "Gathering list of installed roots")
 * until its own 600 s limit ("TIMEOUT - Waited 600 seconds for all devices"). So a run that
 * collects diagnostics and whose bundle is still unfinished gets that long plus a minute to
 * finish writing it before the completion-hang stop.
 */
export const RESULT_TIMEOUT_SECONDS = 660;

/**
 * This attempt's result bundle while xcodebuild is still writing it (no Info.plist yet), whatever
 * the outcome. A passing UI run collects no diagnostics, but xcodebuild still writes the bundle
 * after the summary: about 1-16 s on an idle host, and gate shards stopped at the 30 s completion
 * wait were left with no Info.plist. The bundle being written is the signal, so it is waited for
 * rather than a longer fixed wait; a bundle that is written ends the wait at once.
 */
function bundleStillWriting(argv: string[], derivedData: string, startedMs: number): string | undefined {
  const bundle = attemptBundle(argv, derivedData, startedMs);
  return "path" in bundle && !existsSync(join(bundle.path, "Info.plist")) ? bundle.path : undefined;
}

/** The verdict and counts of a finished test attempt, from its xcresult, or why they cannot be read. */
function attemptResults(argv: string[], derivedData: string, startedMs: number): RecordedResults {
  const bundle = attemptBundle(argv, derivedData, startedMs);
  if ("reason" in bundle) return { unreadable: bundle.reason };
  const results = readTestResults(bundle.path);
  return "reason" in results ? { bundle: bundle.path, unreadable: results.reason } : { bundle: bundle.path, ...results };
}

/** The summary line of a run's test results: xcresult counts, or `result unreadable`, never a zero it cannot prove. */
function testResultsLine(results: RecordedResults): string {
  if ("unreadable" in results) return `Tests: result unreadable (${results.unreadable})`;
  const expected = results.expectedFailures > 0 ? `, ${results.expectedFailures} expected failures` : "";
  return `Tests: ${results.total} (${results.passed} passed, ${results.failed} failed, ${results.skipped} skipped${expected}); xcresult ${results.result}: ${results.bundle}`;
}

/** Message lines kept per recorded issue, and characters kept per message line. */
const ISSUE_MESSAGE_MAX_LINES = 8;
const ISSUE_MESSAGE_MAX_CHARS = 400;

/**
 * FALLBACK, printed only when the xcresult is unreadable or names no failing test: the failure lines
 * of a raw xcodebuild log. Swift Testing prints an issue's message, the comment
 * a test passed to `Issue.record` or `#expect`, on `↳` lines after the `recorded an issue` line, and
 * helpers like TestURLProtocol put the URL and owner only there. Each issue is one entry: its first
 * line plus its leading `↳` lines, each capped, so a runaway message cannot flood the summary.
 */
export function logTestFailureLines(logText: string, options?: { knownSerial?: boolean }): string[] {
  const lines = logText.split("\n").map((line) => line.replace(/\r$/, ""));
  const kept = new Set<string>();
  const clip = (text: string) => {
    if (text.length <= ISSUE_MESSAGE_MAX_CHARS) return text;
    // Never cut between the halves of a surrogate pair (an emoji in a message).
    const end = /[\ud800-\udbff]/.test(text[ISSUE_MESSAGE_MAX_CHARS - 1]) ? ISSUE_MESSAGE_MAX_CHARS - 1 : ISSUE_MESSAGE_MAX_CHARS;
    return `${text.slice(0, end)}…`;
  };
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (/^\u200b*\u2718 .*recorded an issue/.test(line)) {
      const entry = [clip(line)];
      for (let j = i + 1; j < lines.length && lines[j].startsWith("\u21b3") && entry.length <= ISSUE_MESSAGE_MAX_LINES; j++) entry.push(clip(lines[j]));
      kept.add(entry.join("\n"));
      i += entry.length - 1; // the message lines belong to this entry, not to the scan
    } else if (/failed\b.*-\[|Test Case .* failed|error:.*assert|#expect.* failed|Issue recorded|Expectation failed/.test(line)) {
      kept.add(line);
    }
  }
  for (const crash of testRunnerCrashesInLog(logText, options)) {
    kept.add(formatTestRunnerCrash(crash));
  }
  return [...kept];
}

function printSummary(input: {
  logFile: string;
  exitCode: number;
  startedAt: number;
  endedAt: number;
  totalStartedAt: number;
  totalEndedAt: number;
  attemptCount: number;
  hangDetected: boolean;
  slotWait: number;
  simPrep: number;
  artifactPath: string;
  videoPath?: string;
  derivedData?: string;
  /** The slotless build that preceded the test phase, or the whole run when it only built. */
  build?: BuildPhase;
  completion?: TestCompletion;
  /** The test run's xcresult verdict and counts; absent for a run with no test action. */
  testResults?: RecordedResults;
  /** Crash line that made the run skip its hang retry. */
  hostCrash?: string;
  /** Hang never reached Resolve Package Graph; erase-retry skipped. */
  stalledBeforeProjectOpen?: boolean;
  /** Whether the test command was a known-serial Oppi run (for log crash extraction). */
  knownSerial?: boolean;
}): void {
  const duration = input.endedAt - input.startedAt;
  const totalDuration = input.totalEndedAt - input.totalStartedAt;
  const lines: string[] = ["", `Started: ${new Date(input.totalStartedAt * 1000).toLocaleString()}`, `Ended:   ${new Date(input.totalEndedAt * 1000).toLocaleString()}`];
  const build = input.build;
  const buildOnly = build != null && build.logFile === input.logFile;
  if (build) {
    lines.push(
      build.skipped
        ? `Build skipped (nothing changed since the last successful build): checkout lock wait ${build.lockWaitSeconds}s`
        : `Build (no simulator slot): ${build.endedAt - build.startedAt}s after checkout lock wait ${build.lockWaitSeconds}s + xcode-build slot wait ${build.heavyWaitSeconds}s`,
      `Build DerivedData: ${build.derivedData}`,
    );
    if (!buildOnly) {
      lines.push(`Build log: ${build.logFile}`);
    }
  }
  if (buildOnly) {
    lines.push(`Total elapsed: ${totalDuration}s`);
  } else if (totalDuration !== duration) {
    lines.push(`Total elapsed: ${totalDuration}s`);
    lines.push(`xcodebuild elapsed: ${duration}s`);
    lines.push(
      build
        ? `Breakdown: build ${build.endedAt - build.startedAt}s + slot wait ${input.slotWait}s + simulator prep ${input.simPrep}s + tests ${duration}s`
        : `Breakdown: slot wait ${input.slotWait}s + simulator prep ${input.simPrep}s + xcodebuild ${duration}s`,
    );
  } else {
    lines.push(`Elapsed: ${duration}s`);
  }
  lines.push(`Attempts: ${input.attemptCount}`);
  lines.push(`Log size: ${fileSize(input.logFile)} bytes`);
  lines.push(`Last log update age: ${input.endedAt - fileMtime(input.logFile)}s`);
  const logText = existsSync(input.logFile) ? readFileSync(input.logFile, "utf8") : "";
  const timing = extractBuildTimingSummary(logText);
  if (timing.length > 0) {
    lines.push("", ...timing);
  }
  if (input.completion) {
    lines.push("Completion hang: tests finished; stopped owned xcodebuild without retry.");
    lines.push(input.completion.summary);
  } else if (input.hangDetected) {
    lines.push(`Hang detection: triggered (no log, DerivedData, or build CPU progress for timeout)`);
    if (input.hostCrash) {
      lines.push("Test host crashed; skipped simulator retry:", input.hostCrash);
    } else if (input.stalledBeforeProjectOpen) {
      lines.push(
        "xcodebuild stalled before opening the project (likely another process such as Xcode.app holding the project); skipped simulator retry.",
      );
    }
  }
  lines.push("");
  const results = input.testResults;
  if (input.exitCode === 0) {
    lines.push("========== BUILD SUCCEEDED ==========");
    if (results) {
      lines.push("", testResultsLine(results));
    }
  } else {
    lines.push("========== BUILD FAILED ==========", "");
    if (results) {
      lines.push(testResultsLine(results), "");
    }
    const errors = extractCompilerLinkerErrors(logText);
    if (errors.length > 0) {
      lines.push(`Compiler/linker errors (${errors.length}):`, ...errors, "");
    }
    const named = results && !("unreadable" in results) ? results.failures : [];
    if (named.length > 0) {
      lines.push(`Failed tests (${named.length}):`, ...named.map((failure) => `✘ ${failure.test}: ${failure.message}`), "");
    }
    // The log's issue lines carry what the xcresult cannot: messages of an issue no test owns, and
    // anything at all when the bundle is unreadable.
    const fromLog = named.length === 0 ? logTestFailureLines(logText, { knownSerial: input.knownSerial }) : [];
    if (fromLog.length > 0) {
      const why = !results ? "" : "unreadable" in results ? "; the xcresult is unreadable" : "; the xcresult names no failed test";
      lines.push(`Test failures (from the log${why}):`, ...fromLog, "");
    }
    if (errors.length === 0 && named.length === 0 && fromLog.length === 0 && !input.hangDetected) {
      lines.push("(no specific errors extracted — check full log)", "");
    }
  }
  lines.push(`Full log: ${input.logFile}`);
  lines.push(`Artifact: ${input.artifactPath}`);
  if (input.videoPath && existsSync(input.videoPath)) {
    lines.push(`Video: ${input.videoPath}`);
  }
  lines.push("======================================");
  process.stdout.write(`${lines.join("\n")}\n`);
}

async function runXcodebuildAttempt(input: {
  session: CommandSession;
  config: PoolConfig;
  command: string;
  argv: string[];
  /** The caller's command, which decides early test completion (the test phase runs an xctestrun). */
  completionArgv?: string[];
  logFile: string;
  derivedData: string;
  /** -destination value: a pool simulator id, or the generic simulator for slotless builds. */
  destination: string;
  extraSettings: string[];
  env?: NodeJS.ProcessEnv;
}): Promise<{
  code: number;
  hung: boolean;
  stop: StopResult;
  completion?: TestCompletion;
  rawCode?: number | null;
  rawSignal?: NodeJS.Signals | null;
  stalledBeforeProjectOpen?: boolean;
  sampleOutput?: string;
  /** What the attempt's xcresult says, for a test run that ended (not canceled). */
  testResults?: RecordedResults;
  /** The build volume went away under the run (build-root.ts buildVolumeLost); it was stopped, not retried. */
  volumeLost?: string;
}> {
  writeFileSync(input.logFile, "");
  const logFd = openSync(input.logFile, "a");
  const attemptStartedMs = Date.now();
  // The volume `.build` is on, and what of it this run writes, as they are now; see buildVolumeLost.
  const volume = buildVolumeOf(input.config.appleDir);
  const watched = [input.logFile, ...(existsSync(input.derivedData) ? [input.derivedData] : [])];
  let volumeLost: string | undefined;
  const spawned = await input.session.spawn(
    input.command,
    [
      ...input.argv,
      ...input.extraSettings,
      "-destination",
      input.destination,
      "-derivedDataPath",
      input.derivedData,
    ],
    {
      stdio: ["ignore", logFd, logFd],
      ...(input.env ? { env: input.env } : {}),
    },
  );
  closeSync(logFd);
  if (!spawned.ok) {
    return { code: 127, hung: false, stop: spawned.stop ?? { quiescent: true, note: spawned.reason } };
  }
  const start = nowEpoch();
  let lastProgress = start;
  let lastProgressMs = Date.now();
  let lastHeartbeat = start;
  let lastMtime = 0;
  let hung = false;
  let completion: TestCompletion | undefined;
  let completionSince = 0;
  let announcedWriting = false;
  let lastLogSize = -1;
  const exitPromise = spawned.owned.exit;
  const pollMs = Math.max(50, Math.floor(input.config.progressPollSeconds * 1000));
  // Compiles can run minutes without log or DerivedData directory changes; the
  // process tree's CPU is the progress signal for them. Sample a few times per
  // silence window so one busy sample keeps the run alive.
  const cpuSampleMs = Math.min(Math.max(pollMs, (input.config.silenceTimeout * 1000) / 3), 30_000);
  let cpuSample = sampleTreeCpu(spawned.owned.pid);
  let cpuSampleAt = Date.now();
  let lastOutputProgressMs = Date.now();
  let cpuOnly = false;
  while (true) {
    if (input.session.canceled) {
      hung = false;
      break;
    }
    const winner = await Promise.race([
      exitPromise.then(() => "exit" as const),
      sleep(pollMs).then(() => "tick" as const),
    ]);
    if (winner === "exit") {
      break;
    }
    volumeLost = volume && buildVolumeLost(input.config.appleDir, volume, watched);
    if (volumeLost) {
      log(`[sim-pool] ${volumeLost}; stopping xcodebuild (pid ${spawned.owned.pid}) without retry`);
      break;
    }
    const nowMs = Date.now();
    const now = Math.floor(nowMs / 1000);
    const size = fileSize(input.logFile);
    if (size !== lastLogSize) {
      lastLogSize = size;
      const next = finishedTests(input.completionArgv ?? input.argv, readLogText(input.logFile));
      if (next?.summary !== completion?.summary) {
        completionSince = next ? nowMs : 0;
      }
      completion = next;
    }
    const completionWait = completion ? completionWaitSeconds(input.config, completion, input.completionArgv ?? input.argv) : 0;
    let writingResult = false;
    if (completion && nowMs - completionSince >= completionWait * 1000) {
      const waited = Math.round((nowMs - completionSince) / 1000);
      const writing = nowMs - completionSince < input.config.resultTimeout * 1000
        ? bundleStillWriting(input.argv, input.derivedData, attemptStartedMs) : undefined;
      if (writing === undefined) {
        log(`[sim-pool] completion hang: ${completion.summary} — xcodebuild still alive after ${waited}s; stopping owned group without retry (pid ${spawned.owned.pid})`);
        hung = true;
        break;
      }
      if (!announcedWriting) {
        announcedWriting = true;
        log(`[sim-pool] tests finished ${waited}s ago; xcodebuild is still writing ${writing} (no Info.plist yet); waiting up to ${input.config.resultTimeout}s after the summary before stopping it`);
      }
      // The result wait is the bound here; the log may stay silent while diagnostics are collected.
      writingResult = true;
    }
    const current = progressMtime(input.logFile, input.derivedData);
    if (current > lastMtime) {
      lastMtime = current;
      lastProgress = now;
      lastProgressMs = nowMs;
      lastOutputProgressMs = nowMs;
      cpuOnly = false;
    }
    if (nowMs - cpuSampleAt >= cpuSampleMs) {
      const next = sampleTreeCpu(spawned.owned.pid);
      const outputSilentMs = nowMs - lastOutputProgressMs;
      if (
        next && cpuSample &&
        outputSilentMs < CPU_ONLY_SILENCE_WINDOWS * input.config.silenceTimeout * 1000 &&
        treeCpuRate(cpuSample, next, (nowMs - cpuSampleAt) / 1000) >= BUILD_CPU_PROGRESS_RATE
      ) {
        lastProgress = now;
        lastProgressMs = nowMs;
        cpuOnly = outputSilentMs >= input.config.silenceTimeout * 1000;
      }
      if (next) {
        cpuSample = next;
        cpuSampleAt = nowMs;
      }
    }
    if (
      input.config.heartbeatInterval > 0 &&
      now - lastHeartbeat >= input.config.heartbeatInterval
    ) {
      log(
        `[sim-pool] heartbeat: elapsed=${now - start}s idle=${now - lastProgress}s log=${fileSize(input.logFile)}B pid=${spawned.owned.pid}${cpuOnly ? ` alive-on-cpu-only=${Math.round((nowMs - lastOutputProgressMs) / 1000)}s` : ""}`,
      );
      lastHeartbeat = now;
    }
    if (!writingResult && silenceTimedOut(nowMs, lastProgressMs, input.config.silenceTimeout)) {
      log(
        `[sim-pool] hang detected: no log, DerivedData, or build CPU progress for ${input.config.silenceTimeout}s (pid ${spawned.owned.pid})`,
      );
      hung = true;
      break;
    }
  }
  let stalledBeforeProjectOpen = false;
  let sampleOutput: string | undefined;
  if (hung && !completion && !input.session.canceled) {
    const logText = existsSync(input.logFile) ? readFileSync(input.logFile, "utf8") : "";
    if (!hostCrashLine(logText) && !openedXcodeProject(logText)) {
      sampleOutput = sampleHungXcodebuild(spawned.owned.pid);
      stalledBeforeProjectOpen = true;
      log(
        "[sim-pool] xcodebuild stalled before opening the project (likely another process such as Xcode.app holding the project); skipping simulator retry",
      );
    }
  }
  const completed = await input.session.complete(spawned.owned, {
    stopFirst: hung || input.session.canceled || volumeLost !== undefined,
  });
  const stoppedForVolume = volumeLost !== undefined;
  const stallFields = {
    ...(stalledBeforeProjectOpen ? { stalledBeforeProjectOpen: true } : {}),
    ...(sampleOutput != null ? { sampleOutput } : {}),
  };
  if (hung && !completed.stop.quiescent) {
    return { code: 1, hung: true, stop: completed.stop, ...stallFields };
  }
  if (!volumeLost && !input.session.canceled && waitExitStatus(completed.wait) !== 0) {
    // The volume can go and come back between polls, or the build can see it first: xcodebuild then
    // fails on its build database (`build.db`: Device not configured, the RAM disk's dead device).
    const deviceGone = /build\.db.*Device not configured|Device not configured.*build\.db/.exec(readLogText(input.logFile));
    volumeLost = (volume && buildVolumeLost(input.config.appleDir, volume, watched))
      ?? (deviceGone ? `build volume lost: xcodebuild lost its build database in ${input.derivedData} (${deviceGone[0].trim().slice(0, 200)})` : undefined);
    if (volumeLost) log(`[sim-pool] ${volumeLost}`);
  }
  if (volumeLost) {
    // Stopped here, xcodebuild's own status is the SIGTERM (143), which reads as a cancelled run: report a plain failure.
    return { code: stoppedForVolume ? 1 : waitExitStatus(completed.wait) || 1, hung: false, stop: completed.stop, volumeLost };
  }
  // Cancellation, uncertain cleanup, and real nonzero xcodebuild exits must
  // never become passes. Keep the signal separately when recovering a result.
  const recovered = hung && completion && !input.session.canceled && completed.stop.quiescent
    ? completion : undefined;
  let code = waitExitStatus(completed.wait);
  if (recovered) {
    code = recovered.outcome === "failed" ? 65 : completed.wait.code ?? 0;
  }
  // The xcresult is the run's verdict and its counts; the log only saw the run finish. A failure
  // never turns into a pass here, and a result that cannot be read is never read as zero tests.
  const testRun = input.argv.some((arg) => arg === "test" || arg === "test-without-building");
  const testResults = testRun && !input.session.canceled ? attemptResults(input.argv, input.derivedData, attemptStartedMs) : undefined;
  // Log verdicts kept beside the xcresult — they can only fail an exit-0 run: see failedTestRunFromLog.
  if (testRun && recovered === undefined && code === 0 && !input.session.canceled) {
    const logText = existsSync(input.logFile) ? readFileSync(input.logFile, "utf8") : "";
    const failedRun = failedTestRunFromLog(logText, {
      knownSerial: isKnownSerialTestRun(input.completionArgv ?? input.argv),
    });
    if (failedRun) {
      log(`[sim-pool] the run failed with xcodebuild's exit 0: ${failedRun}`);
      code = 65;
    }
  }
  if (testResults && code === 0) {
    if ("unreadable" in testResults) {
      log(`[sim-pool] test result unreadable: ${testResults.unreadable}; the run's counts and selectors are not checked`);
    } else {
      // xcodebuild's status follows the test plan: an issue no test owns fails the run, not a test.
      if (testResults.result === "Failed" || testResults.failed > 0) {
        log(`[sim-pool] the run failed with xcodebuild's exit 0: the xcresult says ${testResults.result}, ${testResults.failed} failed of ${testResults.total}`);
        code = 65;
      }
      // A misspelled -only-testing filter runs nothing and xcodebuild calls that a success.
      const selectors = (input.completionArgv ?? input.argv).filter((arg) => arg.startsWith("-only-testing:")).map((arg) => arg.slice("-only-testing:".length));
      if (code === 0 && selectors.length > 0 && testResults.total === 0) {
        log(`error: zero tests ran for ${selectors.join(", ")}: no test matches the selector (the xcresult lists no test)`);
        code = 65;
      }
      // Some selectors matching is not enough: a file name beside a type name runs the type and
      // matches nothing for itself. Check each selector against the tests the run lists, skipped
      // ones included. -skip-testing values are not selectors.
      if (code === 0 && selectors.length > 0) {
        const listed = xcresultTestIds(testResults.bundle);
        if ("reason" in listed) {
          log(`[sim-pool] selectors not checked against the run's tests: ${listed.reason}`);
        } else {
          for (const selector of unmatchedSelectors(selectors, listed.ids)) {
            log(`error: selector ${selector} matched no test (name a target, type, or test; not a file)`);
            code = 65;
          }
        }
      }
    }
  }
  return {
    code, hung, stop: completed.stop,
    ...(recovered ? { completion: recovered, rawCode: completed.wait.code, rawSignal: completed.wait.signal } : {}),
    ...(testResults ? { testResults } : {}),
    ...stallFields,
  };
}

type BuildPhase = {
  code: number;
  hung: boolean;
  /** The build's process group did not prove quiescent, or the run was canceled. */
  uncertain: boolean;
  logFile: string;
  derivedData: string;
  startedAt: number;
  endedAt: number;
  lockWaitSeconds: number;
  heavyWaitSeconds: number;
  /** Nothing changed since the last successful build in this DerivedData, so xcodebuild did not run. */
  skipped?: boolean;
  xctestrun?: string;
  /** The build volume went away mid-build (build-root.ts buildVolumeLost). */
  volumeLost?: string;
};

function buildPhaseMetadata(build: BuildPhase): Record<string, unknown> {
  return {
    derived_data_path: build.derivedData,
    log_path: build.logFile,
    exit_code: build.code,
    hang_detected: build.hung,
    ...(build.skipped ? { build_skipped: true } : {}),
    ...(build.xctestrun ? { xctestrun: build.xctestrun } : {}),
  };
}

/**
 * Build in this checkout's one DerivedData without holding a simulator slot: exclusive
 * checkout lock, then a machine-wide xcode-build slot (scripts/heavy.sh's semaphore) around
 * xcodebuild only. For a test run, clone the products for the test phase under the same
 * checkout lock, so a later rebuild cannot change what these tests run.
 */
async function runBuildPhase(input: {
  session: CommandSession;
  config: PoolConfig;
  command: string;
  argv: string[];
  extraSettings: string[];
  logFile: string;
  cloneFor?: { runDir: string; scheme: string; stripUnitTests?: boolean };
}): Promise<BuildPhase> {
  const { session, config } = input;
  const derivedData = checkoutDerivedData(config.buildBase);
  mkdirSync(derivedData, { recursive: true });
  const lockStart = nowEpoch();
  const phase: BuildPhase = {
    code: 1,
    hung: false,
    uncertain: false,
    logFile: input.logFile,
    derivedData,
    startedAt: lockStart,
    endedAt: lockStart,
    lockWaitSeconds: 0,
    heavyWaitSeconds: 0,
  };
  writeFileSync(input.logFile, "");
  const checkoutLock = await waitForFlock(`${derivedData}.lock`, "exclusive", session, () =>
    log(`[sim-pool] another run is building this checkout (${derivedData}); waiting`),
  );
  if (!checkoutLock) {
    phase.uncertain = true;
    phase.code = session.cancelExitCode();
    return phase;
  }
  // A build that did not prove its process group stopped may still be writing .build/dd:
  // keep the checkout lock until this process exits instead of handing it on.
  let releaseCheckout = true;
  const scheme = extractFlagValue("-scheme", input.argv);
  try {
    phase.lockWaitSeconds = nowEpoch() - lockStart;
    dropBuildDescriptionsMissingVendor(process.cwd(), derivedData);
    const cache = compilationCache(process.env, config.appleDir, derivedData, input.argv);
    // The whole invocation, so another scheme, flag, or setting never reuses this build.
    const invocation = [...input.argv, ...(cache?.args ?? []), ...input.extraSettings, ...slotlessBuildSettings(input.argv), ...(cache?.settings ?? [])];
    const keyNow = () =>
      buildKey({ root: config.oppiRoot, appleDir: config.appleDir, command: input.command, argv: invocation, env: process.env });
    const key = keyNow();
    if (key && buildIsCurrent(derivedData, key)) {
      phase.skipped = true;
      phase.code = 0;
      phase.startedAt = nowEpoch();
      phase.endedAt = phase.startedAt;
      writeFileSync(input.logFile, "Build skipped: HEAD, working tree, toolchain, and build flags are unchanged since the last successful build in this DerivedData.\n");
      log(`[sim-pool] Build skipped: nothing changed since the last successful build in ${derivedData}`);
    } else {
      // A build that fails or is interrupted must not leave the previous build's stamp vouching for new products.
      forgetBuild(derivedData);
      if (scheme && input.argv.includes("build-for-testing")) {
        // xcodebuild never deletes an xctestrun; after an SDK bump the old one would sit
        // beside the new one, and the test phase must find exactly the one this build writes.
        removeXctestruns(join(derivedData, "Build", "Products"), scheme);
      }
      if (cache?.packages) {
        const resolved = await resolveSharedPackages(session, config, cache.packages, scheme ?? "Oppi", input.logFile);
        if (resolved) {
          phase.code = resolved.code;
          phase.uncertain = resolved.uncertain;
          phase.volumeLost = resolved.volumeLost;
          return phase;
        }
      }
      if (cache) {
        log(`[sim-pool] Compilation cache: ${cache.root}`);
      }
      const heavy = await acquireHeavySlot("xcode-build", process.env, session, log);
      if (!heavy) {
        phase.uncertain = true;
        phase.code = session.canceled ? session.cancelExitCode() : 143;
        return phase;
      }
      phase.heavyWaitSeconds = heavy.waitedSeconds;
      try {
        log(`[sim-pool] Building without a simulator slot in ${derivedData}`);
        log(`[sim-pool] Build log: ${input.logFile}`);
        const dropped = beginIncrementalBuild(derivedData);
        if (dropped.length) {
          log(`[sim-pool] The last build here did not finish; dropped ${dropped.length} Swift incremental state file(s), so changed modules compile in full`);
        }
        phase.startedAt = nowEpoch();
        const result = await runXcodebuildAttempt({
          session,
          config,
          command: input.command,
          argv: [...input.argv, ...(cache?.args ?? [])],
          logFile: input.logFile,
          derivedData,
          destination: SLOTLESS_BUILD_DESTINATION,
          extraSettings: [...input.extraSettings, ...slotlessBuildSettings(input.argv), ...(cache?.settings ?? [])],
          env: { ...process.env, OPPI_HEAVY_HELD: heavy.heldEnv },
        });
        phase.endedAt = nowEpoch();
        phase.code = result.code;
        phase.hung = result.hung;
        phase.volumeLost = result.volumeLost;
        phase.uncertain = !result.stop.quiescent || session.canceled;
        releaseCheckout = result.stop.quiescent;
      } finally {
        heavy.lock?.release();
      }
      if (phase.code === 0 && !phase.uncertain && !phase.hung) {
        settleIncrementalBuild(derivedData);
        if (key) recordBuild(derivedData, key, keyNow);
      }
    }
    if (phase.code === 0 && !phase.uncertain && input.cloneFor) {
      try {
        const products = cloneProducts(derivedData, input.cloneFor.runDir, log);
        if (input.cloneFor.stripUnitTests) {
          const removed = stripUnitTestBundles(products);
          if (removed.length) log(`[sim-pool] UI/E2E run: removed ${removed.length} unit-test bundle entries from the cloned app`);
        }
        phase.xctestrun = findXctestrun(products, input.cloneFor.scheme);
        log(`[sim-pool] Test products: ${products}`);
        log(`[sim-pool] xctestrun: ${phase.xctestrun}`);
      } catch (error) {
        log(`[sim-pool] ${error instanceof Error ? error.message : String(error)}`);
        phase.code = 1;
      }
    }
  } finally {
    if (releaseCheckout) checkoutLock.release();
  }
  return phase;
}

function removeXctestruns(products: string, scheme: string): void {
  if (!existsSync(products)) return;
  for (const name of readdirSync(products)) {
    if (name.startsWith(`${scheme}_`) && name.endsWith(".xctestrun")) rmSync(join(products, name), { force: true });
  }
}

/**
 * Resolve the shared SwiftPM checkouts for this Package.resolved once, strictly from its pins,
 * under an exclusive lock. Builds read them with resolution and updates off, and a new
 * Package.resolved gets a new directory, so readers need no lock. Returns the failure, if any.
 */
async function resolveSharedPackages(
  session: CommandSession,
  config: PoolConfig,
  packages: string,
  scheme: string,
  buildLog: string,
): Promise<{ code: number; uncertain: boolean; volumeLost?: string } | undefined> {
  const lockFile = `${packages}.lock`;
  if (!existsSync(packagesResolvedMarker(packages))) {
    const exclusive = await waitForFlock(lockFile, "exclusive", session, () =>
      log(`[sim-pool] another build is resolving Swift packages into ${packages}; waiting`),
    );
    if (!exclusive) return { code: session.cancelExitCode(), uncertain: true };
    try {
      if (!existsSync(packagesResolvedMarker(packages))) {
        mkdirSync(packages, { recursive: true });
        const logFile = buildLog.replace(/\.log$/, ".packages.log");
        log(`[sim-pool] Resolving Swift packages into ${packages} (log: ${logFile})`);
        const result = await runXcodebuildAttempt({
          session,
          config,
          command: "xcodebuild",
          // xcodebuild requires a scheme alongside -derivedDataPath.
          argv: [
            "-resolvePackageDependencies", "-project", "Oppi.xcodeproj", "-scheme", scheme,
            "-clonedSourcePackagesDirPath", packages, "-onlyUsePackageVersionsFromResolvedFile",
          ],
          logFile,
          derivedData: checkoutDerivedData(config.buildBase),
          destination: SLOTLESS_BUILD_DESTINATION,
          extraSettings: [],
        });
        if (result.code !== 0 || !result.stop.quiescent || session.canceled) {
          log(`[sim-pool] Swift package resolution failed; see ${logFile}`);
          return { code: result.code || 1, uncertain: !result.stop.quiescent || session.canceled, volumeLost: result.volumeLost };
        }
        markPackagesResolved(packages);
      }
    } finally {
      exclusive.release();
    }
  }
  return undefined;
}

function pruneOldLogs(logDir: string): void {
  if (!existsSync(logDir)) {
    return;
  }
  const cutoff = Date.now() - 3 * 24 * 60 * 60 * 1000;
  for (const name of readdirSync(logDir)) {
    if (!/^(?:pool|build)-.*\.(log|json|summary\.json)$/.test(name)) {
      continue;
    }
    const path = join(logDir, name);
    try {
      if (statSync(path).mtimeMs < cutoff) {
        rmSync(path, { force: true });
      }
    } catch {
      // keep going
    }
  }
}

type VideoSession = {
  supervised: Supervised;
  path: string;
  logPath: string;
  ready: boolean;
};

async function startVideoRecording(
  session: CommandSession,
  config: PoolConfig,
  slot: number,
  udid: string,
  stamp: string,
): Promise<VideoSession | null> {
  if (config.videoPolicy === "off") {
    return null;
  }
  mkdirSync(config.videoDir, { recursive: true });
  const baseName = config.videoName || `pool-${slot}-${stamp}`;
  const path = join(config.videoDir, `${baseName}.mp4`);
  const logPath = join(config.videoDir, `${baseName}.recordVideo.log`);
  writeFileSync(logPath, "");
  log(`[sim-pool] Recording simulator video (${config.videoPolicy}): ${path}`);
  const errFd = openSync(logPath, "a");
  const spawned = await session.spawn(
    "xcrun",
    ["simctl", "io", udid, "recordVideo", "--codec=h264", path],
    { stdio: ["ignore", "ignore", errFd] },
  );
  closeSync(errFd);
  if (!spawned.ok) {
    log(`[sim-pool] WARNING: simulator video recorder failed to start`);
    return null;
  }
  const deadline = Date.now() + config.videoReadyTimeout * 1000;
  let ready = false;
  while (Date.now() < deadline) {
    if (session.canceled) {
      break;
    }
    const text = existsSync(logPath) ? readFileSync(logPath, "utf8") : "";
    if (text.includes("Recording started")) {
      ready = true;
      log("[sim-pool] Simulator video recording is ready");
      break;
    }
    if (spawned.owned.child.exitCode != null) {
      log(`[sim-pool] WARNING: simulator video recorder exited before readiness; log: ${logPath}`);
      break;
    }
    await sleep(200);
  }
  if (!ready && spawned.owned.child.exitCode == null) {
    log(
      `[sim-pool] WARNING: simulator video recorder did not report readiness within ${config.videoReadyTimeout}s; continuing`,
    );
  }
  return { supervised: spawned.owned, path, logPath, ready };
}

function commandRunExitCode(input: {
  canceled: boolean;
  cancelExitCode: number;
  uncertain: boolean;
  exitCode: number;
}): number {
  if (input.canceled) {
    return input.cancelExitCode;
  }
  if (input.uncertain && input.exitCode === 0) {
    return 1;
  }
  return input.exitCode;
}

export async function commandRun(
  config: PoolConfig,
  rawArgs: string[],
  hooks: { beforeBoot?: (udid: string, wait: boolean) => Promise<boolean> } = {},
): Promise<number> {
  const session = new CommandSession();
  session.installHandlers();
  if (rawArgs[0] !== "--" || rawArgs.length < 2) {
    usage();
  }
  let args = rawArgs.slice(1);
  const missingVolume = buildVolumeMissing(config.appleDir);
  if (missingVolume) {
    log(`error: INFRASTRUCTURE failure: ${missingVolume}`);
    return 1;
  }
  applyRunCheckout(config);
  const normalized = normalizeCommandArgs(config, args);
  args = normalized.args;
  if (normalized.log) {
    log(normalized.log);
  }
  validateCommandGuardrails(config, args);
  const split = splitRunCommand(args);
  const extraSettings = applyPoolBuildSettings(config, split.argv);
  const plan: RunPlan = isXcodebuild(split.command) ? planRun(split.argv) : { kind: "slot", readsDerivedData: true };
  const runStart = nowEpoch();
  let owned: OwnedSlot | undefined;
  let cleanBootOwed = false;
  let build: BuildPhase | undefined;
  let sharedDerivedData: HeldLock | undefined;
  const slotWaitStartHolder = { value: runStart };
  const slotWaitEndHolder = { value: runStart };
  let uncertain = false;
  let videoSession: VideoSession | null = null;
  let simUdId = "";
  let finalArtifact = "";
  let logFile = "";
  let derivedData = "";
  let testToken: Awaited<ReturnType<typeof takeHeavyGate>> | undefined;
  let testTokenWait = 0;
  let exitCode = 1;
  let hangDetected = false;
  let hostCrash: string | undefined;
  let stalledBeforeProjectOpen = false;
  /** The run waits for a simulator, or for its reboot: an error now is the machine's (NO_SIMULATOR_LINE). */
  let lacksSimulator = false;
  let failedBefore = false;
  let sampleOutput: string | undefined;
  let volumeLost: string | undefined;
  let attemptsUsed = 0;
  let testCompletion: TestCompletion | undefined;
  let testResults: RecordedResults | undefined;
  let completionMetadata: Record<string, unknown> = {};
  let prepStart = runStart;
  let prepEnd = runStart;
  let simPrep = 0;
  let slotReset = 0;
  let xcodeStart = runStart;
  let xcodeEnd = runStart;
  let videoPath: string | undefined;
  let videoRecording: Record<string, unknown> | undefined;
  const attemptArtifacts: string[] = [];
  const logDir = join(config.buildBase, "logs");
  mkdirSync(logDir, { recursive: true });
  pruneOldLogs(logDir);
  pruneRunDirectories(config.buildBase);
  const logStamp = () => new Date().toISOString().replace(/[-:]/g, "").replace("T", "-").slice(0, 15);
  const stamp = logStamp();
  let testArgv = split.argv;
  let completionArgv: string[] | undefined;
  try {
    if (plan.kind === "build" || plan.kind === "split") {
      const runDir = plan.kind === "split" ? runDirectory(config.buildBase, stamp) : undefined;
      // OPPI_SIM_POOL_PRODUCTS_DIR: a build-for-testing caller (unit-shards) gets its own clone
      // of the products, taken under the same checkout lock as the build.
      const productsDir = process.env.OPPI_SIM_POOL_PRODUCTS_DIR;
      const scheme = extractFlagValue("-scheme", plan.buildArgv);
      const cloneFor =
        plan.kind === "split" && runDir
          ? { runDir, scheme: plan.scheme, stripUnitTests: selectsOnlyUiTests(plan.testFlags) }
          : plan.kind === "build" && productsDir && scheme && plan.buildArgv.includes("build-for-testing")
            ? { runDir: productsDir, scheme }
            : undefined;
      build = await runBuildPhase({
        session,
        config,
        command: split.command,
        argv: plan.buildArgv,
        extraSettings,
        logFile: join(logDir, `build-${stamp}.log`),
        ...(cloneFor ? { cloneFor } : {}),
      });
      exitCode = build.code;
      hangDetected = build.hung;
      volumeLost = build.volumeLost;
      uncertain = uncertain || build.uncertain;
      if (plan.kind === "build" || build.code !== 0 || !build.xctestrun || !runDir) {
        return commandRunExitCode({
          canceled: session.canceled,
          cancelExitCode: session.cancelExitCode(),
          uncertain,
          exitCode,
        });
      }
      testArgv = withUnitDiagnosticsOff(split.argv, ["test-without-building", "-xctestrun", build.xctestrun, ...plan.testFlags]);
      completionArgv = split.argv;
      derivedData = runDir;
    } else if (plan.readsDerivedData) {
      // The caller's own test-without-building reads products built in this checkout's
      // DerivedData; keep a rebuild from replacing them mid-run.
      derivedData = checkoutDerivedData(config.buildBase);
      mkdirSync(derivedData, { recursive: true });
      sharedDerivedData = await waitForFlock(`${derivedData}.lock`, "shared", session, () =>
        log(`[sim-pool] this checkout is building (${derivedData}); waiting to read its products`),
      );
      if (!sharedDerivedData) {
        uncertain = true;
        return session.cancelExitCode();
      }
    } else {
      derivedData = runDirectory(config.buildBase, stamp);
      completionArgv = completionArgvForXctestrun(split.argv);
    }
    // The machine-wide cap on concurrent test phases. Taken before the simulator slot, so a run
    // that waits for it holds no simulator and boots nothing; held until the run's cleanup.
    // Lock order: (checkout dd.lock shared) -> ui-suite -> simulator slot -> sim-first-boot. No
    // holder of a later lock waits for an earlier one, and the build phase has released its
    // xcode-build slot and exclusive checkout lock by now, so tokens cannot deadlock with either.
    const tokenStart = nowEpoch();
    lacksSimulator = true;
    testToken = await takeHeavyGate(session, config, "ui-suite", "starting a queued test run", config.testSlotWaitSeconds);
    testTokenWait = nowEpoch() - tokenStart;
    slotWaitStartHolder.value = nowEpoch();
    const acquired = await acquireRunSlot(config, ["run", ...args], session);
    owned = acquired.owned;
    cleanBootOwed = acquired.cleanBoot;
    slotWaitEndHolder.value = nowEpoch();
    const slotOwner = owned;
    session.onBeforeSpawn = () => {
      beginPublishing(slotOwner);
    };
    session.onSpawned = (child) => {
      recordOwnedPgid(slotOwner, child.pgid);
    };
    if (session.canceled) {
      uncertain = true;
      return session.cancelExitCode();
    }
    log(`[sim-pool] Acquired slot ${owned.slot}`);
    const ensured = await ensureSim(session, config, owned.slot);
    simUdId = ensured.udid;
    mkdirSync(derivedData, { recursive: true });
    log(`[sim-pool] Simulator: ${poolDeviceName(owned.slot)} (${simUdId})`);
    log(`[sim-pool] DerivedData: ${derivedData}`);
    prepStart = nowEpoch();
    const bootUdid = simUdId;
    const beforeBoot = hooks.beforeBoot;
    await prepareSimulator(
      session,
      config,
      bootUdid,
      "normal",
      beforeBoot && ((wait) => beforeBoot(bootUdid, wait)),
      cleanBootOwed,
      ensured.created,
    );
    cleanBootOwed = false;
    const resetStart = nowEpoch();
    await resetSlotAppState(session, bootUdid);
    slotReset = nowEpoch() - resetStart;
    log(`[sim-pool] Reset app state on ${bootUdid} (${APP_BUNDLE_ID} uninstalled, keychain cleared, ${slotReset}s)`);
    prepEnd = nowEpoch();
    lacksSimulator = false;
    // Stamped once the slot is held, not at run start: runs that start in the same second and take the
    // same slot one after the other (shards queued behind busy slots) must not share, and so overwrite,
    // one log and summary. A slot is held for more than a second, so its holders' stamps differ.
    const slotStamp = logStamp();
    const baseLog = join(logDir, `pool-${owned.slot}-${slotStamp}.log`);
    const baseArtifact = baseLog.replace(/\.log$/, ".json");
    finalArtifact = baseLog.replace(/\.log$/, ".summary.json");
    log(`[sim-pool] Log: ${baseLog}`);
    videoSession = await startVideoRecording(session, config, owned.slot, simUdId, slotStamp);
    logFile = baseLog;
    xcodeStart = nowEpoch();
    let attempt = 0;
    exitCode = 0;
    simPrep = prepEnd - prepStart;
    while (true) {
      if (session.canceled) {
        uncertain = true;
        exitCode = session.cancelExitCode();
        break;
      }
      attemptsUsed = attempt + 1;
      let artifactFile = baseArtifact;
      const attemptStart = nowEpoch();
      if (attempt > 0) {
        // A test that already failed is the change's to answer for, whatever becomes of the simulator.
        failedBefore ||= redInLog(readFileSync(logFile, "utf8")).length > 0;
        lacksSimulator = !failedBefore;
        logFile = baseLog.replace(/\.log$/, `-retry${attempt}.log`);
        artifactFile = baseArtifact.replace(/\.json$/, `-retry${attempt}.json`);
        log(`[sim-pool] Retry ${attemptsUsed}/${config.hangRetries + 1} — log: ${logFile}`);
        await prepareSimulator(session, config, simUdId, "recovery");
        lacksSimulator = false;
      }
      const attemptArgs = buildAttemptCommand(attempt, testArgv);
      if (attempt > 0) {
        const bundle = extractFlagValue("-resultBundlePath", attemptArgs);
        if (bundle) {
          log(`[sim-pool] Retry result bundle: ${bundle}`);
        }
      }
      const result = await runXcodebuildAttempt({
        session,
        config,
        command: split.command,
        argv: attemptArgs,
        ...(completionArgv ? { completionArgv: buildAttemptCommand(attempt, completionArgv) } : {}),
        logFile,
        derivedData,
        destination: `platform=iOS Simulator,id=${simUdId}`,
        // The test phase runs prebuilt products; build settings went to the build phase.
        extraSettings: build ? [] : extraSettings,
        // Tests that need a checkout file read OPPI_SOURCE_ROOT: #filePath is a mapped path.
        env: {
          TEST_RUNNER_OPPI_SOURCE_ROOT: config.oppiRoot,
          ...process.env,
          // A nested heavy.sh ui-suite inside the test run must not wait on the token we hold.
          ...(testToken ? { OPPI_HEAVY_HELD: testToken.heldEnv } : {}),
        },
      });
      exitCode = result.code;
      hangDetected = hangDetected || result.hung;
      volumeLost = result.volumeLost;
      testCompletion = result.completion;
      stalledBeforeProjectOpen = Boolean(result.stalledBeforeProjectOpen);
      sampleOutput = result.sampleOutput;
      testResults = result.testResults;
      completionMetadata = {
        ...(result.completion ? {
          completion_hang_detected: true,
          test_completion: result.completion,
          xcodebuild_exit_code: result.rawCode,
          xcodebuild_signal: result.rawSignal,
        } : {}),
        ...(result.testResults ? { test_results: result.testResults } : {}),
      };
      if (!result.stop.quiescent) {
        uncertain = true;
        exitCode = exitCode || 1;
        break;
      }
      // Its log and artifact folder went with the volume; a retry would build on nothing.
      if (volumeLost) break;
      const attemptEnd = nowEpoch();
      writeJsonArtifact({
        artifactPath: artifactFile,
        scope: "attempt",
        startedAt: attemptStart,
        endedAt: attemptEnd,
        attemptNumber: attemptsUsed,
        attemptCount: attemptsUsed,
        hangDetected: result.hung,
        extra: {
          ...completionMetadata,
          ...(stalledBeforeProjectOpen ? { stalled_before_project_open: true } : {}),
          ...(sampleOutput != null ? { sample_output: sampleOutput } : {}),
        },
        slot: owned.slot,
        udid: simUdId,
        derivedData,
        logFile,
        exitCode,
      });
      attemptArtifacts.push(artifactFile);
      if (result.hung && !result.completion && attempt < config.hangRetries) {
        // A crashed host crashes the same way after a simulator erase; only a silent hang is worth retrying.
        // Never opening the project (no Resolve Package Graph) is a held .xcodeproj, not a dirty simulator.
        hostCrash = hostCrashLine(readFileSync(logFile, "utf8"));
        if (hostCrash) {
          log(`[sim-pool] Skipping simulator retry: the test host crashed (${hostCrash})`);
        } else if (!result.stalledBeforeProjectOpen) {
          log("[sim-pool] Retrying after simulator hang recovery...");
          attempt += 1;
          continue;
        }
      }
      break;
    }
    xcodeEnd = nowEpoch();
    if (stalledBeforeProjectOpen && exitCode !== 0 && !failedBefore) log(`${NO_SIMULATOR_LINE}xcodebuild stalled before it opened the project`);
    if (videoSession) {
      const completed = await session.complete(videoSession.supervised, {
        stopFirst: true,
        firstSignal: "SIGINT",
      });
      if (!completed.stop.quiescent) {
        uncertain = true;
      }
      const keep =
        config.videoPolicy === "always" ||
        (config.videoPolicy === "on-failure" && (exitCode !== 0 || hangDetected));
      const size = existsSync(videoSession.path) ? fileSize(videoSession.path) : 0;
      let deletedReason: string | undefined;
      if (keep && existsSync(videoSession.path)) {
        videoPath = videoSession.path;
        log(`[sim-pool] Video saved: ${videoSession.path}`);
      } else if (existsSync(videoSession.path)) {
        rmSync(videoSession.path, { force: true });
        deletedReason = config.videoPolicy === "on-failure" && exitCode === 0 && !hangDetected ? "passed" : "missing";
        if (deletedReason === "passed") {
          log("[sim-pool] Video discarded after passing run (policy: on-failure)");
        }
      }
      videoRecording = {
        policy: config.videoPolicy,
        path: videoSession.path,
        retained: Boolean(videoPath),
        ready: videoSession.ready,
        log_path: videoSession.logPath,
        stop_status: completed.stop.quiescent ? 0 : 1,
        size_bytes: size,
        ...(deletedReason ? { deleted_reason: deletedReason } : {}),
      };
      videoSession = null;
    }
    if (!config.keepBooted && simUdId) {
      log(`[sim-pool] Shutting down pool simulator ${simUdId}`);
      const shutdown = await runXcrun(session, ["simctl", "shutdown", simUdId]);
      if (
        !shutdown.stop.quiescent ||
        (shutdown.code !== 0 && !simctlAlreadyInRequestedState(["shutdown"], shutdown.stderr))
      ) {
        uncertain = true;
      }
    }
    if (session.canceled) {
      uncertain = true;
      exitCode = session.cancelExitCode();
    }
  } catch (error) {
    uncertain = true;
    if (session.canceled) {
      exitCode = session.cancelExitCode();
    } else {
      if (lacksSimulator) log(`${NO_SIMULATOR_LINE}${error instanceof Error ? error.message : String(error)}`);
      throw error;
    }
  } finally {
    if (videoSession && !videoSession.supervised.retired) {
      const completed = await session.complete(videoSession.supervised, {
        stopFirst: true,
        firstSignal: "SIGINT",
      });
      if (!completed.stop.quiescent) {
        uncertain = true;
      }
    }
    const stopped = await session.dispose();
    if (!stopped.quiescent) {
      uncertain = true;
    }
    sharedDerivedData?.release();
    testToken?.lock.release();
    const slotWaitStart = slotWaitStartHolder.value;
    const slotWaitEnd = slotWaitEndHolder.value;
    const runEnd = nowEpoch();
    const buildMetadata = build ? { build_phase: buildPhaseMetadata(build) } : {};
    if (build && !owned) {
      // Slotless build (no test action), or a test run whose build failed.
      const artifactPath = build.logFile.replace(/\.log$/, ".summary.json");
      try {
        writeJsonArtifact({
          artifactPath,
          scope: "final",
          startedAt: build.startedAt,
          endedAt: build.endedAt,
          attemptNumber: 1,
          attemptCount: 1,
          hangDetected: build.hung,
          slot: null,
          udid: null,
          derivedData: build.derivedData,
          logFile: build.logFile,
          exitCode: uncertain && exitCode === 0 ? 1 : exitCode,
          extra: {
            ...buildMetadata,
            ...(uncertain ? { incomplete: true } : {}),
            timing_breakdown_seconds: {
              checkout_lock_wait: build.lockWaitSeconds,
              xcode_build_slot_wait: build.heavyWaitSeconds,
              build: build.endedAt - build.startedAt,
              total_wall: runEnd - runStart,
            },
          },
        });
        log(`[sim-pool] Artifact: ${artifactPath}`);
        if (!uncertain) {
          printSummary({
            logFile: build.logFile,
            exitCode,
            startedAt: build.startedAt,
            endedAt: build.endedAt,
            totalStartedAt: runStart,
            totalEndedAt: runEnd,
            attemptCount: 1,
            hangDetected: build.hung,
            slotWait: 0,
            simPrep: 0,
            artifactPath,
            derivedData: build.derivedData,
            build,
          });
        }
      } catch {
        uncertain = true;
      }
    }
    if (owned && finalArtifact && !uncertain) {
      try {
        writeJsonArtifact({
          artifactPath: finalArtifact,
          scope: "final",
          startedAt: xcodeStart,
          endedAt: xcodeEnd,
          attemptNumber: attemptsUsed,
          attemptCount: attemptsUsed,
          hangDetected,
          slot: owned.slot,
          udid: simUdId,
          derivedData,
          logFile,
          exitCode,
          extra: {
            ...completionMetadata,
            attempt_artifacts: attemptArtifacts,
            ...(hostCrash ? { host_crash_line: hostCrash } : {}),
            ...(stalledBeforeProjectOpen ? { stalled_before_project_open: true } : {}),
            ...(sampleOutput != null ? { sample_output: sampleOutput } : {}),
            ...(videoPath ? { video_path: videoPath } : {}),
            ...(videoRecording ? { video_recording: videoRecording } : {}),
            ...buildMetadata,
            timing_breakdown_seconds: {
              ...(build ? {
                checkout_lock_wait: build.lockWaitSeconds,
                xcode_build_slot_wait: build.heavyWaitSeconds,
                build: build.endedAt - build.startedAt,
              } : {}),
              ui_suite_slot_wait: testTokenWait,
              slot_wait: slotWaitEnd - slotWaitStart,
              simulator_prepare: simPrep,
              simulator_reset: slotReset,
              xcodebuild: xcodeEnd - xcodeStart,
              total_wall: runEnd - runStart,
            },
            timing_phase_epochs: {
              run_start: runStart,
              run_end: runEnd,
              ...(build ? { build_start: build.startedAt, build_end: build.endedAt } : {}),
              slot_wait_start: slotWaitStart,
              slot_wait_end: slotWaitEnd,
              simulator_prepare_start: prepStart,
              simulator_prepare_end: prepEnd,
              xcodebuild_start: xcodeStart,
              xcodebuild_end: xcodeEnd,
            },
          },
        });
        log(`[sim-pool] Artifact: ${finalArtifact}`);
        printSummary({
          logFile,
          exitCode,
          startedAt: xcodeStart,
          endedAt: xcodeEnd,
          totalStartedAt: runStart,
          totalEndedAt: runEnd,
          attemptCount: attemptsUsed,
          hangDetected,
          slotWait: slotWaitEnd - slotWaitStart,
          simPrep,
          artifactPath: finalArtifact,
          videoPath,
          derivedData,
          build,
          completion: testCompletion,
          testResults,
          hostCrash,
          stalledBeforeProjectOpen,
          knownSerial: isKnownSerialTestRun(completionArgv ?? testArgv),
        });
      } catch {
        uncertain = true;
      }
    } else if (owned && finalArtifact && uncertain) {
      try {
        writeJsonArtifact({
          artifactPath: finalArtifact,
          scope: "final",
          startedAt: runStart,
          endedAt: runEnd,
          attemptNumber: attemptsUsed,
          attemptCount: attemptsUsed,
          hangDetected,
          slot: owned.slot,
          udid: simUdId,
          derivedData,
          logFile: logFile || finalArtifact,
          exitCode: session.canceled ? session.cancelExitCode() : exitCode || 1,
          extra: { incomplete: true },
        });
      } catch {
        // keep original error
      }
    }
    if (owned) {
      if (!stopped.quiescent) {
        releaseUncertain(owned, stopped.note ?? "run ended without proven quiescence");
      } else {
        // A canceled run or a stopped hung xcodebuild may leave the simulator half-broken
        // (dead audio); the next run on this slot boots it clean.
        const interrupted = cleanBootOwed || session.canceled || hangDetected;
        releaseReusable(owned, undefined, interrupted ? INTERRUPTED_NOTE : undefined);
      }
    }
    // Last, so it is the line a gate's cause guess and a shard runner read (gate-report.ts, unit-shards.ts).
    if (volumeLost) log(`error: INFRASTRUCTURE failure: ${volumeLost}; not a build or test failure of this change. Run again once the build volume is back.`);
  }
  return commandRunExitCode({
    canceled: session.canceled,
    cancelExitCode: session.cancelExitCode(),
    uncertain,
    exitCode,
  });
}

export type PruneKeep = { start: number; end: number } | null;

export function parsePruneKeepSlots(spec: string): { start: number; end: number } {
  const match = /^([0-9]+)-([0-9]+)$/.exec(spec);
  if (!match) {
    die(`invalid --keep-slots '${spec}' (expected START-END)`);
  }
  const start = Number(match[1]);
  const end = Number(match[2]);
  if (end < start) {
    die(`invalid --keep-slots '${spec}' (END must be >= START)`);
  }
  return { start, end };
}

export function pruneBuildKind(base: string): "pool" | "derived" | "mac-stale" | null {
  switch (base) {
    case "logs":
    case "videos":
    case "ci":
    case "privacy":
      return null;
    default:
      break;
  }
  if (/^pool-[0-9]+$/.test(base)) {
    return "pool";
  }
  if (base.startsWith("derived-data-")) {
    return "derived";
  }
  if (base.startsWith("mac-")) {
    return "mac-stale";
  }
  return null;
}

function canonical(path: string): string {
  return realpathSync.native(path);
}

export function commandPruneCache(config: PoolConfig, args: string[]): number {
  let apply = false;
  let keep: PruneKeep = null;
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === "--apply") {
      apply = true;
      continue;
    }
    if (arg === "--keep-slots") {
      const spec = args[i + 1];
      if (!spec) {
        die("usage: sim-pool.sh prune-cache [--apply] [--keep-slots START-END]");
      }
      keep = parsePruneKeepSlots(spec);
      i += 1;
      continue;
    }
    if (arg.startsWith("--keep-slots=")) {
      keep = parsePruneKeepSlots(arg.slice("--keep-slots=".length));
      continue;
    }
    die("usage: sim-pool.sh prune-cache [--apply] [--keep-slots START-END]");
  }

  const gitRoot = gitTopLevel(process.cwd());
  if (!gitRoot) {
    die("prune-cache requires a Git checkout");
  }
  if (!existsSync(join(gitRoot, "clients", "apple"))) {
    die("prune-cache: checkout is missing clients/apple");
  }
  if (config.oppiRootFromEnv) {
    try {
      if (canonical(config.oppiRoot) !== canonical(gitRoot)) {
        die(`prune-cache: OPPI_ROOT '${config.oppiRoot}' does not match Git checkout '${gitRoot}'`);
      }
    } catch {
      die("prune-cache: OPPI_ROOT is not resolvable");
    }
  }
  const appleDir = join(gitRoot, "clients", "apple");
  const buildBase = join(appleDir, ".build");
  // The link to the OPPI_BUILD_ROOT folder is ours to follow; any other symlinked root is refused.
  const managedBuild = isManagedBuildLink(appleDir);
  for (const path of [gitRoot, appleDir, ...(managedBuild ? [] : [buildBase])]) {
    try {
      if (statSync(path).isSymbolicLink?.() || (existsSync(path) && statSync(path).isSymbolicLink())) {
        die("prune-cache: refusing symlinked cleanup root");
      }
    } catch {
      // missing handled below
    }
  }
  if (existsSync(gitRoot) && (lstatIsSymlink(gitRoot) || lstatIsSymlink(appleDir) || (!managedBuild && existsSync(buildBase) && lstatIsSymlink(buildBase)))) {
    die("prune-cache: refusing symlinked cleanup root");
  }
  if (!existsSync(buildBase)) {
    log(`[sim-pool] prune-cache: no ${buildBase}`);
    return 0;
  }
  if (!statSync(buildBase).isDirectory()) {
    die(`prune-cache: cleanup root is not a directory: ${buildBase}`);
  }
  if (!apply) {
    log(
      "[sim-pool] prune-cache: dry-run (pass --apply to delete idle pool dirs with a slot lease; derived-data-* and mac-* need an exclusive lease and are skipped on apply)",
    );
  }
  let status = 0;
  for (const name of readdirSync(buildBase)) {
    const path = join(buildBase, name);
    const kind = pruneBuildKind(name);
    if (!kind) {
      continue;
    }
    if (lstatIsSymlink(path)) {
      log(`[sim-pool] prune-cache: skipping symlinked ${path}`);
      continue;
    }
    if (!statSync(path).isDirectory()) {
      log(`[sim-pool] prune-cache: skipping non-directory ${path}`);
      continue;
    }
    if (kind === "pool") {
      const slot = Number(name.slice("pool-".length));
      if (keep && slot >= keep.start && slot <= keep.end) {
        log(`[sim-pool] prune-cache: keeping ${path} (--keep-slots ${keep.start}-${keep.end})`);
        continue;
      }
      if (!apply) {
        log(`[sim-pool] prune-cache: would delete ${path}`);
        continue;
      }
      const acquired = tryAcquireSlot({ lockDir: config.lockDir, slot, argv: ["prune-cache"] });
      if (!acquired.ok) {
        log(`[sim-pool] prune-cache: skipping busy or quarantined slot ${slot} (${acquired.reason})`);
        continue;
      }
      log(`[sim-pool] prune-cache: deleting ${path}`);
      try {
        rmSync(path, { recursive: true, force: false });
        if (existsSync(path)) {
          throw new Error("path remains");
        }
        releaseReusable(acquired.owned);
      } catch {
        log(`[sim-pool] prune-cache: failed to delete ${path}`);
        // In-process rm has no child group to record. A proven-empty group must
        // not leave the slot permanently uncertain; CLI still fails.
        releaseReusable(acquired.owned);
        status = 1;
      }
      continue;
    }
    if (!apply) {
      log(`[sim-pool] prune-cache: would delete if exclusive ${path}`);
      continue;
    }
    log(`[sim-pool] prune-cache: skipping ${path} (no exclusive lease)`);
  }
  return status;
}

function lstatIsSymlink(path: string): boolean {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

export function usage(): never {
  process.stderr.write(`Usage:
  sim-pool.sh run [--root <checkout>] [--device-profile NAME] -- <xcodebuild args...>
  sim-pool.sh claim --device-profile NAME [--owner SESSION-ID]
  sim-pool.sh release [UDID] [--owner SESSION-ID]
  sim-pool.sh reap
  sim-pool.sh retire
  sim-pool.sh self-test
  sim-pool.sh status
  sim-pool.sh shutdown-idle
  sim-pool.sh prune-cache [--apply] [--keep-slots START-END]

--root PATH is the Oppi checkout or worktree to test (also clients/apple).
It overrides OPPI_ROOT. run always executes xcodebuild in that checkout's
clients/apple, even if the script was launched from another tree.

--device-profile NAME (or OPPI_SIM_DEVICE_PROFILE) selects a named lane:
  iphone  iPhone 16 Pro, run slots 0-7 (the default pool), claim slots 20-27
  ipad    iPad mini (A17 Pro), run slots 8-11, claim slots 40-47
  duo     iPhone Duo on iOS 27.1, run slot 12, claim slots 30-37
  ipad-large  iPad Pro 13-inch (M5), run slot 13, claim slots 50-57
Explicit OPPI_SIM_DEVICE_TYPE, OPPI_SIM_RUNTIME, OPPI_SIM_POOL_SLOT_START, and
OPPI_SIM_POOL_COUNT override the profile. A lane stays inside the slot map:
loadConfig refuses a run range past OPPI_SIM_POOL_MAX_SLOT (57), because a
simulator outside the map is one nothing else knows about. A lane of your own
takes a free slot inside 14-19, or claims a simulator.
Every command builds with DEVELOPER_DIR, defaulting to the Xcode in
xcode-toolchain.txt (Xcode 27.1); an explicit DEVELOPER_DIR wins.

run builds outside the simulator slots. Every build goes to one DerivedData per
checkout (clients/apple/.build/dd) for a generic arm64 simulator, under a
checkout lock and one of the machine-wide heavy.sh xcode-build slots
(OPPI_HEAVY_XCODE_BUILD, default 2). Every test phase takes one of the
machine-wide ui-suite slots (OPPI_HEAVY_UI_SUITE, default 8) before it takes a
simulator, waiting at most OPPI_SIM_POOL_WAIT seconds (default 1800) and logging
the wait. A build with no test action
(build, build-for-testing) takes no simulator at all. A test run builds, clones
the products into .build/runs/<run> (APFS clone), then acquires a pool slot
only for test-without-building -xctestrun on that clone, so every slot and
device profile reuses one build and a rebuild cannot change running tests.
A caller's own test-without-building runs in a slot against .build/dd (or its
-xctestrun). run injects -destination and -derivedDataPath and releases the
slot on exit. An already-booted pool
simulator is reused unless OPPI_SIM_POOL_FORCE_CLEAN_BOOT=1 or, on an iPad
profile, it remembers a floating (compact) window for the app or a floating
keyboard: SpringBoard and the keyboard keep
them across uninstalls, so the pool shuts such a slot down, forgets
them, and boots it again (and a slot it boots anyway forgets them first). Pool simulators
stay booted after a run unless OPPI_SIM_POOL_KEEP_BOOTED=0; at the end of each
run, claim, and release the reaper shuts down pool simulators idle for
OPPI_SIM_POOL_IDLE_MINUTES (15) except the OPPI_SIM_POOL_KEEP_WARM (2) most
recently used. Before booting, the
pool shuts down least recently used idle pool simulators to keep at most
OPPI_SIM_POOL_MAX_BOOTED (8) simulators booted, counting simulators it does not
manage; when nothing is idle it waits up to OPPI_SIM_POOL_WAIT seconds for
capacity and then fails, never booting past the ceiling. Unused simulator
daemons are disabled unless OPPI_SIM_SLIM=0. Compiler index store is
disabled unless OPPI_SIM_POOL_INDEX_STORE=1 or the command already sets
COMPILER_INDEX_STORE_ENABLE. Ordinary run does not delete unavailable
simulators or CoreSimulator device caches.

claim gives the calling Oppi session (OPPI_CALLER_SESSION_ID, or --owner, which takes a
live session id and not a label: the reaper looks the owner up with the oppi CLI and
frees a claim at once whose session it cannot find) its
own booted, slimmed simulator for the profile and prints its UDID on stdout.
Claiming again returns the same simulator (waiting if a reaper is working on
it) and boots it if the reaper shut it down. release shuts down the owner's
claimed simulators (or just UDID) and frees their slots. The reaper frees a
claim once its owner session is stopped or gone and shuts down a claimed
simulator whose owner has been idle, and has not claimed, for
OPPI_SIM_POOL_IDLE_MINUTES (the claim stays). Owners are checked with the oppi
CLI, again right before each shutdown; when that fails, claims are left alone.

reap applies that idle policy once. There is no background reaper: an idle
simulator stays booted until the next pool command (a canceled run skips its
pass). OPPI_SIM_POOL_IDLE_MINUTES=0 turns the reaper off.

retire deletes pool simulators (Oppi-Pool-N) that no lane is likely to want
again, and reap runs it after its idle pass, so OPPI_SIM_POOL_IDLE_MINUTES=0
turns that off too; the retire command runs the same pass on its own. A device
goes only when all of these hold: it is Shutdown, no lease or claim holds its
slot (a claim outlives a shutdown, so a claimed device is never retired), and
CoreSimulator's lastUsedAt is older than OPPI_SIM_POOL_RETIRE_DAYS (14; 0 turns
retirement by age off; fractions count, so 0.0001 is about 9 s). Under the slot
lease it re-lists and confirms the same UDID is still Shutdown before 'simctl
delete', drops the slot's state file so the next run creates the device again
(and pays its first boot), and logs the bytes freed. A device that never booted
has no lastUsedAt and is left alone.

In the same pass, a shut-down, unclaimed pool simulator holding more than
OPPI_SIM_POOL_DEVICE_CAP_GB (24 GiB; 0 turns the cap off) first loses its
symbolication cache and data/var/db/diagnostics, then is measured again and
deleted if it is still over. data/var/db/uuidtext is left alone, so a busy
slot rests at 13-16 GiB and only runaway growth trips the cap.

Every pool shutdown (reap, shutdown-idle, release, boot capacity) also deletes
that simulator's data/Library/Caches/com.apple.coresymbolicationd, which grows
by one entry per installed app binary, once the device is confirmed Shutdown
and its slot is still leased. Booted, claimed-by-another, and non-pool
simulators keep theirs, and so does a cache reached through a symlink. The log
line reports the bytes freed.

shutdown-idle acquires each slot with flock and records child process groups.
Existing live, legacy, claimed, and flock-v1 in-flight slots are skipped. gated-v1
in-flight/uncertain reclaim when recorded groups are idle or the ledger is
proven empty. Booted is rechecked as device state, not idleness. Killing xcrun
does not mean CoreSimulator finished.

prune-cache dry-runs this checkout's numeric pool-* dirs (per-slot DerivedData
from before builds moved to .build/dd), derived-data-*, and one-off mac-*
experiment dirs. run itself drops cloned products of finished runs after an
hour and run directories after three days. --apply deletes pool-* only after acquiring the
slot lease. derived-data-* and mac-* are skipped on apply (no exclusive lease).
`);
  process.exit(1);
}
