// app-run.ts and the job it sends to a second Mac, with a fake ssh: the "other Mac" is a home folder in a temp dir.
// git, the lock, the job script and the process trees are real; the runner, simctl and df are stand-ins.
import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { TESTS_STARTED } from "../clients/apple/scripts/unit-shards";
import { failingLine } from "./gate-report";
import { judge, limitReason } from "./app-run";

// Each test runs git, bash and the runner stand-in; the ones that stop a job wait for its end.
setDefaultTimeout(60_000);

const APP_RUN = join(import.meta.dir, "app-run.ts");
const temps: string[] = [];
afterEach(() => {
  for (const dir of temps.splice(0)) rmSync(dir, { recursive: true, force: true });
});

const SSH = `#!/bin/bash
[[ -e "$STATE/unreachable" ]] && { echo "ssh: connect to host other port 22: Operation timed out" >&2; exit 255; }
while [[ "$1" == -* ]]; do case "$1" in -o) shift 2 ;; *) shift ;; esac; done
shift # the host
export HOME="$OTHER_HOME"
cd "$HOME"
[[ -e "$STATE/breaks" && "$*" == "bash -s" && -e "$STATE/made" ]] && { cat > /dev/null & echo "connection to other closed" >&2; exit 255; }
[[ "$*" == "bash -s" ]] && touch "$STATE/made"
exec bash -c "$*"
`;
/** Runs \`$STATE/runner\`, a bash script, in place of the test runner. */
const RUNNER = `import { spawnSync } from "node:child_process";
process.exit(spawnSync("bash", [process.env.STATE + "/runner"], { stdio: "inherit" }).status ?? 1);
`;

function fixture() {
  const root = realpathSync.native(mkdtempSync(join(tmpdir(), "app-run-")));
  temps.push(root);
  const [checkout, state, home, bin, otherBin] = ["checkout", "state", "other", "bin", "other-bin"].map((name) => join(root, name)) as [string, string, string, string, string];
  for (const dir of [checkout, state, home, bin, otherBin]) mkdirSync(dir);
  const script = (path: string, text: string) => {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, text);
    chmodSync(path, 0o755);
  };
  script(join(bin, "ssh"), SSH);
  script(join(otherBin, "df"), `#!/bin/bash\nprintf 'head\\nfs 100 1 %s\\n' "$(cat "$STATE/free")"\n`);
  script(join(otherBin, "pgrep"), `#!/bin/bash\n[[ "$1" == -P ]] && exec /usr/bin/pgrep "$@"\n[[ -e "$STATE/others" ]]\n`);
  script(join(otherBin, "xcrun"), `#!/bin/bash
[[ -e "$STATE/simctl-hangs" ]] && { trap "" TERM INT ALRM; while :; do /bin/sleep 1; done; }
case "$2" in
  list) cat "$STATE/devices" ;;
  delete) grep -v "$3" "$STATE/devices" > "$STATE/devices.new"; mv "$STATE/devices.new" "$STATE/devices" ;;
esac
`);
  writeFileSync(join(state, "free"), "50\n");
  // The machine's pool, and one of our own that a run cut off earlier left behind.
  writeFileSync(join(state, "devices"), "    Oppi-Pool-0 (00000000-0000-0000-0000-000000000000) (Booted)\n    Oppi-Pool-14 (14141414-0000-0000-0000-000000000000) (Shutdown)\n    Oppi-App-Run-15 (99999999-0000-0000-0000-000000000000) (Booted)\n");
  writeFileSync(join(checkout, ".gitignore"), "clients/apple/.build\n");
  script(join(checkout, "server", "scripts", "ensure-installed-deps.mjs"), "");
  script(join(checkout, "clients", "apple", "scripts", "unit-shards.ts"), RUNNER);
  const git = (...args: string[]) => {
    const run = Bun.spawnSync(["git", "-C", checkout, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", ...args]);
    if (run.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${run.stderr.toString()}`);
    return run.stdout.toString().trim();
  };
  git("init", "-q", "-b", "main");
  git("add", ".");
  git("commit", "-q", "-m", "base");
  const configPath = join(root, "app-run.json");
  writeFileSync(configPath, JSON.stringify({ host: "other", folder: "jobs/gate", lock: "app.lock", setup: `export PATH=${otherBin}:$PATH` }));
  const env: Record<string, string> = {
    ...(process.env as Record<string, string>), PATH: `${bin}:${process.env.PATH}`, STATE: state, OTHER_HOME: home,
    OPPI_APP_RUN: "there", OPPI_APP_RUN_CONFIG: configPath, OPPI_APP_RUN_LIMIT: "40", OPPI_APP_RUN_PLACE_FILE: join(root, "place"), LAND_QUEUE_BATCH: "b-1",
  };
  const command = (args: string[]) => ["bun", APP_RUN, ...args];
  const cwd = join(checkout, "clients", "apple");
  const run = (args: string[], extra: Record<string, string> = {}) => {
    const result = Bun.spawnSync(command(args), { cwd, env: { ...env, ...extra }, stdout: "pipe", stderr: "pipe" });
    return { code: result.exitCode, out: result.stdout.toString(), err: result.stderr.toString() };
  };
  const lane = (extra: Record<string, string> = {}) => run(["lane", "--", "bun", "scripts/unit-shards.ts", "--types", "A,B"], extra);
  const start = (args: string[], extra: Record<string, string> = {}) => Bun.spawn(command(args), { cwd, env: { ...env, ...extra }, stdout: "pipe", stderr: "pipe" });
  const rows = (name: string) => {
    const path = join(checkout, ".git", "oppi", name);
    return existsSync(path) ? readFileSync(path, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
  };
  const runner = (text: string) => writeFileSync(join(state, "runner"), text);
  /** A runner that says it is up, then waits to be stopped. */
  const waits = (first = "") => runner(`${first}\necho $$ > "$STATE/pid"; touch "$STATE/up"; sleep 300\n`);
  const read = (name: string) => readFileSync(join(state, name), "utf8");
  const until = async (what: () => boolean) => {
    for (let i = 0; i < 600; i += 1) {
      if (what()) return;
      await Bun.sleep(50);
    }
    throw new Error("waited 30 s in vain");
  };
  return { root, checkout, state, home, git, run, lane, start, rows, runner, waits, read, until, configPath };
}

const gone = (pid: number) => {
  try {
    process.kill(pid, 0);
    return false;
  } catch {
    return true;
  }
};
/** A full run's record, as unit-shards.ts leaves it. */
const RESULT = (ran: number, failed: string[] = []) =>
  `mkdir -p .build; echo '{"head":"'$(git rev-parse HEAD)'","ran":${ran},"failed":${JSON.stringify(failed)}}' > .build/unit-shards-last.json\n`;

describe("an app-test lane on the second Mac", () => {
  test("runs the same command on exactly the commit, streams, brings the ledger back, and cleans up only what is its own", () => {
    const fx = fixture();
    mkdirSync(join(fx.checkout, ".git", "oppi"));
    writeFileSync(join(fx.checkout, ".git", "oppi", "test-flakes.jsonl"), '{"id":"old"}\n');
    fx.runner(`git rev-parse HEAD > "$STATE/head"; echo "named: $OPPI_UNIT_NAMED_TESTS"
[[ "$(cat ../../.git/oppi/test-flakes.jsonl)" == '{"id":"old"}' ]] && echo '{"id":"new"}' >> ../../.git/oppi/test-flakes.jsonl
echo "$OPPI_SIM_POOL_NAME-$OPPI_SIM_POOL_SLOT_START" > "$STATE/name"; grep -c Oppi-App-Run "$STATE/devices" > "$STATE/left"
echo "    Oppi-App-Run-14 (15151515-0000-0000-0000-000000000000) (Booted)" >> "$STATE/devices"
echo "    Oppi-Pool-17 (17171717-0000-0000-0000-000000000000) (Booted)" >> "$STATE/devices"; mkdir -p .build; echo big > .build/product\n`);
    const result = fx.lane({ OPPI_UNIT_NAMED_TESTS: "OppiTests/A/b() OppiTests/B" });
    expect(result).toMatchObject({ code: 0, err: "" });
    expect(result.out).toContain("[app-run] runs on the second Mac: OPPI_APP_RUN=there");
    expect(result.out).toContain("named: OppiTests/A/b() OppiTests/B");
    expect(result.out).not.toContain("app-run-file");
    expect(fx.read("head").trim()).toBe(fx.git("rev-parse", "HEAD"));
    expect(fx.rows("test-flakes.jsonl")).toEqual([{ id: "old" }, { id: "new" }]);
    expect(readFileSync(join(fx.root, "place"), "utf8")).toBe("ran on the second Mac\n");
    // The runner gets simulators under a name of their own, so nobody else's is replaced; only those are deleted, not
    // even one somebody made in a neighbouring slot meanwhile.
    expect([fx.read("name").trim(), fx.read("left").trim()]).toEqual(["Oppi-App-Run-14", "0"]);
    expect(fx.read("devices").match(/Oppi-[A-Za-z-]+\d+/g)).toEqual(["Oppi-Pool-0", "Oppi-Pool-14", "Oppi-Pool-17"]);
    expect(Bun.spawnSync(["git", "-C", join(fx.home, "jobs", "gate", "repo"), "for-each-ref"]).stdout.toString()).toBe("");
    expect(existsSync(join(fx.home, "jobs", "gate", "repo", "clients", "apple", ".build"))).toBe(false);
  });

  test("red stays red, with its tests in the land queue's ledger", () => {
    const fx = fixture();
    fx.runner(`echo "[unit-shards] FAILED OppiTests/A/b()"; exit 1\n`);
    const result = fx.lane();
    expect(result.code).toBe(1);
    expect(result.out).not.toContain("NOT RUN");
    expect(fx.rows("land-queue/red-lanes.jsonl")).toMatchObject([{ batch: "b-1", lane: "unit-full", exit: 1, tests: ["OppiTests/A/b()"], cause_guess: "test-failure" }]);
    expect(existsSync(join(fx.root, "place"))).toBe(false);
  });

  test.each([[27, false], [28, true]])("with %d GB free the machine's compile cache and the second simulator stay, else one shard gets twice the time: %s", (free, stays) => {
    const fx = fixture();
    const blob = join(fx.home, "Library", "Caches", "oppi-xcode", "Xcode-1.app", "cas", "blob");
    mkdirSync(dirname(blob), { recursive: true });
    writeFileSync(blob, "");
    writeFileSync(join(fx.state, "free"), `${free}\n`);
    fx.runner(`echo "cache: \${OPPI_SIM_POOL_COMPILATION_CACHE:-on}, simulators: $OPPI_UNIT_SHARDS, shard cap: \${OPPI_UNIT_SHARD_TIMEOUT:-900}"\n`);
    const result = fx.lane({ OPPI_XCODE_CACHE_DIR: "", OPPI_SIM_POOL_COMPILATION_CACHE: "", OPPI_UNIT_SHARD_TIMEOUT: "" });
    expect(result.code).toBe(0);
    expect(existsSync(blob)).toBe(stays);
    expect(result.out).toContain(stays ? "cache: on, simulators: 2, shard cap: 900" : "cache: 0, simulators: 1, shard cap: 1800");
  });

  test("a runner that ran no test is red, not not-run", () => {
    const fx = fixture();
    fx.runner(`echo "[unit-shards] zero tests ran for OppiTests/A: no test matches the selector"; exit 1\n`);
    expect(fx.lane().code).toBe(1);
  });

  test.each([
    ["the host is not reachable", (fx: ReturnType<typeof fixture>) => writeFileSync(join(fx.state, "unreachable"), ""), "the second Mac is not reachable: ssh: connect to host other"],
    ["the connection breaks", (fx: ReturnType<typeof fixture>) => writeFileSync(join(fx.state, "breaks"), ""), "the connection to the second Mac broke"],
    ["the disk is below the floor", (fx: ReturnType<typeof fixture>) => writeFileSync(join(fx.state, "free"), "19\n"), "only 19 GB free before the run; it needs 20"],
    ["the disk falls below the floor", (fx: ReturnType<typeof fixture>) => fx.waits(`echo 19 > "$STATE/free"`), "only 19 GB free during the run; it needs 20"],
    ["the runner changes the checkout", (fx: ReturnType<typeof fixture>) => fx.runner("echo x >> ../../.gitignore\n"), "is not the tree"],
    ["the build fails there", (fx: ReturnType<typeof fixture>) => fx.runner(`echo "[sim-pool] Building"; echo "/x/A.swift:1:1: error: needs a newer Xcode"; echo "[unit-shards] build failed (exit 65)"; exit 65\n`), "failed on the second Mac before any test started (exit 65): [unit-shards] build failed (exit 65)"],
    ["a tool is missing there", (fx: ReturnType<typeof fixture>) => fx.runner("exec no-such-bun\n"), "before any test started (exit 127)"],
    ["the runner gets no simulator", (fx: ReturnType<typeof fixture>) => fx.runner(`echo "[unit-shards] no working simulator for shard-1: boot failed"; exit 75\n`), "no working simulator for shard-1: boot failed"],
    ["no second Mac is configured", (fx: ReturnType<typeof fixture>) => rmSync(fx.configPath), "OPPI_APP_RUN=there, and no second Mac is configured"],
  ] as const)("not run, never passed, when %s", (_name, arrange, reason) => {
    const fx = fixture();
    fx.runner("true\n");
    arrange(fx);
    const result = fx.lane();
    expect(result.out).toMatch(/^\[app-run\] NOT RUN: /m);
    expect(result.out).toContain(reason);
    expect(result.code).toBe(75);
    expect(existsSync(join(fx.root, "place"))).toBe(false);
    if (existsSync(join(fx.state, "pid"))) expect(gone(Number(fx.read("pid")))).toBe(true);
  });

  const RED = '[unit-shards] FAILED OppiTests/A/b()';
  test.each([
    ["the disk then falls below the floor", `echo "${RED}"; echo 19 > "$STATE/free"; sleep 300`, ["OppiTests/A/b()"]],
    ["the other shards then find no simulator", `echo "${RED}"; exit 75`, ["OppiTests/A/b()"]],
    ["the job is then stopped", `echo "${RED}"; exit 143`, ["OppiTests/A/b()"]],
    ["the limit cuts its rerun off", `echo "${failingLine("unit-shards", "shard-2", "c()")}"; sleep 300`, ["c()"]],
  ] as const)("a red test stays red when %s", (_name, script, tests) => {
    const fx = fixture();
    fx.runner(`echo "[unit-shards] shard-1: ${TESTS_STARTED}"; ${script}\n`);
    const result = fx.lane({ OPPI_APP_RUN_LIMIT: "8" });
    expect(result.code).toBe(1);
    expect(result.out).not.toContain("[app-run] NOT RUN");
    expect(fx.rows("land-queue/red-lanes.jsonl")).toMatchObject([{ tests: [...tests] }]);
  });

  test("a test that passed its rerun is not red when the lane then gets no simulator", () => {
    const fx = fixture();
    fx.runner(`echo "[unit-shards] shard-1: ${TESTS_STARTED}"; echo "${failingLine("unit-shards", "shard-1", "b()")}"; echo "[unit-shards] shard-1 rerun of 1 failed tests: PASS output=/x"; exit 75\n`);
    expect(fx.lane().code).toBe(75);
  });

  test("lanes that start together each send their commit", async () => {
    const fx = fixture();
    fx.runner("sleep 1\n");
    const lanes = [1, 2, 3].map(() => fx.start(["lane", "--", "bun", "scripts/unit-shards.ts"]));
    expect(await Promise.all(lanes.map((lane) => lane.exited))).toEqual([0, 0, 0]);
  });

  test("a simctl that hangs for good does not keep the lock", () => {
    const fx = fixture();
    writeFileSync(fx.configPath, JSON.stringify({ ...JSON.parse(readFileSync(fx.configPath, "utf8")), setup: `${JSON.parse(readFileSync(fx.configPath, "utf8")).setup} SIMCTL_LIMIT=1; export SIMCTL_LIMIT` }));
    writeFileSync(join(fx.state, "simctl-hangs"), "");
    fx.runner("true\n");
    expect(fx.lane().code).toBe(0);
    expect(Bun.spawnSync(["lockf", "-s", "-k", "-t", "0", join(fx.home, "app.lock"), "true"]).exitCode).toBe(0);
  });

  test.each([
    ["another app run holds the lock", false, "another app run held the machine"],
    ["a build that takes no lock is running, without keeping the lock from it", true, "another build or suite was running"],
  ] as const)("waits its turn only within the wait limit, and says so, when %s", async (_name, others, reason) => {
    const fx = fixture();
    fx.runner("true\n");
    if (others) writeFileSync(join(fx.state, "others"), "");
    const holder = others ? undefined : Bun.spawn(["lockf", "-k", join(fx.home, "app.lock"), "sleep", "60"]);
    await fx.until(() => others || existsSync(join(fx.home, "app.lock")));
    const lane = fx.start(["lane", "--", "bun", "scripts/unit-shards.ts"], { OPPI_APP_RUN_WAIT: "9" });
    if (others) {
      await fx.until(() => existsSync(join(fx.home, "app.lock")));
      expect(Bun.spawnSync(["lockf", "-s", "-k", "-t", "7", join(fx.home, "app.lock"), "true"]).exitCode).toBe(0);
    }
    const result = { code: await lane.exited, out: await new Response(lane.stdout).text() };
    holder?.kill();
    expect(result.code).toBe(75);
    expect(result.out).toMatch(new RegExp(`^\\[app-run\\] NOT RUN: its turn did not come within the wait limit of \\d+s: ${reason}$`, "m"));
  });

  test("its run limit counts from its turn: a wait before it takes nothing from it", async () => {
    const fx = fixture();
    fx.runner(`echo "[unit-shards] shard-1: ${TESTS_STARTED}"; sleep 5\n`);
    const holder = Bun.spawn(["lockf", "-k", join(fx.home, "app.lock"), "sleep", "10"]);
    await fx.until(() => existsSync(join(fx.home, "app.lock")));
    const lane = fx.start(["lane", "--", "bun", "scripts/unit-shards.ts"], { OPPI_APP_RUN_LIMIT: "12" });
    expect({ code: await lane.exited, out: await new Response(lane.stdout).text() }).toMatchObject({ code: 0, out: expect.stringMatching(/its turn came after \d+s/) });
    await holder.exited;
  });

  test("at the limit the job there ends too", async () => {
    const fx = fixture();
    fx.waits(`echo "[unit-shards] shard-1: ${TESTS_STARTED}"`);
    const late = fx.lane({ OPPI_APP_RUN_LIMIT: "6" });
    expect(late.code).toBe(75);
    expect(late.out).toMatch(/^\[app-run\] NOT RUN: reached the run limit of 6s while testing, so perhaps a test hangs: 0 shards had passed with 0 tests$/m);
    expect(gone(Number(fx.read("pid")))).toBe(true);
  });

  test("the reason at the limit tells a possible hang from a missing simulator, with the tests that had passed", () => {
    const shards = "[unit-shards] 3 shards from x.xctestrun\n";
    expect(limitReason(900, shards)).toBe("reached the run limit of 900s before any test started");
    const started = `${shards}[unit-shards] shard-1: ${TESTS_STARTED}\n[unit-shards] shard 1/3: PASS exit=0 tests=120 60s output=/x\n[unit-shards] shard 3/3: PASS exit=0 tests=30 61s output=/y\n`;
    expect(limitReason(900, started)).toBe("reached the run limit of 900s while testing, so perhaps a test hangs: 2 shards had passed with 150 tests");
  });

  test("killing the lane ends the job there and frees its lock", async () => {
    const fx = fixture();
    fx.waits();
    const lane = fx.start(["lane", "--", "bun", "scripts/unit-shards.ts"]);
    await fx.until(() => existsSync(join(fx.state, "up")));
    lane.kill("SIGKILL");
    await fx.until(() => gone(Number(fx.read("pid"))));
    await fx.until(() => Bun.spawnSync(["lockf", "-s", "-k", "-t", "0", join(fx.home, "app.lock"), "true"]).exitCode === 0);
  });
});

describe("an app-test lane here", () => {
  test("a run that fails without a red test after the screen locked is not run; with a working simulator it is red", () => {
    const fx = fixture();
    // Unlocked for the first question only; simctl always answers.
    writeFileSync(join(fx.root, "bin", "ioreg"), `#!/bin/bash\n[[ -e "$STATE/locked" ]] && echo "<key>IOConsoleLocked</key> <true/>"; exit 0\n`);
    writeFileSync(join(fx.root, "bin", "xcrun"), "#!/bin/bash\nexit 0\n");
    for (const name of ["ioreg", "xcrun"]) chmodSync(join(fx.root, "bin", name), 0o755);
    fx.runner(`echo "[unit-shards] FAILED (INFRASTRUCTURE failure, result unreadable in shard-1)"; exit 1\n`);
    expect(fx.lane({ OPPI_APP_RUN: "" }).code).toBe(1);
    fx.runner(`touch "$STATE/locked"; echo "[unit-shards] FAILED (INFRASTRUCTURE failure, result unreadable in shard-1)"; exit 1\n`);
    const lost = fx.lane({ OPPI_APP_RUN: "" });
    expect(lost.code).toBe(75);
    expect(lost.out).toContain("[app-run] NOT RUN: the screen is locked by the end of a run without a red test");
    rmSync(join(fx.state, "locked"));
    fx.runner(`touch "$STATE/locked"; echo "[unit-shards] FAILED OppiTests/A/b()"; exit 1\n`);
    expect(fx.lane({ OPPI_APP_RUN: "" }).code).toBe(1);
  });

  test("runs in the gate's own checkout with its exit code, and is stopped at the limit", () => {
    const fx = fixture();
    fx.runner(`pwd > "$STATE/cwd"; exit 3\n`);
    expect(fx.lane({ OPPI_APP_RUN: "here" }).code).toBe(3);
    expect(fx.read("cwd").trim()).toBe(join(fx.checkout, "clients", "apple"));
    fx.waits();
    const late = fx.lane({ OPPI_APP_RUN: "here", OPPI_APP_RUN_LIMIT: "2" });
    expect(late.code).toBe(75);
    expect(gone(Number(fx.read("pid")))).toBe(true);
  });
});

describe("red or not run, with the real unit runner, when the screen locks during the run", () => {
  /** `log`: what the shard's test log says; `then`: how its sim-pool run goes on. The screen is locked from the second question on. */
  function lane(log: string, then: string, args = ["--types", "ATests"], limit = "40") {
    const fx = fixture();
    const apple = join(fx.checkout, "clients", "apple");
    for (const [from, to] of [[join(import.meta.dir, "..", "clients", "apple", "scripts"), join(apple, "scripts")], [import.meta.dir, join(fx.checkout, "scripts")]] as const) {
      mkdirSync(to, { recursive: true });
      for (const name of readdirSync(from).filter((file) => /\.(ts|json)$/.test(file) && !file.endsWith(".test.ts"))) copyFileSync(join(from, name), join(to, name));
    }
    mkdirSync(join(apple, "OppiTests"));
    writeFileSync(join(apple, "OppiTests", "ATests.swift"), "struct ATests {\n    @Test func a() {}\n}\n");
    const stub = (path: string, text: string) => {
      writeFileSync(path, `#!/bin/bash\n${text}\n`);
      chmodSync(path, 0o755);
    };
    stub(join(apple, "scripts", "sim-pool.sh"), `case " $* " in *" build-for-testing "*) mkdir -p "$OPPI_SIM_POOL_PRODUCTS_DIR/Build/Products"; : > "$OPPI_SIM_POOL_PRODUCTS_DIR/Build/Products/OppiUnitTests_iphonesimulator.xctestrun"; exit 0 ;; esac
echo "[sim-pool] Acquired slot 1"; echo "[sim-pool] Log: $STATE/pool.log"
echo '${log}' > "$STATE/pool.log"
${then}`);
    stub(join(fx.root, "bin", "ioreg"), `[[ -e "$STATE/asked" ]] && echo "<key>IOConsoleLocked</key> <true/>"; touch "$STATE/asked"`);
    stub(join(fx.root, "bin", "xcrun"), "exit 0");
    return fx.run(["lane", "--", "bun", "scripts/unit-shards.ts", ...args], { OPPI_APP_RUN: "", OPPI_APP_RUN_LIMIT: limit, OPPI_BUILD_ROOT: "" });
  }
  const FAILED = "✘ Test a() recorded an issue at ATests.swift:2:5: Expectation failed: false";
  const LOST = `echo "error: simulator X failed to reach boot-ready state after 2 readiness waits" >&2; exit 1`;

  test.each([
    ["a failed test, then a hang and a simulator that does not boot again", FAILED, LOST, "[unit-shards] FAILED a()"],
    ["a failed test, then sim-pool's word that it has no simulator", FAILED, `echo "[sim-pool] no working simulator: boot failed"; ${LOST}`, "[unit-shards] FAILED a()"],
    ["a crash at launch", "Oppi/AppDelegate.swift:9: Fatal error: no window", LOST, "Fatal error: no window"],
  ] as const)("red: %s", (_name, log, then, says) => {
    const result = lane(log, then);
    expect(result.out).toContain(says);
    expect(result.out).not.toContain("[app-run] NOT RUN");
    expect(result.code).toBe(1);
  });

  test("red: a suite that does not exist", () => {
    expect(lane("", LOST, ["--types", "NoSuchTests"]).code).toBe(1);
  });

  test("red: a failed test in a shard that then hangs until the limit", () => {
    const result = lane(FAILED, "exec sleep 300", undefined, "6");
    expect(result.out).toContain("[unit-shards] shard-1: failing: a()");
    expect(result.code).toBe(1);
  });

  test("not run: the simulator is lost and no test had failed", () => {
    const result = lane("◇ Test a() started.", LOST);
    expect(result.code).toBe(75);
    expect(result.out).toContain("[app-run] NOT RUN: the screen is locked by the end of a run without a red test");
  });
});

describe("full runs and their ledger", () => {
  test("only a green run of exactly this tree answers `green`, and a later red one takes it back", () => {
    const fx = fixture();
    expect(fx.run(["green", "HEAD"]).code).toBe(1);
    fx.runner(`${RESULT(100)}echo '{"A":1}' > ../../.git/oppi/unit-shard-seconds.json\n`);
    expect(fx.run(["full", "HEAD"]).code).toBe(0);
    expect(fx.run(["green", "HEAD"]).code).toBe(0);
    expect(fx.rows("app-runs.jsonl")).toMatchObject([{ commit: fx.git("rev-parse", "HEAD"), verdict: "green", place: "the second Mac", ran: 100, failed: [] }]);
    expect(readFileSync(join(fx.checkout, ".git", "oppi", "unit-shard-seconds.json"), "utf8")).toBe('{"A":1}\n');

    fx.runner("exit 1\n");
    expect(fx.run(["full", "HEAD"]).code).toBe(0); // Known green: nothing runs again.
    writeFileSync(join(fx.checkout, "next"), "");
    fx.git("add", ".");
    fx.git("commit", "-q", "-m", "next");
    expect(fx.run(["green", "HEAD"]).code).toBe(1);
    fx.runner(`${RESULT(100, ["OppiTests/A/b()"])}echo "[unit-shards] FAILED OppiTests/A/b()"; exit 1\n`);
    expect(fx.run(["full", "HEAD"]).code).toBe(1);
    expect(fx.run(["green", "HEAD"]).code).toBe(1);
    const status = JSON.parse(fx.run(["status", "--json"]).out);
    expect(status.last).toMatchObject({ verdict: "red", failed: ["OppiTests/A/b()"], reason: "1 failed" });
    expect(status.green.commit).toBe(fx.git("rev-parse", "HEAD~1"));
  });

  test("a red run that was cut off is a red row, and a build that fails there is none", () => {
    const fx = fixture();
    fx.runner(`echo "[unit-shards] shard-1: ${TESTS_STARTED}"; echo "[unit-shards] FAILED OppiTests/A/b()"; exit 75\n`);
    expect(fx.run(["full", "HEAD"]).code).toBe(1);
    expect(fx.rows("app-runs.jsonl")).toMatchObject([{ verdict: "red", failed: ["OppiTests/A/b()"] }]);
    fx.runner(`echo "[unit-shards] build failed (exit 65)"; exit 65\n`);
    expect(fx.run(["full", "HEAD"]).code).toBe(75);
    expect(fx.rows("app-runs.jsonl")).toHaveLength(1);
  });

  test("a run that could not run leaves no row", () => {
    const fx = fixture();
    writeFileSync(join(fx.state, "unreachable"), "");
    expect(fx.run(["full", "HEAD"]).code).toBe(75);
    expect(fx.rows("app-runs.jsonl")).toEqual([]);
  });

  test("the verdict comes from the counted tests: no result, another commit, none run, or a tenth fewer is red", () => {
    const ran = (code: number, result?: object) => ({ code, output: "", files: new Map(result ? [["result", JSON.stringify(result)]] : []), red: [] });
    const record = { head: "abc", ran: 100, failed: [] };
    expect(judge(ran(0, record), "abc", 110).verdict).toBe("green");
    for (const run of [ran(0), ran(1, record), ran(0, { ...record, head: "def" }), ran(0, { ...record, ran: 0 }), ran(0, { ...record, ran: 98 })]) {
      expect(judge(run, "abc", 110).verdict).toBe("red");
    }
  });
});
