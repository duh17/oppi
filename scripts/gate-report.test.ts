import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import {
  budgetVerdict, failedTestsInOutput, flakesAt, flakesAtHead, guessCause, hiddenFlakesLine, loadBudgets, parseFlakes, recordRedLane, recordRerun, redLaneLine, xctestRerun,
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
    expect(guessCause("error: all 6 simulator slots (slots 0-5) are busy or quarantined (waited 60s)", []).evidence).toContain("busy or quarantined");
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

  test("failing tests come from the runners' FAILED lines and Vitest, not from XCTest lines a rerun may have cleared", () => {
    const output = [
      "Test Case '-[OppiUITests.A testFlaky]' failed (3.0 seconds).",
      "[ui-shards] FAILED OppiUITests/A/testRed",
      "[unit-shards] FAILED OppiTests/S/red()",
      "\x1b[31m FAIL \x1b[39m tests/a.test.ts > group > case",
      "(fail) group > case [1.00ms]",
      "(fail) group > case without a timing",
    ].join("\n");
    expect(failedTestsInOutput(output)).toEqual(["OppiUITests/A/testRed", "OppiTests/S/red()", "server/tests/a.test.ts > group > case", "group > case", "group > case without a timing"]);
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
