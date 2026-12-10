import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { parseTranscript, readTranscript, readTurnAnswer, transcriptPath } from "./transcript.ts";

const SAMPLE = readFileSync(join(import.meta.dir, "testdata/agy-transcript.jsonl"), "utf8");
const CONV_ID = "e69d9e29-4c83-4d96-8595-3ef65875a955";

describe("transcript", () => {
  let home: string;

  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "oppi-rex-transcript-"));
  });

  afterEach(() => {
    rmSync(home, { recursive: true, force: true });
  });

  function writeConvTranscript(id: string, content: string): string {
    const logs = join(home, ".gemini", "antigravity-cli", "brain", id, ".system_generated", "logs");
    mkdirSync(logs, { recursive: true });
    const file = join(logs, "transcript.jsonl");
    writeFileSync(file, content);
    return file;
  }

  test("parses turns, strips USER_REQUEST, extracts toolSummary, and excludes thinking/args/tool output", () => {
    const parsed = parseTranscript(SAMPLE);
    expect(parsed.partial).toBe(false);
    expect(parsed.turns).toHaveLength(2);

    const [first, second] = parsed.turns;
    expect(first!.prompt).toBe(
      "Count the .ts files directly inside server/plugins/rex-panes (not subfolders) and reply with only the number and their names on one line.",
    );
    expect(first!.tools).toEqual([
      { name: "run_command", summary: "List top-level TypeScript files" },
      { name: "run_command", summary: "Check directory contents" },
    ]);
    expect(first!.answer).toBe(
      "11: command.test.ts, command.ts, harness.test.ts, harness.ts, marks.ts, rex.ts, server.ts, status.test.ts, status.ts, turn.ts, view.test.ts",
    );
    expect(first!.inputTokens).toBe(12376 + 2571 + 2724);
    expect(first!.cacheReadTokens).toBe(10153 + 10675);
    expect(first!.outputTokens).toBe(165 + 84 + 665);

    expect(second!.prompt).toBe("Read BRIEF.md and do it.");
    expect(second!.tools).toEqual([{ name: "read_file" }, { name: "read_file" }]);
    expect(second!.answer).toBe("rex-panes\n5\nfinished");

    // Privacy: output must never contain thinking, raw tool arguments, or GENERIC tool output.
    const serialized = JSON.stringify(parsed);
    expect(serialized).not.toContain("Target directory evaluation");
    expect(serialized).not.toContain("CommandLine");
    expect(serialized).not.toContain("find server/plugins/rex-panes");
    expect(serialized).not.toContain("workspace/scratch");
    expect(serialized).not.toContain("Command exited with code 0");
    expect(serialized).not.toContain("USER_REQUEST");
    expect(serialized).not.toContain("ADDITIONAL_METADATA");
  });

  test("skips a partial last line and flags partial: true", () => {
    const truncated = `${SAMPLE.trim()}\n{"step_index":12,"source":"MODEL","type":"PLANNER_RESPO`;
    const parsed = parseTranscript(truncated);
    expect(parsed.partial).toBe(true);
    expect(parsed.turns).toHaveLength(2);
    expect(parsed.turns[1]!.answer).toBe("rex-panes\n5\nfinished");
  });

  test("validates UUID shape, blocks traversal and symlink escape, handles missing file", () => {
    expect(transcriptPath("../escape", home)).toBeUndefined();
    expect(transcriptPath("not-a-uuid", home)).toBeUndefined();
    expect(readTranscript(CONV_ID, home)).toBeUndefined();

    // Symlink escaping outside brain/ is refused.
    const outside = join(home, "outside.jsonl");
    writeFileSync(outside, SAMPLE);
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
    symlinkSync(outside, join(logs, "transcript.jsonl"));
    expect(readTranscript(CONV_ID, home)).toBeUndefined();
  });

  test("readTurnAnswer returns the answer for a matching turn, retries a partial write, and rejects stale turns", async () => {
    const file = writeConvTranscript(CONV_ID, SAMPLE);
    const turn2Start = Date.parse("2026-12-10T02:02:00Z");

    // Even when `since` is 500 ms inside the same second as 1 s-granularity `created_at`, it matches.
    expect(
      await readTurnAnswer(CONV_ID, turn2Start + 500, { home, retryMs: 50, pollMs: 10 }),
    ).toEqual({ text: "rex-panes\n5\nfinished", cut: false });

    // Stale turn (last USER_INPUT older than `since`, e.g. after `/clear`): returns undefined.
    expect(
      await readTurnAnswer(CONV_ID, turn2Start + 60_000, { home, retryMs: 50, pollMs: 10 }),
    ).toBeUndefined();

    // Partial last line that finishes writing within the retry window is read completely.
    const lines = SAMPLE.trim().split("\n");
    const lastLine = lines.pop()!;
    writeFileSync(file, `${lines.join("\n")}\n${lastLine.slice(0, 30)}`);
    setTimeout(() => writeFileSync(file, SAMPLE), 40);
    expect(await readTurnAnswer(CONV_ID, turn2Start, { home, retryMs: 500, pollMs: 15 })).toEqual({
      text: "rex-panes\n5\nfinished",
      cut: false,
    });
  });

  test("reads only transcript.jsonl, records promptCut/answerCut flags, and strips compact truncation cleanly", async () => {
    const compactLines = [
      JSON.stringify({
        step_index: 0,
        type: "USER_INPUT",
        created_at: "2026-12-10T02:02:00Z",
        truncated_fields: ["content"],
        content: "<USER_REQUEST>\nInspect every module across rex-panes carefully...",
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
      JSON.stringify({
        step_index: 2,
        type: "USER_INPUT",
        created_at: "2026-12-10T02:03:00Z",
        content: "<USER_REQUEST>\nOne line follow-up\n</USER_REQUEST>",
      }),
      JSON.stringify({
        step_index: 3,
        type: "PLANNER_RESPONSE",
        created_at: "2026-12-10T02:03:05Z",
        model: "gemini-4-neon-high",
        input_tokens: 100,
        cache_read_tokens: 0,
        output_tokens: 50,
        content: "Single paragraph cut mid-wor<truncated 500 bytes>joined",
      }),
    ].join("\n");

    const file = writeConvTranscript(CONV_ID, compactLines);
    // Even if a sibling transcript_full.jsonl exists, readTranscript must never read it.
    writeFileSync(
      join(file, "..", "transcript_full.jsonl"),
      JSON.stringify({
        step_index: 1,
        type: "PLANNER_RESPONSE",
        content: "MUST NEVER BE READ FROM FULL FILE",
      }),
    );

    const parsed = readTranscript(CONV_ID, home);
    expect(parsed?.turns).toHaveLength(2);
    // Turn 1 prompt flagged via truncated_fields records promptCut and ends cleanly with "…".
    expect(parsed?.turns[0]?.prompt).toBe("Inspect every module across rex-panes…");
    expect(parsed?.turns[0]?.promptCut).toBe(true);
    // Turn 1 multi-paragraph answer records answerCut and keeps complete blocks before the marker.
    expect(parsed?.turns[0]?.answer).toBe("First complete paragraph.\n\n…");
    expect(parsed?.turns[0]?.answerCut).toBe(true);
    expect(parsed?.turns[0]?.answer).not.toContain("<truncated");
    expect(parsed?.turns[0]?.answer).not.toContain("comdetails");
    expect(parsed?.turns[0]?.answer).not.toContain("MUST NEVER BE READ");
    // Turn 2 uncut prompt has no promptCut; cut answer sets answerCut without joining words.
    expect(parsed?.turns[1]?.promptCut).toBeUndefined();
    expect(parsed?.turns[1]?.answer).toBe("Single paragraph cut…");
    expect(parsed?.turns[1]?.answerCut).toBe(true);
    expect(parsed?.turns[1]?.answer).not.toContain("<truncated");
    expect(parsed?.turns[1]?.answer).not.toContain("worjoined");

    // readTurnAnswer surfaces `cut: true` for the truncated turn.
    expect(
      await readTurnAnswer(CONV_ID, Date.parse("2026-12-10T02:03:00Z"), {
        home,
        retryMs: 50,
        pollMs: 10,
      }),
    ).toEqual({ text: "Single paragraph cut…", cut: true });
  });

  test("an answer that quotes the truncation marker is whole when truncated_fields says so", () => {
    const quoted =
      "agy marks cuts as `<truncated N bytes>`, e.g. <truncated 12 bytes> in a line.\n\nDone.";
    writeConvTranscript(
      CONV_ID,
      [
        JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          created_at: "2026-12-10T02:02:00Z",
          content: "<USER_REQUEST>\nExplain the marker\n</USER_REQUEST>",
        }),
        JSON.stringify({
          step_index: 1,
          type: "PLANNER_RESPONSE",
          created_at: "2026-12-10T02:02:09Z",
          truncated_fields: [],
          content: quoted,
        }),
      ].join("\n"),
    );

    const turn = readTranscript(CONV_ID, home)?.turns[0];
    expect(turn?.answer).toBe(quoted);
    expect(turn?.answerCut).toBeUndefined();
  });
});
