#!/usr/bin/env bun
// What a gate lane reports besides its exit code, shared by scripts/batch-gate.ts, the pre-push hook,
// and clients/apple/scripts/{unit,ui}-shards.ts:
//
// - the rerun ledger `$(git rev-parse --git-common-dir)/oppi/test-flakes.jsonl`: one row per test a
//   lane reran, `{id, lane, profile, head, at, outcome}`, outcome `flaky` (passed on the rerun, so the
//   lane passed) or `failed` (failed again);
// - the red-lane ledger `$(git rev-parse --git-common-dir)/oppi/land-queue/red-lanes.jsonl`: one row per
//   lane that failed in a land-queue batch, with a cause guessed from the lane's output
//   (`cause_guess`), left for a person to confirm (`cause_confirmed`), and the
//   folder its logs were copied to (`logs`, `<git common dir>/oppi/land-queue/red-logs/<batch>/<lane>/`),
//   which outlives the queue's reused scratch worktree;
// - lane time budgets (dev/testing/lane-budgets.json): over budget is a warning, never a failure.
//
//   bun scripts/gate-report.ts budget <lane> <wall seconds>
//   bun scripts/gate-report.ts red-lane --lane <lane> --exit <code> [--seconds N] [--log <file>] [--tests-file <json>]
//   bun scripts/gate-report.ts named-server --report <json> <file>...
//   bun scripts/gate-report.ts server-rerun --server-dir <dir> --report <json> --log <file> [--failed-out <json>]
//   bun scripts/gate-report.ts failed-tests <log>
//
// The CLI is for the pre-push hook's bash lanes; `red-lane` records nothing outside a land-queue
// batch (LAND_QUEUE_BATCH unset), so a developer's own push never writes the queue's ledger.
import { spawnSync } from "node:child_process";
import { appendFileSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = join(dirname(fileURLToPath(import.meta.url)), "..");
export const BUDGETS_PATH = join(repoRoot, "dev", "testing", "lane-budgets.json");
const BUDGETS_DOC = "dev/testing/lane-budgets.json";

function git(cwd: string, args: string[]): string | undefined {
  const run = spawnSync("git", args, { cwd, encoding: "utf8" });
  return run.status === 0 ? run.stdout.trim() : undefined;
}

/** `<git common dir>/oppi`: shared by every worktree, so a row outlives the batch worktree that wrote it. */
export function oppiDir(cwd: string): string {
  const common = git(cwd, ["rev-parse", "--git-common-dir"]);
  if (!common) throw new Error(`not a git checkout: ${cwd}`);
  return join(resolve(cwd, common), "oppi");
}

export const headOf = (cwd: string): string => git(cwd, ["rev-parse", "HEAD"]) ?? "unknown";

const ANSI = /\x1b\[[0-9;]*m/g;

// ── Rerun ledger ──

/** `flaky`: failed, then passed on the lane's one rerun; `failed`: failed the rerun too. */
export type RerunOutcome = "flaky" | "failed";
export type FlakeRow = { id: string; lane: string; profile: string | null; head: string; at: string; outcome: RerunOutcome };

function flakesPath(cwd: string): string {
  return join(oppiDir(cwd), "test-flakes.jsonl");
}

/** Rows written before lanes and outcomes were recorded came from the unit shards' pass-on-rerun. */
export function parseFlakes(text: string): FlakeRow[] {
  return text.split("\n").filter(Boolean).flatMap((line) => {
    try {
      return [{ lane: "unit-full", profile: "iphone", outcome: "flaky" as const, ...(JSON.parse(line) as Partial<FlakeRow>) } as FlakeRow];
    } catch {
      return [];
    }
  });
}

function readFlakes(cwd: string): FlakeRow[] {
  const path = flakesPath(cwd);
  return existsSync(path) ? parseFlakes(readFileSync(path, "utf8")) : [];
}

const isCheckout = (cwd: string) => git(cwd, ["rev-parse", "--git-common-dir"]) !== undefined;

/** Gates (distinct heads) in which the test passed only on its rerun. */
export function flakedGates(rows: FlakeRow[], id: string): number {
  return new Set(rows.filter((row) => row.id === id && row.outcome === "flaky").map((row) => row.head)).size;
}

/** Append one rerun outcome at the checkout's HEAD; returns the gates this test has flaked in. */
export function recordRerun(cwd: string, row: Pick<FlakeRow, "id" | "lane" | "profile" | "outcome">, now = new Date()): number {
  const dir = oppiDir(cwd);
  mkdirSync(dir, { recursive: true });
  const full: FlakeRow = { id: row.id, lane: row.lane, profile: row.profile, head: headOf(cwd), at: now.toISOString(), outcome: row.outcome };
  appendFileSync(join(dir, "test-flakes.jsonl"), `${JSON.stringify(full)}\n`);
  return flakedGates(readFlakes(cwd), row.id);
}

/** Tests that passed only on a rerun at `head`, one per test and lane: every lane of one gate writes the same head. */
export function flakesAt(rows: FlakeRow[], head: string): FlakeRow[] {
  const seen = new Map<string, FlakeRow>();
  for (const row of rows) {
    if (row.head === head && row.outcome === "flaky") seen.set(`${row.lane}\0${row.id}`, row);
  }
  return [...seen.values()];
}

/** A directory outside any git checkout has no ledger, so no flakes. */
export const flakesAtHead = (cwd: string): FlakeRow[] => (isCheckout(cwd) ? flakesAt(readFlakes(cwd), headOf(cwd)) : []);

/** The summary line that keeps a rerun's pass from hiding the flake. */
export function hiddenFlakesLine(rows: Pick<FlakeRow, "id" | "lane">[]): string {
  if (rows.length === 0) return "no flakes hidden by rerun";
  return `${rows.length} flake${rows.length === 1 ? "" : "s"} hidden by rerun: ${rows.map((row) => `${row.id} (${row.lane})`).join(", ")}`;
}

// ── XCTest results in a sim-pool log ──

/** `<Bundle>/<Class>/<test>` of every XCTest case the log reports failed, in log order. */
export function failedXCTestCases(logText: string): string[] {
  const ids = [...logText.matchAll(/^Test Case '-\[(\w+)\.(\w+) (\w+)\]' failed \(/gm)].map((match) => `${match[1]}/${match[2]}/${match[3]}`);
  return [...new Set(ids)];
}

/** `<Bundle>/<Class>/<test>` of every XCTest case the log reports passed or skipped. */
export function passedXCTestCases(logText: string): Set<string> {
  return new Set([...logText.matchAll(/^Test Case '-\[(\w+)\.(\w+) (\w+)\]' (?:passed|skipped) \(/gm)].map((match) => `${match[1]}/${match[2]}/${match[3]}`));
}

/** Seconds of each XCTest case that finished, passed or failed. */
export function xctestCaseSeconds(logText: string): number[] {
  return [...logText.matchAll(/^Test Case '-\[\w+\.\w+ \w+\]' (?:passed|failed) \(([0-9.]+) seconds\)/gm)].map((match) => Number(match[1]));
}

/** The run reached XCTest's top-level result, so every selected test ran (a crashed runner never prints it). */
export function xctestRunFinished(logText: string): boolean {
  return /^Test Suite '(?:All tests|Selected tests)' (?:passed|failed) at .+\r?\n[ \t]+Executed [0-9]+ tests?/m.test(logText);
}

/** UI and E2E tests cost 30-250 s each: a run with more failures than this is broken, not flaky. */
export const XCTEST_RERUN_LIMIT = 5;

/** The failed tests of a finished XCTest run to rerun once, or why there is no rerun. */
export function xctestRerun(logText: string, limit = XCTEST_RERUN_LIMIT): { ids: string[] } | { reason: string } {
  if (!xctestRunFinished(logText)) return { reason: "the run did not reach its test summary, so some tests may not have run" };
  const ids = failedXCTestCases(logText);
  if (ids.length === 0) return { reason: "no test case failed (the run failed outside a test)" };
  if (ids.length > limit) return { reason: `${ids.length} failed tests, more than the rerun limit of ${limit}` };
  return { ids };
}

/** The log a sim-pool summary artifact names, or "" when it cannot be read. */
export function logOfSummary(summary: string | undefined): string {
  if (!summary || !existsSync(summary)) return "";
  try {
    const log = JSON.parse(readFileSync(summary, "utf8")).log_path as string | undefined;
    return log && existsSync(log) ? readFileSync(log, "utf8") : "";
  } catch {
    return "";
  }
}

/** The last `Artifact: <summary>` a sim-pool run printed in `output`. */
export const lastArtifact = (output: string): string | undefined => [...output.matchAll(/^(?:\[sim-pool\] )?Artifact: (.+)$/gm)].at(-1)?.[1];

// ── Vitest results and single-test rerun ──
/** Same cap as UI/E2E: more than this many Vitest failures in one run is broken, not flaky. */
export const VITEST_RERUN_LIMIT = 5;

export type VitestAssertionResult = {
  ancestorTitles?: string[];
  title?: string;
  fullName?: string;
  status?: string;
};

export type VitestFileResult = {
  name?: string;
  status?: string;
  message?: string;
  assertionResults?: VitestAssertionResult[];
};

export type VitestJsonReport = {
  success?: boolean;
  numFailedTests?: number;
  testResults?: VitestFileResult[];
};

export type VitestTestRef = {
  /** Test file relative to `server/`, e.g. `tests/foo.test.ts`. */
  file: string;
  /** Full test name with ` > ` separators, matching Vitest's `fullTestName` / `-t`. */
  fullTestName: string;
  /** Rerun ledger and red-lane test id: `server/<file> > <fullTestName>`. */
  id: string;
};

function realpathOrResolve(path: string): string {
  try {
    return realpathSync.native(path);
  } catch {
    return resolve(path);
  }
}

export function relativeServerFile(filePath: string, serverDir: string): string {
  if (!isAbsolute(filePath)) return filePath.split(sep).join("/");
  const realBase = realpathOrResolve(serverDir);
  const rawBase = resolve(serverDir);
  const realFile = realpathOrResolve(filePath);
  const base = realFile.startsWith(`${realBase}${sep}`) || realFile === realBase
    ? realBase
    : realFile.startsWith(`${rawBase}${sep}`) || realFile === rawBase
      ? rawBase
      : realBase;
  return relative(base, realFile).split(sep).join("/");
}

/** Vitest's `fullTestName` (`createTaskName`), which `-t` matches against (unlike Jest's space-joined `fullName`). */
export function vitestFullTestName(assertion: Pick<VitestAssertionResult, "ancestorTitles" | "title">): string {
  return [...(assertion.ancestorTitles ?? []), ...(assertion.title !== undefined ? [assertion.title] : [])].join(" > ");
}

const escapeRegExp = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** Exact anchored regex for Vitest `-t` matching only these `fullTestName` values. */
export function vitestNamePattern(fullTestNames: string[]): string {
  return `^(?:${fullTestNames.map(escapeRegExp).join("|")})$`;
}

/** Vitest reported unhandled errors outside individual test assertions. */
export function hasVitestUnhandledErrors(logText: string): boolean {
  const clean = logText.replace(ANSI, "");
  return /^\s*Errors\s+\d+ error/m.test(clean) || /Vitest caught \d+ unhandled error/m.test(clean);
}

export function readVitestReport(path: string): VitestJsonReport | undefined {
  if (!existsSync(path)) return undefined;
  try {
    return JSON.parse(readFileSync(path, "utf8")) as VitestJsonReport;
  } catch {
    return undefined;
  }
}

/** Named server test files whose report row has no passed or failed assertion. */
export function missingNamedServerFiles(report: VitestJsonReport | undefined, wanted: readonly string[]): string[] {
  const rows = Array.isArray(report?.testResults) ? report.testResults : [];
  return wanted.filter((file) => {
    const row = rows.find((candidate) => {
      const name = typeof candidate.name === "string" ? candidate.name.replace(/\\/g, "/") : "";
      return name.endsWith(`/${file}`) || name === file;
    });
    return !row || !(row.assertionResults ?? []).some((a) => a.status === "passed" || a.status === "failed");
  });
}

/** Failed tests of a finished Vitest run eligible for a single rerun, or why no rerun runs. */
export function vitestRerunCandidates(
  report: VitestJsonReport | undefined,
  logText: string,
  serverDir: string,
  limit = VITEST_RERUN_LIMIT,
): { tests: VitestTestRef[] } | { reason: string } {
  if (!report || !Array.isArray(report.testResults)) {
    return { reason: "Vitest wrote no readable JSON report, so some tests may not have run" };
  }
  if (hasVitestUnhandledErrors(logText)) {
    return { reason: "Vitest reported unhandled errors outside test failures" };
  }
  const seen = new Set<string>();
  const tests: VitestTestRef[] = [];
  for (const fileResult of report.testResults) {
    if (fileResult.status !== "failed") continue;
    const file = fileResult.name ? relativeServerFile(fileResult.name, serverDir) : "(unknown)";
    if (fileResult.message && fileResult.message.trim() !== "") {
      const firstLine = fileResult.message.trim().split("\n")[0].slice(0, 120);
      return { reason: `suite-level failure in ${file}: ${firstLine}` };
    }
    const failedAssertions = (fileResult.assertionResults ?? []).filter((a) => a.status === "failed");
    if (failedAssertions.length === 0) {
      return { reason: `file failed outside any test case (${file})` };
    }
    for (const assertion of failedAssertions) {
      const fullTestName = vitestFullTestName(assertion);
      if (!fullTestName) return { reason: `unnamed failed test in ${file}` };
      const id = `server/${file} > ${fullTestName}`;
      if (seen.has(id)) continue;
      seen.add(id);
      tests.push({ file, fullTestName, id });
    }
  }
  if (tests.length === 0) {
    return { reason: "no test case failed (the run failed outside a test)" };
  }
  if (tests.length > limit) {
    return { reason: `${tests.length} failed tests, more than the rerun limit of ${limit}` };
  }
  return { tests };
}

/**
 * Evaluate one file's Vitest rerun against its expected tests. Every expected test must actually
 * execute and pass (skipped or missing tests stay failed); a non-zero exit when all expected tests
 * passed means the file failed outside them (hook/teardown/crash), so none is cleared.
 */
export function evaluateVitestFileRerun(
  report: VitestJsonReport | undefined,
  exitCode: number,
  logText: string,
  serverDir: string,
  expected: VitestTestRef[],
): { passed: Set<string>; failed: Set<string> } {
  const allFailed = () => ({ passed: new Set<string>(), failed: new Set(expected.map((t) => t.id)) });
  if (!report || !Array.isArray(report.testResults) || hasVitestUnhandledErrors(logText)) return allFailed();
  const byFile = new Map<string, VitestFileResult>();
  for (const fileResult of report.testResults) {
    if (fileResult.name) byFile.set(relativeServerFile(fileResult.name, serverDir), fileResult);
  }
  const passed = new Set<string>();
  const failed = new Set<string>();
  for (const test of expected) {
    const fileResult = byFile.get(test.file);
    if (!fileResult || (fileResult.message && fileResult.message.trim() !== "")) {
      failed.add(test.id);
      continue;
    }
    const matches = (fileResult.assertionResults ?? []).filter((a) => vitestFullTestName(a) === test.fullTestName);
    if (matches.length > 0 && matches.every((a) => a.status === "passed")) passed.add(test.id);
    else failed.add(test.id);
  }
  if (exitCode !== 0 && failed.size === 0) return allFailed();
  return { passed, failed };
}

export type VitestFileRunner = (
  file: string,
  pattern: string,
  reportPath: string,
) => { exitCode: number; output: string };

export type VitestRerunResult = {
  cleared: boolean;
  rerunAttempted: boolean;
  failing: string[];
  flaky: string[];
  lines: string[];
  clearedFiles: string[];
};

/**
 * Rerun a failed Vitest run's failing tests once (at most `limit`, default 5), grouped by file,
 * log every outcome to `test-flakes.jsonl`, and fail on 2-head repeat flakes (same ratchet as
 * Apple's `unit-shards.ts`).
 */
export function rerunVitestFailures(input: {
  cwd: string;
  serverDir: string;
  lane?: string;
  report: VitestJsonReport | undefined;
  logText: string;
  limit?: number;
  runner?: VitestFileRunner;
  now?: Date;
}): VitestRerunResult {
  const lane = input.lane ?? "server-bun";
  const lines: string[] = [];
  const candidates = vitestRerunCandidates(input.report, input.logText, input.serverDir, input.limit ?? VITEST_RERUN_LIMIT);
  if ("reason" in candidates) {
    lines.push(`no rerun (${candidates.reason})`);
    return { cleared: false, rerunAttempted: false, failing: [], flaky: [], lines, clearedFiles: [] };
  }
  const tests = candidates.tests;
  lines.push(`rerunning ${tests.length} failed test${tests.length === 1 ? "" : "s"} once: ${tests.map((t) => t.id).join(", ")}`);
  const byFile = new Map<string, VitestTestRef[]>();
  for (const test of tests) {
    const list = byFile.get(test.file) ?? [];
    list.push(test);
    byFile.set(test.file, list);
  }
  const defaultRunner: VitestFileRunner = (file, pattern, reportPath) => {
    const run = spawnSync(
      "bun",
      ["--bun", "node_modules/vitest/vitest.mjs", "run", file, "-t", pattern, "--reporter=dot", "--reporter=json", `--outputFile=${reportPath}`, "--silent=passed-only"],
      { cwd: input.serverDir, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 },
    );
    return { exitCode: run.status ?? (run.signal ? 128 : 1), output: `${run.stdout ?? ""}${run.stderr ?? ""}` };
  };
  const runFile = input.runner ?? defaultRunner;
  const passedIds = new Set<string>();
  const clearedFiles: string[] = [];
  const tempDir = mkdtempSync(join(tmpdir(), "oppi-vitest-rerun-"));
  try {
    let index = 0;
    for (const [file, fileTests] of byFile) {
      index += 1;
      const reportPath = join(tempDir, `rerun-${index}.json`);
      const pattern = vitestNamePattern(fileTests.map((t) => t.fullTestName));
      const run = runFile(file, pattern, reportPath);
      const rerunReport = readVitestReport(reportPath);
      const verdict = evaluateVitestFileRerun(rerunReport, run.exitCode, run.output, input.serverDir, fileTests);
      for (const id of verdict.passed) passedIds.add(id);
      if (verdict.failed.size === 0 && verdict.passed.size === fileTests.length) clearedFiles.push(file);
    }
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
  const failing: string[] = [];
  const flaky: string[] = [];
  for (const test of tests) {
    const outcome: RerunOutcome = passedIds.has(test.id) ? "flaky" : "failed";
    const gates = recordRerun(input.cwd, { id: test.id, lane, profile: null, outcome }, input.now);
    if (outcome === "failed") {
      failing.push(test.id);
      lines.push(`FAILED ${test.id}: failed again on rerun`);
      continue;
    }
    if (gates >= 2) {
      failing.push(test.id);
      lines.push(`FLAKY AGAIN ${test.id}: failed, then passed on rerun, and has flaked in ${gates} gates; a repeat flake fails the lane until the test is fixed`);
      continue;
    }
    flaky.push(test.id);
    lines.push(`FLAKY ${test.id}: failed, then passed on rerun (flaked in 1 gate; a second gate it flakes in fails the lane)`);
  }
  const cleared = failing.length === 0;
  if (cleared) lines.push(hiddenFlakesLine(flaky.map((id) => ({ id, lane }))));
  return { cleared, rerunAttempted: true, failing, flaky, lines, clearedFiles };
}

// ── Zero-test runs ──

/** Named selectors, at most `cap` of them. */
export function listSelectors(selectors: string[], cap = 5): string {
  const shown = selectors.slice(0, cap).join(", ");
  return selectors.length > cap ? `${shown} (+${selectors.length - cap} more)` : shown;
}

/**
 * The line a lane prints when it ran zero tests for the selectors it was given. `matchedNothing`:
 * the run finished (exit 0, or a test summary that counted zero), so the selector itself matched
 * no test; otherwise the run stopped before any test, and the lane's other output says why.
 */
export function zeroTestLine(selectors: string[], matchedNothing: boolean): string {
  return `zero tests ran for ${listSelectors(selectors)}${matchedNothing ? ": no test matches the selector (see dev/testing/apple.md#gotchas)" : ""}`;
}

// ── Failing tests and the cause of a red lane ──

/** A bun test result line that is not a failure (`(pass) <name> [1.23ms]`, a gate prefixes them with its lane): an outcome, not a cause. */
const BUN_NON_FAIL_RESULT = /^\s*(?:\[[\w-]+\] )?\((?:pass|skip|todo)\) /;

/**
 * Test ids a lane's output names as failing: the shard runners' `FAILED <id>` lines (the tests that
 * stayed red after their rerun), Vitest `FAIL <file> > <test>` lines, including a test file that
 * failed to load (`FAIL <file> [ <file> ]`), bun test `(fail) <name>` lines, and E2E's
 * `✘ OppiE2ETests/<Class>/<test>(): ...` summary lines (XCTest case lines and other targets' `✘`
 * summaries are not read here: a shard's output tail repeats first-run failures that its rerun may
 * have cleared, so XCTest failures come from a run's own sim-pool log (failedXCTestCases)).
 */
export function failedTestsInOutput(output: string): string[] {
  const text = output.replace(ANSI, "");
  const ids = [
    ...[...text.matchAll(/^\[(?:unit|ui)-shards\] FAILED (\S+)$/gm)].map((match) => match[1]),
    ...[...text.matchAll(/^ FAIL +(\S+\.test\.ts(?: > .+?)?)(?: \[[^\]]*\])?\s*$/gm)].map((match) => `server/${match[1]}`),
    // `(fail) <file> > <group> > <test> [1.23ms]`, which a gate prefixes with its lane (`[pre-push] `).
    ...[...text.matchAll(/^\s*(?:\[[\w-]+\] )?\(fail\) (.+?)(?: \[\d+(?:\.\d+)?ms\])?\s*$/gm)].map((match) => match[1]),
    // `✘ OppiE2ETests/<Class>/<test>(): <message>` from e2e.sh's failure summary.
    ...[...text.matchAll(/^✘ (OppiE2ETests\/[^\s:()]+)(?:\(\))?(?::|$)/gm)].map((match) => match[1]),
  ];
  return [...new Set(ids)];
}

export type Cause = "selector" | "compile" | "test-failure" | "infra" | "quarantine" | "unknown";

/**
 * First match wins: the tests themselves never ran, or their run is void, so nothing else in the output
 * explains the lane. A lost build volume (sim-pool, build-root.ts) takes every build on it down at once,
 * with compile errors and failed tests that are its echo, not the change's. So does a full build disk, and
 * the compile cache it leaves half-written (CAS entries whose results are missing or truncated).
 */
const NO_TESTS_RAN: [Cause, RegExp][] = [
  ["infra", /build volume (?:lost|missing):|[Nn]o space left on device|CAS error encountered|unexpected output schema for cached result/],
  ["selector", /no test matches the selector|unknown --test|unknown profile|declares no (?:type|test)|ambiguous --test|No test files? found|unknown test suites?: /],
  ["quarantine", /quarantine (?:expired|entry)/],
];

/**
 * First match wins, once a named failing test has been ruled out: the tests ran and this is why.
 * A structured log record (`"level":"warn"`, `"event":"server_update.install_failed"`) can quote
 * a compiler error from a fixture or a failed probe; only the lane's own compiler output counts.
 */
const CAUSE_SIGNALS: [Cause, RegExp][] = [
  ["compile", /^(?!.*"(?:level|event)"\s*:\s*").*?(?:\.swift:[0-9]+:[0-9]+: error:|Compiler\/linker errors|\*\* (?:TEST )?BUILD FAILED \*\*|error TS[0-9]+:|\] build failed \(exit)/],
  ["infra", /busy or quarantined|slots? \(slots [^)]*\) busy|hang detected|stalled before opening|INFRASTRUCTURE|[Uu]nable to boot|failed to boot|could not start|Test runner never began|Lost connection to the test|EADDRINUSE|server (?:failed|did not start)|no tests ran/],
  ["test-failure", /^Test Case '.+' failed|^✘ Test |^ FAIL |test failures in|Issue recorded/m],
];

/**
 * A guess at why a lane failed, from its output: the cause class and the line that suggested it.
 *
 * A lane that names failing tests ran them, so its FAIL lines outrank compile and infrastructure
 * lines its own output can carry: a test fixture logged `server_update.install_failed` with an
 * `error TS2322` string while the build was fine, and an infrastructure line can come from a shard
 * a rerun cleared. Only a selector or quarantine line, which says the tests never ran at all, still
 * wins over a named test.
 */
export function guessCause(output: string, failedTests: string[]): { cause: Cause; evidence: string | null } {
  // A test's name is not a cause: a passing test named "an unknown profile in a scope is an error"
  // matched the selector signal and outranked the one test that actually failed.
  const lines = output.replace(ANSI, "").split("\n").filter((text) => !BUN_NON_FAIL_RESULT.test(text));
  for (const [cause, signal] of failedTests.length > 0 ? NO_TESTS_RAN : [...NO_TESTS_RAN, ...CAUSE_SIGNALS]) {
    const line = lines.find((text) => signal.test(text));
    if (line !== undefined) return { cause, evidence: line.trim().slice(0, 240) };
  }
  return failedTests.length > 0 ? { cause: "test-failure", evidence: failedTests[0] } : { cause: "unknown", evidence: null };
}

// ── Is a run without a verdict red? ──

/**
 * First Swift runtime crash line in an xcodebuild log. The runtime prints `<file>:<line>: Fatal error:
 * <message>` (location optional) and the simulator log relays it behind an os_log prefix,
 * `<date> <time> <process>[<pid>:<tid>] `. The whole line must have that shape, so app log lines
 * (`Dictation error (fatal=true): STT crashed`) and test names or log text that merely quote a
 * crash never match.
 */
export function hostCrashLine(logText: string): string | undefined {
  return logText.split("\n").find((line) => /^(?:\d{4}-\d{2}-\d{2} \S+ \S+\[\d+:\d+\] )?(?:\S+:\d+: )?Fatal error: \S/.test(line));
}

/** What a sim-pool test log shows to be the change's fault: failed tests, else the crash of the test host. */
export function redInLog(log: string): string[] {
  const swift = [...log.matchAll(/✘ Test (?!run with )("[^"]*"|\S+) (?:recorded an issue|failed after)/g)].map((match) => match[1]!);
  const tests = [...new Set([...failedXCTestCases(log), ...swift])];
  const crash = tests.length === 0 ? hostCrashLine(log) : undefined;
  return crash ? [crash] : tests;
}

/** The test logs a sim-pool run's output names, one for each attempt. */
export const runLogs = (output: string): string[] => [...output.matchAll(/^\[sim-pool\] (?:Log|Retry \d+\/\d+ — log): (.+)$/gm)].map((match) => match[1]!);

/** A shard runner prints this for each failure as soon as a shard's log shows it. */
export const failingLine = (runner: string, label: string, what: string) => `[${runner}] ${label}: failing: ${what}`;

/**
 * What makes a run red although it has no verdict: it was stopped at its limit, lost its simulator, or ended while the
 * screen locked. Asked before anything is called NOT RUN, and it wins. `output` is a sim-pool run's (its logs are read)
 * or a shard runner's: named FAILED, failing in a shard that has not passed or passed its rerun, or a selector or
 * quarantine entry that cannot stand. Empty when nothing speaks against the change.
 */
export function redInRun(output: string): string[] {
  const named = failedTestsInOutput(output);
  if (named.length > 0) return named;
  const failing = [...output.matchAll(/^\[((?:unit|ui)-shards)\] shard-(\d+): failing: (.+)$/gm)]
    .filter(([, runner, shard]) => !new RegExp(`^\\[${runner}\\] shard(?:-${shard} rerun of .*| ${shard}/\\d+): PASS`, "m").test(output))
    .map((match) => match[3]!);
  const logged = runLogs(output).flatMap((path) => (existsSync(path) ? redInLog(readFileSync(path, "utf8")) : []));
  if (failing.length + logged.length > 0) return [...new Set([...failing, ...logged])];
  const { cause, evidence } = guessCause(output, []);
  return cause === "selector" || cause === "quarantine" ? [evidence!] : [];
}

export type RedLane = {
  at: string;
  batch: string;
  branches: string[];
  head: string;
  lane: string;
  profile: string | null;
  exit: number;
  seconds: number | null;
  tests: string[];
  /** Guessed from the lane's output; see cause_evidence. Not a finding. */
  cause_guess: Cause;
  cause_evidence: string | null;
  /** Set by a person once the cause is known: one of the Cause classes, or a short note. */
  cause_confirmed: null;
  /** Where keepLaneLogs copied the lane's logs and summaries; null when its output named none. */
  logs: string | null;
};

export const redLanesPath = (cwd: string): string => join(oppiDir(cwd), "land-queue", "red-lanes.jsonl");

/** Kept red-lane logs older than this are deleted when another red lane is kept. */
const KEPT_LOGS_DAYS = 14;
/** An absolute path to a log, shard output, or summary, as the runners print them and summaries hold them. */
const LOG_PATH = /\/[^\s'"`,;()[\]{}]+\.(?:log|out|json)\b/g;

/**
 * Copy the files a red lane's output names into `<oppi dir>/land-queue/red-logs/<batch>/<lane>/`, at
 * their path within the checkout, and return that folder (undefined when the output names none). A
 * land queue reuses its scratch worktree for the next batch, which deletes the sim-pool logs, shard
 * outputs, and summaries a red gate's log points to. Files a shard output or summary names (its
 * sim-pool log and summary, a summary's log) are kept too; logs are not read for more paths. Only
 * files inside the checkout are copied; xcresult bundles are not.
 */
export function keepLaneLogs(cwd: string, batch: string, lane: string, output: string, now = new Date()): string | undefined {
  const top = git(cwd, ["rev-parse", "--show-toplevel"]);
  if (!top) return undefined;
  // As the runners spell it: `.build` may be a link into a RAM-disk build root (OPPI_BUILD_ROOT), so a
  // named path is matched as written (normalized), against either spelling of the checkout.
  const checkouts = [...new Set([top, realpathSync.native(top)])].map((path) => `${path}/`);
  const root = join(oppiDir(cwd), "land-queue", "red-logs");
  const dest = join(root, batch.replace(/[^\w.-]/g, "_"), lane.replace(/[^\w.-]/g, "_"));
  const seen = new Set<string>();
  const pending = [...output.matchAll(LOG_PATH)].map((match) => match[0]);
  while (pending.length > 0) {
    const path = resolve(pending.shift()!);
    const checkout = checkouts.find((prefix) => path.startsWith(prefix));
    if (!checkout || seen.has(path) || !existsSync(path) || !statSync(path).isFile()) continue;
    seen.add(path);
    const copy = join(dest, path.slice(checkout.length));
    mkdirSync(dirname(copy), { recursive: true });
    copyFileSync(path, copy);
    if (!path.endsWith(".log")) pending.push(...[...readFileSync(path, "utf8").matchAll(LOG_PATH)].map((match) => match[0]));
  }
  if (seen.size === 0) return undefined;
  const cutoff = now.getTime() - KEPT_LOGS_DAYS * 86_400_000;
  for (const name of readdirSync(root)) {
    const old = join(root, name);
    if (statSync(old).mtimeMs < cutoff) rmSync(old, { recursive: true, force: true });
  }
  return dest;
}

/**
 * Append one red lane of the current land-queue batch (LAND_QUEUE_BATCH, LAND_QUEUE_BRANCHES), with a
 * cause guessed from `output`, and keep the logs it names (keepLaneLogs). Returns the ledger path, or
 * undefined outside a batch, and the kept logs' folder.
 */
export function recordRedLane(
  cwd: string,
  lane: { lane: string; profile: string | null; exit: number; seconds: number | null; tests: string[]; output: string },
  env: NodeJS.ProcessEnv = process.env,
  now = new Date(),
): { path: string | undefined; cause: Cause; evidence: string | null; logs?: string | null } {
  const { cause, evidence } = guessCause(lane.output, lane.tests);
  const batch = env.LAND_QUEUE_BATCH;
  if (!batch) return { path: undefined, cause, evidence };
  const record: RedLane = {
    at: now.toISOString(),
    batch,
    branches: (env.LAND_QUEUE_BRANCHES ?? "").split(",").filter(Boolean),
    head: headOf(cwd),
    lane: lane.lane,
    profile: lane.profile,
    exit: lane.exit,
    seconds: lane.seconds,
    tests: lane.tests,
    cause_guess: cause,
    cause_evidence: evidence,
    cause_confirmed: null,
    logs: keepLaneLogs(cwd, batch, lane.lane, lane.output, now) ?? null,
  };
  const path = redLanesPath(cwd);
  mkdirSync(dirname(path), { recursive: true });
  appendFileSync(path, `${JSON.stringify(record)}\n`);
  return { path, cause, evidence, logs: record.logs };
}

/** The summary line for a recorded (or, outside a batch, unrecorded) red lane. */
export function redLaneLine(lane: string, result: { path: string | undefined; cause: Cause; evidence: string | null; logs?: string | null }): string {
  const guess = `cause guess ${result.cause}${result.evidence ? ` (${result.evidence})` : ""}`;
  return `red lane ${lane}: ${guess}; ${result.path ? `recorded in ${result.path}` : "not recorded (no LAND_QUEUE_BATCH)"}${result.logs ? `; logs kept in ${result.logs}` : ""}`;
}

// ── Lane budgets ──

/** `longest-shard`: the slowest shard's seconds; `median-test`: the median seconds of one test; `wall`: the lane's wall time. */
export type Budget = { measure: "longest-shard" | "median-test" | "wall"; seconds: number };
export type Measured = { wall: number; longestShard?: number; medianTest?: number; tests?: number };

/**
 * The budgets in `path`, and a WARNING line for each entry (or the whole file) that cannot be read.
 * Budgets only ever warn: a broken file must not fail the lane that reads it after its tests ran.
 */
export function loadBudgets(path = BUDGETS_PATH): { budgets: Record<string, Budget>; warnings: string[] } {
  if (!existsSync(path)) return { budgets: {}, warnings: [] };
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    return { budgets: {}, warnings: [`WARNING lane budgets unreadable, no lane has a budget: ${path}: ${error instanceof Error ? error.message : String(error)}`] };
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    return { budgets: {}, warnings: [`WARNING lane budgets unreadable, no lane has a budget: ${path} must be an object of lanes`] };
  }
  const budgets: Record<string, Budget> = {};
  const warnings: string[] = [];
  for (const [lane, value] of Object.entries(parsed)) {
    const budget = (value ?? {}) as Partial<Budget>;
    if (!["longest-shard", "median-test", "wall"].includes(budget.measure ?? "") || typeof budget.seconds !== "number" || budget.seconds <= 0) {
      warnings.push(`WARNING lane budget '${lane}' ignored: ${path} needs {"measure": "longest-shard"|"median-test"|"wall", "seconds": <positive number>}`);
      continue;
    }
    budgets[lane] = budget as Budget;
  }
  return { budgets, warnings };
}

export function median(values: number[]): number | undefined {
  if (values.length === 0) return undefined;
  const sorted = [...values].sort((a, b) => a - b);
  const middle = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
}

const seconds = (value: number) => `${Number(value.toFixed(1))}s`;

/** `budget <lane>: ...` against the lane's budget, and a warning line when over it. Never a failure. */
export function budgetVerdict(lane: string, measured: Measured, budgets: Record<string, Budget>): { line: string; warning?: string } {
  const budget = budgets[lane];
  const wall = `wall ${seconds(measured.wall)}`;
  if (!budget) return { line: `budget ${lane}: ${wall}, no budget` };
  const value = budget.measure === "wall" ? measured.wall : budget.measure === "longest-shard" ? measured.longestShard : measured.medianTest;
  const what = budget.measure === "wall" ? "wall" : budget.measure === "longest-shard" ? "longest shard" : "median test";
  const count = budget.measure === "median-test" && measured.tests !== undefined ? ` over ${measured.tests} test${measured.tests === 1 ? "" : "s"}` : "";
  if (value === undefined) return { line: `budget ${lane}: ${wall}; ${what} not measured (budget ${seconds(budget.seconds)})` };
  const against = budget.measure === "wall" ? "" : `, ${wall}`;
  const line = `budget ${lane}: ${what} ${seconds(value)} of ${seconds(budget.seconds)}${count}${against}`;
  if (value <= budget.seconds) return { line };
  return { line, warning: `WARNING ${lane} over budget: ${what} ${seconds(value)} > ${seconds(budget.seconds)}${count}; budgets live in ${BUDGETS_DOC}` };
}

// ── CLI for the pre-push hook ──

function option(argv: string[], flag: string): string | undefined {
  const at = argv.indexOf(flag);
  return at >= 0 ? argv[at + 1] : undefined;
}

function main(argv: string[]): number {
  const [command, ...rest] = argv;
  if (command === "budget" && rest.length === 2 && Number.isFinite(Number(rest[1]))) {
    const { budgets, warnings } = loadBudgets();
    for (const warning of warnings) console.log(`[${rest[0]}] ${warning}`);
    const verdict = budgetVerdict(rest[0], { wall: Number(rest[1]) }, budgets);
    console.log(`[${rest[0]}] ${verdict.line}`);
    if (verdict.warning) console.log(`[${rest[0]}] ${verdict.warning}`);
    return 0;
  }
  if (command === "red-lane" && option(rest, "--lane") && Number.isInteger(Number(option(rest, "--exit")))) {
    const lane = option(rest, "--lane")!;
    const log = option(rest, "--log");
    const output = log && existsSync(log) ? readFileSync(log, "utf8") : "";
    const secondsArg = option(rest, "--seconds");
    const testsFile = option(rest, "--tests-file");
    let tests: string[] | undefined;
    if (testsFile && existsSync(testsFile)) {
      try {
        const parsed = JSON.parse(readFileSync(testsFile, "utf8"));
        if (Array.isArray(parsed) && parsed.every((item) => typeof item === "string") && parsed.length > 0) tests = parsed;
      } catch {
        // Fall back to parsing the log output.
      }
    }
    const result = recordRedLane(process.cwd(), {
      lane,
      profile: null,
      exit: Number(option(rest, "--exit")),
      seconds: secondsArg === undefined ? null : Number(secondsArg),
      tests: tests ?? failedTestsInOutput(output),
      output,
    });
    console.log(`[${lane}] ${redLaneLine(lane, result)}`);
    return 0;
  }
  if (command === "failed-tests" && rest.length === 1) {
    const log = rest[0];
    console.log(JSON.stringify(failedTestsInOutput(log && existsSync(log) ? readFileSync(log, "utf8") : "")));
    return 0;
  }
  if (command === "named-server") {
    const reportPath = option(rest, "--report");
    if (!reportPath) {
      console.error("usage: gate-report.ts named-server --report <json> <file>...");
      return 2;
    }
    let report: VitestJsonReport;
    try {
      report = JSON.parse(readFileSync(reportPath, "utf8")) as VitestJsonReport;
    } catch (error) {
      console.error(`server test report is not JSON: ${(error as Error).message}`);
      return 1;
    }
    process.stdout.write(missingNamedServerFiles(report, rest.slice(rest.indexOf("--report") + 2)).join(","));
    return 0;
  }
  if (command === "server-rerun") {
    const serverDir = option(rest, "--server-dir");
    const reportPath = option(rest, "--report");
    const logPath = option(rest, "--log");
    const lane = option(rest, "--lane") ?? "server-bun";
    const failedOut = option(rest, "--failed-out");
    if (!serverDir || !reportPath || !logPath) {
      console.error("usage: gate-report.ts server-rerun --server-dir <dir> --report <json> --log <file> [--failed-out <json>]");
      return 2;
    }
    const report = readVitestReport(reportPath);
    const logText = existsSync(logPath) ? readFileSync(logPath, "utf8") : "";
    const rerun = rerunVitestFailures({ cwd: process.cwd(), serverDir, lane, report, logText });
    for (const line of rerun.lines) console.log(`[${lane}] ${line}`);
    if (rerun.cleared) return 0;
    if (failedOut && rerun.failing.length > 0) writeFileSync(failedOut, `${JSON.stringify(rerun.failing)}\n`);
    return 1;
  }
  console.error(
    "usage: gate-report.ts budget <lane> <wall seconds> | red-lane --lane <lane> --exit <code> [--seconds N] [--log <file>] [--tests-file <json>] | named-server --report <json> <file>... | failed-tests <log> | server-rerun ...",
  );
  return 2;
}

if (import.meta.main) {
  process.exit(main(process.argv.slice(2)));
}
