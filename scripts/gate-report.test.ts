import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import {
  budgetVerdict, evaluateVitestFileRerun, failedTestsInOutput, flakesAt, flakesAtHead, guessCause, hiddenFlakesLine, loadBudgets, parseFlakes, recordRedLane,
  recordRerun, redLaneLine, rerunVitestFailures, serverRunRecordPath, vitestExecutedFiles, vitestFullTestName, vitestNamePattern, vitestRerunCandidates,
  writeServerRunRecord, xctestRerun, type VitestJsonReport,
} from "./gate-report";

const temps: string[] = [];
afterEach(() => {
  for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
});

/** A git checkout with one commit, so the ledgers resolve `<git common dir>/oppi` and a HEAD. */
function checkout(): string {
  const dir = mkdtempSync(join(tmpdir(), "gate-report-"));
  temps.push(dir);
  const git = (...args: string[]) => Bun.spawnSync(["git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", ...args]);
  git("init", "-q");
  git("commit", "-q", "--allow-empty", "-m", "a");
  return dir;
}
const commit = (dir: string) => Bun.spawnSync(["git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "b"]);
const rows = (path: string) => readFileSync(path, "utf8").trim().split("\n").map((line) => JSON.parse(line));

/** A finished XCTest run of `cases` (`Class/test` -> passed or failed). */
function xctestLog(cases: Record<string, "passed" | "failed">, bundle = "OppiUITests"): string {
  const lines = Object.entries(cases).map(([id, result]) => {
    const [cls, name] = id.split("/");
    return `Test Case '-[${bundle}.${cls} ${name}]' started.\nTest Case '-[${bundle}.${cls} ${name}]' ${result} (31.5 seconds).`;
  });
  const failures = Object.values(cases).filter((result) => result === "failed").length;
  return `${lines.join("\n")}\nTest Suite 'Selected tests' ${failures ? "failed" : "passed"} at 2026-11-01 10:00:00.000.\n\t Executed ${lines.length} tests, with ${failures} failures (0 unexpected) in 90.0 (90.1) seconds\n`;
}

describe("rerun ledger", () => {
  test("every lane writes one shape; only passes on a rerun count as flaky gates, once per head", () => {
    const dir = checkout();
    const path = join(dir, ".git", "oppi", "test-flakes.jsonl");
    // A row from before lanes were recorded: the unit shards' pass-on-rerun.
    Bun.spawnSync(["mkdir", "-p", join(dir, ".git", "oppi")]);
    writeFileSync(path, `${JSON.stringify({ id: "OppiUITests/A/testX", head: "old", at: "2026-10-30T00:00:00.000Z" })}\n`);
    expect(recordRerun(dir, { id: "OppiUITests/A/testX", lane: "ui-ipad", profile: "ipad", outcome: "flaky" })).toBe(2);
    // The same gate (head) flaking again, and a failed rerun, are not more flaky gates.
    expect(recordRerun(dir, { id: "OppiUITests/A/testX", lane: "ui-iphone", profile: "iphone", outcome: "flaky" })).toBe(2);
    expect(recordRerun(dir, { id: "OppiUITests/A/testX", lane: "ui-ipad", profile: "ipad", outcome: "failed" })).toBe(2);
    commit(dir);
    expect(recordRerun(dir, { id: "OppiUITests/A/testX", lane: "ui-ipad", profile: "ipad", outcome: "flaky" })).toBe(3);
    const written = rows(path);
    expect(Object.keys(written[1]).sort()).toEqual(["at", "head", "id", "lane", "outcome", "profile"]);
    expect(written.slice(1).map((row) => [row.lane, row.profile, row.outcome])).toEqual([
      ["ui-ipad", "ipad", "flaky"], ["ui-iphone", "iphone", "flaky"], ["ui-ipad", "ipad", "failed"], ["ui-ipad", "ipad", "flaky"],
    ]);
    expect(parseFlakes(readFileSync(path, "utf8"))[0]).toMatchObject({ lane: "unit-full", profile: "iphone", outcome: "flaky" });
  });

  test("the summary names the flakes hidden at this head, once per test and lane, and says so when there are none", () => {
    const dir = checkout();
    expect(hiddenFlakesLine(flakesAtHead(dir))).toBe("no flakes hidden by rerun");
    recordRerun(dir, { id: "OppiTests/S/a()", lane: "unit-full", profile: "iphone", outcome: "flaky" });
    recordRerun(dir, { id: "OppiE2ETests/C/testY", lane: "e2e", profile: "iphone", outcome: "flaky" });
    recordRerun(dir, { id: "OppiE2ETests/C/testY", lane: "e2e", profile: "iphone", outcome: "flaky" });
    recordRerun(dir, { id: "OppiUITests/B/testZ", lane: "ui-ipad", profile: "ipad", outcome: "failed" });
    expect(hiddenFlakesLine(flakesAtHead(dir))).toBe("2 flakes hidden by rerun: OppiTests/S/a() (unit-full), OppiE2ETests/C/testY (e2e)");
    // Another head's flakes belong to another gate.
    const head = flakesAtHead(dir)[0].head;
    expect(flakesAt([{ id: "x", lane: "e2e", profile: null, head: "other", at: "", outcome: "flaky" }], head)).toEqual([]);
    // A directory outside any checkout has no ledger.
    const plain = mkdtempSync(join(tmpdir(), "gate-report-plain-"));
    temps.push(plain);
    expect(flakesAtHead(plain)).toEqual([]);
  });
});

describe("XCTest rerun candidates", () => {
  test("a finished run's failed tests are rerun; an unfinished run, a failure outside tests, or too many failures are not", () => {
    expect(xctestRerun(xctestLog({ "A/testOne": "passed", "A/testTwo": "failed", "B/testThree": "failed" }))).toEqual({
      ids: ["OppiUITests/A/testTwo", "OppiUITests/B/testThree"],
    });
    // The runner died after one test: later tests never started, so rerunning the failed one would pass a run that skipped them.
    const died = "Test Case '-[OppiUITests.A testOne]' failed (4.0 seconds).\n";
    expect(xctestRerun(died)).toHaveProperty("reason");
    expect(xctestRerun(xctestLog({ "A/testOne": "passed" }).replace("passed at", "failed at"))).toHaveProperty("reason");
    const many = Object.fromEntries(Array.from({ length: 6 }, (_, i) => [`A/test${i}`, "failed" as const]));
    expect((xctestRerun(xctestLog(many)) as { reason: string }).reason).toContain("6 failed tests");
  });
});

describe("red lanes", () => {
  test("the cause is guessed from the lane's output, and a named failing test outranks infrastructure noise", () => {
    const guess = (output: string, tests: string[] = []) => guessCause(output, tests).cause;
    expect(guess("[batch-gate] ios-unit: zero tests ran for OppiTests/A/b: no test matches the selector (see dev/testing/apple.md#gotchas)")).toBe("selector");
    expect(guess("error: zero tests ran for OppiUITests/X/testY: no test matches the selector (Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds)")).toBe("selector");
    expect(guess("unknown --test 'FooTest'")).toBe("selector");
    expect(guess("Compiler/linker errors (1):\n/x/Oppi/A.swift:12:3: error: cannot find 'x' in scope")).toBe("compile");
    expect(guess("[ui-shards] build failed (exit 65)")).toBe("compile");
    expect(guess("error: all 2 simulator slots (slots 8-9) are busy or quarantined (waited 60s)")).toBe("infra");
    expect(guess("[sim-pool] hang detected: no log, DerivedData, or build CPU progress for 180s (pid 9)")).toBe("infra");
    expect(guess("[ui-shards] FAILED (INFRASTRUCTURE failure, no tests ran in shard-1)")).toBe("infra");
    expect(guess("[sim-pool] hang detected: no log progress\nTest Case '-[OppiUITests.A testB]' failed (3.0 seconds).", ["OppiUITests/A/testB"])).toBe("test-failure");
    expect(guess(" FAIL  tests/a.test.ts > b > c")).toBe("test-failure");
    expect(guess("quarantine expired 2026-10-01: OppiUITests/A/testB (owner o, backlog k)")).toBe("quarantine");
    expect(guessCause("exit 1", []).cause).toBe("unknown");
    expect(guessCause("error: all 8 simulator slots (slots 0-7) are busy or quarantined (waited 60s)", []).evidence).toContain("busy or quarantined");
  });

  test("a named failing test outranks a compile line a passing test's own log carried", () => {
    // A server lane whose test fixture logs `server_update.install_failed` with an `error TS2322`
    // string: the build was fine, and the FAIL line names the test that actually failed.
    const output = [
      '·····{"ts":"2026-11-02T11:41:54.530Z","level":"warn","event":"server_update.install_failed","component":"server_update","version":"0.0.1","error":"src/server.ts(1,7): error TS2322: Type \'string\' is not assignable to type \'number\'."}',
      " FAIL  tests/durable-sessions.test.ts > durable-native threads > gives concurrent spawns of one name distinct worktrees",
    ].join("\n");
    expect(guessCause(output, failedTestsInOutput(output))).toEqual({
      cause: "test-failure",
      evidence: "server/tests/durable-sessions.test.ts > durable-native threads > gives concurrent spawns of one name distinct worktrees",
    });
    // A real compile failure, with no failing test named, is still the compile lane's answer.
    expect(guessCause("error TS2322: Type 'string' is not assignable to type 'number'.", []).cause).toBe("compile");
  });

  test("a test file that fails to load is a test failure, not a warn log line that quotes a type error", () => {
    // A 2026-12-05 land-queue gate: 2,206 tests passed, but one test file failed to load. The server's own
    // warn-level update log quoted an `error TS2322` string, so the lane was called compile.
    const warn = '{"ts":"2026-12-05T05:17:36.329Z","level":"warn","event":"server_update.install_failed","component":"server_update","version":"0.0.1","error":"src/server.ts(1,7): error TS2322: Type \'string\' is not assignable to type \'number\'."}';
    const output = [
      warn,
      " FAIL  tests/durable-sessions.test.ts [ tests/durable-sessions.test.ts ]",
      " Test Files  1 failed | 131 passed (132)",
      "      Tests  2206 passed (2206)",
    ].join("\n");
    expect(failedTestsInOutput(output)).toEqual(["server/tests/durable-sessions.test.ts"]);
    expect(guessCause(output, failedTestsInOutput(output))).toEqual({ cause: "test-failure", evidence: "server/tests/durable-sessions.test.ts" });
    // Even with no parsed test (the bug), the warn line alone is not compiler output and the FAIL line is the cause.
    expect(guessCause(output, [])).toEqual({ cause: "test-failure", evidence: "FAIL  tests/durable-sessions.test.ts [ tests/durable-sessions.test.ts ]" });
    expect(guessCause(warn, [])).toEqual({ cause: "unknown", evidence: null });
  });

  test("a bun test (fail) line names the failing test, and a passing test's name is not a cause", () => {
    // A 2026-12-05 land-queue gate: the harness lane ran `bun test`, one test failed, and the guess was
    // `selector`, matched on the name of a passing test (`unknown profile`) instead of the failing one.
    const output = [
      "[pre-push] (pass) batch gate plan > an unknown profile in a scope is an error [0.03ms]",
      "[pre-push] (pass) batch gate plan > an unknown test, an undeclared suite, or an unknown profile is an error, not an empty run [0.05ms]",
      "[pre-push] (fail) sim-pool CLI > post-build failed group query does not report CLI success [17494.12ms]",
      "[pre-push] 1 tests failed:",
      "[pre-push] (fail) sim-pool CLI > post-build failed group query does not report CLI success [17494.12ms]",
      "[pre-push]  307 pass",
      "[pre-push]  1 fail",
    ].join("\n");
    expect(failedTestsInOutput(output)).toEqual(["sim-pool CLI > post-build failed group query does not report CLI success"]);
    expect(guessCause(output, failedTestsInOutput(output))).toEqual({
      cause: "test-failure",
      evidence: "sim-pool CLI > post-build failed group query does not report CLI success",
    });
    expect(guessCause("[pre-push] (pass) batch gate plan > an unknown profile in a scope is an error [0.03ms]", [])).toEqual({ cause: "unknown", evidence: null });
  });

  test("a lost build volume is infrastructure, whatever compile errors and failed tests it left behind", () => {
    const output = [
      "[pre-push] [sim-pool] build volume lost: /x/clients/apple/.build/logs/build-1.log disappeared mid-build; stopping xcodebuild (pid 9) without retry",
      "[pre-push] Compiler/linker errors (1):",
      "[pre-push] /x/Oppi/A.swift:12:3: error: cannot find 'x' in scope",
      "[pre-push] error: INFRASTRUCTURE failure: build volume lost: /x/clients/apple/.build/logs/build-1.log disappeared mid-build; not a build or test failure of this change.",
      "[unit-shards] FAILED OppiTests/A/testB",
    ].join("\n");
    expect(guessCause(output, failedTestsInOutput(output))).toEqual({
      cause: "infra",
      evidence: "[pre-push] [sim-pool] build volume lost: /x/clients/apple/.build/logs/build-1.log disappeared mid-build; stopping xcodebuild (pid 9) without retry",
    });
    expect(guessCause("error: INFRASTRUCTURE failure: build volume missing: /x/.build links to /ram/x, but the build root /ram (OPPI_BUILD_ROOT) is not mounted.", []).cause).toBe("infra");
  });

  test("a full build disk or a broken compile cache is infrastructure, whatever compile errors and failed tests it left behind", () => {
    const full = [
      "error: unable to write file '/ram/x/dd/Build/Intermediates.noindex/Oppi.build/A.o': No space left on device",
      "/x/Oppi/A.swift:1:8: error: no such module 'OppiCore'",
      "[unit-shards] FAILED OppiTests/A/testB",
    ].join("\n");
    expect(guessCause(full, failedTestsInOutput(full))).toEqual({ cause: "infra", evidence: "error: unable to write file '/ram/x/dd/Build/Intermediates.noindex/Oppi.build/A.o': No space left on device" });
    expect(guessCause("Error: ENOSPC: no space left on device, write", []).cause).toBe("infra");
    const cas = "error: CAS error encountered during loading cached results: unexpected output schema for cached result\n/x/Oppi/B.swift:1:8: error: no such module 'Oppi'\n** TEST BUILD FAILED **";
    expect(guessCause(cas, []).cause).toBe("infra");
  });

  test("failing tests come from the runners' FAILED lines, Vitest, bun, and E2E's summary, not XCTest case lines a rerun may have cleared", () => {
    const output = [
      "Test Case '-[OppiUITests.A testFlaky]' failed (3.0 seconds).",
      "[ui-shards] FAILED OppiUITests/A/testRed",
      "[unit-shards] FAILED OppiTests/S/red()",
      "\x1b[31m FAIL \x1b[39m tests/a.test.ts > group > case",
      "(fail) group > case [1.00ms]",
      "(fail) group > case without a timing",
      "✘ OppiE2ETests/SessionLifecycleE2ETests/testStopMidStream(): XCTAssertTrue failed - Stop button never appeared",
      "✘ OppiE2ETests/SessionLifecycleE2ETests/testStopMidStream(): Health probe failed after the test",
      "✘ Test something() recorded an issue at A.swift:1:2: Expectation failed",
    ].join("\n");
    expect(failedTestsInOutput(output)).toEqual([
      "OppiUITests/A/testRed", "OppiTests/S/red()", "server/tests/a.test.ts > group > case",
      "group > case", "group > case without a timing",
      "OppiE2ETests/SessionLifecycleE2ETests/testStopMidStream",
    ]);
  });

  test("failed-tests CLI prints the log's failing test ids as JSON", () => {
    const dir = checkout();
    const log = join(dir, "lane.log");
    writeFileSync(log, [
      " FAIL  tests/a.test.ts > group > case",
      "[unit-shards] FAILED OppiTests/S/red()",
      "✘ OppiE2ETests/C/testY(): failed",
    ].join("\n"));
    const run = Bun.spawnSync(["bun", join(import.meta.dir, "gate-report.ts"), "failed-tests", log], { cwd: dir });
    expect(run.exitCode).toBe(0);
    expect(JSON.parse(run.stdout.toString())).toEqual(["OppiTests/S/red()", "server/tests/a.test.ts > group > case", "OppiE2ETests/C/testY"]);
  });

  test("a red lane of a land-queue batch is one ledger row with a labelled guess; outside a batch nothing is written", () => {
    const dir = checkout();
    const lane = { lane: "ui-ipad", profile: "ipad", exit: 1, seconds: 612, tests: ["OppiUITests/A/testB"], output: "Test Case '-[OppiUITests.A testB]' failed (3.0 seconds)." };
    expect(recordRedLane(dir, lane, {})).toMatchObject({ path: undefined, cause: "test-failure" });
    const written = recordRedLane(dir, lane, { LAND_QUEUE_BATCH: "b20261101-1", LAND_QUEUE_BRANCHES: "a,b" }, new Date("2026-11-01T12:00:00Z"));
    expect(written.path).toBe(join(dir, ".git", "oppi", "land-queue", "red-lanes.jsonl"));
    const [row] = rows(written.path!);
    expect(row).toEqual({
      at: "2026-11-01T12:00:00.000Z", batch: "b20261101-1", branches: ["a", "b"], head: row.head, lane: "ui-ipad", profile: "ipad", exit: 1, seconds: 612,
      tests: ["OppiUITests/A/testB"], cause_guess: "test-failure", cause_evidence: "OppiUITests/A/testB", cause_confirmed: null, logs: null,
    });
    expect(row.head).toMatch(/^[0-9a-f]{40}$/);
  });

  test("a red lane's logs and summaries outlive the scratch worktree that wrote them", () => {
    const dir = checkout();
    const wt = join(dir, "..", `${basename(dir)}-scratch`);
    temps.push(wt);
    Bun.spawnSync(["git", "-C", dir, "worktree", "add", "-q", "--detach", wt]);
    // `.build` is a link into a RAM-disk build root (OPPI_BUILD_ROOT), outside the checkout.
    const buildRoot = mkdtempSync(join(tmpdir(), "gate-report-build-root-"));
    temps.push(buildRoot);
    mkdirSync(join(wt, "clients", "apple"), { recursive: true });
    symlinkSync(buildRoot, join(wt, "clients", "apple", ".build"));
    const build = join(realpathSync.native(wt), "clients", "apple", ".build");
    const file = (path: string, text: string) => {
      mkdirSync(join(path, ".."), { recursive: true });
      writeFileSync(path, text);
      return path;
    };
    // A UI shard's output names its sim-pool log and summary; the summary names the log.
    const log = file(join(build, "logs", "pool-2-20261113.log"), "Test Case '-[OppiUITests.A testB]' failed (3.0 seconds).\n");
    const summary = file(join(build, "logs", "pool-2-20261113.summary.json"), JSON.stringify({ log_path: log }));
    const shard = file(join(build, "runs", "ui-1", "shards", "shard-1.out"), `Full log: ${log}\nArtifact: ${summary}\n`);
    const outside = file(join(dir, "..", `${basename(dir)}-elsewhere.log`), "not the checkout's\n");
    temps.push(outside);
    const output = `[ui-shards] shard 1/1: FAIL exit=65 tests=3 12s output=${shard}\n[ui-shards] see ${outside}\n`;

    const written = recordRedLane(wt, { lane: "ui-ipad", profile: "ipad", exit: 1, seconds: 60, tests: [], output }, { LAND_QUEUE_BATCH: "b20261113144359-1" });
    rmSync(wt, { recursive: true, force: true });
    rmSync(buildRoot, { recursive: true, force: true });

    const kept = join(realpathSync.native(dir), ".git", "oppi", "land-queue", "red-logs", "b20261113144359-1", "ui-ipad");
    expect(written.logs).toBe(kept);
    expect(rows(written.path!)[0].logs).toBe(kept);
    expect(readFileSync(join(kept, "clients/apple/.build/runs/ui-1/shards/shard-1.out"), "utf8")).toContain("Full log:");
    expect(readFileSync(join(kept, "clients/apple/.build/logs/pool-2-20261113.log"), "utf8")).toContain("testB]' failed");
    expect(existsSync(join(kept, "clients/apple/.build/logs/pool-2-20261113.summary.json"))).toBe(true);
    expect(readdirSync(kept)).toEqual(["clients"]);
    expect(redLaneLine("ui-ipad", written)).toEndWith(`; logs kept in ${kept}`);
  });

  test("the pre-push CLI records a failed server lane of a batch from its log", () => {
    const dir = checkout();
    const log = join(dir, "server.log");
    writeFileSync(log, " FAIL  tests/search-index.test.ts > search > ranks\n");
    const run = Bun.spawnSync(["bun", join(import.meta.dir, "gate-report.ts"), "red-lane", "--lane", "server-bun", "--exit", "1", "--seconds", "140", "--log", log], {
      cwd: dir, env: { ...process.env, LAND_QUEUE_BATCH: "b1" },
    });
    expect(run.exitCode).toBe(0);
    expect(rows(join(dir, ".git", "oppi", "land-queue", "red-lanes.jsonl"))[0]).toMatchObject({
      batch: "b1", lane: "server-bun", exit: 1, seconds: 140, tests: ["server/tests/search-index.test.ts > search > ranks"], cause_guess: "test-failure",
    });
  });
});

describe("lane budgets", () => {
  const budgets = {
    "unit-full": { measure: "longest-shard" as const, seconds: 240 },
    "ui-ipad": { measure: "median-test" as const, seconds: 45 },
    "server-bun": { measure: "wall" as const, seconds: 240 },
  };

  test("each lane is measured by its own budget; over budget is a warning that names the config", () => {
    expect(budgetVerdict("unit-full", { wall: 300, longestShard: 224 }, budgets)).toEqual({ line: "budget unit-full: longest shard 224s of 240s, wall 300s" });
    const over = budgetVerdict("unit-full", { wall: 330, longestShard: 261 }, budgets);
    expect(over.warning).toBe("WARNING unit-full over budget: longest shard 261s > 240s; budgets live in dev/testing/lane-budgets.json");
    expect(budgetVerdict("ui-ipad", { wall: 640, medianTest: 52.25, tests: 14 }, budgets).warning).toBe(
      "WARNING ui-ipad over budget: median test 52.3s > 45s over 14 tests; budgets live in dev/testing/lane-budgets.json",
    );
    expect(budgetVerdict("server-bun", { wall: 240 }, budgets)).toEqual({ line: "budget server-bun: wall 240s of 240s" });
    expect(budgetVerdict("e2e", { wall: 300 }, budgets)).toEqual({ line: "budget e2e: wall 300s, no budget" });
    expect(budgetVerdict("ui-ipad", { wall: 20, tests: 0 }, budgets)).toEqual({ line: "budget ui-ipad: wall 20s; median test not measured (budget 45s)" });
  });

  test("a budget file or entry that cannot be read is a warning, never a throw, and the readable entries still apply", () => {
    const dir = checkout();
    const path = join(dir, "budgets.json");
    writeFileSync(path, JSON.stringify({ server: { measure: "p90", seconds: 180 }, "unit-full": { measure: "longest-shard", seconds: 240 } }));
    const partly = loadBudgets(path);
    expect(partly.budgets).toEqual({ "unit-full": { measure: "longest-shard", seconds: 240 } });
    expect(partly.warnings).toEqual([expect.stringContaining("WARNING lane budget 'server' ignored")]);
    writeFileSync(path, "{ broken");
    const broken = loadBudgets(path);
    expect(broken.budgets).toEqual({});
    expect(broken.warnings).toEqual([expect.stringContaining("WARNING lane budgets unreadable, no lane has a budget")]);
  });
});

describe("vitest rerun, flake ratchet, and server-bun run record", () => {
  const reportFor = (serverDir: string, files: { file: string; status: "passed" | "failed"; message?: string; cases: { ancestors?: string[]; title: string; status: string }[] }[]): VitestJsonReport => ({
    success: files.every((f) => f.status === "passed"),
    testResults: files.map((f) => ({
      name: join(serverDir, f.file),
      status: f.status,
      message: f.message ?? "",
      assertionResults: f.cases.map((c) => ({
        ancestorTitles: c.ancestors ?? [],
        title: c.title,
        fullName: [...(c.ancestors ?? []), c.title].join(" "),
        status: c.status,
      })),
    })),
  });

  test("vitestFullTestName joins ancestors with ' > ' and vitestNamePattern escapes regex metacharacters", () => {
    expect(vitestFullTestName({ ancestorTitles: ["Outer.Suite", "Inner [2]"], title: "test (a+b) $1?" })).toBe("Outer.Suite > Inner [2] > test (a+b) $1?");
    expect(vitestFullTestName({ ancestorTitles: [], title: "top-level" })).toBe("top-level");
    const re = new RegExp(vitestNamePattern(["Outer.Suite > Inner [2] > test (a+b) $1?", "top-level"]));
    expect(re.test("Outer.Suite > Inner [2] > test (a+b) $1?")).toBe(true);
    expect(re.test("OuterXSuite > Inner [2] > test (a+b) $1?")).toBe(false);
    expect(re.test("top-level")).toBe(true);
    expect(re.test("top-level extra")).toBe(false);
  });

  test("vitestExecutedFiles keeps passed and rerun-cleared files with executed tests, dropping all-skipped and failed files", () => {
    const dir = checkout();
    const serverDir = join(dir, "server");
    mkdirSync(serverDir, { recursive: true });
    const report = reportFor(serverDir, [
      { file: "tests/a.test.ts", status: "passed", cases: [{ title: "ok", status: "passed" }] },
      { file: "tests/skipped.test.ts", status: "passed", cases: [{ title: "skip", status: "pending" }] },
      { file: "tests/flaky.test.ts", status: "failed", cases: [{ title: "f", status: "failed" }] },
      { file: "tests/red.test.ts", status: "failed", cases: [{ title: "r", status: "failed" }] },
    ]);
    expect(vitestExecutedFiles(report, serverDir)).toEqual(["tests/a.test.ts"]);
    expect(vitestExecutedFiles(report, serverDir, ["tests/flaky.test.ts"])).toEqual(["tests/a.test.ts", "tests/flaky.test.ts"]);
  });

  test("vitestRerunCandidates accepts <=5 clean test failures and rejects >5, suite/hook errors, unhandled errors, or missing reports", () => {
    const dir = checkout();
    const serverDir = join(dir, "server");
    mkdirSync(serverDir, { recursive: true });
    const ok = reportFor(serverDir, [
      { file: "tests/a.test.ts", status: "failed", cases: [{ ancestors: ["S"], title: "t1", status: "failed" }, { ancestors: ["S"], title: "t2", status: "passed" }] },
    ]);
    expect(vitestRerunCandidates(ok, "", serverDir)).toEqual({
      tests: [{ file: "tests/a.test.ts", fullTestName: "S > t1", id: "server/tests/a.test.ts > S > t1" }],
    });
    expect(vitestRerunCandidates(undefined, "", serverDir)).toHaveProperty("reason");
    expect((vitestRerunCandidates(ok, "     Errors  1 error\n", serverDir) as { reason: string }).reason).toContain("unhandled errors");
    const hookErr = reportFor(serverDir, [{ file: "tests/a.test.ts", status: "failed", message: "beforeAll boom", cases: [{ title: "t1", status: "skipped" }] }]);
    expect((vitestRerunCandidates(hookErr, "", serverDir) as { reason: string }).reason).toContain("suite-level failure");
    const noFailedCase = reportFor(serverDir, [{ file: "tests/a.test.ts", status: "failed", cases: [{ title: "t1", status: "passed" }] }]);
    expect((vitestRerunCandidates(noFailedCase, "", serverDir) as { reason: string }).reason).toContain("outside any test case");
    const sixFailed = reportFor(serverDir, [
      { file: "tests/a.test.ts", status: "failed", cases: Array.from({ length: 6 }, (_, i) => ({ title: `t${i}`, status: "failed" })) },
    ]);
    expect((vitestRerunCandidates(sixFailed, "", serverDir) as { reason: string }).reason).toContain("6 failed tests, more than the rerun limit of 5");
  });

  test("rerunVitestFailures passes a first-head flake, logs to test-flakes.jsonl, and fails on a second-head repeat flake", () => {
    const dir = checkout();
    const serverDir = join(dir, "server");
    mkdirSync(serverDir, { recursive: true });
    const initial = reportFor(serverDir, [
      { file: "tests/a.test.ts", status: "failed", cases: [{ ancestors: ["Suite"], title: "flaky (1)", status: "failed" }, { ancestors: ["Suite"], title: "ok", status: "passed" }] },
    ]);
    const calls: { file: string; pattern: string }[] = [];
    const passRunner = (file: string, pattern: string, reportPath: string) => {
      calls.push({ file, pattern });
      writeFileSync(reportPath, JSON.stringify(reportFor(serverDir, [
        { file, status: "passed", cases: [{ ancestors: ["Suite"], title: "flaky (1)", status: "passed" }, { ancestors: ["Suite"], title: "ok", status: "skipped" }] },
      ])));
      return { exitCode: 0, output: "" };
    };

    // First head: flake passes, recorded in test-flakes.jsonl, hidden flake line printed.
    const first = rerunVitestFailures({ cwd: dir, serverDir, report: initial, logText: "", runner: passRunner });
    expect(first.cleared).toBe(true);
    expect(first.flaky).toEqual(["server/tests/a.test.ts > Suite > flaky (1)"]);
    expect(first.failing).toEqual([]);
    expect(first.clearedFiles).toEqual(["tests/a.test.ts"]);
    expect(calls).toEqual([{ file: "tests/a.test.ts", pattern: "^(?:Suite > flaky \\(1\\))$" }]);
    expect(first.lines.join("\n")).toContain("FLAKY server/tests/a.test.ts > Suite > flaky (1): failed, then passed on rerun (flaked in 1 gate");
    expect(first.lines.join("\n")).toContain("1 flake hidden by rerun: server/tests/a.test.ts > Suite > flaky (1) (server-bun)");
    const ledger = rows(join(dir, ".git", "oppi", "test-flakes.jsonl"));
    expect(ledger).toHaveLength(1);
    expect(ledger[0]).toMatchObject({ id: "server/tests/a.test.ts > Suite > flaky (1)", lane: "server-bun", profile: null, outcome: "flaky" });

    // Second head (new commit): same test flakes again -> 2-head repeat flake ratchet FAILS the lane!
    commit(dir);
    const second = rerunVitestFailures({ cwd: dir, serverDir, report: initial, logText: "", runner: passRunner });
    expect(second.cleared).toBe(false);
    expect(second.failing).toEqual(["server/tests/a.test.ts > Suite > flaky (1)"]);
    expect(second.flaky).toEqual([]);
    expect(second.lines.join("\n")).toContain("FLAKY AGAIN server/tests/a.test.ts > Suite > flaky (1): failed, then passed on rerun, and has flaked in 2 gates");
    expect(second.lines.join("\n")).not.toContain("hidden by rerun");
  });

  test("rerunVitestFailures stays red when a test fails again, is skipped on rerun, or exits non-zero outside tests", () => {
    const dir = checkout();
    const serverDir = join(dir, "server");
    mkdirSync(serverDir, { recursive: true });
    const twoFailed = reportFor(serverDir, [
      { file: "tests/a.test.ts", status: "failed", cases: [{ title: "flaky", status: "failed" }, { title: "broken", status: "failed" }] },
    ]);
    // Partial pass: flaky passes, broken fails again -> lane stays red with only broken in failing.
    const partial = rerunVitestFailures({
      cwd: dir,
      serverDir,
      report: twoFailed,
      logText: "",
      runner: (file, _pattern, reportPath) => {
        writeFileSync(reportPath, JSON.stringify(reportFor(serverDir, [
          { file, status: "failed", cases: [{ title: "flaky", status: "passed" }, { title: "broken", status: "failed" }] },
        ])));
        return { exitCode: 1, output: "" };
      },
    });
    expect(partial.cleared).toBe(false);
    expect(partial.flaky).toEqual(["server/tests/a.test.ts > flaky"]);
    expect(partial.failing).toEqual(["server/tests/a.test.ts > broken"]);

    // Skipped on rerun (e.g. pattern miss) never passes even with exitCode 0.
    const skippedEval = evaluateVitestFileRerun(
      reportFor(serverDir, [{ file: "tests/a.test.ts", status: "passed", cases: [{ title: "flaky", status: "skipped" }] }]),
      0,
      "",
      serverDir,
      [{ file: "tests/a.test.ts", fullTestName: "flaky", id: "server/tests/a.test.ts > flaky" }],
    );
    expect([...skippedEval.passed]).toEqual([]);
    expect([...skippedEval.failed]).toEqual(["server/tests/a.test.ts > flaky"]);

    // All tests passed in JSON, but Vitest exited non-zero (e.g. teardown/crash): clear none.
    const nonzeroEval = evaluateVitestFileRerun(
      reportFor(serverDir, [{ file: "tests/a.test.ts", status: "passed", cases: [{ title: "flaky", status: "passed" }] }]),
      1,
      "",
      serverDir,
      [{ file: "tests/a.test.ts", fullTestName: "flaky", id: "server/tests/a.test.ts > flaky" }],
    );
    expect([...nonzeroEval.passed]).toEqual([]);
    expect([...nonzeroEval.failed]).toEqual(["server/tests/a.test.ts > flaky"]);
  });

  test("server-record CLI writes per-worktree server-bun-last.json and red-lane --tests-file overrides log parsing", () => {
    const dir = checkout();
    const serverDir = join(dir, "server");
    mkdirSync(serverDir, { recursive: true });
    const reportPath = join(dir, "vitest.json");
    writeFileSync(reportPath, JSON.stringify(reportFor(serverDir, [
      { file: "tests/z.test.ts", status: "passed", cases: [{ title: "ok", status: "passed" }] },
      { file: "tests/a.test.ts", status: "passed", cases: [{ title: "ok", status: "passed" }] },
    ])));
    const rec = Bun.spawnSync(["bun", join(import.meta.dir, "gate-report.ts"), "server-record", "--server-dir", serverDir, "--report", reportPath, "--mode", "full"], { cwd: dir });
    expect(rec.exitCode).toBe(0);
    const saved = JSON.parse(readFileSync(serverRunRecordPath(dir)!, "utf8"));
    expect(saved).toMatchObject({ mode: "full", files: ["tests/a.test.ts", "tests/z.test.ts"] });
    expect(saved.head).toMatch(/^[0-9a-f]{40}$/);

    // red-lane --tests-file records only the tests that stayed red, not flakes cleared by rerun.
    const log = join(dir, "server.log");
    const failedFile = join(dir, "failed.json");
    writeFileSync(log, " FAIL  tests/flaky.test.ts > cleared\n FAIL  tests/real.test.ts > broken\n");
    writeFileSync(failedFile, JSON.stringify(["server/tests/real.test.ts > broken"]));
    const red = Bun.spawnSync(
      ["bun", join(import.meta.dir, "gate-report.ts"), "red-lane", "--lane", "server-bun", "--exit", "1", "--seconds", "42", "--log", log, "--tests-file", failedFile],
      { cwd: dir, env: { ...process.env, LAND_QUEUE_BATCH: "b2" } },
    );
    expect(red.exitCode).toBe(0);
    expect(rows(join(dir, ".git", "oppi", "land-queue", "red-lanes.jsonl"))[0]).toMatchObject({
      batch: "b2", lane: "server-bun", tests: ["server/tests/real.test.ts > broken"], cause_guess: "test-failure",
    });

    // Helper sanity: writeServerRunRecord updates existing record atomically.
    writeServerRunRecord(dir, "changed", ["tests/only.test.ts"]);
    expect(JSON.parse(readFileSync(serverRunRecordPath(dir)!, "utf8"))).toMatchObject({ mode: "changed", files: ["tests/only.test.ts"] });
    // A run over an edited server/ did not test HEAD: nothing is recorded.
    writeFileSync(join(serverDir, "edited.ts"), "");
    expect(writeServerRunRecord(dir, "full", ["tests/dirty.test.ts"])).toBeUndefined();
    expect(JSON.parse(readFileSync(serverRunRecordPath(dir)!, "utf8"))).toMatchObject({ mode: "changed", files: ["tests/only.test.ts"] });
  });
});
