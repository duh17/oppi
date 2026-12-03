import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { BACKGROUND_CONTEXT, type ViewAt, type ViewConversation } from "oppi/v1";

import {
  ENDED_KEPT,
  ENDED_KEPT_MS,
  paneRow,
  panesPage,
  panesView,
  start,
  tidy,
  type PaneState,
  type PanesState,
} from "./server.ts";
import type { BlockStatus } from "./status.ts";

// A fake `rex` on PATH: `block close <block>` appends the block to `closed`, answers "not found"
// (exit 3) for a block with a gone.<block> file, and fails for one with a broken.<block> file;
// `run` opens block:new.
const FAKE_REX = `#!/bin/sh
dir="$FAKE_REX_DIR"
while [ $# -gt 0 ]; do case "$1" in --autostart=*) shift;; --timeout) shift 2;; *) break;; esac; done
if [ "$1" = "run" ]; then echo '{"block_ids":["block:new"]}'; exit 0; fi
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

  test("subtitles a wrapped command with its program and directory, the command in its detail", () => {
    const command = ["bash", "-lc", 'cd ~/workspace/oppi && agy --model m -i "$(cat /tmp/b)"'];
    const row = paneRow({
      pane: { ...pane("pane-1"), name: "agy-neon", command, cwd: "/tmp" },
      status: OPEN,
    }) as Record<string, unknown>;
    expect(row.subtitle).toBe("agy · ~/workspace/oppi");
    expect(row.detail).toEqual([
      {
        kind: "text",
        id: "pane-1.command",
        text: `bash -lc 'cd ~/workspace/oppi && agy --model m -i "$(cat /tmp/b)"'`,
        mono: true,
        selectable: true,
        style: "footnote",
      },
      {
        kind: "value",
        id: "pane-1.cwd",
        label: "Directory",
        value: "~/workspace/oppi",
        mono: true,
      },
    ]);
    // A title that already names the program leaves it out.
    const plain = paneRow({ pane: { ...pane("claude"), cwd: "/srv/app" }, status: OPEN });
    expect((plain as Record<string, unknown>).subtitle).toBe("/srv/app");
  });
});
