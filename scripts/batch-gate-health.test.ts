import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Each test spawns the gate, which spawns git, node, and the stand-in runners.
setDefaultTimeout(60_000);

const gate = join(import.meta.dir, "batch-gate.ts");
const temps: string[] = [];
afterEach(() => {
  for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
});

/**
 * A stand-in for sim-pool.sh or e2e.sh: call N appends its arguments to `<name>.calls`, copies
 * `<name>-N.log` into the log its summary names, records `<name>-N.results` as the summary's
 * xcresult counts, prints the `Artifact:` line, and exits with `<name>-N.exit`.
 */
function fakeRunner(state: string, name: string): string {
  return `#!/bin/sh
n=$(( $(cat "${state}/${name}.count" 2>/dev/null || echo 0) + 1 ))
echo $n > "${state}/${name}.count"
echo "$*" >> "${state}/${name}.calls"
log="${state}/${name}-run-$n.log"
cp "${state}/${name}-$n.log" "$log" 2>/dev/null || : > "$log"
results=$(cat "${state}/${name}-$n.results" 2>/dev/null || echo '${JSON.stringify(counts(1))}')
echo "{\\"log_path\\":\\"$log\\",\\"test_results\\":$results}" > "${state}/${name}-$n.summary.json"
echo "Artifact: ${state}/${name}-$n.summary.json"
exit $(cat "${state}/${name}-$n.exit" 2>/dev/null || echo 0)
`;
}

/** A git checkout (on `main`) of an Oppi tree whose pre-push, sim-pool.sh and e2e.sh are stand-ins. */
function fakeCheckout() {
  const root = realpathSync.native(mkdtempSync(join(tmpdir(), "batch-gate-health-")));
  temps.push(root);
  const checkout = join(root, "checkout");
  const state = join(root, "state");
  const apple = join(checkout, "clients", "apple");
  for (const dir of [state, join(apple, "scripts"), join(apple, "OppiTests"), join(apple, "OppiE2ETests"), join(checkout, "server", "scripts"), join(checkout, "dev", "testing"), join(checkout, ".githooks")]) {
    mkdirSync(dir, { recursive: true });
  }
  writeFileSync(join(apple, "OppiTests", "FooTests.swift"), "struct FooTests { @Test func a() {} func helper() {} }\n");
  writeFileSync(join(apple, "OppiE2ETests", "ChatE2ETests.swift"), "final class ChatE2ETests: E2ETestCase { func testSend() {} func testOther() {} }\n");
  writeFileSync(join(checkout, "server", "scripts", "ensure-installed-deps.mjs"), "");
  writeFileSync(join(checkout, ".githooks", "pre-push"), `#!/bin/bash
set -euo pipefail
if [[ -n "\${OPPI_PRE_PUSH_NAMED_TESTS:-}" && -n "\${HOOK_CAPTURE:-}" ]]; then printf '%s\\n' "$OPPI_PRE_PUSH_NAMED_TESTS" > "$HOOK_CAPTURE"; fi
exit 0
`);
  chmodSync(join(checkout, ".githooks", "pre-push"), 0o755);
  for (const name of ["sim-pool", "e2e"]) {
    writeFileSync(join(apple, "scripts", `${name}.sh`), fakeRunner(state, name));
    chmodSync(join(apple, "scripts", `${name}.sh`), 0o755);
  }
  const git = (...args: string[]) => {
    const run = Bun.spawnSync(["git", "-C", checkout, "-c", "user.name=t", "-c", "user.email=t@t", ...args]);
    if (run.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${run.stderr.toString()}`);
  };
  git("init", "-q", "-b", "main");
  git("add", ".");
  git("commit", "-q", "-m", "base");
  const script = (name: string, runs: { log?: string; exit?: number; results?: object }[]) => runs.forEach((run, index) => {
    if (run.log !== undefined) writeFileSync(join(state, `${name}-${index + 1}.log`), run.log);
    if (run.results !== undefined) writeFileSync(join(state, `${name}-${index + 1}.results`), JSON.stringify(run.results));
    if (run.exit !== undefined) writeFileSync(join(state, `${name}-${index + 1}.exit`), String(run.exit));
  });
  const calls = (name: string) => (existsSync(join(state, `${name}.calls`)) ? readFileSync(join(state, `${name}.calls`), "utf8").trim().split("\n") : []);
  const run = (args: string[], env: Record<string, string> = {}) => {
    const fullArgs = [...args];
    if (!fullArgs.includes("--with-pre-push")) {
      const head = Bun.spawnSync(["git", "-C", checkout, "rev-parse", "HEAD"]).stdout.toString().trim();
      const base = Bun.spawnSync(["git", "-C", checkout, "rev-parse", "main"]).stdout.toString().trim();
      if (!fullArgs.includes("--target")) fullArgs.push("--target", "main");
      fullArgs.push("--with-pre-push", `refs/heads/feature ${head} refs/heads/main ${base}`);
    }
    const result = Bun.spawnSync(["bun", gate, "--worktree", checkout, ...fullArgs], {
      env: { ...process.env, PATH: `${join(root, "bin")}:${process.env.PATH}`, LAND_QUEUE_BATCH: "b-test-1", LAND_QUEUE_BRANCHES: "feature", OPPI_APP_RUN: "here", ...env },
      stdout: "pipe",
      stderr: "pipe",
    });
    return { code: result.exitCode, out: result.stdout.toString(), err: result.stderr.toString() };
  };
  const ledger = (path: string) => {
    const full = join(checkout, ".git", "oppi", path);
    return existsSync(full) ? readFileSync(full, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
  };
  return { root, checkout, state, git, script, calls, run, ledger };
}

/** The xcresult counts sim-pool records as a run's `test_results`: `passed` tests that passed, none skipped. */
function counts(passed: number, skipped = 0) {
  return { bundle: "/r/Run.xcresult", result: passed > 0 ? "Passed" : "Skipped", total: passed + skipped, passed, failed: 0, skipped, expectedFailures: 0, failures: [] };
}

/** A finished XCTest run of OppiE2ETests cases. */
function e2eLog(cases: Record<string, "passed" | "failed">): string {
  const lines = Object.entries(cases).map(([name, result]) => `Test Case '-[OppiE2ETests.ChatE2ETests ${name}]' ${result} (40.0 seconds).`);
  const failures = Object.values(cases).filter((result) => result === "failed").length;
  return `${lines.join("\n")}\nTest Suite 'Selected tests' ${failures ? "failed" : "passed"} at 2026-11-01 10:00:00.000.\n\t Executed ${lines.length} tests, with ${failures} failures (0 unexpected) in 80.0 (80.1) seconds\n`;
}

describe("batch gate: named selectors go to the hook", () => {
  test("named OppiTests and server tests are passed in the env and the gate runs no unit or server lane", () => {
    const fx = fakeCheckout();
    const capture = join(fx.state, "named");
    const result = fx.run(["--test", "OppiTests/FooTests", "--test", "server/tests/foo.test.ts"], { HOOK_CAPTURE: capture });
    expect(result.code).toBe(0);
    expect(readFileSync(capture, "utf8").trim().split("\n")).toEqual(["OppiTests/FooTests", "server/tests/foo.test.ts"]);
    expect(fx.calls("sim-pool")).toEqual([]);
    expect(existsSync(join(fx.state, "vitest.calls"))).toBe(false);
  });

  test("E2E runs only when a selector names it", () => {
    const fx = fakeCheckout();
    expect(fx.run([]).code).toBe(0);
    expect(fx.calls("e2e")).toEqual([]);
  });
});

describe("batch gate: no simulator to be had", () => {
  test("the hook's units, a UI lane and an E2E lane end as not run with their reasons, and the gate still passes", () => {
    const fx = fakeCheckout();
    const apple = join(fx.checkout, "clients", "apple");
    mkdirSync(join(apple, "OppiUITests"));
    writeFileSync(join(apple, "OppiUITests", "ChatUITests.swift"), "final class ChatUITests: XCTestCase { func testOpen() {} }\n");
    writeFileSync(join(fx.checkout, ".githooks", "pre-push"), `#!/bin/bash
echo "ios-unit not-run" >> "$OPPI_PRE_PUSH_EVENTS"
echo "[app-run] NOT RUN: the limit of 900s was reached"
echo "[roam-plugins] NOT RUN: oppi-schedule: npm install failed"
`);
    const result = fx.run(["--test", "OppiUITests/ChatUITests", "--test", "OppiE2ETests/ChatE2ETests/testSend"], { OPPI_APP_RUN: "there", OPPI_APP_RUN_CONFIG: join(fx.root, "none.json") });
    expect(result.code).toBe(0);
    expect(result.out.match(/^\[batch-gate\] not run: .*$/gm)).toEqual([
      "[batch-gate] not run: ios-unit: the limit of 900s was reached",
      "[batch-gate] not run: ui-iphone: OPPI_APP_RUN=there, and no second Mac is configured",
      "[batch-gate] not run: e2e: OPPI_APP_RUN=there; E2E tests run only here",
      "[batch-gate] not run: roam-plugins: oppi-schedule: npm install failed",
    ]);
    expect(result.out).toMatch(/^\[batch-gate\] e2e: NOT RUN /m);
    expect(result.out).not.toMatch(/(ui-iphone|e2e): PASS/);
    expect(fx.calls("e2e")).toEqual([]);
    expect(fx.ledger("land-queue/red-lanes.jsonl")).toEqual([]);
  });
});

describe("batch gate: the E2E lane without a simulator, or without an end", () => {
  /** e2e.sh as a script of the test's own. */
  const gate = (script: string, env: Record<string, string> = {}) => {
    const fx = fakeCheckout();
    writeFileSync(join(fx.checkout, "clients", "apple", "scripts", "e2e.sh"), `#!/bin/bash\necho call >> "${fx.state}/e2e.calls"\n${script}\n`);
    fx.git("commit", "-qam", "e2e");
    const result = fx.run(["--test", "OppiE2ETests/ChatE2ETests/testSend", "--test", "OppiE2ETests/ChatE2ETests/testOther"], env);
    return { ...result, calls: fx.calls("e2e").length, red: fx.ledger("land-queue/red-lanes.jsonl") };
  };

  test("a sim-pool run that never got a ready simulator is not run, and no further step waits for one", () => {
    const result = gate(`echo "[sim-pool] no working simulator: all 8 simulator slots (slots 0-7) busy (waited 1800s)" >&2; exit 1`);
    expect(result.code).toBe(0);
    expect(result.out).toContain("[batch-gate] not run: e2e: no working simulator: all 8 simulator slots (slots 0-7) busy (waited 1800s) at OppiE2ETests/ChatE2ETests/testSend; 0 of 2 steps had ended");
    expect([result.calls, result.red]).toEqual([1, []]);
  });

  test("the lane ends at its limit", () => {
    const started = Date.now();
    const result = gate("exec sleep 300", { OPPI_APP_RUN_LIMIT: "2" });
    expect(result.code).toBe(0);
    expect(Date.now() - started).toBeLessThan(40_000);
    expect(result.out).toContain("[batch-gate] not run: e2e: reached the limit of 2s at OppiE2ETests/ChatE2ETests/testSend; 0 of 2 steps had ended");
  });

  test("a failed test is red though the step then reaches its limit or loses its simulator", () => {
    const failing = `log="$0.log"; echo "Test Case '-[OppiE2ETests.ChatE2ETests testSend]' failed (40.0 seconds)." > "$log"; echo "[sim-pool] Log: $log"`;
    for (const then of ["exec sleep 300", "echo '[sim-pool] no working simulator: boot failed'; exit 1"]) {
      const result = gate(`${failing}; ${then}`, { OPPI_APP_RUN_LIMIT: "3" });
      expect(result.code).toBe(1);
      expect(result.out).not.toContain("[batch-gate] not run:");
      expect(result.red).toMatchObject([{ lane: "e2e", tests: ["OppiE2ETests/ChatE2ETests/testSend"] }]);
    }
  });

  test("a failure on a working simulator is red, and so is a red step before one without a simulator", () => {
    expect(gate(`echo "error: the app crashed at launch"; exit 1`).code).toBe(1);
    const log = "[[ -e $0.second ]] && { echo '[sim-pool] no working simulator: boot failed'; exit 1; }; touch $0.second; echo 'error: the app crashed at launch'; exit 1";
    const mixed = gate(log);
    expect(mixed.code).toBe(1);
    expect(mixed.red).toMatchObject([{ lane: "e2e" }]);
  });
});

describe("batch gate: E2E zero-test selectors", () => {
  test("an E2E selector whose XCTest run executed zero tests fails the lane, names the selector, and is a red lane guessed as a selector", () => {
    const fx = fakeCheckout();
    fx.script("e2e", [{ results: counts(0, 2) }]);
    const result = fx.run(["--test", "OppiE2ETests/ChatE2ETests/testSend"]);
    expect(result.code).toBe(1);
    expect(result.out).toContain("[batch-gate] e2e: zero tests ran for OppiE2ETests/ChatE2ETests/testSend: no test matches the selector");
    expect(fx.ledger("land-queue/red-lanes.jsonl")[0]).toMatchObject({ lane: "e2e", cause_guess: "selector" });
  });
});

describe("batch gate: E2E rerun and flake ledger", () => {
  test("a failed E2E test that passes on its one rerun passes the lane, is recorded as a flake, and the summary names it", () => {
    const fx = fakeCheckout();
    fx.script("e2e", [
      { log: e2eLog({ testSend: "failed", testOther: "passed" }), exit: 65 },
      { log: e2eLog({ testSend: "passed" }) },
    ]);
    const result = fx.run(["--test", "OppiE2ETests/ChatE2ETests"]);
    expect(result.code).toBe(0);
    expect(fx.calls("e2e")).toEqual(["--native --only-testing OppiE2ETests/ChatE2ETests", "--native --only-testing OppiE2ETests/ChatE2ETests/testSend"]);
    expect(fx.ledger("test-flakes.jsonl").map((row) => [row.id, row.lane, row.profile, row.outcome])).toEqual([["OppiE2ETests/ChatE2ETests/testSend", "e2e", "iphone", "flaky"]]);
    expect(result.out).toContain("[batch-gate] e2e: FLAKY OppiE2ETests/ChatE2ETests/testSend: failed, then passed on rerun (flaked in 1 gate)");
    expect(result.out).toContain("[batch-gate] 1 flake hidden by rerun: OppiE2ETests/ChatE2ETests/testSend (e2e)");
    expect(fx.ledger("land-queue/red-lanes.jsonl")).toEqual([]);
  });

  test("a test that fails its rerun too keeps the lane red, with the test in the red-lane row", () => {
    const fx = fakeCheckout();
    fx.script("e2e", [
      { log: e2eLog({ testSend: "failed", testOther: "passed" }), exit: 65 },
      { log: e2eLog({ testSend: "failed" }), exit: 65 },
    ]);
    const result = fx.run(["--test", "OppiE2ETests/ChatE2ETests"]);
    expect(result.code).toBe(1);
    expect(fx.ledger("test-flakes.jsonl").map((row) => row.outcome)).toEqual(["failed"]);
    expect(fx.ledger("land-queue/red-lanes.jsonl")[0]).toMatchObject({ lane: "e2e", exit: 65, tests: ["OppiE2ETests/ChatE2ETests/testSend"], cause_guess: "test-failure" });
  });
});

describe("batch gate: quarantine", () => {
  const daysAhead = (days: number) => new Date(Date.now() + days * 86_400_000).toISOString().slice(0, 10);
  const soon = daysAhead(7);
  const entry = (id: string, expires: string, extra: Record<string, string> = {}) => ({ id, owner: "lead", reason: "flaky on iPad", addedAt: "2026-10-01", expires, backlog: "test-health/flake-x", ...extra });

  test("an expired entry fails the gate before any lane, and so does one without a backlog key", () => {
    const fx = fakeCheckout();
    writeFileSync(join(fx.checkout, "dev", "testing", "quarantine.json"), JSON.stringify([entry("OppiUITests/AUITests/testA", "2020-01-01")]));
    const expired = fx.run(["--test", "OppiE2ETests/ChatE2ETests"]);
    expect(expired.code).toBe(1);
    expect(expired.err).toContain("quarantine expired 2020-01-01: OppiUITests/AUITests/testA (owner lead, backlog test-health/flake-x)");
    expect(fx.calls("e2e")).toEqual([]);
    expect(fx.ledger("land-queue/red-lanes.jsonl")[0]).toMatchObject({ lane: "quarantine", cause_guess: "quarantine" });
    const { backlog: _, ...noBacklog } = entry("OppiE2ETests/ChatE2ETests/testOther", soon);
    writeFileSync(join(fx.checkout, "dev", "testing", "quarantine.json"), JSON.stringify([noBacklog]));
    const incomplete = fx.run([]);
    expect(incomplete.code).toBe(1);
    expect(incomplete.err).toContain("quarantine entry OppiE2ETests/ChatE2ETests/testOther lacks backlog");
  });

  test("a quarantined E2E test is skipped in its suite's step and runs in a step whose failure does not block", () => {
    const fx = fakeCheckout();
    writeFileSync(join(fx.checkout, "dev", "testing", "quarantine.json"), JSON.stringify([entry("OppiE2ETests/ChatE2ETests/testOther", soon)]));
    fx.script("e2e", [{ log: e2eLog({ testSend: "passed" }) }, { log: e2eLog({ testOther: "failed" }), exit: 65 }]);
    const result = fx.run(["--test", "OppiE2ETests/ChatE2ETests"]);
    expect(result.code).toBe(0);
    expect(fx.calls("e2e")).toEqual([
      "--native --only-testing OppiE2ETests/ChatE2ETests --skip-testing OppiE2ETests/ChatE2ETests/testOther",
      "--native --only-testing OppiE2ETests/ChatE2ETests/testOther",
    ]);
    expect(result.out).toContain("[batch-gate] e2e: quarantined (non-blocking): failed (exit 65) OppiE2ETests/ChatE2ETests/testOther");
  });
});

describe("batch gate: --with-pre-push runs the hook alongside the lanes", () => {
  const HOOK_ENDINGS = {
    passes: `touch "$STATE/hook-done"\nexit 0`,
    "lane-fails": `echo "ios-unit failed" >> "$OPPI_PRE_PUSH_EVENTS"\necho "[ios-unit] FAILED" >&2\ni=0; while [ ! -f "$STATE/ui-iphone.terminated" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i+1)); done\nexit 1`,
    "event-then-passes": `echo "apple failed" >> "$OPPI_PRE_PUSH_EVENTS"\nexit 0`,
    "exits-without-event": `echo "pre-push: absolute home paths in tracked files" >&2\nexit 1`,
    "volume-lost": [
      `echo "apple failed" >> "$OPPI_PRE_PUSH_EVENTS"`,
      `echo "[sim-pool] build volume lost: /ram/wt/.build/logs/build-1.log disappeared mid-build; stopping xcodebuild (pid 9) without retry" >&2`,
      `echo "Compiler/linker errors (1):" >&2`,
      `echo "error: INFRASTRUCTURE failure: build volume lost: /ram/wt/.build/logs/build-1.log disappeared mid-build" >&2`,
      "exit 1",
    ].join("\n"),
  } as const;

  function overlapCheckout(options: { ending: keyof typeof HOOK_ENDINGS | "before-apple"; uiSeconds: number }) {
    const fx = fakeCheckout();
    const state = join(fx.checkout, "..", "state");
    const apple = join(fx.checkout, "clients", "apple");
    mkdirSync(join(apple, "OppiUITests"), { recursive: true });
    writeFileSync(join(apple, "OppiUITests", "ChatRoutesUITests.swift"), "final class ChatRoutesUITests: XCTestCase { func testOpen() {} }\n");
    writeFileSync(join(apple, "scripts", "ui-shards.ts"), `import { existsSync, writeFileSync } from "node:fs";
const profile = process.argv[process.argv.indexOf("--profile") + 1];
process.on("SIGTERM", () => { writeFileSync("${state}/ui-" + profile + ".terminated", ""); process.exit(143); });
writeFileSync("${state}/ui-" + profile + ".start", existsSync("${state}/apple-passed") ? "after-apple" : "before-apple");
await Bun.sleep(${options.uiSeconds * 1000});
writeFileSync("${state}/ui-" + profile + ".done", "");
`);
    const stamps = ["dd/Build/Intermediates.noindex/Oppi.build/Debug-iphonesimulator/Oppi.build/DerivedSources"]
      .flatMap((dir) => ["swiftlint.stamp", "architecture-boundaries.stamp"].map((name) => join(apple, ".build", dir, name)));
    for (const stamp of stamps) {
      mkdirSync(join(stamp, ".."), { recursive: true });
      writeFileSync(stamp, "");
    }
    const ending = options.ending === "before-apple"
      ? `echo "apple failed" >> "$OPPI_PRE_PUSH_EVENTS"\necho "[apple] FAILED" >&2\nexit 1`
      : `touch "$STATE/apple-passed"\necho "apple passed" >> "$OPPI_PRE_PUSH_EVENTS"\ni=0; while [ ! -f "$STATE/ui-iphone.start" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i+1)); done\n${HOOK_ENDINGS[options.ending]}`;
    writeFileSync(join(fx.checkout, ".githooks", "pre-push"), `#!/bin/bash
set -euo pipefail
STATE="${state}"
cat > "$STATE/hook.stdin"
ls ${stamps.map((stamp) => `"${stamp}"`).join(" ")} > "$STATE/stamps-at-hook" 2>/dev/null || true
echo "[apple] starting"
${ending}
`);
    chmodSync(join(fx.checkout, ".githooks", "pre-push"), 0o755);
    fx.git("checkout", "-q", "-b", "feature");
    mkdirSync(join(apple, "Oppi"), { recursive: true });
    writeFileSync(join(apple, "Oppi", "A.swift"), "let a = 1\n");
    fx.git("add", ".");
    fx.git("commit", "-q", "-m", "app change");
    const head = Bun.spawnSync(["git", "-C", fx.checkout, "rev-parse", "HEAD"]).stdout.toString().trim();
    const base = Bun.spawnSync(["git", "-C", fx.checkout, "rev-parse", "main"]).stdout.toString().trim();
    const row = `refs/heads/land-queue/b-test-1 ${head} refs/heads/main ${base}`;
    const gate = () => {
      const started = Date.now();
      const result = fx.run(["--target", "main", "--with-pre-push", row, "--test", "OppiUITests/ChatRoutesUITests", "--test", "OppiE2ETests/ChatE2ETests/testSend"]);
      return { ...result, seconds: (Date.now() - started) / 1000 };
    };
    const has = (name: string) => existsSync(join(state, name));
    const read = (name: string) => readFileSync(join(state, name), "utf8");
    return { ...fx, row, gate, has, read };
  }

  test("a red pre-push lane stops the UI lanes it started early, starts no other lane, and fails the gate", () => {
    const fx = overlapCheckout({ ending: "lane-fails", uiSeconds: 60 });
    const result = fx.gate();
    expect(result.code).toBe(3);
    expect(fx.read("ui-iphone.start")).toBe("after-apple");
    expect(fx.has("ui-iphone.terminated")).toBe(true);
    expect(fx.has("ui-iphone.done")).toBe(false);
    expect(result.seconds).toBeLessThan(20);
    expect(result.out).toContain("[batch-gate] pre-push: its ios-unit lane failed");
    expect(fx.read("hook.stdin")).toBe(`${fx.row}\n`);
    expect(result.out).toContain("[pre-push] [apple] starting");
    expect(result.out).toContain("[pre-push] [ios-unit] FAILED");
    expect(fx.calls("e2e")).toEqual([]);
    expect(result.out).toMatch(/\[batch-gate\] pre-push: FAIL \(exit 1\) [0-9]+s/);
    expect(result.out).toMatch(/\[batch-gate\] ui-iphone: CANCELLED [0-9]+s; stopped because the pre-push gate failed/);
    expect(result.out).toContain("[batch-gate] e2e: NOT RUN; the pre-push gate failed first");
    expect(fx.ledger("land-queue/red-lanes.jsonl").map((row) => row.lane)).toEqual(["pre-push"]);
  });

  test("a hook that lost its build volume is a red lane guessed as infrastructure", () => {
    const fx = overlapCheckout({ ending: "volume-lost", uiSeconds: 60 });
    const result = fx.gate();
    expect(result.code).toBe(3);
    expect(fx.ledger("land-queue/red-lanes.jsonl")).toMatchObject([{ batch: "b-test-1", lane: "pre-push", exit: 1, tests: [], cause_guess: "infra" }]);
    expect(result.out).toContain("[batch-gate] red lane pre-push: cause guess infra ([sim-pool] build volume lost:");
  });

  test("a lane that reported red fails the gate even when the hook then exits 0", () => {
    const fx = overlapCheckout({ ending: "event-then-passes", uiSeconds: 60 });
    const result = fx.gate();
    expect(result.code).toBe(3);
    expect(fx.has("hook-done")).toBe(false);
    expect(fx.has("ui-iphone.terminated")).toBe(true);
    expect(fx.calls("e2e")).toEqual([]);
    expect(result.out).toMatch(/\[batch-gate\] pre-push: FAIL \(its apple lane failed; the hook exited 0\) [0-9]+s/);
  });

  test("a hook that fails outside any lane, with no event, still stops the early lanes and fails the gate", () => {
    const fx = overlapCheckout({ ending: "exits-without-event", uiSeconds: 60 });
    const result = fx.gate();
    expect(result.code).toBe(3);
    expect(fx.has("ui-iphone.terminated")).toBe(true);
    expect(result.out).toContain("[batch-gate] pre-push: the hook failed (exit 1)");
    expect(result.out).toContain("[batch-gate] e2e: NOT RUN; the pre-push gate failed first");
  });

  test("a red Apple build starts no lane at all, and the summary lists every lane as not run", () => {
    const fx = overlapCheckout({ ending: "before-apple", uiSeconds: 60 });
    const result = fx.gate();
    expect(result.code).toBe(3);
    expect(fx.has("ui-iphone.start")).toBe(false);
    expect(fx.calls("e2e")).toEqual([]);
    expect(result.out).toContain("[batch-gate] ui-iphone: NOT RUN; the pre-push gate failed first");
    expect(result.out).toContain("[batch-gate] e2e: NOT RUN; the pre-push gate failed first");
  });

  test("the kept DerivedData's SwiftLint and architecture stamps are gone before the hook builds", () => {
    const fx = overlapCheckout({ ending: "passes", uiSeconds: 0.2 });
    fx.script("e2e", [{ log: e2eLog({ testSend: "passed" }) }]);
    expect(fx.gate().code).toBe(0);
    expect(fx.read("stamps-at-hook")).toBe("");
  });

  test("a green pre-push lets the early UI lanes finish and then runs the rest; the summary leads with the hook", () => {
    const fx = overlapCheckout({ ending: "passes", uiSeconds: 0.2 });
    fx.script("e2e", [{ log: e2eLog({ testSend: "passed" }) }]);
    const result = fx.gate();
    expect(result.code).toBe(0);
    expect(fx.read("ui-iphone.start")).toBe("after-apple");
    expect(fx.has("ui-iphone.done")).toBe(true);
    expect(fx.calls("e2e")).toEqual(["--native --only-testing OppiE2ETests/ChatE2ETests/testSend"]);
    const order = ["ui-iphone: starting after the pre-push apple lane passed", "e2e: starting after the pre-push gate passed", "[batch-gate] summary:", "[batch-gate] pre-push: PASS", "[batch-gate] ui-iphone: PASS", "[batch-gate] e2e: PASS"];
    const positions = order.map((text) => result.out.indexOf(text));
    expect(positions.every((position) => position >= 0)).toBe(true);
    expect([...positions].sort((a, b) => a - b)).toEqual(positions);
  });

  test("the hook's own self-test, run as a lane inside such a gate, writes no lane event into the gate's file", () => {
    const events = join(mkdtempSync(join(tmpdir(), "batch-gate-events-")), "events");
    temps.push(join(events, ".."));
    const hook = join(import.meta.dir, "..", ".githooks", "pre-push");
    const run = Bun.spawnSync([hook, "--self-test", "--lanes-only"], { env: { ...process.env, OPPI_PRE_PUSH_EVENTS: events }, stdout: "pipe", stderr: "pipe" });
    expect(run.exitCode).toBe(0);
    expect(existsSync(events) ? readFileSync(events, "utf8") : "").toBe("");
  });

  test("--supports-pre-push and --build-cache answer without a checkout", () => {
    const probe = (flag: string) => Bun.spawnSync(["bun", gate, flag], { cwd: tmpdir(), stdout: "pipe" });
    const pre = probe("--supports-pre-push");
    expect(pre.exitCode).toBe(0);
    expect(pre.stdout.toString().trim()).toBe("batch-gate: runs-pre-push");
    const cache = probe("--build-cache");
    expect(cache.exitCode).toBe(0);
    const lines = cache.stdout.toString().trim().split("\n");
    const cachedPaths = lines.filter((line) => line.startsWith("batch-gate: build-cache "));
    expect(cachedPaths).toContain("batch-gate: build-cache clients/apple/.build/dd");
    expect(lines.filter((line) => line.startsWith("batch-gate: build-cache-key "))).toHaveLength(1);
  });
});

describe("batch gate: a build volume that is gone", () => {
  test("a checkout linked into a build root that is not mounted fails before any lane, as one infrastructure red lane", () => {
    const fx = fakeCheckout();
    const ram = join(fx.checkout, "..", "ram");
    symlinkSync(join(ram, "checkout-1234"), join(fx.checkout, "clients", "apple", ".build"));
    const result = fx.run(["--test", "OppiTests/FooTests"], { OPPI_BUILD_ROOT: ram });
    expect(result.code).toBe(1);
    expect(result.err).toContain(`[batch-gate] INFRASTRUCTURE failure: build volume missing: ${join(fx.checkout, "clients", "apple", ".build")} links to`);
    expect(fx.calls("sim-pool")).toEqual([]);
    expect(fx.ledger("land-queue/red-lanes.jsonl")).toMatchObject([{ lane: "build-volume", cause_guess: "infra", tests: [] }]);
  });
});

describe("batch gate: budgets and hidden flakes", () => {
  test("a lane budget file that cannot be read is a warning in the summary; the lane still passes", () => {
    const fx = fakeCheckout();
    writeFileSync(join(fx.checkout, "dev", "testing", "lane-budgets.json"), "{ not json");
    fx.script("e2e", [{ log: e2eLog({ testSend: "passed" }) }]);
    const result = fx.run(["--test", "OppiE2ETests/ChatE2ETests/testSend"]);
    expect(result.code).toBe(0);
    expect(result.out).toContain("[batch-gate] e2e: PASS");
    expect(result.out).toMatch(/\[batch-gate\] WARNING lane budgets unreadable, no lane has a budget: .*lane-budgets\.json/);
  });
});
