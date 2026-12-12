import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, closeSync, existsSync, lstatSync, mkdirSync, mkdtempSync, openSync, readdirSync, readlinkSync, realpathSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { buildRoot, buildRootFor, buildVolumeLost, buildVolumeMissing, buildVolumeOf, ensureBuildLink, isManagedBuildLink, relieveBuildRoot } from "./build-root";
import { flockFd, LOCK_EX, LOCK_NB } from "./sim-pool-lock";

const made: string[] = [];
function temp(): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), "build-root-")));
  made.push(dir);
  return dir;
}
function checkout(base: string, name: string): string {
  const apple = join(base, name, "clients", "apple");
  mkdirSync(apple, { recursive: true });
  return apple;
}
afterEach(() => {
  for (const dir of made.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe("build root", () => {
  test("without a root, .build stays an ordinary folder; a link into a configured root that is gone stays and is named", () => {
    const base = temp();
    const apple = checkout(base, "wt-a");
    expect(ensureBuildLink(apple, {})).toBeUndefined();
    expect(existsSync(join(apple, ".build"))).toBe(false);
    const env = { OPPI_BUILD_ROOT: join(base, "absent") };
    symlinkSync(join(base, "absent", "gone"), join(apple, ".build"));
    expect(buildRoot(env)).toBeUndefined();
    expect(ensureBuildLink(apple, env)).toBeUndefined();
    expect(lstatSync(join(apple, ".build")).isSymbolicLink()).toBe(true);
    expect(buildVolumeMissing(apple, env)).toContain("build volume missing:");
    expect(buildVolumeMissing(apple, env)).toContain("oppi-ramdisk.sh");
    // A detached RAM disk leaves its mount point behind, empty and unwritable: still not mounted.
    mkdirSync(join(base, "absent"), { mode: 0o111 });
    expect(buildRoot(env)).toBeUndefined();
    expect(buildVolumeMissing(apple, env)).toContain("is not mounted");
    chmodSync(join(base, "absent"), 0o755);
    // Mounted again (empty): the link is made again.
    expect(buildVolumeMissing(apple, env)).toBeUndefined();
    expect(ensureBuildLink(apple, env)).toBe(readlinkSync(join(apple, ".build")));
    expect(existsSync(join(apple, ".build"))).toBe(true);
    // With no root configured any more, a dead link is dropped and .build is an ordinary folder again.
    const other = checkout(base, "wt-b");
    symlinkSync(join(base, "elsewhere", "gone"), join(other, ".build"));
    expect(buildVolumeMissing(other, {})).toBeUndefined();
    expect(ensureBuildLink(other, {})).toBeUndefined();
    expect(() => lstatSync(join(other, ".build"))).toThrow();
  });

  test("a build volume is lost when .build stops resolving, moves to another device, or a watched path vanishes", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(root);
    const apple = checkout(base, "wt-a");
    const folder = ensureBuildLink(apple, { OPPI_BUILD_ROOT: root })!;
    const log = join(folder, "logs", "build.log");
    mkdirSync(dirname(log));
    writeFileSync(log, "");
    const start = buildVolumeOf(apple)!;
    expect(buildVolumeLost(apple, start, [log])).toBeUndefined();
    expect(buildVolumeLost(apple, { ...start, dev: start.dev + 1 }, [log])).toContain("was replaced mid-build");
    rmSync(log);
    expect(buildVolumeLost(apple, start, [log])).toBe(`build volume lost: ${log} disappeared mid-build`);
    rmSync(root, { recursive: true });
    expect(buildVolumeLost(apple, start, [log])).toBe(`build volume lost: ${folder} disappeared mid-build`);
  });

  test("each checkout links to its own folder and an existing folder moves over", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(root);
    const env = { OPPI_BUILD_ROOT: root };
    const a = checkout(base, "wt-a");
    const b = checkout(base, "wt-b");
    mkdirSync(join(a, ".build", "dd"), { recursive: true });
    const folderA = ensureBuildLink(a, env)!;
    const folderB = ensureBuildLink(b, env)!;
    expect(folderA).not.toBe(folderB);
    expect(readlinkSync(join(a, ".build"))).toBe(folderA);
    expect(existsSync(join(folderA, "dd"))).toBe(false);
    expect(isManagedBuildLink(a)).toBe(true);
    expect(ensureBuildLink(a, env)).toBe(folderA);
  });

  test("a deleted link finds its folder again; folders of removed checkouts are reaped", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(root);
    const env = { OPPI_BUILD_ROOT: root };
    const a = checkout(base, "wt-a");
    const b = checkout(base, "wt-b");
    const folderA = ensureBuildLink(a, env)!;
    const folderB = ensureBuildLink(b, env)!;
    writeFileSync(join(folderA, "kept"), "x");
    rmSync(join(a, ".build"));
    rmSync(join(base, "wt-b"), { recursive: true });
    expect(ensureBuildLink(a, env)).toBe(folderA);
    expect(existsSync(join(folderA, "kept"))).toBe(true);
    expect(existsSync(folderB)).toBe(false);
    // A checkout whose link is already in place reaps too: removing a worktree only drops its link.
    const c = checkout(base, "wt-c");
    const folderC = ensureBuildLink(c, env)!;
    rmSync(join(base, "wt-c"), { recursive: true });
    expect(ensureBuildLink(a, env)).toBe(folderA);
    expect(existsSync(folderC)).toBe(false);
    expect(existsSync(join(folderA, "kept"))).toBe(true);
  });

  test("low on space, a build start frees stale runs (>=15m), then idle worktree dd/, then compile cache only while no xcodebuild runs", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(root);
    const folderA = ensureBuildLink(checkout(base, "wt-a"), { OPPI_BUILD_ROOT: root })!;
    const folderB = ensureBuildLink(checkout(base, "wt-b"), { OPPI_BUILD_ROOT: root })!;
    const folderC = ensureBuildLink(checkout(base, "wt-c"), { OPPI_BUILD_ROOT: root })!;
    const folderBusy = ensureBuildLink(checkout(base, "wt-busy"), { OPPI_BUILD_ROOT: root })!;
    const folderFresh = ensureBuildLink(checkout(base, "wt-fresh"), { OPPI_BUILD_ROOT: root })!;
    const file = (path: string, bytes: number, ageMinutes = 0) => {
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(path, "x".repeat(bytes));
      const at = new Date(Date.now() - ageMinutes * 60_000);
      utimesSync(path, at, at);
      utimesSync(dirname(path), at, at);
    };
    // Runs: 30m and 20m are stale (>= 15m); 5m is fresh; busy is in use.
    file(join(folderA, "runs", "older", "out"), 1000, 30);
    file(join(folderA, "runs", "old", "out"), 1000, 20);
    file(join(folderA, "runs", "busy", "out"), 1000, 40);
    file(join(folderA, "runs", "fresh", "out"), 1000, 5);
    // Worktree DerivedData: folderA is keepFolder (caller), folderB/folderC are idle (>= 15m),
    // folderBusy is in use, folderFresh has an old dd/ dir but a fresh build stamp.
    file(join(folderA, "dd", "out"), 1000, 120);
    file(join(folderB, "dd", "out"), 1000, 90);
    file(join(folderC, "dd", "out"), 1000, 30);
    file(join(folderBusy, "dd", "out"), 1000, 120);
    file(join(folderFresh, "dd", "out"), 1000, 120);
    const freshStamp = join(folderFresh, "dd", "oppi-build-stamp.json");
    writeFileSync(freshStamp, "{}");
    const oldDdAt = new Date(Date.now() - 120 * 60_000);
    utimesSync(join(folderFresh, "dd"), oldDdAt, oldDdAt);
    file(join(root, "xcode-cache", "Xcode-1.app", "cas", "blob"), 3000, 2400);
    file(join(root, "xcode-cache", "Xcode-1.app", "modulecache", "m"), 1000, 2400);

    // Total files ~13,000 bytes (plus tiny .checkout files) on a 14,000-byte volume (~800 free initially).
    const used = (dir: string): number =>
      readdirSync(dir, { withFileTypes: true }).reduce((n, e) => n + (e.isDirectory() ? used(join(dir, e.name)) : statSync(join(dir, e.name)).size), 0);
    let building = true;
    const probe = {
      freeBytes: () => 14_000 - used(root),
      inUse: (dir: string) => dir.endsWith("busy") || dir === join(folderBusy, "dd"),
      xcodebuildRunning: () => building,
    };
    const runs = () => readdirSync(join(folderA, "runs")).sort();

    // Enough room: nothing goes.
    expect(relieveBuildRoot(root, 500, probe, folderA)).toEqual([]);
    // Short: oldest stale run (30m) goes first and is enough; idle dd/ and cache stay untouched.
    const step1 = relieveBuildRoot(root, 1500, probe, folderA).join("\n");
    expect(step1).toContain(join(folderA, "runs", "older"));
    expect(step1).toContain("idle 30m");
    expect(runs()).toEqual(["busy", "fresh", "old"]);
    expect(existsSync(join(folderB, "dd", "out"))).toBe(true);
    expect(existsSync(join(root, "xcode-cache", "Xcode-1.app", "cas", "blob"))).toBe(true);
    // Need more room: 20m stale run goes (proving 15m threshold), then oldest idle worktree dd/ (folderB, 90m)
    // goes BEFORE xcode-cache is touched; folderC (30m), folderA (keepFolder), busy, fresh, and cache all stay.
    const step2 = relieveBuildRoot(root, 3500, probe, folderA).join("\n");
    expect(step2).toContain(join(folderA, "runs", "old"));
    expect(step2).toContain(join(folderB, "dd"));
    expect(runs()).toEqual(["busy", "fresh"]);
    expect(existsSync(join(folderB, "dd"))).toBe(false);
    expect(existsSync(join(folderC, "dd", "out"))).toBe(true);
    expect(existsSync(join(folderA, "dd", "out"))).toBe(true);
    expect(existsSync(join(root, "xcode-cache", "Xcode-1.app", "cas", "blob"))).toBe(true);
    // Still short after the remaining idle worktree dd/ (folderC): cache stays while a build runs, and log says why.
    const kept = relieveBuildRoot(root, 5000, probe, folderA);
    expect(kept.join("\n")).toContain(join(folderC, "dd"));
    expect(kept.join("\n")).toContain("xcodebuild is running");
    expect(existsSync(join(folderC, "dd"))).toBe(false);
    expect(existsSync(join(root, "xcode-cache", "Xcode-1.app", "cas", "blob"))).toBe(true);
    // With no build running, cas and modulecache go; keepFolder dd/, busy dd/, fresh dd/, busy/fresh runs, and .checkout stay.
    building = false;
    const cleared = relieveBuildRoot(root, 5000, probe, folderA);
    expect(cleared.join("\n")).toContain(join(root, "xcode-cache", "Xcode-1.app", "cas"));
    expect(readdirSync(join(root, "xcode-cache", "Xcode-1.app"))).toEqual([]);
    expect(runs()).toEqual(["busy", "fresh"]);
    expect(existsSync(join(folderA, "dd", "out"))).toBe(true);
    expect(existsSync(join(folderBusy, "dd", "out"))).toBe(true);
    expect(existsSync(join(folderFresh, "dd", "out"))).toBe(true);
    expect(existsSync(join(folderA, ".checkout"))).toBe(true);
    expect(existsSync(join(folderB, ".checkout"))).toBe(true);
  });

  test("relief skips a locked dd/, goes on past one that vanished, keeps a live run, and sweeps a dead relief's leftovers", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(root);
    const [locked, vanishing, idle] = ["wt-locked", "wt-vanishing", "wt-idle"].map((name) => ensureBuildLink(checkout(base, name), { OPPI_BUILD_ROOT: root })!);
    const aged = (path: string, minutes: number) => {
      mkdirSync(path, { recursive: true });
      const at = new Date(Date.now() - minutes * 60_000);
      utimesSync(path, at, at);
    };
    // Oldest first: the locked dd/, then the one another relief removes mid-scan, then an idle one.
    aged(join(locked, "dd"), 120);
    aged(join(vanishing, "dd"), 90);
    aged(join(idle, "dd"), 60);
    const deadPid = Bun.spawnSync(["true"]).pid;
    aged(join(idle, "runs", `20240101-${process.pid}`), 180);
    aged(join(idle, "runs", `20240101-${deadPid}`), 180);
    aged(join(locked, `dd.removing-${deadPid}`, "x"), 0);
    aged(join(locked, `dd.removing-${process.pid}`, "x"), 0);
    aged(join(root, "xcode-cache", "Xcode-1.app", `cas.removing-${deadPid}`), 0);
    const lock = openSync(join(locked, "dd.lock"), "a");
    try {
      expect(flockFd(lock, LOCK_EX | LOCK_NB)).toBe(0);
      const probe = {
        freeBytes: () => 0,
        inUse: (dir: string) => {
          if (dir === join(vanishing, "dd")) rmSync(dir, { recursive: true });
          return false;
        },
        xcodebuildRunning: () => true,
      };
      const lines = relieveBuildRoot(root, 1, probe).join("\n");
      expect(lines).toContain(`removed ${join(idle, "dd")} `);
      expect(lines).not.toContain(`removed ${join(locked, "dd")} `);
      expect(lines).not.toContain(`removed ${join(vanishing, "dd")} `);
    } finally {
      closeSync(lock);
    }
    expect(existsSync(join(locked, "dd"))).toBe(true);
    expect(existsSync(join(idle, "dd"))).toBe(false);
    expect(readdirSync(join(idle, "runs"))).toEqual([`20240101-${process.pid}`]);
    expect(readdirSync(locked).filter((name) => name.includes(".removing-"))).toEqual([`dd.removing-${process.pid}`]);
    expect(readdirSync(join(root, "xcode-cache", "Xcode-1.app"))).toEqual([]);
  });

  test("a folder only root may read, as macOS keeps on every volume, does not stop the sweep of a dead relief's leftovers", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(root);
    const folder = ensureBuildLink(checkout(base, "wt-a"), { OPPI_BUILD_ROOT: root })!;
    const leftover = join(folder, `dd.removing-${Bun.spawnSync(["true"]).pid}`);
    mkdirSync(leftover);
    const system = join(root, ".Spotlight-V100");
    mkdirSync(system, { mode: 0o000 });
    try {
      expect(relieveBuildRoot(root, 0)).toEqual([`removed ${leftover} (left by a space relief that stopped)`]);
    } finally {
      chmodSync(system, 0o755);
    }
    expect(existsSync(leftover)).toBe(false);
  });

  test("a link to another checkout's folder is relinked; a link outside the root is left alone", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(join(root, "elsewhere"), { recursive: true });
    const env = { OPPI_BUILD_ROOT: root };
    const a = checkout(base, "wt-a");
    symlinkSync(join(root, "elsewhere"), join(a, ".build"));
    const folder = ensureBuildLink(a, env)!;
    expect(readlinkSync(join(a, ".build"))).toBe(folder);
    const b = checkout(base, "wt-b");
    const own = join(base, "own");
    mkdirSync(own);
    symlinkSync(own, join(b, ".build"));
    expect(ensureBuildLink(b, env)).toBeUndefined();
    expect(readlinkSync(join(b, ".build"))).toBe(own);
  });

  test("managed means the folder names this checkout, with or without the env; folders on an unmounted volume are kept", () => {
    const base = temp();
    const root = join(base, "ram");
    mkdirSync(root);
    const env = { OPPI_BUILD_ROOT: root };
    const a = checkout(base, "wt-a");
    const b = checkout(base, "wt-b");
    const folderA = ensureBuildLink(a, env)!;
    ensureBuildLink(b, env);
    expect(isManagedBuildLink(a)).toBe(true);
    expect(buildRootFor(a, {})).toBe(root);
    // b's link points at a's folder: not b's own.
    rmSync(join(b, ".build"));
    symlinkSync(folderA, join(b, ".build"));
    expect(isManagedBuildLink(b)).toBe(false);
    // A checkout whose volume is unmounted (its worktree's parent is absent) is not reaped.
    const gone = join(base, "unmounted", "wt-x", "clients", "apple");
    mkdirSync(join(root, "wt-x-1234abcd"));
    writeFileSync(join(root, "wt-x-1234abcd", ".checkout"), `${gone}\n`);
    ensureBuildLink(checkout(base, "wt-c"), env);
    expect(existsSync(join(root, "wt-x-1234abcd"))).toBe(true);
  });
});
