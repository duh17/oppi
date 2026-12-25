import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import type { Subprocess } from "bun";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const heavy = join(import.meta.dir, "heavy.sh");
// heavy.sh is built on BSD lockf(1), which ships with macOS.
const hasLockf = existsSync("/usr/bin/lockf");

let dir: string;
const children: Array<Subprocess<"ignore" | "pipe", "pipe", "pipe">> = [];
const parents: Array<Subprocess> = [];

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "oppi-heavy-test-"));
});

afterEach(async () => {
  // Releasing every holder lets queued jobs run and every heavy.sh/lockf process exit.
  // Only then is the directory removed, so no process races the cleanup.
  writeFileSync(join(dir, "release"), "");
  for (const parent of parents.splice(0)) parent.kill();
  await Promise.all(children.splice(0).map((child) => child.exited));
  rmSync(dir, { recursive: true, force: true });
});

function env(extra: Record<string, string> = {}): Record<string, string> {
  const base: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    // Gate-ness is per test: a gate job sets LAND_QUEUE_BATCH itself (through `extra`), so the batch
    // id that the land gate exports while running these tests must not turn a "non-gate newcomer"
    // into a gate job that ignores the waiting gate's marker.
    if (value === undefined || key.startsWith("OPPI_HEAVY") || key === "LAND_QUEUE_BATCH") continue;
    base[key] = value;
  }
  // Load admission off unless a test turns it on: the machine running the tests may be busy.
  // One server-full slot, so that a second job has to wait.
  // OPPI_CALLER_SESSION_ID is the caller's own session, which the status files record.
  delete base.OPPI_CALLER_SESSION_ID;
  return { ...base, OPPI_HEAVY_DIR: join(dir, "slots"), OPPI_HEAVY_POLL: "0.05", OPPI_HEAVY_LOAD_WAIT: "0", OPPI_HEAVY_SERVER_FULL: "1", ...extra };
}

function run(args: string[], extra: Record<string, string> = {}) {
  const proc = Bun.spawn(["bash", heavy, ...args], { env: env(extra), stdout: "pipe", stderr: "pipe" });
  children.push(proc);
  return proc;
}

async function waitFor(condition: () => boolean, what: string): Promise<void> {
  const deadline = Date.now() + 10_000;
  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(20);
  }
}

// A command that records that it started, then blocks until `release` exists, or until the test's
// folder is gone: a holder whose heavy.sh a test killed is never waited on, and must not outlive it.
const HOLD = 'echo started > "$0.started"; while [ ! -e "$1" ] && [ -d "${1%/*}" ]; do sleep 0.02; done';

function holder(name: string, cls = "xcode-build", extra: Record<string, string> = {}) {
  return run([cls, "--", "bash", "-c", HOLD, join(dir, name), join(dir, "release")], extra);
}

// The same holder, released on its own `<name>-release` file, so two slots can free one at a time.
function ownHolder(name: string) {
  return run(["xcode-build", "--", "bash", "-c", HOLD, join(dir, name), join(dir, `${name}-release`)]);
}

// Any load is above 0: admission holds a non-gate job for up to `seconds`.
function busyMachine(seconds: number): Record<string, string> {
  return { OPPI_HEAVY_MAX_LOAD: "0", OPPI_HEAVY_LOAD_WAIT: String(seconds) };
}

function statusPath(pid: number, cls = "xcode-build"): string {
  return join(dir, "slots", "status", `${cls}.${pid}.json`);
}

function readStatus(pid: number, cls = "xcode-build"): Record<string, unknown> | undefined {
  try {
    return JSON.parse(readFileSync(statusPath(pid, cls), "utf8"));
  } catch {
    return undefined;
  }
}

function waitLines(): Array<Record<string, unknown>> {
  const path = join(dir, "slots", "waits.jsonl");
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8").trim().split("\n").map((line) => JSON.parse(line));
}

// Where heavy.sh leaves a gate job's waiting marker: the class and the waiting job's pid.
function gateMarker(pid: number, cls = "xcode-build"): string {
  return join(dir, "slots", "gate-waiting", `${cls}.${pid}`);
}

describe.skipIf(!hasLockf)("heavy.sh", () => {
  test.each([0, 1, 3, 75])("passes through exit status %d and runs the command once", async (code) => {
    const counter = join(dir, "runs");
    const proc = run(["server-full", "--", "bash", "-c", `echo run >> "${counter}"; exit ${code}`]);
    expect(await proc.exited).toBe(code);
    expect(readFileSync(counter, "utf8")).toBe("run\n");
  });

  test("rejects an unknown class and a bad slot count", async () => {
    expect(await run(["bogus", "--", "true"]).exited).toBe(2);
    expect(await run(["xcode-build", "--", "true"], { OPPI_HEAVY_XCODE_BUILD: "0" }).exited).toBe(2);
    expect(await run(["sim-first-boot", "--", "true"], { OPPI_HEAVY_SIM_FIRST_BOOT: "0" }).exited).toBe(2);
  });

  test("accepts the sim-first-boot class sim-pool uses for a new simulator's first boot", async () => {
    expect(await run(["sim-first-boot", "--", "true"]).exited).toBe(0);
  });

  test("makes the third job wait while two slots are busy, then runs it when one frees", async () => {
    const a = holder("a");
    const b = holder("b");
    await waitFor(() => existsSync(join(dir, "a.started")) && existsSync(join(dir, "b.started")), "two holders");

    const third = run(["xcode-build", "--", "bash", "-c", `echo ran > "${join(dir, "third")}"`]);
    const stderr = new Response(third.stderr).text();
    await waitFor(() => readStatus(third.pid)?.reason === "slots", "the third job to find both slots busy");
    expect(existsSync(join(dir, "third"))).toBe(false);
    expect(third.exitCode).toBeNull();

    writeFileSync(join(dir, "release"), "");
    expect(await third.exited).toBe(0);
    expect(existsSync(join(dir, "third"))).toBe(true);
    expect(await stderr).toContain("all 2 'xcode-build' slots busy; waiting");
    expect(await a.exited).toBe(0);
    expect(await b.exited).toBe(0);
  }, 20_000);

  test("a busy slot does not make a command exiting 75 look queued", async () => {
    const a = holder("a", "server-full");
    await waitFor(() => existsSync(join(dir, "a.started")), "holder");
    // Second server-full job blocks; once released it must report its own status 75.
    const second = run(["server-full", "--", "bash", "-c", "exit 75"]);
    await Bun.sleep(200);
    expect(second.exitCode).toBeNull();
    writeFileSync(join(dir, "release"), "");
    expect(await second.exited).toBe(75);
    expect(await a.exited).toBe(0);
  });

  test("a queued job gives up with 143 once its parent process is gone", async () => {
    const parent = Bun.spawn(["sleep", "600"]);
    parents.push(parent);
    const alive = { OPPI_HEAVY_PARENT_PID: String(parent.pid) };

    // A live parent does not get in the way of a free slot.
    expect(await run(["server-full", "--", "true"], alive).exited).toBe(0);

    const a = holder("a", "server-full");
    await waitFor(() => existsSync(join(dir, "a.started")), "holder");
    const waiter = run(["server-full", "--", "bash", "-c", `echo ran > "${join(dir, "ran")}"`], alive);
    const stderr = new Response(waiter.stderr).text();
    await Bun.sleep(200);
    expect(waiter.exitCode).toBeNull();

    parent.kill();
    expect(await waiter.exited).toBe(143);
    expect(existsSync(join(dir, "ran"))).toBe(false);
    expect(await stderr).toContain("caller is gone");

    writeFileSync(join(dir, "release"), "");
    expect(await a.exited).toBe(0);
  });

  test("an orphaned caller (ppid 1) still runs its command when a slot is free", async () => {
    // Double fork: the subshell's background child is reparented to init once the subshell exits.
    const out = join(dir, "orphan-out");
    const outer = Bun.spawn(
      ["bash", "-c", '( bash "$0" server-full -- bash -c "echo ran > \\"$1\\"" _ "$1" >/dev/null 2>&1 & )', heavy, out],
      { env: env(), stdout: "ignore", stderr: "ignore" },
    );
    await outer.exited;
    // The redirect creates the file before echo writes to it: wait for the line, not the file.
    await waitFor(() => existsSync(out) && readFileSync(out, "utf8") === "ran\n", "orphaned caller to run its command");
  });

  test("the default ui-suite class admits eight holders and queues a ninth", async () => {
    const holders = Array.from({ length: 8 }, (_, i) => holder(`ui-${i}`, "ui-suite"));
    await waitFor(() => holders.every((_, i) => existsSync(join(dir, `ui-${i}.started`))), "eight ui-suite holders");
    const ninth = run(["ui-suite", "--", "bash", "-c", `echo ran > "${join(dir, "ninth")}"`]);
    await waitFor(() => readStatus(ninth.pid, "ui-suite")?.reason === "slots", "the ninth ui-suite job to wait");
    expect(existsSync(join(dir, "ninth"))).toBe(false);

    writeFileSync(join(dir, "release"), "");
    expect(await ninth.exited).toBe(0);
    expect(existsSync(join(dir, "ninth"))).toBe(true);
    for (const h of holders) expect(await h.exited).toBe(0);
  }, 20_000);

  test("classes are independent", async () => {
    const a = holder("a", "server-full");
    await waitFor(() => existsSync(join(dir, "a.started")), "holder");
    expect(await run(["xcode-build", "--", "true"]).exited).toBe(0);
    expect(await run(["ui-suite", "--", "true"]).exited).toBe(0);
    writeFileSync(join(dir, "release"), "");
    expect(await a.exited).toBe(0);
  });

  test("a gate job waiting for a class gets the next free slot ahead of a non-gate newcomer", async () => {
    const a = ownHolder("a");
    const b = ownHolder("b");
    await waitFor(() => existsSync(join(dir, "a.started")) && existsSync(join(dir, "b.started")), "two holders");

    // The land gate (LAND_QUEUE_BATCH, exported by the pre-push hook and batch-gate.ts) queues with a
    // 0.5 s poll, so without priority the newcomer's 0.05 s polls take any slot that frees.
    const gate = run(
      ["xcode-build", "--", "bash", "-c", 'echo ran > "$0"; while [ ! -e "$1" ]; do sleep 0.02; done', join(dir, "gate.started"), join(dir, "gate-release")],
      { LAND_QUEUE_BATCH: "b-test-1", OPPI_HEAVY_POLL: "0.5" },
    );
    await waitFor(() => existsSync(gateMarker(gate.pid)), "the gate's waiting marker");

    const newcomer = run(["xcode-build", "--", "bash", "-c", `echo ran > "${join(dir, "newcomer")}"`]);
    // The gate waits for one of the two busy slots; the newcomer waits behind the gate.
    await Bun.sleep(300);
    expect(newcomer.exitCode).toBeNull();
    expect(existsSync(join(dir, "newcomer"))).toBe(false);

    writeFileSync(join(dir, "a-release"), "");
    await waitFor(() => existsSync(join(dir, "gate.started")), "the gate to take the freed slot");
    expect(existsSync(join(dir, "newcomer"))).toBe(false);

    writeFileSync(join(dir, "b-release"), "");
    await waitFor(() => existsSync(join(dir, "newcomer")), "the newcomer to run once no gate is waiting");
    expect(await newcomer.exited).toBe(0);
    expect(await a.exited).toBe(0);
    expect(await b.exited).toBe(0);
    writeFileSync(join(dir, "gate-release"), "");
    expect(await gate.exited).toBe(0);
  }, 20_000);

  test("a stale gate marker from a dead waiter blocks nobody and is cleaned up", async () => {
    // A killed waiter leaves its marker behind; a dead pid is not a hold, and the next job clears it.
    const dead = Bun.spawn(["true"]);
    await dead.exited;
    mkdirSync(join(dir, "slots", "gate-waiting"), { recursive: true });
    const marker = gateMarker(dead.pid);
    writeFileSync(marker, `${dead.pid}\n`);

    const job = run(["xcode-build", "--", "bash", "-c", `echo ran > "${join(dir, "ran")}"`]);
    expect(await job.exited).toBe(0);
    expect(existsSync(join(dir, "ran"))).toBe(true);
    expect(existsSync(marker)).toBe(false);
  });

  test("gate jobs do not defer to a gate marker, so they keep racing each other", async () => {
    const other = Bun.spawn(["sleep", "600"]);
    parents.push(other);
    mkdirSync(join(dir, "slots", "gate-waiting"), { recursive: true });
    writeFileSync(gateMarker(other.pid), `${other.pid}\n`);

    expect(await run(["xcode-build", "--", "true"], { LAND_QUEUE_BATCH: "b-test-1" }).exited).toBe(0);
    expect(existsSync(gateMarker(other.pid))).toBe(true);
  });

  test("nested use of a held class runs directly instead of deadlocking", async () => {
    const proc = run(
      ["xcode-build", "--", "bash", heavy, "xcode-build", "--", "bash", heavy, "xcode-build", "--", "echo", "inner"],
      { OPPI_HEAVY_XCODE_BUILD: "1" },
    );
    expect(await proc.exited).toBe(0);
    expect((await new Response(proc.stdout).text()).trim()).toBe("inner");
  });

  test("nesting a different class still takes that class's slot", async () => {
    const a = holder("a", "server-full");
    await waitFor(() => existsSync(join(dir, "a.started")), "holder");
    const outer = run(["xcode-build", "--", "bash", heavy, "server-full", "--", "true"]);
    await Bun.sleep(200);
    expect(outer.exitCode).toBeNull();
    writeFileSync(join(dir, "release"), "");
    expect(await outer.exited).toBe(0);
    expect(await a.exited).toBe(0);
  });
  test("a non-gate job waits while the machine is busy, then logs the wait and its status ends", async () => {
    const out = join(dir, "ran");
    const job = run(["server-full", "--", "bash", "-c", `echo ran > "${out}"`], { ...busyMachine(2), OPPI_CALLER_SESSION_ID: "s-test" });
    const stderr = new Response(job.stderr).text();
    await waitFor(() => readStatus(job.pid, "server-full")?.state === "waiting", "the waiting status");
    const waiting = readStatus(job.pid, "server-full")!;
    expect(waiting).toMatchObject({ pid: job.pid, class: "server-full", state: "waiting", reason: "load", session: "s-test", gate: false });
    expect(waiting.cmd).toBe(`bash -c echo ran > "${out}"`);
    expect(typeof waiting.since).toBe("number");
    expect(existsSync(out)).toBe(false);

    // Past OPPI_HEAVY_LOAD_WAIT the job starts anyway, as the land queue's batch does.
    expect(await job.exited).toBe(0);
    expect(existsSync(out)).toBe(true);
    const text = await stderr;
    expect(text).toContain("the machine is busy (1-minute load");
    expect(text).toMatch(/waited [0-9]+s for a 'server-full' slot \(mostly load\)/);
    const [line] = waitLines();
    expect(line).toMatchObject({ class: "server-full", pid: job.pid, session: "s-test", gate: false, reason: "load" });
    expect(line.waitedSec).toBeGreaterThanOrEqual(2);
    expect(line.end as number - (line.start as number)).toBe(line.waitedSec as number);
    expect(existsSync(statusPath(job.pid, "server-full"))).toBe(false);
  });

  test("a holder's status reads holding, a slot waiter's reads slots, and both go when they end", async () => {
    const a = holder("a", "server-full");
    await waitFor(() => existsSync(join(dir, "a.started")), "holder");
    expect(readStatus(a.pid, "server-full")).toMatchObject({ state: "holding", session: null, cwd: process.cwd(), gate: false });
    expect(readStatus(a.pid, "server-full")).not.toHaveProperty("reason");

    const waiter = run(["server-full", "--", "true"]);
    await waitFor(() => readStatus(waiter.pid, "server-full")?.reason === "slots", "the slot waiter's status");
    writeFileSync(join(dir, "release"), "");
    expect(await waiter.exited).toBe(0);
    expect(await a.exited).toBe(0);
    expect(existsSync(statusPath(a.pid, "server-full"))).toBe(false);
    expect(existsSync(statusPath(waiter.pid, "server-full"))).toBe(false);
    expect(waitLines()).toEqual([expect.objectContaining({ pid: waiter.pid, reason: "slots", gate: false })]);
  });

  test("a job that did not wait logs no wait", async () => {
    expect(await run(["server-full", "--", "true"]).exited).toBe(0);
    expect(waitLines()).toEqual([]);
  });

  test("a killed holder's status file is left for readers to ignore, and the next job removes it", async () => {
    const a = holder("a", "server-full");
    await waitFor(() => existsSync(join(dir, "a.started")), "holder");
    a.kill("SIGKILL");
    await a.exited;
    expect(readStatus(a.pid, "server-full")?.state).toBe("holding");
    expect(await run(["xcode-build", "--", "true"]).exited).toBe(0);
    expect(existsSync(statusPath(a.pid, "server-full"))).toBe(false);
  });

  test("a live job's status file stays whatever its command holds", async () => {
    // ps escapes newlines, tabs and (in the C locale) non-ASCII, so no command text is compared.
    // A builtin, not `sleep`: killing bash would orphan it, and it holds this run's stderr (a gate's log) open.
    const live = Bun.spawn(["bash", "-c", "read -r _\n: é\t"], { stdin: "pipe" });
    parents.push(live);
    const statusDir = join(dir, "slots", "status");
    mkdirSync(statusDir, { recursive: true });
    const cmd = "bash -c read -r _\n: é\t";
    writeFileSync(
      statusPath(live.pid, "server-full"),
      `${JSON.stringify({ pid: live.pid, class: "server-full", state: "holding", since: 1, session: null, cwd: "/", gate: false, cmd })}\n`,
    );
    expect(await run(["xcode-build", "--", "true"], { LC_ALL: "C", LC_CTYPE: "C" }).exited).toBe(0);
    expect(existsSync(statusPath(live.pid, "server-full"))).toBe(true);
  });

  test("gate jobs and nested use skip load admission", async () => {
    const busy = busyMachine(600);
    const gate = run(["server-full", "--", "true"], { ...busy, LAND_QUEUE_BATCH: "b-test-1" });
    expect(await gate.exited).toBe(0);
    const nested = run(["server-full", "--", "bash", heavy, "server-full", "--", "echo", "inner"], { ...busy, OPPI_HEAVY_HELD: ":server-full:" });
    expect(await nested.exited).toBe(0);
    expect((await new Response(nested.stdout).text()).trim()).toBe("inner");
    expect(existsSync(statusPath(nested.pid, "server-full"))).toBe(false);
    expect(waitLines()).toEqual([]);
  });

  test("a job waiting for the load gives up with 143 once its parent is gone", async () => {
    const parent = Bun.spawn(["sleep", "600"]);
    parents.push(parent);
    const waiter = run(["server-full", "--", "bash", "-c", `echo ran > "${join(dir, "ran")}"`], {
      ...busyMachine(600),
      OPPI_HEAVY_PARENT_PID: String(parent.pid),
    });
    const stderr = new Response(waiter.stderr).text();
    await waitFor(() => readStatus(waiter.pid, "server-full")?.reason === "load", "the load wait");
    parent.kill();
    expect(await waiter.exited).toBe(143);
    expect(existsSync(join(dir, "ran"))).toBe(false);
    expect(await stderr).toContain("caller is gone");
    expect(existsSync(statusPath(waiter.pid, "server-full"))).toBe(false);
    expect(waitLines()).toEqual([]);
  });
});
