#!/usr/bin/env bun
// Optional fast, volatile home for a checkout's `clients/apple/.build`.
//
// OPPI_BUILD_ROOT names a directory (a RAM disk, say). While it exists, `.build` is a symlink to
// `<root>/<checkout name>-<hash of its path>`, so every checkout gets its own folder and concurrent
// builds never share one. Unset, or with the directory missing (volume not mounted), a checkout
// without a link builds in the ordinary `.build` folder it always had. A checkout whose link points
// into the missing volume keeps the link: buildVolumeMissing names it, and builds stop there instead
// of silently going cold on disk. The shared compilation cache lives at `<root>/xcode-cache` then
// (sim-pool-build.ts `compilationCache`). Every build start also keeps the root from filling up:
// folders of removed checkouts go, and under MIN_FREE_BYTES free, stale runs, idle worktree `dd/`
// directories, and finally the shared compile cache do (relieveBuildRoot).
//
//   bun build-root.ts [<apple dir>]           link the checkout's .build; prints only what space relief removed, never fails
//   bun build-root.ts --check [<apple dir>]   link it, then print buildVolumeMissing's line and exit 1 if it
//                                             applies (for shell entry points that run xcodegen themselves)
import { createHash } from "node:crypto";
import { accessSync, closeSync, constants, existsSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, readlinkSync, realpathSync, renameSync, rmSync, statfsSync, statSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { flockFd, LOCK_EX, LOCK_NB, processAlive } from "./sim-pool-lock";

const OWNER_FILE = ".checkout";

/**
 * A build root that can take builds: a writable directory. A RAM disk that jetsam detached leaves its
 * mount point behind as an empty, unwritable directory (`d--x--x--x`), which is not one.
 */
function usableRoot(root: string): boolean {
  try {
    accessSync(root, constants.W_OK | constants.X_OK);
    return statSync(root).isDirectory();
  } catch {
    return false;
  }
}

/** The build root, when it is set and mounted. */
export function buildRoot(env: NodeJS.ProcessEnv): string | undefined {
  const root = env.OPPI_BUILD_ROOT?.trim();
  if (!root || !usableRoot(root)) return undefined;
  try {
    return realpathSync(root);
  } catch {
    return undefined;
  }
}

function folderFor(root: string, appleDir: string): string {
  const real = realpathSync(appleDir);
  const id = createHash("sha1").update(real).digest("hex").slice(0, 8);
  const name = basename(dirname(dirname(real))).replace(/[^\w.-]/g, "_");
  return join(root, `${name}-${id}`);
}

function lstatOrNull(path: string) {
  try {
    return lstatSync(path);
  } catch {
    return null;
  }
}

/** The folder `.build` links to when that folder's `.checkout` names this checkout; else undefined. */
function managedFolder(appleDir: string): string | undefined {
  try {
    const link = join(appleDir, ".build");
    if (!lstatSync(link).isSymbolicLink()) return undefined;
    const folder = realpathSync(link);
    return readFileSync(join(folder, OWNER_FILE), "utf8").trim() === realpathSync(appleDir) ? folder : undefined;
  } catch {
    return undefined;
  }
}

/** True when `.build` is the link this module made for this checkout, so cleanup tools may follow it. */
export function isManagedBuildLink(appleDir: string): boolean {
  return managedFolder(appleDir) !== undefined;
}

/** The root this checkout builds under: OPPI_BUILD_ROOT while mounted, else the root its managed link lives in. */
export function buildRootFor(appleDir: string, env: NodeJS.ProcessEnv): string | undefined {
  const folder = managedFolder(appleDir);
  return buildRoot(env) ?? (folder ? dirname(folder) : undefined);
}

/**
 * Why this checkout cannot build now, or undefined: OPPI_BUILD_ROOT is set, `.build` links into it, and
 * the volume is gone (not mounted, or an unwritable leftover mount point). A build there would fail
 * part way with ENOENT, or fall back to a cold build on disk without anyone asking for one.
 */
export function buildVolumeMissing(appleDir: string, env: NodeJS.ProcessEnv = process.env): string | undefined {
  const root = env.OPPI_BUILD_ROOT?.trim();
  const link = join(appleDir, ".build");
  if (!root || !lstatOrNull(link)?.isSymbolicLink() || existsSync(link) || usableRoot(root)) return undefined;
  return (
    `build volume missing: ${link} links to ${readlinkSync(link)}, but the build root ${root} (OPPI_BUILD_ROOT) is not mounted. ` +
    `Recreate the RAM disk (oppi-ramdisk.sh), then run again. Recreating the disk empties it under every build ` +
    `still running on it, so let those finish or stop first.`
  );
}

/** The folder `.build` resolves to and the device it lives on; undefined when it does not resolve. */
export type BuildVolume = { folder: string; dev: number };

export function buildVolumeOf(appleDir: string): BuildVolume | undefined {
  try {
    const folder = realpathSync(join(appleDir, ".build"));
    return { folder, dev: statSync(folder).dev };
  } catch {
    return undefined;
  }
}

/**
 * Why the build volume a running build started on is gone, or undefined: `.build` no longer resolves
 * (its volume was detached), it resolves to another device (the volume was recreated, empty), or one
 * of `paths` (the build's log, its DerivedData) vanished. Every build on that volume lost its output
 * at once; the failure is the machine's, not the change under test.
 */
export function buildVolumeLost(appleDir: string, start: BuildVolume, paths: string[]): string | undefined {
  const now = buildVolumeOf(appleDir);
  if (!now) return `build volume lost: ${start.folder} disappeared mid-build`;
  if (now.folder !== start.folder || now.dev !== start.dev) return `build volume lost: ${start.folder} was replaced mid-build (device ${start.dev}, now ${now.dev} at ${now.folder})`;
  const gone = paths.find((path) => !existsSync(path));
  return gone ? `build volume lost: ${gone} disappeared mid-build` : undefined;
}

/**
 * Drop folders of checkouts that no longer exist. A checkout's `.build` link may be gone while the checkout lives
 * (git clean), and a checkout on an unmounted volume is absent too: only a folder whose worktree directory's parent
 * is present (the volume is mounted) is judged.
 */
function reapOrphans(root: string): string[] {
  const reaped: string[] = [];
  for (const name of readdirSync(root)) {
    try {
      const owner = join(root, name, OWNER_FILE);
      if (!existsSync(owner)) continue;
      const apple = readFileSync(owner, "utf8").trim();
      const worktree = dirname(dirname(apple));
      if (apple && !existsSync(apple) && existsSync(dirname(worktree))) {
        rmSync(join(root, name), { recursive: true, force: true });
        reaped.push(join(root, name));
      }
    } catch {
      // A folder that cannot be judged stays.
    }
  }
  return reaped;
}

const REMOVING = /\.removing-(\d+)$/;

/**
 * Drop folders a relief renamed aside (`<folder>/dd`, `xcode-cache/<Xcode>/{cas,modulecache}`) and then died
 * before deleting: their `.removing-<pid>` names a process that is gone. A folder this user may not read
 * (macOS's own `.Spotlight-V100` and `.fseventsd` on every volume) holds none, and must not stop the relief.
 */
function sweepRemovals(root: string): string[] {
  const cache = join(root, "xcode-cache");
  const parents = readdirSync(root).map((name) => join(root, name));
  if (existsSync(cache)) parents.push(...readdirSync(cache).map((name) => join(cache, name)));
  const swept: string[] = [];
  for (const parent of parents) {
    if (!lstatOrNull(parent)?.isDirectory()) continue;
    let names: string[];
    try {
      names = readdirSync(parent);
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      if (code === "EPERM" || code === "EACCES") continue;
      throw error;
    }
    for (const name of names) {
      const pid = Number(REMOVING.exec(name)?.[1]);
      if (!pid || processAlive(pid)) continue;
      rmSync(join(parent, name), { recursive: true, force: true });
      swept.push(join(parent, name));
    }
  }
  return swept;
}

/** Rename `path` aside for deletion; false when it is already gone (another relief took it). */
function moveAside(path: string, aside: string): boolean {
  try {
    renameSync(path, aside);
    return true;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return false;
    throw error;
  }
}

/** Something still has files open under `dir`: a running build must not lose its folder. */
function inUse(dir: string): boolean {
  const lsof = spawnSync("lsof", ["-t", "+D", dir], { encoding: "utf8", timeout: 60_000 });
  return lsof.status !== 1 || (lsof.stdout ?? "").trim() !== "";
}

/** Below this much free space on the build root, a build start frees space before it builds (relieveBuildRoot). */
export const MIN_FREE_BYTES = 15 * 1024 ** 3;
/** A run folder untouched this long, with nothing open in it and its run's process gone, is a finished run's leftover output. */
export const STALE_RUN_MS = 15 * 60_000;
/** A checkout's DerivedData (`dd/`) untouched this long, with nothing open in it, is trimmed before the shared cache. */
export const STALE_DD_MS = 15 * 60_000;

export type ReliefProbe = { freeBytes(root: string): number; inUse(dir: string): boolean; xcodebuildRunning(): boolean };

const systemProbe: ReliefProbe = {
  freeBytes(root) {
    const fs = statfsSync(root);
    return fs.bavail * fs.bsize;
  },
  inUse,
  // pgrep exits 1 when nothing matches; anything else (a match, or an error) counts as running.
  xcodebuildRunning: () => spawnSync("pgrep", ["-x", "xcodebuild"], { timeout: 10_000 }).status !== 1,
};

const gib = (bytes: number) => `${(bytes / 1024 ** 3).toFixed(1)} GiB`;
const idleAge = (ms: number) => (ms >= 3_600_000 ? `${Math.round(ms / 3_600_000)}h` : `${Math.round(ms / 60_000)}m`);

/** Most recent activity in a checkout's DerivedData: the folder itself, its stamp/unsettled markers, products, or build db. */
function derivedDataMtime(ddPath: string): number {
  const probes = [
    ddPath,
    join(ddPath, "oppi-build-stamp.json"),
    join(ddPath, "oppi-build-unsettled"),
    join(ddPath, "Build", "Products"),
    join(ddPath, "Build", "Intermediates.noindex", "XCBuildData"),
    join(ddPath, "Build", "Intermediates.noindex", "XCBuildData", "build.db"),
  ];
  let latest = 0;
  for (const path of probes) {
    const stat = lstatOrNull(path);
    if (stat && stat.mtimeMs > latest) latest = stat.mtimeMs;
  }
  return latest;
}

/**
 * Remove folders of checkouts that no longer exist (reapOrphans): removing a worktree drops only its link, whoever
 * removes it. Then free space on a build root that has less than `minFree` left, in order, stopping once there is enough:
 *   1. stale run outputs (`<folder>/runs/<run>`, untouched STALE_RUN_MS, nothing open in them), oldest first, in
 *      any checkout's folder; recent or open runs, and runs whose `-<pid>` suffix names a live process, stay;
 *   2. idle worktree DerivedData (`<folder>/dd`, untouched STALE_DD_MS, nothing open in them, excluding `keepFolder`),
 *      oldest first, renamed aside before deletion while holding `<folder>/dd.lock` (a build holds it exclusively for
 *      its whole run, so a locked dd/ stays and no build can start on one mid-removal); keeping the shared compile cache lets an evicted worktree rebuild
 *      warm from CAS instead of forcing every checkout cold;
 *   3. the shared compile cache (`xcode-cache/<Xcode>/{cas,modulecache}`), only while no xcodebuild runs. Each is
 *      renamed aside before it is deleted, so a build that starts meanwhile finds no cache rather than half of one.
 * Every call first drops what a relief that died left renamed aside (sweepRemovals).
 * Returns one line per removal, and why the cache stayed; empty when nothing went and nothing was short.
 */
export function relieveBuildRoot(
  root: string,
  minFree = MIN_FREE_BYTES,
  probe: ReliefProbe = systemProbe,
  keepFolder?: string,
): string[] {
  const lines = [
    ...reapOrphans(root).map((folder) => `removed ${folder} (its checkout is gone)`),
    ...sweepRemovals(root).map((path) => `removed ${path} (left by a space relief that stopped)`),
  ];
  const start = probe.freeBytes(root);
  if (start >= minFree) return lines;
  const enough = () => probe.freeBytes(root) >= minFree;
  lines.push(`low on space: ${gib(start)} free on ${root}, under ${gib(minFree)}`);
  const now = Date.now();
  const checkoutFolders = readdirSync(root)
    .filter((name) => existsSync(join(root, name, OWNER_FILE)))
    .map((name) => join(root, name));
  const runs = checkoutFolders
    .flatMap((folder) => {
      const dir = join(folder, "runs");
      return existsSync(dir) ? readdirSync(dir).map((run) => join(dir, run)) : [];
    })
    .flatMap((path) => {
      const stat = lstatOrNull(path);
      return stat ? [{ path, mtime: stat.mtimeMs }] : [];
    })
    .filter((run) => {
      const pid = Number(/-(\d+)$/.exec(basename(run.path))?.[1]);
      return now - run.mtime >= STALE_RUN_MS && !(pid && processAlive(pid));
    })
    .sort((a, b) => a.mtime - b.mtime);
  for (const run of runs) {
    if (enough()) break;
    if (probe.inUse(run.path)) continue;
    rmSync(run.path, { recursive: true, force: true });
    lines.push(`removed ${run.path} (run output idle ${idleAge(now - run.mtime)})`);
  }
  if (!enough()) {
    const dds = checkoutFolders
      .filter((folder) => folder !== keepFolder)
      .map((folder) => join(folder, "dd"))
      .filter((path) => lstatOrNull(path)?.isDirectory())
      .map((path) => ({ path, mtime: derivedDataMtime(path) }))
      .filter((dd) => now - dd.mtime >= STALE_DD_MS)
      .sort((a, b) => a.mtime - b.mtime);
    for (const dd of dds) {
      if (enough()) break;
      const aside = `${dd.path}.removing-${process.pid}`;
      const lock = openSync(`${dd.path}.lock`, "a");
      let moved: boolean;
      try {
        moved = flockFd(lock, LOCK_EX | LOCK_NB) === 0 && !probe.inUse(dd.path) && moveAside(dd.path, aside);
      } finally {
        closeSync(lock);
      }
      if (!moved) continue;
      rmSync(aside, { recursive: true, force: true });
      lines.push(`removed ${dd.path} (worktree DerivedData idle ${idleAge(now - dd.mtime)})`);
    }
  }
  const cache = join(root, "xcode-cache");
  if (!enough() && existsSync(cache)) {
    if (probe.xcodebuildRunning()) {
      lines.push(`kept ${cache}: an xcodebuild is running and may be reading it`);
    } else {
      for (const xcode of readdirSync(cache)) {
        for (const part of ["cas", "modulecache"]) {
          const path = join(cache, xcode, part);
          const aside = `${path}.removing-${process.pid}`;
          if (!moveAside(path, aside)) continue;
          rmSync(aside, { recursive: true, force: true });
          lines.push(`removed ${path} (shared compile cache; the next build starts cold)`);
        }
      }
    }
  }
  lines.push(`${gib(probe.freeBytes(root))} free now`);
  return lines;
}

const sleepMs = (ms: number) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

/** Exclusive for the move of a real `.build` to the root; a second caller waits for the first to finish. */
function withMigrationLock<T>(link: string, body: () => T): T | undefined {
  const lock = `${link}.migrating`;
  for (let waited = 0; ; waited += 100) {
    try {
      mkdirSync(lock);
      break;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") return undefined;
    }
    // The holder died mid-move (several minutes is far beyond a rename and a link): take over.
    if (waited >= 300_000) rmSync(lock, { recursive: true, force: true });
    sleepMs(100);
  }
  try {
    return body();
  } finally {
    rmSync(lock, { recursive: true, force: true });
  }
}

/**
 * Point `<appleDir>/.build` at its folder under OPPI_BUILD_ROOT, or leave it an ordinary folder, then reap
 * removed checkouts' folders and relieve a nearly full root (relieveBuildRoot), logging what went to stderr.
 * Returns the folder when linked. Never throws: a failure leaves today's on-disk `.build`.
 */
export function ensureBuildLink(appleDir: string, env: NodeJS.ProcessEnv = process.env): string | undefined {
  const folder = linkBuildFolder(appleDir, env);
  const root = buildRoot(env);
  try {
    if (root) for (const line of relieveBuildRoot(root, MIN_FREE_BYTES, systemProbe, folder)) console.error(`[build-root] ${line}`);
  } catch (error) {
    console.error(`[build-root] space relief stopped: ${(error as Error).message}`);
  }
  return folder;
}

function linkBuildFolder(appleDir: string, env: NodeJS.ProcessEnv): string | undefined {
  try {
    const link = join(appleDir, ".build");
    const root = buildRoot(env);
    // A link into a volume that was recreated empty, or into a root no longer configured, is dropped and
    // made again. One into a configured volume that is gone stays, so buildVolumeMissing can say so.
    if (lstatOrNull(link)?.isSymbolicLink() && !existsSync(link)) {
      if (buildVolumeMissing(appleDir, env)) return undefined;
      unlinkSync(link);
    }
    if (!root) return undefined;
    const target = folderFor(root, appleDir);
    const claim = () => {
      mkdirSync(target, { recursive: true });
      writeFileSync(join(target, OWNER_FILE), `${realpathSync(appleDir)}\n`);
      symlinkSync(target, link);
    };
    let current = lstatOrNull(link);
    if (current?.isSymbolicLink()) {
      if (readlinkSync(link) === target) return target;
      // Another checkout's folder (a moved worktree): relink. A link outside the root is someone's own.
      if (!readlinkSync(link).startsWith(`${root}/`)) return undefined;
      unlinkSync(link);
      current = null;
    }
    if (!current) {
      claim();
      return target;
    }
    if (!current.isDirectory()) return undefined;
    // An existing real folder moves over once nothing uses it; its contents are a rebuildable cache. The rename
    // and the link follow each other at once, so concurrent callers find a link, never a missing `.build`.
    return withMigrationLock(link, () => {
      const now = lstatOrNull(link);
      if (now?.isSymbolicLink()) return readlinkSync(link) === target ? target : undefined;
      if (!now?.isDirectory() || inUse(link)) return undefined;
      const old = `${link}.old-${process.pid}`;
      renameSync(link, old);
      claim();
      rmSync(old, { recursive: true, force: true });
      return target;
    });
  } catch {
    return undefined;
  }
}

if (import.meta.main) {
  const check = process.argv[2] === "--check";
  const appleDir = resolve(process.argv[check ? 3 : 2] ?? join(dirname(fileURLToPath(import.meta.url)), ".."));
  ensureBuildLink(appleDir);
  const missing = check ? buildVolumeMissing(appleDir) : undefined;
  if (missing) {
    console.error(missing);
    process.exit(1);
  }
}
