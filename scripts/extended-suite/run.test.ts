import { afterEach, beforeEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

setDefaultTimeout(60_000);

const RUNNER = join(import.meta.dir, "run.sh");
const GATE_REPORT = join(import.meta.dir, "..", "gate-report.ts");

let dir: string;
let sha: string;

/** A throwaway repo shaped like Oppi where the lanes are stubs the test steers through env. */
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "oppi-extended-suite-test-"));
  const repo = join(dir, "repo");
  const file = (path: string, text: string, mode = 0o644) => {
    mkdirSync(dirname(join(repo, path)), { recursive: true });
    writeFileSync(join(repo, path), text);
    chmodSync(join(repo, path), mode);
  };
  mkdirSync(join(dir, "xcode"));
  mkdirSync(join(dir, "bin"));
  file("server/scripts/ensure-installed-deps.mjs", "");
  file(
    "server/package.json",
    JSON.stringify({
      scripts: {
        "test:bun": "FAKE_LANE_NAME=SERVER_BUN node fake-run.mjs",
        "test:gate:ci-coverage": "FAKE_LANE_NAME=COVERAGE node fake-run.mjs",
      },
    }),
  );
  file(
    "server/fake-run.mjs",
    'const name = process.env.FAKE_LANE_NAME ?? "LANE";\n' +
      'const lines = process.env[`FAKE_${name}_LINES`];\n' +
      'if (lines) console.log(lines.replaceAll("\\\\n", "\\n"));\n' +
      'process.exit(Number(process.env[`FAKE_${name}_EXIT`] ?? 0));\n',
  );
  for (const plugin of ["background-jobs", "subagents"]) {
    file(
      `server/plugins/${plugin}/fixture.test.ts`,
      'import { appendFileSync } from "node:fs";\n' +
        'import { expect, test } from "bun:test";\n' +
        `test("plugin ${plugin}", () => {\n` +
        '  appendFileSync(process.env.FAKE_DIR + "/plugins-ran", "' + plugin + '\\n");\n' +
        `  if (process.env.FAKE_PLUGIN_FAIL === "${plugin}") expect(1).toBe(2);\n` +
        "});\n",
    );
  }
  file("scripts/heavy.sh", '#!/usr/bin/env bash\nshift 2\nexec "$@"\n', 0o755);
  file(
    "scripts/gate-report.ts",
    readFileSync(GATE_REPORT, "utf8"),
  );
  file(
    ".githooks/pre-push",
    '#!/usr/bin/env bash\nprintf "%s\\n" "$*" >>"$FAKE_DIR/pre-push-calls"\n' +
      'if [[ "${1:-}" == "--self-test" && "${FAKE_PREPUSH_FAIL:-0}" == 1 ]]; then\n' +
      '  echo "(fail) pre-push fixture > self test [1.00ms]"\n  exit 1\nfi\nexit 0\n',
    0o755,
  );
  file("clients/apple/scripts/xcode-toolchain.txt", `${join(dir, "xcode")}\n`);
  file(
    "clients/apple/scripts/xcode-toolchain.sh",
    "oppi_use_xcode_toolchain() {\n  return 0\n}\n",
  );
  file("clients/apple/scripts/generate-project.sh", '#!/usr/bin/env bash\nexit "${FAKE_GENERATE_EXIT:-0}"\n', 0o755);
  file("clients/apple/scripts/ensure-prebuilt-frameworks.sh", '#!/usr/bin/env bash\nexit "${FAKE_PREBUILT_EXIT:-0}"\n', 0o755);
  file(
    "clients/apple/scripts/unit-shards.ts",
    'import { appendFileSync } from "node:fs";\n' +
      'const lock = Bun.spawnSync(["lockf", "-s", "-k", "-t", "0", process.env.FAKE_DIR + "/app.lock", "true"]).exitCode;\n' +
      'appendFileSync(process.env.FAKE_DIR + "/app-lock", (lock === 0 ? "free" : "held") + "\\n");\n' +
      'appendFileSync(process.env.FAKE_DIR + "/unit-shards-calls", process.argv.slice(2).join(" ") + "\\n");\n' +
      'if (process.env.FAKE_UNIT_FAIL) {\n' +
      '  console.log("[unit-shards] FAILED OppiTests/FooTests/testBar()");\n' +
      '  process.exit(1);\n' +
      "}\n" +
      'console.log("unit pass");\n',
  );
  writeFileSync(
    join(dir, "bin/xcodebuild"),
    '#!/usr/bin/env bash\n' +
      'printf "%s\\n" "$*" >>"$FAKE_DIR/xcodebuild-calls"\n' +
      'prev=""\n' +
      'for arg in "$@"; do\n' +
      '  if [[ "$prev" == "-derivedDataPath" ]]; then\n' +
      '    [[ -d "$arg" ]] && echo "exists:$arg" >>"$FAKE_DIR/derived-created" || echo "missing:$arg" >>"$FAKE_DIR/derived-created"\n' +
      '  fi\n' +
      '  prev="$arg"\n' +
      'done\n' +
      'wt="$(cd ../.. && pwd)"\n' +
      'fail="${FAKE_RELEASE_EXIT:-0}"\n' +
      'if [[ "$fail" != 0 ]]; then\n' +
      '  echo "$wt/clients/apple/Oppi/Broken.swift:12:3: error: cannot find \'Missing\' in scope"\n' +
      '  echo "$wt/clients/apple/Oppi/Broken.swift:12:3: error: cannot find \'Missing\' in scope"\n' +
      '  for i in 2 3 4 5 6; do echo "error: unique error $i"; done\n' +
      '  exit "$fail"\n' +
      'fi\n' +
      'echo "** BUILD SUCCEEDED **"\n',
  );
  chmodSync(join(dir, "bin/xcodebuild"), 0o755);
  file(
    "clients/apple/scripts/e2e.sh",
    '#!/usr/bin/env bash\n' +
      'env | grep -E "_(API_KEY|AUTH_TOKEN|OAUTH_TOKEN|IDENTITY_TOKEN)=|^(AWS_|COPILOT_GITHUB_TOKEN=|HF_TOKEN=|GOOGLE_APPLICATION_CREDENTIALS=|E2E_MODEL=)" | sort\n' +
      'printf "%s\\n" "$*" >>"$FAKE_DIR/e2e-calls"\n' +
      'n=$(( $(cat "$FAKE_DIR/e2e-count" 2>/dev/null || echo 0) + 1 ))\n' +
      'echo $n >"$FAKE_DIR/e2e-count"\n' +
      'sleep "${FAKE_E2E_SLEEP:-0}"\n' +
      'if [[ -n "${FAKE_E2E_ERROR:-}" ]]; then echo "$FAKE_E2E_ERROR"; exit 1; fi\n' +
      'if [[ -n "${FAKE_E2E_FAIL_TESTS:-}" ]]; then\n' +
      '  IFS="," read -ra ids <<< "$FAKE_E2E_FAIL_TESTS"\n' +
      '  if [[ $n -eq 1 ]]; then for id in "${ids[@]}"; do echo "✘ ${id}(): failed"; done; exit 1; fi\n' +
      '  if [[ "${FAKE_E2E_RERUN_CRASH:-0}" == 1 ]]; then echo "e2e crashed before running tests"; exit 1; fi\n' +
      '  if [[ "${FAKE_E2E_RERUN_PASS:-0}" == 1 ]]; then exit 0; fi\n' +
      '  echo "✘ ${ids[0]}(): failed again"\n' +
      '  exit 1\n' +
      'fi\n' +
      '[ "$n" -ge "${FAKE_E2E_PASS_ON:-1}" ]\n',
    0o755,
  );
  const git = (...args: string[]) => spawnSync("git", ["-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@t", ...args], { cwd: repo, encoding: "utf8" }).stdout.trim();
  git("init", "-q", "-b", "main");
  git("add", ".");
  git("commit", "-qm", "fixture");
  sha = git("rev-parse", "HEAD");
});

afterEach(() => rmSync(dir, { recursive: true, force: true }));

function env(extra: Record<string, string> = {}): Record<string, string> {
  const clean = Object.fromEntries(Object.entries(process.env).filter(([k, v]) => v !== undefined && !k.startsWith("OPPI_EXTENDED_SUITE") && k !== "OPENCODE_API_KEY" && !k.startsWith("FAKE_"))) as Record<string, string>;
  return {
    ...clean,
    PATH: `${join(dir, "bin")}:${clean.PATH ?? ""}`,
    HOME: dir,
    FAKE_DIR: dir,
    OPENCODE_API_KEY: "test",
    OPPI_EXTENDED_SUITE_REPO: join(dir, "repo"),
    OPPI_EXTENDED_SUITE_STATE: join(dir, "state"),
    OPPI_EXTENDED_SUITE_MARGIN_GB: "0",
    OPPI_EXTENDED_SUITE_LANES: "server-coverage e2e",
    ...extra,
  };
}

/** Runs one run in the foreground and returns its run row. */
function runOnce(extra: Record<string, string> = {}) {
  const state = extra.OPPI_EXTENDED_SUITE_STATE ?? join(dir, "state");
  const result = spawnSync("bash", [RUNNER, "run-1", sha], { env: env(extra), encoding: "utf8" });
  expect(result.status).toBe(0);
  return JSON.parse(readFileSync(join(state, "runs/run-1/run.json"), "utf8"));
}

const lines = (name: string) => readFileSync(join(dir, name), "utf8").trim().split("\n");

describe("extended-suite run.sh", () => {
  test("passes only when every lane passed", () => {
    expect(runOnce()).toMatchObject({ status: "pass", lanes: { "server-coverage": { status: "pass" }, e2e: { status: "pass" } } });
  });

  test("the default lanes run everything in order, with build reuse and compile DerivedData cleaned", () => {
    const run = runOnce({ OPPI_EXTENDED_SUITE_LANES: "", FAKE_E2E_FAIL_TESTS: "" });
    expect(Object.keys(run.lanes)).toEqual(["harness", "server-bun", "server-coverage", "ios-release", "ios-unit", "e2e"]);
    expect(run.status).toBe("pass");
    expect(lines("pre-push-calls")).toEqual(["--self-test"]);
    expect(lines("plugins-ran").sort()).toEqual(["background-jobs", "subagents"]);
    expect(lines("unit-shards-calls")).toEqual(["--scheme Oppi"]);
    expect(lines("xcodebuild-calls")).toEqual([
      expect.stringContaining("-configuration Release -sdk iphoneos -destination generic/platform=iOS -derivedDataPath .build/extended-release CODE_SIGNING_ALLOWED=NO build"),
    ]);
    expect(lines("derived-created")).toEqual(["exists:.build/extended-release"]);
    expect(existsSync(join(dir, "repo/clients/apple/.build/extended-release"))).toBe(false);
  });

  test("a skipped lane next to passing ones makes the run partial and names it", () => {
    const run = runOnce({ OPENCODE_API_KEY: "" });
    expect(run.status).toBe("partial");
    expect(run.lanes.e2e).toMatchObject({ status: "skipped" });
    expect(run.reason).toStartWith("skipped: e2e (no OpenCode Go credential");
  });

  test("a failed lane makes the run fail even when another lane was skipped", () => {
    expect(runOnce({ OPENCODE_API_KEY: "", FAKE_COVERAGE_EXIT: "1" })).toMatchObject({ status: "fail", lanes: { "server-coverage": { status: "fail", reason: "exit 1" } } });
  });

  test("failed lanes name the tests from their logs: Vitest, unit shards, bun tests", () => {
    const coverage = runOnce({ FAKE_COVERAGE_EXIT: "1", FAKE_COVERAGE_LINES: " FAIL  tests/a.test.ts > group > case" });
    expect(coverage.lanes["server-coverage"]).toMatchObject({
      status: "fail",
      failed: ["server/tests/a.test.ts > group > case"],
    });

    const harness = runOnce({ OPPI_EXTENDED_SUITE_LANES: "harness", FAKE_PREPUSH_FAIL: "1" });
    expect(harness.lanes.harness).toMatchObject({ status: "fail", failed: ["pre-push fixture > self test"] });

    const unit = runOnce({ OPPI_EXTENDED_SUITE_STATE: join(dir, "state-unit"), OPPI_EXTENDED_SUITE_LANES: "ios-unit", FAKE_UNIT_FAIL: "1" });
    expect(unit.lanes["ios-unit"]).toMatchObject({ status: "fail", failed: ["OppiTests/FooTests/testBar()"] });
  });

  test("server-bun runs the full suite and both plugin suites and names failed plugin tests", () => {
    const run = runOnce({ OPPI_EXTENDED_SUITE_LANES: "server-bun", FAKE_PLUGIN_FAIL: "background-jobs" });
    expect(run.lanes["server-bun"]).toMatchObject({ status: "fail", failed: ["plugin background-jobs"] });
    expect(lines("plugins-ran").sort()).toEqual(["background-jobs", "subagents"]);
  });

  test("the compile lane names unique stripped error lines, first five, and failed lane with none gets []", () => {
    const run = runOnce({ OPPI_EXTENDED_SUITE_LANES: "ios-release", FAKE_RELEASE_EXIT: "65" });
    const expected = [
      "clients/apple/Oppi/Broken.swift:12:3: error: cannot find 'Missing' in scope",
      "error: unique error 2",
      "error: unique error 3",
      "error: unique error 4",
      "error: unique error 5",
    ];
    expect(run.lanes["ios-release"]).toMatchObject({ status: "fail", failed: expected });
    expect(JSON.stringify(run.lanes)).not.toContain(join(dir, "repo"));
    expect(JSON.stringify(run.lanes)).not.toContain(join(dir, "state"));
    expect(existsSync(join(dir, "repo/clients/apple/.build/extended-release"))).toBe(false);

    const plain = runOnce({ OPPI_EXTENDED_SUITE_LANES: "server-coverage", FAKE_COVERAGE_EXIT: "1" });
    expect(plain.lanes["server-coverage"]).toMatchObject({ status: "fail", failed: [] });
  });

  test("a failed e2e lane with no named failing test is not rerun", () => {
    expect(runOnce({ FAKE_E2E_PASS_ON: "2" }).lanes.e2e).toEqual({ status: "fail", seconds: expect.any(Number), reason: "exit 1", failed: [] });
    expect(lines("e2e-count")).toEqual(["1"]);
    expect(lines("e2e-calls")).toEqual(["--native --group full-regression"]);
  });

  test("an e2e lane that stops before its tests names its error and is not rerun", () => {
    const error = "[e2e] error: the E2E model omlx/x does not answer: 500";
    expect(runOnce({ OPPI_EXTENDED_SUITE_LANES: "e2e", FAKE_E2E_ERROR: error }).lanes.e2e).toMatchObject({ status: "fail", failed: [error] });
    expect(lines("e2e-count")).toEqual(["1"]);
  });

  test("e2e flakes: 1-5 failed tests rerun once and all passing makes the lane pass with flaked ids", () => {
    const ids = ["OppiE2ETests/A/testOne", "OppiE2ETests/B/testTwo"];
    const run = runOnce({ OPPI_EXTENDED_SUITE_LANES: "e2e", FAKE_E2E_FAIL_TESTS: ids.join(","), FAKE_E2E_RERUN_PASS: "1" });
    expect(run.lanes.e2e).toMatchObject({ status: "pass", flaked: ids });
    expect(run.lanes.e2e.failed).toBeUndefined();
    expect(lines("e2e-count")).toEqual(["2"]);
    expect(lines("e2e-calls")).toEqual([
      "--native --group full-regression",
      `--native --only-testing ${ids[0]} --only-testing ${ids[1]}`,
    ]);
  });

  test("e2e rerun failure keeps the lane fail with only the tests failing on the rerun, and runs once", () => {
    const ids = ["OppiE2ETests/A/testOne", "OppiE2ETests/B/testTwo"];
    const run = runOnce({ OPPI_EXTENDED_SUITE_LANES: "e2e", FAKE_E2E_FAIL_TESTS: ids.join(",") });
    expect(run.lanes.e2e).toMatchObject({ status: "fail", failed: [ids[0]] });
    expect(run.lanes.e2e.flaked).toBeUndefined();
    expect(lines("e2e-count")).toEqual(["2"]);
    expect(lines("e2e-calls")).toHaveLength(2);
  });

  test("e2e rerun crash without a named test keeps the first run's failed ids", () => {
    const ids = ["OppiE2ETests/A/testOne", "OppiE2ETests/B/testTwo"];
    const run = runOnce({ OPPI_EXTENDED_SUITE_LANES: "e2e", FAKE_E2E_FAIL_TESTS: ids.join(","), FAKE_E2E_RERUN_CRASH: "1" });
    expect(run.lanes.e2e).toMatchObject({ status: "fail", failed: ids });
    expect(lines("e2e-count")).toEqual(["2"]);
  });

  test("e2e with more than five failed tests is not rerun", () => {
    const ids = Array.from({ length: 6 }, (_, i) => `OppiE2ETests/A/test${i}`);
    const run = runOnce({ OPPI_EXTENDED_SUITE_LANES: "e2e", FAKE_E2E_FAIL_TESTS: ids.join(","), FAKE_E2E_RERUN_PASS: "1" });
    expect(run.lanes.e2e).toMatchObject({ status: "fail", failed: ids });
    expect(lines("e2e-count")).toEqual(["1"]);
  });

  test("e2e.sh sees no provider credential from the machine but OpenCode Go's key", () => {
    runOnce({
      GEMINI_API_KEY: "g", DEEPSEEK_API_KEY: "d", OPENROUTER_API_KEY: "o", ANTHROPIC_OAUTH_TOKEN: "a", ANTHROPIC_AUTH_TOKEN: "a",
      AWS_PROFILE: "p", AWS_WEB_IDENTITY_TOKEN_FILE: "/w", COPILOT_GITHUB_TOKEN: "c", HF_TOKEN: "h", GOOGLE_APPLICATION_CREDENTIALS: "/g", OPENCODE_API_KEY: "oc",
    });
    expect(readFileSync(join(dir, "state/runs/run-1/e2e.log"), "utf8").trim()).toBe("OPENCODE_API_KEY=oc");
  });

  test("a named lane model reaches e2e.sh, runs without an OpenCode Go credential, and drops its key", () => {
    const run = runOnce({ OPPI_EXTENDED_SUITE_E2E_MODEL: "local/some-model", OPENCODE_API_KEY: "oc", DEEPSEEK_API_KEY: "d" });
    expect(run).toMatchObject({ status: "pass", lanes: { e2e: { status: "pass" } } });
    expect(readFileSync(join(dir, "state/runs/run-1/e2e.log"), "utf8").trim()).toBe("E2E_MODEL=local/some-model");
    expect(runOnce({ OPPI_EXTENDED_SUITE_E2E_MODEL: "local/some-model", OPENCODE_API_KEY: "" }).lanes.e2e).toMatchObject({ status: "pass" });
  });

  test("an OpenCode Go lane model without its credential skips e2e", () => {
    expect(runOnce({ OPPI_EXTENDED_SUITE_E2E_MODEL: "opencode-go/other", OPENCODE_API_KEY: "" }).lanes.e2e).toMatchObject({ status: "skipped" });
  });

  test("without room for a step's growth plus the margin every lane is skipped and the run is an error", () => {
    const run = runOnce({ OPPI_EXTENDED_SUITE_MARGIN_GB: "99999999" });
    expect(run).toMatchObject({ status: "error", lanes: { "server-coverage": { status: "skipped" }, e2e: { status: "skipped" } } });
    expect(run.reason).toContain("plus a 99999999 GB margin");
  });

  test("an Apple lane holds the machine's app-run lock when one is named, and gives it back", () => {
    runOnce({ OPPI_EXTENDED_SUITE_LANES: "ios-unit" });
    expect(runOnce({ OPPI_EXTENDED_SUITE_LANES: "ios-unit server-coverage", OPPI_EXTENDED_SUITE_APP_LOCK: "app.lock" }).status).toBe("pass");
    expect(lines("app-lock")).toEqual(["free", "held"]);
    expect(spawnSync("lockf", ["-s", "-k", "-t", "0", join(dir, "app.lock"), "true"]).status).toBe(0);
    expect(runOnce({ OPPI_EXTENDED_SUITE_LANES: "ios-unit", OPPI_EXTENDED_SUITE_APP_LOCK: "no-folder/app.lock" })).toMatchObject({ status: "error", lanes: { "ios-unit": { status: "skipped" } } });
  });

  test("two starts at once: one run starts, the other exits 3, and the run is collected", async () => {
    const start = (id: string) =>
      new Promise<number>((resolve) => spawn("bash", [RUNNER, "--start", id, sha], { env: env({ FAKE_E2E_SLEEP: "2" }), stdio: "ignore" }).on("exit", (code) => resolve(code ?? -1)));
    const codes = await Promise.all([start("run-a"), start("run-b")]);
    expect(codes.toSorted()).toEqual([0, 3]);
    const winner = codes[0] === 0 ? "run-a" : "run-b";
    const status = () => JSON.parse(spawnSync("bash", [RUNNER, "--status", winner], { env: env(), encoding: "utf8" }).stdout);
    expect(status()).toMatchObject({ inFlight: { runId: winner, sha }, run: null });
    for (let i = 0; i < 150 && !existsSync(join(dir, "state/runs", winner, "run.json")); i++) await Bun.sleep(100);
    expect(status()).toMatchObject({ inFlight: null, run: { runId: winner, status: "pass" } });
  });

  test("a record whose pid now runs something else does not block the next start", async () => {
    mkdirSync(join(dir, "state"), { recursive: true });
    writeFileSync(join(dir, "state/current.json"), `{"runId":"old-run","sha":"${sha}","pid":${process.pid},"startedAt":"t","log":"l"}\n`);
    const started = spawnSync("bash", [RUNNER, "--start", "run-c", sha], { env: env(), encoding: "utf8" });
    expect(started.status).toBe(0);
    expect(JSON.parse(started.stdout)).toMatchObject({ runId: "run-c" });
    for (let i = 0; i < 150 && !existsSync(join(dir, "state/runs/run-c/run.json")); i++) await Bun.sleep(100);
    expect(existsSync(join(dir, "state/runs/run-c/run.json"))).toBe(true);
  });
});
