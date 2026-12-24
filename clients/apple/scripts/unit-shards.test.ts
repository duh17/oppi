import { describe, expect, setDefaultTimeout, spyOn, test } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { failedTestIds, infrastructureFailure, noSimulator, parseTestResults, partition, readFailures, recordWeights, scanTestTypes, selectedShardCount, shardFlags, shardTests, splitQuarantine, stopHungShard, unmatchedSelectors, verdict, weightsFile, withoutQuarantined, type TestType } from "./unit-shards";
import { NO_SIMULATOR_LINE } from "./sim-pool-simctl";
import { SUBPROCESS_TEST_TIMEOUT_MS } from "./sim-pool-test-support";

// Some tests spawn a Bun or shell child; see sim-pool-test-support.ts for the sizing.
setDefaultTimeout(SUBPROCESS_TEST_TIMEOUT_MS);

const source = `import Testing

@Suite("Mic button orb layout")
@MainActor
struct MicButtonOrbLayoutTests {
    @Test func idle() {}
    @Test(arguments: [1, 2]) func sizes(_ n: Int) {}
    struct Nested {
        @Test func inner() {}
    }
}

private struct Helper {}

extension MicButtonOrbLayoutTests {
    @Test func more() {}
}

final class CacheTests {
    @Test func evicts() {}
}

@Test func topLevel() {}
`;

describe("unit shards", () => {
  test("scan finds top-level test types with their suite names and folds in extensions and nested suites", () => {
    expect(scanTestTypes([{ path: "A.swift", text: source }, { path: "B.swift", text: "struct NoTests {}\n" }])).toEqual([
      { name: "CacheTests", display: "CacheTests", tests: 1 },
      { name: "MicButtonOrbLayoutTests", display: "Mic button orb layout", tests: 4 },
    ]);
  });

  test("shards balance recorded seconds, and the last shard runs everything the others do not", () => {
    const types: TestType[] = ["A", "B", "C", "D", "E"].map((name) => ({ name, display: name, tests: 1 }));
    const parts = partition(types, { A: 100, B: 60, C: 50, D: 40 }, 3);
    expect(parts.map((part) => part.map((type) => type.name))).toEqual([["A"], ["B", "E"], ["C", "D"]]);
    expect(shardFlags(parts, 0)).toEqual(["-only-testing:OppiTests/A"]);
    expect(shardFlags(parts, 2)).toEqual([
      "-only-testing:OppiTests",
      "-skip-testing:OppiTests/A",
      "-skip-testing:OppiTests/B",
      "-skip-testing:OppiTests/E",
    ]);
  });

  test("a selected run names only its suites in every shard and splits by 30 recorded seconds", () => {
    expect(selectedShardCount(0, 0)).toBe(1);
    expect(selectedShardCount(119, 54)).toBe(4);
    expect(selectedShardCount(700, 500)).toBe(6);
    expect(selectedShardCount(119, 1)).toBe(1);
    expect(selectedShardCount(700, 500, 2)).toBe(2);
    const types: TestType[] = ["A", "B", "C", "D", "E"].map((name) => ({ name, display: name, tests: 1 }));
    const parts = partition(types, { A: 100, B: 60, C: 50, D: 40 }, 3);
    expect(shardFlags(parts, 2, false)).toEqual(["-only-testing:OppiTests/C", "-only-testing:OppiTests/D"]);
  });

  test("quarantine entries block once their decision date has passed", () => {
    const entry = (id: string, expires: string) => ({ id, owner: "o", reason: "r", addedAt: "2026-10-01", expires });
    const { active, expired } = splitQuarantine([entry("A", "2026-10-22"), entry("B", "2026-10-21")], "2026-10-22");
    expect(active.map((e) => e.id)).toEqual(["A"]);
    expect(expired.map((e) => e.id)).toEqual(["B"]);
  });

  test("failed tests come from the xcresult tree, nested suites included", () => {
    const tree = JSON.stringify({
      testNodes: [{
        nodeType: "Test Plan", children: [{
          nodeType: "Unit test bundle", children: [
            { nodeType: "Test Suite", children: [
              { nodeType: "Test Case", result: "Failed", nodeIdentifier: "SSHTerminalTests/aPasswordPrompt()" },
              { nodeType: "Test Case", result: "Passed", nodeIdentifier: "SSHTerminalTests/ok()" },
              { nodeType: "Test Suite", children: [{ nodeType: "Test Case", result: "Failed", nodeIdentifier: "Outer/Inner/x()" }] },
            ] },
          ],
        }],
      }],
    });
    expect(failedTestIds(tree)).toEqual(["SSHTerminalTests/aPasswordPrompt()", "Outer/Inner/x()"]);
    expect(failedTestIds("Error: bundle is incomplete")).toBeUndefined();
  });

  test("a selector matches listed tests by name or by type, ignoring Swift Testing's parameter lists on both sides", () => {
    const listed = ["FooTests/testB(arg:)", "Outer/Inner/test()"];
    expect(unmatchedSelectors(["OppiTests/FooTests/testB", "OppiTests/FooTests/testB(arg:)", "OppiTests/Outer/Inner", "OppiTests/Outer/Inner/test"], listed)).toEqual([]);
    expect(unmatchedSelectors(["OppiTests/Outer/Inne", "OppiTests/FooTests/testB/x"], listed)).toEqual(["OppiTests/Outer/Inne", "OppiTests/FooTests/testB/x"]);
  });

  test("reads the failures of a full shard's tests JSON, which is several MiB", () => {
    // ~0.7 KB per test, 4,300 tests: more than Bun's default 1 MiB spawn buffer.
    const printTree = `
      const cases = Array.from({ length: 4300 }, (_, i) => ({
        nodeType: "Test Case", result: i === 4000 ? "Failed" : "Passed", nodeIdentifier: "Suite/test" + i + "()",
        name: "test" + i + "()", details: "x".repeat(600),
      }));
      process.stdout.write(JSON.stringify({ testNodes: [{ nodeType: "Test Suite", children: cases }] }));`;
    const failures = readFailures(process.execPath, ["-e", printTree]);
    expect(failures).toEqual({ ids: ["Suite/test4000()"] });
  });

  test("an unreadable xcresulttool result is a reason that names what went wrong", () => {
    const failed = readFailures("/bin/sh", ["-c", "echo 'bad bundle' >&2; exit 3"]);
    expect(failed).not.toHaveProperty("ids");
    expect(failed).toHaveProperty("reason");
    const reason = (failed as { reason: string }).reason;
    expect(reason).toContain("3");
    expect(reason).toContain("bad bundle");
    const garbled = readFailures("/bin/sh", ["-c", "printf 'Error: incomplete'"]);
    expect(garbled).not.toHaveProperty("ids");
    expect(garbled).toHaveProperty("reason");
  });

  test("recorded seconds add up a type's test durations across shards and drop types the scan did not find", () => {
    const types: TestType[] = [
      { name: "MicTests", display: "Mic", tests: 3 },
      { name: "CacheTests", display: "Cache", tests: 1 },
    ];
    const testCase = (id: string, seconds: number) => ({ nodeType: "Test Case", nodeIdentifier: id, durationInSeconds: seconds });
    const shard = (...children: object[]) => JSON.stringify({ testNodes: [{ nodeType: "Test Suite", children }] });
    const weights = recordWeights(
      [
        shard(testCase("MicTests/idle()", 0.25), { nodeType: "Test Suite", children: [testCase("MicTests/sizes(_:)", 1.5), testCase("GoneTests/old()", 9)] }),
        shard(testCase("MicTests/more()", 0.5), testCase("CacheTests/evicts()", 0.0004)),
      ],
      types,
    );
    expect(weights).toEqual({ MicTests: 2.25, CacheTests: 0 });
  });

  test("a parameterized test costs the sum of its argument cases, though its own duration is their mean", () => {
    const types: TestType[] = [{ name: "MathTests", display: "Math", tests: 2 }];
    const arguments_ = (seconds: number[]) => seconds.map((durationInSeconds) => ({ nodeType: "Arguments", durationInSeconds }));
    const mean = (seconds: number[]) => seconds.reduce((sum, value) => sum + value, 0) / seconds.length;
    const json = JSON.stringify({
      testNodes: [{
        nodeType: "Test Suite",
        children: [
          { nodeType: "Test Case", nodeIdentifier: "MathTests/streams(chunk:)", durationInSeconds: mean([13, 2, 0.5]), children: arguments_([13, 2, 0.5]) },
          { nodeType: "Test Case", nodeIdentifier: "MathTests/plain()", durationInSeconds: 1 },
        ],
      }],
    });
    expect(recordWeights([json], types)).toEqual({ MathTests: 16.5 });
  });

  test("only a shard without a working simulator counts as such: a hang or crash in the tests is the change's", () => {
    const booted = "[sim-pool] Acquired slot 1\n[sim-pool] Log: /x/pool-1.log\n";
    expect(noSimulator({ code: 1, tests: 0 }, "[sim-pool] Acquired slot 1\nerror: simctl boot failed\n")).toBe(true);
    expect(noSimulator({ code: 1, tests: 0 }, `${booted}${NO_SIMULATOR_LINE}simulator X failed to reach boot-ready state\n`)).toBe(true);
    expect(noSimulator({ code: 1, tests: 0 }, booted)).toBe(false);
    expect(noSimulator({ code: 0, tests: 0 }, "")).toBe(false);
    expect(noSimulator({ code: 1, tests: 3 }, `${booted}${NO_SIMULATOR_LINE}x\n`)).toBe(false);
  });

  test("a shard that ran no tests is an infrastructure failure naming sim-pool's own error, not a test failure", () => {
    const busy = "[sim-pool] All 8 slots (slots 0-7) busy, waiting up to 60s...\nerror: all 8 simulator slots (slots 0-7) are busy or quarantined (waited 60s)\n";
    expect(infrastructureFailure({ code: 1, tests: 0 }, busy)).toBe(
      "the shard ran no tests (exit 1): all 8 simulator slots (slots 0-7) are busy or quarantined (waited 60s)",
    );
    expect(infrastructureFailure({ code: 1, tests: 0 }, "xcodebuild died\n")).toBe("the shard ran no tests (exit 1)");
    expect(infrastructureFailure({ code: 0, tests: 0 }, "")).toBe("the shard exited 0 but ran no tests");
    // A shard that ran tests and failed is a test failure, even with an `error:` line in its output.
    expect(infrastructureFailure({ code: 1, tests: 40 }, "error: something\n")).toBeUndefined();
    // A shard stopped for hanging is never a test failure, whatever it recorded before it was stopped.
    expect(infrastructureFailure({ code: 143, tests: 1200, hungAfter: 900 }, "")).toBe("the shard hung: stopped after holding its slot 900s (exit 143, 1200 tests recorded)");
  });

  test("the gate verdict keeps test failures and infrastructure failures apart", () => {
    expect(verdict([], [])).toBe("PASSED");
    expect(verdict(["shard-2"], [])).toBe("FAILED (test failures in shard-2)");
    expect(verdict([], ["shard-1"])).toBe("FAILED (INFRASTRUCTURE failure, no tests ran in shard-1)");
    expect(verdict(["shard-3"], ["shard-1"])).toBe("FAILED (test failures in shard-3; INFRASTRUCTURE failure, no tests ran in shard-1)");
    // A shard whose result cannot be read is never said to have run no tests.
    expect(verdict([], ["shard-1", "shard-3"], ["shard-3"])).toBe("FAILED (INFRASTRUCTURE failure, no tests ran in shard-1; INFRASTRUCTURE failure, result unreadable in shard-3)");
    // A hung shard is named for that, not for running no tests.
    expect(verdict([], ["shard-2"], [], ["shard-2"])).toBe("FAILED (INFRASTRUCTURE failure, hung past the shard cap in shard-2)");
  });

  test("a shard that holds its slot past the cap is stopped, and one still waiting for a slot is left alone", async () => {
    const dir = mkdtempSync(join(tmpdir(), "unit-shards-"));
    // Stopping a shard says so; in a gate's log, which echoes this test's output, that line would read like a real hang.
    const log = spyOn(console, "log").mockImplementation(() => {});
    try {
      // `command` stands for sim-pool; `printed` is what it said so far. The cap is 0.5 s, the grace 50 ms: long
      // enough for a loaded machine to start the shell below before the cap's SIGTERM reaches it.
      const attempt = async (printed: string, command: string[], observeMs: number) => {
        const output = join(dir, `shard-${Math.random()}.out`);
        writeFileSync(output, printed);
        const child = spawn(command[0], command.slice(1), { stdio: "ignore" });
        const ended = new Promise<string>((resolve) => child.on("exit", (_, signal) => resolve(signal ?? "exited")));
        const cap = stopHungShard(child, output, 0.5, "shard-1", 10, 50);
        const outcome = await Promise.race([ended, new Promise<string>((resolve) => setTimeout(() => resolve("still running"), observeMs))]);
        const hung = cap.hung();
        cap.clear();
        child.kill("SIGKILL");
        return { outcome, hung };
      };
      const slot = "[sim-pool] Acquired slot 2\n";
      expect(await attempt(slot, ["sleep", "30"], 3_000)).toEqual({ outcome: "SIGTERM", hung: true });
      // A run that ignores SIGTERM is killed once the grace is over (an ignored signal survives the exec).
      const deaf = ["sh", "-c", "trap '' TERM; exec sleep 30"];
      expect(await attempt(slot, deaf, 5_000)).toEqual({ outcome: "SIGKILL", hung: true });
      // Queued behind other lanes for a slot: not running yet, so not hung however long it waits.
      expect(await attempt("[sim-pool] All 8 slots (slots 0-7) busy, waiting up to 60s...\n", ["sleep", "30"], 600)).toEqual({ outcome: "still running", hung: false });
    } finally {
      log.mockRestore();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("a shard's test count is its xcresult's, and an unreadable result is reported as such, never as zero tests", () => {
    const dir = mkdtempSync(join(tmpdir(), "unit-shards-"));
    try {
      // The pool log's run line was glued to a simulator line and is not read at all: the count is the xcresult's.
      writeFileSync(join(dir, "pool.log"), "... Couldn't open .../Managed Pr✔ Test run with 5127 tests in 550 suites passed after 229.603 seconds.\n");
      const summary = (record: object) => {
        writeFileSync(join(dir, "summary.json"), JSON.stringify({ log_path: join(dir, "pool.log"), ...record }));
        return shardTests(join(dir, "summary.json"));
      };
      const counts = { bundle: "/r/Run.xcresult", result: "Passed", total: 5127, passed: 5127, failed: 0, skipped: 0, expectedFailures: 0, failures: [] };
      expect(summary({ exit_code: 0, test_results: counts })).toEqual({ tests: 5127 });
      // A UI run that died partway still lists the tests it reached: a test failure, not an infrastructure one.
      const died = summary({ exit_code: 65, test_results: { ...counts, result: "Failed", total: 2, passed: 1, failed: 1 } });
      expect(infrastructureFailure({ code: 65, ...died }, "")).toBeUndefined();
      // Stopped after its summary, xcodebuild left no readable bundle.
      const stopped = summary({ exit_code: 0, completion_hang_detected: true, test_results: { bundle: "/r/Run.xcresult", unreadable: "xcresulttool exit 1: Info.plist ... does not exist" } });
      expect(stopped).toEqual({ tests: 0, unreadable: "xcresulttool exit 1: Info.plist ... does not exist" });
      expect(infrastructureFailure({ code: 0, ...stopped }, "")).toBe("result unreadable (exit 0): xcresulttool exit 1: Info.plist ... does not exist");
      expect(summary({ exit_code: 1, incomplete: true }).unreadable).toContain("could not finish the run cleanly");
      // No summary, or one with no test run (a build that failed), ran nothing.
      expect(summary({ exit_code: 65 })).toEqual({ tests: 0 });
      expect(shardTests(undefined)).toEqual({ tests: 0 });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("xcresult summary JSON gives the verdict, counts, and each failing test with its message's first line", () => {
    const parsed = parseTestResults(JSON.stringify({
      result: "Failed", totalTestCount: 3, passedTests: 1, failedTests: 1, skippedTests: 1, expectedFailures: 0,
      testFailures: [
        { targetName: "OppiUITests", testIdentifierString: "ScheduleUITests/testSwipe()", testName: "testSwipe()", failureText: `Failed to tap "day"\n${"Other,\n".repeat(50)}` },
        { targetName: "OppiTests", testName: "late()", failureText: "x".repeat(900) },
      ],
    }));
    expect(parsed).toMatchObject({ result: "Failed", total: 3, passed: 1, failed: 1, skipped: 1, expectedFailures: 0 });
    expect(parsed?.failures[0]).toEqual({ test: "OppiUITests/ScheduleUITests/testSwipe()", message: 'Failed to tap "day"' });
    expect(parsed?.failures[1]).toEqual({ test: "OppiTests/late()", message: "x".repeat(400) });
    expect(parseTestResults(JSON.stringify({ result: "Passed", totalTestCount: 1 }))).toBeUndefined();
    expect(parseTestResults("Error: Info.plist does not exist")).toBeUndefined();
  });
});

describe("weightsFile", () => {
  test("a scratch worktree splits by the weights a gate in another worktree recorded, else by the seed", () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "unit-shards-weights-")));
    try {
      const git = (cwd: string, ...args: string[]) => expect(spawnSync("git", args, { cwd }).status).toBe(0);
      const main = join(root, "main");
      mkdirSync(main);
      git(main, "init", "-q");
      git(main, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init");
      const scratch = join(root, "scratch");
      git(main, "worktree", "add", "-q", "--detach", scratch);
      const seed = join(root, "seed.json");
      expect(weightsFile(scratch, seed)).toBe(seed);
      const recorded = join(main, ".git", "oppi", "unit-shard-seconds.json");
      mkdirSync(join(main, ".git", "oppi"));
      writeFileSync(recorded, "{}\n");
      expect(weightsFile(scratch, seed)).toBe(recorded);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("withoutQuarantined", () => {
  test("drops a type whose every test is quarantined, so no shard names a type that runs nothing", () => {
    const types: TestType[] = [
      { name: "Solo", display: "Solo", tests: 1 },
      { name: "Pair", display: "Pair", tests: 2 },
    ];
    const left = withoutQuarantined(types, ["OppiTests/Solo/only()", "OppiTests/Pair/one()"]);
    expect(left.map((type) => type.name)).toEqual(["Pair"]);
  });
});
