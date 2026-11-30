#!/usr/bin/env bun
/**
 * Put the Mac app's own server into Oppi.app, sign it, and add the login item that runs it:
 *
 *   Contents/Helpers/bun          the Bun that server/.bun-version pins, arm64 only
 *   Contents/Helpers/oppi-server  the agent's program (clients/apple/MacServer/oppi-server.c):
 *                                 it execs bun on Resources/server/dist/src/cli.js serve
 *   Contents/Resources/server/    the `oppi-server` npm package with production dependencies;
 *                                 not in Helpers, where codesign takes every file for code
 *   Contents/Library/LaunchAgents/dev.chaosdonkey.oppi.server.plist
 *                                 the agent the app registers with SMAppService
 *
 * `build-phase` does all of it from Oppi's Catalyst build (project.yml); `stage`, `sign-list`
 * and `codesign-args` run the steps by hand.
 *
 * Apple silicon only: the Bun is the darwin-aarch64 build, and every Mach-O in the server
 * tree is thinned to arm64 or removed, as are native addons built for other platforms.
 *
 * Identity: `bun` is the server process, so it is what macOS privacy settings (Full Disk
 * Access) see. It is signed as `dev.chenda.Oppi.server` with an explicit designated
 * requirement of that identifier and the team (`designatedRequirement`), so a grant
 * survives new builds, Bun updates, and a change between Apple Development and Developer
 * ID certificates. Only `bun` gets the JIT entitlements; Oppi's own never reach it.
 *
 * The server package is built from a copy of server/ (`packServer`): its prepack runs
 * `rm -rf dist`, and a checkout's server/dist may hold the server running on this Mac.
 *
 * Supply chain: the Bun zip must match the SHA-256 pinned below before it is extracted, the
 * download must stay on GitHub's release hosts, and the extracted binary must report the
 * pinned version. Dependencies come from the package's npm-shrinkwrap.json through `npm ci`
 * with install scripts off. Any failure aborts.
 */
import { createHash } from "node:crypto";
import {
  chmodSync,
  closeSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { dirname, join, relative, resolve, sep } from "node:path";

import { VIEW_CHECK_FILES } from "../../../server/scripts/copy-view-check.mjs";

export const SERVER_WORKER_IDENTIFIER = "dev.chenda.Oppi.server";
export const LAUNCHER_IDENTIFIER = "dev.chenda.Oppi.server-launcher";
/** server/src/launchd.ts APP_AGENT_LABEL; the Swift side registers `<label>.plist`. */
export const APP_AGENT_LABEL = "dev.chaosdonkey.oppi.server";
export const HELPERS_RELATIVE_PATH = "Contents/Helpers";
export const BUNDLED_BUN_RELATIVE_PATH = `${HELPERS_RELATIVE_PATH}/bun`;
export const BUNDLED_SERVER_RELATIVE_PATH = "Contents/Resources/server";
export const LAUNCHER_RELATIVE_PATH = `${HELPERS_RELATIVE_PATH}/oppi-server`;
export const AGENT_PLIST_RELATIVE_PATH = `Contents/Library/LaunchAgents/${APP_AGENT_LABEL}.plist`;

/**
 * Must equal server/.bun-version, the Bun the server suite runs on. SHA-256 of
 * bun-darwin-aarch64.zip from the release's SHASUMS256.txt (two identical HTTPS fetches).
 * Update all three together.
 */
export const PINNED_BUN_VERSION = "1.4.4";
export const PINNED_BUN_SHA256 = "c240d7f0ccb90c263a849fcdb09b7ee62630d921348ed6aafda86b9d577bc510";
/** Hosts a release download may end on after GitHub's redirect. */
export const BUN_DOWNLOAD_ORIGINS = [
  "https://github.com/",
  "https://release-assets.githubusercontent.com/",
  "https://objects.githubusercontent.com/",
] as const;

const REPO_ROOT = resolve(import.meta.dir, "../../..");
export const SERVER_DIR = join(REPO_ROOT, "server");
const MAC_SERVER_SOURCES = join(REPO_ROOT, "clients/apple/MacServer");
export const LAUNCHER_SOURCE = join(MAC_SERVER_SOURCES, "oppi-server.c");
export const AGENT_PLIST_SOURCE = join(MAC_SERVER_SOURCES, `${APP_AGENT_LABEL}.plist`);
/** Staged helpers and the verified Bun zip, reused while their inputs stay the same. */
export const CACHE_DIR = join(REPO_ROOT, "clients/apple/.build/mac-server-helpers");

export function bundledBunPath(appPath: string): string {
  return join(appPath, BUNDLED_BUN_RELATIVE_PATH);
}

export function bundledServerPath(appPath: string): string {
  return join(appPath, BUNDLED_SERVER_RELATIVE_PATH);
}

export function bunReleaseZipUrl(version: string): string {
  return `https://github.com/oven-sh/bun/releases/download/bun-v${version}/bun-darwin-aarch64.zip`;
}

export const BUN_BINARY_PATH_INSIDE_ZIP = "bun-darwin-aarch64/bun";

/** Fail unless server/.bun-version names the Bun this script pins. */
export function assertPinnedBunMatchesServer(serverDir: string = SERVER_DIR): void {
  const pinned = readFileSync(join(serverDir, ".bun-version"), "utf8").trim();
  if (pinned !== PINNED_BUN_VERSION) {
    throw new Error(
      `server/.bun-version pins Bun ${pinned}, but this script bundles ${PINNED_BUN_VERSION}. Update PINNED_BUN_VERSION and PINNED_BUN_SHA256 from that release's SHASUMS256.txt.`,
    );
  }
}

// Measured on Bun 1.4.4 under hardened runtime (allow-jit alone runs as fast as Bun's own
// signature, which also lists allow-unsigned-executable-memory, disable-executable-page-
// protection and allow-dyld-environment-variables; none of those is needed):
// allow-jit: without it JavaScriptCore silently turns its JIT off, and hot code runs
// about 6x slower in the interpreter.
// disable-library-validation: without it dlopen refuses an ad-hoc signed `.node` addon, and
// sessions load native addons from Pi packages the owner installs, signed by nobody or
// another team.
export function serverBunEntitlementsPlist(): string {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.cs.allow-jit</key>
	<true/>
	<key>com.apple.security.cs.disable-library-validation</key>
	<true/>
</dict>
</plist>
`;
}

/**
 * Identifier and team only: any Apple-issued certificate of `team` satisfies it, so neither
 * a new build (cdhash) nor another certificate (Apple Development, Developer ID) changes who
 * the code is to macOS privacy settings.
 */
export function designatedRequirement(identifier: string, team: string): string {
  if (!/^[A-Z0-9]{10}$/.test(team)) throw new Error(`Not a Team ID: ${team}`);
  return `designated => identifier "${identifier}" and anchor apple generic and certificate leaf[subject.OU] = "${team}"`;
}

export type SigningIdentity = {
  /** codesign --sign value: a certificate name or SHA-1, or "-" for ad hoc. */
  identity: string;
  /** Team ID for the designated requirements; absent for ad hoc signing. */
  team?: string;
  /** A secure timestamp, which notarization needs; development signing skips it. */
  timestamp: boolean;
};

/**
 * codesign for one Mach-O. The two Helpers executables carry identifier and requirement; any
 * other keeps the entitlements its package signed it with (the gondolin VM runner's
 * com.apple.security.hypervisor).
 */
export function codesignArgs(
  signing: SigningIdentity,
  path: string,
  role: { identifier: string; entitlementsPath?: string } | null = null,
): string[] {
  const own = role
    ? [
        "--identifier",
        role.identifier,
        ...(signing.team ? ["--requirements", `=${designatedRequirement(role.identifier, signing.team)}`] : []),
        ...(role.entitlementsPath ? ["--entitlements", role.entitlementsPath] : []),
      ]
    : ["--preserve-metadata=entitlements"];
  return [
    "codesign",
    "--force",
    "--options",
    "runtime",
    signing.timestamp ? "--timestamp" : "--timestamp=none",
    ...own,
    "--sign",
    signing.identity,
    path,
  ];
}

export function sha256Hex(bytes: Uint8Array): string {
  return createHash("sha256").update(bytes).digest("hex");
}

/**
 * Download the release zip and return its bytes only when the final URL is on a GitHub
 * release host and the SHA-256 matches `expectedSha256`. Nothing is written before that.
 */
export async function downloadVerifiedZip(opts: {
  url: string;
  expectedSha256: string;
  fetchImpl?: typeof fetch;
}): Promise<Uint8Array> {
  const response = await (opts.fetchImpl ?? fetch)(opts.url);
  if (!response.ok) {
    throw new Error(`Failed to download pinned Bun from ${opts.url}: ${response.status}`);
  }
  if (!BUN_DOWNLOAD_ORIGINS.some((origin) => response.url.startsWith(origin))) {
    throw new Error(
      `Refusing Bun download that left GitHub's release hosts: ${opts.url} -> ${response.url || "(unknown)"}`,
    );
  }
  const bytes = new Uint8Array(await response.arrayBuffer());
  const actual = sha256Hex(bytes);
  if (actual !== opts.expectedSha256) {
    throw new Error(
      `SHA-256 mismatch for ${opts.url}: expected ${opts.expectedSha256}, got ${actual}`,
    );
  }
  return bytes;
}

function run(command: string, args: string[], options: { cwd?: string } = {}): string {
  const result = spawnSync(command, args, { encoding: "utf-8", cwd: options.cwd });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw new Error(
      result.stderr || result.stdout || `${command} ${args.join(" ")} failed (${result.status})`,
    );
  }
  return result.stdout;
}

/** Fail unless `binary --version` prints exactly the pinned version. */
export function assertBunVersion(binary: string, version: string = PINNED_BUN_VERSION): void {
  const reported = run(binary, ["--version"]).trim();
  if (reported !== version) {
    throw new Error(`${binary} reports ${reported}, expected ${version}`);
  }
}

// ─── Mach-O inspection ───

const CPU_TYPE_ARM64 = 0x0100000c;
const MH_MAGIC = 0xfeedface;
const MH_MAGIC_64 = 0xfeedfacf;
const FAT_MAGIC = 0xcafebabe;
const FAT_MAGIC_64 = 0xcafebabf;
/** Java class files share FAT_MAGIC; their next word (the class version) is far above this. */
const MAX_FAT_ARCHS = 32;

export type MachO = { fat: boolean; cpuTypes: number[] };

/** The Mach-O layout of a file, or null when it is not a Mach-O binary. */
export function readMachO(path: string): MachO | null {
  const fd = openSync(path, "r");
  try {
    const header = Buffer.alloc(8);
    if (readSync(fd, header, 0, 8, 0) < 8) return null;
    const littleEndianMagic = header.readUInt32LE(0);
    if (littleEndianMagic === MH_MAGIC || littleEndianMagic === MH_MAGIC_64) {
      return { fat: false, cpuTypes: [header.readUInt32LE(4)] };
    }
    const fatMagic = header.readUInt32BE(0);
    if (fatMagic !== FAT_MAGIC && fatMagic !== FAT_MAGIC_64) return null;
    const count = header.readUInt32BE(4);
    if (count === 0 || count > MAX_FAT_ARCHS) return null;
    const entrySize = fatMagic === FAT_MAGIC_64 ? 32 : 20;
    const table = Buffer.alloc(count * entrySize);
    if (readSync(fd, table, 0, table.length, 8) < table.length) return null;
    const cpuTypes: number[] = [];
    for (let i = 0; i < count; i += 1) cpuTypes.push(table.readUInt32BE(i * entrySize));
    return { fat: true, cpuTypes };
  } finally {
    closeSync(fd);
  }
}

function regularFiles(root: string): string[] {
  const files: string[] = [];
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const path = join(root, entry.name);
    if (entry.isDirectory()) files.push(...regularFiles(path));
    else if (entry.isFile()) files.push(path);
  }
  return files;
}

/**
 * Make `root` arm64-only: thin universal Mach-Os to arm64, delete Mach-Os without an arm64
 * slice, and delete `.node` addons that are not Mach-O at all (Linux and Windows prebuilds).
 * Returns the deleted paths.
 */
export function pruneToArm64(root: string): string[] {
  const removed: string[] = [];
  for (const path of regularFiles(root)) {
    const machO = readMachO(path);
    if (!machO) {
      if (path.endsWith(".node")) {
        rmSync(path);
        removed.push(path);
      }
      continue;
    }
    if (!machO.cpuTypes.includes(CPU_TYPE_ARM64)) {
      rmSync(path);
      removed.push(path);
    } else if (machO.fat && machO.cpuTypes.length > 1) {
      run("lipo", [path, "-thin", "arm64", "-output", path]);
    }
  }
  return removed;
}

/** Every Mach-O in Helpers and the server, in signing order: deepest first, Helpers' own executables last. */
export function machOSigningOrder(appPath: string): string[] {
  const depth = (path: string): number => relative(appPath, path).split(sep).length;
  return [HELPERS_RELATIVE_PATH, BUNDLED_SERVER_RELATIVE_PATH]
    .map((root) => join(appPath, root))
    .filter((root) => existsSync(root))
    .flatMap(regularFiles)
    .filter((path) => readMachO(path) !== null)
    .sort((a, b) => depth(b) - depth(a) || a.localeCompare(b));
}

// ─── Staging ───

type BunOptions = { fetchImpl?: typeof fetch; sha256?: string; serverDir?: string; cacheDir?: string };

/** The pinned zip: a cached copy whose SHA-256 still matches, else a verified download. */
async function pinnedBunZip(options: BunOptions): Promise<Uint8Array> {
  const expectedSha256 = options.sha256 ?? PINNED_BUN_SHA256;
  const cached = options.cacheDir && join(options.cacheDir, `bun-darwin-aarch64-${expectedSha256}.zip`);
  if (cached && existsSync(cached)) {
    const bytes = new Uint8Array(readFileSync(cached));
    if (sha256Hex(bytes) === expectedSha256) return bytes;
  }
  const bytes = await downloadVerifiedZip({
    url: bunReleaseZipUrl(PINNED_BUN_VERSION),
    expectedSha256,
    fetchImpl: options.fetchImpl,
  });
  if (cached) {
    mkdirSync(dirname(cached), { recursive: true });
    writeFileSync(cached, bytes);
  }
  return bytes;
}

export async function stageBundledBun(appPath: string, options: BunOptions = {}): Promise<string> {
  assertPinnedBunMatchesServer(options.serverDir);
  const dest = bundledBunPath(appPath);
  const work = mkdtempSync(join(tmpdir(), `oppi-bun-${PINNED_BUN_VERSION}-`));
  try {
    const bytes = await pinnedBunZip(options);
    const zip = join(work, "bun.zip");
    writeFileSync(zip, bytes);
    run("unzip", ["-q", zip, BUN_BINARY_PATH_INSIDE_ZIP, "-d", work]);
    const extracted = join(work, BUN_BINARY_PATH_INSIDE_ZIP);
    if (!existsSync(extracted)) throw new Error(`Extracted Bun missing at ${extracted}`);
    const machO = readMachO(extracted);
    if (!machO || machO.fat || machO.cpuTypes[0] !== CPU_TYPE_ARM64) {
      throw new Error(`${extracted} is not a thin arm64 Mach-O`);
    }
    chmodSync(extracted, 0o755);
    assertBunVersion(extracted);

    mkdirSync(dirname(dest), { recursive: true });
    run("cp", [extracted, dest]);
    chmodSync(dest, 0o755);
    return dest;
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

/**
 * What the server package is built from, relative to the repository: server/, plus the docs/
 * and `oppi render` checker files its build copies in (as server/Dockerfile does), as the
 * checkout has them (tracked or new files, nothing git ignores).
 */
export function serverSourceFiles(repoRoot: string = REPO_ROOT): string[] {
  const listed = run("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "server", "docs"], {
    cwd: repoRoot,
  }).split("\0");
  return [...listed, ...Object.values(VIEW_CHECK_FILES)].filter(
    (path) => path && statSync(join(repoRoot, path), { throwIfNoEntry: false })?.isFile(),
  );
}

/**
 * `npm pack` of the server, built in a copy of its sources under `destination`: the prepack
 * starts with `rm -rf dist`, and the checkout's dist may hold the server running on this Mac.
 * The prepack builds the package, checks its contents, and adds
 * npm-shrinkwrap.json, so lifecycle scripts are forced on even where npm config turns them off.
 * Returns the tarball.
 */
export function packServer(repoRoot: string, destination: string): string {
  const copy = join(destination, "repo");
  for (const path of serverSourceFiles(repoRoot)) {
    mkdirSync(dirname(join(copy, path)), { recursive: true });
    copyFileSync(join(repoRoot, path), join(copy, path));
  }
  const serverCopy = join(copy, "server");
  run("npm", ["ci", "--prefer-offline", "--no-audit", "--no-fund"], { cwd: serverCopy });
  const output = run("npm", ["pack", "--ignore-scripts=false", "--pack-destination", destination], {
    cwd: serverCopy,
  });
  const name = output.trim().split("\n").at(-1)?.trim();
  if (!name?.endsWith(".tgz")) throw new Error(`npm pack printed no tarball name:\n${output}`);
  return join(destination, name);
}

/**
 * Unpack the server package into Contents/Resources/server, install its production
 * dependencies from the shrinkwrap with install scripts off, and prune to arm64.
 */
export function stageServerTree(appPath: string, packageTarball: string): string {
  const dest = bundledServerPath(appPath);
  const work = mkdtempSync(join(tmpdir(), "oppi-server-tree-"));
  try {
    run("tar", ["-xzf", packageTarball, "-C", work]);
    const unpacked = join(work, "package");
    if (!existsSync(join(unpacked, "package.json"))) {
      throw new Error(`${packageTarball} is not an npm package tarball`);
    }
    if (!existsSync(join(unpacked, "npm-shrinkwrap.json"))) {
      throw new Error(`${packageTarball} has no npm-shrinkwrap.json to install from`);
    }
    rmSync(dest, { recursive: true, force: true });
    mkdirSync(dirname(dest), { recursive: true });
    run("cp", ["-R", unpacked, dest]);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
  run(
    "npm",
    ["ci", "--omit=dev", "--ignore-scripts", "--no-audit", "--no-fund", "--os=darwin", "--cpu=arm64"],
    { cwd: dest },
  );
  pruneToArm64(dest);
  return dest;
}

export async function stageHelpers(
  appPath: string,
  options: { packageTarball?: string; cacheDir?: string } = {},
): Promise<string[]> {
  await stageBundledBun(appPath, { cacheDir: options.cacheDir });
  const work = mkdtempSync(join(tmpdir(), "oppi-server-pack-"));
  try {
    stageServerTree(appPath, options.packageTarball ?? packServer(REPO_ROOT, work));
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
  return machOSigningOrder(appPath);
}

/** Compile the agent's program into Contents/Helpers/oppi-server (arm64). */
export function buildLauncher(appPath: string, minimumMacOS: string): string {
  const dest = join(appPath, LAUNCHER_RELATIVE_PATH);
  mkdirSync(dirname(dest), { recursive: true });
  run("xcrun", [
    "--sdk",
    "macosx",
    "clang",
    "-arch",
    "arm64",
    `-mmacosx-version-min=${minimumMacOS}`,
    "-Os",
    "-Wall",
    "-Werror",
    "-o",
    dest,
    LAUNCHER_SOURCE,
  ]);
  return dest;
}

export function installAgentPlist(appPath: string): string {
  const dest = join(appPath, AGENT_PLIST_RELATIVE_PATH);
  mkdirSync(dirname(dest), { recursive: true });
  copyFileSync(AGENT_PLIST_SOURCE, dest);
  run("plutil", ["-lint", dest]);
  return dest;
}

/** codesign for every Mach-O `machOSigningOrder` lists; bun and the launcher get their roles. */
export function helpersCodesignCommands(
  appPath: string,
  signing: SigningIdentity,
  entitlementsPath: string,
): string[][] {
  const roles = new Map([
    [bundledBunPath(appPath), { identifier: SERVER_WORKER_IDENTIFIER, entitlementsPath }],
    [join(appPath, LAUNCHER_RELATIVE_PATH), { identifier: LAUNCHER_IDENTIFIER }],
  ]);
  return machOSigningOrder(appPath).map((path) => codesignArgs(signing, path, roles.get(path) ?? null));
}

/** Names the staged helpers: this script, the pinned Bun, and every server source file. */
export function helpersCacheKey(repoRoot: string = REPO_ROOT): string {
  const hash = createHash("sha256");
  hash.update(readFileSync(import.meta.path)).update(PINNED_BUN_SHA256);
  for (const path of serverSourceFiles(repoRoot)) {
    hash.update(`\0${path}\0`).update(readFileSync(join(repoRoot, path)));
  }
  return hash.digest("hex").slice(0, 32);
}

/** Keep the newest `keep` staged trees in the cache; the Bun zip stays. */
function pruneCache(keep: number): void {
  const staged = readdirSync(CACHE_DIR, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && /^[0-9a-f]{32}$/.test(entry.name))
    .map((entry) => join(CACHE_DIR, entry.name))
    .sort((a, b) => statSync(b).mtimeMs - statSync(a).mtimeMs);
  for (const path of staged.slice(keep)) rmSync(path, { recursive: true, force: true });
}

/** The identity Xcode signs this build with, or null when the build is not signed. */
export function signingFromXcode(env: NodeJS.ProcessEnv): SigningIdentity | null {
  const identity = env.EXPANDED_CODE_SIGN_IDENTITY;
  if (env.CODE_SIGNING_ALLOWED === "NO" || !identity) return null;
  if (identity === "-") return { identity, timestamp: false };
  const team = env.DEVELOPMENT_TEAM;
  if (!team) throw new Error("DEVELOPMENT_TEAM is empty; the helpers' requirement names the team");
  const timestamp = (env.EXPANDED_CODE_SIGN_IDENTITY_NAME ?? "").startsWith("Developer ID");
  return { identity, team, timestamp };
}

/**
 * Oppi's Mac Catalyst build phase (project.yml): put the server, Bun, the launcher, and the
 * agent plist into the built app and sign the helpers before Xcode signs the app. The staged
 * server and Bun come from CACHE_DIR while `helpersCacheKey` holds; a build whose inputs and
 * identity match the previous one into the same app does nothing.
 */
export async function buildPhase(env: NodeJS.ProcessEnv = process.env): Promise<void> {
  if (env.IS_MACCATALYST !== "YES") {
    console.log("note: not a Mac Catalyst build; no bundled server");
    return;
  }
  const app = join(env.TARGET_BUILD_DIR ?? "", env.WRAPPER_NAME ?? "");
  const stampDir = env.DERIVED_FILE_DIR;
  if (!env.TARGET_BUILD_DIR || !env.WRAPPER_NAME || !stampDir) {
    throw new Error("Run from Xcode: TARGET_BUILD_DIR, WRAPPER_NAME and DERIVED_FILE_DIR are required");
  }
  // An unsigned server cannot run as a login item, so a compile-only build (the pre-push
  // Catalyst lane) skips the staging and its network installs.
  const signing = signingFromXcode(env);
  if (!signing) {
    console.log("note: code signing is off; no bundled server");
    return;
  }
  const key = helpersCacheKey();
  const stampPath = join(stampDir, "mac-server-helpers.stamp");
  const stamp = [
    key,
    sha256Hex(readFileSync(LAUNCHER_SOURCE)),
    sha256Hex(readFileSync(AGENT_PLIST_SOURCE)),
    JSON.stringify(signing),
    app,
  ].join("\n");
  if (
    existsSync(join(app, LAUNCHER_RELATIVE_PATH)) &&
    existsSync(join(app, AGENT_PLIST_RELATIVE_PATH)) &&
    existsSync(stampPath) &&
    readFileSync(stampPath, "utf8") === stamp
  ) {
    console.log(`note: bundled server unchanged (${key})`);
    return;
  }

  const staged = join(CACHE_DIR, key);
  if (!existsSync(join(staged, "complete"))) {
    console.log(`note: staging the bundled server (${key}); the first build after a server change takes minutes`);
    rmSync(staged, { recursive: true, force: true });
    await stageHelpers(staged, { cacheDir: CACHE_DIR });
    writeFileSync(join(staged, "complete"), "");
    pruneCache(2);
  }

  rmSync(stampPath, { force: true });
  for (const part of [HELPERS_RELATIVE_PATH, BUNDLED_SERVER_RELATIVE_PATH]) {
    const dest = join(app, part);
    rmSync(dest, { recursive: true, force: true });
    mkdirSync(dirname(dest), { recursive: true });
    // APFS clones: signing below rewrites only the app's copies.
    run("cp", ["-Rc", join(staged, part), dest]);
  }
  buildLauncher(app, env.MACOSX_DEPLOYMENT_TARGET || "26.0");
  installAgentPlist(app);
  mkdirSync(stampDir, { recursive: true });
  const entitlements = join(stampDir, "OppiServer.entitlements");
  writeFileSync(entitlements, serverBunEntitlementsPlist());
  for (const [command, ...args] of helpersCodesignCommands(app, signing, entitlements)) run(command, args);
  writeFileSync(stampPath, stamp);
}

function flagValue(args: string[], name: string): string | undefined {
  const index = args.indexOf(name);
  if (index === -1 || index + 1 >= args.length) return undefined;
  return args[index + 1];
}

function printUsage(): never {
  console.error(
    "Usage: bundle-mac-server-bun.ts <build-phase|stage|sign-list|codesign-args|write-entitlements|identifier> [--app <app>] [--package <tgz>] [--identity <id>] [--team <TEAMID>] [--entitlements <plist>] [--output <plist>]",
  );
  process.exit(2);
}

if (import.meta.main) {
  const [command, ...rest] = process.argv.slice(2);
  if (!command) printUsage();

  switch (command) {
    case "build-phase":
      await buildPhase();
      break;
    case "identifier":
      console.log(SERVER_WORKER_IDENTIFIER);
      break;
    case "write-entitlements": {
      const output = flagValue(rest, "--output");
      if (!output) printUsage();
      writeFileSync(output, serverBunEntitlementsPlist());
      console.log(output);
      break;
    }
    case "stage": {
      const app = flagValue(rest, "--app");
      if (!app) printUsage();
      const packageTarball = flagValue(rest, "--package");
      for (const path of await stageHelpers(app, { packageTarball, cacheDir: CACHE_DIR })) {
        console.log(path);
      }
      break;
    }
    case "sign-list": {
      const app = flagValue(rest, "--app");
      if (!app) printUsage();
      for (const path of machOSigningOrder(app)) console.log(path);
      break;
    }
    case "codesign-args": {
      const app = flagValue(rest, "--app");
      const identity = flagValue(rest, "--identity");
      const team = flagValue(rest, "--team");
      const entitlements = flagValue(rest, "--entitlements");
      if (!app || !identity || !entitlements) printUsage();
      for (const args of helpersCodesignCommands(app, { identity, team, timestamp: true }, entitlements)) {
        console.log(args.map((arg) => JSON.stringify(arg)).join(" "));
      }
      break;
    }
    default:
      printUsage();
  }
}
