import { describe, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { declarations, executedTests, planGate, PROFILE_SCOPE_CAPABILITY, TESTS_VALID } from "./batch-gate";

const sources: Record<string, string[]> = {
  OppiTests: [
    "struct FooTests { @Test func a() {} }\n",
    "struct BarTests { @Test func baz() {} }\n",
    "// mock the actor APIClient\n// struct GhostTests {}\n/* and the class Legacy */\nstruct APIClientTests { @Test func a() {} }\nlet url = \"https://x.test\"; struct AfterUrlTests { @Test func b() {} }\n",
    "struct Alice { func helper() {} }\n",
  ],
  OppiUITests: ["final class ChatRoutesUITests: XCTestCase { func testOpen() {} }\n", "struct SharedSupportTests {}\n"],
  OppiE2ETests: [
    "final class ChatE2ETests: E2ETestCase {}\n",
    "extension ChatE2ETests { func testSend() {} }\n",
    "struct SharedSupportTests {}\n",
    "final class PairTwoE2ETests: E2ETestCase { func testPair() async throws { let f = try TwoServerFixture.load() } }\n",
    "struct TwoServerFixture { static func load() {} }\nfinal class HelperE2ETests: XCTestCase { func testHelper() {} }\n",
    "// calls TwoServerFixture.load() elsewhere\nfinal class QuotedE2ETests: E2ETestCase { func testQuoted() {} }\n",
  ],
};
const types = (target: string) => declarations(sources[target] ?? []);

const onlyTesting = (step: { command: string; args: string[] }) =>
  step.command === "bun" ? step.args.slice(step.args.lastIndexOf("--") + 1).map((filter) => `-only-testing:${filter}`) : step.args.filter((arg) => arg.startsWith("-only-testing:"));

describe("batch gate plan", () => {
  test("named unit and server selectors are plan-checked, not given gate lanes; UI and E2E do", () => {
    const plan = planGate("/wt", [
      "OppiTests/FooTests",
      "OppiTests/BarTests/baz()",
      "OppiUITests/ChatRoutesUITests",
      "server/tests/cli-a.test.ts",
      "tests/mcp-service.test.ts",
      "OppiE2ETests/ChatE2ETests/testSend",
      "e2e-group:gate",
    ], ["iphone", "ipad"], types);
    expect(plan.errors).toEqual([]);
    expect(plan.unit).toEqual(["OppiTests/FooTests", "OppiTests/BarTests/baz()"]);
    expect(plan.server).toEqual(["tests/cli-a.test.ts", "tests/mcp-service.test.ts"]);
    expect(plan.lanes.map((lane) => lane.name)).toEqual(["ui-iphone", "ui-ipad", "e2e"]);
    const uiLane = (profile: string) => plan.lanes.find((lane) => lane.name === `ui-${profile}`)!.steps;
    expect(uiLane("ipad").map((step) => [step.command, step.args.slice(5)])).toEqual([
      ["bun", ["--profile", "ipad", "--", "OppiUITests/ChatRoutesUITests"]],
    ]);
    expect(uiLane("iphone")[0].args.slice(1, 5)).toEqual(["lane", "--", "bun", "scripts/ui-shards.ts"]);
    expect(uiLane("iphone")[0].env?.OPPI_ROOT).toBe("/wt");
    const e2e = plan.lanes.find((lane) => lane.name === "e2e")!.steps;
    expect(e2e.map((step) => step.args)).toEqual([
      ["--native", "--only-testing", "OppiE2ETests/ChatE2ETests/testSend"],
      ["--group", "gate"],
    ]);
  });

  test("E2E is planned only when a selector names it", () => {
    expect(planGate("/wt", ["OppiTests/FooTests", "server/tests/cli-a.test.ts"], [], types).lanes).toEqual([]);
    expect(planGate("/wt", ["OppiUITests/ChatRoutesUITests"], [], types).lanes.map((lane) => lane.name)).toEqual(["ui-iphone"]);
    expect(planGate("/wt", ["e2e-group:gate"], [], types).lanes.map((lane) => lane.name)).toEqual(["e2e"]);
  });

  test("a UI test scoped to a profile runs only on that profile's lane", () => {
    const lanes = planGate("/wt", [
      "OppiUITests/ChatRoutesUITests@iphone",
      "OppiUITests/SharedSupportTests@iphone,ipad",
      "OppiUITests/ChatRoutesUITests/testOpen@ipad",
      "OppiUITests/ChatRoutesUITests@iphone",
      "OppiUITests/SharedSupportTests",
    ], [], types);
    expect(lanes.errors).toEqual([]);
    const only = (name: string) => onlyTesting(lanes.lanes.find((lane) => lane.name === name)!.steps[0]);
    expect(lanes.lanes.map((lane) => lane.name)).toEqual(["ui-iphone", "ui-ipad"]);
    expect(only("ui-iphone")).toEqual(["-only-testing:OppiUITests/ChatRoutesUITests", "-only-testing:OppiUITests/SharedSupportTests"]);
    expect(only("ui-ipad")).toEqual(["-only-testing:OppiUITests/SharedSupportTests", "-only-testing:OppiUITests/ChatRoutesUITests/testOpen"]);
  });

  test("an unscoped UI test runs on every --profile; a scope overrides it; non-UI scopes change nothing", () => {
    const lanes = planGate("/wt", [
      "OppiUITests/ChatRoutesUITests",
      "OppiUITests/SharedSupportTests@duo",
      "OppiTests/FooTests@ipad",
      "OppiTests/FooTests",
      "tests/mcp-service.test.ts@ipad",
      "OppiE2ETests/ChatE2ETests/testSend@ipad",
    ], ["iphone", "ipad"], types);
    expect(lanes.errors).toEqual([]);
    const only = (name: string) => onlyTesting(lanes.lanes.find((lane) => lane.name === name)!.steps[0]);
    expect(lanes.lanes.map((lane) => lane.name)).toEqual(["ui-iphone", "ui-ipad", "ui-duo", "e2e"]);
    expect(only("ui-iphone")).toEqual(["-only-testing:OppiUITests/ChatRoutesUITests"]);
    expect(only("ui-ipad")).toEqual(["-only-testing:OppiUITests/ChatRoutesUITests"]);
    expect(only("ui-duo")).toEqual(["-only-testing:OppiUITests/SharedSupportTests"]);
    expect(lanes.lanes.find((lane) => lane.name === "e2e")!.steps.map((step) => step.args)).toEqual([["--native", "--only-testing", "OppiE2ETests/ChatE2ETests/testSend"]]);
  });

  test("an unknown profile in a scope is an error", () => {
    const plan = planGate("/wt", ["OppiUITests/ChatRoutesUITests@watch", "OppiUITests/ChatRoutesUITests@"], [], types);
    expect(plan.errors).toEqual([
      "unknown profile 'watch' in --test 'OppiUITests/ChatRoutesUITests@watch' (iphone, ipad, duo)",
      "unknown profile '' in --test 'OppiUITests/ChatRoutesUITests@' (iphone, ipad, duo)",
    ]);
  });

  test("a suite that needs the second server runs through the two-server wrapper, one step per selector", () => {
    const plan = planGate("/wt", [
      "OppiE2ETests/PairTwoE2ETests",
      "OppiE2ETests/ChatE2ETests/testSend",
      "PairTwoE2ETests/testPair",
      "OppiE2ETests/HelperE2ETests",
      "OppiE2ETests/QuotedE2ETests",
    ], [], types);
    expect(plan.errors).toEqual([]);
    const steps = plan.lanes.find((lane) => lane.name === "e2e")!.steps;
    expect(steps.map((step) => [step.command, step.args, step.env?.TWO_SERVER_TEST])).toEqual([
      ["/wt/clients/apple/scripts/e2e.sh", ["--native", "--only-testing", "OppiE2ETests/ChatE2ETests/testSend"], undefined],
      ["/wt/clients/apple/scripts/e2e.sh", ["--native", "--only-testing", "OppiE2ETests/HelperE2ETests"], undefined],
      ["/wt/clients/apple/scripts/e2e.sh", ["--native", "--only-testing", "OppiE2ETests/QuotedE2ETests"], undefined],
      ["bun", ["/wt/server/scripts/e2e-two-server.ts"], "PairTwoE2ETests"],
      ["bun", ["/wt/server/scripts/e2e-two-server.ts"], "PairTwoE2ETests/testPair"],
    ]);
    expect(steps.every((step) => step.requireTests && step.env?.OPPI_ROOT === "/wt")).toBe(true);
  });

  test("a bare suite plans exactly like its prefixed form, on the one target that declares it", () => {
    const bare = planGate("/wt", ["FooTests", "BarTests/baz()", "ChatRoutesUITests", "ChatE2ETests/testSend"], ["iphone", "ipad"], types);
    const prefixed = planGate(
      "/wt",
      ["OppiTests/FooTests", "OppiTests/BarTests/baz()", "OppiUITests/ChatRoutesUITests", "OppiE2ETests/ChatE2ETests/testSend"],
      ["iphone", "ipad"],
      types,
    );
    expect(bare.errors).toEqual([]);
    expect(bare.lanes).toEqual(prefixed.lanes);
    expect(bare.unit).toEqual(prefixed.unit);
    expect(bare.server).toEqual(prefixed.server);
    expect(bare.resolutions).toEqual([
      "--test 'FooTests' resolved to OppiTests/FooTests",
      "--test 'BarTests/baz()' resolved to OppiTests/BarTests/baz()",
      "--test 'ChatRoutesUITests' resolved to OppiUITests/ChatRoutesUITests",
      "--test 'ChatE2ETests/testSend' resolved to OppiE2ETests/ChatE2ETests/testSend",
    ]);
    expect(prefixed.resolutions).toEqual([]);
  });

  test("a bare suite no target declares, or two targets declare, or with an undeclared test, is an error", () => {
    const plan = planGate("/wt", ["NoSuchTests", "NoSuchTests/a", "SharedSupportTests", "FooTests/baz()", "server", "OppiTests", "APIClient", "OppiTests/APIClient", "Legacy", "Alice", "GhostTests", "OppiTests/Alice/helper", "AfterUrlTests", "APIClientTests", "FooTests/zzz"], [], types);
    expect(plan.errors).toEqual([
      "unknown --test 'NoSuchTests': no test target declares NoSuchTests",
      "unknown --test 'NoSuchTests/a': no test target declares NoSuchTests",
      "ambiguous --test 'SharedSupportTests': declared in 2 test targets; use 'OppiUITests/SharedSupportTests' or 'OppiE2ETests/SharedSupportTests'",
      "unknown --test 'server'",
      "unknown --test 'OppiTests'",
      "unknown --test 'APIClient'",
      "unknown --test 'Legacy'",
      "unknown --test 'Alice'",
      "unknown --test 'GhostTests': no test target declares GhostTests",
      "--test 'OppiTests/FooTests/baz()': FooTests declares no test baz()",
      "--test 'OppiTests/APIClient': OppiTests declares no type APIClient",
      "--test 'OppiTests/FooTests/zzz': FooTests declares no test zzz",
    ]);
    expect(plan.resolutions).toEqual([
      "--test 'AfterUrlTests' resolved to OppiTests/AfterUrlTests",
      "--test 'APIClientTests' resolved to OppiTests/APIClientTests",
    ]);
  });

  test("an unknown test, an undeclared suite, or an unknown profile is an error, not an empty run", () => {
    const plan = planGate(
      "/wt",
      [
        "ChatRoutesUITest",
        "server/tests/../../etc.test.ts",
        "OppiUITests/ChatRouteUITests",
        "OppiTests/FooTest",
        "OppiTests/BarTests/bax()",
        "OppiTests/FooTests/baz()",
        "OppiE2ETests/ChatE2ETests/testSendMesage",
      ],
      ["watch"],
      types,
    );
    expect(plan.errors).toEqual([
      "unknown --test 'ChatRoutesUITest'",
      "unknown --test 'server/tests/../../etc.test.ts'",
      "unknown --profile 'watch' (iphone, ipad, duo)",
      "--test 'OppiTests/FooTest': OppiTests declares no type FooTest",
      "--test 'OppiTests/BarTests/bax()': BarTests declares no test bax()",
      "--test 'OppiTests/FooTests/baz()': FooTests declares no test baz()",
      "--test 'OppiUITests/ChatRouteUITests': OppiUITests declares no type ChatRouteUITests",
      "--test 'OppiE2ETests/ChatE2ETests/testSendMesage': ChatE2ETests declares no test testSendMesage",
    ]);
  });

  test("every E2E step must run at least one test", () => {
    const plan = planGate("/wt", ["OppiE2ETests/ChatE2ETests/testSend", "e2e-group:gate"], [], types);
    expect(plan.lanes.find((lane) => lane.name === "e2e")?.steps.map((step) => step.requireTests)).toEqual([true, true]);
  });

  test("a sim-pool run's executed tests come from its xcresult counts, not its log", () => {
    const dir = mkdtempSync(join(tmpdir(), "batch-gate-"));
    try {
      const run = (summary: object) => {
        writeFileSync(join(dir, "run.log"), "Test Suite 'Selected tests' passed at 2026-10-22 10:00:00.000.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n");
        writeFileSync(join(dir, "s.json"), JSON.stringify({ log_path: join(dir, "run.log"), ...summary }));
        return executedTests(`noise\nArtifact: ${join(dir, "s.json")}\n`);
      };
      const counts = { bundle: "/r/Run.xcresult", result: "Passed", total: 12, passed: 12, failed: 0, skipped: 0, expectedFailures: 0, failures: [] };
      expect(run({ test_results: counts })).toEqual({ tests: 12 });
      expect(run({ test_results: { ...counts, result: "Skipped", passed: 0, skipped: 12 } })).toEqual({ tests: 0 });
      expect(run({ test_results: { bundle: "/r/Run.xcresult", unreadable: "no Info.plist" } })).toEqual({ unreadable: "no Info.plist" });
      expect(run({})).toEqual({ tests: 0 });
      expect(executedTests("no artifact line")).toEqual({ tests: 0 });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

/** A checkout whose stand-in sim-pool records its cwd, OPPI_ROOT, and OPPI_SIM_POOL_GATE in `<real>/seen`. */
function fakeCheckout(real: string): string {
  const checkout = join(real, "checkout");
  const scripts = join(checkout, "clients", "apple", "scripts");
  mkdirSync(scripts, { recursive: true });
  mkdirSync(join(checkout, "clients", "apple", "OppiTests"), { recursive: true });
  mkdirSync(join(checkout, "server", "scripts"), { recursive: true });
  writeFileSync(join(checkout, "clients", "apple", "OppiTests", "FooTests.swift"), "struct FooTests { @Test func a() {} }\n");
  writeFileSync(join(checkout, "server", "scripts", "ensure-installed-deps.mjs"), "");
  writeFileSync(join(scripts, "sim-pool.sh"), `#!/bin/sh
echo "$PWD $OPPI_ROOT $OPPI_SIM_POOL_GATE" > "${real}/seen"
echo "✔ Test run with 1 test in 1 suite passed after 0.1 seconds." > "${real}/run.log"
echo '{"log_path":"${real}/run.log","test_results":{"bundle":"${real}/Run.xcresult","result":"Passed","total":1,"passed":1,"failed":0,"skipped":0,"expectedFailures":0,"failures":[]}}' > "${real}/summary.json"
echo "Artifact: ${real}/summary.json"
`);
  chmodSync(join(scripts, "sim-pool.sh"), 0o755);
  return checkout;
}

describe("batch gate capability probe", () => {
  test("--supports-profile-scope prints the capability line and exits 0 without a checkout", () => {
    const run = Bun.spawnSync(["bun", join(import.meta.dir, "batch-gate.ts"), "--supports-profile-scope"], { cwd: tmpdir(), stdout: "pipe", stderr: "pipe" });
    expect(run.exitCode).toBe(0);
    expect(run.stdout.toString()).toBe(`${PROFILE_SCOPE_CAPABILITY}\n`);
  });

  test("a gate run without --with-pre-push is refused", () => {
    const dir = mkdtempSync(join(tmpdir(), "batch-gate-no-hook-"));
    try {
      const checkout = fakeCheckout(realpathSync.native(dir));
      const run = Bun.spawnSync(["bun", join(import.meta.dir, "batch-gate.ts"), "--worktree", checkout], { stdout: "pipe", stderr: "pipe" });
      expect(run.exitCode).toBe(2);
      expect(run.stderr.toString()).toContain("--with-pre-push");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("batch gate --check-tests", () => {
  test("a value the gate would refuse exits 2 with the gate's reason", () => {
    const dir = mkdtempSync(join(tmpdir(), "batch-gate-check-"));
    try {
      const checkout = fakeCheckout(realpathSync.native(dir));
      const run = Bun.spawnSync(["bun", join(import.meta.dir, "batch-gate.ts"), "--worktree", checkout, "--check-tests", "--test", "server"], {
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(run.exitCode).toBe(2);
      expect(run.stderr.toString()).toContain("test-problem: unknown --test 'server'");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("a declared selector passes without running a lane", () => {
    const dir = mkdtempSync(join(tmpdir(), "batch-gate-check-ok-"));
    try {
      const real = realpathSync.native(dir);
      const checkout = fakeCheckout(real);
      const run = Bun.spawnSync(["bun", join(import.meta.dir, "batch-gate.ts"), "--worktree", checkout, "--check-tests", "--test", "OppiTests/FooTests"], {
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(run.exitCode).toBe(0);
      expect(run.stdout.toString()).toContain(TESTS_VALID);
      expect(() => readFileSync(join(real, "seen"))).toThrow();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
