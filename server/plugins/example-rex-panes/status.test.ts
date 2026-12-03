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

import { panesSummary, paneStatus, type PaneState } from "./server.ts";
import { RexMonitor, type BlockStatus } from "./status.ts";

// A fake `rex` on PATH. `events` follows events-<n>.ndjson (the n-th start) as the test appends
// to it, or prints events-<n>.once and exits; with neither it fails, as Rex that is not running.
// `block inspect` / `block call process|program_status` answer from inspect.json, process.json
// and program_status.json (or <answer>.<block>.json for one block), or "not found" (exit 3) for a
// block with a gone.<block> file.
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
    expect(status.records[""]).toEqual({ state: "working" });
    expect(paneStatus(status)).toEqual({ text: "Working", tone: "accent" });

    status = (await emit([RECORDED[12]!]))!;
    expect(status.program).toBe("bash");
    status = (await emit([RECORDED[13]!]))!;
    expect(status.records[""]).toEqual({ state: "blocked", kind: "permission" });
    expect(paneStatus(status)).toEqual({ text: "Needs you · permission", tone: "warning" });

    // Rex drops a kind it does not know; the plugin shows the block as blocked with no kind.
    status = (await emit([RECORDED[14]!]))!;
    expect(paneStatus(status)).toEqual({ text: "Needs you", tone: "warning" });

    // A child record and its removal; the root record still speaks for the block.
    status = (await emit([RECORDED[15]!]))!;
    expect(status.records["build/test"]).toEqual({ state: "working" });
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
    expect(paneStatus(status)).toEqual({ text: "Needs you · permission", tone: "warning" });
  });

  test("a block Rex no longer has is closed, and its session followed no more", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), `${RECORDED[0]}\n`);
    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    monitor.follow(SESSION, BLOCK);
    await until(() => monitor.status(BLOCK)?.open === false, "the block to close");
    await until(() => existsSync(join(dir, "events-0.pid")) && !alive(pid(0)), "the child to stop");
    expect(paneStatus(monitor.status(BLOCK))).toEqual({ text: "Ended", tone: "secondary" });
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
