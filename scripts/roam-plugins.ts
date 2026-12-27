#!/usr/bin/env bun
// The pre-push gate's roam-plugins lane: each named Pi Roam plugin's own `npm run check`, in this checkout.
//
//   bun scripts/roam-plugins.ts <plugin folder>...        from the repository's root
//   bun scripts/roam-plugins.ts --nodes <plugin folder>...   the Node version each would run on, for the hook's cache key
//
// Exit 0: every plugin passed. 1: one is red, or has tests and ran none (the rest is not started). 75 (NOT_RUN): none is red, but one could not be
// checked; its `[roam-plugins] NOT RUN: <plugin>: <why>` is what batch-gate.ts copies into the land queue's record.
//
// The checks run with the Node of the Pi Roam a plugin is built against, first in PATH: OPPI_ROAM_DEV_RELEASE, an
// unpacked release (as in oppi-roam's dev scripts), else ~/.cache/roam-<major.minor of the plugin's pin>/release.
//
// Their page tests skip themselves, uncounted, without PI_ROAM_BROWSER_TESTS and CHROMIUM_BIN: both are set to Google
// Chrome (or the CHROMIUM_BIN given). Without a browser, a plugin that is otherwise green is NOT RUN, for its page tests.
//
// OPPI_ROAM_PLUGIN_LIMIT: seconds one plugin's check may take, default 900. At the limit the run says which test files
// were still running, and it is red. Whatever a check started is ended with it: also Pi Roam's session workers and
// browsers, which lead process groups of their own. They are known by PID and start time, never by name.
import { spawn, spawnSync } from "node:child_process";
import { closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, writeSync } from "node:fs";
import { homedir } from "node:os";
import { delimiter, join } from "node:path";
import { NOT_RUN } from "./app-run";
import { oppiDir } from "./gate-report";
import { PI_ROAM, roamPlugins } from "./pre-push-plan";

const LIMIT = Number(process.env.OPPI_ROAM_PLUGIN_LIMIT ?? 15 * 60);
const INSTALL_LIMIT = 5 * 60;
/** After SIGTERM a process has this long to end by itself. */
const GRACE_MS = 5_000;
const BROWSER = process.env.CHROMIUM_BIN ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";

const root = process.cwd();
const say = (line: string) => console.log(`[roam-plugins] ${line}`);
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

class NotRun extends Error {}

type Process = { pid: number; parent: number; group: number; started: string; command: string };

/** Every process there is, or undefined when `ps` keeps failing: that says nothing about who is there. */
function processes(): Process[] | undefined {
  for (let left = 5; left > 0; left -= 1) {
    const { status, stdout } = spawnSync("ps", ["-A", "-ww", "-o", "pid=,ppid=,pgid=,stat=,lstart=,command="], { encoding: "utf8", env: { ...process.env, LC_ALL: "C" }, maxBuffer: 64 * 1024 * 1024 });
    if (status === 0) {
      return [...stdout.matchAll(/^ *(\d+) +(\d+) +(\d+) +([^\sZ]\S*) +(\w+ +\w+ +\d+ [\d:]+ \d+) +(.*)$/gm)].map(([, pid, parent, group, , started, command]) => ({
        pid: Number(pid), parent: Number(parent), group: Number(group), started: started!, command: command!,
      }));
    }
    Bun.sleepSync(100);
  }
  return undefined;
}

function signalAll(members: Process[], signal: NodeJS.Signals): void {
  for (const { pid } of members) {
    try {
      process.kill(pid, signal);
    } catch {
      // Ended meanwhile.
    }
  }
}

/**
 * A process and everything it started. Looked at often, so that a process whose parent has ended since is still known;
 * the start time tells it from a later process with the same PID.
 */
class Tree {
  private readonly seen = new Map<number, string>();
  private last: Process[];

  /** `top`: a child of this process that has just started. */
  constructor(private readonly top: number) {
    this.last = [{ pid: top, parent: process.pid, group: 0, started: "", command: "npm" }];
    this.look();
  }

  /** The members there now; when that cannot be told, the last ones known. */
  look(): Process[] {
    const all = processes();
    if (!all) return this.last;
    // Until a look succeeded, the top process is known by being this one's child.
    const known = (each: Process) => (this.seen.size === 0 ? each.pid === this.top && each.parent === process.pid : this.seen.get(each.pid) === each.started);
    const members = new Map(all.filter(known).map((each) => [each.pid, each]));
    for (let before = -1; before !== members.size;) {
      before = members.size;
      // A group a member leads is its own; the group they all began in is the gate's.
      for (const each of all) if (members.has(each.parent) || members.has(each.group)) members.set(each.pid, each);
    }
    for (const each of members.values()) this.seen.set(each.pid, each.started);
    return (this.last = [...members.values()]);
  }

  /**
   * Stops every member where it is, until a look finds no new one: a process started after a look, whose parent then
   * ends, would be lost, and a stopped process starts none.
   */
  private freeze(): Process[] {
    const frozen = new Set<number>();
    for (;;) {
      const members = this.look();
      const fresh = members.filter((each) => !frozen.has(each.pid));
      if (fresh.length === 0) return members;
      signalAll(fresh, "SIGSTOP");
      for (const each of fresh) frozen.add(each.pid);
    }
  }

  async end(): Promise<void> {
    for (const signal of ["SIGTERM", "SIGKILL"] as const) {
      const members = this.freeze();
      signalAll(members, signal);
      signalAll(members, "SIGCONT");
      for (const until = Date.now() + GRACE_MS; Date.now() < until; await sleep(200)) if (this.look().length === 0) return;
    }
    say(`still there after SIGKILL: ${this.last.map((each) => each.pid).join(", ")}`);
  }
}

let running: Tree | undefined;
/** Set by SIGTERM and SIGINT: nothing new starts, and what was going on never comes to a verdict. */
let stopping = false;
const never = new Promise<never>(() => {});

type Ended = { code: number; late?: Process[] };

/** Runs `npm <args>` in `cwd` to its end or for `limit` seconds, its output into `log`. Nothing it started is left. */
async function npm(args: string[], cwd: string, path: string, limit: number, log: string): Promise<Ended> {
  if (stopping) return never;
  const out = openSync(log, "a");
  const child = spawn("npm", args, { cwd, env: { ...process.env, PATH: path, ...(existsSync(BROWSER) ? { PI_ROAM_BROWSER_TESTS: "1", CHROMIUM_BIN: BROWSER } : {}) }, stdio: ["ignore", out, out] });
  const ended = new Promise<number>((resolve) => {
    child.on("error", (error) => {
      writeSync(out, `${error.message}\n`);
      resolve(127);
    });
    child.on("exit", (code) => resolve(code ?? 128));
  });
  if (child.pid === undefined) return { code: await ended };
  const tree = (running = new Tree(child.pid));
  const watch = setInterval(() => tree.look(), 1000);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const code = await Promise.race([ended, new Promise<"late">((resolve) => (timer = setTimeout(resolve, limit * 1000, "late")))]);
  clearTimeout(timer);
  clearInterval(watch);
  const late = code === "late" ? tree.look() : undefined;
  if (late) writeSync(out, `\nStill running after ${limit} s:\n${late.map((each) => `${each.pid} ${each.parent} ${each.group} ${each.started} ${each.command}`).join("\n")}\n`);
  await tree.end();
  if (stopping) return never;
  running = undefined;
  closeSync(out);
  return code === "late" ? { code: 1, late: late! } : { code };
}

/** The folder of the Node of the Pi Roam `folder` is built against. */
function nodeFor(folder: string): string {
  const pin: string = JSON.parse(readFileSync(join(folder, "package.json"), "utf8")).devDependencies?.[PI_ROAM] ?? "";
  const release = process.env.OPPI_ROAM_DEV_RELEASE ?? join(homedir(), ".cache", `roam-${/\d+\.\d+/.exec(pin)?.[0]}`, "release");
  const bin = join(release, "node", "bin");
  if (!existsSync(join(bin, "node"))) throw new NotRun(`Pi Roam ${pin}'s own Node is not in ${bin}; OPPI_ROAM_DEV_RELEASE names an unpacked release`);
  return bin;
}

/** The last lines of `text`, or, when Node's test runner summed up its failures, that part. */
function why(text: string): string {
  const failures = text.lastIndexOf("✖ failing tests:");
  return (failures < 0 ? text.trimEnd().split("\n").slice(-40) : text.slice(failures).split("\n").slice(0, 80)).join("\n");
}

/** Whether `plugin` passed. */
async function check(plugin: string, known: string[], log: string): Promise<boolean> {
  const folder = join(root, "pi-extensions", plugin);
  const path = `${nodeFor(folder)}${delimiter}${process.env.PATH}`;
  // As dev-roam.ts installs Pi Roam. No lock file: none is tracked, and a gate must leave the checkout clean.
  const args = ["install", "--ignore-scripts", "--no-package-lock", "--no-audit", "--no-fund"];
  // The plugins beside it too: its tests may import one, and the type check reads that one's own imports. Without
  // their packages the check itself says what it misses.
  for (const each of [plugin, ...known.filter((other) => other !== plugin)]) {
    const at = join(root, "pi-extensions", each);
    let install = await npm([...args, "--prefer-offline"], at, path, INSTALL_LIMIT, log);
    // What the cache knows of a package may be older than the version asked for.
    if (install.code !== 0 && !install.late) install = await npm([...args, "--prefer-online"], at, path, INSTALL_LIMIT, log);
    if (each !== plugin) continue;
    if (install.late) throw new NotRun(`npm install took more than ${INSTALL_LIMIT} s; log: ${log}`);
    if (install.code !== 0) throw new NotRun(`npm install failed (exit ${install.code}): ${/^npm error (?!code )(.+)$/m.exec(readFileSync(log, "utf8"))?.[1] ?? "no reason given"}; log: ${log}`);
  }
  // Tests that put another plugin beside theirs skip themselves when it isn't built.
  for (const other of known.filter((each) => each !== plugin)) {
    const built = await npm(["run", "build", "--if-present"], join(root, "pi-extensions", other), path, LIMIT, log);
    if (built.code === 0) continue;
    say(`${plugin}: FAILED: ${other} beside it does not build (exit ${built.code}); full log: ${log}`);
    console.log(why(readFileSync(log, "utf8")));
    return false;
  }
  say(`${plugin}: npm run check, at most ${LIMIT} s; log: ${log}`);
  const started = Date.now();
  const run = await npm(["run", "check"], folder, path, LIMIT, log);
  const seconds = Math.round((Date.now() - started) / 1000);
  const text = readFileSync(log, "utf8");
  if (run.code === 0) {
    const counts = [...text.matchAll(/^ℹ (tests|pass|fail|skipped) (\d+)$/gm)].slice(-4).map(([, name, count]) => `${name} ${count}`);
    // The example has no tests of its own, one of oppi-roam runs it. Whoever has a `test` script must have run some.
    if (JSON.parse(readFileSync(join(folder, "package.json"), "utf8")).scripts?.test === undefined && !existsSync(join(folder, "test"))) {
      say(`${plugin}: passed in ${seconds} s (it has no tests of its own)`);
      return true;
    }
    if (!Number([...text.matchAll(/^ℹ tests (\d+)$/gm)].at(-1)?.[1] ?? 0)) {
      say(`${plugin}: FAILED: no test ran in ${seconds} s; full log: ${log}`);
      return false;
    }
    say(`${plugin}: passed in ${seconds} s (${counts.join(", ")})`);
    if (!existsSync(BROWSER)) throw new NotRun(`page tests NOT RUN: no browser at ${BROWSER}`);
    return true;
  }
  // `(fail) <name>` is a line gate-report.ts reads as a failed test.
  if (run.late) {
    const files = [...new Set(run.late.flatMap((each) => /(?:^|[\s/])(test\/[^\s*]+\.test\.\w+)(?=\s|$)/.exec(each.command)?.[1] ?? []))].sort();
    say(`${plugin}: FAILED: not over after ${LIMIT} s; ${files.length > 0 ? `test files still running: ${files.join(", ")}` : "no test file was running"}`);
    for (const file of files) console.log(`(fail) ${plugin} > ${file}`);
    console.log(text.slice(0, text.lastIndexOf("\nStill running after ")).trimEnd().split("\n").slice(-10).join("\n"));
  } else {
    say(`${plugin}: FAILED (exit ${run.code}) in ${seconds} s`);
    const reason = why(text);
    for (const [, name] of reason.matchAll(/^✖ (.+) \([\d.]+ms\)$/gm)) console.log(`(fail) ${plugin} > ${name}`);
    console.log(reason);
  }
  say(`${plugin}: full log: ${log}`);
  return false;
}

/** The version of each plugin's Node, or `none`. */
function nodes(plugins: string[]): string {
  return plugins.map((plugin) => {
    try {
      return spawnSync(join(nodeFor(join(root, "pi-extensions", plugin)), "node"), ["--version"], { encoding: "utf8" }).stdout.trim();
    } catch (error) {
      if (error instanceof NotRun) return "none";
      throw error;
    }
  }).join(" ");
}

async function main(argv: string[]): Promise<number> {
  const asked = argv[0] === "--nodes";
  const plugins = asked ? argv.slice(1) : argv;
  const known = roamPlugins(root);
  const unknown = plugins.filter((plugin) => !known.includes(plugin));
  if (plugins.length === 0 || unknown.length > 0) {
    console.error(`usage: roam-plugins.ts <plugin>... (${known.join(", ")})${unknown.length > 0 ? `; not one: ${unknown.join(", ")}` : ""}`);
    return 2;
  }
  if (asked) {
    console.log(nodes(plugins));
    return 0;
  }
  const logs = join(oppiDir(root), "pre-push-logs");
  mkdirSync(logs, { recursive: true });
  const dir = mkdtempSync(join(logs, "roam-plugins-"));
  let code = 0;
  for (const [index, plugin] of plugins.entries()) {
    try {
      if (await check(plugin, known, join(dir, `${plugin}.log`))) continue;
      if (index + 1 < plugins.length) say(`not started: ${plugins.slice(index + 1).join(", ")}`);
      return 1;
    } catch (error) {
      if (!(error instanceof NotRun)) throw error;
      say(`NOT RUN: ${plugin}: ${error.message}`);
      code = NOT_RUN;
    }
  }
  // A green run has nothing to explain.
  if (code === 0) rmSync(dir, { recursive: true });
  return code;
}

if (import.meta.main) {
  for (const signal of ["SIGTERM", "SIGINT"] as const) {
    process.on(signal, async () => {
      if (stopping) return;
      stopping = true;
      await running?.end();
      process.exit(143);
    });
  }
  process.exitCode = await main(process.argv.slice(2));
}
