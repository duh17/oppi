// roam-plugins.ts with stand-in plugins: npm, Node's test runner and the process trees are real, Pi Roam is not there.
import { afterEach, expect, setDefaultTimeout, test } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

// npm starts twice in each run, and one run waits for its time limit.
setDefaultTimeout(90_000);

const RUNNER = join(import.meta.dir, "roam-plugins.ts");
const temps: string[] = [];
const strays: number[] = [];
afterEach(() => {
  for (const pid of strays.splice(0)) if (alive(pid)) process.kill(pid, "SIGKILL");
  for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

/** The npm processes in a folder of `root`. */
function leftIn(root: string): number[] {
  const all = spawnSync("pgrep", ["-f", "npm install"], { encoding: "utf8" }).stdout.split("\n").filter(Boolean);
  const left = all.filter((pid) => spawnSync("lsof", ["-a", "-p", pid, "-d", "cwd", "-Fn"], { encoding: "utf8" }).stdout.includes(root)).map(Number);
  strays.push(...left);
  return left;
}

const IDLE = "setInterval(() => {}, 1000)";
/** Starts `node -e <code>` in a process group of its own and writes its PID down. */
const APART = `const apart = (code) => { const child = require("node:child_process").spawn(process.execPath, ["-e", code], { detached: true, stdio: "ignore" }); child.unref(); require("node:fs").appendFileSync(process.env.PIDS, child.pid + "\\n"); };`;

/** A test file with one test that passes, and the check that runs it and leaves `ran` behind. */
const PASSES = { "test/a.test.mjs": `import { test } from "node:test"; test("grows", () => {});` };
const CHECK = "touch ran && node --test \"test/*.test.mjs\"";

/** A checkout with one folder in pi-extensions/ for each of `plugins`: its package.json's fields and its files. */
function fixture(plugins: Record<string, { manifest: object; files?: Record<string, string> }>) {
  const root = realpathSync.native(mkdtempSync(join(tmpdir(), "roam-plugins-")));
  temps.push(root);
  spawnSync("git", ["init", "--quiet", root]);
  for (const [name, { manifest, files = {} }] of Object.entries(plugins)) {
    const folder = join(root, "pi-extensions", name);
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, "plugin.json"), "{}");
    // An optional peer: npm installs nothing for it.
    writeFileSync(join(folder, "package.json"), JSON.stringify({ name, peerDependencies: { "@earendil-works/pi-roam": "*" }, peerDependenciesMeta: { "@earendil-works/pi-roam": { optional: true } }, ...manifest }));
    for (const [file, text] of Object.entries(files)) {
      mkdirSync(dirname(join(folder, file)), { recursive: true });
      writeFileSync(join(folder, file), text);
    }
  }
  const release = join(root, "release");
  mkdirSync(join(release, "node", "bin"), { recursive: true });
  symlinkSync(Bun.which("node")!, join(release, "node", "bin", "node"));
  const pids = join(root, "pids");
  const env = { ...process.env, OPPI_ROAM_DEV_RELEASE: release, CHROMIUM_BIN: process.execPath, PIDS: pids };
  return {
    root,
    release,
    env,
    pids: () => {
      const all = existsSync(pids) ? readFileSync(pids, "utf8").trim().split("\n").map(Number) : [];
      strays.push(...all);
      return all;
    },
    run: (names: string[], more: Record<string, string> = {}) => {
      const run = spawnSync("bun", [RUNNER, ...names], { cwd: root, encoding: "utf8", env: { ...env, ...more } });
      return { code: run.status, out: run.stdout + run.stderr };
    },
  };
}

test("passes on Pi Roam's own Node, beside built plugins, and ends what a check left running", () => {
  const fx = fixture({
    garden: {
      manifest: { scripts: { check: "command -v node > node-used && echo $PI_ROAM_BROWSER_TESTS $CHROMIUM_BIN > browser && test -e ../orchard/built && node leaves.cjs && node --test \"test/*.test.mjs\"" } },
      files: { "leaves.cjs": `${APART} apart(${JSON.stringify(IDLE)}); setTimeout(() => {}, 2500);`, ...PASSES },
    },
    orchard: { manifest: { scripts: { build: "touch built" } } },
  });
  const run = fx.run(["garden"]);
  expect(run.out).toMatch(/^\[roam-plugins\] garden: passed in \d+ s \(tests 1, pass 1, fail 0, skipped 0\)$/m);
  expect(run.code).toBe(0);
  expect(readFileSync(join(fx.root, "pi-extensions/garden/node-used"), "utf8").trim()).toBe(join(fx.release, "node/bin/node"));
  expect(readFileSync(join(fx.root, "pi-extensions/garden/browser"), "utf8").trim()).toBe(`1 ${process.execPath}`);
  expect(existsSync(join(fx.root, "pi-extensions/garden/package-lock.json"))).toBe(false);
  expect(fx.pids().map(alive)).toEqual([false]);
});

test("a failing test is red, named, and starts no further plugin", () => {
  const fx = fixture({
    garden: { manifest: { scripts: { check: "node --test \"test/*.test.mjs\"" } }, files: { "test/a.test.mjs": `import { test } from "node:test"; test("grows", () => { throw new Error("too dry"); });` } },
    orchard: { manifest: { scripts: { check: CHECK } }, files: PASSES },
  });
  const run = fx.run(["garden", "orchard"]);
  expect(run.code).toBe(1);
  expect(run.out).toContain("[roam-plugins] garden: FAILED (exit 1)");
  expect(run.out).toContain("(fail) garden > grows\n");
  expect(run.out).toContain("too dry");
  expect(run.out).toContain("[roam-plugins] not started: orchard");
  expect(existsSync(join(fx.root, "pi-extensions/orchard/ran"))).toBe(false);
});

test("without Pi Roam's Node, its packages or a browser a plugin is not run; the others are, and one of them red wins", () => {
  const fx = fixture({
    garden: { manifest: { dependencies: { soil: "nowhere:1" }, scripts: { check: CHECK } }, files: PASSES },
    orchard: { manifest: { scripts: { check: CHECK } }, files: PASSES },
    shed: { manifest: { scripts: { check: "exit 3" } } },
  });
  const uninstalled = fx.run(["garden", "orchard"]);
  expect(uninstalled.code).toBe(75);
  expect(uninstalled.out).toMatch(/^\[roam-plugins\] NOT RUN: garden: npm install failed \(exit 1\): .*nowhere:/m);
  expect(uninstalled.out).toContain("[roam-plugins] orchard: passed");
  expect(existsSync(join(fx.root, "pi-extensions/garden/ran"))).toBe(false);

  expect(fx.run(["garden", "shed"]).code).toBe(1);

  const noNode = fx.run(["orchard"], { OPPI_ROAM_DEV_RELEASE: join(fx.root, "none") });
  expect(noNode.code).toBe(75);
  expect(noNode.out).toContain("[roam-plugins] NOT RUN: orchard: Pi Roam");

  const noBrowser = fx.run(["orchard"], { CHROMIUM_BIN: join(fx.root, "none") });
  expect(noBrowser.code).toBe(75);
  expect(noBrowser.out).toContain("[roam-plugins] NOT RUN: orchard: page tests NOT RUN: no browser at");
});

test("a check that has tests and ran none is red", () => {
  const fx = fixture({
    garden: { manifest: { scripts: { check: "node --test \"test/*.test.mjs\"" } }, files: { "test/README": "" } },
    orchard: { manifest: { scripts: { check: "true", test: "node --test" } } },
    meadow: { manifest: { scripts: { check: "true" } } },
  });
  const without = fx.run(["meadow"]);
  expect(without.out).toContain("[roam-plugins] meadow: passed");
  expect(without.out).toContain("no tests of its own");
  expect(without.code).toBe(0);
  for (const plugin of ["garden", "orchard"]) {
    const run = fx.run([plugin]);
    expect(run.out).toContain(`[roam-plugins] ${plugin}: FAILED: no test ran`);
    expect(run.code).toBe(1);
  }
});

test("stopped while it installs, it starts no further plugin", async () => {
  const asked: string[] = [];
  let first = () => {};
  const installing = new Promise<void>((resolve) => (first = resolve));
  // A registry that never answers.
  const server = Bun.serve({ port: 0, hostname: "127.0.0.1", idleTimeout: 0, fetch: (request) => {
    asked.push(new URL(request.url).pathname);
    first();
    return new Promise<Response>(() => {});
  } });
  try {
    const waits = (name: string) => ({ manifest: { dependencies: { soil: `http://127.0.0.1:${server.port}/${name}.tgz` }, scripts: { check: CHECK } }, files: PASSES });
    const fx = fixture({ garden: waits("garden"), orchard: waits("orchard") });
    const runner = spawn("bun", [RUNNER, "garden", "orchard"], { cwd: fx.root, env: fx.env, stdio: "ignore" });
    strays.push(runner.pid!);
    const ended = new Promise((resolve) => runner.on("exit", resolve));
    await installing;
    runner.kill("SIGTERM");
    expect(await ended).toBe(143);
    // An install left behind would ask by now.
    await Bun.sleep(3000);
    expect([...new Set(asked)]).toEqual(["/garden.tgz"]);
    expect(leftIn(fx.root)).toEqual([]);
  } finally {
    await server.stop(true);
  }
});

test("a process that keeps starting others leaves none behind at the limit", () => {
  // Each start is an own process group, so only its parent ties it to the check.
  const nap = `${600 + process.pid}.5`;
  const fx = fixture({
    garden: {
      manifest: { scripts: { check: "node --test \"test/*.test.cjs\"" } },
      files: { "test/starts.test.cjs": `const { spawn } = require("node:child_process"); require("node:test").test("starts", () => new Promise(() => setInterval(() => spawn("/bin/sleep", ["${nap}"], { detached: true, stdio: "ignore" }).unref(), 10)));` },
    },
  });
  const run = fx.run(["garden"], { OPPI_ROAM_PLUGIN_LIMIT: "3" });
  const left = spawnSync("pgrep", ["-f", `^/bin/sleep ${nap}$`], { encoding: "utf8" }).stdout.split("\n").filter(Boolean).map(Number);
  strays.push(...left);
  expect(run.out).toContain("test files still running: test/starts.test.cjs\n");
  expect(left).toEqual([]);
});

test("at its limit a check is red, names the test files still running, and all it started is ended, nothing else", () => {
  // One in a group of its own, and one whose parent has ended by then.
  const orphan = `${APART} apart(${JSON.stringify(IDLE)}); setTimeout(() => process.exit(), 3000);`;
  const fx = fixture({
    garden: {
      manifest: { scripts: { check: "node --test \"test/*.test.*\"" } },
      files: {
        "test/ends.test.mjs": `import { test } from "node:test"; test("ends", () => {});`,
        "test/hangs.test.cjs": `${APART} apart(${JSON.stringify(IDLE)}); apart(${JSON.stringify(orphan)}); require("node:test").test("waits", () => new Promise(() => ${IDLE}));`,
      },
    },
  });
  const bystander = spawn(join(fx.release, "node", "bin", "node"), ["-e", IDLE], { detached: true, stdio: "ignore" });
  strays.push(bystander.pid!);
  // Every other look at the processes fails: that is no word that there are none.
  const bin = join(fx.root, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "ps"), `#!/bin/bash\nif [[ -e "${bin}/fail" ]]; then rm "${bin}/fail"; exit 1; fi\ntouch "${bin}/fail"\nexec /bin/ps "$@"\n`, { mode: 0o755 });
  const run = fx.run(["garden"], { OPPI_ROAM_PLUGIN_LIMIT: "12", PATH: `${bin}:${process.env.PATH}` });
  expect(run.code).toBe(1);
  expect(run.out).toContain("[roam-plugins] garden: FAILED: not over after 12 s; test files still running: test/hangs.test.cjs\n");
  expect(fx.pids().map(alive)).toEqual([false, false, false]);
  expect(alive(bystander.pid!)).toBe(true);
});
