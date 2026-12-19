import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  acquireHeavySlot,
  beginIncrementalBuild,
  buildIsCurrent,
  buildKey,
  cloneProducts,
  compilationCache,
  completionArgvForXctestrun,
  findXctestrun,
  forgetBuild,
  markPackagesResolved,
  planRun,
  recordBuild,
  selectsOnlyUiTests,
  settleIncrementalBuild,
  sharedCacheArguments,
  stripUnitTestBundles,
} from "./sim-pool-build";
import { SUBPROCESS_TEST_TIMEOUT_MS, waitUntil } from "./sim-pool-test-support";

// Every test builds a git checkout fixture and runs the pool CLI; see sim-pool-test-support.ts for the sizing.
setDefaultTimeout(SUBPROCESS_TEST_TIMEOUT_MS);

describe("planRun", () => {
  test("a test run builds once without test-execution flags and hands them to the test phase", () => {
    const plan = planRun([
      "-project", "Oppi.xcodeproj", "-scheme", "OppiUnitTests", "test",
      "-only-testing:OppiTests/FooTests", "-skip-testing", "OppiTests/BarTests",
      "-resultBundlePath", "/tmp/r.xcresult", "-retry-tests-on-failure", "-test-iterations", "2",
      "-enableCodeCoverage", "YES", "SWIFT_ACTIVE_COMPILATION_CONDITIONS=X",
    ]);
    expect(plan).toEqual({
      kind: "split",
      scheme: "OppiUnitTests",
      buildArgv: [
        "-project", "Oppi.xcodeproj", "-scheme", "OppiUnitTests", "build-for-testing",
        "-enableCodeCoverage", "YES", "SWIFT_ACTIVE_COMPILATION_CONDITIONS=X",
      ],
      testFlags: [
        "-only-testing:OppiTests/FooTests", "-skip-testing", "OppiTests/BarTests",
        "-resultBundlePath", "/tmp/r.xcresult", "-retry-tests-on-failure", "-test-iterations", "2",
        "-enableCodeCoverage", "YES",
      ],
    });
  });

  test("actions without a test run build in place; test products the caller owns only need a slot", () => {
    const build = ["-scheme", "Oppi", "build-for-testing"];
    expect(planRun(build)).toEqual({ kind: "build", buildArgv: build });
    expect(planRun(["-scheme", "Oppi", "build"])).toEqual({ kind: "build", buildArgv: ["-scheme", "Oppi", "build"] });
    expect(planRun(["-scheme", "Oppi", "test-without-building"])).toEqual({ kind: "slot", readsDerivedData: true });
    expect(planRun(["test-without-building", "-xctestrun", "/x/a.xctestrun"])).toEqual({ kind: "slot", readsDerivedData: false });
    // A test plan selects its own xctestrun; no scheme leaves nothing to find one by.
    expect(planRun(["-scheme", "Oppi", "-testPlan", "P", "test"])).toEqual({ kind: "slot", readsDerivedData: false });
    expect(planRun(["test"])).toEqual({ kind: "slot", readsDerivedData: true });
  });

  test("a unit-shard xctestrun run is parsed for completion like the scheme test it stands for", () => {
    const shard = ["test-without-building", "-xctestrun", "/r/Build/Products/OppiUnitTests_iphonesimulator27.1-arm64.xctestrun",
      "-collect-test-diagnostics", "never", "-only-testing:OppiTests", "-skip-testing:OppiTests/A"];
    expect(completionArgvForXctestrun(shard)).toEqual(["-scheme", "OppiUnitTests", "test", "-only-testing:OppiTests", "-skip-testing:OppiTests/A"]);
    // Repetition changes what a finished summary means; leave such runs unparsed.
    expect(completionArgvForXctestrun([...shard, "-test-iterations", "3"])).toBeUndefined();
  });
});

describe("unit-test bundles in a UI or E2E run's app", () => {
  test("only a run that names tests, all in UI or E2E targets, drops the unit-test bundles", () => {
    expect(selectsOnlyUiTests(["-only-testing:OppiUITests/ChatRoutesUITests/testA"])).toBe(true);
    expect(selectsOnlyUiTests(["-only-testing", "OppiE2ETests", "-only-testing:OppiUITests"])).toBe(true);
    // One unit test keeps them: the unit tests run hosted in this very app.
    expect(selectsOnlyUiTests(["-only-testing:OppiUITests/A", "-only-testing:OppiTests/B"])).toBe(false);
    // Skips and a whole-scheme run name no target, so any bundle may be needed.
    expect(selectsOnlyUiTests(["-skip-testing:OppiTests"])).toBe(false);
    expect(selectsOnlyUiTests([])).toBe(false);
  });

  test("the clone's app loses its hosted test bundles and their dSYMs, nothing else", () => {
    const products = mkdtempSync(join(tmpdir(), "strip-unit-"));
    try {
      const config = join(products, "Debug-iphonesimulator");
      const plugIns = join(config, "Oppi.app", "PlugIns");
      for (const name of ["OppiTests.xctest", "OppiTests.xctest.dSYM", "OppiPerfTests.xctest", "OppiShareExtension.appex"]) {
        mkdirSync(join(plugIns, name), { recursive: true });
      }
      // The UI test runner's own bundle is what the harness loads; it stays.
      mkdirSync(join(config, "OppiUITests-Runner.app", "PlugIns", "OppiUITests.xctest"), { recursive: true });

      expect(stripUnitTestBundles(products).sort()).toEqual([
        join("Debug-iphonesimulator", "Oppi.app", "PlugIns", "OppiPerfTests.xctest"),
        join("Debug-iphonesimulator", "Oppi.app", "PlugIns", "OppiTests.xctest"),
        join("Debug-iphonesimulator", "Oppi.app", "PlugIns", "OppiTests.xctest.dSYM"),
      ]);
      expect(readdirSync(plugIns)).toEqual(["OppiShareExtension.appex"]);
      expect(existsSync(join(config, "OppiUITests-Runner.app", "PlugIns", "OppiUITests.xctest"))).toBe(true);
    } finally {
      rmSync(products, { recursive: true, force: true });
    }
  });
});

describe("build stamp", () => {
  const dirs: string[] = [];
  afterAll(() => {
    for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
  });

  function git(root: string, ...args: string[]): void {
    const result = spawnSync("git", ["-C", root, "-c", "user.name=t", "-c", "user.email=t@t", ...args], { encoding: "utf8" });
    if (result.status !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr}`);
  }

  function checkout(): { root: string; apple: string; dd: string } {
    const root = realpathSync.native(mkdtempSync(join(tmpdir(), "build-stamp-")));
    dirs.push(root);
    const apple = join(root, "clients", "apple");
    mkdirSync(join(apple, "Oppi"), { recursive: true });
    writeFileSync(join(apple, "Oppi", "A.swift"), "let a = 1\n");
    writeFileSync(join(root, ".gitignore"), "clients/apple/.build/\nclients/apple/Vendor/\n");
    git(root, "init", "-q", "-b", "main");
    git(root, "add", ".");
    git(root, "commit", "-q", "-m", "init");
    const dd = join(apple, ".build", "dd");
    return { root, apple, dd };
  }

  const input = (fx: { root: string; apple: string }, argv = ["-scheme", "Oppi", "build"]) => ({
    root: fx.root, appleDir: fx.apple, command: "xcodebuild", argv, env: { DEVELOPER_DIR: "/nonexistent/Xcode.app/Contents/Developer" },
  });

  // Run a build the way sim-pool does: forget, "build" (write products), record.
  function build(fx: { root: string; apple: string; dd: string }, products = "one", argv?: string[]): void {
    const key = buildKey(input(fx, argv))!;
    forgetBuild(fx.dd);
    mkdirSync(join(fx.dd, "Build", "Products", "Debug-iphonesimulator", "Oppi.app"), { recursive: true });
    writeFileSync(join(fx.dd, "Build", "Products", "Debug-iphonesimulator", "Oppi.app", "Oppi"), products);
    recordBuild(fx.dd, key, () => buildKey(input(fx, argv)));
  }

  const current = (fx: { root: string; apple: string; dd: string }, argv?: string[]) => buildIsCurrent(fx.dd, buildKey(input(fx, argv))!);

  test("an unchanged checkout reuses its build; any source change rebuilds", () => {
    const fx = checkout();
    expect(current(fx)).toBe(false);
    build(fx);
    expect(current(fx)).toBe(true);
    // Tracked edit, then back to the stamped content.
    writeFileSync(join(fx.apple, "Oppi", "A.swift"), "let a = 2\n");
    expect(current(fx)).toBe(false);
    writeFileSync(join(fx.apple, "Oppi", "A.swift"), "let a = 1\n");
    expect(current(fx)).toBe(true);
    // Untracked file: its presence and its content count.
    writeFileSync(join(fx.apple, "Oppi", "B.swift"), "let b = 1\n");
    expect(current(fx)).toBe(false);
    build(fx);
    expect(current(fx)).toBe(true);
    writeFileSync(join(fx.apple, "Oppi", "B.swift"), "let b = 2\n");
    expect(current(fx)).toBe(false);
  });

  test("a new commit or another branch rebuilds, and switching back does not vouch for products built in between", () => {
    const fx = checkout();
    build(fx, "main-products");
    expect(current(fx)).toBe(true);
    git(fx.root, "switch", "-q", "-c", "other");
    writeFileSync(join(fx.apple, "Oppi", "A.swift"), "let a = 9\n");
    git(fx.root, "commit", "-q", "-am", "other");
    expect(current(fx)).toBe(false);
    build(fx, "other-products");
    expect(current(fx)).toBe(true);
    git(fx.root, "switch", "-q", "main");
    // main's key matches no stamp: the stamp now belongs to the build of `other`.
    expect(current(fx)).toBe(false);
    // An empty commit changes HEAD though the tree is the same.
    build(fx, "main-again");
    git(fx.root, "commit", "-q", "--allow-empty", "-m", "empty");
    expect(current(fx)).toBe(false);
  });

  test("another invocation, other Vendor pins, a different Xcode, or touched products do not reuse the build", () => {
    const fx = checkout();
    build(fx);
    expect(current(fx, ["-scheme", "OppiUnitTests", "build-for-testing"])).toBe(false);
    expect(buildKey({ ...input(fx), env: { DEVELOPER_DIR: "/other/Xcode.app/Contents/Developer" } })).not.toBe(buildKey(input(fx)));
    const pin = join(fx.apple, "Vendor", "TailscaleKit", "BUILD_ID");
    mkdirSync(join(fx.apple, "Vendor", "TailscaleKit"), { recursive: true });
    writeFileSync(pin, "pin-1");
    expect(current(fx)).toBe(false);
    build(fx);
    expect(current(fx)).toBe(true);
    writeFileSync(pin, "pin-2");
    expect(current(fx)).toBe(false);
    writeFileSync(pin, "pin-1");
    expect(current(fx)).toBe(true);
    // A raw xcodebuild rewrites the app behind the pool's back.
    writeFileSync(join(fx.dd, "Build", "Products", "Debug-iphonesimulator", "Oppi.app", "Oppi"), "relinked, longer");
    expect(current(fx)).toBe(false);
  });

  test("a gitignored xcconfig the build includes counts, present or absent", () => {
    const fx = checkout();
    writeFileSync(join(fx.root, ".gitignore"), "clients/apple/.build/\nclients/apple/Vendor/\nclients/apple/Local.xcconfig\n");
    writeFileSync(join(fx.apple, "Base.xcconfig"), '#include? "Local.xcconfig"\n');
    git(fx.root, "add", ".");
    git(fx.root, "commit", "-q", "-m", "xcconfig");
    build(fx);
    expect(current(fx)).toBe(true);
    const local = join(fx.apple, "Local.xcconfig");
    // Creating the optional include changes the build, though git sees nothing.
    writeFileSync(local, "OPPI_TELEMETRY_MODE = public\n");
    expect(current(fx)).toBe(false);
    build(fx);
    expect(current(fx)).toBe(true);
    writeFileSync(local, "OPPI_TELEMETRY_MODE = internal\n");
    expect(current(fx)).toBe(false);
    build(fx);
    // A file the include chain reaches counts too, and so does deleting the override again.
    writeFileSync(join(fx.apple, "Extra.xcconfig"), "FOO = 1\n");
    writeFileSync(local, '#include "Extra.xcconfig"\n');
    build(fx);
    expect(current(fx)).toBe(true);
    writeFileSync(join(fx.apple, "Extra.xcconfig"), "FOO = 2\n");
    expect(current(fx)).toBe(false);
    build(fx);
    rmSync(local);
    expect(current(fx)).toBe(false);
  });

  test("an include chain past the walk limit is never keyed instead of being truncated", () => {
    const fx = checkout();
    expect(buildKey(input(fx))).toBeDefined();
    // Base -> Chain0 -> Chain1 -> ... : 70 files, more than the walk follows.
    writeFileSync(join(fx.apple, "Base.xcconfig"), '#include "Chain0.xcconfig"\n');
    for (let i = 0; i < 70; i += 1) {
      writeFileSync(join(fx.apple, `Chain${i}.xcconfig`), i < 69 ? `#include "Chain${i + 1}.xcconfig"\n` : "LAST = 1\n");
    }
    expect(buildKey(input(fx))).toBeUndefined();
  });

  test("only the environment the build reads is keyed", () => {
    const fx = checkout();
    const env = (extra: NodeJS.ProcessEnv) => ({ ...input(fx), env: { DEVELOPER_DIR: "/nonexistent/Xcode.app/Contents/Developer", ...extra } });
    const base = buildKey(env({}));
    expect(buildKey(env({ HOME: "/somewhere/else", OPPI_SIM_POOL_WAIT: "5" }))).toBe(base);
    for (const name of ["TOOLCHAINS", "OPPI_REPO_ROOT", "SDKROOT"]) {
      expect(buildKey(env({ [name]: "x" }))).not.toBe(base);
    }
  });

  test("inherited GIT_* location variables (the pre-push hook exports GIT_DIR) do not redirect the key", () => {
    const fx = checkout();
    const other = checkout();
    writeFileSync(join(other.apple, "Oppi", "A.swift"), "let a = 'other'\n");
    const expected = buildKey(input(fx));
    const saved = { dir: process.env.GIT_DIR, tree: process.env.GIT_WORK_TREE, index: process.env.GIT_INDEX_FILE };
    process.env.GIT_DIR = join(other.root, ".git");
    process.env.GIT_WORK_TREE = other.root;
    process.env.GIT_INDEX_FILE = join(other.root, ".git", "index");
    try {
      expect(buildKey(input(fx))).toBe(expected);
    } finally {
      for (const [name, value] of [["GIT_DIR", saved.dir], ["GIT_WORK_TREE", saved.tree], ["GIT_INDEX_FILE", saved.index]] as const) {
        if (value === undefined) delete process.env[name];
        else process.env[name] = value;
      }
    }
  });

  test("a checkout holding an untracked nested git repository is never keyed", () => {
    const fx = checkout();
    expect(buildKey(input(fx))).toBeDefined();
    const nested = join(fx.root, "scratch");
    mkdirSync(nested);
    git(nested, "init", "-q");
    git(nested, "commit", "-q", "--allow-empty", "-m", "nested");
    expect(buildKey(input(fx))).toBeUndefined();
  });

  test("a failed or interrupted build leaves no stamp, and sources edited during the build are not vouched for", () => {
    const fx = checkout();
    build(fx);
    // The next build starts: the old stamp is gone even if the build never finishes.
    forgetBuild(fx.dd);
    expect(current(fx)).toBe(false);
    const key = buildKey(input(fx))!;
    writeFileSync(join(fx.apple, "Oppi", "A.swift"), "let a = 3\n");
    recordBuild(fx.dd, key, () => buildKey(input(fx)));
    expect(current(fx)).toBe(false);
  });

  test("a directory that is not a git checkout cannot be keyed", () => {
    const dir = realpathSync.native(mkdtempSync(join(tmpdir(), "build-stamp-nogit-")));
    dirs.push(dir);
    expect(buildKey({ root: dir, appleDir: dir, command: "xcodebuild", argv: [], env: {} })).toBeUndefined();
  });
});

describe("Swift incremental state after an unfinished build", () => {
  const dirs: string[] = [];
  afterAll(() => {
    for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
  });

  // Where Xcode keeps the Swift driver's dependency graph for the app module and a package module.
  function derivedData(): { dd: string; priors: string[] } {
    const dd = mkdtempSync(join(tmpdir(), "incremental-"));
    dirs.push(dd);
    const objects = (project: string, target: string) =>
      join(dd, "Build", "Intermediates.noindex", `${project}.build`, "Debug-iphonesimulator", `${target}.build`, "Objects-normal", "arm64");
    const priors = [join(objects("Oppi", "Oppi"), "Oppi-primary.priors"), join(objects("swift-markdown", "Markdown"), "Markdown-primary.priors")];
    for (const path of priors) {
      mkdirSync(join(path, ".."), { recursive: true });
      writeFileSync(path, "graph");
      writeFileSync(join(path, "..", "A.o"), "object");
    }
    return { dd, priors };
  }

  test("a build after a failed or killed one drops every module's priors; one after a clean build keeps them", () => {
    const { dd, priors } = derivedData();
    // First build in this DerivedData, then a clean finish.
    expect(beginIncrementalBuild(dd)).toEqual([]);
    settleIncrementalBuild(dd);
    expect(beginIncrementalBuild(dd)).toEqual([]);
    expect(priors.every((path) => existsSync(path))).toBe(true);

    // That build never settled (it failed or was killed): the next one starts without priors.
    expect(beginIncrementalBuild(dd).sort()).toEqual([...priors].sort());
    expect(priors.some((path) => existsSync(path))).toBe(false);
    expect(existsSync(join(priors[0], "..", "A.o"))).toBe(true);
  });
});

describe("sharedCacheArguments", () => {
  const fixture = () => {
    const root = mkdtempSync(join(tmpdir(), "shared-cache-"));
    const appleDir = join(root, "apple");
    const swiftpm = join(appleDir, "Oppi.xcodeproj", "project.xcworkspace", "xcshareddata", "swiftpm");
    mkdirSync(swiftpm, { recursive: true });
    writeFileSync(join(swiftpm, "Package.resolved"), '{"pins":[]}');
    const env = { OPPI_XCODE_CACHE_DIR: join(root, "cache"), DEVELOPER_DIR: "/x/Xcode-9.app/Contents/Developer" };
    return { root, appleDir, env, derived: join(root, "dd") };
  };
  const clone = (args: string[]) => args[args.indexOf("-clonedSourcePackagesDirPath") + 1];

  test("builds share the compilation cache, and the package clone only once sim-pool resolved it", () => {
    const { appleDir, env, derived } = fixture();
    const before = sharedCacheArguments(env, appleDir, derived);
    expect(before).toContain("COMPILATION_CACHE_ENABLE_CACHING=YES");
    expect(before).not.toContain("-clonedSourcePackagesDirPath");

    // sim-pool resolves one clone per Package.resolved hash; once it has, the build reuses it.
    // OPPI_XCODE_CACHE_DIR is the parent: the per-Xcode folder still separates cache generations.
    const hashDir = join(env.OPPI_XCODE_CACHE_DIR, "Xcode-9.app", "spm", createHash("sha256").update('{"pins":[]}').digest("hex").slice(0, 16));
    mkdirSync(hashDir, { recursive: true });
    markPackagesResolved(hashDir);
    const after = sharedCacheArguments(env, appleDir, derived);
    expect(clone(after)).toBe(hashDir);
    expect(after).toContain("-disableAutomaticPackageResolution");
  });

  test("a project built against a local YuwpKit keeps its package clone out of the shared cache", () => {
    const { appleDir, env, derived } = fixture();
    writeFileSync(join(appleDir, "Oppi.xcodeproj", ".yuwpkit-path"), "/k\n");
    const packages = compilationCache(env, appleDir, derived, [])?.packages;
    expect(packages?.startsWith(join(appleDir, "Oppi.xcodeproj"))).toBe(true);
    expect(packages?.startsWith(env.OPPI_XCODE_CACHE_DIR)).toBe(false);
  });

  test("a build opted out of the cache gets no arguments", () => {
    const { appleDir, env, derived } = fixture();
    expect(sharedCacheArguments({ ...env, OPPI_SIM_POOL_COMPILATION_CACHE: "0" }, appleDir, derived)).toEqual([]);
  });
});

describe("cloneProducts", () => {
  test("clones the checkout build's products into the run directory", () => {
    const root = mkdtempSync(join(tmpdir(), "clone-products-"));
    try {
      const dd = join(root, "dd");
      const products = join(dd, "Build", "Products");
      mkdirSync(join(products, "Debug-iphonesimulator"), { recursive: true });
      writeFileSync(join(products, "OppiUnitTests_iphonesimulator-arm64.xctestrun"), "plist");
      writeFileSync(join(products, "Debug-iphonesimulator", "Oppi"), "binary");
      const runDir = join(root, "runs", "one");
      const logged: string[] = [];
      const dest = cloneProducts(dd, runDir, (line) => logged.push(line));
      expect(dest).toBe(join(runDir, "Build", "Products"));
      expect(findXctestrun(dest, "OppiUnitTests")).toBe(join(dest, "OppiUnitTests_iphonesimulator-arm64.xctestrun"));
      expect(readFileSync(join(dest, "Debug-iphonesimulator", "Oppi"), "utf8")).toBe("binary");
      expect(logged).toEqual([]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("fails when the checkout has no build products", () => {
    const root = mkdtempSync(join(tmpdir(), "clone-products-"));
    try {
      expect(() => cloneProducts(join(root, "dd"), join(root, "runs", "one"))).toThrow("no build products");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("acquireHeavySlot ui-suite tokens", () => {
  const dirs: string[] = [];
  afterAll(() => {
    for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
  });

  function env(): NodeJS.ProcessEnv {
    const root = mkdtempSync(join(tmpdir(), "heavy-ui-"));
    dirs.push(root);
    // Load admission off: the machine running the tests may be busy.
    const base: NodeJS.ProcessEnv = { ...process.env, OPPI_HEAVY_DIR: join(root, "heavy"), OPPI_HEAVY_POLL: "0.1", OPPI_HEAVY_LOAD_WAIT: "0" };
    for (const name of ["OPPI_HEAVY_HELD", "OPPI_HEAVY_PARENT_PID", "LAND_QUEUE_BATCH", "OPPI_HEAVY_UI_SUITE", "OPPI_HEAVY_MAX_LOAD", "OPPI_CALLER_SESSION_ID"]) {
      delete base[name];
    }
    return base;
  }

  const session = { canceled: false, waitWhileIdle: async () => {} };

  test("a seventh concurrent test phase waits for a token and logs the wait", async () => {
    const e = env();
    const held = [];
    for (let i = 0; i < 6; i += 1) {
      const token = await acquireHeavySlot("ui-suite", e, session, () => {}, 0);
      expect(token?.lock).toBeDefined();
      held.push(token!);
    }
    let message = "";
    // The waiter is canceled after its first busy round: it got no token and said it was waiting.
    const canceling = { canceled: false, waitWhileIdle: async () => { canceling.canceled = true; } };
    expect(await acquireHeavySlot("ui-suite", e, canceling, (line) => { message = line; })).toBeUndefined();
    expect(message).toContain("all 6 machine-wide ui-suite slots busy");
    for (const token of held) token.lock!.release();
  });

  test("OPPI_HEAVY_UI_SUITE sets the number of tokens", async () => {
    const e = { ...env(), OPPI_HEAVY_UI_SUITE: "1" };
    const first = await acquireHeavySlot("ui-suite", e, session, () => {}, 0);
    await expect(acquireHeavySlot("ui-suite", e, session, () => {}, 0)).rejects.toThrow("timed out");
    first!.lock!.release();
  });

  test("a released token unblocks a waiter", async () => {
    const e = env();
    const held = [];
    for (let i = 0; i < 6; i += 1) held.push((await acquireHeavySlot("ui-suite", e, session, () => {}, 0))!);
    // Each poll round yields to the event loop and is counted, so the test waits on rounds in which
    // every token was busy rather than on the clock.
    let busyRounds = 0;
    let settled = false;
    const polling = {
      canceled: false,
      waitWhileIdle: async () => {
        busyRounds += 1;
        await new Promise((resolve) => setImmediate(resolve));
      },
    };
    const waiter = acquireHeavySlot("ui-suite", e, polling, () => {}).finally(() => { settled = true; });
    await waitUntil(() => busyRounds >= 3, "the waiter to poll three busy rounds");
    expect(settled).toBe(false);
    held[2]!.lock!.release();
    // The bound only fails the test: the waiter resolves as soon as it sees the freed token.
    const token = await Promise.race([
      waiter,
      new Promise<never>((_, reject) => setTimeout(() => reject(new Error("the waiter never got the released token")), 10_000).unref()),
    ]);
    expect(token?.lock).toBeDefined();
    token!.lock!.release();
    for (const other of held) other.lock!.release();
  });

  test("a busy machine holds a non-gate caller, which then writes heavy.sh's status and wait log", async () => {
    const e = { ...env(), OPPI_HEAVY_MAX_LOAD: "0", OPPI_HEAVY_LOAD_WAIT: "1", OPPI_CALLER_SESSION_ID: "s-test" };
    const status = join(e.OPPI_HEAVY_DIR!, "status", `ui-suite.${process.pid}.json`);
    const seen: Array<Record<string, unknown>> = [];
    let message = "";
    const watching = {
      canceled: false,
      waitWhileIdle: async () => {
        seen.push(JSON.parse(readFileSync(status, "utf8")));
        await new Promise((resolve) => setTimeout(resolve, 100));
      },
    };
    const token = await acquireHeavySlot("ui-suite", e, watching, (line) => { message ||= line; });
    expect(message).toContain("the machine is busy (1-minute load");
    expect(seen[0]).toMatchObject({ pid: process.pid, class: "ui-suite", state: "waiting", reason: "load", session: "s-test", cwd: process.cwd(), gate: false });
    expect(JSON.parse(readFileSync(status, "utf8"))).toMatchObject({ state: "holding", session: "s-test" });
    const lines = readFileSync(join(e.OPPI_HEAVY_DIR!, "waits.jsonl"), "utf8").trim().split("\n").map((line) => JSON.parse(line));
    expect(lines).toEqual([expect.objectContaining({ class: "ui-suite", pid: process.pid, session: "s-test", gate: false, reason: "load" })]);
    expect(lines[0].end - lines[0].start).toBe(lines[0].waitedSec);
    token!.lock!.release();
    expect(existsSync(status)).toBe(false);
  });

  test("a load wait as long as the deadline starts the job instead of timing out", async () => {
    const e = { ...env(), OPPI_HEAVY_MAX_LOAD: "0", OPPI_HEAVY_LOAD_WAIT: "1" };
    const pacing = { canceled: false, waitWhileIdle: async () => { await new Promise((resolve) => setTimeout(resolve, 100)); } };
    let message = "";
    const token = await acquireHeavySlot("ui-suite", e, pacing, (line) => { message = line; }, 500);
    expect(token?.lock).toBeDefined();
    expect(message).toContain("starting the ui-suite job anyway");
    token!.lock!.release();
  });

  test("a caller that skips load admission takes a free slot on a busy machine", async () => {
    const e = { ...env(), OPPI_HEAVY_MAX_LOAD: "0", OPPI_HEAVY_LOAD_WAIT: "600" };
    const token = await acquireHeavySlot("ui-suite", e, session, () => {}, 0, true);
    expect(token?.lock).toBeDefined();
    token!.lock!.release();
  });

  test("a gate caller skips load admission", async () => {
    const e = { ...env(), OPPI_HEAVY_MAX_LOAD: "0", OPPI_HEAVY_LOAD_WAIT: "600", LAND_QUEUE_BATCH: "b-test-1" };
    const token = await acquireHeavySlot("ui-suite", e, session, () => {}, 0);
    expect(token?.lock).toBeDefined();
    token!.lock!.release();
  });

  test("a caller inside a job that holds ui-suite takes no token of its own", async () => {
    const e = { ...env(), OPPI_HEAVY_HELD: ":ui-suite:" };
    const nested = await acquireHeavySlot("ui-suite", e, session, () => {}, 0);
    expect(nested?.lock).toBeUndefined();
  });
});

describe("acquireHeavySlot gate priority", () => {
  const dirs: string[] = [];
  afterAll(() => {
    for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
  });

  // Same slot files and markers heavy.sh uses, in a temp dir: no OPPI_HEAVY_* or gate env leaks in.
  function fixture(extra: Record<string, string> = {}) {
    const root = mkdtempSync(join(tmpdir(), "heavy-gate-"));
    dirs.push(root);
    const dir = join(root, "heavy");
    const env: NodeJS.ProcessEnv = { ...process.env, OPPI_HEAVY_DIR: dir, OPPI_HEAVY_POLL: "0.1", OPPI_HEAVY_LOAD_WAIT: "0" };
    for (const name of ["OPPI_HEAVY_HELD", "OPPI_HEAVY_PARENT_PID", "LAND_QUEUE_BATCH", "OPPI_HEAVY_XCODE_BUILD", "OPPI_HEAVY_SIM_FIRST_BOOT", "OPPI_HEAVY_MAX_LOAD", "OPPI_CALLER_SESSION_ID"]) {
      delete env[name];
    }
    const gateDir = join(dir, "gate-waiting");
    const marker = (pid: number) => join(gateDir, `sim-first-boot.${pid}`);
    return { dir, gateDir, marker, env: { ...env, ...extra } as NodeJS.ProcessEnv };
  }

  const session = { canceled: false, waitWhileIdle: async () => {} };

  test("a non-gate caller waits behind a gate job's marker even with a free slot", async () => {
    const { gateDir, marker, env } = fixture();
    mkdirSync(gateDir, { recursive: true });
    writeFileSync(marker(process.pid), `${process.pid}\n`);
    let message = "";
    await expect(
      acquireHeavySlot("sim-first-boot", env, session, (line) => { message = line; }, 400),
    ).rejects.toThrow("timed out");
    expect(message).toContain("a land-gate job is waiting for a machine-wide sim-first-boot slot");
    expect(existsSync(join(env.OPPI_HEAVY_DIR!, "sim-first-boot.0"))).toBe(false);
  });

  test("a stale marker from a dead gate job blocks nobody and is removed", async () => {
    const { gateDir, env } = fixture();
    mkdirSync(gateDir, { recursive: true });
    const dead = spawnSync("true").pid!;
    const stale = join(gateDir, `sim-first-boot.${dead}`);
    writeFileSync(stale, `${dead}\n`);
    const held = await acquireHeavySlot("sim-first-boot", env, session, () => {}, 2000);
    expect(held?.lock).toBeDefined();
    expect(existsSync(stale)).toBe(false);
    held!.lock!.release();
  });

  test("a gate job ignores markers, keeps racing gate jobs, and clears its own", async () => {
    const { gateDir, marker, env } = fixture({ LAND_QUEUE_BATCH: "b-test-1" });
    mkdirSync(gateDir, { recursive: true });
    const other = Bun.spawn(["sleep", "30"]);
    writeFileSync(marker(other.pid), `${other.pid}\n`);
    try {
      // Another gate job waits, and a free slot is still ours: gate jobs keep today's behaviour.
      const held = await acquireHeavySlot("sim-first-boot", env, session, () => {}, 0);
      expect(held?.lock).toBeDefined();
      expect(existsSync(marker(other.pid))).toBe(true);
      expect(existsSync(marker(process.pid))).toBe(false);
      held!.lock!.release();
    } finally {
      other.kill();
    }
  });

  test("a waiting gate job announces itself and clears the marker when it gets the slot", async () => {
    const { gateDir, marker, env } = fixture();
    const holder = await acquireHeavySlot("sim-first-boot", env, session, () => {});
    const gateEnv = { ...env, LAND_QUEUE_BATCH: "b-test-1" };
    let announcedMidWait = false;
    const watching = {
      canceled: false,
      waitWhileIdle: async () => {
        announcedMidWait ||= existsSync(marker(process.pid));
      },
    };
    await expect(acquireHeavySlot("sim-first-boot", gateEnv, watching, () => {}, 400)).rejects.toThrow("timed out");
    // The marker was there for whoever looked while the gate waited; a timed-out gate leaves none.
    expect(announcedMidWait).toBe(true);
    expect(existsSync(gateDir)).toBe(true);
    holder!.lock!.release();
    const gate = await acquireHeavySlot("sim-first-boot", gateEnv, session, () => {}, 2000);
    expect(gate?.lock).toBeDefined();
    expect(existsSync(marker(process.pid))).toBe(false);
    gate!.lock!.release();
  });
});
