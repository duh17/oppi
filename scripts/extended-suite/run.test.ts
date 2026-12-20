import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const RUNNER = join(import.meta.dir, "run.sh");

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
  file("server/scripts/ensure-installed-deps.mjs", "");
  file("server/package.json", JSON.stringify({ scripts: { "test:gate:ci-coverage": "exit ${FAKE_COVERAGE_EXIT:-0}" } }));
  file("scripts/heavy.sh", '#!/usr/bin/env bash\nshift 2\nexec "$@"\n', 0o755);
  file("clients/apple/scripts/xcode-toolchain.txt", `${join(dir, "xcode")}\n`);
  file(
    "clients/apple/scripts/e2e.sh",
    '#!/usr/bin/env bash\nenv | grep -E "_(API_KEY|AUTH_TOKEN|OAUTH_TOKEN|IDENTITY_TOKEN)=|^(AWS_|COPILOT_GITHUB_TOKEN=|HF_TOKEN=|GOOGLE_APPLICATION_CREDENTIALS=|E2E_MODEL=)" | sort\nn=$(( $(cat "$FAKE_DIR/e2e-count" 2>/dev/null || echo 0) + 1 ))\necho $n >"$FAKE_DIR/e2e-count"\nsleep "${FAKE_E2E_SLEEP:-0}"\n[ "$n" -ge "${FAKE_E2E_PASS_ON:-1}" ]\n',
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
  const base = Object.fromEntries(Object.entries(process.env).filter(([k, v]) => v !== undefined && !k.startsWith("OPPI_EXTENDED_SUITE") && k !== "OPENCODE_API_KEY")) as Record<string, string>;
  return {
    ...base,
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
  const result = spawnSync("bash", [RUNNER, "run-1", sha], { env: env(extra), encoding: "utf8" });
  expect(result.status).toBe(0);
  return JSON.parse(readFileSync(join(dir, "state/runs/run-1/run.json"), "utf8"));
}

describe("extended-suite run.sh", () => {
  test("passes only when every lane passed", () => {
    expect(runOnce()).toMatchObject({ status: "pass", lanes: { "server-coverage": { status: "pass" }, e2e: { status: "pass" } } });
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

  test("a failed e2e lane counts at once, without a second attempt", () => {
    expect(runOnce({ FAKE_E2E_PASS_ON: "2" }).lanes.e2e).toEqual({ status: "fail", seconds: expect.any(Number), reason: "exit 1" });
    expect(readFileSync(join(dir, "e2e-count"), "utf8").trim()).toBe("1");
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

  test("two starts at once: one run starts, the other exits 3, and the run is collected", async () => {
    const start = (id: string) =>
      new Promise<number>((resolve) => spawn("bash", [RUNNER, "--start", id, sha], { env: env({ FAKE_E2E_SLEEP: "2" }), stdio: "ignore" }).on("exit", (code) => resolve(code ?? -1)));
    const codes = await Promise.all([start("run-a"), start("run-b")]);
    expect(codes.toSorted()).toEqual([0, 3]);
    const winner = codes[0] === 0 ? "run-a" : "run-b";
    const status = () => JSON.parse(spawnSync("bash", [RUNNER, "--status", winner], { env: env(), encoding: "utf8" }).stdout);
    expect(status()).toMatchObject({ inFlight: { runId: winner, sha }, run: null });
    for (let i = 0; i < 100 && !existsSync(join(dir, "state/runs", winner, "run.json")); i++) await Bun.sleep(100);
    expect(status()).toMatchObject({ inFlight: null, run: { runId: winner, status: "pass" } });
  });

  test("a record whose pid now runs something else does not block the next start", async () => {
    mkdirSync(join(dir, "state"), { recursive: true });
    writeFileSync(join(dir, "state/current.json"), `{"runId":"old-run","sha":"${sha}","pid":${process.pid},"startedAt":"t","log":"l"}\n`);
    const started = spawnSync("bash", [RUNNER, "--start", "run-c", sha], { env: env(), encoding: "utf8" });
    expect(started.status).toBe(0);
    expect(JSON.parse(started.stdout)).toMatchObject({ runId: "run-c" });
    for (let i = 0; i < 100 && !existsSync(join(dir, "state/runs/run-c/run.json")); i++) await Bun.sleep(100);
    expect(existsSync(join(dir, "state/runs/run-c/run.json"))).toBe(true);
  });
});
