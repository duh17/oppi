import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  APP_BUNDLE_ID,
  applyPoolBuildSettings,
  DEVICE_PROFILES,
  applyRunCheckout,
  dropBuildDescriptionsMissingVendor,
  ensureOppiTestsInfoPlist,
  extractBuildTimingSummary,
  extractCompilerLinkerErrors,
  extractPoolFlags,
  failedTestRunFromLog,
  finishedTests,
  isKnownSerialTestRun,
  logTestFailureLines,
  testRunnerCrashesInLog,
  GATE_POOL_WAIT_SECONDS,
  loadConfig,
  normalizeCommandArgs,
  normalizeOppiRoot,
  normalizeVideoPolicy,
  parsePruneKeepSlots,
  PoolError,
  prepareSimulator,
  pruneBuildKind,
  silenceTimedOut,
  treeCpu,
  treeCpuRate,
  validateCommandGuardrails,
} from "./sim-pool-ops";
import { CommandSession } from "./sim-pool-supervise";
import { SUBPROCESS_TEST_TIMEOUT_MS } from "./sim-pool-test-support";

// Every test spawns git, the pool CLI or fake tools; see sim-pool-test-support.ts for the sizing.
setDefaultTimeout(SUBPROCESS_TEST_TIMEOUT_MS);

const scriptDir = import.meta.dir;

describe("sim-pool-ops helpers", () => {
  test("silence timeout needs the full interval, not just a second boundary", () => {
    // 100ms of silence straddling a whole-second boundary is not 1s of silence.
    expect(silenceTimedOut(11_050, 10_950, 1)).toBe(false);
    expect(silenceTimedOut(11_949, 10_950, 1)).toBe(false);
    expect(silenceTimedOut(11_950, 10_950, 1)).toBe(true);
    expect(silenceTimedOut(1_000_000, 0, 0)).toBe(false);
  });

  test("build CPU counts only xcodebuild's descendants, in every ps time format", () => {
    // 10 = xcodebuild; 20 = SWBBuildService (own process group) with two compilers; 99 is unrelated.
    const before = treeCpu(10, "10 1 0:01.00\n20 10 1:00.00\n21 20 0:30.00\n22 20 1-00:00:00\n99 1 5:00.00\n");
    expect([...before.keys()].sort()).toEqual([10, 20, 21, 22]);
    expect(before.get(22)).toBe(86_400);
    // 21 exited (no negative), 23 is a new compiler, 99 burned CPU outside the tree.
    const after = treeCpu(10, "10 1 0:01.10\n20 10 1:00.20\n22 20 1-00:00:01\n23 20 0:01.70\n99 1 9:00.00\n");
    expect(treeCpuRate(before, after, 4)).toBeCloseTo((0.1 + 0.2 + 1 + 1.7) / 4);
    expect(treeCpuRate(after, after, 4)).toBe(0);
  });

  test("the tree walk reads the host's own ps output, which the CLI tests replace", () => {
    // The sim-pool CLI tests feed the detector a synthetic ps (OPPI_SIM_POOL_PS); this keeps the
    // real `/bin/ps -axo pid=,ppid=,time=` columns and our parser in agreement.
    const child = spawn("/bin/sleep", ["30"]);
    try {
      const ps = spawnSync("/bin/ps", ["-axo", "pid=,ppid=,time="], { encoding: "utf8" });
      expect(ps.status).toBe(0);
      const tree = treeCpu(process.pid, ps.stdout);
      expect(tree.has(process.pid)).toBe(true);
      expect(tree.has(child.pid!)).toBe(true);
      for (const seconds of tree.values()) expect(Number.isFinite(seconds)).toBe(true);
    } finally {
      child.kill("SIGKILL");
    }
  });

  test("compiler diagnostics are kept and rebuild logs are not", () => {
    const log = `--- xcodebuild: WARNING: Using the first of multiple matching destinations:
2026-08-01 10:19:05.934244+0000 Oppi[46329:117234] [LoadSession] full rebuild: 2 events → 2 items
/Users/runner/work/oppi/Foo.swift:12:7: error: cannot find 'missing' in scope
Sources/parser.c:8:2: error: expected expression
error: emit-module command failed with exit code 1
clang: error: linker command failed with exit code 1
ld: symbol(s) not found for architecture arm64
swiftc: error: unexpected input file

Build Timing Summary

SwiftCompile (33 tasks) | 1084.000 seconds
Ld (8 tasks) | 12.000 seconds

Test Suite 'All tests' started.
`;
    const errors = extractCompilerLinkerErrors(log);
    expect(errors.some((line) => line.includes("xcodebuild:"))).toBe(false);
    expect(errors.some((line) => line.includes("rebuild:"))).toBe(false);
    for (const diagnostic of [
      "/Users/runner/work/oppi/Foo.swift:12:7: error: cannot find 'missing' in scope",
      "Sources/parser.c:8:2: error: expected expression",
      "error: emit-module command failed with exit code 1",
      "clang: error: linker command failed with exit code 1",
      "ld: symbol(s) not found for architecture arm64",
      "swiftc: error: unexpected input file",
    ]) {
      expect(errors).toContain(diagnostic);
    }
    const timing = extractBuildTimingSummary(log).join("\n");
    expect(timing).toContain("SwiftCompile (33 tasks) | 1084.000 seconds");
    expect(timing).not.toContain("Test Suite");
  });

  test("a Swift Testing issue keeps its message lines, bounded, and nothing else that follows", () => {
    const log = `◇ Test run started.
↳ Testing Library Version: 2084
✘ Test «unknown» recorded an issue at TestDoubles.swift:166:21: Issue recorded
↳ unexpected request: GET https://example.test/v1/sessions (owner SessionStoreTests)
↳ install handlers with TestURLProtocol.routeScope
↳ nested: Expectation failed in helper
✘ Test thing() recorded an issue at A.swift:1:2: Expectation failed: a == b
↳ ${"x".repeat(397)}💥${"y".repeat(100)}
${Array.from({ length: 40 }, (_, i) => `↳ detail ${i}`).join("\n")}
✘ Test caught() recorded an issue at B.swift:9:9: Caught error: URLError(.timedOut)
↳ GET https://example.test/slow
✘ Test run with 1 test in 1 suite failed after 2.7 seconds with 2 issues.
↳ not an issue message
`;
    const lines = logTestFailureLines(log);
    const unknown = lines.find((line) => line.includes("TestDoubles.swift:166"))!;
    expect(unknown.split("\n")).toEqual([
      "✘ Test «unknown» recorded an issue at TestDoubles.swift:166:21: Issue recorded",
      "↳ unexpected request: GET https://example.test/v1/sessions (owner SessionStoreTests)",
      "↳ install handlers with TestURLProtocol.routeScope",
      "↳ nested: Expectation failed in helper",
    ]);
    expect(lines.filter((line) => line.includes("nested: Expectation failed"))).toHaveLength(1);
    const runaway = lines.find((line) => line.includes("A.swift:1:2"))!;
    const runawayLines = runaway.split("\n");
    expect(runawayLines).toHaveLength(1 + 8);
    expect(runawayLines.every((line) => line.length <= 401)).toBe(true);
    expect(runawayLines[1]).not.toMatch(/[\ud800-\udbff](?![\udc00-\udfff])/);
    expect(runaway).toContain("detail 0");
    expect(runaway).not.toContain("detail 39");
    expect(lines).toContain(
      "✘ Test caught() recorded an issue at B.swift:9:9: Caught error: URLError(.timedOut)\n↳ GET https://example.test/slow",
    );
    expect(lines.join("\n")).not.toContain("Testing Library Version");
    expect(lines.join("\n")).not.toContain("not an issue message");
  });

  test("test-runner crashes and restarts are classified with the crashed test name without false positives", () => {
    // Realistic captured Xcode 27.1 Swift Testing log where a parameterized case trapped (Int
    // overflow), xcodebuild restarted the host, ran the sibling test, and exited 0.
    const swiftRestartLog = `Test Suite 'Selected tests' started at 2026-12-16 08:12:03.090.
Test Suite 'OppiTests.xctest' passed at 2026-12-16 08:12:03.090.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.000) seconds
Test Suite 'Selected tests' passed at 2026-12-16 08:12:03.091.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
◇ Test run started.
↳ Testing Library Version: 2084
↳ Target Platform: arm64-apple-ios17.0-simulator
◇ Suite "Markdown golden corpus" started.
◇ Test parserAndRendererMatchTheCorpus(_:) started.
◇ Test case passing 1 argument entry → m01 fixed to parserAndRendererMatchTheCorpus(_:) started.
\u200b◇ Test case passing 1 argument entry → p22 ordered list start past the integer range to parserAndRendererMatchTheCorpus(_:) started.
2026-12-16 08:12:03.216 xcodebuild[85352:13589071] [MT] IDESchemeActionSDKRecord: operatingSystemBuild = <DVTBuildVersion 24A94232>, error = invalidDigitCount(94232).

Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.

Test Suite 'Selected tests' started at 2026-12-16 08:12:26.431.
Test Suite 'OppiTests.xctest' passed at 2026-12-16 08:12:26.432.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.000) seconds
Test Suite 'Selected tests' passed at 2026-12-16 08:12:26.432.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
◇ Test run started.
↳ Testing Library Version: 2084
◇ Suite "Markdown golden corpus" started.
◇ Test corpusHoldsEveryAuditCase() started.
✔ Test corpusHoldsEveryAuditCase() passed after 0.007 seconds.
✔ Suite "Markdown golden corpus" passed after 0.009 seconds.
✔ Test run with 1 test in 1 suite passed after 0.009 seconds.
** TEST EXECUTE SUCCEEDED **
`;
    expect(testRunnerCrashesInLog(swiftRestartLog)).toEqual([
      {
        line: "Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.",
        test: "parserAndRendererMatchTheCorpus(_:) (entry → p22 ordered list start past the integer range)",
      },
    ]);
    expect(failedTestRunFromLog(swiftRestartLog)).toBe(
      "Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches. (crashed test: parserAndRendererMatchTheCorpus(_:) (entry → p22 ordered list start past the integer range))",
    );
    expect(logTestFailureLines(swiftRestartLog)).toContain(
      "Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches. (crashed test: parserAndRendererMatchTheCorpus(_:) (entry → p22 ordered list start past the integer range))",
    );

    // XCTest restart line already names the crashed test: keep it once without duplicating.
    const xcRestartLog = `Test Case '-[OppiUITests.ChatUITests testSend]' started.
Test Case '-[OppiUITests.ChatUITests testSend]' passed (1.200 seconds).
Test Case '-[OppiUITests.ChatUITests testCrash]' started.

Restarting after unexpected exit, crash, or test timeout in -[OppiUITests.ChatUITests testCrash]; summary will include totals from previous launches.
`;
    expect(testRunnerCrashesInLog(xcRestartLog)).toEqual([
      {
        line: "Restarting after unexpected exit, crash, or test timeout in -[OppiUITests.ChatUITests testCrash]; summary will include totals from previous launches.",
        test: "-[OppiUITests.ChatUITests testCrash]",
      },
    ]);
    expect(failedTestRunFromLog(xcRestartLog)).toBe(
      "Restarting after unexpected exit, crash, or test timeout in -[OppiUITests.ChatUITests testCrash]; summary will include totals from previous launches.",
    );

    // Signal crash (including real lowercase sys_signame values) and XCTHarness runner-exit lines.
    const signalLog = "FooTests.swift:42: error: -[OppiTests.FooTests testTrap] : Test crashed with signal trap\n";
    expect(testRunnerCrashesInLog(signalLog)).toEqual([
      { line: signalLog.trim(), test: "-[OppiTests.FooTests testTrap]" },
    ]);
    for (const sig of ["trap", "abrt", "kill", "SIGTRAP"]) {
      const bareSignal = `◇ Test run started.\n◇ Test crash_${sig}() started.\nTest crashed with signal ${sig}\n`;
      expect(failedTestRunFromLog(bareSignal)).toBe(`Test crashed with signal ${sig} (crashed test: crash_${sig}())`);
    }
    const runnerExitWithTest = `◇ Test run started.
◇ Test overflowTraps() started.
The test runner exited with code 1 before finishing running tests.
`;
    expect(failedTestRunFromLog(runnerExitWithTest)).toBe(
      "The test runner exited with code 1 before finishing running tests. (crashed test: overflowTraps())",
    );
    const runnerStartupCrash = "The test runner crashed while preparing to run tests: lost connection\n";
    expect(testRunnerCrashesInLog(runnerStartupCrash)).toEqual([{ line: runnerStartupCrash.trim() }]);
    expect(failedTestRunFromLog(runnerStartupCrash)).toBe(runnerStartupCrash.trim());

    // Passing parameterized test ("with N test cases passed") is cleared before a later crash,
    // quoted display names containing " to " stay intact, and >5 in-flight tests report the tail 5.
    const paramThenCrash = `◇ Test run started.
◇ Test passingParam(_:) started.
◇ Test case passing 1 argument n → 1 to passingParam(_:) started.
✔ Test passingParam(_:) with 3 test cases passed after 0.005 seconds.
◇ Test "convert A to B" started.
◇ Test case passing 1 argument x → 1 to "convert A to B" started.

Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.
`;
    expect(testRunnerCrashesInLog(paramThenCrash)).toEqual([
      {
        line: "Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.",
        test: '"convert A to B" (x → 1)',
      },
    ]);
    const manyInFlight = `◇ Test run started.
${Array.from({ length: 7 }, (_, i) => `◇ Test t${i}() started.`).join("\n")}

Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.
`;
    expect(testRunnerCrashesInLog(manyInFlight)[0]?.test).toBe("t2(), t3(), t4(), t5(), t6() (+2 more)");

    // Silent Swift Testing restart (unclosed run followed by a new run) requires knownSerial: true.
    const silentRestart = `◇ Test run started.
◇ Test firstPasses() started.
✔ Test firstPasses() passed after 0.001 seconds.
◇ Test flakyTrap() started.
◇ Test run started.
◇ Test flakyTrap() started.
✔ Test flakyTrap() passed after 0.001 seconds.
✔ Test run with 1 test in 1 suite passed after 0.001 seconds.
`;
    expect(testRunnerCrashesInLog(silentRestart)).toEqual([]);
    expect(logTestFailureLines(silentRestart)).toEqual([]);
    expect(testRunnerCrashesInLog(silentRestart, { knownSerial: true })).toEqual([
      {
        line: "Test runner restarted mid-run (previous Swift Testing run never finished)",
        test: "flakyTrap()",
      },
    ]);
    expect(logTestFailureLines(silentRestart, { knownSerial: true })).toEqual([
      "Test runner restarted mid-run (previous Swift Testing run never finished) (crashed test: flakyTrap())",
    ]);

    // Known-serial predicate matches finishedTests and treats -parallel-testing-enabled=NO as NO.
    const baseUnit = ["-scheme", "OppiUnitTests", "test", "-only-testing:OppiTests"];
    expect(isKnownSerialTestRun(baseUnit)).toBe(true);
    expect(isKnownSerialTestRun([...baseUnit, "-parallel-testing-enabled", "NO"])).toBe(true);
    expect(isKnownSerialTestRun([...baseUnit, "-parallel-testing-enabled=NO"])).toBe(true);
    expect(isKnownSerialTestRun([...baseUnit, "-parallel-testing-enabled=YES"])).toBe(false);
    expect(isKnownSerialTestRun([...baseUnit, "-testPlan", "CI"])).toBe(false);
    expect(isKnownSerialTestRun([...baseUnit, "-workspace", "Oppi.xcworkspace"])).toBe(false);
    expect(isKnownSerialTestRun([...baseUnit, "-xctestrun", "run.xctestrun"])).toBe(false);
    expect(isKnownSerialTestRun(["-scheme", "Other", "test"])).toBe(false);

    // Clean logs, sequential closed runs, Xcode non-crash warnings, os_log lines mentioning
    // crash/signal/start markers, and test names mentioning crashes never match.
    const cleanLog = `2026-12-16 08:12:01.643797-0800 Oppi[85415:13589618] Dictation error (fatal=true): STT crashed
2026-12-16 08:12:01.644000-0800 Oppi[85415:13589618] Restarting after unexpected exit, crash, or test timeout
2026-12-16 08:12:01.645000-0800 Oppi[85415:13589618] The test runner exited with code 1
2026-12-16 08:12:01.646000-0800 Oppi[85415:13589618] FooTests.swift:42: error: -[OppiTests.FooTests testTrap] : Test crashed with signal trap
2026-12-16 08:12:01.647000-0800 Oppi[85415:13589618] simulated log quoting ◇ Test run started.
Warning: The test runner exited with code 0 while the state machine was in state Finished. This likely means that a simulated crash report was misidentified as a real crash report.
◇ Test run started.
◇ Test restartingAfterUnexpectedExit() started.
✔ Test restartingAfterUnexpectedExit() passed after 0.001 seconds.
✔ Test run with 1 test in 1 suite passed after 0.001 seconds.
◇ Test run started.
\u200b✔ Test run with 0 tests in 0 suites passed after 0.000 seconds.
Test Case '-[OppiTests.FooTests testCrashedWithSignal]' started.
Test Case '-[OppiTests.FooTests testCrashedWithSignal]' passed (0.001 seconds).
`;
    expect(testRunnerCrashesInLog(cleanLog, { knownSerial: true })).toEqual([]);
    expect(failedTestRunFromLog(cleanLog, { knownSerial: true })).toBeUndefined();
  });

  test("a plain run queues for a ui-suite token as long as a gate run; an explicit OPPI_SIM_POOL_WAIT wins", () => {
    const plain = loadConfig({}, process.cwd(), scriptDir);
    expect([plain.waitSeconds, plain.testSlotWaitSeconds]).toEqual([60, GATE_POOL_WAIT_SECONDS]);
    const explicit = loadConfig({ OPPI_SIM_POOL_WAIT: "5" }, process.cwd(), scriptDir);
    expect([explicit.waitSeconds, explicit.testSlotWaitSeconds]).toEqual([5, 5]);
  });

  test("index store injection respects overrides", () => {
    const config = loadConfig({ OPPI_SIM_POOL_COUNT: "1" }, process.cwd(), scriptDir);
    expect(applyPoolBuildSettings(config, ["xcodebuild", "test"])).toEqual([
      "COMPILER_INDEX_STORE_ENABLE=NO",
    ]);
    expect(
      applyPoolBuildSettings(config, ["xcodebuild", "test", "COMPILER_INDEX_STORE_ENABLE=YES"]),
    ).toEqual([]);
    const enabled = loadConfig({ OPPI_SIM_POOL_INDEX_STORE: "1" }, process.cwd(), scriptDir);
    expect(applyPoolBuildSettings(enabled, ["xcodebuild", "test"])).toEqual([]);
  });

  test("OppiTests-only Oppi scheme is rewritten unless overridden", () => {
    const config = loadConfig({}, process.cwd(), scriptDir);
    const rewritten = normalizeCommandArgs(config, [
      "xcodebuild",
      "-project",
      "Oppi.xcodeproj",
      "-scheme",
      "Oppi",
      "test",
      "-only-testing:OppiTests/Foo",
    ]);
    expect(rewritten.args.join(" ")).toContain("-scheme OppiUnitTests");
    const e2e = normalizeCommandArgs(config, [
      "xcodebuild",
      "-scheme",
      "Oppi",
      "test",
      "-only-testing:OppiE2ETests/Foo",
    ]);
    expect(e2e.args.join(" ")).toContain("-scheme Oppi");
    expect(e2e.args.join(" ")).not.toContain("OppiUnitTests");
    const mixed = normalizeCommandArgs(config, [
      "xcodebuild",
      "-scheme",
      "Oppi",
      "test",
      "-only-testing:OppiTests/Foo",
      "-only-testing:OppiUITests/Bar",
    ]);
    expect(mixed.args.join(" ")).not.toContain("OppiUnitTests");
    const allow = loadConfig({ OPPI_SIM_POOL_ALLOW_SLOW_UNIT_TEST_SCHEME: "1" }, process.cwd(), scriptDir);
    const kept = normalizeCommandArgs(allow, [
      "xcodebuild",
      "-scheme",
      "Oppi",
      "test",
      "-only-testing:OppiTests/Foo",
    ]);
    expect(kept.args.join(" ")).not.toContain("OppiUnitTests");
  });

  test("guardrails reject injected destination", () => {
    const config = loadConfig({}, process.cwd(), scriptDir);
    expect(() => validateCommandGuardrails(config, ["xcodebuild", "-destination", "id=1"])).toThrow(
      PoolError,
    );
  });

  test("video policy aliases", () => {
    expect(normalizeVideoPolicy("1")).toBe("always");
    expect(normalizeVideoPolicy("on-failure")).toBe("on-failure");
    expect(normalizeVideoPolicy("off")).toBe("off");
  });

  test("prune classification and keep-slots", () => {
    expect(pruneBuildKind("logs")).toBeNull();
    expect(pruneBuildKind("pool-0")).toBe("pool");
    expect(pruneBuildKind("pool-foo")).toBeNull();
    expect(pruneBuildKind("derived-data-foo")).toBe("derived");
    expect(pruneBuildKind("mac-vocab-optin")).toBe("mac-stale");
    expect(pruneBuildKind("mac-tests")).toBe("mac-stale");
    expect(parsePruneKeepSlots("0-5")).toEqual({ start: 0, end: 5 });
    expect(() => parsePruneKeepSlots("5-0")).toThrow(PoolError);
  });
});

const opsTemps: string[] = [];

afterEach(() => {
  for (const dir of opsTemps.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

describe("sim-pool-ops boot readiness", () => {
  test("failed group proof does not become a readiness retry", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-sim-ops-boot-"));
    opsTemps.push(root);
    const bin = join(root, "bin");
    mkdirSync(bin);
    writeFileSync(
      join(root, "devices.json"),
      JSON.stringify({
        devices: {
          runtime: [
            {
              udid: "PRIVATE-BOOT",
              name: "Oppi-Pool-0",
              state: "Booted",
              isAvailable: true,
              deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro",
            },
          ],
        },
      }),
    );
    writeFileSync(
      join(bin, "xcrun"),
      `#!/bin/bash
set -euo pipefail
case "$1 $2" in
'simctl list') /bin/cat "$OPPI_FAKE_ROOT/devices.json" ;;
'simctl bootstatus')
  n=0
  [[ ! -f "$OPPI_FAKE_ROOT/attempts" ]] || n=$(<"$OPPI_FAKE_ROOT/attempts")
  n=$((n+1)); printf '%s' "$n" > "$OPPI_FAKE_ROOT/attempts"
  if [[ "$n" == 1 ]]; then : > "$OPPI_FAKE_ROOT/fail-query"; fi
  exit 0 ;;
*) echo "unexpected fake call: $*" >&2; exit 99 ;;
esac
`,
      { mode: 0o755 },
    );
    writeFileSync(
      join(bin, "pgrep"),
      `#!/bin/bash
set -euo pipefail
if [[ -f "${root}/fail-query" ]]; then
  /bin/rm "${root}/fail-query"
  echo injected-observer-failure > "${root}/query-failed"
  exit 2
fi
exec /usr/bin/pgrep "$@"
`,
      { mode: 0o755 },
    );
    const keys = ["PATH", "OPPI_SIM_POOL_PGREP", "OPPI_FAKE_ROOT"] as const;
    const prior = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
    process.env.PATH = `${bin}:/usr/bin:/bin`;
    process.env.OPPI_SIM_POOL_PGREP = join(bin, "pgrep");
    process.env.OPPI_FAKE_ROOT = root;
    const session = new CommandSession();
    let prepared = false;
    try {
      const config = loadConfig(
        {
          ...process.env,
          OPPI_ROOT: root,
          OPPI_SIM_POOL_LOCK_DIR: join(root, "locks"),
          OPPI_SIM_SLIM: "0",
          OPPI_SIM_POOL_BOOT_RETRIES: "1",
          OPPI_SIM_POOL_BOOT_TIMEOUT: "1",
        },
        root,
        scriptDir,
      );
      try {
        await prepareSimulator(session, config, "PRIVATE-BOOT", "normal");
        prepared = true;
      } catch {
        prepared = false;
      }
      expect(prepared).toBe(false);
      const attempts = existsSync(join(root, "attempts"))
        ? Number(readFileSync(join(root, "attempts"), "utf8"))
        : 0;
      expect(attempts).toBe(1);
      expect(existsSync(join(root, "query-failed"))).toBe(true);
    } finally {
      await session.dispose();
      for (const key of keys) {
        if (prior[key] === undefined) {
          delete process.env[key];
        } else {
          process.env[key] = prior[key];
        }
      }
    }
  });

  test("proven-clean bootstatus timeout may retry", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-sim-ops-boot-retry-"));
    opsTemps.push(root);
    const bin = join(root, "bin");
    mkdirSync(bin);
    writeFileSync(
      join(root, "devices.json"),
      JSON.stringify({
        devices: {
          runtime: [
            {
              udid: "PRIVATE-BOOT-RETRY",
              name: "Oppi-Pool-0",
              state: "Booted",
              isAvailable: true,
              deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro",
            },
          ],
        },
      }),
    );
    writeFileSync(
      join(bin, "xcrun"),
      `#!/bin/bash
set -euo pipefail
case "$1 $2" in
'simctl list') /bin/cat "$OPPI_FAKE_ROOT/devices.json" ;;
'simctl spawn') exit 0 ;; # device environment probe: clean
'simctl bootstatus')
  n=0
  [[ ! -f "$OPPI_FAKE_ROOT/attempts" ]] || n=$(<"$OPPI_FAKE_ROOT/attempts")
  n=$((n+1)); printf '%s' "$n" > "$OPPI_FAKE_ROOT/attempts"
  if [[ "$n" == 1 ]]; then exec /bin/sleep 30; fi
  exit 0 ;;
*) echo "unexpected fake call: $*" >&2; exit 99 ;;
esac
`,
      { mode: 0o755 },
    );
    const keys = ["PATH", "OPPI_FAKE_ROOT"] as const;
    const prior = Object.fromEntries(keys.map((key) => [key, process.env[key]]));
    process.env.PATH = `${bin}:/usr/bin:/bin`;
    process.env.OPPI_FAKE_ROOT = root;
    const session = new CommandSession();
    let prepared = false;
    try {
      const config = loadConfig(
        {
          ...process.env,
          OPPI_ROOT: root,
          OPPI_SIM_POOL_LOCK_DIR: join(root, "locks"),
          OPPI_SIM_SLIM: "0",
          OPPI_SIM_POOL_BOOT_RETRIES: "1",
          OPPI_SIM_POOL_BOOT_TIMEOUT: "1",
        },
        root,
        scriptDir,
      );
      try {
        await prepareSimulator(session, config, "PRIVATE-BOOT-RETRY", "normal");
        prepared = true;
      } catch {
        prepared = false;
      }
      expect(prepared).toBe(true);
      const attempts = existsSync(join(root, "attempts"))
        ? Number(readFileSync(join(root, "attempts"), "utf8"))
        : 0;
      expect(attempts).toBe(2);
    } finally {
      await session.dispose();
      for (const key of keys) {
        if (prior[key] === undefined) {
          delete process.env[key];
        } else {
          process.env[key] = prior[key];
        }
      }
    }
  });
});

describe("sim-pool checkout targeting", () => {
  const temps: string[] = [];

  afterEach(() => {
    for (const dir of temps.splice(0)) {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  function tempCheckout(label: string): string {
    const root = mkdtempSync(join(tmpdir(), `oppi-sim-ops-${label}-`));
    temps.push(root);
    mkdirSync(join(root, "clients", "apple", "Oppi.xcodeproj"), { recursive: true });
    writeFileSync(join(root, "clients", "apple", "Oppi.xcodeproj", "project.pbxproj"), "// fixture\n");
    writeFileSync(join(root, "clients", "apple", "project.yml"), "name: Oppi\n");
    return root;
  }

  function writeEnsureScript(root: string, body: string): void {
    const scripts = join(root, "clients", "apple", "scripts");
    mkdirSync(scripts, { recursive: true });
    writeFileSync(join(scripts, "ensure-prebuilt-frameworks.sh"), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
  }

  test("extractPoolFlags peels --root and --device-profile before --", () => {
    expect(extractPoolFlags(["run", "--root", "/wt", "--", "xcodebuild", "build"])).toEqual({
      root: "/wt",
      rest: ["run", "--", "xcodebuild", "build"],
    });
    expect(extractPoolFlags(["--root=/wt", "run", "--", "xcodebuild"])).toEqual({
      root: "/wt",
      rest: ["run", "--", "xcodebuild"],
    });
    expect(extractPoolFlags(["run", "--device-profile", "duo", "--", "xcodebuild"])).toEqual({
      profile: "duo",
      rest: ["run", "--", "xcodebuild"],
    });
    expect(extractPoolFlags(["run", "--device-profile=duo", "--root", "/wt", "--", "xcodebuild"])).toEqual({
      root: "/wt",
      profile: "duo",
      rest: ["run", "--", "xcodebuild"],
    });
    expect(extractPoolFlags(["run", "--", "xcodebuild", "--root", "not-ours", "--device-profile", "duo"])).toEqual({
      rest: ["run", "--", "xcodebuild", "--root", "not-ours", "--device-profile", "duo"],
    });
    expect(() => extractPoolFlags(["run", "--device-profile"])).toThrow("--device-profile requires a value");
  });

  test("the app the pool resets between runs is the Oppi target's bundle id in project.yml", () => {
    const yml = readFileSync(join(scriptDir, "..", "project.yml"), "utf8");
    const oppiTarget = /^  Oppi:\n([\s\S]*?)^  \w+:\n/m.exec(yml)?.[1] ?? "";
    expect(/PRODUCT_BUNDLE_IDENTIFIER: (\S+)/.exec(oppiTarget)?.[1]).toBe(APP_BUNDLE_ID);
  });

  test("no two device profiles share a run slot or a claim slot, and run lanes never reach claim ranges", () => {
    const owner = new Map<number, string>();
    for (const [name, profile] of Object.entries(DEVICE_PROFILES)) {
      const ranges = [
        ["run", profile.slotStart, profile.count],
        ["claim", profile.claimSlotStart, profile.claimCount],
      ] as const;
      for (const [kind, start, count] of ranges) {
        for (let slot = start; slot < start + count; slot += 1) {
          expect(owner.get(slot)).toBeUndefined();
          owner.set(slot, `${name} ${kind}`);
        }
      }
    }
  });

  test("a lane range past the slot map is refused unless the cap is raised deliberately", () => {
    expect(() =>
      loadConfig({ OPPI_SIM_POOL_SLOT_START: "71", OPPI_SIM_POOL_COUNT: "11" }, process.cwd(), scriptDir),
    ).toThrow("slot range 71-81 exceeds OPPI_SIM_POOL_MAX_SLOT (57)");
    // The highest lane the map allows.
    const top = loadConfig({ OPPI_SIM_POOL_SLOT_START: "50", OPPI_SIM_POOL_COUNT: "8" }, process.cwd(), scriptDir);
    expect([top.slotStart, top.count, top.maxSlot]).toEqual([50, 8, 57]);
    expect(() =>
      loadConfig({ OPPI_SIM_POOL_SLOT_START: "50", OPPI_SIM_POOL_COUNT: "9" }, process.cwd(), scriptDir),
    ).toThrow("slot range 50-58 exceeds OPPI_SIM_POOL_MAX_SLOT (57)");
    const raised = loadConfig(
      { OPPI_SIM_POOL_SLOT_START: "71", OPPI_SIM_POOL_COUNT: "2", OPPI_SIM_POOL_MAX_SLOT: "80" },
      process.cwd(),
      scriptDir,
    );
    expect([raised.slotStart, raised.count, raised.maxSlot]).toEqual([71, 2, 80]);
  });

  test("retirement defaults to 14 days and 24 GiB, fractions count, 0 turns each off", () => {
    const plain = loadConfig({}, process.cwd(), scriptDir);
    expect([plain.retireDays, plain.deviceCapGb]).toEqual([14, 24]);
    const fractional = loadConfig({ OPPI_SIM_POOL_RETIRE_DAYS: "0.0001" }, process.cwd(), scriptDir);
    expect(fractional.retireDays).toBeCloseTo(0.0001);
    const off = loadConfig(
      { OPPI_SIM_POOL_RETIRE_DAYS: "0", OPPI_SIM_POOL_DEVICE_CAP_GB: "0" },
      process.cwd(),
      scriptDir,
    );
    expect([off.retireDays, off.deviceCapGb]).toEqual([0, 0]);
    expect(() => loadConfig({ OPPI_SIM_POOL_RETIRE_DAYS: "soon" }, process.cwd(), scriptDir)).toThrow(
      "invalid OPPI_SIM_POOL_RETIRE_DAYS 'soon'",
    );
    expect(() => loadConfig({ OPPI_SIM_POOL_DEVICE_CAP_GB: "-1" }, process.cwd(), scriptDir)).toThrow(
      "invalid OPPI_SIM_POOL_DEVICE_CAP_GB '-1'",
    );
  });

  test("duo device profile selects the iPhone Duo lane and yields to explicit env", () => {
    const duo = loadConfig({ OPPI_SIM_DEVICE_PROFILE: "duo" }, process.cwd(), scriptDir);
    expect(duo.deviceType).toBe("com.apple.CoreSimulator.SimDeviceType.iPhone-Duo");
    expect(duo.runtime).toBe("com.apple.CoreSimulator.SimRuntime.iOS-27-1");
    expect([duo.slotStart, duo.count]).toEqual([12, 1]);

    const overridden = loadConfig(
      {
        OPPI_SIM_DEVICE_PROFILE: "duo",
        OPPI_SIM_POOL_SLOT_START: "20",
        OPPI_SIM_POOL_COUNT: "2",
        OPPI_SIM_RUNTIME: "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
      },
      process.cwd(),
      scriptDir,
    );
    expect([overridden.slotStart, overridden.count, overridden.runtime]).toEqual([
      20,
      2,
      "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
    ]);

    const plain = loadConfig({}, process.cwd(), scriptDir);
    expect(plain.deviceType).toBe("com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro");
    expect([plain.slotStart, plain.count]).toEqual([0, 8]);
    expect(plain.maxBooted).toBe(8);

    expect(() => loadConfig({ OPPI_SIM_DEVICE_PROFILE: "trio" }, process.cwd(), scriptDir)).toThrow(
      "unknown device profile 'trio'",
    );
  });

  test("normalizeOppiRoot accepts repo root or clients/apple", () => {
    const root = tempCheckout("normalize");
    expect(normalizeOppiRoot(root)).toBe(root);
    expect(normalizeOppiRoot(join(root, "clients", "apple"))).toBe(root);
  });

  test("applyRunCheckout chdirs to OPPI_ROOT apple dir and writes missing test plist", () => {
    const launchedFrom = tempCheckout("launched");
    const target = tempCheckout("target");
    writeEnsureScript(target, 'mkdir -p "$PWD/Vendor/Fixture.xcframework"');
    const previous = process.cwd();
    process.chdir(join(launchedFrom, "clients", "apple"));
    try {
      const config = loadConfig({ OPPI_ROOT: target }, process.cwd(), scriptDir);
      const cwd = applyRunCheckout(config);
      const expected = realpathSync.native(join(target, "clients", "apple"));
      expect(cwd).toBe(expected);
      expect(process.cwd()).toBe(expected);
      expect(existsSync(join(target, "clients", "apple", ".build", "OppiTestsInfo.plist"))).toBe(true);
      expect(existsSync(join(target, "clients", "apple", "Vendor", "Fixture.xcframework"))).toBe(true);
    } finally {
      process.chdir(previous);
    }
  });

  test("cached build descriptions planned without this checkout's Vendor/ are dropped only in the owned slot", () => {
    const appleDir = join(tempCheckout("descriptions"), "clients", "apple");
    const buildBase = join(appleDir, ".build");
    const description = (pool: string, name: string, text: string) => {
      const dir = join(buildBase, pool, "Build", "Intermediates.noindex", "XCBuildData", `${name}.xcbuilddata`);
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "description.msgpack"), `\x92\xa3msg${text}\x00`);
      return dir;
    };
    const missing = (root: string) => `There is no XCFramework found at '${root}/Vendor/GhosttyVt/ghostty-vt.xcframework'.`;
    const poisoned = description("pool-0", "aaa", missing(appleDir));
    const poisonedOtherSlot = description("pool-10", "bbb", missing(appleDir));
    const healthy = description("pool-0", "ccc", "Build description signature: ccc");
    const otherCheckout = description("pool-0", "ddd", missing("/elsewhere/clients/apple"));
    dropBuildDescriptionsMissingVendor(appleDir, join(buildBase, "pool-0"));
    expect([poisoned, poisonedOtherSlot, healthy, otherCheckout].map(existsSync)).toEqual([false, true, true, true]);
  });

  test("applyRunCheckout fails before xcodebuild when prebuilt frameworks cannot be prepared", () => {
    const failing = tempCheckout("ensure-fails");
    writeEnsureScript(failing, "echo 'error: install Zig 0.16.0' >&2; exit 1");
    const previous = process.cwd();
    try {
      const config = loadConfig({ OPPI_ROOT: failing }, previous, scriptDir);
      expect(() => applyRunCheckout(config)).toThrow(/prebuilt frameworks are not ready .*exited 1/);
    } finally {
      process.chdir(previous);
    }
  });

  test("ensureOppiTestsInfoPlist does not overwrite an existing file", () => {
    const root = tempCheckout("plist");
    const appleDir = join(root, "clients", "apple");
    mkdirSync(join(appleDir, ".build"), { recursive: true });
    const plist = join(appleDir, ".build", "OppiTestsInfo.plist");
    writeFileSync(plist, "keep-me\n");
    expect(ensureOppiTestsInfoPlist(appleDir)).toBe(plist);
    expect(readFileSync(plist, "utf8")).toBe("keep-me\n");
  });
});

describe("finishedTests completion guards", () => {
  const swiftTestPrelude = `Test Suite 'All tests' passed at 2026-10-01 13:10:19.718.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.000) seconds
◇ Test run started.
`;
  const swiftPassed = "✔ Test run with 9 tests in 1 suite passed after 11.224 seconds.\n";
  const xctestE2E = (failures: number) => `Test Suite 'Selected tests' started at 2026-10-08 20:08:53.283.
Test Suite 'OppiE2ETests.xctest' started at 2026-10-08 20:08:53.284.
Test Suite 'ChatE2ETests' started at 2026-10-08 20:08:53.284.
Test Case '-[OppiE2ETests.ChatE2ETests testSend]' started.
Test Case '-[OppiE2ETests.ChatE2ETests testSend]' ${failures ? "failed" : "passed"} (20.972 seconds).
Test Suite 'ChatE2ETests' ${failures ? "failed" : "passed"} at 2026-10-08 20:09:14.260.
\t Executed 1 test, with ${failures} failure${failures === 1 ? "" : "s"} (0 unexpected) in 20.972 (20.976) seconds
Test Suite 'OppiE2ETests.xctest' ${failures ? "failed" : "passed"} at 2026-10-08 20:09:14.261.
\t Executed 1 test, with ${failures} failure${failures === 1 ? "" : "s"} (0 unexpected) in 20.972 (20.977) seconds
Test Suite 'Selected tests' ${failures ? "failed" : "passed"} at 2026-10-08 20:09:14.261.
\t Executed 1 test, with ${failures} failure${failures === 1 ? "" : "s"} (0 unexpected) in 20.972 (20.978) seconds
2026-10-08 20:09:14.303 xcodebuild[75205:17669572] [MT] IDESchemeActionSDKRecord: operatingSystemBuild = <DVTBuildVersion 24A94232>, error = invalidDigitCount(94232).
`;
  // Exact completionArgv (`split.argv`) shapes that runXcodebuildAttempt passes to finishedTests.
  const unitArgs = ["-scheme", "OppiUnitTests", "test", "-only-testing:OppiTests"];
  const e2eArgs = ["-scheme", "Oppi", "test", "-only-testing:OppiE2ETests/ChatE2ETests/testSend"];

  // Positive control for every argv shape below so no guard row can pass vacuously.
  test.each([
    ["unit Swift Testing", unitArgs, swiftTestPrelude + swiftPassed, { outcome: "passed", tests: 9, suites: 1, issues: 0 }],
    ["unit with relative Oppi.xcodeproj", [...unitArgs, "-project", "Oppi.xcodeproj"], swiftTestPrelude + swiftPassed, { outcome: "passed", tests: 9, suites: 1, issues: 0 }],
    ["unit with resolved Oppi.xcodeproj", [...unitArgs, "-project", resolve("Oppi.xcodeproj")], swiftTestPrelude + swiftPassed, { outcome: "passed", tests: 9, suites: 1, issues: 0 }],
    ["unit with parallel-testing NO", [...unitArgs, "-parallel-testing-enabled", "NO"], swiftTestPrelude + swiftPassed, { outcome: "passed", tests: 9, suites: 1, issues: 0 }],
    ["unit with parallel-testing=NO", [...unitArgs, "-parallel-testing-enabled=NO"], swiftTestPrelude + swiftPassed, { outcome: "passed", tests: 9, suites: 1, issues: 0 }],
    ["E2E XCTest", e2eArgs, xctestE2E(0), { outcome: "passed", tests: 1, suites: 1, issues: 0 }],
    ["allowed scheme single XCTest bundle", ["-scheme", "Oppi", "test", "-only-testing:ParallelTests"], xctestE2E(0), { outcome: "passed", tests: 1, suites: 1, issues: 0 }],
  ] as const)("positive control: %s accepts a clean passing log", (_name, argv, text, expected) => {
    expect(finishedTests([...argv], `Resolve Package Graph\n${text}`)).toMatchObject(expected);
  });

  const completionGuards: { name: string; text: string; args?: string[]; extraArgs?: string[] }[] = [
    { name: "pre-test launch stall", text: "Build succeeded; launching test host...\n" },
    { name: "foreign project", text: swiftTestPrelude + swiftPassed, extraArgs: ["-project", "/tmp/Other.xcodeproj"] },
    { name: "suite result without run completion", text: swiftTestPrelude + "✔ Suite example passed after 1.0 seconds.\n" },
    { name: "zero tests", text: swiftTestPrelude + swiftPassed.replace("9 tests", "0 tests") },
    { name: "truncated terminal line", text: swiftTestPrelude + swiftPassed.replace("seconds.", "seconds") },
    { name: "no XCTest completion", text: "◇ Test run started.\n" + swiftPassed },
    { name: "later test activity", text: swiftTestPrelude + swiftPassed + "◇ Test unfinished() started.\n" },
    { name: "multiple test processes", text: swiftTestPrelude + swiftPassed + swiftTestPrelude + swiftPassed },
    { name: "multiple bundles", text: swiftTestPrelude + swiftPassed, extraArgs: ["-only-testing:OppiE2ETests"] },
    { name: "repeated tests", text: swiftTestPrelude + swiftPassed, extraArgs: ["-test-iterations", "2"] },
    { name: "parallel workers", text: swiftTestPrelude + swiftPassed, extraArgs: ["-parallel-testing-enabled", "YES"] },
    { name: "XCTest failures", text: swiftTestPrelude.replace("with 0 failures", "with 1 failures") + swiftPassed },
    { name: "infrastructure failure", text: swiftTestPrelude + swiftPassed + "Testing failed:\nrunner disconnected\n" },
    { name: "XCTest run of two bundles", text: xctestE2E(0), args: [...e2eArgs, "-only-testing:OppiUITests"] },
    { name: "XCTest activity after the top-level result", text: xctestE2E(0) + "Test Suite 'Selected tests' started at 2026-10-08 20:09:15.000.\n", args: e2eArgs },
    { name: "XCTest run of a parallel scheme", text: xctestE2E(0), args: ["-scheme", "ParallelScheme", "test", "-only-testing:ParallelTests"] },
    { name: "XCTest passed with failures", text: xctestE2E(1).replaceAll("failed at", "passed at"), args: e2eArgs },
    {
      name: "XCTest passed after a runner crash restart",
      text: "Test Case '-[OppiE2ETests.ChatE2ETests testCrash]' started.\n\nRestarting after unexpected exit, crash, or test timeout in -[OppiE2ETests.ChatE2ETests testCrash]; summary will include totals from previous launches.\n\n" + xctestE2E(0),
      args: e2eArgs,
    },
  ];
  for (const guard of completionGuards) {
    test(`${guard.name} is rejected as incomplete`, () => {
      const argv = [...(guard.args ?? unitArgs), ...(guard.extraArgs ?? [])];
      expect(finishedTests(argv, `Resolve Package Graph\n${guard.text}`)).toBeUndefined();
    });
  }
});
