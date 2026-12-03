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
import { newOutput, sendTurn, type Capture, type Turn, type TurnOptions } from "./turn.ts";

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

  test("a pane whose Rex session is killed reads Ended, whatever its program last reported", async () => {
    writeFileSync(join(dir, "events-0.ndjson"), "");
    writeFileSync(
      join(dir, "program_status.json"),
      JSON.stringify({ records: [{ id: "", state: "done" }] }),
    );
    monitor.follow(SESSION, BLOCK);
    await emit([RECORDED[0]!]);
    await until(() => monitor.status(BLOCK)?.open, "the probe");
    expect(paneStatus(monitor.status(BLOCK))).toEqual({ text: "Done", tone: "success" });
    // `rex kill` closes the block with no child_exited first, as recorded from Rex.
    writeFileSync(join(dir, `gone.${BLOCK}`), "");
    await emit([event("block_closed", { block_id: BLOCK })]);
    await until(() => monitor.status(BLOCK)?.open === false, "the block to close");
    expect(paneStatus(monitor.status(BLOCK))).toEqual({ text: "Ended", tone: "secondary" });
    // A known exit code still shows.
    const exited: BlockStatus = { open: false, exitCode: 0, records: { "": { state: "done" } } };
    expect(paneStatus(exited)).toEqual({ text: "Ended · exit 0", tone: "success" });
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
    const { turn } = await send("idle");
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
