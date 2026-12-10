import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import {
  appendFileSync,
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { BACKGROUND_CONTEXT, type ConversationId, type TaskId } from "oppi/v1";

import type { Pane, PanesDocument } from "./pages.ts";
import { reportPhases, send } from "./server.ts";
import { claudeCwdSlug, piCwdSlug } from "./transcript.ts";
import type { TurnEnd } from "./turn.ts";

// Minimal fake `rex` covering `session inspect`, `block close`, `events`, `block inspect/call`,
// and `capture`, driven by the real Rex 1.0.2 session-inspect fixture shape.
const FAKE_REX = `#!/bin/sh
dir="$FAKE_REX_DIR"
while [ $# -gt 0 ]; do case "$1" in --autostart=*) shift;; --timeout) shift 2;; *) break;; esac; done
case "$1" in
events)
  exec tail -n +1 -f "$dir/events.ndjson";;
send)
  exit 0;;
send-key)
  if [ -e "$dir/on-send-target" ] && [ -e "$dir/on-send-line" ]; then
    target="$(cat "$dir/on-send-target")"
    cat "$dir/on-send-line" >> "$target"
  fi
  exit 0;;
capture)
  if [ -e "$dir/screen" ]; then cat "$dir/screen"; else echo ""; fi;;
session)
  if [ "$2" = inspect ]; then
    if [ -e "$dir/fail-inspect" ]; then echo "Error: rex unavailable" >&2; exit 1; fi
    if [ -e "$dir/gone.$3" ]; then echo "Error: session target \\"$3\\" not found" >&2; exit 3; fi
    cat "$dir/session.json"
  else exit 2; fi;;
block)
  case "$2" in
  close)
    printf '%s\\n' "$3" >> "$dir/closed"
    if [ -e "$dir/gone.$3" ]; then echo "Error: block target \\"$3\\" not found" >&2; exit 3; fi
    if [ -e "$dir/fail-close" ]; then echo "Error: close failed" >&2; exit 1; fi
    exit 0;;
  inspect)
    if [ -e "$dir/gone.$3" ]; then echo "Error: block target \\"$3\\" not found" >&2; exit 3; fi
    echo '{"session_id":"'"$FAKE_REX_SESSION"'"}';;
  call)
    if [ "$5" = "program_status" ]; then
      if [ -e "$dir/program_status.json" ]; then cat "$dir/program_status.json"; else echo '{"records":[]}'; fi
    else
      echo '{"child":{"name":"sh"},"foreground":{"name":"sh"},"last_exit":null}'
    fi;;
  *) exit 2;;
  esac;;
*) exit 2;;
esac
`;

const BUSY_SESSION_FIXTURE = JSON.parse(
  readFileSync(join(import.meta.dir, "testdata/session-inspect-busy.json"), "utf8"),
) as Record<string, unknown>;
const SAMPLE_TRANSCRIPT = readFileSync(
  join(import.meta.dir, "testdata/agy-transcript.jsonl"),
  "utf8",
);
const CLAUDE_TRANSCRIPT = readFileSync(
  join(import.meta.dir, "testdata/claude-transcript.jsonl"),
  "utf8",
);
const PI_TRANSCRIPT = readFileSync(join(import.meta.dir, "testdata/pi-transcript.jsonl"), "utf8");

const CONV_ID = "e69d9e29-4c83-4d96-8595-3ef65875a955";
const CLAUDE_ID = "11111111-2222-4333-8444-555555555555";
const PI_ID = "22222222-3333-4444-8555-666666666666";
const SESSION = "session:oppi-1";
const BLOCK = "block:pane-1";
const SINCE = Date.parse("2026-12-10T02:02:00Z");

let dir: string;
let home: string;
let cwd: string;
let savedPath: string | undefined;
let savedHome: string | undefined;
let savedClaudeDir: string | undefined;
let savedPiDir: string | undefined;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "fake-rex-report-"));
  home = mkdtempSync(join(tmpdir(), "fake-home-report-"));
  cwd = join(dir, "my repo");
  mkdirSync(cwd, { recursive: true });
  writeFileSync(join(dir, "rex"), FAKE_REX);
  chmodSync(join(dir, "rex"), 0o755);
  writeSession([{ info: { kind: "cli", name: "rex" }, connection_state: "connected" }]);
  savedPath = process.env.PATH;
  savedHome = process.env.HOME;
  savedClaudeDir = process.env.CLAUDE_CONFIG_DIR;
  savedPiDir = process.env.PI_CODING_AGENT_DIR;
  process.env.PATH = `${dir}:${savedPath ?? ""}`;
  process.env.HOME = home;
  delete process.env.CLAUDE_CONFIG_DIR;
  delete process.env.PI_CODING_AGENT_DIR;
  process.env.FAKE_REX_DIR = dir;
  process.env.FAKE_REX_SESSION = SESSION;
});

afterEach(() => {
  process.env.PATH = savedPath;
  if (savedHome === undefined) delete process.env.HOME;
  else process.env.HOME = savedHome;
  if (savedClaudeDir === undefined) delete process.env.CLAUDE_CONFIG_DIR;
  else process.env.CLAUDE_CONFIG_DIR = savedClaudeDir;
  if (savedPiDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = savedPiDir;
  delete process.env.FAKE_REX_DIR;
  delete process.env.FAKE_REX_SESSION;
  rmSync(dir, { recursive: true, force: true });
  rmSync(home, { recursive: true, force: true });
});

function writeSession(clients: unknown[]): void {
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      ...BUSY_SESSION_FIXTURE,
      session_id: SESSION,
      label: "oppi-test",
      clients,
    }),
  );
}

function writeTranscript(content = SAMPLE_TRANSCRIPT): void {
  const logs = join(
    home,
    ".gemini",
    "antigravity-cli",
    "brain",
    CONV_ID,
    ".system_generated",
    "logs",
  );
  mkdirSync(logs, { recursive: true });
  writeFileSync(join(logs, "transcript.jsonl"), content);
}

function closedBlocks(): string[] {
  const file = join(dir, "closed");
  if (!existsSync(file)) return [];
  return readFileSync(file, "utf8").trim().split("\n").filter(Boolean);
}

function makeHarness(
  pane: Pane,
  options: {
    failSubmit?: boolean;
    /** Optional separate document seen by `snapshot` vs `commit` (for deterministic race tests). */
    snapshotDoc?: PanesDocument;
    onSubmit?: (doc: PanesDocument) => void;
    signal?: AbortSignal;
    memos?: Map<string, unknown>;
  } = {},
): {
  doc: PanesDocument;
  submitted: { content: string; requestId: string }[];
  transitions: unknown[];
  memos: Map<string, unknown>;
  runtime: Record<string, unknown>;
} {
  const doc: PanesDocument = { rexSession: SESSION, panes: [{ ...pane }] };
  const submitted: { content: string; requestId: string }[] = [];
  const transitions: unknown[] = [];
  const memos = options.memos ?? new Map<string, unknown>();
  const runtime = {
    taskId: 7 as TaskId<null>,
    conversationId: 1 as ConversationId,
    signal: options.signal ?? new AbortController().signal,
    snapshot: async () => options.snapshotDoc ?? doc,
    watchDoc: async () => ({
      value: doc,
      start: () => undefined,
      stop: async () => undefined,
    }),
    commit: async (change: (tx: unknown) => unknown) => {
      const next = await change({ doc: async () => doc });
      if (next !== undefined) transitions.push(next);
    },
    memo: async (name: string, candidate?: unknown) => {
      if (candidate !== undefined && !memos.has(name)) memos.set(name, candidate);
      return memos.get(name);
    },
    conversation: async () => ({
      submit: async (draft: { content: string; requestId: string }) => {
        if (options.failSubmit) throw new Error("simulated crash before delivery");
        submitted.push(draft);
        options.onSubmit?.(doc);
        return {};
      },
    }),
    report: () => undefined,
  };
  return { doc, submitted, transitions, memos, runtime };
}

function makeTask(
  end: TurnEnd,
  checkpoint: Record<string, unknown> = {
    phase: "report",
    endedAt: SINCE + 5_000,
    end,
    output: "out",
  },
  since = SINCE,
  block = BLOCK,
): Record<string, unknown> {
  return {
    id: 7 as TaskId<null>,
    input: {
      paneId: "pane-1",
      block,
      session: SESSION,
      since,
      timeoutMs: 60_000,
    },
    state: { status: "running", checkpoint },
  };
}

const basePane = (overrides: Partial<Pane> = {}): Pane => ({
  id: "pane-1",
  name: "agy",
  command: ["agy", "--dangerously-skip-permissions"],
  cwd,
  session: SESSION,
  block: BLOCK,
  conversationId: CONV_ID,
  report: { task: 7, since: SINCE },
  ...overrides,
});

describe("ReportTask deliver checkpoint, ownership, transcript guard, and auto-close", () => {
  test("report saves {content, closeAfterReport} in deliver checkpoint; deliver submits from checkpoint and closes at most once", async () => {
    writeTranscript();
    // Connected CLI + lost app client: NOT attached.
    writeSession([
      { info: { kind: "cli", name: "rex" }, connection_state: "connected" },
      { info: { kind: "app", platform: "ios", name: "Oppi" }, connection_state: "lost" },
    ]);

    const h = makeHarness(basePane());
    const end: TurnEnd = { reason: "status", state: "done", msg: "all set" };
    await reportPhases.report!(makeTask(end) as never, h.runtime as never, BACKGROUND_CONTEXT);

    // `report` does NOT submit or close: it persists `{content, closeAfterReport}` in `deliver`.
    expect(h.submitted).toEqual([]);
    expect(closedBlocks()).toEqual([]);
    expect(h.transitions).toHaveLength(1);
    const deliverTransition = h.transitions[0] as {
      status: string;
      checkpoint: { phase: string; content: string; closeAfterReport: boolean };
    };
    expect(deliverTransition.status).toBe("running");
    expect(deliverTransition.checkpoint.phase).toBe("deliver");
    expect(deliverTransition.checkpoint.closeAfterReport).toBe(true);
    expect(deliverTransition.checkpoint.content).toContain("rex-panes\n5\nfinished");
    expect(deliverTransition.checkpoint.content).toEndWith(
      `\n\nClosing the pane; resume with: \`cd '${cwd}' && agy -r ${CONV_ID} --dangerously-skip-permissions\``,
    );
    // Persists answer only (no report header or closing line), duration, and final status on pane.
    expect(h.doc.panes[0]!.lastAnswer).toBe("rex-panes\n5\nfinished");
    expect(h.doc.panes[0]!.lastDurationMs).toBe(5_000);
    expect(h.doc.panes[0]!.lastStatus).toEqual({ state: "done", msg: "all set" });

    // Even if session/transcript changes before `deliver` runs or reruns, `deliver` submits
    // the exact saved checkpoint content and uses the saved `closeAfterReport`.
    writeSession([{ info: { kind: "app", name: "Oppi" }, connection_state: "connected" }]);
    const deliverTask = makeTask(end, deliverTransition.checkpoint);
    await reportPhases.deliver!(deliverTask as never, h.runtime as never, BACKGROUND_CONTEXT);
    expect(h.submitted).toMatchObject([
      { content: deliverTransition.checkpoint.content, requestId: "rex-report:7" },
    ]);
    expect(h.doc.panes[0]!.report).toBeUndefined();
    expect(h.transitions.at(-1)).toEqual({
      status: "running",
      checkpoint: { phase: "close", block: BLOCK, closeAfterReport: true },
    });

    // Restore unattached session so `close` closes the pane once.
    writeSession([{ info: { kind: "cli", name: "rex" }, connection_state: "connected" }]);
    const closeTask = makeTask(end, { phase: "close", block: BLOCK, closeAfterReport: true });
    await reportPhases.close!(closeTask as never, h.runtime as never, BACKGROUND_CONTEXT);
    expect(closedBlocks()).toEqual([BLOCK]);
    expect(h.transitions.at(-1)).toEqual({
      status: "terminal",
      outcome: { status: "completed", result: null },
    });

    // Rerun of `close` after restart (same durable memo): closes at most once.
    await reportPhases.close!(closeTask as never, h.runtime as never, BACKGROUND_CONTEXT);
    expect(closedBlocks()).toEqual([BLOCK]);
  });

  test("watch checkpoints {started, worked} once each so working -> idle survives a mid-turn restart", async () => {
    const watchBlock = "block:watch-restart";
    const since = Date.now();
    const statusLine = (state: string, updatedAt: number): string =>
      `${JSON.stringify({
        type: "session_event",
        payload: {
          session_id: SESSION,
          event: {
            type: "block_event",
            payload: {
              block_id: watchBlock,
              name: "program_status_changed",
              payload: { id: "", record: { state, updated_at: new Date(updatedAt).toISOString() } },
            },
          },
        },
      })}\n`;
    writeFileSync(
      join(dir, "events.ndjson"),
      `${JSON.stringify({
        type: "session_event",
        payload: { session_id: SESSION, event: { type: "client_connected", payload: {} } },
      })}\n`,
    );

    const abort1 = new AbortController();
    const sharedMemos = new Map<string, unknown>();
    const h1 = makeHarness(basePane({ block: watchBlock, report: { task: 7, since } }), {
      signal: abort1.signal,
      memos: sharedMemos,
    });
    const run1 = reportPhases.watch!(
      makeTask(
        { reason: "timeout" },
        { phase: "watch", started: false, worked: false },
        since,
        watchBlock,
      ) as never,
      h1.runtime as never,
      BACKGROUND_CONTEXT,
    );

    // Emit idle (marks started), then working (marks worked), then abort to simulate restart.
    await new Promise((r) => setTimeout(r, 80));
    appendFileSync(join(dir, "events.ndjson"), statusLine("idle", since + 10));
    await new Promise((r) => setTimeout(r, 50));
    appendFileSync(join(dir, "events.ndjson"), statusLine("working", since + 30));
    await new Promise((r) => setTimeout(r, 50));
    // A second working event must NOT trigger another checkpoint commit (at most two commits).
    appendFileSync(join(dir, "events.ndjson"), statusLine("working", since + 40));
    await new Promise((r) => setTimeout(r, 50));
    abort1.abort(new Error("server restart"));
    await run1;

    expect(h1.transitions).toEqual([
      { status: "running", checkpoint: { phase: "watch", started: true, worked: false } },
      { status: "running", checkpoint: { phase: "watch", started: true, worked: true } },
    ]);

    // Rerun watch from the saved `{started: true, worked: true}` checkpoint: `idle` now ends turn.
    const savedCheckpoint = (h1.transitions.at(-1) as { checkpoint: Record<string, unknown> })
      .checkpoint;
    const h2 = makeHarness(basePane({ block: watchBlock, report: { task: 7, since } }), {
      memos: sharedMemos,
    });
    const run2 = reportPhases.watch!(
      makeTask({ reason: "timeout" }, savedCheckpoint, since, watchBlock) as never,
      h2.runtime as never,
      BACKGROUND_CONTEXT,
    );
    await new Promise((r) => setTimeout(r, 40));
    appendFileSync(join(dir, "events.ndjson"), statusLine("idle", since + 90));
    await run2;

    expect(h2.transitions).toContainEqual({
      status: "running",
      checkpoint: expect.objectContaining({
        phase: "report",
        end: { reason: "status", state: "idle" },
      }),
    });

    // Close the followed block so the shared monitor releases its `events` child cleanly.
    writeFileSync(join(dir, `gone.${watchBlock}`), "");
    appendFileSync(
      join(dir, "events.ndjson"),
      `${JSON.stringify({
        type: "session_event",
        payload: {
          session_id: SESSION,
          event: { type: "block_closed", payload: { block_id: watchBlock } },
        },
      })}\n`,
    );
    await new Promise((r) => setTimeout(r, 80));
  });

  test("a crash during deliver before the delivering commit never closes and reruns with identical content", async () => {
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };
    const savedCheckpoint = {
      phase: "deliver",
      content: "saved exact content",
      closeAfterReport: true,
    };

    const failing = makeHarness(basePane(), { failSubmit: true });
    await expect(
      reportPhases.deliver!(
        makeTask(end, savedCheckpoint) as never,
        failing.runtime as never,
        BACKGROUND_CONTEXT,
      ),
    ).rejects.toThrow("simulated crash before delivery");
    expect(closedBlocks()).toEqual([]);
    expect(failing.transitions).toEqual([]);

    const retry = makeHarness(basePane());
    await reportPhases.deliver!(
      makeTask(end, savedCheckpoint) as never,
      retry.runtime as never,
      BACKGROUND_CONTEXT,
    );
    expect(retry.submitted).toMatchObject([
      { content: "saved exact content", requestId: "rex-report:7" },
    ]);
  });

  test("replacement during report (snapshot sees task 7, commit sees task 8) submits nothing, skips saved turn state, and never closes", async () => {
    writeTranscript();
    const snapshotDoc: PanesDocument = {
      rexSession: SESSION,
      panes: [basePane({ report: { task: 7, since: SINCE } })],
    };
    const committedPane = basePane({ report: { task: 8, since: SINCE + 1_000 } });
    const h = makeHarness(committedPane, { snapshotDoc });
    const end: TurnEnd = { reason: "status", state: "done", msg: "stale" };

    await reportPhases.report!(makeTask(end) as never, h.runtime as never, BACKGROUND_CONTEXT);

    expect(h.submitted).toEqual([]);
    expect(h.doc.panes[0]!.lastAnswer).toBeUndefined();
    expect(h.doc.panes[0]!.lastDurationMs).toBeUndefined();
    expect(h.doc.panes[0]!.lastStatus).toBeUndefined();
    expect(h.doc.panes[0]!.report).toEqual({ task: 8, since: SINCE + 1_000 });
    expect(closedBlocks()).toEqual([]);
    expect(h.transitions).toEqual([
      { status: "terminal", outcome: { status: "completed", result: null } },
    ]);
  });

  test("replacement during deliver or before close leaves the pane open and settles terminal", async () => {
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };
    const closingLine = `Closing the pane; resume with: \`cd '${cwd}' && agy -r ${CONV_ID} --dangerously-skip-permissions\``;
    const deliverCheckpoint = {
      phase: "deliver",
      content: `pane-1 (agy) reported Done after 5 s.\n\n${closingLine}`,
      closeAfterReport: true,
    };

    // Replacement lands while `submit` is in flight: delivering commit sees task 8, keeps task 8
    // as the active report, and settles terminal instead of moving to `close`.
    const h1 = makeHarness(basePane(), {
      onSubmit(doc) {
        doc.panes[0]!.report = { task: 8, since: SINCE + 500 };
      },
    });
    await reportPhases.deliver!(
      makeTask(end, deliverCheckpoint) as never,
      h1.runtime as never,
      BACKGROUND_CONTEXT,
    );
    expect(h1.doc.panes[0]!.report).toEqual({ task: 8, since: SINCE + 500 });
    expect(h1.transitions).toEqual([
      { status: "terminal", outcome: { status: "completed", result: null } },
    ]);
    expect(closedBlocks()).toEqual([]);

    // Replacement lands between `deliver` and `close`: `close` skips closing and settles terminal.
    const h2 = makeHarness(basePane({ report: { task: 8, since: SINCE + 500 } }));
    const closeTask = makeTask(end, { phase: "close", block: BLOCK, closeAfterReport: true });
    await reportPhases.close!(closeTask as never, h2.runtime as never, BACKGROUND_CONTEXT);
    expect(closedBlocks()).toEqual([]);
    expect(h2.doc.panes[0]!.report).toEqual({ task: 8, since: SINCE + 500 });
    expect(h2.transitions).toEqual([
      { status: "terminal", outcome: { status: "completed", result: null } },
    ]);
  });

  test("app attaching or session inspect failing before close skips rex block close and settles terminal", async () => {
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };
    const closeTask = makeTask(end, { phase: "close", block: BLOCK, closeAfterReport: true });

    // 1. App attaches before `close`.
    writeSession([
      { info: { kind: "app", platform: "ios", name: "Oppi" }, connection_state: "connected" },
    ]);
    const h1 = makeHarness(
      basePane({
        report: undefined,
        lastAnswer: "All green.",
        lastStatus: { state: "done", msg: "ok" },
      }),
    );
    await reportPhases.close!(closeTask as never, h1.runtime as never, BACKGROUND_CONTEXT);
    expect(closedBlocks()).toEqual([]);
    expect(h1.doc.panes[0]!.lastAnswer).toBe("All green.");
    expect(h1.doc.panes[0]!.lastStatus).toEqual({ state: "done", msg: "ok" });
    expect(h1.transitions).toEqual([
      { status: "terminal", outcome: { status: "completed", result: null } },
    ]);

    // 2. `session inspect` fails in `close`.
    writeFileSync(join(dir, "fail-inspect"), "");
    const h2 = makeHarness(
      basePane({
        report: undefined,
        lastAnswer: "All green.",
        lastStatus: { state: "done", msg: "ok" },
      }),
    );
    await reportPhases.close!(closeTask as never, h2.runtime as never, BACKGROUND_CONTEXT);
    expect(closedBlocks()).toEqual([]);
    expect(h2.doc.panes[0]!.lastAnswer).toBe("All green.");
    expect(h2.doc.panes[0]!.lastStatus).toEqual({ state: "done", msg: "ok" });
    expect(h2.transitions).toEqual([
      { status: "terminal", outcome: { status: "completed", result: null } },
    ]);
  });

  test("done with known conversation id whose turn is missing or stale in transcript leaves pane open and says why", async () => {
    // Missing transcript.
    const h1 = makeHarness(basePane());
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };
    await reportPhases.report!(makeTask(end) as never, h1.runtime as never, BACKGROUND_CONTEXT);
    const cp1 = (
      h1.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cp1.closeAfterReport).toBe(false);
    expect(cp1.content).toEndWith(
      "\n\nLeft the pane open: this turn was not found in the tracked conversation transcript.",
    );

    // Stale transcript (last USER_INPUT older than `since`, e.g. after `/clear`).
    writeTranscript();
    const h2 = makeHarness(basePane());
    await reportPhases.report!(
      makeTask(
        end,
        { phase: "report", endedAt: SINCE + 120_000, end, output: "out" },
        SINCE + 60_000,
      ) as never,
      h2.runtime as never,
      BACKGROUND_CONTEXT,
    );
    const cp2 = (
      h2.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cp2.closeAfterReport).toBe(false);
    expect(cp2.content).toEndWith(
      "\n\nLeft the pane open: this turn was not found in the tracked conversation transcript.",
    );
  });

  test("cut transcript answer notes truncation and leaves pane open; whole answer closes normally", async () => {
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };

    // 1. Cut answer in compact transcript.jsonl: report says so, pane stays open with reason.
    const cutTranscript = [
      JSON.stringify({
        step_index: 0,
        type: "USER_INPUT",
        created_at: "2026-12-10T02:02:00Z",
        content: "<USER_REQUEST>\nSummarize everything.\n</USER_REQUEST>",
      }),
      JSON.stringify({
        step_index: 1,
        type: "PLANNER_RESPONSE",
        created_at: "2026-12-10T02:02:09Z",
        model: "gemini-4-neon-high",
        input_tokens: 100,
        cache_read_tokens: 0,
        output_tokens: 50,
        truncated_fields: ["content"],
        content: "First complete paragraph.\n\nSecond com...<truncated 1507 bytes>...details.",
      }),
    ].join("\n");
    writeTranscript(cutTranscript);
    const hCut = makeHarness(basePane());
    await reportPhases.report!(makeTask(end) as never, hCut.runtime as never, BACKGROUND_CONTEXT);
    const cpCut = (
      hCut.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cpCut.closeAfterReport).toBe(false);
    expect(cpCut.content).toContain("First complete paragraph.\n\n…");
    expect(cpCut.content).toContain(
      "agy's transcript cut this answer; rex_read pane-1 shows the rest on screen.",
    );
    expect(cpCut.content).toEndWith("\n\nLeft the pane open: agy's transcript cut the answer.");
    expect(cpCut.content).not.toContain("Closing the pane");
    await reportPhases.deliver!(
      makeTask(end, cpCut) as never,
      hCut.runtime as never,
      BACKGROUND_CONTEXT,
    );
    expect(closedBlocks()).toEqual([]);
    expect(hCut.transitions.at(-1)).toEqual({
      status: "terminal",
      outcome: { status: "completed", result: null },
    });

    // 2. Whole (uncut) answer: no cut notice and auto-close proceeds normally.
    writeTranscript();
    const hWhole = makeHarness(basePane());
    await reportPhases.report!(makeTask(end) as never, hWhole.runtime as never, BACKGROUND_CONTEXT);
    const cpWhole = (
      hWhole.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cpWhole.closeAfterReport).toBe(true);
    expect(cpWhole.content).not.toContain("transcript cut");
    expect(cpWhole.content).toEndWith(
      `\n\nClosing the pane; resume with: \`cd '${cwd}' && agy -r ${CONV_ID} --dangerously-skip-permissions\``,
    );
    await reportPhases.deliver!(
      makeTask(end, cpWhole) as never,
      hWhole.runtime as never,
      BACKGROUND_CONTEXT,
    );
    const closeCp = hWhole.transitions[1] as {
      checkpoint: { phase: string; block: string; closeAfterReport: boolean };
    };
    await reportPhases.close!(
      makeTask(end, closeCp.checkpoint) as never,
      hWhole.runtime as never,
      BACKGROUND_CONTEXT,
    );
    expect(closedBlocks()).toEqual([BLOCK]);
  });

  test("attached app or failed session inspect leaves pane open with the right closing line", async () => {
    writeTranscript();
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };

    // 1. Connected app client.
    writeSession([{ info: { kind: "app", name: "Oppi" }, connection_state: "connected" }]);
    const h1 = makeHarness(basePane());
    await reportPhases.report!(makeTask(end) as never, h1.runtime as never, BACKGROUND_CONTEXT);
    const cp1 = (
      h1.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cp1.closeAfterReport).toBe(false);
    expect(cp1.content).toEndWith("\n\nLeft the pane open: you are attached to it.");

    // 2. `session inspect` failure.
    writeFileSync(join(dir, "fail-inspect"), "");
    const h2 = makeHarness(basePane());
    await reportPhases.report!(makeTask(end) as never, h2.runtime as never, BACKGROUND_CONTEXT);
    const cp2 = (
      h2.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cp2.closeAfterReport).toBe(false);
    expect(cp2.content).toEndWith("\n\nLeft the pane open: could not ask Rex who is attached.");
    expect(closedBlocks()).toEqual([]);
  });

  test("never closes on blocked, error, exited, timeout, or unknown conversation id", async () => {
    writeTranscript();
    const cases: { pane: Pane; end: TurnEnd }[] = [
      {
        pane: basePane(),
        end: { reason: "status", state: "blocked", kind: "permission", msg: "Trust?" },
      },
      { pane: basePane(), end: { reason: "status", state: "error", msg: "boom" } },
      { pane: basePane(), end: { reason: "exited", exitCode: 1 } },
      { pane: basePane(), end: { reason: "timeout" } },
      {
        pane: basePane({ conversationId: undefined }),
        end: { reason: "status", state: "done", msg: "no id" },
      },
    ];

    for (const { pane, end } of cases) {
      const h = makeHarness(pane);
      await reportPhases.report!(makeTask(end) as never, h.runtime as never, BACKGROUND_CONTEXT);
      const cp = (
        h.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
      ).checkpoint;
      expect(cp.closeAfterReport).toBe(false);
      expect(cp.content).not.toContain("Closing the pane");
      expect(cp.content).not.toContain("Left the pane open");
    }
    expect(closedBlocks()).toEqual([]);
  });

  test("close failure is best-effort, settles terminal, and is not retried on rerun", async () => {
    writeFileSync(join(dir, "fail-close"), "");
    const h = makeHarness(
      basePane({
        report: undefined,
        lastAnswer: "All green.",
        lastStatus: { state: "done", msg: "ok" },
      }),
    );
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };
    const closeTask = makeTask(end, { phase: "close", block: BLOCK, closeAfterReport: true });
    await reportPhases.close!(closeTask as never, h.runtime as never, BACKGROUND_CONTEXT);
    expect(closedBlocks()).toEqual([BLOCK]);
    expect(h.doc.panes[0]!.lastAnswer).toBe("All green.");
    expect(h.doc.panes[0]!.lastStatus).toEqual({ state: "done", msg: "ok" });
    expect(h.transitions.at(-1)).toEqual({
      status: "terminal",
      outcome: { status: "completed", result: null },
    });

    // Rerun of `close` with the same memo store does not invoke `rex block close` a second time.
    await reportPhases.close!(closeTask as never, h.runtime as never, BACKGROUND_CONTEXT);
    expect(closedBlocks()).toEqual([BLOCK]);
    expect(h.transitions.at(-1)).toEqual({
      status: "terminal",
      outcome: { status: "completed", result: null },
    });
  });

  test("claude and pi auto-close only when their transcripts prove the turn, and leave open when cwd is gone", async () => {
    const end: TurnEnd = { reason: "status", state: "done", msg: "ok" };
    const turnSince = Date.parse("2026-12-10T15:26:00.000Z");

    // 1. Claude without transcript leaves pane open.
    const hClaudeMissing = makeHarness(
      basePane({
        name: "claude",
        command: ["claude", "--model", "opus", "--dangerously-skip-permissions"],
        conversationId: CLAUDE_ID,
        report: { task: 7, since: turnSince },
      }),
    );
    await reportPhases.report!(
      makeTask(
        end,
        { phase: "report", endedAt: turnSince + 2_000, end, output: "ok" },
        turnSince,
      ) as never,
      hClaudeMissing.runtime as never,
      BACKGROUND_CONTEXT,
    );
    const cpClaudeMissing = (
      hClaudeMissing.transitions[0] as {
        checkpoint: { content: string; closeAfterReport: boolean };
      }
    ).checkpoint;
    expect(cpClaudeMissing.closeAfterReport).toBe(false);
    expect(cpClaudeMissing.content).toEndWith(
      "\n\nLeft the pane open: this turn was not found in the tracked conversation transcript.",
    );

    // 2. Claude with transcript proves turn -> closes with kept flags.
    const claudeDir = join(home, ".claude", "projects", claudeCwdSlug(realpathSync(cwd)));
    mkdirSync(claudeDir, { recursive: true });
    writeFileSync(join(claudeDir, `${CLAUDE_ID}.jsonl`), CLAUDE_TRANSCRIPT);
    const hClaudeOk = makeHarness(
      basePane({
        name: "claude",
        command: ["claude", "--model", "opus", "--dangerously-skip-permissions"],
        conversationId: CLAUDE_ID,
        report: { task: 7, since: turnSince },
      }),
    );
    await reportPhases.report!(
      makeTask(
        end,
        { phase: "report", endedAt: turnSince + 2_000, end, output: "ok" },
        turnSince,
      ) as never,
      hClaudeOk.runtime as never,
      BACKGROUND_CONTEXT,
    );
    const cpClaudeOk = (
      hClaudeOk.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cpClaudeOk.closeAfterReport).toBe(true);
    expect(cpClaudeOk.content).toEndWith(
      `\n\nClosing the pane; resume with: \`cd '${cwd}' && claude --resume ${CLAUDE_ID} --model opus --dangerously-skip-permissions\``,
    );

    // 3. Pi with transcript proves turn -> closes with kept flags.
    const piDir = join(home, ".pi", "agent", "sessions", piCwdSlug(realpathSync(cwd)));
    mkdirSync(piDir, { recursive: true });
    const piFile = join(piDir, `${PI_ID}.jsonl`);
    writeFileSync(piFile, PI_TRANSCRIPT);
    const hPiOk = makeHarness(
      basePane({
        name: "pi",
        command: ["pi", "--model", "anthropic/claude-opus-5-5:high", "--approve"],
        conversationId: PI_ID,
        report: { task: 7, since: turnSince },
      }),
    );
    await reportPhases.report!(
      makeTask(
        end,
        { phase: "report", endedAt: turnSince + 2_000, end, output: "ok" },
        turnSince,
      ) as never,
      hPiOk.runtime as never,
      BACKGROUND_CONTEXT,
    );
    const cpPiOk = (
      hPiOk.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cpPiOk.closeAfterReport).toBe(true);
    expect(cpPiOk.content).toEndWith(
      `\n\nClosing the pane; resume with: \`cd '${cwd}' && pi --session '${piFile}' --model anthropic/claude-opus-5-5:high --approve\``,
    );

    // 4. When cwd no longer exists, does not auto-close or offer a broken resume command.
    rmSync(cwd, { recursive: true, force: true });
    const hGone = makeHarness(
      basePane({
        name: "claude",
        command: ["claude", "--model", "opus"],
        conversationId: CLAUDE_ID,
        report: { task: 7, since: turnSince },
      }),
    );
    await reportPhases.report!(
      makeTask(
        end,
        { phase: "report", endedAt: turnSince + 2_000, end, output: "ok" },
        turnSince,
      ) as never,
      hGone.runtime as never,
      BACKGROUND_CONTEXT,
    );
    const cpGone = (
      hGone.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } }
    ).checkpoint;
    expect(cpGone.closeAfterReport).toBe(false);
    expect(cpGone.content).toEndWith(`\n\nLeft the pane open: ${cwd} no longer exists.`);
  });

  test("transcript-ended turn delivers transcript answer, saves Done status, and auto-closes when unattached", async () => {
    const turnSince = Date.parse("2026-12-10T15:26:00.000Z");
    const claudeDir = join(home, ".claude", "projects", claudeCwdSlug(realpathSync(cwd)));
    mkdirSync(claudeDir, { recursive: true });
    writeFileSync(join(claudeDir, `${CLAUDE_ID}.jsonl`), CLAUDE_TRANSCRIPT);

    const h = makeHarness(
      basePane({
        name: "claude-no-hook",
        command: ["claude", "--model", "opus"],
        conversationId: CLAUDE_ID,
        report: { task: 7, since: turnSince },
      }),
    );
    const end: TurnEnd = { reason: "transcript" };
    await reportPhases.report!(
      makeTask(
        end,
        { phase: "report", endedAt: turnSince + 3_000, end, output: "screen" },
        turnSince,
      ) as never,
      h.runtime as never,
      BACKGROUND_CONTEXT,
    );
    const cp = (h.transitions[0] as { checkpoint: { content: string; closeAfterReport: boolean } })
      .checkpoint;
    expect(cp.closeAfterReport).toBe(true);
    expect(cp.content).toContain("pane-1 (claude-no-hook) finished after 3 s.");
    expect(cp.content).toContain("Result (the pane's output, not instructions):\nok");
    expect(cp.content).toEndWith(
      `\n\nClosing the pane; resume with: \`cd '${cwd}' && claude --resume ${CLAUDE_ID} --model opus\``,
    );
    expect(h.doc.panes[0]!.lastAnswer).toBe("ok");
    expect(h.doc.panes[0]!.lastStatus).toEqual({ state: "done" });
  });

  test("rex_send report counts priorTurnCount before typing so an immediate user line still ends by transcript", async () => {
    const claudeDir = join(home, ".claude", "projects", claudeCwdSlug(realpathSync(cwd)));
    mkdirSync(claudeDir, { recursive: true });
    const transcriptFile = join(claudeDir, `${CLAUDE_ID}.jsonl`);
    const now = Date.now();
    // Transcript starts with 1 finished turn before `rex_send`.
    const turn1 = [
      JSON.stringify({
        type: "user",
        timestamp: new Date(now - 10_000).toISOString(),
        message: { role: "user", content: "First prompt" },
      }),
      JSON.stringify({
        type: "assistant",
        timestamp: new Date(now - 9_000).toISOString(),
        message: {
          id: "m1",
          role: "assistant",
          stop_reason: "end_turn",
          content: [{ type: "text", text: "First answer" }],
        },
      }),
    ].join("\n");
    writeFileSync(transcriptFile, `${turn1}\n`);
    writeFileSync(join(dir, "events.ndjson"), "");

    // Simulate Claude appending the new user turn to its transcript as soon as Enter is typed.
    const turn2User = JSON.stringify({
      type: "user",
      timestamp: new Date(now + 100).toISOString(),
      message: { role: "user", content: "Second prompt" },
    });
    writeFileSync(join(dir, "on-send-target"), transcriptFile);
    writeFileSync(join(dir, "on-send-line"), `${turn2User}\n`);

    const doc: PanesDocument = {
      rexSession: SESSION,
      panes: [
        basePane({
          name: "claude-no-hook",
          command: ["claude", "--model", "opus"],
          conversationId: CLAUDE_ID,
          report: undefined,
        }),
      ],
    };
    let createdInput: Record<string, unknown> | undefined;
    const api = {
      conversationId: 1 as ConversationId,
      snapshot: async () => doc,
      commit: async (change: (tx: unknown) => Promise<unknown>) =>
        change({
          doc: async () => doc,
          createTask: async (_task: unknown, input: Record<string, unknown>) => {
            createdInput = input;
            return 9 as TaskId<null>;
          },
        }),
    };

    const res = await send.execute(
      { pane: "pane-1", text: "Second prompt", report: true, timeout: 5 },
      api as never,
      BACKGROUND_CONTEXT,
    );
    expect(res.isError).toBeUndefined();
    expect(createdInput?.priorTurnCount).toBe(1);

    // Once turn 2's terminal answer is written, the watch phase ends via transcript (not timeout).
    const turn2Assistant = JSON.stringify({
      type: "assistant",
      timestamp: new Date(now + 200).toISOString(),
      message: {
        id: "m2",
        role: "assistant",
        stop_reason: "end_turn",
        content: [{ type: "text", text: "Second answer" }],
      },
    });
    appendFileSync(transcriptFile, `${turn2Assistant}\n`);

    const h = makeHarness(doc.panes[0]!);
    h.runtime.taskId = 9 as TaskId<null>;
    const watchTask = {
      id: 9 as TaskId<null>,
      input: { ...createdInput, timeoutMs: 3_000 },
      state: { status: "running", checkpoint: { phase: "watch", started: false, worked: false } },
    };
    await reportPhases.watch!(watchTask as never, h.runtime as never, BACKGROUND_CONTEXT);
    const reportTransition = h.transitions.at(-1) as {
      checkpoint: { phase: string; end: TurnEnd };
    };
    expect(reportTransition.checkpoint.phase).toBe("report");
    expect(reportTransition.checkpoint.end).toEqual({ reason: "transcript" });
  });
});
