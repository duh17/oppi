#!/usr/bin/env bun
// App tests that never wait for a simulator to become usable: they run here when this Mac's simulators work, else on
// a second Mac, and end as NOT RUN, never as passed, when neither works in time.
//
//   bun scripts/app-run.ts lane -- <command>...   a gate lane: the command, from clients/apple, at HEAD
//   bun scripts/app-run.ts full [<commit>]        the whole OppiTests suite for a commit, into the ledger
//   bun scripts/app-run.ts green <commit>         exit 0 when a green full run of exactly that tree is recorded
//   bun scripts/app-run.ts status [--json [<commit>]]  the last full run, and the last green one
//
// `lane` and `full` exit with the runner's code (0 green, else red), or NOT_RUN (75) after `[app-run] NOT RUN: <why>`.
//
// Where: OPPI_APP_RUN=here|there forces one. Else here, when the screen is unlocked and simctl answers: macOS closes
// protected files while the screen is locked, and simulators then hang at boot. A lane here runs in the gate's own
// checkout, on the build it just made. Everything else goes through scripts/app-run-job.sh: the commit is pushed to a
// folder of its own, on the second Mac or here, and only that tree is tested. `full` prefers the second Mac.
//
// The second Mac is named outside the repository, in ~/.config/oppi/app-run.json (OPPI_APP_RUN_CONFIG overrides it):
//   { "host": "<ssh host>", "folder": "<below its home>", "lock": "<file below its home>", "setup": "<bash, run first>" }
// Without the file there is no second Mac.
//
// Ledger: `<git common dir>/oppi/app-runs.jsonl`, one row per full run that finished; logs in `app-runs/` beside it.
import { spawn, spawnSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { NO_SIMULATOR as NOT_RUN, TESTS_STARTED } from "../clients/apple/scripts/unit-shards";
import { headOf, oppiDir, recordRedLane, redInRun, redLaneLine } from "./gate-report";

export { NOT_RUN };
/** How long a gate lane runs at most, in seconds: building and testing, from the moment it has the machine. */
export const laneLimit = (fallback = 15 * 60) => seconds("OPPI_APP_RUN_LIMIT", fallback);
/**
 * How long a gate lane at most waits for its turn in a job of its own, sending the commit included: the lanes of one
 * landing take turns, so the last one waits for the runs of the others.
 */
const LANE_WAIT = 30 * 60;
/** The same two for a full run. */
const FULL_WAIT = 60 * 60;
const FULL_LIMIT = 40 * 60;
/** What a job gets beyond its wait to say itself that its turn did not come. */
const WAIT_GRACE = 60;
const FLOOR_GB = 20;
/** A full run that executed fewer tests than this share of the last green one lost some on the way. */
const LEAST_SHARE = 0.9;
const KEPT_LOGS = 10;

type Config = { host: string; folder: string; lock: string; setup?: string };
type Place = "here" | "there";
export type AppRunRow = { at: string; commit: string; tree: string; verdict: "green" | "red"; place: string; ran: number; failed: string[]; reason?: string; log: string };

const seconds = (name: string, fallback: number) => Number(process.env[name] ?? fallback);
const say = (line: string) => console.log(`[app-run] ${line}`);
const placeName = (place: Place) => (place === "here" ? "this Mac" : "the second Mac");

/** Ends as NOT_RUN with `why` as the lane's reason. */
class NotRun extends Error {}

function git(cwd: string, args: string[], options: { env?: NodeJS.ProcessEnv; timeout?: number } = {}): string {
  const run = spawnSync("git", ["-C", cwd, ...args], { encoding: "utf8", ...options });
  if (run.status !== 0) throw new Error(`git ${args[0]} failed: ${(run.stderr || run.error?.message || "").trim().split("\n").at(-1)}`);
  return run.stdout.trim();
}

function config(): Config | undefined {
  const path = process.env.OPPI_APP_RUN_CONFIG ?? join(homedir(), ".config", "oppi", "app-run.json");
  if (!existsSync(path)) return undefined;
  const value = JSON.parse(readFileSync(path, "utf8")) as Config;
  if (!value.host || !value.folder || !value.lock) throw new Error(`${path} needs host, folder and lock`);
  return value;
}

/** Why this Mac's simulators cannot run tests now, or undefined. */
export function noSimulatorsHere(env: NodeJS.ProcessEnv = process.env): string | undefined {
  if (env.OPPI_APP_RUN === "here") return undefined;
  if (env.OPPI_APP_RUN === "there") return "OPPI_APP_RUN=there";
  if (/IOConsoleLocked<\/key>\s*<true\/>/.test(spawnSync("ioreg", ["-n", "Root", "-d1", "-a"], { encoding: "utf8" }).stdout)) return "the screen is locked";
  if (spawnSync("xcrun", ["simctl", "list", "devices", "-j"], { stdio: "ignore", timeout: 10_000, killSignal: "SIGKILL" }).status !== 0) return "simctl does not answer";
  return undefined;
}

/** `red`: why the run is red, whatever ended it (redInRun). `notRun`: the job's word for why it could not run or finish. */
export type Ran = { code: number; output: string; files: Map<string, string>; red: string[]; notRun?: string };

/** The line of a failed run's output that most likely says why. */
function lastWord(output: string): string {
  const lines = output.split("\n").map((line) => line.trim()).filter(Boolean);
  return (lines.findLast((line) => /error|fail|not found|cannot|unable/i.test(line)) ?? lines.at(-1) ?? "no output").slice(0, 240);
}

/** Why a lane stopped at its run limit counts as not run: whether tests had started tells a possible hang from a missing simulator. */
export function limitReason(limit: number, output: string): string {
  if (!output.includes(TESTS_STARTED)) return `reached the run limit of ${limit}s before any test started`;
  const passed = [...output.matchAll(/^\[(?:unit|ui)-shards\] shard \d+\/\d+: PASS .*?\btests=(\d+)/gm)];
  return `reached the run limit of ${limit}s while testing, so perhaps a test hangs: ${passed.length} shards had passed with ${passed.reduce((sum, match) => sum + Number(match[1]), 0)} tests`;
}

function processTree(pid: number): number[] {
  const children = spawnSync("pgrep", ["-P", String(pid)], { encoding: "utf8" }).stdout.split("\n").filter(Boolean).map(Number);
  return [...children.flatMap(processTree), pid];
}

function signalAll(pids: number[], signal: NodeJS.Signals): void {
  for (const pid of pids) {
    try {
      process.kill(pid, signal);
    } catch {
      // Already gone.
    }
  }
}

/**
 * Runs `command` to its end or to `limit` seconds, its output passed on line by line. `job.script` is written to its
 * stdin, which stays open: a job stops when it closes, so killing this process ends the job on the second Mac too.
 * A job's `limit` counts from its turn, for which it waits at most `job.wait` seconds.
 */
async function pump(command: string[], options: { cwd: string; limit: number; job?: { script: string; wait: number } }): Promise<Ran> {
  const { job } = options;
  const child = spawn(command[0]!, command.slice(1), { cwd: options.cwd, stdio: [job ? "pipe" : "ignore", "pipe", "pipe"] });
  let output = "";
  const files = new Map<string, string>();
  let notRun: string | undefined;
  let late: string | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let kill: ReturnType<typeof setTimeout> | undefined;
  const stopAfter = (limit: number, reason: () => string) => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      late = reason();
      const pids = job ? [child.pid!] : processTree(child.pid!);
      if (job) child.stdin!.end();
      else signalAll(pids, "SIGTERM");
      kill = setTimeout(() => signalAll(pids, "SIGKILL"), 45_000);
    }, limit * 1000);
  };
  const started = Date.now();
  const runs = () => stopAfter(options.limit, () => limitReason(options.limit, output));
  if (job) stopAfter(job.wait + WAIT_GRACE, () => `its turn did not come within the wait limit of ${job.wait}s`);
  else runs();
  child.stdin?.on("error", () => {});
  child.stdin?.write(job?.script ?? "");
  const lines = (stream: NodeJS.ReadableStream) => {
    let rest = "";
    const take = (line: string) => {
      const file = /^app-run-file (\w+) (\S+)$/.exec(line);
      if (file) {
        files.set(file[1]!, Buffer.from(file[2]!, "base64").toString("utf8"));
        return;
      }
      if (line === "app-run-turn") {
        if (late === undefined) runs();
        say(`its turn came after ${Math.round((Date.now() - started) / 1000)}s`);
        return;
      }
      if (line.startsWith("app-run-not-run ")) {
        notRun = line.slice("app-run-not-run ".length);
        return;
      }
      output += `${line}\n`;
      process.stdout.write(`${line}\n`);
    };
    stream.setEncoding("utf8");
    stream.on("data", (chunk: string) => {
      const parts = (rest + chunk).split("\n");
      rest = parts.pop()!;
      parts.forEach(take);
    });
    stream.on("end", () => rest && take(rest));
  };
  lines(child.stdout!);
  lines(child.stderr!);
  const code = await new Promise<number>((resolve) => {
    child.on("error", (error) => {
      output += `${error.message}\n`;
      resolve(127);
    });
    child.on("close", (status, signal) => resolve(status ?? (signal ? 128 : 1)));
  });
  clearTimeout(timer);
  clearTimeout(kill);
  const red = code === 0 && late === undefined ? [] : redInRun(output);
  if (late !== undefined && red.length === 0) throw new NotRun(late);
  // Red wins over whatever ended the run: the limit, a full disk, a lost simulator or connection.
  return { code: red.length > 0 ? 1 : code, output, files, red, ...(notRun === undefined ? {} : { notRun }) };
}

const quote = (value: string | number) => `'${String(value).replaceAll("'", "'\\''")}'`;
const SSH = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4"];

/**
 * Tests `commit` through app-run-job.sh, in a checkout of its own. `wait`: seconds until its turn, sending included;
 * `run`: seconds from then on.
 */
async function runJob(cwd: string, place: Place, commit: string, command: string, { wait, run }: { wait: number; run: number }): Promise<Ran> {
  const deadline = Date.now() + wait * 1000;
  const second = place === "there" ? config()! : undefined;
  const target = second ?? { folder: join(homedir(), ".cache", "oppi-app-run"), lock: join(homedir(), ".cache", "oppi-app-run.lock"), setup: "" };
  const shell = second ? [...SSH, second.host, "bash", "-s"] : ["bash", "-s"];
  const left = () => Math.max(1, Math.floor((deadline - Date.now()) / 1000));
  const repo = `${target.folder}/repo`;
  // Under a lock: lanes start together, and two git inits in one folder refuse each other.
  const made = spawnSync(shell[0]!, shell.slice(1), { input: `cd && mkdir -p ${quote(repo)} && lockf -k ${quote(`${repo}.init`)} git init --quiet ${quote(repo)}\n`, encoding: "utf8", timeout: Math.min(left(), 60) * 1000 });
  if (made.status !== 0) throw new NotRun(`${placeName(place)} is not reachable: ${(made.stderr || made.error?.message || `exit ${made.status}`).trim().split("\n").at(-1)}`);
  // A ref for each run: parallel lanes would refuse each other's push to a shared one. The job deletes it.
  const ref = `refs/app-run/${commit.slice(0, 12)}-${process.pid}-${Date.now()}`;
  try {
    // No hook of this checkout belongs to a push into the job's own folder.
    const send = () =>
      git(cwd, ["-c", "core.hooksPath=/dev/null", "push", "--quiet", second ? `${second.host}:${repo}` : repo, `${commit}:${ref}`], { env: { ...process.env, GIT_SSH_COMMAND: SSH.join(" ") }, timeout: left() * 1000 });
    try {
      send();
    } catch {
      // Lanes that start together send the same objects, and Git may refuse one of them.
      await new Promise((resolve) => setTimeout(resolve, 3_000));
      send();
    }
  } catch (error) {
    throw new NotRun(`could not send the commit to ${placeName(place)}: ${(error as Error).message}`);
  }
  const flakes = join(oppiDir(cwd), "test-flakes.jsonl");
  const turn = left();
  const variables = {
    FOLDER: target.folder, LOCK: target.lock, SHA: commit, REF: ref, TREE: git(cwd, ["rev-parse", `${commit}^{tree}`]), COMMAND: command,
    WAIT: turn, RUN: run, FLOOR_GB: seconds("OPPI_APP_RUN_FLOOR_GB", FLOOR_GB), OWN_SLOTS: second ? 1 : 0,
    FLAKES: existsSync(flakes) ? readFileSync(flakes).toString("base64") : "",
  };
  const script = [target.setup ?? "", ...Object.entries(variables).map(([name, value]) => `${name}=${quote(value)}`), readFileSync(join(import.meta.dir, "app-run-job.sh"), "utf8")].join("\n");
  const ran = await pump(shell, { cwd, limit: run, job: { script, wait: turn } });
  if (ran.files.has("flakes")) appendFileSync(flakes, ran.files.get("flakes")!);
  if (ran.notRun !== undefined && ran.red.length > 0) say(`red, and the run ended early: ${ran.notRun}`);
  if (ran.code !== 0 && ran.red.length === 0) {
    if (ran.notRun !== undefined) throw new NotRun(ran.notRun);
    if (ran.code === 255) throw new NotRun(`the connection to ${placeName(place)} broke`);
    if (ran.code > 128) throw new NotRun(`the job on ${placeName(place)} was stopped (exit ${ran.code})`);
    // The gate compiled this app: a build or a tool that fails there says something about that Mac, not about the change.
    if (ran.code !== NOT_RUN && !ran.output.includes(TESTS_STARTED)) {
      throw new NotRun(`failed on ${placeName(place)} before any test started (exit ${ran.code}): ${lastWord(ran.output)}`);
    }
  }
  return ran;
}

async function lane(command: string[]): Promise<number> {
  const cwd = process.cwd();
  const why = noSimulatorsHere();
  const place: Place = why === undefined ? "here" : "there";
  if (place === "there" && !config()) throw new NotRun(`${why}, and no second Mac is configured`);
  say(`runs on ${placeName(place)}${why ? `: ${why}` : ""}`);
  const started = Date.now();
  let ran: Ran;
  if (place === "here") {
    ran = await pump(command, { cwd, limit: laneLimit() });
    // The screen may have locked meanwhile.
    const lost = ran.code !== 0 && ran.code !== NOT_RUN && ran.red.length === 0 ? noSimulatorsHere() : undefined;
    if (lost) throw new NotRun(`${lost} by the end of a run without a red test (exit ${ran.code}: ${lastWord(ran.output)})`);
  } else {
    ran = await runJob(cwd, place, headOf(cwd), [`OPPI_UNIT_NAMED_TESTS=${quote(process.env.OPPI_UNIT_NAMED_TESTS ?? "")}`, ...command.map(quote)].join(" "), { wait: seconds("OPPI_APP_RUN_WAIT", LANE_WAIT), run: laneLimit() });
    // The runner here records its red run in the land queue's ledger itself; one on the second Mac cannot reach it.
    if (ran.code !== 0 && ran.code !== NOT_RUN && command.includes("scripts/unit-shards.ts")) {
      const red = { lane: "unit-full", profile: "iphone", exit: ran.code, seconds: Math.round((Date.now() - started) / 1000), tests: ran.red, output: ran.output };
      say(redLaneLine(red.lane, recordRedLane(cwd, red)));
    }
  }
  if (ran.code === NOT_RUN) throw new NotRun(/^\[(?:unit|ui)-shards\] (no working simulator .+)$/m.exec(ran.output)?.[1] ?? "the runner had no simulator");
  if (ran.code === 0 && process.env.OPPI_APP_RUN_PLACE_FILE) writeFileSync(process.env.OPPI_APP_RUN_PLACE_FILE, `ran on ${placeName(place)}\n`);
  return ran.code;
}

// ── Full runs ──

const ledgerPath = (cwd: string) => join(oppiDir(cwd), "app-runs.jsonl");

export function appRuns(cwd: string): AppRunRow[] {
  const path = ledgerPath(cwd);
  return existsSync(path) ? readFileSync(path, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line) as AppRunRow) : [];
}

/** The last full run of exactly this commit's tree. */
function runOf(cwd: string, commit: string): AppRunRow | undefined {
  const tree = git(cwd, ["rev-parse", "--verify", "--quiet", `${commit}^{tree}`]);
  return appRuns(cwd).findLast((row) => row.tree === tree);
}

const describe = (row: AppRunRow) =>
  `${row.verdict}: ${row.commit.slice(0, 12)} on ${row.place} at ${row.at}, ${row.ran} tests${row.reason ? `; ${row.reason}` : ""}${row.failed.length > 0 ? `; failed: ${row.failed.join(", ")}` : ""}`;

/** Reads a full run's verdict from what the runner recorded, not from its exit code alone. */
export function judge(run: Ran, commit: string, lastGreen: number | undefined): Pick<AppRunRow, "verdict" | "ran" | "failed" | "reason"> {
  const { code } = run;
  const result = run.files.get("result");
  const record = result === undefined ? undefined : (JSON.parse(result) as { head: string; ran: number; failed: string[] });
  const ran = record?.ran ?? 0;
  const failed = record?.failed ?? run.red;
  const red = (reason: string) => ({ verdict: "red" as const, ran, failed, reason });
  if (!record) return red(failed.length > 0 ? `${failed.length} failed, and the run did not finish` : `the run left no result (exit ${code})`);
  if (record.head !== commit) return red(`the result is for ${record.head}`);
  if (code !== 0) return red(failed.length > 0 ? `${failed.length} failed` : `exit ${code}, no failed test named`);
  if (ran === 0) return red("no test ran");
  if (lastGreen !== undefined && ran < lastGreen * LEAST_SHARE) return red(`only ${ran} tests ran, ${lastGreen} in the last green run (OPPI_APP_RUN_FEWER_OK=1 accepts it)`);
  return { verdict: "green", ran, failed };
}

async function full(cwd: string, name: string): Promise<number> {
  const commit = git(cwd, ["rev-parse", "--verify", `${name}^{commit}`]);
  const known = runOf(cwd, commit);
  if (known?.verdict === "green") {
    say(describe(known));
    return 0;
  }
  const places: Place[] = config() && process.env.OPPI_APP_RUN !== "here" ? ["there"] : [];
  const why = noSimulatorsHere();
  if (why === undefined) places.push("here");
  if (places.length === 0) throw new NotRun(`${why}, and no second Mac is configured`);
  let place = places[0]!;
  let ran: Ran | undefined;
  for (const [index, candidate] of places.entries()) {
    place = candidate;
    say(`full run of ${commit.slice(0, 12)} on ${placeName(place)}`);
    try {
      ran = await runJob(cwd, place, commit, "bun scripts/unit-shards.ts --keep-timings", { wait: seconds("OPPI_APP_RUN_WAIT", FULL_WAIT), run: seconds("OPPI_APP_RUN_LIMIT", FULL_LIMIT) });
      if (ran.code === NOT_RUN) throw new NotRun("the runner had no simulator");
      break;
    } catch (error) {
      if (!(error instanceof NotRun) || index === places.length - 1) throw error;
      say(`not on ${placeName(place)}: ${error.message}`);
    }
  }
  if (!ran) return NOT_RUN;
  const dir = join(oppiDir(cwd), "app-runs");
  mkdirSync(dir, { recursive: true });
  const at = new Date().toISOString();
  const log = join(dir, `${at.replace(/[-:]|\..*/g, "")}-${commit.slice(0, 12)}.log`);
  writeFileSync(log, ran.output);
  for (const old of readdirSync(dir).sort().slice(0, -KEPT_LOGS)) rmSync(join(dir, old));
  const lastGreen = process.env.OPPI_APP_RUN_FEWER_OK === "1" ? undefined : appRuns(cwd).findLast((row) => row.verdict === "green")?.ran;
  const row: AppRunRow = { at, commit, tree: git(cwd, ["rev-parse", `${commit}^{tree}`]), place: placeName(place), ...judge(ran, commit, lastGreen), log };
  appendFileSync(ledgerPath(cwd), `${JSON.stringify(row)}\n`);
  if (row.verdict === "green" && ran.files.has("timings")) {
    const timings = join(oppiDir(cwd), "unit-shard-seconds.json");
    writeFileSync(`${timings}.tmp.${process.pid}`, ran.files.get("timings")!);
    renameSync(`${timings}.tmp.${process.pid}`, timings);
  }
  say(describe(row));
  return row.verdict === "green" ? 0 : 1;
}

async function main(argv: string[]): Promise<number> {
  const cwd = process.cwd();
  const [command, ...rest] = argv;
  if (command === "lane" && rest[0] === "--" && rest.length > 1) return lane(rest.slice(1));
  if (command === "full" && rest.length <= 1) return full(cwd, rest[0] ?? "HEAD");
  if (command === "green" && rest.length === 1) {
    const last = runOf(cwd, rest[0]!);
    const row = last?.verdict === "green" ? last : undefined;
    if (row) say(describe(row));
    else console.error(`[app-run] no green full app run of ${rest[0]}; make one: bun scripts/app-run.ts full ${rest[0]}`);
    return row ? 0 : 1;
  }
  if (command === "status") {
    const rows = appRuns(cwd);
    const last = rows.at(-1) ?? null;
    const green = rows.findLast((row) => row.verdict === "green") ?? null;
    // The land queue reads this: `run` is the last full run of the commit it names.
    if (rest[0] === "--json") console.log(JSON.stringify({ last, green, ...(rest[1] ? { run: runOf(cwd, rest[1]) ?? null } : {}) }));
    else {
      say(last ? `last full run ${describe(last)}` : "no full run yet");
      if (last?.verdict === "red") say(green ? `last green ${describe(green)}` : "none was green yet");
    }
    return 0;
  }
  console.error("usage: app-run.ts lane -- <command>... | full [<commit>] | green <commit> | status [--json [<commit>]]");
  return 2;
}

if (import.meta.main) {
  // exitCode, not exit(): a long log still in a pipe would be cut off.
  try {
    process.exitCode = await main(process.argv.slice(2));
  } catch (error) {
    if (error instanceof NotRun) say(`NOT RUN: ${error.message}`);
    else console.error(`[app-run] ${error instanceof Error ? error.message : String(error)}`);
    process.exitCode = error instanceof NotRun ? NOT_RUN : 1;
  }
}
