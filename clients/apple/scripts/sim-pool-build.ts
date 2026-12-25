// Build outside the simulator slot.
//
// A simulator slot is only needed to run tests. `sim-pool run` therefore builds
// first, with no slot, into one DerivedData per checkout (`.build/dd`) for a
// generic arm64 simulator, so every slot and every device profile (iPhone, iPad,
// Duo) reuses the same products. A `test` run then clones the products (APFS
// clonefile, instant) into a per-run directory and leases a slot only for
// `test-without-building -xctestrun <clone>`. The clone lets another agent in
// the same checkout rebuild while these tests still run.
//
// Locks, outermost first, all flock(2) held by this process so a crash frees them:
//   1. `.build/dd.lock`: exclusive while building (and cloning), shared while a
//      caller's own `test-without-building` reads `.build/dd` directly.
//   2. a machine-wide `xcode-build` slot from scripts/heavy.sh (same slot files, same gate
//      markers), only around the xcodebuild build itself.
//   3. a machine-wide `ui-suite` slot for the test phase (heavy.sh class; default 8, matching the
//      default iPhone pool's 8 run slots; sim-pool-ops.ts), taken
//      before the simulator slot so a run waiting for it holds no simulator.
//   4. the simulator slot, taken after 1 and 2 are released.
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, lstatSync, mkdirSync, openSync, closeSync, readFileSync, readdirSync, readlinkSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { cpus, homedir, loadavg } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { spawnSync } from "node:child_process";
import { buildRootFor } from "./build-root";
import { cloneDirectory } from "./sim-pool-clone";
import { flockFd, LOCK_EX, LOCK_NB, LOCK_SH, LOCK_UN, processAlive } from "./sim-pool-lock";

/** How `sim-pool run` executes an xcodebuild command. */
export type RunPlan =
  /** No test action: build in `.build/dd` without a slot. */
  | { kind: "build"; buildArgv: string[] }
  /** `test`: build without a slot, then `test-without-building` on a clone in a slot. */
  | { kind: "split"; buildArgv: string[]; testFlags: string[]; scheme: string }
  /** The caller's own `test-without-building` (or an -xctestrun/-testPlan run): a slot, no build. */
  | { kind: "slot"; readsDerivedData: boolean };

const ACTIONS = new Set([
  "build", "build-for-testing", "analyze", "archive", "test", "test-without-building", "clean", "docbuild",
  "install", "installsrc",
]);

// Test-execution flags that belong to `test-without-building`, not the build, with their
// value count. `-only-testing`/`-skip-testing` also come as one `-flag:ID` token.
const TEST_FLAGS: Record<string, number> = {
  "-only-testing": 1,
  "-skip-testing": 1,
  "-resultBundlePath": 1,
  "-resultStreamPath": 1,
  "-test-iterations": 1,
  "-retry-tests-on-failure": 0,
  "-run-tests-until-failure": 0,
  "-test-repetition-relaunch-enabled": 1,
  "-test-timeouts-enabled": 1,
  "-default-test-execution-time-allowance": 1,
  "-maximum-test-execution-time-allowance": 1,
  "-parallel-testing-enabled": 1,
  "-parallel-testing-worker-count": 1,
  "-maximum-parallel-testing-workers": 1,
  "-maximum-concurrent-test-simulator-destinations": 1,
  "-collect-test-diagnostics": 1,
  "-testLanguage": 1,
  "-testRegion": 1,
  "-destination-timeout": 1,
};
// Flags both phases need: coverage is compiled in and collected at test time.
const SHARED_FLAGS: Record<string, number> = { "-enableCodeCoverage": 1 };

export function isXcodebuild(command: string): boolean {
  return basename(command) === "xcodebuild";
}

export function planRun(argv: string[]): RunPlan {
  const actions = argv.filter((arg) => ACTIONS.has(arg));
  // Runs whose test products the caller owns, or whose xctestrun depends on a test plan.
  if (argv.some((arg) => /^-(?:xctestrun|testProductsPath|testPlan|workspace)(?:=|$)/.test(arg))) {
    return { kind: "slot", readsDerivedData: false };
  }
  if (actions.includes("test-without-building")) {
    return { kind: "slot", readsDerivedData: true };
  }
  const buildArgv: string[] = [];
  const testFlags: string[] = [];
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (/^-(?:only|skip)-testing:/.test(arg)) {
      testFlags.push(arg);
      continue;
    }
    if (arg in TEST_FLAGS) {
      const count = TEST_FLAGS[arg];
      testFlags.push(...argv.slice(i, i + 1 + count));
      i += count;
      continue;
    }
    if (arg in SHARED_FLAGS) {
      const count = SHARED_FLAGS[arg];
      buildArgv.push(...argv.slice(i, i + 1 + count));
      testFlags.push(...argv.slice(i, i + 1 + count));
      i += count;
      continue;
    }
    buildArgv.push(arg === "test" ? "build-for-testing" : arg);
  }
  if (!actions.includes("test")) {
    return { kind: "build", buildArgv: argv.slice() };
  }
  const scheme = flagValue("-scheme", argv);
  if (!scheme) {
    return { kind: "slot", readsDerivedData: true };
  }
  return { kind: "split", buildArgv, testFlags, scheme };
}

/**
 * A caller's `test-without-building -xctestrun <Scheme>_*.xctestrun` (unit shards) gets the
 * same early-completion parsing as the `-scheme <Scheme> test` it stands for. Only the
 * test filters carry over; a run with repetition or parallel flags stays unparsed.
 */
export function completionArgvForXctestrun(argv: string[]): string[] | undefined {
  const xctestrun = flagValue("-xctestrun", argv);
  const scheme = xctestrun ? /^([A-Za-z0-9]+)_[^/]*\.xctestrun$/.exec(basename(xctestrun))?.[1] : undefined;
  if (!scheme || !argv.includes("test-without-building")) return undefined;
  const filters = argv.filter((arg) => /^-(?:only|skip)-testing:/.test(arg));
  // Diagnostics collection changes nothing about what a finished summary means.
  const valued = new Set(["-xctestrun", "-collect-test-diagnostics"]);
  const others = argv.filter((arg, i) => !filters.includes(arg) && arg !== "test-without-building" && !valued.has(arg) && !valued.has(argv[i - 1]));
  if (others.length > 0) return undefined;
  return ["-scheme", scheme, "test", ...filters];
}

function flagValue(flag: string, args: string[]): string | undefined {
  const index = args.indexOf(flag);
  return index >= 0 ? args[index + 1] : undefined;
}

export const SLOTLESS_BUILD_DESTINATION = "generic/platform=iOS Simulator";

/** A generic destination has no active arch; build arm64 only, like the slot builds it replaces. */
export function slotlessBuildSettings(argv: string[]): string[] {
  const settings: string[] = [];
  if (!argv.some((arg) => arg.startsWith("ARCHS="))) settings.push("ARCHS=arm64");
  if (!argv.some((arg) => arg.startsWith("ONLY_ACTIVE_ARCH="))) settings.push("ONLY_ACTIVE_ARCH=YES");
  return settings;
}

/**
 * Shared compilation cache for slotless builds. Only pool builds get it; project.yml and
 * Xcode.app builds keep real paths for debugging.
 *
 * - One content-addressed cache (CAS) per Xcode for every checkout, with prefix mapping so
 *   a compile keyed in one worktree hits in another. Measured: a fresh worktree at an
 *   already-built commit built in 51 s instead of 109 s (153 instead of 1,249 CPU-s). A
 *   change anywhere in the Oppi module recompiles that module in full; landing-gate builds
 *   of main's tip keep the common case warm.
 * - SwiftPM checkouts shared by Package.resolved hash, resolved once under an exclusive
 *   lock, read by builds under a shared lock with resolution and updates off.
 * Prefix mapping compiles #filePath to /^src/...; the architecture rule
 * ios-test-no-source-paths keeps tests from opening files through it.
 * OPPI_SIM_POOL_COMPILATION_CACHE=0 turns it off. OPPI_XCODE_CACHE_DIR replaces the parent
 * (default ~/Library/Caches/oppi-xcode), so a cache moved to another volume keeps one folder per Xcode.
 * A build root (build-root.ts: OPPI_BUILD_ROOT mounted, or the one `.build` already links into) holds the CAS and
 * module cache at `<root>/xcode-cache`; the SwiftPM clone stays under the on-disk parent, so a build after the
 * root's contents are lost needs no network.
 * A project generated against a local YuwpKit checkout (YUWPKIT_PATH, marked by `.yuwpkit-path`)
 * resolves that package as a path, which would rewrite the shared clone's state under tag builds in
 * other checkouts, so it gets a clone of its own inside the project.
 */
export type CompilationCache = { root: string; args: string[]; settings: string[]; packages?: string };

export function compilationCache(
  env: NodeJS.ProcessEnv,
  appleDir: string,
  derivedData: string,
  argv: string[],
): CompilationCache | undefined {
  if (env.OPPI_SIM_POOL_COMPILATION_CACHE === "0") return undefined;
  // DEVELOPER_DIR is <Xcode>.app/Contents/Developer; a new Xcode gets a fresh cache, also under
  // an OPPI_XCODE_CACHE_DIR parent.
  const xcode = basename(dirname(dirname(env.DEVELOPER_DIR ?? "/Applications/Xcode.app/Contents/Developer"))).replace(/[^\w.-]/g, "_");
  // An empty value falls back too: join("", xcode) would put the cache in the working directory.
  const diskParent = env.OPPI_XCODE_CACHE_DIR || join(env.HOME ?? homedir(), "Library", "Caches", "oppi-xcode");
  const ramRoot = buildRootFor(appleDir, env);
  const diskRoot = join(diskParent, xcode);
  const root = ramRoot ? join(ramRoot, "xcode-cache", xcode) : diskRoot;
  const settings = [
    "COMPILATION_CACHE_ENABLE_CACHING=YES",
    `COMPILATION_CACHE_CAS_PATH=${join(root, "cas")}`,
    "COMPILATION_CACHE_LIMIT_SIZE=40G",
    "SWIFT_ENABLE_PREFIX_MAPPING=YES",
    "CLANG_ENABLE_PREFIX_MAPPING=YES",
    "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
    "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES",
    `MODULE_CACHE_DIR=${join(root, "modulecache")}`,
  ];
  // Map a path and its real path (/tmp is /private/tmp): the compiler sees either.
  const mapped = (path: string, to: string) => [...new Set([path, realpathOrSelf(path)])].map((p) => `${p}=${to}`);
  // The checkout is the compiler's working directory for package targets too; project
  // prefix mapping covers it only for this project's own targets.
  // (Its own token: /^src is each package's own source root.)
  const mappings = [...mapped(derivedData, "/^dd"), ...mapped(appleDir, "/^checkout")];
  const args: string[] = [];
  let packages: string | undefined;
  const project = join(appleDir, "Oppi.xcodeproj");
  const resolved = join(project, "project.xcworkspace", "xcshareddata", "swiftpm", "Package.resolved");
  if (existsSync(resolved) && !argv.includes("-clonedSourcePackagesDirPath")) {
    const hash = createHash("sha256").update(readFileSync(resolved)).digest("hex").slice(0, 16);
    const localKit = existsSync(join(project, ".yuwpkit-path"));
    packages = join(localKit ? join(project, ".yuwpkit-spm") : join(diskRoot, "spm"), hash);
    args.push("-clonedSourcePackagesDirPath", packages, "-disableAutomaticPackageResolution", "-skipPackageUpdates");
    mappings.push(...mapped(packages, "/^spm"));
  }
  settings.push(`SWIFT_OTHER_PREFIX_MAPPINGS=${mappings.join(" ")}`, `CLANG_OTHER_PREFIX_MAPPINGS=${mappings.join(" ")}`);
  return { root, args, settings, packages };
}

/**
 * `compilationCache`'s xcodebuild arguments and build settings for a build that does not go through
 * `sim-pool run` (the pre-push Release compile: it needs the iPhone SDK, which sim-pool's slotless
 * builds do not use). The shared SwiftPM clone is used only once a `sim-pool run` build resolved it
 * (`-disableAutomaticPackageResolution` would fail on an empty directory); until then the build
 * resolves packages itself. Empty when the cache is turned off.
 */
export function sharedCacheArguments(env: NodeJS.ProcessEnv, appleDir: string, derivedData: string): string[] {
  const cache = compilationCache(env, appleDir, derivedData, []);
  if (!cache) return [];
  const packagesReady = cache.packages !== undefined && existsSync(packagesResolvedMarker(cache.packages));
  return [...(packagesReady ? cache.args : []), ...cache.settings];
}

function realpathOrSelf(path: string): string {
  try {
    return realpathSync.native(path);
  } catch {
    return path;
  }
}

/** Marker written once the shared package directory resolved. */
export function packagesResolvedMarker(packages: string): string {
  return join(packages, ".oppi-resolved");
}

export function markPackagesResolved(packages: string): void {
  writeFileSync(packagesResolvedMarker(packages), `${new Date().toISOString()}\n`);
}

export function checkoutDerivedData(buildBase: string): string {
  return join(buildBase, "dd");
}

/*
 * Skip a build whose inputs did not change.
 *
 * The checkout's one DerivedData (`.build/dd`) carries one stamp: the key of the last build that
 * succeeded there, and a fingerprint of the products it left. A build may be skipped only when
 * the key of the build about to run equals the stamp and the products still match it.
 *
 * The key covers exactly this, nothing implied:
 *   - the checkout's HEAD commit, its diff against HEAD (staged and unstaged), and the content of
 *     every untracked non-ignored file, over the whole repository: build phases and `project.yml`
 *     reach `protocol/`, `install.sh`, and the architecture checks;
 *   - the gitignored inputs the build reads: every `.xcconfig` reachable from the checkout's
 *     `clients/apple/*.xcconfig` through `#include`/`#include?` (present or absent, so creating
 *     `Local.xcconfig` counts), and the `Vendor/*\/BUILD_ID` pins;
 *   - the toolchain: `DEVELOPER_DIR`, its Xcode `version.plist`, and the allowlisted environment
 *     variables in BUILD_ENV (the ones xcodebuild, the build phases, and stamp-git-commit.sh read);
 *   - the whole xcodebuild invocation (command, flags, build settings, compilation-cache arguments).
 * Not covered: any other environment variable, tools the build phases call (bun, node) and their
 * versions, and files outside the checkout that are not listed above. An untracked nested git
 * repository cannot be hashed from git, so a checkout holding one is never keyed.
 *
 * Everything that is unsure rebuilds:
 *   - One stamp per DerivedData, not one per invocation: a build of another scheme rewrites the
 *     shared products, so an older stamp would vouch for products it no longer describes.
 *   - The stamp is deleted before any build starts and written only after a build succeeded
 *     whose key still matches the checkout afterwards (a file edited during the build leaves no stamp).
 *   - Products edited or replaced behind the pool's back (a raw xcodebuild into `.build/dd`) change
 *     their fingerprint (path, size, and mtime of every entry below `Build/Products`).
 *   - Not a git checkout, or any git/read error: no key, so the build runs.
 */
const BUILD_STAMP = "oppi-build-stamp.json";

type BuildStamp = { key: string; products: string };

/** Repository-location variables git reads; stamp-git-commit.sh scrubs the same set (pre-push exports GIT_DIR). */
const GIT_LOCATION_ENV = [
  "GIT_DIR",
  "GIT_WORK_TREE",
  "GIT_INDEX_FILE",
  "GIT_OBJECT_DIRECTORY",
  "GIT_COMMON_DIR",
  "GIT_PREFIX",
  "GIT_NAMESPACE",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES",
];

function gitOutput(root: string, args: string[]): Buffer | undefined {
  const env = { ...process.env };
  for (const name of GIT_LOCATION_ENV) delete env[name];
  const result = spawnSync("git", ["-C", root, ...args], { maxBuffer: 1 << 30, env });
  return result.status === 0 ? result.stdout : undefined;
}

/** Environment variables the build reads: xcodebuild's toolchain selection and stamp-git-commit.sh's checkout root. */
const BUILD_ENV = ["DEVELOPER_DIR", "TOOLCHAINS", "SDKROOT", "OPPI_REPO_ROOT", "OPPI_TELEMETRY_MODE"];

const XCCONFIG_INCLUDE_LIMIT = 64;

/**
 * Every `.xcconfig` the build can read, as `path\0content-or-absent` lines: the ones in `appleDir` plus
 * whatever they `#include` or `#include?` (relative to the including file), so a missing optional include
 * such as `Local.xcconfig` is part of the key as "absent".
 */
function xcconfigInputs(appleDir: string): string[] | undefined {
  const lines: string[] = [];
  const seen = new Set<string>();
  let overflow = false;
  const visit = (path: string): void => {
    if (seen.has(path) || overflow) return;
    // An include chain this long is not a real config; a truncated walk would miss files, so never key it.
    if (seen.size >= XCCONFIG_INCLUDE_LIMIT) {
      overflow = true;
      return;
    }
    seen.add(path);
    let text: string | undefined;
    try {
      text = readFileSync(path, "utf8");
    } catch {
      text = undefined;
    }
    lines.push(`${path}\0${text ?? "absent"}`);
    for (const match of text?.matchAll(/^\s*#include\??\s+"([^"]+)"/gm) ?? []) {
      visit(resolve(dirname(path), match[1]));
    }
  };
  let roots: string[] = [];
  try {
    roots = readdirSync(appleDir).filter((name) => name.endsWith(".xcconfig")).sort();
  } catch {
    // No checkout directory: nothing to include.
  }
  for (const name of roots) visit(join(appleDir, name));
  return overflow ? undefined : lines.sort();
}

/** Hash of the checkout's source state (see above), or undefined when it cannot be determined. */
export function checkoutSourceState(root: string): string | undefined {
  const head = gitOutput(root, ["rev-parse", "HEAD"]);
  const diff = gitOutput(root, ["diff", "HEAD", "--binary", "--no-ext-diff", "--no-textconv", "--no-renames"]);
  const untracked = gitOutput(root, ["ls-files", "--others", "--exclude-standard", "-z"]);
  if (!head || !diff || !untracked) return undefined;
  const hash = createHash("sha256");
  hash.update(head).update("\0diff\0").update(diff).update("\0untracked\0");
  try {
    for (const name of untracked.toString("utf8").split("\0").filter(Boolean).sort()) {
      const path = join(root, name);
      const stat = lstatSync(path);
      // An untracked nested git repository is listed as a directory; its files are invisible to git here.
      if (stat.isDirectory()) return undefined;
      hash.update(name).update("\0");
      hash.update(stat.isSymbolicLink() ? `link:${readlinkSync(path)}` : stat.isFile() ? readFileSync(path) : "nonfile");
      hash.update("\0");
    }
  } catch {
    return undefined;
  }
  return hash.digest("hex");
}

export type BuildKeyInput = {
  root: string;
  appleDir: string;
  command: string;
  /** The full xcodebuild invocation after the command, in the order it runs, including injected build settings. */
  argv: string[];
  env: NodeJS.ProcessEnv;
};

/** Key of the build `input` would run, or undefined when the build cannot be keyed (always build). */
export function buildKey(input: BuildKeyInput): string | undefined {
  const source = checkoutSourceState(input.root);
  if (!source) return undefined;
  const hash = createHash("sha256");
  hash.update(source).update("\0").update(JSON.stringify([input.command, input.argv]));
  const developerDir = input.env.DEVELOPER_DIR ?? "";
  hash.update("\0").update(JSON.stringify(BUILD_ENV.map((name) => [name, input.env[name] ?? null])));
  const xcconfigs = xcconfigInputs(input.appleDir);
  if (!xcconfigs) return undefined;
  hash.update("\0").update(xcconfigs.join("\n"));
  try {
    // <Xcode>.app/Contents/Developer -> <Xcode>.app/Contents/version.plist
    hash.update(readFileSync(join(developerDir, "..", "version.plist")));
  } catch {
    // A missing version.plist leaves the toolchain path alone in the key.
  }
  try {
    const vendor = join(input.appleDir, "Vendor");
    for (const name of readdirSync(vendor).sort()) {
      const pin = join(vendor, name, "BUILD_ID");
      hash.update(`\0${name}\0`).update(existsSync(pin) ? readFileSync(pin) : "no-pin");
    }
  } catch {
    hash.update("\0no-vendor");
  }
  return hash.digest("hex");
}

/** Path, size, and mtime of every entry the build left in Build/Products (the walk costs about 0.1 s). */
export function productsFingerprint(derivedData: string): string | undefined {
  const products = join(derivedData, "Build", "Products");
  try {
    const lines = readdirSync(products, { recursive: true, encoding: "utf8" })
      .sort()
      .map((name) => {
        const stat = lstatSync(join(products, name));
        return `${name} ${stat.size} ${stat.mtimeMs}`;
      });
    return lines.length > 0 ? createHash("sha256").update(lines.join("\n")).digest("hex") : undefined;
  } catch {
    return undefined;
  }
}

/** True when the last successful build in `derivedData` has this key and its products are untouched. */
export function buildIsCurrent(derivedData: string, key: string): boolean {
  try {
    const stamp = JSON.parse(readFileSync(join(derivedData, BUILD_STAMP), "utf8")) as Partial<BuildStamp>;
    return stamp.key === key && stamp.products !== undefined && stamp.products === productsFingerprint(derivedData);
  } catch {
    return false;
  }
}

/** Run before every build: a build that fails or is interrupted must leave no stamp behind. */
export function forgetBuild(derivedData: string): void {
  rmSync(join(derivedData, BUILD_STAMP), { force: true });
}

/** Run after a successful build; `recheck` must still produce `key` or the sources moved during the build. */
export function recordBuild(derivedData: string, key: string, recheck: () => string | undefined): void {
  const products = productsFingerprint(derivedData);
  if (!products || recheck() !== key) return;
  writeFileSync(join(derivedData, BUILD_STAMP), JSON.stringify({ key, products } satisfies BuildStamp));
}

/*
 * Distrust the Swift driver's incremental state after a build that did not finish.
 *
 * The driver decides which files a change reaches from its saved dependency graph,
 * `<Module>-primary.priors`. A build that fails (a test target that does not compile) or is
 * killed can leave object files newer than that graph: the app module compiled and linked, but
 * the priors still describe the build before. The next build then compiles an edited file,
 * sees the interface it remembers, and skips its dependents. A stored-property change to a
 * struct leaves a dependent's object file on the old layout; the linker keeps one shared
 * outlined copy function, so even the edited file copies the struct with the stale layout and
 * crashes (`outlined init with copy of MarkdownTableGridLayout`, 2026-11-12 and 2026-11-14).
 *
 * A marker in DerivedData is written before every build and removed only after a clean one.
 * A build that finds it deletes every priors file first; the driver then compiles each module
 * in full, mostly from the compilation cache.
 */
const UNSETTLED_BUILD = "oppi-build-unsettled";

/** `<dd>/Build/Intermediates.noindex/<project>.build/<config>/<target>.build/Objects-normal/<arch>/*.priors`. */
function swiftPriors(derivedData: string): string[] {
  const list = (dir: string): string[] => {
    try {
      return readdirSync(dir).map((name) => join(dir, name));
    } catch {
      return [];
    }
  };
  return list(join(derivedData, "Build", "Intermediates.noindex"))
    .flatMap(list)
    .flatMap(list)
    .flatMap((target) => list(join(target, "Objects-normal")))
    .flatMap(list)
    .filter((path) => path.endsWith(".priors"));
}

/** Run right before xcodebuild: drops the priors the last unfinished build left; returns the paths dropped. */
export function beginIncrementalBuild(derivedData: string): string[] {
  const marker = join(derivedData, UNSETTLED_BUILD);
  const dropped = existsSync(marker) ? swiftPriors(derivedData) : [];
  for (const path of dropped) rmSync(path, { force: true });
  mkdirSync(derivedData, { recursive: true });
  writeFileSync(marker, "");
  return dropped;
}

/** Run after a build that exited 0, stopped cleanly, and did not hang. */
export function settleIncrementalBuild(derivedData: string): void {
  rmSync(join(derivedData, UNSETTLED_BUILD), { force: true });
}

/** A held flock; `release` is idempotent. */
export type HeldLock = { path: string; release: () => void };

type Waiter = { canceled: boolean; waitWhileIdle: (ms: number) => Promise<void> };

/**
 * Poll a non-blocking flock so a cancel (SIGINT/SIGTERM) still ends the wait. Returns
 * undefined when canceled. `onWait` runs once, the first time the lock is busy.
 */
export async function waitForFlock(
  path: string,
  mode: "exclusive" | "shared",
  session: Waiter,
  onWait?: () => void,
  pollMs = 1000,
): Promise<HeldLock | undefined> {
  mkdirSync(join(path, ".."), { recursive: true });
  const fd = openSync(path, "a");
  let announced = false;
  while (true) {
    if (flockFd(fd, (mode === "exclusive" ? LOCK_EX : LOCK_SH) | LOCK_NB) === 0) {
      let held = true;
      return {
        path,
        release: () => {
          if (!held) return;
          held = false;
          flockFd(fd, LOCK_UN);
          closeSync(fd);
        },
      };
    }
    if (session.canceled) {
      closeSync(fd);
      return undefined;
    }
    if (!announced) {
      announced = true;
      onWait?.();
    }
    await session.waitWhileIdle(pollMs);
  }
}

/** scripts/heavy.sh classes sim-pool takes itself: slot-count env knob and default. */
const HEAVY_CLASSES = {
  "xcode-build": { knob: "OPPI_HEAVY_XCODE_BUILD", slots: 2 },
  // One at a time: a new or erased device's first boot (about two minutes of migration) spikes
  // the load average to 100+ on this host, so concurrent first boots slow every run that is already going.
  "sim-first-boot": { knob: "OPPI_HEAVY_SIM_FIRST_BOOT", slots: 1 },
  // The test phase of every `run`: at most this many simulators run tests at once on the machine,
  // whatever the pool size. It matches the default iPhone pool's 8 run slots, so a land gate's 6
  // unit shards fit beside two other test runs. Eleven pool devices running at once drove the host
  // to load 60+ with idle CPUs (each booted simulator is about 115 processes), so the cap is on
  // concurrent test phases, not on slots.
  "ui-suite": { knob: "OPPI_HEAVY_UI_SUITE", slots: 8 },
} as const;

/** Where a waiting gate job (LAND_QUEUE_BATCH) leaves `<class>.<pid>` markers, next to the slot files. */
function gateWaitingDirectory(dir: string): string {
  return join(dir, "gate-waiting");
}

/**
 * True while a gate job waits for `heavyClass`, as heavy.sh's `gate_waiting` reads it: a marker
 * whose pid is gone is a killed waiter, not a hold, and is removed so the directory cannot grow.
 */
function gateWaiting(dir: string, heavyClass: keyof typeof HEAVY_CLASSES): boolean {
  const gateDir = gateWaitingDirectory(dir);
  let names: string[];
  try {
    names = readdirSync(gateDir);
  } catch {
    return false;
  }
  let waiting = false;
  for (const name of names) {
    if (!name.startsWith(`${heavyClass}.`)) continue;
    const pid = Number(name.slice(heavyClass.length + 1));
    if (Number.isInteger(pid) && pid > 0 && processAlive(pid)) {
      waiting = true;
      continue;
    }
    rmSync(join(gateDir, name), { force: true });
  }
  return waiting;
}

/** Why a heavy job waits: every slot busy, a waiting gate job's turn, or a busy machine. */
type HeavyWaitReason = "slots" | "gate" | "load";

/**
 * heavy.sh's load admission: why the machine is too busy to start a non-gate job, or null. The
 * 1-minute load above `maxLoad` (OPPI_HEAVY_MAX_LOAD, default twice the core count) or a memory pressure
 * level other than 1, normal. A reading that fails never blocks.
 */
function heavyPressureReason(maxLoad: number | null): string | null {
  const reasons: string[] = [];
  const load = loadavg()[0];
  if (maxLoad !== null && load > maxLoad) reasons.push(`1-minute load ${load.toFixed(2)} > ${maxLoad}`);
  const sysctl = spawnSync("sysctl", ["-n", "kern.memorystatus_vm_pressure_level"], { encoding: "utf8", timeout: 5_000 });
  const level = sysctl.status === 0 ? sysctl.stdout.trim() : "";
  if (/^\d+$/.test(level) && level !== "1") reasons.push(`memory pressure level ${level} (normal is 1)`);
  return reasons.length > 0 ? reasons.join(", ") : null;
}

/**
 * Take one of scripts/heavy.sh's machine-wide slots of `heavyClass` (same slot files and env knobs),
 * or nothing when an ancestor already holds that class (OPPI_HEAVY_HELD). The child environment must
 * carry `heldEnv` so a nested heavy.sh does not wait on us. Resolves undefined when canceled or when
 * the caller is gone. `deadlineMs` bounds the wait (checked after each full round of busy slots, so
 * 0 means try once); it throws when the wait outlasts it. Without it the wait is unbounded. Time
 * spent in load admission does not count: that wait has its own cap. `skipLoadAdmission` is for a
 * caller that already holds a simulator or another heavy slot (sim-first-boot).
 *
 * Priority is heavy.sh's: a job with LAND_QUEUE_BATCH set (the land gate's lanes) gets the next free
 * slot of the class, so while one waits this non-gate caller writes no slot and waits behind it.
 * So are its load admission (OPPI_HEAVY_MAX_LOAD, OPPI_HEAVY_LOAD_WAIT), its status file
 * (`status/<class>.<pid>.json`, removed when the slot is released) and its wait log (`waits.jsonl`):
 * the formats are heavy.sh's, field for field (see its header).
 */
export async function acquireHeavySlot(
  heavyClass: keyof typeof HEAVY_CLASSES,
  env: NodeJS.ProcessEnv,
  session: Waiter,
  log: (message: string) => void,
  deadlineMs?: number,
  skipLoadAdmission = false,
): Promise<{ lock?: HeldLock; heldEnv: string; waitedSeconds: number } | undefined> {
  const held = env.OPPI_HEAVY_HELD ?? "";
  const marker = `:${heavyClass}:`;
  const heldEnv = held.includes(marker) ? held : `${held || ":"}${heavyClass}:`;
  if (held.includes(marker)) {
    return { heldEnv, waitedSeconds: 0 };
  }
  const { knob, slots: defaultSlots } = HEAVY_CLASSES[heavyClass];
  const slots = Number(env[knob] ?? String(defaultSlots));
  if (!Number.isInteger(slots) || slots < 1) {
    throw new Error(`invalid ${knob} '${env[knob]}'`);
  }
  const loadWaitSeconds = Number(env.OPPI_HEAVY_LOAD_WAIT ?? "1800");
  if (!Number.isInteger(loadWaitSeconds) || loadWaitSeconds < 0) {
    throw new Error(`invalid OPPI_HEAVY_LOAD_WAIT '${env.OPPI_HEAVY_LOAD_WAIT}'`);
  }
  const maxLoad = env.OPPI_HEAVY_MAX_LOAD === undefined ? cpus().length * 2 || null : Number(env.OPPI_HEAVY_MAX_LOAD);
  if (maxLoad !== null && !(maxLoad >= 0)) {
    throw new Error(`invalid OPPI_HEAVY_MAX_LOAD '${env.OPPI_HEAVY_MAX_LOAD}'`);
  }
  const dir = env.OPPI_HEAVY_DIR ?? join(env.HOME ?? homedir(), "Library", "Caches", "oppi-heavy");
  mkdirSync(dir, { recursive: true });
  const pollMs = Math.max(100, Number(env.OPPI_HEAVY_POLL ?? "5") * 1000);
  const started = Date.now();
  // One marker per waiting gate job, cleared as soon as it holds a slot (a crash leaves it to the
  // pid check above). Two concurrent waits in this process for one class share a marker.
  const isGate = Boolean(env.LAND_QUEUE_BATCH);
  const gateDir = gateWaitingDirectory(dir);
  const gateMarker = join(gateDir, `${heavyClass}.${process.pid}`);
  const clearGateMarker = () => {
    if (isGate) rmSync(gateMarker, { force: true });
  };
  const status = heavyStatus(dir, heavyClass, env, isGate);
  let admission = !isGate && !skipLoadAdmission && loadWaitSeconds > 0;
  const announced = new Set<HeavyWaitReason>();
  const waited: Record<HeavyWaitReason, number> = { slots: 0, gate: 0, load: 0 };
  let waitStart: number | undefined;
  let last: { reason: HeavyWaitReason; at: number } | undefined;
  const charge = (now: number) => {
    if (last) waited[last.reason] += now - last.at;
  };
  const giveUp = () => {
    clearGateMarker();
    status.remove();
  };
  while (true) {
    let reason: HeavyWaitReason | undefined;
    let busy: string | null = null;
    if (isGate) {
      // Announce before looking for a slot, and again each round while the wait lasts.
      mkdirSync(gateDir, { recursive: true });
      writeFileSync(gateMarker, `${process.pid}\n`);
    } else if (admission && (busy = heavyPressureReason(maxLoad))) {
      reason = "load";
    } else if (gateWaiting(dir, heavyClass)) {
      // A gate job takes no notice of markers: gate jobs keep racing each other as before.
      reason = "gate";
    }
    if (!reason) {
      for (let slot = 0; slot < slots; slot += 1) {
        const path = join(dir, `${heavyClass}.${slot}`);
        const fd = openSync(path, "a");
        if (flockFd(fd, LOCK_EX | LOCK_NB) === 0) {
          let isHeld = true;
          const lock: HeldLock = {
            path,
            release: () => {
              if (!isHeld) return;
              isHeld = false;
              status.remove();
              flockFd(fd, LOCK_UN);
              closeSync(fd);
            },
          };
          clearGateMarker();
          const now = Date.now();
          status.write("holding", now);
          if (waitStart !== undefined && last) {
            charge(now);
            // The reason with the most time; the latest one on a tie.
            let top = last.reason;
            for (const candidate of ["slots", "gate", "load"] as const) if (waited[candidate] > waited[top]) top = candidate;
            status.logWait(top, waitStart, now);
          }
          return { lock, heldEnv, waitedSeconds: Math.round((now - started) / 1000) };
        }
        closeSync(fd);
      }
      reason = "slots";
    }
    const now = Date.now();
    waitStart ??= now;
    charge(now);
    if (last?.reason !== reason) status.write("waiting", waitStart, reason);
    last = { reason, at: now };
    if (session.canceled) {
      giveUp();
      return undefined;
    }
    if (deadlineMs !== undefined && reason !== "load" && now - started - waited.load >= deadlineMs) {
      giveUp();
      throw new Error(`timed out after ${Math.round((Date.now() - started) / 1000)}s waiting for a machine-wide ${heavyClass} slot (${dir})`);
    }
    if (!announced.has(reason)) {
      announced.add(reason);
      log(reason === "gate"
        ? `[sim-pool] a land-gate job is waiting for a machine-wide ${heavyClass} slot; waiting behind it`
        : reason === "load"
          ? `[sim-pool] the machine is busy (${busy}); waiting to start the ${heavyClass} job`
          : `[sim-pool] all ${slots} machine-wide ${heavyClass} slots busy (${dir}); waiting`);
    }
    if (admission && waited.load >= loadWaitSeconds * 1000) {
      log(`[sim-pool] starting the ${heavyClass} job anyway after waiting ${Math.round(waited.load / 1000)}s for the machine to settle`);
      admission = false;
    }
    // Like heavy.sh: a waiter whose caller is gone (a killed pre-push hook) does not build later.
    if (callerGone(env)) {
      giveUp();
      log(`[sim-pool] caller is gone; not starting the queued ${heavyClass} job`);
      return undefined;
    }
    await session.waitWhileIdle(pollMs);
  }
}

/** This process's heavy.sh status file for `heavyClass`, and its line in the wait log (formats: heavy.sh's header). */
function heavyStatus(dir: string, heavyClass: string, env: NodeJS.ProcessEnv, gate: boolean) {
  const statusDir = join(dir, "status");
  const file = join(statusDir, `${heavyClass}.${process.pid}.json`);
  const sessionId = env.OPPI_CALLER_SESSION_ID || null;
  const cwd = process.cwd();
  const cmd = [basename(process.argv[1] ?? process.argv[0] ?? ""), ...process.argv.slice(2)].join(" ").slice(0, 200);
  const seconds = (ms: number) => Math.floor(ms / 1000);
  return {
    write(state: "waiting" | "holding", since: number, reason?: HeavyWaitReason) {
      mkdirSync(statusDir, { recursive: true });
      const body = { pid: process.pid, class: heavyClass, state, ...(reason ? { reason } : {}), since: seconds(since), session: sessionId, cwd, gate, cmd };
      writeFileSync(`${file}.tmp`, `${JSON.stringify(body)}\n`);
      renameSync(`${file}.tmp`, file);
    },
    remove() {
      rmSync(file, { force: true });
    },
    logWait(reason: HeavyWaitReason, start: number, end: number) {
      const line = { class: heavyClass, pid: process.pid, session: sessionId, cwd, gate, reason, start: seconds(start), end: seconds(end), waitedSec: seconds(end) - seconds(start) };
      appendFileSync(join(dir, "waits.jsonl"), `${JSON.stringify(line)}\n`);
    },
  };
}

function callerGone(env: NodeJS.ProcessEnv): boolean {
  const parent = Number(env.OPPI_HEAVY_PARENT_PID);
  if (parent > 0) return !processAlive(parent);
  return process.ppid === 1;
}

/**
 * The test phase's DerivedData: `Build/Products` is a clone of the checkout build, and
 * `Logs/Test` gets this run's xcresult. The summary's derived_data_path names it, so
 * callers that hash the tested binaries (qa-verify) read exactly what ran.
 */
export function runDirectory(buildBase: string, stamp: string): string {
  return join(buildBase, "runs", `${stamp}-${process.pid}`);
}

/**
 * Clone `<dd>/Build/Products` into `<runDir>/Build/Products`: one directory clonefile(2) (APFS, no
 * data copy, a few file-system events), or a logged file-by-file copy when that fails.
 */
export function cloneProducts(derivedData: string, runDir: string, log: (message: string) => void = () => {}): string {
  const products = join(derivedData, "Build", "Products");
  if (!existsSync(products)) {
    throw new Error(`no build products in ${products}`);
  }
  const dest = join(runDir, "Build", "Products");
  mkdirSync(join(runDir, "Build"), { recursive: true });
  cloneDirectory(products, dest, log);
  return dest;
}

/** Test targets that drive the app from outside its process: nothing of the unit-test host is needed. */
const UI_TEST_TARGETS = new Set(["OppiUITests", "OppiE2ETests"]);

/** True when the run names tests (`-only-testing`) and every one lives in a UI or E2E target. */
export function selectsOnlyUiTests(testFlags: string[]): boolean {
  const targets: string[] = [];
  for (let i = 0; i < testFlags.length; i += 1) {
    const arg = testFlags[i];
    const value = arg.startsWith("-only-testing:") ? arg.slice("-only-testing:".length) : arg === "-only-testing" ? testFlags[i + 1] : undefined;
    if (value !== undefined) targets.push(value.split("/")[0]);
  }
  return targets.length > 0 && targets.every((target) => UI_TEST_TARGETS.has(target));
}

/**
 * Hosted unit-test bundles (`OppiTests.xctest`, `OppiPerfTests.xctest`) and their dSYMs sit inside
 * `Oppi.app/PlugIns`, because Xcode embeds a hosted test bundle in its host app. A UI or E2E run
 * installs that same app as its target, so the simulator copies and registers about 600 MB it never
 * loads. Remove them from the run's own clone (the checkout build keeps them for unit runs).
 * Returns the removed entries, relative to `products`.
 */
export function stripUnitTestBundles(products: string): string[] {
  const removed: string[] = [];
  for (const config of readdirSync(products)) {
    const plugIns = join(products, config, "Oppi.app", "PlugIns");
    if (!existsSync(plugIns)) continue;
    for (const name of readdirSync(plugIns)) {
      if (!name.endsWith(".xctest") && !name.endsWith(".xctest.dSYM")) continue;
      rmSync(join(plugIns, name), { recursive: true, force: true });
      removed.push(join(config, "Oppi.app", "PlugIns", name));
    }
  }
  return removed;
}

/** The one xctestrun the build wrote for `scheme` (no test plans in this project). */
export function findXctestrun(products: string, scheme: string): string {
  const matches = readdirSync(products).filter((name) => name.startsWith(`${scheme}_`) && name.endsWith(".xctestrun"));
  if (matches.length !== 1) {
    throw new Error(`expected one ${scheme}_*.xctestrun in ${products}, found ${matches.length ? matches.join(", ") : "none"}`);
  }
  return join(products, matches[0]);
}

/**
 * A clone costs disk only once the checkout rebuilds over it, so keep each finished run's
 * products for an hour (long enough for a caller to hash them), then drop them; drop the
 * whole run directory, xcresult included, after three days like pool logs.
 */
export function pruneRunDirectories(buildBase: string, nowMs = Date.now()): void {
  const root = join(buildBase, "runs");
  if (!existsSync(root)) return;
  const productsCutoff = nowMs - 60 * 60 * 1000;
  const cutoff = nowMs - 3 * 24 * 60 * 60 * 1000;
  for (const name of readdirSync(root)) {
    const path = join(root, name);
    const pid = Number(/-(\d+)$/.exec(name)?.[1]);
    try {
      const mtime = statSync(path).mtimeMs;
      if (mtime < cutoff) {
        rmSync(path, { recursive: true, force: true });
      } else if (mtime < productsCutoff && pid && pid !== process.pid && !processAlive(pid)) {
        rmSync(join(path, "Build", "Products"), { recursive: true, force: true });
      }
    } catch {
      // Best effort: a clone that survives costs disk only once its source changes.
    }
  }
}

