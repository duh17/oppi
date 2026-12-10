import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import {
  appendFileSync,
  chmodSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { isOwnerAttached, isSessionEmpty } from "./rex.ts";
import { panesSummary, paneStatus, type PaneState } from "./server.ts";
import { record, RexMonitor, type BlockStatus } from "./status.ts";
import {
  newOutput,
  sendTurn,
  statusKey,
  typeText,
  watchTurn,
  type Capture,
  type Turn,
  type TurnOptions,
} from "./turn.ts";

// A fake `rex` on PATH. `events` follows events-<n>.ndjson (the n-th start) as the test appends
// to it, or prints events-<n>.once and exits; with neither it fails, as Rex that is not running.
// `block inspect` / `block call process|program_status` answer from inspect.json, process.json
// and program_status.json (or <answer>.<block>.json for one block), or "not found" (exit 3) for a
// block with a gone.<block> file. `send` and `send-key` append what they type to `sent`, and
// `capture` prints `screen`.
const FAKE_REX = `#!/bin/sh
dir="$FAKE_REX_DIR"
while [ $# -gt 0 ]; do case "$1" in --autostart=*) shift;; --timeout) shift 2;; *) break;; esac; done
case "$1" in
events)
  n=0; while [ -e "$dir/events-$n.pid" ]; do n=$((n+1)); done
  echo $$ > "$dir/events-$n.pid"
  if [ -e "$dir/events-$n.once" ]; then cat "$dir/events-$n.once"; exit 0; fi
  if [ -e "$dir/events-$n.ndjson" ]; then exec tail -n +1 -f "$dir/events-$n.ndjson"; fi
  echo "Error: cannot connect" >&2; exit 1;;
block)
  if [ "$2" = inspect ]; then block="$3"; answer=inspect; else block="$4"; answer="$5"; fi
  if [ -e "$dir/gone.$block" ]; then echo "Error: block target \\"$block\\" not found" >&2; exit 3; fi
  if [ -e "$dir/$answer.$block.json" ]; then cat "$dir/$answer.$block.json"; else cat "$dir/$answer.json"; fi;;
send|send-key|capture)
  if [ -e "$dir/gone.$3" ]; then echo "Error: block target \\"$3\\" not found" >&2; exit 3; fi
  case "$1" in
  send) printf 'text %s\\n' "$5" >> "$dir/sent";;
  send-key) printf 'key %s\\n' "$4" >> "$dir/sent";;
  capture) cat "$dir/screen";;
  esac;;
session)
  if [ "$2" = inspect ]; then
    sess="$3"
    if [ -e "$dir/gone.$sess" ]; then echo "Error: session target \\"$sess\\" not found" >&2; exit 3; fi
    if [ -e "$dir/session.$sess.json" ]; then cat "$dir/session.$sess.json"; else cat "$dir/session.json"; fi
  else exit 2; fi;;
kill)
  sess="$2"
  if [ -e "$dir/gone.$sess" ]; then echo "Error: session target \\"$sess\\" not found" >&2; exit 3; fi
  printf '%s\\n' "$sess" >> "$dir/killed"
  touch "$dir/gone.$sess";;
*) exit 2;;
esac
`;

const SESSION = "session:01a2398d-1720-7dbb-aec2-5e13af5e5323";
const BLOCK = "block:01a2398d-372f-7728-ada4-249d9c92ac9d";
const OTHER = "block:01a2398d-7d54-7036-8d8c-d3de2be8732a";
/** `rex events -s <session> --json`, recorded from Rex 0.1.0-preview.25 (personal fields cut). */
const RECORDED = readFileSync(join(import.meta.dir, "testdata/events.ndjson"), "utf8")
  .trim()
  .split("\n");

function event(type: string, payload: object): string {
  return JSON.stringify({
    type: "session_event",
    payload: { session_id: SESSION, event: { type, payload } },
  });
}

let dir: string;
let savedPath: string | undefined;
let monitor: RexMonitor;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "fake-rex-"));
  writeFileSync(join(dir, "rex"), FAKE_REX);
  chmodSync(join(dir, "rex"), 0o755);
  writeFileSync(join(dir, "inspect.json"), JSON.stringify({ session_id: SESSION }));
  writeFileSync(
    join(dir, "process.json"),
    JSON.stringify({ child: { name: "sh" }, foreground: { name: "sh" }, last_exit: null }),
  );
  writeFileSync(join(dir, "program_status.json"), JSON.stringify({ records: [] }));
  savedPath = process.env.PATH;
  process.env.PATH = `${dir}:${savedPath ?? ""}`;
  process.env.FAKE_REX_DIR = dir;
  monitor = new RexMonitor({ backoffMs: 20, maxBackoffMs: 50 });
});

afterEach(() => {
  monitor.stop();
  process.env.PATH = savedPath;
  delete process.env.FAKE_REX_DIR;
  rmSync(dir, { recursive: true, force: true });
});

async function until<T>(read: () => T | undefined, what: string, ms = 3_000): Promise<T> {
  const deadline = Date.now() + ms;
  for (;;) {
    const value = read();
    if (value !== undefined && value !== false) return value;
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

/**
 * Appends lines, at most one of them a change to `block`, to the n-th events stream, and returns
 * the block's status once it changed, or after 300 ms when nothing did.
 */
async function emit(lines: string[], block = BLOCK, n = 0): Promise<BlockStatus | undefined> {
  const before = monitor.status(block);
  appendFileSync(join(dir, `events-${n}.ndjson`), lines.map((line) => `${line}\n`).join(""));
  const deadline = Date.now() + 300;
  while (monitor.status(block) === before && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  return monitor.status(block);
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

const pid = (n: number): number => Number(readFileSync(join(dir, `events-${n}.pid`), "utf8"));

describe("RexMonitor", () => {
  test("follows a block through Rex's recorded events to its exit code, then stops", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), "");
    monitor.follow(SESSION, BLOCK);
    // Connected (the first event), then asked once what the block does: a shell, no status.
    await emit(RECORDED.slice(0, 11));
    let status = await until(() => monitor.status(BLOCK)?.open && monitor.status(BLOCK), "probe");
    expect(status).toMatchObject({ open: true, running: true, records: {} });
    expect(paneStatus(status).text).toBe("Running · sh");

    status = (await emit([RECORDED[11]!]))!;
    expect(status.records[""]).toEqual({
      state: "working",
      updatedAt: Date.parse("2026-12-02T17:38:06.07219-08:00"),
    });
    expect(paneStatus(status)).toEqual({ text: "Working", tone: "accent" });

    status = (await emit([RECORDED[12]!]))!;
    expect(status.program).toBe("bash");
    status = (await emit([RECORDED[13]!]))!;
    expect(status.records[""]).toEqual({
      state: "blocked",
      kind: "permission",
      msg: "Allow rm?",
      updatedAt: Date.parse("2026-12-02T17:38:07.182366-08:00"),
    });
    expect(paneStatus(status)).toEqual({ text: "Needs you · Allow rm?", tone: "warning" });

    // Rex drops a kind it does not know; the plugin shows the block as blocked with no kind.
    status = (await emit([RECORDED[14]!]))!;
    expect(paneStatus(status)).toEqual({ text: "Needs you", tone: "warning" });

    // A child record and its removal; the root record still speaks for the block.
    status = (await emit([RECORDED[15]!]))!;
    expect(status.records["build/test"]).toEqual({
      state: "working",
      updatedAt: Date.parse("2026-12-02T17:38:09.416961-08:00"),
    });
    status = (await emit([RECORDED[16]!]))!;
    expect(Object.keys(status.records)).toEqual([""]);

    // Unknown event types, unknown states and lines that are not JSON change nothing.
    const unchanged = await emit([
      event("block_teleported", { block_id: BLOCK }),
      event("block_event", {
        block_id: BLOCK,
        name: "program_status_changed",
        payload: { id: "", record: { state: "paused" } },
      }),
      event("block_event", { block_id: BLOCK, name: "hologram_changed", payload: {} }),
      "not json",
    ]);
    expect(unchanged).toBe(status);

    status = (await emit([RECORDED[17]!]))!;
    expect(paneStatus(status)).toEqual({ text: "Done", tone: "success" });

    status = (await emit([RECORDED[18]!]))!;
    expect(status).toMatchObject({ running: false, exitCode: 3 });
    expect(paneStatus(status)).toEqual({ text: "Done · exit 3", tone: "danger" });

    const events = pid(0);
    expect(alive(events)).toBe(true);
    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    status = (await emit(RECORDED.slice(19)))!;
    expect(status.open).toBe(false);
    expect(monitor.status(BLOCK)).toMatchObject({ open: false, exitCode: 3 });
    // No followed block is left in the session: its events child stops.
    await until(() => !alive(events), "the events child to stop");
  });

  test("shares one events child per Rex session and stops it after its last block", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), "");
    monitor.follow(SESSION, BLOCK);
    monitor.follow(SESSION, OTHER);
    monitor.follow(SESSION, BLOCK);
    await emit([RECORDED[0]!]);
    await until(() => monitor.status(OTHER)?.open, "the second block's probe");
    expect(existsSync(join(dir, "events-1.pid"))).toBe(false);
    const events = pid(0);

    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    await emit([event("block_closed", { block_id: BLOCK })]);
    expect(monitor.status(BLOCK)?.open).toBe(false);
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect(alive(events)).toBe(true);

    writeFileSync(join(dir, `gone.${OTHER}`), "");
    await emit([event("block_closed", { block_id: OTHER })], OTHER);
    await until(() => !alive(events), "the events child to stop");
    // A closed block is not followed again.
    monitor.follow(SESSION, BLOCK);
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect(existsSync(join(dir, "events-1.pid"))).toBe(false);
  });

  test("starts a dead events child again and reads the exit code it missed", async () => {
    writeFileSync(join(dir, "events-0.once"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, "events-2.ndjson"), `${RECORDED[0]}\n`);
    monitor.follow(SESSION, BLOCK);
    // While it is away, the program exits in a pane kept open; Rex is not answering at first.
    writeFileSync(
      join(dir, "process.json"),
      JSON.stringify({ child: null, foreground: null, last_exit: { exit_code: 2 } }),
    );
    const status = await until(
      () => existsSync(join(dir, "events-2.pid")) && monitor.status(BLOCK)?.exitCode,
      "the third start's probe",
    );
    expect(status).toBe(2);
    expect(paneStatus(monitor.status(BLOCK))).toEqual({ text: "Ended · exit 2", tone: "danger" });
  });

  test("a block whose tab moved to another session stays open and is followed there", async () => {
    const ELSEWHERE = "session:01a23999-e761-721e-be88-001df585b9eb";
    writeFileSync(join(dir, "events-0.ndjson"), "");
    writeFileSync(join(dir, "events-1.ndjson"), "");
    monitor.follow(SESSION, BLOCK);
    await emit([RECORDED[0]!]);
    // Rex closes the block in its old session as the window moves (recorded with `window move`).
    writeFileSync(join(dir, `inspect.${BLOCK}.json`), JSON.stringify({ session_id: ELSEWHERE }));
    await emit([event("block_closed", { block_id: BLOCK })]);
    await until(() => monitor.sessionOf(BLOCK) === ELSEWHERE, "the move");
    expect(monitor.status(BLOCK)?.open).not.toBe(false);
    await until(() => !alive(pid(0)), "the old session's child to stop");
    // Events from its new session reach it.
    await until(() => existsSync(join(dir, "events-1.pid")), "the new session's child");
    appendFileSync(
      join(dir, "events-1.ndjson"),
      `${RECORDED[0]}\n${RECORDED[13]!.replace(SESSION, ELSEWHERE)}\n`,
    );
    const status = await until(
      () => monitor.status(BLOCK)?.records[""]?.state === "blocked" && monitor.status(BLOCK),
      "the blocked report from the new session",
    );
    expect(paneStatus(status)).toEqual({ text: "Needs you · Allow rm?", tone: "warning" });
  });

  test("a block Rex no longer has is closed, and its session followed no more", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    monitor.follow(SESSION, BLOCK);
    await until(() => monitor.status(BLOCK)?.open === false, "the block to close");
    await until(() => existsSync(join(dir, "events-0.pid")) && !alive(pid(0)), "the child to stop");
    expect(paneStatus(monitor.status(BLOCK))).toEqual({ text: "Ended", tone: "secondary" });
  });

  test("a closed pane keeps its final done/error status, turns blocked into Ended · msg, and uses Ended without one", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), "");
    writeFileSync(
      join(dir, "program_status.json"),
      JSON.stringify({ records: [{ id: "", state: "done", msg: "all tests pass" }] }),
    );
    monitor.follow(SESSION, BLOCK);
    await emit([RECORDED[0]!]);
    await until(() => monitor.status(BLOCK)?.open, "the probe");
    expect(paneStatus(monitor.status(BLOCK))).toEqual({
      text: "Done · all tests pass",
      tone: "success",
    });
    // Closing the block keeps the final `done` status and message.
    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    await emit([event("block_closed", { block_id: BLOCK })]);
    await until(() => monitor.status(BLOCK)?.open === false, "the block to close");
    expect(paneStatus(monitor.status(BLOCK))).toEqual({
      text: "Done · all tests pass",
      tone: "success",
    });
    // Error stays Error · msg; blocked becomes Ended · msg (never Needs you once ended);
    // no final status uses Ended · exit N / Ended.
    expect(
      paneStatus({ open: false, records: { "": { state: "error", msg: "quota exceeded" } } }),
    ).toEqual({ text: "Error · quota exceeded", tone: "danger" });
    expect(
      paneStatus({
        open: false,
        records: { "": { state: "blocked", kind: "permission", msg: "Trust this folder?" } },
      }),
    ).toEqual({ text: "Ended · Trust this folder?", tone: "secondary" });
    expect(paneStatus({ open: false, exitCode: 0, records: {} })).toEqual({
      text: "Ended · exit 0",
      tone: "success",
    });
    expect(paneStatus({ open: false, records: {} })).toEqual({
      text: "Ended",
      tone: "secondary",
    });
  });

  test("an events child dies with a server that is SIGKILLed", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), "");
    const script = `import { RexMonitor } from ${JSON.stringify(join(import.meta.dir, "status.ts"))};
      new RexMonitor().follow(${JSON.stringify(SESSION)}, ${JSON.stringify(BLOCK)});
      setInterval(() => undefined, 1000);`;
    // A server of its own, with the fake `rex` on its PATH.
    const server = Bun.spawn([process.execPath, "-e", script], {
      env: { ...process.env },
      stdio: ["ignore", "ignore", "inherit"],
    });
    try {
      const events = await until(
        () => existsSync(join(dir, "events-0.pid")) && pid(0),
        "the child",
      );
      expect(alive(events)).toBe(true);
      server.kill("SIGKILL");
      await server.exited;
      await until(() => !alive(events), "the orphaned events child to stop");
    } finally {
      server.kill("SIGKILL");
    }
  });

  test("retire() keeps delivering events while a listener stays, then stops on last unsubscribe", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), "");
    const received: string[] = [];
    const unsub1 = monitor.subscribe((block) => received.push(`1:${block}`));
    const unsub2 = monitor.subscribe((block) => received.push(`2:${block}`));

    monitor.follow(SESSION, BLOCK);
    await emit([RECORDED[0]!]);
    await until(() => monitor.status(BLOCK)?.open === true, "initial probe");
    const events = pid(0);
    expect(alive(events)).toBe(true);

    // Retiring with active listeners keeps the stream child alive and keeps delivering events.
    monitor.retire();
    monitor.retire();
    expect(monitor.status(BLOCK)?.open).toBe(true);
    expect(alive(events)).toBe(true);
    received.length = 0;

    const working = await emit([RECORDED[11]!]);
    expect(working?.records[""]?.state).toBe("working");
    expect(received).toEqual([`1:${BLOCK}`, `2:${BLOCK}`]);
    expect(alive(events)).toBe(true);

    // Unsubscribing one of two listeners keeps the retired monitor alive for the remaining one.
    unsub1();
    received.length = 0;
    const done = await emit([RECORDED[17]!]);
    expect(done?.records[""]?.state).toBe("done");
    expect(received).toEqual([`2:${BLOCK}`]);
    expect(alive(events)).toBe(true);

    // Unsubscribing the last listener stops the monitor cleanly.
    unsub2();
    await until(() => !alive(events), "retired events child to stop after last unsubscribe");
    expect(monitor.status(BLOCK)).toBeUndefined();
    expect(monitor.sessionOf(BLOCK)).toBeUndefined();
    // Stopped monitor follows nothing again; calling stop() / retire() after is safe.
    monitor.follow(SESSION, OTHER);
    monitor.retire();
    monitor.stop();
    await new Promise((resolve) => setTimeout(resolve, 60));
    expect(existsSync(join(dir, "events-1.pid"))).toBe(false);
  });

  test("retire() with no listeners stops at once, and stop() after retire() stops immediately", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), "");
    monitor.follow(SESSION, BLOCK);
    await emit([RECORDED[0]!]);
    await until(() => monitor.status(BLOCK)?.open === true, "initial probe");
    const events = pid(0);
    expect(alive(events)).toBe(true);

    monitor.retire();
    await until(() => !alive(events), "events child to stop at once on retire without listeners");
    expect(monitor.status(BLOCK)).toBeUndefined();
    expect(monitor.sessionOf(BLOCK)).toBeUndefined();
    monitor.retire();
    monitor.stop();

    // Calling stop() after retire() while a listener is still attached stops at once.
    const second = new RexMonitor({ backoffMs: 20, maxBackoffMs: 50 });
    writeFileSync(join(dir, "events-1.ndjson"), "");
    const unsub = second.subscribe(() => undefined);
    try {
      second.follow(SESSION, BLOCK);
      await until(() => existsSync(join(dir, "events-1.pid")), "second events child");
      appendFileSync(join(dir, "events-1.ndjson"), `${RECORDED[0]}\n`);
      await until(() => second.status(BLOCK)?.open === true, "second probe");
      const secondPid = pid(1);
      expect(alive(secondPid)).toBe(true);

      second.retire();
      expect(second.status(BLOCK)?.open).toBe(true);
      expect(alive(secondPid)).toBe(true);
      second.stop();
      await until(() => !alive(secondPid), "second events child to stop on explicit stop()");
      expect(second.status(BLOCK)).toBeUndefined();
      // Late unsubscribe after explicit stop() is safe.
      unsub();
    } finally {
      second.stop();
    }
  });

  test("reloaded server.ts retires a previous monitor that supports retire() and falls back to stop()", () => {
    const serverPath = JSON.stringify(join(import.meta.dir, "server.ts"));
    const runReload = (withRetire: boolean): string[] => {
      const previous = withRetire
        ? `{ retire: () => calls.push("retire"), stop: () => calls.push("stop") }`
        : `{ stop: () => calls.push("stop") }`;
      const script = `const MONITOR = Symbol.for("oppi.rex-panes.monitor");
        const calls = [];
        globalThis[MONITOR] = ${previous};
        const { panesView } = await import(${serverPath});
        const stopWatch = panesView.watch(
          { page: "list", target: { scope: "session", sessionId: "s", conversation: {} } },
          () => undefined,
        );
        stopWatch();
        console.log(JSON.stringify(calls));`;
      const result = Bun.spawnSync([process.execPath, "-e", script], {
        cwd: import.meta.dir,
        stdout: "pipe",
        stderr: "pipe",
      });
      if (result.exitCode !== 0) {
        throw new Error(result.stderr.toString() || `exit ${result.exitCode}`);
      }
      return JSON.parse(result.stdout.toString().trim()) as string[];
    };

    expect(runReload(true)).toEqual(["retire"]);
    expect(runReload(false)).toEqual(["stop"]);
  });

  test("exit hook stops every unstopped monitor (including a retired one) and stopped monitors leave the set", () => {
    const serverPath = JSON.stringify(join(import.meta.dir, "server.ts"));
    const statusPath = JSON.stringify(join(import.meta.dir, "status.ts"));
    const outFile = join(dir, "exit-stops.json");
    const script = `
      import { writeFileSync } from "node:fs";
      import { RexMonitor } from ${statusPath};
      const MONITOR = Symbol.for("oppi.rex-panes.monitor");
      const LIVE = Symbol.for("oppi.rex-panes.live-monitors");
      const stopped = [];
      const live = new Set();
      globalThis[LIVE] = live;

      // Simulate an earlier reloaded monitor that drains before exit (must leave the live set).
      const drained = new RexMonitor({
        onStop: () => {
          stopped.push("drained");
          live.delete(drained);
        },
      });
      live.add(drained);
      const unsubDrained = drained.subscribe(() => undefined);
      drained.retire();
      unsubDrained();
      const drainedStillInSet = live.has(drained);

      // Simulate a previous live monitor with an active watch when server.ts reloads.
      const prev = new RexMonitor({
        onStop: () => {
          stopped.push("prev");
          live.delete(prev);
        },
      });
      live.add(prev);
      prev.subscribe(() => undefined);
      globalThis[MONITOR] = prev;

      const { panesView } = await import(${serverPath});
      panesView.watch(
        { page: "list", target: { scope: "session", sessionId: "s", conversation: {} } },
        () => undefined,
      );
      const current = globalThis[MONITOR];
      const origStop = current.stop.bind(current);
      current.stop = () => {
        stopped.push("current");
        origStop();
      };
      const liveBeforeExit = live.size;

      process.on("exit", () => {
        writeFileSync(${JSON.stringify(outFile)}, JSON.stringify({
          stopped,
          drainedStillInSet,
          liveBeforeExit,
          liveAfterExit: live.size,
        }));
      });
    `;
    const result = Bun.spawnSync([process.execPath, "-e", script], {
      cwd: import.meta.dir,
      stdout: "pipe",
      stderr: "pipe",
    });
    if (result.exitCode !== 0) {
      throw new Error(result.stderr.toString() || `exit ${result.exitCode}`);
    }
    const data = JSON.parse(readFileSync(outFile, "utf8")) as {
      stopped: string[];
      drainedStillInSet: boolean;
      liveBeforeExit: number;
      liveAfterExit: number;
    };
    expect(data.drainedStillInSet).toBe(false);
    expect(data.liveBeforeExit).toBe(2);
    expect(data.stopped).toEqual(["drained", "prev", "current"]);
    expect(data.liveAfterExit).toBe(0);
  });
});

describe("pill", () => {
  const pane = (id: string, status?: BlockStatus): PaneState => ({
    pane: { id, name: id, command: [], session: SESSION, block: id },
    ...(status ? { status } : {}),
  });
  const open = (records: BlockStatus["records"]): BlockStatus => ({
    open: true,
    running: true,
    records,
  });

  test("counts the panes that need the person first, then those working", () => {
    const summary = panesSummary([
      pane("a", open({ "": { state: "working" } })),
      pane("b", open({ "": { state: "idle" }, "job/1": { state: "blocked", kind: "question" } })),
      pane("c", open({ "": { state: "working", progress: 40 } })),
      pane("d", { open: false, running: false, exitCode: 0, records: { "": { state: "done" } } }),
    ]);
    expect(summary).toEqual({ text: "1 needs you · 2 working", tone: "warning" });
  });

  test("a program without a status counts as open; nothing known reads as Rex unavailable", () => {
    expect(panesSummary([pane("a", open({}))])).toEqual({ text: "1 open", tone: "accent" });
    expect(panesSummary([pane("a"), pane("b")])).toEqual({
      text: "Rex unavailable",
      tone: "warning",
    });
    expect(panesSummary([pane("a", { open: false, records: {} })])).toEqual({
      text: "Ended",
      tone: "secondary",
    });
  });
});

describe("a turn: rex_send with wait", () => {
  const programStatus = (state: string, kind?: string): string =>
    event("block_event", {
      block_id: BLOCK,
      name: "program_status_changed",
      payload: { id: "", record: { state, ...(kind ? { kind } : {}) } },
    });
  const foreground = (name: string, ancestors: string[] = []): string =>
    event("block_event", {
      block_id: BLOCK,
      name: "process_changed",
      payload: {
        foreground: { name },
        ...(ancestors.length ? { ancestors: ancestors.map((n) => ({ name: n })) } : {}),
      },
    });
  const append = (...lines: string[]): void =>
    appendFileSync(join(dir, "events-0.ndjson"), lines.map((line) => `${line}\n`).join(""));
  const sleep = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

  /**
   * Sends "hi" with a wait to a pane whose program last reported `prior` (none: no status), and
   * returns once the text and Return were typed, with the pending turn.
   */
  async function send(
    prior: string | undefined,
    options: Partial<TurnOptions> = {},
  ): Promise<{ turn: Promise<Turn | undefined>; settled: () => boolean }> {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    const records = prior ? [{ id: "", state: prior }] : [];
    writeFileSync(join(dir, "program_status.json"), JSON.stringify({ records }));
    writeFileSync(join(dir, "screen"), "earlier work\n> ");
    const turn = sendTurn(monitor, { session: SESSION, block: BLOCK }, "hi", true, {
      timeoutMs: 5_000,
      quietMs: 300,
      ...options,
    });
    let settled = false;
    turn.then(
      () => (settled = true),
      () => (settled = true),
    );
    await until(
      () =>
        existsSync(join(dir, "sent")) && readFileSync(join(dir, "sent"), "utf8").includes("key"),
      "the text and Return",
    );
    expect(readFileSync(join(dir, "sent"), "utf8")).toBe("text hi\nkey enter\n");
    return { turn, settled: () => settled };
  }

  test("a done left from the last turn ends nothing; the next done after working does", async () => {
    const { turn, settled } = await send("done");
    // The program starts working a moment after the send: the stale "done" must not end the turn.
    await sleep(400);
    expect(settled()).toBe(false);
    append(programStatus("working"));
    await sleep(100);
    expect(settled()).toBe(false);
    writeFileSync(join(dir, "screen"), "earlier work\n> hi\nThe answer.\n> ");
    append(programStatus("done"));
    expect(await turn).toMatchObject({
      reason: "status",
      state: "done",
      alreadyWorking: false,
      output: "> hi\nThe answer.\n> ",
    });
  });

  test("ends when the program needs the person", async () => {
    const { turn } = await send("idle", { blockedHoldMs: 50 });
    append(programStatus("working"), programStatus("blocked", "permission"));
    expect(await turn).toMatchObject({ reason: "status", state: "blocked", kind: "permission" });
  });

  test("text sent while the program works ends at that work's end, and says so", async () => {
    const { turn } = await send("working");
    append(programStatus("done"));
    expect(await turn).toMatchObject({ reason: "status", state: "done", alreadyWorking: true });
  });

  test("ends when the program exits", async () => {
    const { turn } = await send(undefined);
    append(
      event("block_event", {
        block_id: BLOCK,
        name: "child_exited",
        payload: { exit_code: 3 },
      }),
    );
    expect(await turn).toMatchObject({ reason: "exited", exitCode: 3 });
  });

  test("stops waiting at the timeout", async () => {
    const { turn } = await send("done", { timeoutMs: 400 });
    append(programStatus("working"));
    const ended = (await turn)!;
    expect(ended).toMatchObject({
      reason: "timeout",
      status: { records: { "": { state: "working" } } },
    });
    expect(ended.elapsedMs).toBeGreaterThanOrEqual(390);
  });

  test("a cancelled call stops waiting and rejects with its reason", async () => {
    const controller = new AbortController();
    const { turn, settled } = await send("done", { signal: controller.signal });
    await sleep(100);
    expect(settled()).toBe(false);
    const reason = new Error("cancelled");
    controller.abort(reason);
    await expect(turn).rejects.toBe(reason);
  });

  test("a program without status ends once its own process is back in front and quiet", async () => {
    const { turn, settled } = await send(undefined);
    // The shell runs a command: no end while it holds the foreground, however quiet.
    append(foreground("sleep", ["sh"]));
    await sleep(700);
    expect(settled()).toBe(false);
    writeFileSync(join(dir, "screen"), "earlier work\n> hi\nslept\n> ");
    append(foreground("sh"));
    const started = Date.now();
    expect(await turn).toMatchObject({ reason: "quiet", quietMs: 300, output: "> hi\nslept\n> " });
    expect(Date.now() - started).toBeGreaterThanOrEqual(250);
  });

  test("a pane Rex no longer has is not typed into", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    const turn = await sendTurn(monitor, { session: SESSION, block: BLOCK }, "hi", true, {
      timeoutMs: 1_000,
    });
    expect(turn).toBeUndefined();
    expect(existsSync(join(dir, "sent"))).toBe(false);
  });
});

describe("newOutput", () => {
  const whole = (text: string): Capture => ({ text, cut: false });

  test("is what follows the first line that changed", () => {
    expect(newOutput(whole("a\nb\n$ "), whole("a\nb\n$ ls\nfile\n$ "))).toBe("$ ls\nfile\n$ ");
    expect(newOutput(whole("a\n$ "), whole("a\n$ "))).toBe("");
    // An agent's screen that drops blank lines as it redraws: only the new turn is new.
    expect(
      newOutput(
        whole("Agent v1\n\n\n\n> first\nanswer 1\n\n───\n>\n───"),
        whole("Agent v1\n\n> first\nanswer 1\n\n> second\nanswer 2\n\n───\n>\n───"),
      ),
    ).toBe("> second\nanswer 2\n\n───\n>\n───");
    // A cleared screen is all new.
    expect(newOutput(whole("a\nb\n$ "), whole("$ clear\n$ "))).toBe("$ clear\n$ ");
  });

  test("lines up two captures cut at different points of a long scrollback", () => {
    const before = { text: "ne 1\nline 2\nline 3\nline 4\nline 5\nline 6\n$ ", cut: true };
    const after = { text: "e 3\nline 4\nline 5\nline 6\n$ make\nbuilt\n$ ", cut: true };
    expect(newOutput(before, after)).toBe("$ make\nbuilt\n$ ");
    // Fewer lines than the anchor match, up to the line typed on.
    const short = { text: "ne 5\nline 6\n$ ", cut: true };
    expect(newOutput(short, { text: "e 5\nline 6\n$ hi", cut: true })).toBe("$ hi");
  });
});

describe("status detail from agy events and program_status probe", () => {
  const AGY_EVENTS = readFileSync(join(import.meta.dir, "testdata/agy-events.ndjson"), "utf8")
    .trim()
    .split("\n");
  const AGY_QE = readFileSync(join(import.meta.dir, "testdata/agy-question-error.ndjson"), "utf8")
    .trim()
    .split("\n");
  const PROBE = JSON.parse(
    readFileSync(join(import.meta.dir, "testdata/program-status-probe.json"), "utf8"),
  ) as { first: { records: unknown[] }; second: { records: unknown[] } };

  test("record() preserves msg (one line, <= 2048 UTF-8 bytes), updatedAt, and ownerPid", () => {
    const first = record(PROBE.first.records[0]);
    const second = record(PROBE.second.records[0]);
    expect(first).toEqual({
      state: "done",
      msg: "hi",
      updatedAt: Date.parse("2026-12-09T18:14:01.565892-08:00"),
      ownerPid: 26342,
    });
    expect(second!.updatedAt).toBeGreaterThan(first!.updatedAt!);

    // Control characters collapse to spaces, trimmed, and UTF-8 byte cap holds.
    const multiline = record({ state: "error", msg: "  line 1\r\n\tline 2\x07  " });
    expect(multiline?.msg).toBe("line 1 line 2");

    const huge = record({ state: "done", msg: "é".repeat(1500) });
    expect(Buffer.byteLength(huge!.msg!, "utf8")).toBeLessThanOrEqual(2_048);
    expect(Buffer.byteLength(huge!.msg!, "utf8")).toBeGreaterThan(2_000);
  });

  test("monitor reads msg and updatedAt from real agy events and probe responses", async () => {
    const agySession = "session:01a25dad-eda9-71dc-80ce-60003a9a405e";
    const trustBlock = "block:01a25dad-eda9-727c-906b-b6ab7491c69c";
    const qeBlock = "block:01a25dcb-191d-7e3c-9cf3-cca70ed72261";
    const errBlock = "block:01a25dcc-2ee4-7cc5-8fbf-8e636b4c3d99";

    writeFileSync(join(dir, "events-0.ndjson"), "");
    writeFileSync(join(dir, "inspect.json"), JSON.stringify({ session_id: agySession }));
    writeFileSync(join(dir, `program_status.${trustBlock}.json`), JSON.stringify(PROBE.first));

    monitor.follow(agySession, trustBlock);
    monitor.follow(agySession, qeBlock);
    monitor.follow(agySession, errBlock);

    // Probe populates msg and updatedAt from `program_status`.
    appendFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]!.replace(SESSION, agySession)}\n`);
    const probed = await until(() => monitor.status(trustBlock)?.records[""], "probe record");
    expect(probed).toEqual({
      state: "done",
      msg: "hi",
      updatedAt: Date.parse("2026-12-09T18:14:01.565892-08:00"),
      ownerPid: 26342,
    });
    expect(paneStatus(monitor.status(trustBlock))).toEqual({ text: "Done · hi", tone: "success" });

    // Real agy trust prompt, question, and error events.
    const trustStatus = (await emit([AGY_EVENTS[0]!], trustBlock))!;
    expect(paneStatus(trustStatus)).toEqual({
      text: "Needs you · Trust this folder?",
      tone: "warning",
    });

    const qStatus = (await emit([AGY_QE[2]!], qeBlock))!;
    expect(paneStatus(qStatus)).toEqual({
      text: "Needs you · Which file should I count lines in?",
      tone: "warning",
    });

    const errStatus = (await emit([AGY_QE[11]!], errBlock))!;
    expect(paneStatus(errStatus)).toEqual({
      text: "Error · failed to construct executor: plan model not specified; you…",
      tone: "danger",
    });
  });
});

describe("shared end rule (watchTurn & typeText)", () => {
  const statusEvent = (
    state: string,
    opts: { kind?: string; msg?: string; updatedAt?: number; pid?: number } = {},
  ): string =>
    event("block_event", {
      block_id: BLOCK,
      name: "program_status_changed",
      payload: {
        id: "",
        record: {
          state,
          ...(opts.kind ? { kind: opts.kind } : {}),
          ...(opts.msg !== undefined ? { msg: opts.msg } : {}),
          ...(opts.updatedAt !== undefined
            ? { updated_at: new Date(opts.updatedAt).toISOString() }
            : {}),
          ...(opts.pid !== undefined ? { owner: { pid: opts.pid, name: "agy" } } : {}),
        },
      },
    });
  const append = (...lines: string[]): void =>
    appendFileSync(join(dir, "events-0.ndjson"), lines.map((line) => `${line}\n`).join(""));
  const sleep = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

  async function primeMonitor(records: unknown[] = []): Promise<void> {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, "program_status.json"), JSON.stringify({ records }));
    monitor.follow(SESSION, BLOCK);
    await until(() => monitor.status(BLOCK)?.open === true, "monitor ready");
  }

  test("startup blocked:auth blip ends nothing; a held blocked ends after the hold", async () => {
    await primeMonitor([]);
    const since = Date.now();
    const progressEvents: { started: boolean; worked: boolean }[] = [];

    // 1. Short blocked:auth blip (40 ms) followed by idle -> working -> done does NOT end on blocked.
    const watch1 = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      {
        since,
        blockedHoldMs: 120,
        timeoutMs: 3_000,
        onProgress: (state) => {
          progressEvents.push(state);
        },
      },
    );
    append(
      statusEvent("blocked", { kind: "auth", msg: "Sign in required", updatedAt: since + 10 }),
    );
    await sleep(40);
    append(statusEvent("idle", { updatedAt: since + 50 }));
    await sleep(120);
    append(statusEvent("working", { updatedAt: since + 170 }));
    append(statusEvent("done", { msg: "ok", updatedAt: since + 200 }));
    const res1 = await watch1;
    expect(res1.end).toMatchObject({ reason: "status", state: "done", msg: "ok" });
    expect(progressEvents).toEqual([
      { started: true, worked: false },
      { started: true, worked: true },
    ]);

    // 2. A blocked state that holds past blockedHoldMs ends the turn.
    const since2 = since + 500;
    const watch2 = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      {
        since: since2,
        priorKey: statusKey(monitor.status(BLOCK)?.records[""]),
        blockedHoldMs: 120,
        timeoutMs: 3_000,
      },
    );
    const t0 = Date.now();
    append(
      statusEvent("blocked", {
        kind: "permission",
        msg: "Trust this folder?",
        updatedAt: since2 + 10,
      }),
    );
    const res2 = await watch2;
    expect(Date.now() - t0).toBeGreaterThanOrEqual(100);
    expect(res2.end).toMatchObject({
      reason: "status",
      state: "blocked",
      kind: "permission",
      msg: "Trust this folder?",
    });
  });

  test("ignores done before since and repainted done before started; fast idle -> done ends turn", async () => {
    const tOld = Date.now() - 5_000;
    await primeMonitor([
      {
        id: "",
        state: "done",
        msg: "old",
        updated_at: new Date(tOld).toISOString(),
        owner: { pid: 7 },
      },
    ]);
    const since = Date.now();
    const watch = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      { since, priorKey: statusKey(monitor.status(BLOCK)?.records[""]), timeoutMs: 3_000 },
    );
    let settled = false;
    watch.then(() => (settled = true));

    // Stale done (updated_at <= since) is ignored.
    append(statusEvent("done", { msg: "old", updatedAt: tOld, pid: 7 }));
    // Repainted done with updated_at > since before `started` is ALSO ignored.
    append(statusEvent("done", { msg: "old", updatedAt: since + 20, pid: 7 }));
    await sleep(120);
    expect(settled).toBe(false);

    // Fast turn: `idle` (no `working` seen) marks started, then `done` ends the turn.
    append(statusEvent("idle", { updatedAt: since + 150, pid: 7 }));
    await sleep(50);
    expect(settled).toBe(false);
    append(statusEvent("done", { msg: "fast answer", updatedAt: since + 200, pid: 7 }));
    const res = await watch;
    expect(res.end).toMatchObject({
      reason: "status",
      state: "done",
      msg: "fast answer",
      ownerPid: 7,
    });
  });

  test("after a restart (resumed: true), a new done newer than since ends turn while a repainted prior done is ignored", async () => {
    const since = Date.now();
    await primeMonitor([
      {
        id: "",
        state: "done",
        msg: "prev",
        updated_at: new Date(since + 50).toISOString(),
        owner: { pid: 42 },
      },
    ]);
    const watch = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      {
        since,
        started: false,
        resumed: true,
        priorDone: { msg: "prev", ownerPid: 42 },
        timeoutMs: 3_000,
      },
    );
    let settled = false;
    watch.then(() => (settled = true));

    // Matches priorDone (msg + ownerPid): treated as repaint and ignored.
    await sleep(100);
    expect(settled).toBe(false);

    // Different done newer than since: ends immediately even without seeing working/idle.
    append(statusEvent("done", { msg: "after restart", updatedAt: since + 200, pid: 42 }));
    const res = await watch;
    expect(res.end).toMatchObject({ reason: "status", state: "done", msg: "after restart" });
  });

  test("typeText with empty text and enter: true presses Return only", async () => {
    expect(await typeText(BLOCK, "", true)).toBe(true);
    expect(readFileSync(join(dir, "sent"), "utf8")).toBe("key enter\n");
  });

  test("fast done present on first look (and launch done without working) ends immediately unless priorDone repaint", async () => {
    const since = Date.now();
    await primeMonitor([
      {
        id: "",
        state: "done",
        msg: "fast-2s-turn",
        updated_at: new Date(since + 50).toISOString(),
        owner: { pid: 55 },
      },
    ]);
    // 1. First look sees a new `done` newer than `since` -> ends immediately without seeing working/idle.
    const fast = await watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      { since, priorDone: { msg: "older", ownerPid: 55 }, timeoutMs: 3_000 },
    );
    expect(fast.end).toMatchObject({ reason: "status", state: "done", msg: "fast-2s-turn" });

    // 2. First look sees a repaint of `priorDone` -> ignored (does not end until a new done arrives).
    const repaintWatch = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      { since, priorDone: { msg: "fast-2s-turn", ownerPid: 55 }, timeoutMs: 3_000 },
    );
    let repaintSettled = false;
    repaintWatch.then(() => (repaintSettled = true));
    await sleep(80);
    expect(repaintSettled).toBe(false);
    append(statusEvent("working", { updatedAt: since + 100, pid: 55 }));
    append(statusEvent("done", { msg: "real-next", updatedAt: since + 120, pid: 55 }));
    expect((await repaintWatch).end).toMatchObject({
      reason: "status",
      state: "done",
      msg: "real-next",
    });

    // 3. Launch brief (`isLaunch: true`): empty initial look, then straight to `done` without `working`/`idle`.
    const launchBlock = OTHER;
    writeFileSync(join(dir, `program_status.${launchBlock}.json`), JSON.stringify({ records: [] }));
    monitor.follow(SESSION, launchBlock);
    await until(() => monitor.status(launchBlock)?.open === true, "launch block ready");
    const launchSince = Date.now();
    const launchWatch = watchTurn(
      monitor,
      { session: SESSION, block: launchBlock },
      { since: launchSince, isLaunch: true, timeoutMs: 3_000 },
    );
    append(
      event("block_event", {
        block_id: launchBlock,
        name: "program_status_changed",
        payload: {
          id: "",
          record: {
            state: "done",
            msg: "launch-fast",
            updated_at: new Date(launchSince + 80).toISOString(),
            owner: { pid: 88, name: "agy" },
          },
        },
      }),
    );
    expect((await launchWatch).end).toMatchObject({
      reason: "status",
      state: "done",
      msg: "launch-fast",
    });
  });

  test("repeated identical done msg and pid after working since send ends on first look instead of hanging", async () => {
    const turn1Done = Date.now() - 1_000;
    await primeMonitor([
      {
        id: "",
        state: "done",
        msg: "ready",
        updated_at: new Date(turn1Done).toISOString(),
        owner: { pid: 55 },
      },
    ]);

    const since = Date.now();
    // Before watchTurn starts, the pane works and finishes with the exact same msg and pid.
    append(
      statusEvent("working", { updatedAt: since + 20, pid: 55 }),
      statusEvent("done", { msg: "ready", updatedAt: since + 60, pid: 55 }),
    );
    await until(
      () => (monitor.status(BLOCK)?.records[""]?.updatedAt ?? 0) >= since + 60,
      "repeated done received by monitor",
    );
    expect(monitor.lastWorkingAt(BLOCK)).toBe(since + 20);

    const res = await watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      { since, priorDone: { msg: "ready", ownerPid: 55 }, timeoutMs: 3_000 },
    );
    expect(res.end).toMatchObject({ reason: "status", state: "done", msg: "ready", ownerPid: 55 });
  });

  test("timestamped working -> idle ends the turn; idle -> working -> done does not end at initial idle", async () => {
    const since = Date.now();
    await primeMonitor([]);
    const watch = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      { since, timeoutMs: 3_000 },
    );
    let settled = false;
    watch.then(() => (settled = true));

    // Initial idle before working does not end the turn.
    append(statusEvent("idle", { updatedAt: since + 10, pid: 10 }));
    await sleep(60);
    expect(settled).toBe(false);

    // Working, then idle -> ends the turn with state: "idle".
    append(statusEvent("working", { updatedAt: since + 80, pid: 10 }));
    await sleep(40);
    expect(settled).toBe(false);
    append(statusEvent("idle", { msg: "ready", updatedAt: since + 130, pid: 10 }));
    expect((await watch).end).toMatchObject({
      reason: "status",
      state: "idle",
      msg: "ready",
      ownerPid: 10,
    });
  });

  test("watchTurn with timeoutMs <= 0 probes once and reports a turn that ended while down", async () => {
    const since = Date.now() - 10_000;
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(
      join(dir, "program_status.json"),
      JSON.stringify({
        records: [
          {
            id: "",
            state: "done",
            msg: "finished-while-down",
            updated_at: new Date(since + 5_000).toISOString(),
            owner: { pid: 33 },
          },
        ],
      }),
    );
    // Monitor is NOT connected yet; timeout is already up (`timeoutMs: 0`).
    const res = await watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      { since, resumed: true, timeoutMs: 0 },
    );
    expect(res.end).toMatchObject({
      reason: "status",
      state: "done",
      msg: "finished-while-down",
    });
  });

  test("a Rex disconnect mid-hold resumes the blocked hold when reconnect probe reports blocked", async () => {
    // First events stream prints one line and exits; wait so we can trigger reconnect cleanly.
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, "events-1.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, "program_status.json"), JSON.stringify({ records: [] }));
    monitor.follow(SESSION, BLOCK);
    await until(() => monitor.status(BLOCK)?.open === true, "monitor ready");

    const since = Date.now();
    const blockedRecord = {
      id: "",
      state: "blocked",
      kind: "permission",
      msg: "Allow edit?",
      updated_at: new Date(since + 20).toISOString(),
      owner: { pid: 71 },
    };
    writeFileSync(join(dir, "program_status.json"), JSON.stringify({ records: [blockedRecord] }));

    const watch = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      { since, blockedHoldMs: 180, timeoutMs: 3_000 },
    );
    append(
      statusEvent("blocked", {
        kind: "permission",
        msg: "Allow edit?",
        updatedAt: since + 20,
        pid: 71,
      }),
    );
    // Wait for `blocked` to start its hold timer, then kill the `events-0` child mid-hold.
    await sleep(50);
    process.kill(pid(0), "SIGTERM");
    // Monitor reconnects via `events-1`, probes `program_status.json` (same blocked record), and
    // finishes the hold instead of dropping it.
    const res = await watch;
    expect(res.end).toMatchObject({
      reason: "status",
      state: "blocked",
      kind: "permission",
      msg: "Allow edit?",
    });
  });

  test("adapted/launch turn never ends early on quiet when OSC 7501 arrives after 2 s, and transcript end stops once OSC 7501 arrives", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, "program_status.json"), JSON.stringify({ records: [] }));
    writeFileSync(
      join(dir, "process.json"),
      JSON.stringify({
        child: { name: "claude", pid: 10 },
        foreground: { name: "claude", pid: 10 },
        last_exit: null,
      }),
    );
    monitor.follow(SESSION, BLOCK);
    await until(() => monitor.status(BLOCK)?.open === true, "launch monitor ready");

    // 1. No quiet end on launch/adapted panes: OSC 7501 arriving after > 2 s wins cleanly.
    const since = Date.now();
    let transcriptReady = false;
    let pollCalls = 0;
    const watch = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      {
        since,
        isLaunch: true,
        timeoutMs: 6_000,
        transcriptPollMs: 40,
        checkTranscriptEnd: () => {
          pollCalls += 1;
          return transcriptReady;
        },
      },
    );
    let settled = false;
    watch.then(() => (settled = true));

    // Wait past QUIET_MS (2 s) with no OSC 7501 and no terminal transcript yet -> must NOT end!
    await sleep(2_150);
    expect(settled).toBe(false);
    expect(pollCalls).toBeGreaterThan(0);

    // First OSC 7501 arrives after 2 s: disables transcript polling and OSC 7501 wins.
    append(statusEvent("working", { updatedAt: since + 2_200, pid: 10 }));
    await sleep(80);
    const pollsAfterOsc = pollCalls;
    // Even if transcript reports ready now, OSC 7501 has taken over so transcript cannot end it.
    transcriptReady = true;
    await sleep(120);
    expect(settled).toBe(false);
    expect(pollCalls).toBe(pollsAfterOsc);

    append(statusEvent("done", { msg: "osc-won", updatedAt: since + 2_500, pid: 10 }));
    expect((await watch).end).toMatchObject({ reason: "status", state: "done", msg: "osc-won" });

    // 2. When NO OSC 7501 arrives for the turn, transcript end resolves the turn once ready.
    const since2 = Date.now() + 3_000;
    let ready2 = false;
    const watch2 = watchTurn(
      monitor,
      { session: SESSION, block: BLOCK },
      {
        since: since2,
        isLaunch: true,
        timeoutMs: 3_000,
        transcriptPollMs: 40,
        checkTranscriptEnd: () => ready2,
      },
    );
    let settled2 = false;
    watch2.then(() => (settled2 = true));
    await sleep(100);
    expect(settled2).toBe(false);
    ready2 = true;
    expect((await watch2).end).toEqual({ reason: "transcript" });
  });
});

describe("session attach detection and empty oppi- session cleanup", () => {
  const BUSY_SAMPLE = JSON.parse(
    readFileSync(join(import.meta.dir, "testdata/session-inspect-busy.json"), "utf8"),
  ) as Record<string, unknown>;
  const EMPTY_SAMPLE = JSON.parse(
    readFileSync(join(import.meta.dir, "testdata/session-inspect-empty.json"), "utf8"),
  ) as Record<string, unknown>;

  test("isSessionEmpty matches real Rex 1.0.2 shapes (empty has no windows key) and rejects unknown shapes", () => {
    expect("windows" in EMPTY_SAMPLE).toBe(false);
    expect(isSessionEmpty(EMPTY_SAMPLE)).toBe(true);
    expect(isSessionEmpty(BUSY_SAMPLE)).toBe(false);
    expect(isSessionEmpty({ ...EMPTY_SAMPLE, windows: [] })).toBe(true);
    // Unknown / partial shapes must NEVER count as empty.
    expect(isSessionEmpty(null)).toBe(false);
    expect(isSessionEmpty(undefined)).toBe(false);
    expect(isSessionEmpty({})).toBe(false);
    expect(isSessionEmpty({ session_id: SESSION })).toBe(false);
    expect(isSessionEmpty({ clients: [] })).toBe(false);
    expect(isSessionEmpty({ session_id: "", clients: [] })).toBe(false);
    expect(isSessionEmpty({ session_id: SESSION, clients: [], windows: "not-an-array" })).toBe(
      false,
    );
  });

  test("isOwnerAttached counts only connected non-cli clients", () => {
    expect(isOwnerAttached(undefined)).toBe(false);
    expect(isOwnerAttached({ clients: [] })).toBe(false);
    expect(
      isOwnerAttached({
        clients: [
          { info: { kind: "cli" }, connection_state: "connected" },
          { info: { kind: "app" }, connection_state: "lost" },
        ],
      }),
    ).toBe(false);
    expect(
      isOwnerAttached({
        clients: [
          { info: { kind: "cli" }, connection_state: "connected" },
          { info: { kind: "app" }, connection_state: "connected" },
        ],
      }),
    ).toBe(true);
  });

  test("kills an empty plugin-made oppi- session (real no-windows shape) when its last block closes", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(
      join(dir, `session.${SESSION}.json`),
      JSON.stringify({ ...EMPTY_SAMPLE, session_id: SESSION, label: "oppi-lead" }),
    );
    monitor.trackSession(SESSION);
    monitor.follow(SESSION, BLOCK);
    await until(() => monitor.status(BLOCK)?.open === true, "block open");

    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    await emit([event("block_closed", { block_id: BLOCK })]);
    await until(
      () => existsSync(join(dir, "killed")) && readFileSync(join(dir, "killed"), "utf8").trim(),
      "empty oppi- session killed",
    );
    expect(readFileSync(join(dir, "killed"), "utf8")).toBe(`${SESSION}\n`);

    // A second close/prune on an already-gone session does nothing harmful.
    monitor.trackSession(SESSION);
    writeFileSync(join(dir, `gone.${OTHER}`), "");
    monitor.follow(SESSION, OTHER);
    await new Promise((r) => setTimeout(r, 80));
    expect(readFileSync(join(dir, "killed"), "utf8")).toBe(`${SESSION}\n`);
  });

  test("leaves a session alive if busy, non-oppi-, unknown shape, or while beginStart is held", async () => {
    // 1. oppi- session with the real busy sample shape survives.
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(
      join(dir, `session.${SESSION}.json`),
      JSON.stringify({ ...BUSY_SAMPLE, session_id: SESSION, label: "oppi-lead" }),
    );
    monitor.trackSession(SESSION);
    monitor.follow(SESSION, BLOCK);
    await until(() => monitor.status(BLOCK)?.open === true, "block open");
    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    await emit([event("block_closed", { block_id: BLOCK })]);
    await until(() => monitor.status(BLOCK)?.open === false, "block closed");
    await new Promise((r) => setTimeout(r, 120));
    expect(existsSync(join(dir, "killed"))).toBe(false);

    // 2. Empty session whose label does NOT start with `oppi-` survives.
    const userSession = "session:user-own-session";
    writeFileSync(join(dir, "events-1.ndjson"), `${RECORDED[0]!.replace(SESSION, userSession)}\n`);
    writeFileSync(join(dir, `inspect.${OTHER}.json`), JSON.stringify({ session_id: userSession }));
    writeFileSync(
      join(dir, `session.${userSession}.json`),
      JSON.stringify({ ...EMPTY_SAMPLE, session_id: userSession, label: "work" }),
    );
    monitor.trackSession(userSession);
    monitor.follow(userSession, OTHER);
    await until(() => monitor.status(OTHER)?.open === true, "other block open");
    writeFileSync(join(dir, `gone.${OTHER}`), "");
    appendFileSync(
      join(dir, "events-1.ndjson"),
      `${JSON.stringify({
        type: "session_event",
        payload: {
          session_id: userSession,
          event: { type: "block_closed", payload: { block_id: OTHER } },
        },
      })}\n`,
    );
    await until(() => monitor.status(OTHER)?.open === false, "other block closed");
    await new Promise((r) => setTimeout(r, 120));
    expect(existsSync(join(dir, "killed"))).toBe(false);

    // 3. P3 prune race: empty `oppi-` session is NOT killed while `beginStart` is in progress.
    const racingSession = "session:oppi-racing";
    const racingBlock = "block:racing-1";
    writeFileSync(
      join(dir, "events-2.ndjson"),
      `${RECORDED[0]!.replace(SESSION, racingSession)}\n`,
    );
    writeFileSync(
      join(dir, `inspect.${racingBlock}.json`),
      JSON.stringify({ session_id: racingSession }),
    );
    writeFileSync(
      join(dir, `session.${racingSession}.json`),
      JSON.stringify({ ...EMPTY_SAMPLE, session_id: racingSession, label: "oppi-race" }),
    );
    monitor.trackSession(racingSession);
    const release = monitor.beginStart(racingSession);
    try {
      monitor.follow(racingSession, racingBlock);
      await until(() => monitor.status(racingBlock)?.open === true, "racing block open");
      writeFileSync(join(dir, `gone.${racingBlock}`), "");
      appendFileSync(
        join(dir, "events-2.ndjson"),
        `${JSON.stringify({
          type: "session_event",
          payload: {
            session_id: racingSession,
            event: { type: "block_closed", payload: { block_id: racingBlock } },
          },
        })}\n`,
      );
      await until(() => monitor.status(racingBlock)?.open === false, "racing block closed");
      await new Promise((r) => setTimeout(r, 120));
      expect(existsSync(join(dir, "killed"))).toBe(false);
    } finally {
      release();
    }
  });

  test("a retired monitor still serving a subscriber never prunes an empty oppi- session", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(
      join(dir, `session.${SESSION}.json`),
      JSON.stringify({ ...EMPTY_SAMPLE, session_id: SESSION, label: "oppi-retired" }),
    );
    monitor.trackSession(SESSION);
    monitor.follow(SESSION, BLOCK);
    const unsubscribe = monitor.subscribe(() => undefined);
    try {
      await until(() => monitor.status(BLOCK)?.open === true, "block open");
      monitor.retire();

      writeFileSync(join(dir, `gone.${BLOCK}`), "");
      await emit([event("block_closed", { block_id: BLOCK })]);
      await until(() => monitor.status(BLOCK)?.open === false, "block closed");
      await new Promise((r) => setTimeout(r, 120));
      expect(existsSync(join(dir, "killed"))).toBe(false);
    } finally {
      unsubscribe();
    }
  });
});
