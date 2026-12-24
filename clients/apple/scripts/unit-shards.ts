#!/usr/bin/env bun
// Run the whole OppiUnitTests suite as N parallel shards from one build.
//
//   bun clients/apple/scripts/unit-shards.ts [--shards N] [--types Suite,...] [--strict] [--keep-timings] [--scheme OppiUnitTests|Oppi]
//   bun clients/apple/scripts/unit-shards.ts --record   # refresh the checked-in unit-shard-seconds.json from the last full run
//
// 1. Build once without a simulator slot (`sim-pool.sh run -- ... build-for-testing`). --scheme
//    (default OppiUnitTests) names the scheme to build: both build OppiTests with the same settings,
//    and the shards select only OppiTests. The pre-push gate passes the scheme its Apple lane just
//    built, so sim-pool skips this build and takes no xcode-build slot.
// 2. sim-pool clones the products (OPPI_SIM_POOL_PRODUCTS_DIR) under the build's checkout
//    lock, so a rebuild cannot change them.
// 3. Split the top-level test types of OppiTests (all, or `--types` for an affected selection)
//    into N shards by recorded type seconds (weightsFile; unknown types count TEST_SECONDS per
//    @Test). A full run's last shard runs `-skip-testing` of everything the others run, so a
//    type the scan misses still runs; a selected run names only its suites in every shard.
// 4. Run every shard in its own pool slot with `test-without-building -xctestrun` at once. Quarantined
//    tests (dev/testing/quarantine.json) run on the first slot a shard frees, and never block.
// Fails when any shard fails or runs zero tests; a shard that ran none is reported as an
// infrastructure failure, apart from test failures. Default N: OPPI_UNIT_SHARDS or 6.
// A shard that holds its slot longer than SHARD_TIMEOUT_SECONDS (OPPI_UNIT_SHARD_TIMEOUT) is
// stopped and fails as an infrastructure failure: a hung run ends in minutes, not at the gate's
// 90-minute limit, and the queue regates it once.
// A failed shard reruns its failed tests once; every rerun outcome goes to the rerun ledger, a red
// run in a land-queue batch to the red-lane ledger, and the summary prints the hidden flakes and the
// longest shard against its budget (scripts/gate-report.ts). A green full run with --keep-timings
// (scripts/app-run.ts full) records its type timings for the next split (see weightsFile);
// a selected run never rewrites them.
// Exits NO_SIMULATOR when no test is red and every failed shard never got a working simulator.
// A shard whose pool slots are all busy waits for one: the gate (pre-push) sets OPPI_SIM_POOL_GATE=1,
// which gives sim-pool its gate wait (see GATE_POOL_WAIT_SECONDS in sim-pool-ops.ts).
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { closeSync, existsSync, fstatSync, mkdirSync, openSync, readFileSync, readSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { budgetVerdict, failingLine, headOf, hiddenFlakesLine, loadBudgets, oppiDir, recordRedLane, recordRerun, redInLog, redInRun, redLaneLine, runLogs, zeroTestLine } from "../../../scripts/gate-report";
import { buildVolumeMissing, ensureBuildLink } from "./build-root";
import { findXctestrun, runDirectory } from "./sim-pool-build";
import { NO_SIMULATOR_LINE } from "./sim-pool-simctl";

/** Schemes whose build-for-testing builds OppiTests (project.yml). */
const SCHEMES = new Set(["OppiUnitTests", "Oppi"]);
const BUNDLE = "OppiTests";
export const TEST_SECONDS = 0.05;
/**
 * How long a shard may hold its simulator slot: three times the unit lane's budget and 1.6 times the
 * slowest healthy shard seen in a loaded gate (564 s), so only a hang reaches it. Waiting for a slot
 * does not count; sim-pool bounds that wait itself. OPPI_UNIT_SHARD_TIMEOUT overrides it, in seconds.
 */
const SHARD_TIMEOUT_SECONDS = 900;
/** After SIGTERM, a stopped shard has this long to free its slot before SIGKILL. */
const SHARD_STOP_GRACE_MS = 30_000;
export const DEFAULT_SHARDS = 6;
/**
 * A run whose longest shard ran this much over the mean says the weights are stale. Fresh weights keep
 * it within 2% (184 s over a mean of 181 s in a measured gate); the stale ones gave 1.17 and 1.19.
 */
const UNEVEN_SHARDS_RATIO = 1.1;
const sumOf = (seconds: Record<string, number>) => Object.values(seconds).reduce((sum, value) => sum + value, 0);
const scriptDir = dirname(fileURLToPath(import.meta.url));
const appleDir = dirname(scriptDir);
/** The checked-in weights: a fresh clone's split, refreshed by hand with --record. */
const seedWeightsPath = join(scriptDir, "unit-shard-seconds.json");
/**
 * Machine-local weights, `<git common dir>/oppi/unit-shard-seconds.json`: every green full app run
 * rewrites them, and every worktree of the repository reads the same file, so a gate in the
 * queue's scratch worktree selects and splits by the timings of the last full run. No commit per land.
 */
export const LOCAL_WEIGHTS = "unit-shard-seconds.json";

/** The weights a run in `checkout` splits by: the machine-local file once a gate recorded one, else the checked-in seed. */
export function weightsFile(checkout: string, seed = seedWeightsPath): string {
  const local = join(oppiDir(checkout), LOCAL_WEIGHTS);
  return existsSync(local) ? local : seed;
}
const quarantinePath = join(appleDir, "..", "..", "dev", "testing", "quarantine.json");

export type TestType = { name: string; display: string; tests: number };

/**
 * Why the test scanner does not account for every test in `text`: an XCTestCase, a top-level @Test
 * function, or a @Test in an extension whose type the file does not declare. Undefined when every
 * test in the file is in a scanned type.
 */
export function unaccountedTestReason(text: string): string | undefined {
  if (/\bXCTestCase\b/.test(text)) return "an XCTestCase the scanner does not count";
  const declared = new Set<string>();
  let current = false;
  let unaccounted = false;
  for (const line of text.split("\n")) {
    const decl = /^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|final)\s+)*(?:struct|class|enum|actor)\s+(\w+)/.exec(line);
    const ext = /^extension\s+(\w+)/.exec(line);
    if (decl) {
      declared.add(decl[1]!);
      current = true;
    } else if (ext) {
      current = declared.has(ext[1]!);
    } else if (/^(?:func|let|var|private|fileprivate|@Test)\b/.test(line)) {
      current = false;
    }
    if (/^\s*@Test\b/.test(line) && !(current && /^\s+@Test\b/.test(line))) unaccounted = true;
  }
  return unaccounted ? "a test the scanner does not count (top-level @Test or extension-only suite)" : undefined;
}

export function scanTestTypes(files: { path: string; text: string }[]): TestType[] {
  const types = new Map<string, TestType>();
  for (const { text } of files) {
    if (!/@Test\b/.test(text)) continue;
    const lines = text.split("\n");
    let pendingDisplay: string | undefined;
    let current: TestType | undefined;
    for (const line of lines) {
      const suite = /^@Suite\("([^"]*)"/.exec(line);
      if (suite) pendingDisplay = suite[1];
      const decl = /^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|final)\s+)*(?:struct|class|enum|actor)\s+(\w+)/.exec(line);
      const ext = /^extension\s+(\w+)/.exec(line);
      if (decl) {
        const name = decl[1];
        current = types.get(name) ?? { name, display: pendingDisplay ?? name, tests: 0 };
        types.set(name, current);
        pendingDisplay = undefined;
      } else if (ext) {
        current = types.get(ext[1]);
      } else if (/^(?:func|let|var|private|fileprivate|@Test)\b/.test(line)) {
        current = undefined;
      }
      if (current && /^\s+@Test\b/.test(line)) current.tests += 1;
    }
  }
  return [...types.values()].filter((type) => type.tests > 0).sort((a, b) => a.name.localeCompare(b.name));
}

/**
 * The types left to run once `quarantined` ids (`OppiTests/Type/test()`) are skipped: a type whose
 * every test is quarantined goes, since its `-only-testing` selector would match no test and fail
 * the shard.
 */
export function withoutQuarantined(types: TestType[], quarantined: string[]): TestType[] {
  const skipped = new Map<string, number>();
  for (const id of quarantined) {
    const type = id.split("/")[1];
    if (type) skipped.set(type, (skipped.get(type) ?? 0) + 1);
  }
  return types.filter((type) => type.tests > (skipped.get(type.name) ?? 0));
}

/** Greedy longest-first: each type goes to the currently lightest shard. */
export function partition(types: TestType[], weights: Record<string, number>, shards: number): TestType[][] {
  const weight = (type: TestType) => weights[type.name] ?? type.tests * TEST_SECONDS;
  const bins = Array.from({ length: shards }, () => ({ total: 0, types: [] as TestType[] }));
  for (const type of [...types].sort((a, b) => weight(b) - weight(a) || a.name.localeCompare(b.name))) {
    const bin = bins.reduce((lightest, next) => (next.total < lightest.total ? next : lightest));
    bin.types.push(type);
    bin.total += weight(type);
  }
  return bins.map((bin) => bin.types);
}

/**
 * xcodebuild filter flags for shard `index`. Full runs keep the complement trick (the last shard
 * skips the others' types); a selected run names only its own types in every shard.
 */
export function shardFlags(parts: TestType[][], index: number, full = true): string[] {
  if (!full || index < parts.length - 1) return parts[index].map((type) => `-only-testing:${BUNDLE}/${type.name}`);
  // Naming the bundle keeps the run single-bundle, which sim-pool's completion parser needs.
  return [`-only-testing:${BUNDLE}`, ...parts.slice(0, -1).flat().map((type) => `-skip-testing:${BUNDLE}/${type.name}`)];
}

/** Shards for an affected selection: one per 30 recorded seconds, at least 1 and at most `most` (and no more than its types). */
export function selectedShardCount(seconds: number, types: number, most = DEFAULT_SHARDS): number {
  return Math.max(1, Math.min(most, Math.ceil(seconds / 30), Math.max(1, types)));
}

/**
 * Seconds per top-level type: the sum of its test cases' durations in the `xcresulttool get test-results
 * tests` JSON of a full run's shards. Tests of a type run one after another on the main actor, so
 * their durations add up to the time a shard spends on it. A suite's own `passed after N seconds` is
 * not that: it spans the suite's wall clock, waits for other suites included. A parameterized test
 * reports the mean of its argument cases, which run one after another too: its cost is their sum.
 * Types the scan did not find are dropped.
 */
export function recordWeights(testsJsons: string[], types: TestType[]): Record<string, number> {
  const known = new Set(types.map((type) => type.name));
  const seconds: Record<string, number> = {};
  type Node = { nodeType?: string; nodeIdentifier?: string; durationInSeconds?: number; children?: Node[] };
  const walk = (node: Node) => {
    const type = node.nodeType === "Test Case" ? node.nodeIdentifier?.split("/")[0] : undefined;
    if (type && known.has(type)) {
      const cases = (node.children ?? []).filter((child) => child.nodeType === "Arguments");
      const cost = cases.length > 0 ? cases.reduce((sum, child) => sum + (child.durationInSeconds ?? 0), 0) : node.durationInSeconds ?? 0;
      seconds[type] = (seconds[type] ?? 0) + cost;
    }
    for (const child of node.children ?? []) walk(child);
  };
  for (const json of testsJsons) for (const node of JSON.parse(json).testNodes ?? []) walk(node);
  return Object.fromEntries(Object.entries(seconds).map(([name, value]) => [name, Number(value.toFixed(3))]));
}

function swiftFiles(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return swiftFiles(path);
    return entry.name.endsWith(".swift") ? [path] : [];
  });
}

function loadTypes(): TestType[] {
  return scanTestTypes(swiftFiles(join(appleDir, BUNDLE)).map((path) => ({ path, text: readFileSync(path, "utf8") })));
}

/**
 * A known-flaky test the gate runs without blocking until its owner decides by `expires`. `backlog`
 * names the task that fixes or deletes it.
 */
export type QuarantineEntry = { id: string; owner: string; reason: string; addedAt: string; expires: string; backlog: string };

const QUARANTINE_FIELDS = ["id", "owner", "reason", "addedAt", "expires", "backlog"] as const;
/** Quarantine buys time for a decision: an `expires` further ahead than this is refused, so an entry cannot park a test indefinitely. */
export const QUARANTINE_MAX_DAYS = 30;
const QUARANTINE_BUNDLES = ["OppiTests/", "OppiUITests/", "OppiE2ETests/"];

/**
 * Why entries of dev/testing/quarantine.json cannot stand: a missing field, an id outside the test
 * bundles, a date that is not YYYY-MM-DD, an `expires` before `today`, or one more than
 * QUARANTINE_MAX_DAYS after it. Any problem fails every lane that reads the file, so a quarantine
 * cannot outlive its decision date unnoticed.
 */
export function quarantineProblems(entries: unknown, today: string): string[] {
  if (!Array.isArray(entries)) return ["dev/testing/quarantine.json must be a JSON array of entries"];
  const latest = new Date(Date.parse(`${today}T00:00:00Z`) + QUARANTINE_MAX_DAYS * 86_400_000).toISOString().slice(0, 10);
  return entries.flatMap((raw, index) => {
    const entry = (raw ?? {}) as Record<string, unknown>;
    const name = typeof entry.id === "string" && entry.id !== "" ? entry.id : `#${index + 1}`;
    const missing = QUARANTINE_FIELDS.filter((key) => typeof entry[key] !== "string" || (entry[key] as string).trim() === "");
    if (missing.length > 0) return [`quarantine entry ${name} lacks ${missing.join(", ")} (dev/testing/quarantine.json)`];
    const problems: string[] = [];
    if (!QUARANTINE_BUNDLES.some((bundle) => name.startsWith(bundle))) problems.push(`quarantine entry ${name}: the id must start with ${QUARANTINE_BUNDLES.join(", ")}`);
    for (const key of ["addedAt", "expires"] as const) {
      if (!/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/.test(entry[key] as string)) problems.push(`quarantine entry ${name}: ${key} '${entry[key]}' is not YYYY-MM-DD`);
    }
    if (problems.length === 0 && (entry.expires as string) < today) {
      problems.push(`quarantine expired ${entry.expires}: ${name} (owner ${entry.owner}, backlog ${entry.backlog}); fix it, extend it, or delete it in dev/testing/quarantine.json`);
    }
    if (problems.length === 0 && (entry.expires as string) > latest) {
      problems.push(`quarantine entry ${name}: expires ${entry.expires}, more than ${QUARANTINE_MAX_DAYS} days after ${today}; set a decision date by ${latest}`);
    }
    return problems;
  });
}

/** The entries in force for one test bundle, and every problem in the file (a missing file is an empty quarantine). */
export function loadQuarantine(path: string, bundle: string, today = new Date().toISOString().slice(0, 10)): { active: QuarantineEntry[]; problems: string[] } {
  if (!existsSync(path)) return { active: [], problems: [] };
  let entries: unknown;
  try {
    entries = JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    return { active: [], problems: [`quarantine entry file ${path} is not JSON: ${error instanceof Error ? error.message : String(error)}`] };
  }
  const problems = quarantineProblems(entries, today);
  if (problems.length > 0) return { active: [], problems };
  return { active: splitQuarantine(entries as QuarantineEntry[], today).active.filter((entry) => entry.id.startsWith(`${bundle}/`)), problems };
}

/** Entries still in force on `today` (YYYY-MM-DD), and the ones whose decision is overdue. */
export function splitQuarantine(entries: QuarantineEntry[], today: string): { active: QuarantineEntry[]; expired: QuarantineEntry[] } {
  return {
    active: entries.filter((entry) => entry.expires >= today),
    expired: entries.filter((entry) => entry.expires < today),
  };
}

/** Identifiers (`Suite/test()`) of the test cases in an xcresult whose result is one of `results` (any result when omitted), or undefined when it cannot be read. */
function testIdsWith(xcresultTestsJson: string, results?: Set<string>): string[] | undefined {
  try {
    const ids: string[] = [];
    const walk = (node: { nodeType?: string; result?: string; nodeIdentifier?: string; children?: unknown[] }) => {
      if (node.nodeType === "Test Case" && (!results || results.has(node.result ?? "")) && node.nodeIdentifier) ids.push(node.nodeIdentifier);
      for (const child of node.children ?? []) walk(child as typeof node);
    };
    for (const node of JSON.parse(xcresultTestsJson).testNodes ?? []) walk(node);
    return ids;
  } catch {
    return undefined;
  }
}

/** Failed test identifiers (`Suite/test()`) in an xcresult, or undefined when it cannot be read. */
export const failedTestIds = (xcresultTestsJson: string) => testIdsWith(xcresultTestsJson, new Set(["Failed"]));

/** Identifiers of every test an xcresult lists, whatever its result (skipped and disabled included), or undefined when unreadable. */
const listedTestIds = (xcresultTestsJson: string) => testIdsWith(xcresultTestsJson);

/** Identifiers of the tests that ran (passed or failed; not skipped or disabled), or undefined when unreadable. */
const executedTestIds = (xcresultTestsJson: string) => testIdsWith(xcresultTestsJson, new Set(["Passed", "Failed", "Expected Failure"]));

/**
 * Which `-only-testing` selectors (`Target[/Type[/method]]`) name none of the tests an xcresult lists.
 * Listed ids are `Type/method()` and carry no target, so a selector's target is dropped and the rest
 * must name a listed test or a type holding one. A test that was skipped (`.enabled(if:)`, XCTSkip)
 * is still listed: the selector found it, and what the test did is the run's verdict, not the
 * selector's. Swift Testing's trailing `()` is ignored on both sides. A bare `Target` matches any run
 * that listed something.
 */
export function unmatchedSelectors(selectors: string[], listed: string[]): string[] {
  const bare = (id: string) => id.replace(/\([^/]*\)$/, "");
  const ids = listed.map(bare);
  return selectors.filter((selector) => {
    const wanted = bare(selector.split("/").slice(1).join("/"));
    return wanted === "" ? ids.length === 0 : !ids.some((id) => id === wanted || id.startsWith(`${wanted}/`));
  });
}

/**
 * The record of the last full unit run in this checkout, under clients/apple/.build: its HEAD, the
 * sim-pool summaries of its shards (the quarantine watch run included, for --record), and for
 * scripts/app-run.ts the tests its blocking shards executed and the ones still red.
 */
export const UNIT_RUN_RECORD = "unit-shards-last.json";

const RERUN_LIMIT = 20;

/** `tests` and `unreadable`: see shardTests. `hungAfter`: the cap in seconds a stopped shard exceeded (see stopHungShard). */
export type ShardResult = { index: number; label: string; code: number; tests: number; unreadable?: string; hungAfter?: number; seconds: number; output: string; summary?: string };

/** The seconds a shard may hold its slot: OPPI_UNIT_SHARD_TIMEOUT, else SHARD_TIMEOUT_SECONDS. */
function shardTimeoutSeconds(env: NodeJS.ProcessEnv = process.env): number {
  const value = Number(env.OPPI_UNIT_SHARD_TIMEOUT ?? SHARD_TIMEOUT_SECONDS);
  if (!Number.isInteger(value) || value < 1) throw new Error(`OPPI_UNIT_SHARD_TIMEOUT must be a positive whole number of seconds, got ${env.OPPI_UNIT_SHARD_TIMEOUT}`);
  return value;
}

/**
 * Stops `child` (a shard's sim-pool run) once its output says it holds a simulator slot and
 * `capSeconds` have passed since. sim-pool's silence detector never fires on a run that keeps
 * printing, so a hung audio or network test held a gate 80 minutes; sim-pool bounds the wait
 * for a slot itself, so a shard queued behind other lanes never counts. SIGTERM lets sim-pool
 * stop its xcodebuild and free the slot; SIGKILL follows after `graceMs`.
 */
export function stopHungShard(child: ChildProcess, output: string, capSeconds: number, label: string, pollMs = 2_000, graceMs = SHARD_STOP_GRACE_MS): { hung: () => boolean; clear: () => void } {
  let leasedAt: number | undefined;
  let hung = false;
  let kill: ReturnType<typeof setTimeout> | undefined;
  const poll = setInterval(() => {
    if (hung) return;
    leasedAt ??= existsSync(output) && readFileSync(output, "utf8").includes("[sim-pool] Acquired slot") ? Date.now() : undefined;
    if (leasedAt === undefined || Date.now() - leasedAt < capSeconds * 1000) return;
    hung = true;
    console.log(`[unit-shards] ${label} held its slot ${capSeconds}s; stopping it (cap: OPPI_UNIT_SHARD_TIMEOUT)`);
    child.kill("SIGTERM");
    kill = setTimeout(() => child.kill("SIGKILL"), graceMs);
  }, pollMs);
  return { hung: () => hung, clear: () => { clearInterval(poll); clearTimeout(kill); } };
}

/** Ends the line a shard prints once its simulator is ready and its tests start. */
export const TESTS_STARTED = "simulator ready, tests started";

/** sim-pool names its log only once a booted simulator is ready for the tests. */
const simulatorReady = (output: string) => /^\[sim-pool\] Log: /m.test(output);

/** Prints a shard's start of tests, and each failure its logs show, once; a call reads only what was added since the last. */
function followShard(output: string, runner: string, label: string): () => void {
  const read = new Map<string, number>();
  const told = new Set<string>();
  return () => {
    for (const log of runLogs(readFileSync(output, "utf8"))) {
      if (read.size === 0) console.log(`[${runner}] ${label}: ${TESTS_STARTED}`);
      const from = read.get(log) ?? 0;
      read.set(log, from);
      if (!existsSync(log)) continue;
      const fd = openSync(log, "r");
      const added = Buffer.alloc(Math.max(0, fstatSync(fd).size - from));
      readSync(fd, added, 0, added.length, from);
      closeSync(fd);
      const whole = added.subarray(0, added.lastIndexOf(10) + 1);
      read.set(log, from + whole.length);
      for (const what of redInLog(whole.toString("utf8"))) {
        if (told.has(what)) continue;
        told.add(what);
        console.log(failingLine(runner, label, what));
      }
    }
  };
}

export async function runShard(
  index: number,
  xctestrun: string,
  flags: string[],
  outDir: string,
  label = `shard-${index + 1}`,
  env: NodeJS.ProcessEnv = process.env,
  /** UI shards keep xcodebuild's default diagnostics: their xcresult is read by people, not by a rerun. */
  diagnostics = false,
  /** Seconds the shard may hold its slot before it is stopped as hung; none for a shard that may run long (UI). */
  capSeconds?: number,
): Promise<ShardResult> {
  const output = join(outDir, `${label}.out`);
  const fd = openSync(output, "w");
  const started = Date.now();
  // Unit shards collect no failure diagnostics (simctl diagnose runs minutes and, cut short by
  // sim-pool's completion stop, leaves an unreadable xcresult, so failed tests could not be rerun).
  const child = spawn(join(scriptDir, "sim-pool.sh"), [
    "run", "--", "xcodebuild", "test-without-building", "-xctestrun", xctestrun, ...(diagnostics ? [] : ["-collect-test-diagnostics", "never"]), ...flags,
  ], {
    cwd: appleDir,
    stdio: ["ignore", fd, fd],
    env,
  });
  closeSync(fd);
  const cap = capSeconds === undefined ? undefined : stopHungShard(child, output, capSeconds, label);
  // Told while the shard runs, for whoever has to stop the lane (app-run.ts): that its tests started, and which failed.
  const tell = followShard(output, diagnostics ? "ui-shards" : "unit-shards", label);
  const following = setInterval(tell, 1_000);
  const code = await new Promise<number>((resolve) => child.on("exit", (status, signal) => resolve(status ?? (signal ? 128 : 1))));
  clearInterval(following);
  tell();
  cap?.clear();
  const summary = /^Artifact: (.+)$/m.exec(readFileSync(output, "utf8"))?.[1];
  return { index, label, code, ...shardTests(summary), hungAfter: cap?.hung() ? capSeconds : undefined, seconds: Math.round((Date.now() - started) / 1000), output, summary };
}

/**
 * Why a shard failed without testing anything (the pool had no slot, the build or simulator
 * broke, xcodebuild died before the first test), or undefined when it ran tests. A shard that
 * ran nothing has no failed test to rerun or fix; the failure is the machine's, and the gate
 * summary must say so instead of reporting a red test suite. A shard whose result cannot be read
 * fails the same way, as `result unreadable`: nothing proves what it ran.
 */
export function infrastructureFailure(result: Pick<ShardResult, "code" | "tests" | "unreadable" | "hungAfter">, output: string): string | undefined {
  if (result.hungAfter !== undefined) return `the shard hung: stopped after holding its slot ${result.hungAfter}s (exit ${result.code}, ${result.tests} tests recorded)`;
  if (result.unreadable !== undefined) return `result unreadable (exit ${result.code}): ${result.unreadable}`;
  if (result.tests > 0) return undefined;
  // sim-pool's own failure line (`error: all N simulator slots ... (waited 60s)`) says what stopped it.
  const cause = [...output.matchAll(/^error: (.+)$/gm)].at(-1)?.[1];
  const ran = result.code === 0 ? "the shard exited 0 but ran no tests" : `the shard ran no tests (exit ${result.code})`;
  return cause ? `${ran}: ${cause}` : ran;
}

/** Exit code (EX_TEMPFAIL) of a run without a red test whose failed shards never got a working simulator. */
export const NO_SIMULATOR = 75;

/**
 * The shard had no working simulator: none was ready (simulatorReady), or sim-pool says it lost the one it had
 * (NO_SIMULATOR_LINE). A run that reached its tests, crashed or hung in them on a working simulator is the change's
 * to answer for.
 */
export function noSimulator(result: Pick<ShardResult, "code" | "tests">, output: string): boolean {
  return result.code !== 0 && result.tests === 0 && (!simulatorReady(output) || output.includes(NO_SIMULATOR_LINE));
}

/**
 * The outcome line of a gate run: test failures and infrastructure failures are never conflated, and
 * a shard whose result is unreadable (`unreadable`) or that was stopped as hung (`hung`), both also
 * among `infraFailures`, is never called one that ran no tests.
 */
export function verdict(testFailures: string[], infraFailures: string[], unreadable: string[] = [], hung: string[] = []): string {
  const noTests = infraFailures.filter((label) => !unreadable.includes(label) && !hung.includes(label));
  const parts = [
    testFailures.length > 0 ? `test failures in ${testFailures.join(", ")}` : "",
    noTests.length > 0 ? `INFRASTRUCTURE failure, no tests ran in ${noTests.join(", ")}` : "",
    unreadable.length > 0 ? `INFRASTRUCTURE failure, result unreadable in ${unreadable.join(", ")}` : "",
    hung.length > 0 ? `INFRASTRUCTURE failure, hung past the shard cap in ${hung.join(", ")}` : "",
  ].filter(Boolean);
  return parts.length > 0 ? `FAILED (${parts.join("; ")})` : "PASSED";
}

/** Failed test ids, or why they cannot be read. */
export type Failures = { ids: string[] } | { reason: string };

// `xcresulttool get test-results tests` prints ~0.7 KB of JSON per test: a shard of a few thousand
// tests is several MB. Bun's default 1 MiB maxBuffer fails that spawn with ENOBUFS, so no failure
// was ever readable and no gate reran anything.
const XCRESULT_MAX_BYTES = 256 * 1024 * 1024;
const XCRESULT_TIMEOUT_MS = 60_000;

/** Run an xcresulttool-style command that prints the tests JSON and extract its failed test ids. */
export function readFailures(command: string, args: string[]): Failures {
  return readTestIds(command, args, failedTestIds);
}

/** Run an xcresulttool-style command that prints the tests JSON and pick test ids out of it with `pick`. */
function readTestIds(command: string, args: string[], pick: (json: string) => string[] | undefined): Failures {
  const read = runXcresulttool(command, args, pick);
  return "reason" in read ? read : { ids: read.value };
}

/** Run an xcresulttool-style command and parse what it prints with `parse`, or say why it cannot be read. */
function runXcresulttool<T>(command: string, args: string[], parse: (json: string) => T | undefined): { value: T } | { reason: string } {
  const tool = spawnSync(command, args, { encoding: "utf8", timeout: XCRESULT_TIMEOUT_MS, maxBuffer: XCRESULT_MAX_BYTES, killSignal: "SIGKILL" });
  if (tool.error) return { reason: `xcresulttool did not finish: ${tool.error.message}` };
  if (tool.status !== 0) {
    const stderr = tool.stderr.trim().split("\n").slice(-3).join(" | ");
    return { reason: `xcresulttool ${tool.signal ? `killed by ${tool.signal}` : `exit ${tool.status}`}${stderr ? `: ${stderr}` : ""}` };
  }
  const value = parse(tool.stdout);
  return value !== undefined ? { value } : { reason: `xcresulttool output (${tool.stdout.length} chars) is not test-results JSON` };
}

/**
 * A test run's verdict and counts as its xcresult records them (`xcresulttool get test-results
 * summary`): the source of truth for every runner here. The log is not: xcodebuild interleaves the
 * test host's stdout and stderr by chunk, so a run line can land mid-line, and a run line that
 * was never printed reads as zero tests. `total` counts skipped tests (the run found them);
 * `failures` name each failing test (`Target/Type/test()`) with the first line of its message.
 */
export type TestResults = {
  result: string;
  total: number;
  passed: number;
  failed: number;
  skipped: number;
  expectedFailures: number;
  failures: { test: string; message: string }[];
};

/** Characters kept of a failure message's first line: a UI failure prints the whole element tree. */
const FAILURE_MESSAGE_MAX_CHARS = 400;

/** The TestResults in `xcresulttool get test-results summary` JSON, or undefined when it is not that. */
export function parseTestResults(json: string): TestResults | undefined {
  try {
    const summary = JSON.parse(json);
    const counts = [summary.totalTestCount, summary.passedTests, summary.failedTests, summary.skippedTests, summary.expectedFailures];
    if (typeof summary.result !== "string" || !counts.every(Number.isInteger)) return undefined;
    const failures = (summary.testFailures ?? []) as { targetName?: string; testIdentifierString?: string; testName?: string; failureText?: string }[];
    return {
      result: summary.result,
      total: summary.totalTestCount,
      passed: summary.passedTests,
      failed: summary.failedTests,
      skipped: summary.skippedTests,
      expectedFailures: summary.expectedFailures,
      failures: failures.map((failure) => ({
        test: [failure.targetName, failure.testIdentifierString ?? failure.testName].filter(Boolean).join("/") || "(no test)",
        message: (failure.failureText ?? "").split("\n")[0].slice(0, FAILURE_MESSAGE_MAX_CHARS),
      })),
    };
  } catch {
    return undefined;
  }
}

/** The TestResults of the xcresult at `path`, or why it cannot be read (an xcodebuild stopped mid-write leaves no Info.plist). */
export function readTestResults(path: string): TestResults | { reason: string } {
  const read = runXcresulttool("xcrun", ["xcresulttool", "get", "test-results", "summary", "--path", path], parseTestResults);
  return "reason" in read ? read : read.value;
}

/** What sim-pool records as a test run's `test_results`: the xcresult's TestResults, or why there are none. */
export type RecordedResults = ({ bundle: string } & TestResults) | { bundle?: string; unreadable: string };

/** The xcresult in a finished run's directory, or why there is none. */
function xcresultOf(summary: string | undefined): { path: string } | { reason: string } {
  if (!summary || !existsSync(summary)) return { reason: "no sim-pool summary" };
  const derivedData = JSON.parse(readFileSync(summary, "utf8")).derived_data_path as string | undefined;
  const testLogs = derivedData ? join(derivedData, "Logs", "Test") : "";
  if (!testLogs || !existsSync(testLogs)) return { reason: `no test logs directory (${testLogs || "no derived data path"})` };
  const bundle = readdirSync(testLogs).filter((name) => name.endsWith(".xcresult")).sort().at(-1);
  return bundle ? { path: join(testLogs, bundle) } : { reason: `no .xcresult in ${testLogs}` };
}

/** Failed tests of a finished run, read from the xcresult in its run directory. */
export function runFailures(summary: string | undefined): Failures {
  const xcresult = xcresultOf(summary);
  if ("reason" in xcresult) return xcresult;
  return readFailures("xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", xcresult.path]);
}

/** Every test the xcresult at `path` lists, whatever its result, or why it cannot be read. */
export function xcresultTestIds(path: string): Failures {
  return readTestIds("xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", path], listedTestIds);
}

/**
 * Tests a finished run executed (a skipped or disabled test is not one), read from the xcresult in its
 * run directory. A gate's named tests are evidence that they ran, which a skipped test is not.
 */
export function runExecutedTestIds(summary: string | undefined): Failures {
  const xcresult = xcresultOf(summary);
  if ("reason" in xcresult) return xcresult;
  return readTestIds("xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", xcresult.path], executedTestIds);
}

/** A shard's `tests=` field: its xcresult count, or `unreadable`, never a zero it cannot prove. */
export const testsField = (result: Pick<ShardResult, "tests" | "unreadable">) => (result.unreadable === undefined ? String(result.tests) : "unreadable");

/** The gate lane the full unit run is, in the rerun and red-lane ledgers and dev/testing/lane-budgets.json. */
const LANE = "unit-full";
const profile = () => process.env.OPPI_SIM_DEVICE_PROFILE ?? "iphone";

/** The `-only-testing` values of a shard's flags: the selectors it was given. */
const selectorsOf = (flags: string[]) => flags.filter((flag) => flag.startsWith("-only-testing:")).map((flag) => flag.slice("-only-testing:".length));

/**
 * A test log with each Swift Testing run line (`◇ Test run started.`, `✔ Test run with N tests ...`)
 * starting a line of its own. xcodebuild merges the test host's stdout, where Swift Testing prints,
 * with its stderr, where os_log and NSLog print, by chunk rather than by line, so a run line can land
 * behind another writer's unfinished line:
 * `... Couldn't open .../Managed Pr✔ Test run with 5127 tests in 550 suites passed after 229.603 seconds.`
 * sim-pool reads run lines only to see a run finish while xcodebuild still runs; counts and the
 * verdict come from the xcresult. The zero-width space (U+200B) an all-skipped run prints before its
 * result stays with the result.
 */
export function untangledRunLines(log: string): string {
  return log.replace(/([^\n\u200b])(\u200b*[◇✔✘] Test run (?:started\.|with ))/g, "$1\n$2");
}

/**
 * The tests a finished shard ran, from the xcresult counts its sim-pool summary records (`total`:
 * skipped tests count, the run found them). Zero when sim-pool wrote no summary or no test result:
 * it never reached a test run (no slot, a failed build). `unreadable` when the run reached its tests
 * but their result cannot be read (an xcresult left unfinished by a stopped xcodebuild, or a run
 * sim-pool could not finish cleanly): that is never reported as zero tests.
 */
export function shardTests(summary: string | undefined): { tests: number; unreadable?: string } {
  if (!summary || !existsSync(summary)) return { tests: 0 };
  const record = JSON.parse(readFileSync(summary, "utf8")) as { test_results?: RecordedResults; incomplete?: boolean };
  const results = record.test_results;
  if (results && "unreadable" in results) return { tests: 0, unreadable: results.unreadable };
  if (results) return { tests: results.total };
  return record.incomplete ? { tests: 0, unreadable: "sim-pool could not finish the run cleanly, so it read no test result" } : { tests: 0 };
}

/** Tests a run executed (passed or failed), from the counts its sim-pool summary holds; skipped ones are not. */
function executedCount(summary: string | undefined): number {
  if (!summary || !existsSync(summary)) return 0;
  const results = (JSON.parse(readFileSync(summary, "utf8")) as { test_results?: RecordedResults }).test_results;
  return results && !("unreadable" in results) ? results.total - results.skipped : 0;
}

async function main(argv: string[]): Promise<number> {
  const shardsArg = argv.indexOf("--shards");
  const explicitShards = shardsArg >= 0 ? Number(argv[shardsArg + 1]) : undefined;
  if (explicitShards !== undefined && (!Number.isInteger(explicitShards) || explicitShards < 1)) {
    throw new Error(`invalid shard count ${explicitShards}`);
  }
  const typesArg = argv.indexOf("--types");
  const requested = typesArg >= 0
    ? [...new Set((argv[typesArg + 1] ?? "").split(",").map((name) => name.trim()).filter(Boolean))]
    : undefined;
  if (typesArg >= 0 && (!requested || requested.length === 0)) throw new Error("--types needs a comma-separated list of test suites");
  const full = requested === undefined;
  const record = argv.indexOf("--record");
  if (record >= 0) {
    const last = join(appleDir, ".build", UNIT_RUN_RECORD);
    if (!existsSync(last)) throw new Error(`no full run to record: ${last} is missing; run unit-shards first`);
    const recordShards = explicitShards ?? Number(process.env.OPPI_UNIT_SHARDS ?? String(DEFAULT_SHARDS));
    if (!Number.isInteger(recordShards) || recordShards < 1) throw new Error(`invalid shard count ${recordShards}`);
    await recordRun(JSON.parse(readFileSync(last, "utf8")).summaries as string[], seedWeightsPath, recordShards);
    return 0;
  }
  const cap = shardTimeoutSeconds();
  const schemeArg = argv.indexOf("--scheme");
  const scheme = schemeArg >= 0 ? argv[schemeArg + 1] : "OppiUnitTests";
  if (!SCHEMES.has(scheme)) throw new Error(`--scheme must be one of ${[...SCHEMES].join(", ")}, got ${scheme}`);
  const started = Date.now();
  const wall = () => Math.round((Date.now() - started) / 1000);
  /** A red run of a land-queue batch goes to the red-lane ledger with a cause guessed from `output`. */
  const red = (tests: string[], output: string) => {
    console.log(`[unit-shards] ${redLaneLine(LANE, recordRedLane(appleDir, { lane: LANE, profile: profile(), exit: 1, seconds: wall(), tests, output }))}`);
    return 1;
  };

  // --strict (release): every test blocks; no quarantine, no pass-on-rerun.
  const strict = argv.includes("--strict");
  const quarantine = strict ? { active: [], problems: [] } : loadQuarantine(quarantinePath, BUNDLE);
  if (quarantine.problems.length > 0) {
    for (const problem of quarantine.problems) console.error(`[unit-shards] ${problem}`);
    return red([], quarantine.problems.join("\n"));
  }
  const skipQuarantined = quarantine.active.map((entry) => `-skip-testing:${entry.id}`);
  const named = (process.env.OPPI_UNIT_NAMED_TESTS ?? "").split(/\s+/).filter(Boolean);

  const weightsPath = weightsFile(appleDir);
  const weights: Record<string, number> = JSON.parse(readFileSync(weightsPath, "utf8"));
  const scanned = loadTypes();
  const quarantined = quarantine.active.map((entry) => entry.id);
  let types = withoutQuarantined(scanned, quarantined);
  if (!full) {
    const known = new Set(scanned.map((type) => type.name));
    const missing = requested!.filter((name) => !known.has(name));
    if (missing.length > 0) {
      const line = `[unit-shards] unknown test suite${missing.length === 1 ? "" : "s"}: ${missing.join(", ")}`;
      console.error(line);
      return red([], line);
    }
    const wanted = new Set(requested);
    types = types.filter((type) => wanted.has(type.name));
    if (types.length === 0) {
      if (named.length > 0) {
        const line = `[unit-shards] ${zeroTestLine(named, true)}`;
        console.error(line);
        return red([], line);
      }
      console.log("[unit-shards] no selected test suites remain; skipping the unit lane");
      return 0;
    }
  }
  const selectedSeconds = types.reduce((sum, type) => sum + (weights[type.name] ?? type.tests * TEST_SECONDS), 0);
  const most = Number(process.env.OPPI_UNIT_SHARDS ?? String(DEFAULT_SHARDS));
  const shards = explicitShards ?? (full ? most : selectedShardCount(selectedSeconds, types.length, most));
  if (!Number.isInteger(shards) || shards < 1) throw new Error(`invalid shard count ${shards}`);
  const parts = partition(types, weights, shards);

  const stamp = new Date().toISOString().replace(/[-:]/g, "").replace("T", "-").slice(0, 15);
  ensureBuildLink(appleDir);
  const missingVolume = buildVolumeMissing(appleDir);
  if (missingVolume) {
    console.error(`[unit-shards] INFRASTRUCTURE failure: ${missingVolume}`);
    return red([], missingVolume);
  }
  const runDir = runDirectory(join(appleDir, ".build"), `shards-${stamp}`);
  // sim-pool clones the products into runDir under the same checkout lock as the build, so
  // another run in this checkout cannot swap them in between.
  const build = spawnSync(join(scriptDir, "sim-pool.sh"), ["run", "--", "xcodebuild", "-project", "Oppi.xcodeproj", "-scheme", scheme, "build-for-testing"], {
    cwd: appleDir,
    stdio: "inherit",
    env: { ...process.env, OPPI_SIM_POOL_PRODUCTS_DIR: runDir },
  });
  if (build.status !== 0) {
    const line = `[unit-shards] build failed (exit ${build.status ?? build.signal})`;
    console.error(line);
    red([], line);
    return build.status || 1;
  }
  const xctestrun = findXctestrun(join(runDir, "Build", "Products"), scheme);

  const outDir = join(runDir, "shards");
  mkdirSync(outDir, { recursive: true });
  console.log(`[unit-shards] ${shards} shards from ${relative(appleDir, xctestrun)} split by ${weightsPath}${full ? "" : ` (${types.length} selected suites, ~${Math.round(selectedSeconds)} s)`}; outputs in ${outDir}`);
  const runs = parts.map((_, index) => runShard(index, xctestrun, [...shardFlags(parts, index, full), ...skipQuarantined], outDir, undefined, process.env, false, cap));
  // Quarantined tests still run, on the same products, but never block: they take the first slot a
  // shard frees and overlap the shards still running, instead of starting after the last one.
  const watching = quarantine.active.length > 0
    ? Promise.race(runs).then(() => runShard(shards, xctestrun, quarantine.active.map((entry) => `-only-testing:${entry.id}`), outDir, "quarantined", process.env, false, cap))
    : undefined;
  /** Tests still red after the rerun, and the ones that passed only on it, each tagged with its shard for stable order. */
  const failing: { index: number; value: string }[] = [];
  const flaky: { index: number; value: string }[] = [];
  const redOutput: { index: number; value: string }[] = [];
  const byShard = <T>(entries: { index: number; value: T }[]) => [...entries].sort((a, b) => a.index - b.index).map((entry) => entry.value);
  // Each shard is judged, and its failed tests rerun, the moment it ends: a rerun overlaps the shards
  // still running instead of starting after the slowest one.
  const settle = async (result: ShardResult) => {
    const output = readFileSync(result.output, "utf8");
    // A test that failed, or a crashed host, outweighs whatever else ended the shard.
    const blamed = result.code === 0 ? [] : redInRun(output);
    const infra = blamed.length > 0 ? undefined : infrastructureFailure(result, output);
    let ok = result.code === 0 && !infra;
    console.log(`[unit-shards] shard ${result.index + 1}/${shards}: ${ok ? "PASS" : infra ? "INFRASTRUCTURE FAIL" : "FAIL"} exit=${result.code} tests=${testsField(result)} ${result.seconds}s output=${result.output}${result.summary ? ` summary=${result.summary}` : ""}`);
    if (result.tests === 0 && result.unreadable === undefined) console.log(`[unit-shards] ${result.label}: ${zeroTestLine(selectorsOf(shardFlags(parts, result.index, full)), result.code === 0)}`);
    if (!ok) {
      // sim-pool's own summary (failures, log path) ends the shard output.
      const tail = output.trimEnd().split("\n").slice(-40).join("\n");
      process.stdout.write(`${tail}\n`);
      redOutput.push({ index: result.index, value: tail });
      if (infra) {
        console.log(`[unit-shards] ${result.label}: ${infra}; no failed test is known, so there is nothing to rerun`);
        redOutput.push({ index: result.index, value: `INFRASTRUCTURE failure: ${infra}` });
      } else if (!strict) {
        const rerun = await rerunFailures(result, xctestrun, outDir, cap);
        ok = rerun.ok;
        for (const id of ok || rerun.failing.length > 0 ? rerun.failing : blamed) failing.push({ index: result.index, value: id });
        for (const id of rerun.flaky) flaky.push({ index: result.index, value: id });
      } else {
        const failures = runFailures(result.summary);
        if ("ids" in failures) for (const id of failures.ids) failing.push({ index: result.index, value: `${BUNDLE}/${id}` });
      }
      // Named at once: a lane stopped at its limit while other shards run must still know this one is red.
      for (const entry of failing) if (entry.index === result.index) console.log(`[unit-shards] FAILED ${entry.value}`);
    }
    return { result, ok, infra };
  };
  const settled = await Promise.all(runs.map((run) => run.then(settle)));
  const results = settled.map(({ result }) => result);
  const testFailures = settled.filter((shard) => !shard.ok && !shard.infra).map(({ result }) => result.label);
  const infraFailures = settled.filter((shard) => !shard.ok && shard.infra).map(({ result }) => result.label);
  // A shard stopped for hanging is told by that alone, not also by the result sim-pool could not finish.
  const hung = results.filter((result) => result.hungAfter !== undefined).map((result) => result.label);
  const unreadable = results.filter((result) => result.unreadable !== undefined && result.hungAfter === undefined).map((result) => result.label);
  const summaries = results.map((result) => result.summary).filter((summary): summary is string => summary !== undefined);
  let watchResult: ShardResult | undefined;
  if (watching) {
    const watch = await watching;
    watchResult = watch;
    console.log(`[unit-shards] quarantined (non-blocking): ${watch.code === 0 ? "passed" : "failed"} ${quarantine.active.map((entry) => entry.id).join(", ")} output=${watch.output}`);
    if (watch.summary) summaries.push(watch.summary);
  }
  let namedFailure: string | undefined;
  if (named.length > 0) {
    // Only blocking shards prove a named selector ran; the quarantine watch run reports separately.
    const read = results.flatMap((result) => result.summary ? [runExecutedTestIds(result.summary)] : []);
    const unreadableResult = read.find((entry) => "reason" in entry);
    if (unreadableResult && "reason" in unreadableResult) {
      namedFailure = `named unit selectors unreadable: ${unreadableResult.reason}`;
    } else {
      const executed = read.flatMap((entry) => "ids" in entry ? entry.ids : []);
      const unmatched = unmatchedSelectors(named, executed);
      const missing = unmatched.filter((selector) => unmatchedSelectors([selector], quarantined).length > 0);
      const namedQuarantined = unmatched.filter((selector) => unmatchedSelectors([selector], quarantined).length === 0);
      if (missing.length > 0) namedFailure = zeroTestLine(missing, true);
      if (namedQuarantined.length > 0 && watchResult !== undefined) {
        const failed = watchResult.summary ? runFailures(watchResult.summary) : undefined;
        const failedIds = failed && "ids" in failed ? failed.ids.map((id) => `${BUNDLE}/${id}`) : undefined;
        const failedNamed = failedIds === undefined
          ? (watchResult.code === 0 ? [] : namedQuarantined)
          : namedQuarantined.filter((selector) => unmatchedSelectors([selector], failedIds).length === 0);
        if (failedNamed.length > 0) {
          console.log(`[unit-shards] named quarantined test failed in the non-blocking quarantine run: ${failedNamed.join(", ")}`);
        }
      }
    }
    if (namedFailure !== undefined) console.log(`[unit-shards] ${namedFailure}`);
  }
  const failingInOrder = byShard(failing);
  // The last full run's results (a selected run does not overwrite them).
  if (full) {
    const ran = results.reduce((sum, result) => sum + executedCount(result.summary), 0);
    writeFileSync(join(appleDir, ".build", UNIT_RUN_RECORD), `${JSON.stringify({ head: headOf(appleDir), at: new Date().toISOString(), ran, failed: failingInOrder, summaries }, null, 1)}\n`);
  }
  const flakyInOrder = byShard(flaky);
  const total = results.reduce((sum, result) => sum + result.tests, 0);
  const longest = Math.max(...results.map((r) => r.seconds));
  const outcome = `${verdict(testFailures, infraFailures, unreadable, hung)}: ${total} tests in ${shards} shards${unreadable.length > 0 ? ` (${unreadable.length} with an unreadable result)` : ""}, longest ${longest}s`;
  console.log(`[unit-shards] ${outcome}`);
  const { budgets, warnings } = loadBudgets();
  const budget = budgetVerdict(LANE, { wall: wall(), longestShard: longest }, budgets);
  for (const warning of warnings) console.log(`[unit-shards] ${warning}`);
  console.log(`[unit-shards] ${budget.line}`);
  if (budget.warning) console.log(`[unit-shards] ${budget.warning}`);
  // Shards that end far apart mean the recorded timings no longer describe the suite.
  const mean = results.reduce((sum, result) => sum + result.seconds, 0) / results.length;
  if (hung.length === 0 && results.length > 1 && longest > mean * UNEVEN_SHARDS_RATIO) {
    console.log(`[unit-shards] shards ended unevenly (longest ${longest}s, mean ${Math.round(mean)}s): the timings in ${weightsPath} are stale; the next green full app run records fresh ones`);
  }
  // A red run hides nothing: its failures are printed above.
  if (testFailures.length + infraFailures.length === 0 && namedFailure === undefined) {
    console.log(`[unit-shards] ${hiddenFlakesLine(flakyInOrder.map((id) => ({ id, lane: LANE })))}`);
    // A recording that fails leaves the old weights in place; it never turns a green run red.
    // Only a full run's timings describe the suite; a selected run never rewrites them.
    if (full && argv.includes("--keep-timings")) {
      await recordRun(summaries, join(oppiDir(appleDir), LOCAL_WEIGHTS), shards).catch((error) =>
        console.log(`[unit-shards] shard timings not recorded: ${error instanceof Error ? error.message : String(error)}`));
    }
    return 0;
  }
  if (testFailures.length === 0 && infraFailures.length > 0 && settled.every((shard) => shard.ok || noSimulator(shard.result, readFileSync(shard.result.output, "utf8")))) {
    console.log(`[unit-shards] no working simulator for ${infraFailures.join(", ")}: ${settled.find((shard) => shard.infra)!.infra}`);
    return NO_SIMULATOR;
  }
  return red(failingInOrder, [...byShard(redOutput), ...(namedFailure ? [namedFailure] : []), outcome].join("\n"));
}

/** The `xcresulttool get test-results tests` JSON of a finished run, read without blocking so the runs read in parallel. */
async function testsJsonOf(summary: string): Promise<string> {
  const xcresult = xcresultOf(summary);
  if ("reason" in xcresult) throw new Error(`cannot record ${summary}: ${xcresult.reason}`);
  const tool = spawn("xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", xcresult.path], { stdio: ["ignore", "pipe", "pipe"] });
  const chunks: Buffer[] = [];
  const stderr: Buffer[] = [];
  let bytes = 0;
  let tooLarge = false;
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    tool.kill("SIGKILL");
  }, XCRESULT_TIMEOUT_MS);
  tool.stdout.on("data", (chunk: Buffer) => {
    bytes += chunk.length;
    if (bytes > XCRESULT_MAX_BYTES) {
      tooLarge = true;
      tool.kill("SIGKILL");
      return;
    }
    chunks.push(chunk);
  });
  tool.stderr.on("data", (chunk: Buffer) => stderr.push(chunk));
  const outcome = await new Promise<{ code: number | null; signal: NodeJS.Signals | null } | { error: Error }>((resolve) => {
    tool.on("error", (error) => resolve({ error }));
    tool.on("close", (code, signal) => resolve({ code, signal }));
  });
  clearTimeout(timer);
  if ("error" in outcome) throw new Error(`cannot record ${summary}: xcresulttool did not finish: ${outcome.error.message}`);
  if (timedOut) throw new Error(`cannot record ${summary}: xcresulttool timed out after ${XCRESULT_TIMEOUT_MS / 1000}s`);
  if (tooLarge) throw new Error(`cannot record ${summary}: xcresulttool output exceeded ${XCRESULT_MAX_BYTES} bytes`);
  if (outcome.code !== 0) {
    const detail = Buffer.concat(stderr).toString("utf8").trim().split("\n").slice(-3).join(" | ");
    throw new Error(`cannot record ${summary}: xcresulttool ${outcome.signal ? `killed by ${outcome.signal}` : `exit ${outcome.code}`}${detail ? `: ${detail}` : ""}`);
  }
  return Buffer.concat(chunks).toString("utf8");
}

/**
 * Write the type timings of a full run (the sim-pool summaries of its shards and quarantine watch run)
 * to `target`, replacing it whole (a temporary file renamed over it, so a reader never sees half), and
 * print what the old and the new weights make of this run's types.
 */
async function recordRun(summaries: string[], target: string, shards: number): Promise<void> {
  const testsJsons = await Promise.all(summaries.map(testsJsonOf));
  const types = loadTypes();
  const weights = recordWeights(testsJsons, types);
  const old: Record<string, number> = existsSync(target) ? JSON.parse(readFileSync(target, "utf8")) : {};
  const tmp = `${target}.tmp.${process.pid}`;
  try {
    writeFileSync(tmp, `${JSON.stringify(Object.fromEntries(Object.entries(weights).sort()), null, 1)}\n`);
    renameSync(tmp, target);
  } catch (error) {
    rmSync(tmp, { force: true });
    throw error;
  }
  console.log(`[unit-shards] recorded ${Object.keys(weights).length} type timings (${Math.round(sumOf(weights))}s, was ${Math.round(sumOf(old))}s) from ${testsJsons.length} runs in ${target}`);
  // Shard seconds in this run's own timings, split by the old and by the new weights.
  for (const [name, used] of [["old weights", old], ["new weights", weights]] as const) {
    const totals = partition(types, used, shards).map((part) => Math.round(sumOf(Object.fromEntries(part.map((type) => [type.name, weights[type.name] ?? type.tests * TEST_SECONDS])))));
    console.log(`[unit-shards] ${shards} shards by the ${name}: ${totals.join("s, ")}s (longest ${Math.max(...totals)}s)`);
  }
}

/**
 * Rerun a failed shard's failing tests once on the same products. A test that passes on the
 * rerun is a flake, and the rerun ledger counts the gates (heads) it flaked in. Its first flake does
 * not block; a flake in a second gate does: the lane stays red until the test is fixed or has a
 * quarantine entry (dev/testing/quarantine.json, which the blocking run skips). Crashes, unreadable
 * results, or more than RERUN_LIMIT failures stay red. `failing` and `flaky` are full `OppiTests/...` ids.
 */
async function rerunFailures(result: ShardResult, xctestrun: string, outDir: string, cap: number): Promise<{ ok: boolean; failing: string[]; flaky: string[] }> {
  const failures = runFailures(result.summary);
  if ("reason" in failures) {
    console.log(`[unit-shards] ${result.label}: no rerun (failures unreadable: ${failures.reason})`);
    return { ok: false, failing: [], flaky: [] };
  }
  const ids = failures.ids;
  if (ids.length === 0 || ids.length > RERUN_LIMIT) {
    console.log(`[unit-shards] ${result.label}: no rerun (${ids.length} failed tests)`);
    return { ok: false, failing: ids.map((id) => `${BUNDLE}/${id}`), flaky: [] };
  }
  const rerun = await runShard(result.index, xctestrun, ids.map((id) => `-only-testing:${BUNDLE}/${id}`), outDir, `${result.label}-rerun`, process.env, false, cap);
  const ok = rerun.code === 0 && rerun.tests >= ids.length;
  console.log(`[unit-shards] ${result.label} rerun of ${ids.length} failed tests: ${ok ? "PASS" : "FAIL"} output=${rerun.output}`);
  // A red rerun names what failed again; when it names nothing (unreadable, or it died), every rerun test failed.
  const again = ok ? undefined : runFailures(rerun.summary);
  const stillRed = new Set(again === undefined ? [] : "ids" in again && again.ids.length > 0 ? again.ids : ids);
  const failing: string[] = [];
  const flaky: string[] = [];
  for (const id of ids) {
    const full = `${BUNDLE}/${id}`;
    const outcome = stillRed.has(id) ? "failed" : "flaky";
    const gates = recordRerun(appleDir, { id: full, lane: LANE, profile: profile(), outcome });
    if (outcome === "failed") {
      failing.push(full);
      continue;
    }
    if (gates >= 2) {
      failing.push(full);
      console.log(`[unit-shards] FLAKY AGAIN ${full}: failed, then passed on rerun, and has flaked in ${gates} gates; a repeat flake fails the lane until the test is fixed or quarantined in dev/testing/quarantine.json with an owner, an expiry, and a backlog key`);
      continue;
    }
    flaky.push(full);
    console.log(`[unit-shards] FLAKY ${full}: failed, then passed on rerun (flaked in 1 gate; a second gate it flakes in fails the lane)`);
  }
  return { ok: ok && failing.length === 0, failing, flaky };
}

if (import.meta.main) {
  process.exit(await main(process.argv.slice(2)));
}
