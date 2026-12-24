import { describe, expect, it, vi } from "vitest";
import type { TraceEvent } from "../src/trace.js";
import { computeDiffLines } from "../src/shared/diff-core.js";
import {
  collectFileMutations,
  type FileMutation,
  reconstructBaselineFromCurrent,
  sessionFileDiff,
} from "../src/shared/trace-file-mutations.js";

describe("overall-diff helpers", () => {
  it("collects edit/write mutations for the requested path", () => {
    const trace: TraceEvent[] = [
      {
        id: "tc-read",
        type: "toolCall",
        timestamp: "2026-02-11T01:00:00.000Z",
        tool: "read",
        args: { path: "file.txt" },
      },
      {
        id: "tc-edit",
        type: "toolCall",
        timestamp: "2026-02-11T01:00:01.000Z",
        tool: "edit",
        args: { path: "file.txt", oldText: "A", newText: "B" },
      },
      {
        id: "tc-write-other",
        type: "toolCall",
        timestamp: "2026-02-11T01:00:02.000Z",
        tool: "write",
        args: { path: "other.txt", content: "x" },
      },
      {
        id: "tc-write",
        type: "toolCall",
        timestamp: "2026-02-11T01:00:03.000Z",
        tool: "functions.write",
        args: { path: "file.txt", content: "C" },
      },
    ];

    expect(collectFileMutations(trace, "file.txt")).toEqual([
      { id: "tc-edit", kind: "edit", oldText: "A", newText: "B" },
      { id: "tc-write", kind: "write", content: "C" },
    ]);
  });

  it("collects codex patch edit mutations for the requested path", () => {
    const trace: TraceEvent[] = [
      {
        id: "tc-patch",
        type: "toolCall",
        timestamp: "2026-02-11T01:00:01.000Z",
        tool: "edit",
        args: {
          patch: [
            "*** Begin Patch",
            "*** Update File: file.txt",
            "@@",
            "before",
            "-old",
            "+new",
            "after",
            "*** Update File: other.txt",
            "@@",
            "-no",
            "+yes",
            "*** End Patch",
          ].join("\n"),
        },
      },
    ];

    expect(collectFileMutations(trace, "file.txt")).toEqual([
      {
        id: "tc-patch",
        kind: "edit",
        oldText: "before\nold\nafter",
        newText: "before\nnew\nafter",
      },
    ]);
  });

  it("returns empty list for non-toolCall events", () => {
    const trace: TraceEvent[] = [
      {
        id: "u1",
        type: "user",
        timestamp: "2026-02-11T01:00:00.000Z",
        text: "hello",
      },
      {
        id: "a1",
        type: "assistant",
        timestamp: "2026-02-11T01:00:01.000Z",
        text: "world",
      },
    ];

    expect(collectFileMutations(trace, "file.txt")).toEqual([]);
  });

  it("computes line-by-line diff output", () => {
    expect(computeDiffLines("A\nB\nC", "A\nX\nC")).toEqual([
      { kind: "context", text: "A" },
      { kind: "removed", text: "B" },
      { kind: "added", text: "X" },
      { kind: "context", text: "C" },
    ]);
  });

  it("handles repeated blocks deterministically", () => {
    const oldText = ["header", "dup", "dup", "tail"].join("\n");
    const newText = ["header", "dup", "changed", "tail"].join("\n");

    expect(computeDiffLines(oldText, newText)).toEqual([
      { kind: "context", text: "header" },
      { kind: "context", text: "dup" },
      { kind: "removed", text: "dup" },
      { kind: "added", text: "changed" },
      { kind: "context", text: "tail" },
    ]);
  });

  it("represents moved lines as remove+add for reviewer clarity", () => {
    const oldText = ["A", "B", "C", "D"].join("\n");
    const newText = ["A", "C", "B", "D"].join("\n");

    const diff = computeDiffLines(oldText, newText);

    expect(diff.some((line) => line.kind === "context" && line.text === "A")).toBe(true);
    expect(diff.some((line) => line.kind === "context" && line.text === "D")).toBe(true);
    expect(diff.some((line) => line.kind === "removed" && line.text === "B")).toBe(true);
    expect(diff.some((line) => line.kind === "added" && line.text === "B")).toBe(true);
  });

  it("handles large inputs without dropping line information", () => {
    const oldLines = Array.from({ length: 2500 }, (_, i) => `line-${i}`);
    const newLines = [...oldLines];
    newLines[1250] = "line-1250-updated";

    const diff = computeDiffLines(oldLines.join("\n"), newLines.join("\n"));

    expect(diff.some((line) => line.kind === "removed" && line.text === "line-1250")).toBe(true);
    expect(diff.some((line) => line.kind === "added" && line.text === "line-1250-updated")).toBe(
      true,
    );
  });
});

describe("rebuilding a file's old text", () => {
  const edits = (texts: [oldText: string, newText: string][]): FileMutation[] =>
    texts.map(([oldText, newText], index) => ({
      id: `call-${index}`,
      kind: "edit",
      oldText,
      newText,
    }));
  const MB = 1024 * 1024;

  it("undoes each edit where its text first stands, from the last back", () => {
    let state = 7;
    const random = (below: number) => {
      state = (state * 1103515245 + 12345) & 0x7fffffff;
      return (state >> 8) % below;
    };
    const word = (most: number) =>
      Array.from({ length: random(most) }, () => "ab\n"[random(3)]).join("");
    for (let round = 0; round < 500; round += 1) {
      const current = word(200);
      const mutations = edits(Array.from({ length: 5 }, () => [word(12), word(12)]));
      let plain = current;
      for (const { oldText, newText } of mutations.toReversed() as {
        oldText: string;
        newText: string;
      }[]) {
        const at = newText ? plain.indexOf(newText) : -1;
        if (at >= 0) plain = plain.slice(0, at) + oldText + plain.slice(at + newText.length);
      }
      expect(reconstructBaselineFromCurrent(current, mutations, MB)).toBe(plain);
    }
  });

  it("finds a text wherever it stands in a file searched in steps", () => {
    const text = `${"wanted ".repeat(10_000)}end`;
    for (const before of [0, 1, 142, 143, 999, 100_000]) {
      const whole = (middle: string) => `${"x".repeat(before)}${middle}${"y".repeat(500)}`;
      expect(reconstructBaselineFromCurrent(whole(text), edits([["old", text]]), MB)).toBe(
        whole("old"),
      );
    }
  });

  it("gives up on texts that take too long", () => {
    const mutations = edits([
      ["one", "two"],
      ["two", "three"],
    ]);
    expect(reconstructBaselineFromCurrent("three", mutations, MB)).toBe("one");
    // By a clock of its own: how long a real text takes depends on the computer.
    let now = 0;
    const clock = vi.spyOn(performance, "now").mockImplementation(() => (now += 400));
    try {
      expect(reconstructBaselineFromCurrent("three", mutations, MB)).toBeNull();
    } finally {
      clock.mockRestore();
    }
  });

  it("gives up on an old text past the limit instead of building it", () => {
    const mutations = edits(Array.from({ length: 30 }, () => [`${"o".repeat(100_000)}n`, "n"]));
    const args = { workspaceId: "w", sessionId: "s", path: "a.txt", mutations, currentText: "n" };
    expect(sessionFileDiff({ ...args, maxText: MB })).toBeNull();
    expect(sessionFileDiff({ ...args, maxText: 4 * MB })?.removedLines).toBe(1);
  });
});
