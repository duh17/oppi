import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

import { BACKGROUND_CONTEXT, type ViewAt, type ViewConversation } from "oppi/v1";

import { capMarkdownBlocks, markdownPreview } from "./pages.ts";
import {
  ENDED_KEPT,
  ENDED_KEPT_MS,
  paneRow,
  panesPage,
  paneStatus,
  send,
  start,
  tidy,
  turnsPage,
  type PaneState,
  type PanesState,
} from "./server.ts";
import type { BlockStatus } from "./status.ts";
import { parseTranscript } from "./transcript.ts";
import { panesView } from "./view.ts";

// A fake `rex` on PATH: `block close <block>` appends the block to `closed`, answers "not found"
// (exit 3) for a block with a gone.<block> file, and fails for one with a broken.<block> file;
// `run` opens block:new.
const FAKE_REX = `#!/bin/sh
dir="$FAKE_REX_DIR"
while [ $# -gt 0 ]; do case "$1" in --autostart=*) shift;; --timeout) shift 2;; *) break;; esac; done
if [ "$1" = "run" ]; then printf '%s\\n' "$@" > "$dir/last-run-args"; echo '{"block_ids":["block:new"]}'; exit 0; fi
if [ "$1" = "events" ]; then
  echo '{"type":"session_event","payload":{"session_id":"session:s1","event":{"type":"client_connected","payload":{}}}}'
  exec sleep 5
fi
if [ "$1" = "block" ] && [ "$2" = "inspect" ]; then echo '{"session_id":"session:s1"}'; exit 0; fi
if [ "$1" = "block" ] && [ "$2" = "call" ]; then
  if [ "$5" = "program_status" ]; then echo '{"records":[]}'; else echo '{"child":{"name":"sh"},"foreground":{"name":"sh"},"last_exit":null}'; fi
  exit 0
fi
if [ "$1" = "capture" ]; then echo "$ "; exit 0; fi
if [ "$1" = "send" ] || [ "$1" = "send-key" ]; then
  if [ -e "$dir/gone.$3" ]; then echo "Error: block target \\"$3\\" not found" >&2; exit 3; fi
  exit 0
fi
if [ "$1 $2" = "block close" ]; then
  if [ -e "$dir/gone.$3" ]; then echo "Error: block target \\"$3\\" not found" >&2; exit 3; fi
  if [ -e "$dir/broken.$3" ]; then echo "Error: the server is busy" >&2; exit 1; fi
  echo "$3" >> "$dir/closed"; exit 0
fi
exit 2
`;

const OPEN: BlockStatus = { open: true, running: true, records: {} };
const ENDED: BlockStatus = { open: false, exitCode: 0, records: {} };

type Pane = PaneState["pane"];

const pane = (id: string, block = `block:${id}`): Pane => ({
  id,
  name: id,
  command: ["claude"],
  session: "session:s1",
  block,
});

let dir: string;
let savedPath: string | undefined;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "fake-rex-view-"));
  writeFileSync(join(dir, "rex"), FAKE_REX);
  chmodSync(join(dir, "rex"), 0o755);
  savedPath = process.env.PATH;
  process.env.PATH = `${dir}:${savedPath ?? ""}`;
  process.env.FAKE_REX_DIR = dir;
});

afterEach(() => {
  process.env.PATH = savedPath;
  delete process.env.FAKE_REX_DIR;
  rmSync(dir, { recursive: true, force: true });
});

type Doc = { rexSession?: string; lastPane?: number; panes: Pane[] };

/** A chat whose panes document is `doc`, committed in place. */
function chatAt(doc: Doc): ViewAt {
  const conversation = {
    conversationId: 1,
    snapshot: async () => doc,
    commit: async (change: (tx: unknown) => unknown) => change({ doc: async () => doc }),
  } as unknown as ViewConversation;
  return { page: "list", target: { scope: "session", sessionId: "s1", conversation } };
}

function run(
  name: "close" | "remove" | "clear-ended",
  paneId: string,
  state: PanesState,
  at: ViewAt,
): Promise<unknown> {
  const action = panesView.actions![name]!;
  return Promise.resolve(
    action.run({ row: paneId, values: { pane: paneId } }, { at, state }, BACKGROUND_CONTEXT),
  );
}

describe("a pane row's swipe action", () => {
  test("is Close while Rex has the pane open, Remove once it ended, and none while Rex is unknown", () => {
    const actions = (state: PaneState): unknown =>
      (paneRow(state) as { actions?: unknown }).actions;
    expect(actions({ pane: pane("pane-1"), status: OPEN })).toEqual([
      { id: "close", values: { pane: "pane-1" } },
    ]);
    expect(actions({ pane: pane("pane-1"), status: ENDED })).toEqual([
      { id: "remove", values: { pane: "pane-1" } },
    ]);
    // A program that exited in a pane Rex keeps open has ended too.
    expect(
      actions({
        pane: pane("pane-1"),
        status: { open: true, running: false, exitCode: 3, records: {} },
      }),
    ).toEqual([{ id: "remove", values: { pane: "pane-1" } }]);
    expect(actions({ pane: pane("pane-1") })).toBeUndefined();
  });

  test("Close closes the pane's block in Rex, and a pane Rex closed meanwhile is done", async () => {
    const state = {
      panes: [
        { pane: pane("pane-1"), status: OPEN },
        { pane: pane("pane-2"), status: OPEN },
      ],
    };
    const at = chatAt({ panes: state.panes.map((shown) => shown.pane) });
    await run("close", "pane-1", state, at);
    expect(readFileSync(join(dir, "closed"), "utf8")).toBe("block:pane-1\n");
    writeFileSync(join(dir, "gone.block:pane-2"), "");
    await run("close", "pane-2", state, at);
    expect(readFileSync(join(dir, "closed"), "utf8")).toBe("block:pane-1\n");
  });

  test("Close says why Rex refused, and names no pane the page did not show", async () => {
    const state = { panes: [{ pane: pane("pane-1"), status: OPEN }] };
    const at = chatAt({ panes: [pane("pane-1"), pane("pane-9")] });
    writeFileSync(join(dir, "broken.block:pane-1"), "");
    await expect(run("close", "pane-1", state, at)).rejects.toThrow(
      "rex block close failed: Error: the server is busy",
    );
    await expect(run("close", "pane-9", state, at)).rejects.toThrow("This chat has no such pane.");
    expect(existsSync(join(dir, "closed"))).toBe(false);
  });

  test("Remove takes an ended pane off the chat's list, and refuses one still open", async () => {
    const doc = { panes: [pane("pane-1"), pane("pane-2"), pane("pane-3")] };
    const at = chatAt(doc);
    const state = {
      panes: [
        { pane: pane("pane-1"), status: ENDED },
        { pane: pane("pane-2"), status: OPEN },
        { pane: pane("pane-3") },
      ],
    };
    await run("remove", "pane-1", state, at);
    expect(doc.panes.map((kept) => kept.id)).toEqual(["pane-2", "pane-3"]);
    for (const open of ["pane-2", "pane-3"])
      await expect(run("remove", open, state, at)).rejects.toThrow(
        "That pane is still open: close it first.",
      );
    expect(doc.panes.map((kept) => kept.id)).toEqual(["pane-2", "pane-3"]);
  });

  test("Remove never lets the next pane reuse the removed pane's id", async () => {
    // Saved before panes kept a counter: only the list says which ids were handed out.
    const doc: Doc = {
      rexSession: "session:s1",
      panes: [pane("pane-1"), pane("pane-2"), pane("pane-3")],
    };
    const state = { panes: [{ pane: pane("pane-3"), status: ENDED }] };
    await run("remove", "pane-3", state, chatAt(doc));

    const api = {
      env: { cwd: dir },
      conversationId: 1,
      snapshot: async () => doc,
      commit: async (change: (tx: unknown) => unknown) => change({ doc: async () => doc }),
    };
    await start.execute({ command: ["claude"] }, api as never, BACKGROUND_CONTEXT);
    expect(doc.panes.map((kept) => kept.id)).toEqual(["pane-1", "pane-2", "pane-4"]);
  });

  test("Clear Ended takes every ended pane the page showed off the list, and keeps open ones", async () => {
    const doc: Doc = { panes: [pane("pane-1"), pane("pane-2"), pane("pane-3"), pane("pane-4")] };
    const state = {
      panes: [
        { pane: { ...pane("pane-1"), endedAt: 1 } },
        { pane: pane("pane-2"), status: OPEN },
        { pane: pane("pane-3") },
        { pane: pane("pane-4"), status: ENDED },
      ],
    };
    await run("clear-ended", "", state, chatAt(doc));
    expect(doc.panes.map((kept) => kept.id)).toEqual(["pane-2", "pane-3"]);
    expect(doc.lastPane).toBe(4);
  });
});

const HOUR = ENDED_KEPT_MS;
const NOW = 10 * HOUR;

describe("tidy", () => {
  test("stamps panes seen ended, and keeps them until an hour after they ended", () => {
    const doc: Doc = { panes: [pane("pane-1"), pane("pane-2")] };
    expect(tidy(doc, new Set(["pane-1"]), NOW)).toBe(true);
    expect(doc.panes[0]?.endedAt).toBe(NOW);
    // Seen ended again later: its first sighting stands.
    expect(tidy(doc, new Set(["pane-1"]), NOW + HOUR - 1)).toBe(false);
    expect(doc.panes.map((kept) => kept.id)).toEqual(["pane-1", "pane-2"]);
    expect(tidy(doc, new Set(), NOW + HOUR)).toBe(true);
    expect(doc.panes.map((kept) => kept.id)).toEqual(["pane-2"]);
  });

  test("keeps only the most recently ended few, and never hands out a dropped pane's id", () => {
    // The newest pane ended first: dropping it must not lower the counter.
    const panes = Array.from({ length: ENDED_KEPT + 2 }, (_, at) => ({
      ...pane(`pane-${at + 1}`),
      endedAt: NOW - at * 1000,
    }));
    const doc: Doc = { panes: [...panes, pane("pane-8")] };
    expect(tidy(doc, new Set(), NOW)).toBe(true);
    expect(doc.panes.map((kept) => kept.id)).toEqual([
      "pane-1",
      "pane-2",
      "pane-3",
      "pane-4",
      "pane-5",
      "pane-8",
    ]);
    // Every pane goes, the newest last: the counter still stands at it.
    for (const kept of doc.panes) kept.endedAt = NOW - 2 * HOUR;
    tidy(doc, new Set(), NOW);
    expect(doc.panes).toEqual([]);
    expect(doc.lastPane).toBe(8);
  });
});

describe("the drawer", () => {
  const working: BlockStatus = { open: true, running: true, records: { "": { state: "working" } } };
  const page = panesPage({
    panes: [
      { pane: { ...pane("pane-1"), name: "agy-neon", endedAt: NOW - 5000 } },
      { pane: pane("pane-2"), status: working },
      { pane: { ...pane("pane-3"), endedAt: NOW - 1000 }, status: ENDED },
      { pane: pane("pane-4"), status: ENDED },
      { pane: pane("pane-5"), status: OPEN },
    ],
  });

  test("lists open panes newest first, then a folded Ended section, most recently ended first", () => {
    const ids = (rows: { id: string }[]): string[] => rows.map((row) => row.id);
    expect(page.sections.map(({ id, header, collapsed }) => ({ id, header, collapsed }))).toEqual([
      { id: "panes", header: undefined, collapsed: undefined },
      { id: "ended", header: "Ended", collapsed: true },
    ]);
    expect(ids(page.sections[0]!.rows)).toEqual(["pane-5", "pane-2"]);
    // pane-4 ended just now and is not stamped yet.
    expect(ids(page.sections[1]!.rows)).toEqual(["pane-4", "pane-3", "pane-1", "clear-ended"]);
    expect(page.sections[1]!.rows.at(-1)).toEqual({
      kind: "button",
      id: "clear-ended",
      action: "clear-ended",
    });
  });

  test("counts only open panes in its summary, and shows a saved ended pane as Ended", () => {
    expect(page.summary?.subtitle).toBe("2 panes");
    expect(page.summary?.status).toEqual({ text: "1 working · 1 open", tone: "accent" });
    const neon = page.sections[1]!.rows.find((row) => row.id === "pane-1") as Record<
      string,
      unknown
    >;
    expect(neon.status).toEqual({ text: "Ended", tone: "secondary" });
    expect(neon.link).toBeUndefined();
    expect(neon.actions).toEqual([{ id: "remove", values: { pane: "pane-1" } }]);
    // Ended panes alone, whatever Rex says of them, count none.
    const gone = panesPage({ panes: [{ pane: { ...pane("pane-1"), endedAt: 1 } }] });
    expect(gone.summary?.status).toEqual({ text: "Ended", tone: "secondary" });
    expect(gone.summary?.subtitle).toBe("No open panes");
  });

  test("subtitles a wrapped command with its program and last folder name, with Details pushing command and directory", () => {
    const command = ["bash", "-lc", 'cd ~/workspace/oppi && agy --model m -i "$(cat /tmp/b)"'];
    const p: Pane = { ...pane("pane-1"), name: "agy-neon", command, cwd: "/tmp" };
    const row = paneRow({ pane: p, status: OPEN }) as Record<string, unknown>;
    expect(row.subtitle).toBe("agy · oppi");
    // Command and Directory live on the Details page, not the row.
    expect(row.detail).toEqual([
      {
        kind: "item",
        id: "pane-1.details",
        title: "Details",
        symbol: "doc.text",
        push: "pane/pane-1",
      },
    ]);
    const details = turnsPage({ kind: "turns", pane: p, turns: [], missing: true });
    expect(details.title).toBe("agy-neon · Details");
    expect(details.sections).toEqual([
      {
        id: "pane",
        header: "Pane",
        rows: [
          {
            kind: "value",
            id: "pane.command",
            label: "Command",
            value: `bash -lc 'cd ~/workspace/oppi && agy --model m -i "$(cat /tmp/b)"'`,
            mono: true,
          },
          {
            kind: "value",
            id: "pane.cwd",
            label: "Directory",
            value: "~/workspace/oppi",
            mono: true,
          },
        ],
      },
    ]);
    // A title that already names the program leaves it out and shows the last folder name only.
    const plain = paneRow({ pane: { ...pane("claude"), cwd: "/srv/app" }, status: OPEN });
    expect((plain as Record<string, unknown>).subtitle).toBe("app");
  });

  test("row status includes OSC 7501 msg when present and ended rows preserve final done/error/blocked status across restarts", () => {
    expect(
      paneStatus({
        open: true,
        running: true,
        records: { "": { state: "blocked", kind: "permission", msg: "Trust this folder?" } },
      }),
    ).toEqual({ text: "Needs you · Trust this folder?", tone: "warning" });
    expect(
      paneStatus({
        open: true,
        running: true,
        records: { "": { state: "blocked", kind: "permission" } },
      }),
    ).toEqual({ text: "Needs you · permission", tone: "warning" });
    expect(
      paneStatus({
        open: true,
        running: true,
        records: { "": { state: "done", msg: "rex-panes" } },
      }),
    ).toEqual({ text: "Done · rex-panes", tone: "success" });
    expect(
      paneStatus({
        open: true,
        running: true,
        records: { "": { state: "error", msg: "quota exceeded" } },
      }),
    ).toEqual({ text: "Error · quota exceeded", tone: "danger" });

    // Ended rows persisted across a restart (status undefined, endedAt + lastStatus set).
    const endedDone = paneRow({
      pane: { ...pane("pane-1"), endedAt: NOW, lastStatus: { state: "done", msg: "all good" } },
    }) as { status: unknown };
    expect(endedDone.status).toEqual({ text: "Done · all good", tone: "success" });

    const endedErr = paneRow({
      pane: { ...pane("pane-2"), endedAt: NOW, lastStatus: { state: "error", msg: "boom" } },
    }) as { status: unknown };
    expect(endedErr.status).toEqual({ text: "Error · boom", tone: "danger" });

    // Blocked is not "Needs you" once ended: shows "Ended · <msg>".
    const endedBlocked = paneRow({
      pane: {
        ...pane("pane-3"),
        endedAt: NOW,
        lastStatus: { state: "blocked", msg: "Trust this folder?" },
      },
    }) as { status: unknown };
    expect(endedBlocked.status).toEqual({ text: "Ended · Trust this folder?", tone: "secondary" });
  });

  test("row detail order, brief preview before result, context 0% hidden, and copyable Resume block", () => {
    const convId = "e69d9e29-4c83-4d96-8595-3ef65875a955";
    const multiLineBrief = "Line 1\nLine 2\nLine 3\nLine 4\nLine 5";

    // Before a Result exists: Brief preview (at most 2 lines / ~120 B), Model (omitting context 0%), Details.
    const workingRow = paneRow({
      pane: {
        ...pane("pane-1"),
        name: "agy",
        command: ["agy", "--dangerously-skip-permissions"],
        cwd: "/tmp/qa-rex-agy-scratch",
        brief: multiLineBrief,
        conversationId: convId,
      },
      status: { open: true, running: true, records: { "": { state: "working" } } },
      sidecar: { conversationId: convId, model: "Gemini 4 Neon (High)", contextUsedPercent: 0 },
    }) as { subtitle?: string; detail?: Record<string, unknown>[] };

    expect(workingRow.subtitle).toBe("qa-rex-agy-scratch");
    expect(workingRow.detail?.map((entry) => entry.id)).toEqual([
      "pane-1.brief",
      "pane-1.model",
      "pane-1.details",
    ]);
    const briefRow = workingRow.detail![0] as { kind: string; markdown: string };
    expect(briefRow.markdown).toContain("Line 1");
    expect(briefRow.markdown).toContain("Line 2");
    expect(briefRow.markdown).not.toContain("Line 3");
    expect(briefRow.markdown).toContain("…");
    // Context 0% is omitted until above 0.
    expect(workingRow.detail![1]).toEqual({
      kind: "value",
      id: "pane-1.model",
      label: "Model",
      value: "Gemini 4 Neon (High)",
    });

    // Once a Result exists: Result preview (first sentence only, Brief dropped), Model · context N%,
    // Details; when ended, copyable fenced Resume block comes last; status chip deduplicates
    // `Done · Fixed all issues` against the Result preview below into `Done · 1 m 11 s`.
    const endedRow = paneRow({
      pane: {
        ...pane("pane-1"),
        name: "agy-demo",
        command: ["agy", "--dangerously-skip-permissions"],
        cwd: "/tmp/qa-rex-agy-scratch",
        endedAt: NOW,
        brief: multiLineBrief,
        lastAnswer: "Fixed all issues.\n\nSecond paragraph omitted from preview.",
        lastDurationMs: 71_000,
        lastStatus: { state: "done", msg: "Fixed all issues" },
        conversationId: convId,
      },
      status: {
        open: false,
        records: { "": { state: "done", msg: "Fixed all issues" } },
      },
      sidecar: { conversationId: convId, model: "Gemini 4 Neon (High)", contextUsedPercent: 12.4 },
    }) as { subtitle?: string; detail?: Record<string, unknown>[]; status?: unknown };

    expect(endedRow.subtitle).toBe("agy · qa-rex-agy-scratch");
    expect(endedRow.status).toEqual({ text: "Done · 1 m 11 s", tone: "success" });
    expect(endedRow.detail?.map((entry) => entry.id)).toEqual([
      "pane-1.result",
      "pane-1.model",
      "pane-1.details",
      "pane-1.resume",
    ]);
    const resultRow = endedRow.detail![0] as { kind: string; markdown: string };
    expect(resultRow.markdown).toBe("**Result**\n\nFixed all issues. …");
    expect(resultRow.markdown).not.toContain("reported Done");
    expect(resultRow.markdown).not.toContain("Second paragraph");
    expect(endedRow.detail![1]).toEqual({
      kind: "value",
      id: "pane-1.model",
      label: "Model",
      value: "Gemini 4 Neon (High) · context 12%",
    });
    expect(endedRow.detail![2]).toMatchObject({
      kind: "item",
      id: "pane-1.details",
      title: "Details",
      push: "pane/pane-1",
    });
    expect(endedRow.detail![3]).toEqual({
      kind: "markdown",
      id: "pane-1.resume",
      markdown: `**Resume**\n\n\`\`\`bash\ncd /tmp/qa-rex-agy-scratch && agy -r ${convId} --dangerously-skip-permissions\n\`\`\``,
    });
  });

  test("status chip strips Markdown, caps at ~60 chars on word boundaries, and deduplicates Done against Result preview", () => {
    // 1. Markdown (backticks, links, bold, italic) is stripped and whitespace collapsed.
    expect(
      paneStatus({
        open: true,
        running: true,
        records: {
          "": {
            state: "done",
            msg: "Updated `pages.ts` and [server.ts](file:///s)\nwith **clean** _tests_",
          },
        },
      }),
    ).toEqual({
      text: "Done · Updated pages.ts and server.ts with clean tests",
      tone: "success",
    });

    // 2. Long message cuts to <= 60 characters at a word boundary with "…".
    const longMsg =
      "Refactored **several modules** across `rex-panes` including [view.test.ts](file:///v) " +
      "and verified every single drawer layout constraint on mobile.";
    const status = paneStatus({
      open: true,
      running: true,
      records: { "": { state: "working", msg: longMsg } },
    });
    const detailText = status.text.replace(/^Working · /, "");
    expect([...detailText].length).toBeLessThanOrEqual(60);
    expect(detailText.endsWith("…")).toBe(true);
    expect(detailText).not.toContain("`");
    expect(detailText).not.toContain("**");
    expect(detailText).not.toContain("[");
    // Word-boundary cut (no partial word glued to ellipsis).
    expect(detailText).not.toContain("includ…");

    // 3. When `done` msg is just the start of the Result preview below: "Done · <took>" or "Done".
    const withTook = paneRow({
      pane: {
        ...pane("pane-1"),
        endedAt: NOW,
        lastAnswer: "Committed `f7253c2da` on feat/rex-agy-subagent. All checks pass.",
        lastDurationMs: 56_000,
        lastStatus: { state: "done", msg: "Committed `f7253c2da` on feat/rex-agy-subagent" },
      },
      status: { open: false, records: {} },
    }) as { status?: unknown };
    expect(withTook.status).toEqual({ text: "Done · 56 s", tone: "success" });

    const withoutTook = paneRow({
      pane: {
        ...pane("pane-1"),
        endedAt: NOW,
        lastAnswer: "Committed `f7253c2da` on feat/rex-agy-subagent. All checks pass.",
        lastStatus: { state: "done", msg: "Committed `f7253c2da` on feat/rex-agy-subagent" },
      },
      status: { open: false, records: {} },
    }) as { status?: unknown };
    expect(withoutTook.status).toEqual({ text: "Done", tone: "success" });

    // 4. Non-repeating `done` msg is preserved.
    const distinct = paneRow({
      pane: {
        ...pane("pane-1"),
        endedAt: NOW,
        lastAnswer: "Updated pages.ts and server.ts.",
        lastDurationMs: 56_000,
        lastStatus: { state: "done", msg: "All 93 tests passed" },
      },
      status: { open: false, records: {} },
    }) as { status?: unknown };
    expect(distinct.status).toEqual({ text: "Done · All 93 tests passed", tone: "success" });

    // 5. Pane launched with `brief` shows plain "Working" (hiding adapter-derived conversation
    // title), while keeping other states' messages and keeping working messages without `brief`.
    const briefWorking = paneRow({
      pane: { ...pane("pane-1"), command: ["agy"], brief: "Audit the plugin" },
      status: {
        open: true,
        running: true,
        records: { "": { state: "working", msg: "Read And Execute Brief" } },
      },
    }) as { status?: unknown };
    expect(briefWorking.status).toEqual({ text: "Working", tone: "accent" });

    const briefBlocked = paneRow({
      pane: { ...pane("pane-1"), command: ["agy"], brief: "Audit the plugin" },
      status: {
        open: true,
        running: true,
        records: { "": { state: "blocked", kind: "permission", msg: "Trust this folder?" } },
      },
    }) as { status?: unknown };
    expect(briefBlocked.status).toEqual({
      text: "Needs you · Trust this folder?",
      tone: "warning",
    });

    const briefError = paneRow({
      pane: { ...pane("pane-1"), command: ["agy"], brief: "Audit the plugin" },
      status: {
        open: true,
        running: true,
        records: { "": { state: "error", msg: "quota exceeded" } },
      },
    }) as { status?: unknown };
    expect(briefError.status).toEqual({ text: "Error · quota exceeded", tone: "danger" });

    const briefDone = paneRow({
      pane: { ...pane("pane-1"), command: ["agy"], brief: "Audit the plugin" },
      status: {
        open: true,
        running: true,
        records: { "": { state: "done", msg: "All checks green" } },
      },
    }) as { status?: unknown };
    expect(briefDone.status).toEqual({ text: "Done · All checks green", tone: "success" });

    const noBriefWorking = paneRow({
      pane: { ...pane("pane-2"), command: ["agy"] },
      status: {
        open: true,
        running: true,
        records: { "": { state: "working", msg: "Running tests" } },
      },
    }) as { status?: unknown };
    expect(noBriefWorking.status).toEqual({ text: "Working · Running tests", tone: "accent" });
  });

  test("markdownPreview and drawer previews stay compact (Brief <=120 B / 2 lines, Result first sentence <=160 B) and Markdown-safe", () => {
    // 1. Multi-sentence & multi-paragraph answer: keeps only the first sentence with intact link + "…".
    const multi =
      "See [pages.ts](file:///a/pages.ts) for details. Second sentence omitted.\n\nSecond paragraph here.";
    expect(markdownPreview(multi, 160)).toBe("See [pages.ts](file:///a/pages.ts) for details. …");

    // 2. Single complete sentence fits without an ellipsis.
    expect(markdownPreview("All checks passed.", 160)).toBe("All checks passed.");

    // 3. Starts with heading: keeps heading + first sentence with "…".
    const headed = "## Summary\n\nAll checks passed. Extra detail.\n\n## Next\n\nMore details.";
    expect(markdownPreview(headed, 160)).toBe("## Summary\n\nAll checks passed. …");

    // 4. First sentence exceeds byte budget: stripped to plain text cut at a word boundary, no broken Markdown.
    const longFirst =
      "Updated **several modules** including `reportPhases` and [durable-example-plugins.test.ts](https://example.com/a/very/long/path) " +
      "with thorough verification across every single edge case in the server plugin stack.";
    const cut = markdownPreview(longFirst, 120);
    expect(Buffer.byteLength(cut, "utf8")).toBeLessThanOrEqual(120);
    expect(cut.endsWith("…")).toBe(true);
    expect(cut).not.toContain("**");
    expect(cut).not.toContain("`");
    expect(cut).not.toContain("[");
    expect(cut).not.toContain("https://");
    expect(cut).toMatch(/\s\S+…$|^\S+…$/);

    // 5. Drawer row enforces <=120 B Brief preview (2 lines) and <=160 B first-sentence Result preview.
    const longBrief =
      "Review **every detail** in `pages.ts` and `server.ts` carefully so nothing breaks on iPhone screens.\n" +
      "Also check all unit tests and verify formatting.\n" +
      "Third line must never appear in the drawer preview.";
    const briefOnlyRow = paneRow({
      pane: { ...pane("pane-1"), brief: longBrief },
      status: OPEN,
    }) as { detail?: { id: string; markdown?: string }[] };
    const briefMd = briefOnlyRow.detail!.find((d) => d.id === "pane-1.brief")!.markdown!;
    const briefBody = briefMd.replace(/^\*\*Brief\*\*\n\n/, "");
    expect(Buffer.byteLength(briefBody, "utf8")).toBeLessThanOrEqual(120);
    expect(briefBody.endsWith("…")).toBe(true);
    expect(briefBody).not.toContain("Third line");
    expect(briefBody).not.toContain("**");
    expect(briefBody).not.toContain("`");

    const resultRow = paneRow({
      pane: {
        ...pane("pane-2"),
        lastAnswer:
          "Fixed the drawer preview length in `pages.ts`. This second sentence should be omitted from the drawer card even though both fit in 160 bytes.",
      },
      status: OPEN,
    }) as { detail?: { id: string; markdown?: string }[] };
    const resultBody = resultRow
      .detail!.find((d) => d.id === "pane-2.result")!
      .markdown!.replace(/^\*\*Result\*\*\n\n/, "");
    expect(resultBody).toBe("Fixed the drawer preview length in `pages.ts`. …");
    expect(Buffer.byteLength(resultBody, "utf8")).toBeLessThanOrEqual(160);
  });

  test("16 open + 5 ended panes of long Chinese text stay strictly under 64 KiB with compact previews and full Brief/Result on pane/<id>", () => {
    const convId = "e69d9e29-4c83-4d96-8595-3ef65875a955";
    const longChineseBrief = "请全面审查代码库中的所有边界条件并输出详细中文报告。".repeat(80);
    const longChineseAnswer =
      "已完成全部检查：发现并修复了并发竞态、字节预算溢出以及重连状态丢失问题。".repeat(60);
    const longChineseCmd = [
      "agy",
      "--model",
      "gemini-4-neon-high",
      "--dangerously-skip-permissions",
    ];

    const panes: PaneState[] = [
      ...Array.from({ length: 16 }, (_, i): PaneState => ({
        pane: {
          id: `pane-${i + 1}`,
          name: `中文任务代理-${i + 1}-${"测试名称".repeat(10)}`,
          command: longChineseCmd,
          cwd: `/Users/me/工作目录/子目录-${i + 1}/${"项目名称".repeat(20)}`,
          session: "session:s1",
          block: `block:open-${i + 1}`,
          brief: longChineseBrief,
          lastAnswer: longChineseAnswer,
          lastDurationMs: 71_000,
          conversationId: convId,
        },
        status: {
          open: true,
          running: true,
          records: { "": { state: "working", msg: "正在处理超长中文状态信息".repeat(20) } },
        },
        sidecar: { conversationId: convId, model: "Gemini 4 Neon (High)", contextUsedPercent: 45 },
      })),
      ...Array.from({ length: 5 }, (_, i): PaneState => ({
        pane: {
          id: `pane-${i + 17}`,
          name: `已完成中文任务-${i + 1}`,
          command: longChineseCmd,
          cwd: `/Users/me/工作目录/已完成-${i + 1}`,
          endedAt: NOW - i * 1_000,
          session: "session:s1",
          block: `block:ended-${i + 1}`,
          brief: longChineseBrief,
          lastAnswer: longChineseAnswer,
          lastDurationMs: 71_000,
          lastStatus: { state: "done", msg: "全部完成" },
          conversationId: convId,
        },
        status: ENDED,
      })),
    ];

    const page = panesPage({ panes });
    const json = JSON.stringify(page);
    expect(Buffer.byteLength(json, "utf8")).toBeLessThan(64 * 1024);
    expect(json).not.toContain("\uFFFD");

    // List detail shows first-sentence Result preview (<= 160 B + prefix) ending in "…" and hides Brief once Result exists.
    const firstRow = page.sections[0]!.rows[0] as { detail?: { id: string; markdown?: string }[] };
    expect(firstRow.detail!.some((r) => r.id.endsWith(".brief"))).toBe(false);
    const resultDetail = firstRow.detail!.find((r) => r.id.endsWith(".result"))!.markdown!;
    expect(Buffer.byteLength(resultDetail, "utf8")).toBeLessThanOrEqual(180);
    expect(resultDetail.endsWith("…")).toBe(true);

    // Full Brief, Result + Took (shown when there are no transcript turns), and Pane (Command/Directory) live on `pane/<id>` and stay under 64 KiB.
    const detailPage = turnsPage({ kind: "turns", pane: panes[0]!.pane, turns: [] });
    expect(detailPage.title).toBe(`${panes[0]!.pane.name} · Details`);
    expect(detailPage.sections.map((s) => s.header)).toEqual(["Brief", "Result", "Pane"]);
    expect((detailPage.sections[0]!.rows[0] as { markdown: string }).markdown).toBe(
      longChineseBrief,
    );
    expect((detailPage.sections[1]!.rows[0] as { markdown: string }).markdown).toBe(
      longChineseAnswer,
    );
    expect(detailPage.sections[1]!.rows[1]).toEqual({
      kind: "value",
      id: "result.took",
      label: "Took",
      value: "1 m 11 s",
    });
    expect(Buffer.byteLength(JSON.stringify(detailPage), "utf8")).toBeLessThan(64 * 1024);
  });

  test("turnsPage drops duplicate Result section when turns exist, keeps Took, labels Command, repeats Resume when ended, and cuts block-safely under budget", () => {
    const convId = "e69d9e29-4c83-4d96-8595-3ef65875a955";
    const sample = readFileSync(join(import.meta.dir, "testdata/agy-transcript.jsonl"), "utf8");
    const parsed = parseTranscript(sample);
    const p: Pane = {
      ...pane("pane-1"),
      name: "agy",
      command: ["agy", "--model", "gemini-4-neon-high", "--dangerously-skip-permissions"],
      cwd: "/tmp/qa-rex-agy-scratch",
      brief: "Count the files",
      lastAnswer: "rex-panes\n5\nfinished",
      lastDurationMs: 71_000,
      conversationId: convId,
    };
    const turns = [
      { ...parsed.turns[0]!, prompt: "Read /tmp/oppi-rex-abc/brief.md and do it." },
      {
        ...parsed.turns[1]!,
        tools: [
          { name: "read_file" },
          { name: "read_file" },
          { name: "read_file" },
          { name: "run_command", summary: "Run unit tests" },
          { name: "read_file" },
        ],
      },
    ];
    // Open pane with turns: Result section is dropped, Took row is kept, Command is labeled, no Resume yet.
    const openPage = turnsPage({ kind: "turns", pane: p, turns, ended: false });
    expect(openPage.title).toBe("agy · Details");
    expect(openPage.sections.map((s) => s.id)).toEqual([
      "brief",
      "summary",
      "turn-1",
      "turn-2",
      "pane",
    ]);
    expect(openPage.sections.some((s) => s.header === "Result")).toBe(false);
    expect(openPage.sections[0]!.rows[0]).toEqual({
      kind: "markdown",
      id: "brief.body",
      markdown: "Count the files",
    });
    expect(openPage.sections[1]!.rows).toEqual([
      { kind: "value", id: "result.took", label: "Took", value: "1 m 11 s" },
    ]);
    // Turn 1 drops the redundant prompt row because the Brief section is already above.
    expect(openPage.sections[2]!.rows[0]).toMatchObject({
      kind: "text",
      id: "turn-1.tools",
      text: "Tools (2)\n• List top-level TypeScript files (run_command)\n• Check directory contents (run_command)",
    });
    expect(openPage.sections[2]!.rows[1]).toMatchObject({
      kind: "markdown",
      id: "turn-1.answer",
      markdown: expect.stringContaining("11: command.test.ts"),
    });
    // Turn 2 merges consecutive unlabelled read_file calls into `read_file ×3`, keeping labelled step separate.
    expect(openPage.sections[3]!.rows[0]).toMatchObject({
      kind: "text",
      id: "turn-2.prompt",
      text: "Read BRIEF.md and do it.",
    });
    expect(openPage.sections[3]!.rows[1]).toMatchObject({
      kind: "text",
      id: "turn-2.tools",
      text: "Tools (5)\n• read_file ×3\n• Run unit tests (run_command)\n• read_file",
    });
    expect(openPage.sections[3]!.rows[2]).toMatchObject({
      kind: "markdown",
      id: "turn-2.answer",
      markdown: "rex-panes\n5\nfinished",
    });
    // Pane section labels Command like Directory and omits Resume while open.
    expect(openPage.sections[4]!.rows).toEqual([
      {
        kind: "value",
        id: "pane.command",
        label: "Command",
        value: "agy --model gemini-4-neon-high --dangerously-skip-permissions",
        mono: true,
      },
      {
        kind: "value",
        id: "pane.cwd",
        label: "Directory",
        value: "/tmp/qa-rex-agy-scratch",
        mono: true,
      },
    ]);

    // Ended pane repeats the fenced Resume code block inside the Pane section.
    const endedPage = turnsPage({
      kind: "turns",
      pane: { ...p, endedAt: NOW },
      turns,
      ended: true,
    });
    expect(endedPage.sections[4]!.rows[2]).toEqual({
      kind: "markdown",
      id: "pane.resume",
      markdown: `**Resume**\n\n\`\`\`bash\ncd /tmp/qa-rex-agy-scratch && agy -r ${convId} --model gemini-4-neon-high --dangerously-skip-permissions\n\`\`\``,
    });

    // When the pane's cwd no longer exists: Resume is hidden on the drawer row, and the Details
    // page explains plainly why for every adapter (agy, claude, pi).
    for (const [harnessName, command] of [
      ["agy", ["agy", "--model", "gemini-4-neon-high", "--dangerously-skip-permissions"]],
      ["claude", ["claude", "--model", "opus", "--dangerously-skip-permissions"]],
      ["pi", ["pi", "--model", "anthropic/claude-opus-5-5:high", "--approve"]],
    ] as const) {
      const missingCwd = `/tmp/deleted-${harnessName}-wt`;
      const deletedPane = {
        ...p,
        name: harnessName,
        command: [...command],
        cwd: missingCwd,
        endedAt: NOW,
      };
      const rowWithoutResume = paneRow({
        pane: deletedPane,
        status: { open: false, records: { "": { state: "done", msg: "ok" } } },
        cwdExists: false,
      }) as { detail?: Record<string, unknown>[] };
      expect(rowWithoutResume.detail?.some((r) => r.id === `${deletedPane.id}.resume`)).toBe(false);

      const detailsWithoutResume = turnsPage({
        kind: "turns",
        pane: deletedPane,
        turns,
        ended: true,
        cwdExists: false,
      });
      const paneSection = detailsWithoutResume.sections.find((s) => s.id === "pane");
      expect(paneSection?.rows.some((r) => r.id === "pane.resume")).toBe(false);
      expect(paneSection?.rows).toContainEqual({
        kind: "text",
        id: "pane.resume-unavailable",
        text: `Can't resume: ${missingCwd} no longer exists.`,
        style: "footnote",
        tone: "secondary",
      });
    }

    const json = JSON.stringify(endedPage);
    expect(json).not.toContain("Target directory evaluation");
    expect(json).not.toContain("CommandLine");
    expect(json).not.toContain("Command exited with code 0");

    // Block-safe cutting: capMarkdownBlocks never cuts inside a fenced code block or mid-word.
    const mdWithFence = [
      "First paragraph stays whole.",
      "```ts\nconst x = 1;\nconst y = 2;\nconst z = 3;\n```",
      "Trailing paragraph that overflows the limit.",
    ].join("\n\n");
    const capped = capMarkdownBlocks(mdWithFence, 90);
    expect(capped).toBe(
      "First paragraph stays whole.\n\n```ts\nconst x = 1;\nconst y = 2;\nconst z = 3;\n```\n\n…",
    );
    expect(capped).not.toContain("<truncated");

    // Budget overflow across many long turns collapses OLDEST turns first while keeping the newest
    // turn's answer whole.
    const bigAnswer = Array.from(
      { length: 20 },
      (_, idx) => `Paragraph ${idx + 1}: ${"verified block content ".repeat(16).trim()}.`,
    ).join("\n\n");
    const newestAnswer = "Final newest answer that must remain whole on the Details page.";
    const manyTurns = Array.from({ length: 12 }, (_, idx) => ({
      index: idx,
      prompt: `Task ${idx + 1}`,
      startedAt: Date.parse("2026-12-10T02:00:00Z") + idx * 10_000,
      endedAt: Date.parse("2026-12-10T02:00:05Z") + idx * 10_000,
      tools: [{ name: "read_file" }],
      answer: idx === 11 ? newestAnswer : bigAnswer,
      inputTokens: 1_000,
      cacheReadTokens: 0,
      outputTokens: 200,
    }));
    const budgeted = turnsPage({ kind: "turns", pane: p, turns: manyTurns });
    expect(Buffer.byteLength(JSON.stringify(budgeted), "utf8")).toBeLessThan(64 * 1024);
    const turnSections = budgeted.sections.filter((s) => s.id.startsWith("turn-"));
    expect(turnSections.map((s) => s.header)).toEqual(
      Array.from({ length: 12 }, (_, idx) => `Turn ${idx + 1}`),
    );
    // Oldest turn collapses to header/meta line; newest turn keeps its full answer whole.
    expect(turnSections[0]!.rows.some((r) => r.id === "turn-1.answer")).toBe(false);
    expect(turnSections[0]!.rows).toEqual([
      expect.objectContaining({
        kind: "text",
        id: "turn-1.meta",
        text: expect.stringContaining("…"),
      }),
    ]);
    expect(turnSections[11]!.rows).toContainEqual({
      kind: "markdown",
      id: "turn-12.answer",
      markdown: newestAnswer,
    });

    // Extreme turn count drops OLDEST turns first, names which turns were omitted, and still keeps
    // the newest turn's answer whole.
    const extremeTurns = Array.from({ length: 400 }, (_, idx) => ({
      index: idx,
      prompt: `Task ${idx + 1}`,
      startedAt: Date.parse("2026-12-10T02:00:00Z") + idx * 10_000,
      endedAt: Date.parse("2026-12-10T02:00:05Z") + idx * 10_000,
      tools: [{ name: "read_file" }],
      answer: idx === 399 ? newestAnswer : bigAnswer,
      inputTokens: 1_000,
      cacheReadTokens: 0,
      outputTokens: 200,
    }));
    const extremePage = turnsPage({ kind: "turns", pane: p, turns: extremeTurns });
    expect(Buffer.byteLength(JSON.stringify(extremePage), "utf8")).toBeLessThan(64 * 1024);
    const extremeKept = extremePage.sections.filter((s) => s.id.startsWith("turn-"));
    expect(extremeKept.length).toBeLessThan(400);
    expect(extremeKept.at(-1)!.id).toBe("turn-400");
    expect(extremeKept.at(-1)!.rows).toContainEqual({
      kind: "markdown",
      id: "turn-400.answer",
      markdown: newestAnswer,
    });
    expect(extremePage.note).toMatch(/^Showing Turns \d+–400 \(Turns 1–\d+ omitted\)\.$/);

    // A turn whose transcript answer was cut shows a short footnote note on Details; an uncut turn does not.
    const cutPage = turnsPage({
      kind: "turns",
      pane: p,
      turns: [
        { ...turns[0]!, answerCut: false },
        { ...turns[1]!, answer: "First complete paragraph.\n\n…", answerCut: true },
      ],
    });
    const turn1Section = cutPage.sections.find((s) => s.id === "turn-1")!;
    const turn2Section = cutPage.sections.find((s) => s.id === "turn-2")!;
    expect(turn1Section.rows.some((r) => r.id === "turn-1.answer-cut")).toBe(false);
    expect(turn2Section.rows).toContainEqual({
      kind: "text",
      id: "turn-2.answer-cut",
      text: "agy's transcript cut this answer.",
      style: "footnote",
      tone: "secondary",
    });
  });

  test("rex_start stores the original command on the pane while running the adapted argv in Rex", async () => {
    const doc: Doc = { rexSession: "session:s1", panes: [] };
    const api = {
      env: { cwd: dir },
      conversationId: 1,
      snapshot: async () => doc,
      commit: async (change: (tx: unknown) => unknown) =>
        change({ doc: async () => doc, createTask: async () => 11 }),
    };
    const original = ["agy", "--model", "gemini-4-neon-high", "--dangerously-skip-permissions"];
    const res = await start.execute(
      { command: original, brief: "Inspect the repo" },
      api as never,
      BACKGROUND_CONTEXT,
    );
    expect(res.isError).toBeUndefined();
    // Stored pane command is the original argv only (no --settings JSON, no temp path, no -i).
    expect(doc.panes[0]?.command).toEqual(original);
    // Rex itself still received the adapted command with --settings and -i.
    const runArgs = readFileSync(join(dir, "last-run-args"), "utf8").trim().split("\n");
    expect(runArgs).toContain("--settings");
    expect(runArgs).toContain("-i");
    // Clean up temp pane dir created by rex_start.
    if (doc.panes[0]?.dir) rmSync(doc.panes[0].dir, { recursive: true, force: true });
  });

  test("rex_start resolves a relative cwd against api.env.cwd", async () => {
    const doc: Doc = { rexSession: "session:s1", panes: [] };
    const api = {
      env: { cwd: dir },
      conversationId: 1,
      snapshot: async () => doc,
      commit: async (change: (tx: unknown) => unknown) => change({ doc: async () => doc }),
    };
    const res = await start.execute(
      { command: ["claude"], cwd: "nested/sub" },
      api as never,
      BACKGROUND_CONTEXT,
    );
    expect(res.isError).toBeUndefined();
    const expectedCwd = resolve(dir, "nested/sub");
    expect(doc.panes[0]?.cwd).toBe(expectedCwd);
    const runArgs = readFileSync(join(dir, "last-run-args"), "utf8").trim().split("\n");
    expect(runArgs[runArgs.indexOf("-c") + 1]).toBe(expectedCwd);
  });

  test("rex_send wait refuses only while the recorded report task is still live", async () => {
    const doc: Doc = {
      rexSession: "session:s1",
      panes: [{ ...pane("pane-1"), report: { task: 42, since: 1_000 } }],
    };

    // 1. Live (non-terminal) report task -> refused.
    const liveApi = {
      env: { cwd: dir },
      conversationId: 1,
      snapshot: async () => doc,
      getTask: async () => ({ id: 42, state: { status: "running" } }),
    };
    const refused = await send.execute(
      { pane: "pane-1", text: "hi", wait: true, timeout: 1 },
      liveApi as never,
      BACKGROUND_CONTEXT,
    );
    expect(refused.isError).toBe(true);
    expect(refused.output[0]?.text).toContain("task 42");

    // 2. Terminal (failed/aborted/completed) report task -> NOT refused; proceeds to wait.
    const terminalApi = {
      env: { cwd: dir },
      conversationId: 1,
      snapshot: async () => doc,
      commit: async (change: (tx: unknown) => unknown) => change({ doc: async () => doc }),
      getTask: async () => ({ id: 42, state: { status: "terminal" } }),
    };
    const allowed = await send.execute(
      { pane: "pane-1", text: "hi", wait: true, timeout: 1 },
      terminalApi as never,
      BACKGROUND_CONTEXT,
    );
    expect(allowed.isError).toBeUndefined();
    expect(allowed.output[0]?.text).toContain("pane-1");
  });

  test("rex_start refuses brief, model, and unattended for commands without an adapter and names provider for adapted harnesses", async () => {
    const doc: Doc = { rexSession: "session:s1", panes: [] };
    let nextTaskId = 10;
    const api = {
      env: { cwd: dir },
      conversationId: 1,
      snapshot: async () => doc,
      commit: async (change: (tx: unknown) => unknown) =>
        change({
          doc: async () => doc,
          createTask: async () => nextTaskId++,
        }),
    };

    // Unadapted programs (plain shell, codex, shell-wrapped claude) reject brief, model, unattended.
    const briefRefused = await start.execute(
      { command: ["codex"], brief: "Do something" },
      api as never,
      BACKGROUND_CONTEXT,
    );
    expect(briefRefused.isError).toBe(true);
    expect(briefRefused.output[0]?.text).toContain("rex_send");

    const modelRefused = await start.execute(
      { command: ["bash"], model: "opus" },
      api as never,
      BACKGROUND_CONTEXT,
    );
    expect(modelRefused.isError).toBe(true);
    expect(modelRefused.output[0]?.text).toContain("`model`");

    const unattendedRefused = await start.execute(
      { command: ["bash", "-lc", "claude"], unattended: true },
      api as never,
      BACKGROUND_CONTEXT,
    );
    expect(unattendedRefused.isError).toBe(true);
    expect(unattendedRefused.output[0]?.text).toContain("`unattended`");
    expect(doc.panes).toEqual([]);

    // Adapted harness (`pi`) accepts model, unattended, brief; names provider and presets session id.
    const piRes = await start.execute(
      {
        command: ["pi"],
        model: "anthropic/claude-opus-5-5:high",
        unattended: true,
        brief: "Check README.",
      },
      api as never,
      BACKGROUND_CONTEXT,
    );
    expect(piRes.isError).toBeUndefined();
    expect(piRes.output[0]?.text).toContain("Provider: the model pi runs (where the brief goes).");
    expect(piRes.output[0]?.text).toContain("--approve (trusts project-local files for this run)");
    expect(doc.panes).toHaveLength(1);
    expect(doc.panes[0]?.command).toEqual([
      "pi",
      "--model",
      "anthropic/claude-opus-5-5:high",
      "--approve",
    ]);
    expect(doc.panes[0]?.conversationId).toMatch(
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i,
    );
    if (doc.panes[0]?.dir) rmSync(doc.panes[0].dir, { recursive: true, force: true });
  });

  test("rex_send clears stale lastStatus, lastAnswer, and lastDurationMs across plain, wait, and report sends", async () => {
    const stalePane = (): Pane => ({
      ...pane("pane-1"),
      command: ["agy"],
      lastStatus: { state: "done", msg: "Fixed bug" },
      lastAnswer: "Old answer",
      lastDurationMs: 12_000,
    });
    const makeApi = (doc: Doc): Record<string, unknown> => ({
      env: { cwd: dir },
      conversationId: 1,
      snapshot: async () => doc,
      commit: async (change: (tx: unknown) => unknown) =>
        change({ doc: async () => doc, createTask: async () => 99 }),
      getTask: async () => undefined,
    });

    // 1. Plain send (e.g., answering a prompt) clears saved turn state; when the pane later ends
    // with `idle` (agy's normal quit status), it renders `Ended · exit 0` (or `Ended` after a
    // restart), not stale `Ended · Trust this folder?`.
    const plainDoc: Doc = {
      rexSession: "session:s1",
      panes: [
        {
          ...stalePane(),
          lastStatus: { state: "blocked", msg: "Trust this folder?" },
        },
      ],
    };
    const plainRes = await send.execute(
      { pane: "pane-1", text: "yes" },
      makeApi(plainDoc) as never,
      BACKGROUND_CONTEXT,
    );
    expect(plainRes.isError).toBeUndefined();
    expect(plainDoc.panes[0]!.lastStatus).toBeUndefined();
    expect(plainDoc.panes[0]!.lastAnswer).toBeUndefined();
    expect(plainDoc.panes[0]!.lastDurationMs).toBeUndefined();
    const endedAfterPlain = paneRow({
      pane: { ...plainDoc.panes[0]!, endedAt: NOW },
      status: { open: false, exitCode: 0, records: { "": { state: "idle" } } },
    }) as { status?: unknown; detail?: { id: string }[] };
    expect(endedAfterPlain.status).toEqual({ text: "Ended · exit 0", tone: "success" });
    expect(endedAfterPlain.detail?.map((entry) => entry.id) ?? []).not.toContain("pane-1.result");
    const restartedAfterPlain = paneRow({
      pane: { ...plainDoc.panes[0]!, endedAt: NOW },
    }) as { status?: unknown };
    expect(restartedAfterPlain.status).toEqual({ text: "Ended", tone: "secondary" });

    // 2. `wait: true` send clears saved turn state once text is typed; a subsequent idle exit
    // shows `Ended · exit 1` / `Ended` (not the previous turn's `Done · Fixed bug`).
    const waitDoc: Doc = { rexSession: "session:s1", panes: [stalePane()] };
    const waitRes = await send.execute(
      { pane: "pane-1", text: "next task", wait: true, timeout: 1 },
      makeApi(waitDoc) as never,
      BACKGROUND_CONTEXT,
    );
    expect(waitRes.isError).toBeUndefined();
    expect(waitDoc.panes[0]!.lastStatus).toBeUndefined();
    expect(waitDoc.panes[0]!.lastAnswer).toBeUndefined();
    expect(waitDoc.panes[0]!.lastDurationMs).toBeUndefined();
    const endedAfterWait = paneRow({
      pane: { ...waitDoc.panes[0]!, endedAt: NOW },
      status: { open: false, exitCode: 1, records: { "": { state: "idle" } } },
    }) as { status?: unknown };
    expect(endedAfterWait.status).toEqual({ text: "Ended · exit 1", tone: "danger" });
    const restartedAfterWait = paneRow({
      pane: { ...waitDoc.panes[0]!, endedAt: NOW },
    }) as { status?: unknown };
    expect(restartedAfterWait.status).toEqual({ text: "Ended", tone: "secondary" });

    // 3. `report: true` send clears saved turn state in the same commit that records `pane.report`.
    const reportDoc: Doc = { rexSession: "session:s1", panes: [stalePane()] };
    const reportRes = await send.execute(
      { pane: "pane-1", text: "run checks", report: true, timeout: 60 },
      makeApi(reportDoc) as never,
      BACKGROUND_CONTEXT,
    );
    expect(reportRes.isError).toBeUndefined();
    expect(reportDoc.panes[0]!.report?.task).toBe(99);
    expect(reportDoc.panes[0]!.lastStatus).toBeUndefined();
    expect(reportDoc.panes[0]!.lastAnswer).toBeUndefined();
    expect(reportDoc.panes[0]!.lastDurationMs).toBeUndefined();

    // 4. Send to an already-ended pane fails without clearing the saved turn state.
    writeFileSync(join(dir, "gone.block:pane-1"), "");
    const endedDoc: Doc = { rexSession: "session:s1", panes: [stalePane()] };
    const failedRes = await send.execute(
      { pane: "pane-1", text: "too late" },
      makeApi(endedDoc) as never,
      BACKGROUND_CONTEXT,
    );
    expect(failedRes.isError).toBe(true);
    expect(endedDoc.panes[0]!.lastStatus).toEqual({ state: "done", msg: "Fixed bug" });
    expect(endedDoc.panes[0]!.lastAnswer).toBe("Old answer");
    expect(endedDoc.panes[0]!.lastDurationMs).toBe(12_000);
  });

  test("Remove deletes the pane's oppi-rex-* folder when the pane leaves the list", async () => {
    const paneDir = mkdtempSync(join(tmpdir(), "oppi-rex-"));
    writeFileSync(join(paneDir, "brief.md"), "hello");
    const p: Pane = { ...pane("pane-1"), dir: paneDir };
    const doc: Doc = { panes: [p] };
    const state: PanesState = { panes: [{ pane: p, status: ENDED }] };
    await run("remove", "pane-1", state, chatAt(doc));
    expect(doc.panes).toEqual([]);
    expect(existsSync(paneDir)).toBe(false);
  });
});
