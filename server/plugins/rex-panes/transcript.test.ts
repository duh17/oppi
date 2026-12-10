import { afterEach, beforeEach, describe, expect, spyOn, test } from "bun:test";
import {
  appendFileSync,
  chmodSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { adapterFor } from "./adapters.ts";
import {
  claudeCwdSlug,
  claudeTranscriptPath,
  parseClaudeTranscript,
  parsePiTranscript,
  parseTranscript,
  piCwdSlug,
  piTranscriptPath,
  readClaudeTranscript,
  readPiTranscript,
  readTranscript,
  readTurnAnswer,
  transcriptPath,
} from "./transcript.ts";

const SAMPLE = readFileSync(join(import.meta.dir, "testdata/agy-transcript.jsonl"), "utf8");
const CLAUDE_SAMPLE = readFileSync(
  join(import.meta.dir, "testdata/claude-transcript.jsonl"),
  "utf8",
);
const PI_SAMPLE = readFileSync(join(import.meta.dir, "testdata/pi-transcript.jsonl"), "utf8");
const CONV_ID = "e69d9e29-4c83-4d96-8595-3ef65875a955";
const CLAUDE_ID = "11111111-2222-4333-8444-555555555555";
const PI_ID = "22222222-3333-4444-8555-666666666666";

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

  test("claude: parses user prompts and final assistant text only (no thinking, tool calls, tool results, or sidechains)", () => {
    const parsed = parseClaudeTranscript(CLAUDE_SAMPLE);
    expect(parsed.partial).toBe(false);
    expect(parsed.turns).toHaveLength(2);

    const [first, second] = parsed.turns;
    expect(first!.prompt).toBe("Check the README and summarize it.");
    expect(first!.tools).toEqual([]);
    expect(first!.answer).toBe("README covers adapters and tests.");
    expect(first!.model).toBe("claude-opus-5-5");
    expect(first!.inputTokens).toBe(10 + 500 + 15);
    expect(first!.cacheReadTokens).toBe(1000 + 1500);
    expect(first!.outputTokens).toBe(40 + 12);

    expect(second!.prompt).toBe("Reply with the word ok.");
    expect(second!.tools).toEqual([]);
    expect(second!.answer).toBe("ok");

    // Privacy & filtering: no thinking, interim tool-use text, tool inputs, tool results, hook
    // stdout/feedback, compact summaries, meta/command/bash wrappers, or sidechains.
    const serialized = JSON.stringify(parsed);
    expect(serialized).not.toContain("SECRET_CLAUDE_THINKING");
    expect(serialized).not.toContain("SECRET_CLAUDE_TOOL_RESULT");
    expect(serialized).not.toContain("Let me read the README first.");
    expect(serialized).not.toContain("README.md");
    expect(serialized).not.toContain("toolu_01");
    expect(serialized).not.toContain("hook secret output");
    expect(serialized).not.toContain("COMPACT_SUMMARY_MUST_NOT_APPEAR");
    expect(serialized).not.toContain("META_MESSAGE_MUST_NOT_APPEAR");
    expect(serialized).not.toContain("LOCAL_COMMAND_MUST_NOT_APPEAR");
    expect(serialized).not.toContain("COMMAND_TAG_MUST_NOT_APPEAR");
    expect(serialized).not.toContain("BASH_INPUT_MUST_NOT_APPEAR");
    expect(serialized).not.toContain("HOOK_FEEDBACK_MUST_NOT_APPEAR");
    expect(serialized).not.toContain("SIDECHAIN_");
    expect(first!.answerTerminal).toBe(true);
    expect(second!.answerTerminal).toBe(true);

    // Partial last line is skipped and flagged.
    const partial = parseClaudeTranscript(`${CLAUDE_SAMPLE.trim()}\n{"type":"assistant","bad`);
    expect(partial.partial).toBe(true);
    expect(partial.turns).toHaveLength(2);
    expect(partial.turns[1]!.answer).toBe("ok");
  });

  test("claude: resolves CLAUDE_CONFIG_DIR / ~/.claude slug, rejects traversal/symlinks, retries and rejects stale turns", async () => {
    expect(claudeCwdSlug("/private/tmp/oppi-fixture/sub.dir_1")).toBe(
      "-private-tmp-oppi-fixture-sub-dir-1",
    );
    expect(claudeTranscriptPath("../escape", "/tmp/work", { home })).toBeUndefined();
    expect(claudeTranscriptPath(CLAUDE_ID, undefined, { home })).toBeUndefined();

    const workDir = join(home, "work", "sub.dir_1");
    mkdirSync(workDir, { recursive: true });
    const realWorkDir = realpathSync(workDir);
    const claudeDir = join(home, "custom-claude");
    const projectDir = join(claudeDir, "projects", claudeCwdSlug(realWorkDir));
    mkdirSync(projectDir, { recursive: true });
    const file = join(projectDir, `${CLAUDE_ID}.jsonl`);
    writeFileSync(file, CLAUDE_SAMPLE);

    // Works through adapter.transcript with CLAUDE_CONFIG_DIR override.
    const reader = adapterFor(["claude"])!.transcript!(CLAUDE_ID, workDir, {
      claudeConfigDir: claudeDir,
    });
    expect(reader.read()?.turns).toHaveLength(2);
    const turn2Start = Date.parse("2026-12-10T15:26:00.000Z");
    expect(await reader.readAnswer(turn2Start, { retryMs: 50, pollMs: 10 })).toEqual({
      text: "ok",
      cut: false,
    });
    expect(
      await reader.readAnswer(turn2Start + 60_000, { retryMs: 50, pollMs: 10 }),
    ).toBeUndefined();

    // Still resolves transcript even after the worktree directory is deleted.
    rmSync(workDir, { recursive: true, force: true });
    expect(
      readClaudeTranscript(CLAUDE_ID, workDir, { claudeConfigDir: claudeDir })?.turns,
    ).toHaveLength(2);

    // Symlink escaping outside projects/ is refused.
    const outside = join(home, "outside-claude.jsonl");
    writeFileSync(outside, CLAUDE_SAMPLE);
    const escapeId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    symlinkSync(outside, join(projectDir, `${escapeId}.jsonl`));
    expect(readClaudeTranscript(escapeId, workDir, { claudeConfigDir: claudeDir })).toBeUndefined();
  });

  test("pi: parses user prompts and final assistant text only (no system, thinking, tool calls, or tool results)", () => {
    const parsed = parsePiTranscript(PI_SAMPLE);
    expect(parsed.partial).toBe(false);
    expect(parsed.turns).toHaveLength(2);

    const [first, second] = parsed.turns;
    expect(first!.prompt).toBe("Check the package name.");
    expect(first!.tools).toEqual([]);
    expect(first!.answer).toBe("The package name is rex-panes.");
    expect(first!.model).toBe("claude-opus-5-5");
    expect(first!.inputTokens).toBe(10 + 500 + 5);
    expect(first!.cacheReadTokens).toBe(100 + 600);
    expect(first!.outputTokens).toBe(25 + 8);

    expect(second!.prompt).toBe("Reply with the word ok.");
    expect(second!.tools).toEqual([]);
    expect(second!.answer).toBe("ok");

    // Privacy: no system prompt, thinking, interim tool-call text, tool args, or tool results.
    const serialized = JSON.stringify(parsed);
    expect(serialized).not.toContain("SECRET_PI_SYSTEM_PROMPT");
    expect(serialized).not.toContain("SECRET_PI_THINKING");
    expect(serialized).not.toContain("SECRET_PI_TOOL_RESULT");
    expect(serialized).not.toContain("Reading package.json now.");
    expect(serialized).not.toContain("package.json");
    expect(serialized).not.toContain("call_1");

    // Partial last line is skipped and flagged.
    const partial = parsePiTranscript(`${PI_SAMPLE.trim()}\n{"type":"message","bad`);
    expect(partial.partial).toBe(true);
    expect(partial.turns).toHaveLength(2);
    expect(partial.turns[1]!.answer).toBe("ok");
  });

  test("pi: resolves PI_CODING_AGENT_DIR slug, opens exact <id>.jsonl without listing folder, blocks symlinks, retries and rejects stale turns", async () => {
    expect(piCwdSlug("/private/tmp/oppi-fixture/sub.dir_1")).toBe(
      "--private-tmp-oppi-fixture-sub.dir_1--",
    );
    expect(piTranscriptPath("../escape", "/tmp/work", { home })).toBeUndefined();
    expect(piTranscriptPath(PI_ID, undefined, { home })).toBeUndefined();

    const workDir = join(home, "pi-work", "sub.dir_1");
    mkdirSync(workDir, { recursive: true });
    const realWorkDir = realpathSync(workDir);
    const piAgentDir = join(home, "custom-pi");
    const sessionDir = join(piAgentDir, "sessions", piCwdSlug(realWorkDir));
    mkdirSync(sessionDir, { recursive: true });
    // Put another conversation file in the same folder: must never be opened or listed.
    writeFileSync(
      join(sessionDir, "2026-12-10T15-00-00-000Z_99999999-9999-4999-8999-999999999999.jsonl"),
      JSON.stringify({
        type: "message",
        timestamp: "2026-12-10T15:26:00.000Z",
        message: { role: "user", content: "OTHER_CONVERSATION_SECRET" },
      }),
    );
    const file = join(sessionDir, `${PI_ID}.jsonl`);
    writeFileSync(file, PI_SAMPLE);

    expect(piTranscriptPath(PI_ID, workDir, { piAgentDir })).toBe(file);

    // Execute-only folder (no read/list permission): reading the exact file still succeeds,
    // proving pi never calls readdirSync on the sessions folder.
    chmodSync(sessionDir, 0o100);
    let parsed: ReturnType<typeof readPiTranscript>;
    const reader = adapterFor(["pi"])!.transcript!(PI_ID, workDir, { piAgentDir });
    try {
      parsed = reader.read();
    } finally {
      chmodSync(sessionDir, 0o700);
    }
    expect(parsed?.turns).toHaveLength(2);
    expect(JSON.stringify(parsed)).not.toContain("OTHER_CONVERSATION_SECRET");

    const turn2Start = Date.parse("2026-12-10T15:26:00.000Z");
    expect(await reader.readAnswer(turn2Start, { retryMs: 50, pollMs: 10 })).toEqual({
      text: "ok",
      cut: false,
    });
    expect(
      await reader.readAnswer(turn2Start + 60_000, { retryMs: 50, pollMs: 10 }),
    ).toBeUndefined();

    // Still resolves transcript even after the worktree directory is deleted.
    rmSync(workDir, { recursive: true, force: true });
    expect(readPiTranscript(PI_ID, workDir, { piAgentDir })?.turns).toHaveLength(2);

    // Symlink escaping outside sessions/ is refused.
    const outside = join(home, "outside-pi.jsonl");
    writeFileSync(outside, PI_SAMPLE);
    const escapeId = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff";
    symlinkSync(outside, join(sessionDir, `${escapeId}.jsonl`));
    expect(readPiTranscript(escapeId, workDir, { piAgentDir })).toBeUndefined();
  });

  test("pi: follows parentId tree from newest entry so branched sessions show only the active branch", () => {
    const branched = [
      JSON.stringify({ type: "session", version: 3, id: PI_ID, timestamp: "2026-12-10T15:00:00Z" }),
      JSON.stringify({
        type: "message",
        id: "u1",
        parentId: null,
        timestamp: "2026-12-10T15:00:01Z",
        message: { role: "user", content: [{ type: "text", text: "Root prompt" }] },
      }),
      JSON.stringify({
        type: "message",
        id: "a1",
        parentId: "u1",
        timestamp: "2026-12-10T15:00:02Z",
        message: {
          role: "assistant",
          stopReason: "stop",
          content: [{ type: "text", text: "Root answer" }],
        },
      }),
      // Abandoned branch off a1
      JSON.stringify({
        type: "message",
        id: "u2-abandoned",
        parentId: "a1",
        timestamp: "2026-12-10T15:01:00Z",
        message: { role: "user", content: [{ type: "text", text: "ABANDONED_BRANCH_PROMPT" }] },
      }),
      JSON.stringify({
        type: "message",
        id: "a2-abandoned",
        parentId: "u2-abandoned",
        timestamp: "2026-12-10T15:01:05Z",
        message: {
          role: "assistant",
          stopReason: "stop",
          content: [{ type: "text", text: "ABANDONED_BRANCH_ANSWER" }],
        },
      }),
      // Active branch forked back from a1 (newest entry)
      JSON.stringify({
        type: "message",
        id: "u2-active",
        parentId: "a1",
        timestamp: "2026-12-10T15:02:00Z",
        message: { role: "user", content: [{ type: "text", text: "Active branch prompt" }] },
      }),
      JSON.stringify({
        type: "message",
        id: "a2-active",
        parentId: "u2-active",
        timestamp: "2026-12-10T15:02:05Z",
        message: {
          role: "assistant",
          stopReason: "stop",
          content: [{ type: "text", text: "Active branch answer" }],
        },
      }),
    ].join("\n");

    const parsed = parsePiTranscript(branched);
    expect(parsed.turns).toHaveLength(2);
    expect(parsed.turns[0]!.prompt).toBe("Root prompt");
    expect(parsed.turns[0]!.answer).toBe("Root answer");
    expect(parsed.turns[1]!.prompt).toBe("Active branch prompt");
    expect(parsed.turns[1]!.answer).toBe("Active branch answer");
    expect(parsed.turns[1]!.answerTerminal).toBe(true);
    const serialized = JSON.stringify(parsed);
    expect(serialized).not.toContain("ABANDONED_BRANCH_PROMPT");
    expect(serialized).not.toContain("ABANDONED_BRANCH_ANSWER");
  });

  test("pi: honors --session-dir, --agent-dir, and PI_CODING_AGENT_SESSION_DIR", () => {
    const workDir = join(home, "custom-pi-cwd");
    mkdirSync(workDir, { recursive: true });
    const realWorkDir = realpathSync(workDir);

    // 1. `--session-dir` flag (stores <id>.jsonl directly inside the folder).
    const customSessions = join(home, "my-sessions");
    mkdirSync(customSessions, { recursive: true });
    writeFileSync(join(customSessions, `${PI_ID}.jsonl`), PI_SAMPLE);
    const readerByFlag = adapterFor(["pi"])!.transcript!(PI_ID, workDir, {
      launchArgv: ["pi", "--session-dir", customSessions],
    });
    expect(readerByFlag.read()?.turns).toHaveLength(2);

    // 2. `--agent-dir` flag (stores under <agentDir>/sessions/--<cwd-slug>--/).
    const customAgent = join(home, "my-agent");
    const agentSess = join(customAgent, "sessions", piCwdSlug(realWorkDir));
    mkdirSync(agentSess, { recursive: true });
    writeFileSync(join(agentSess, `${PI_ID}.jsonl`), PI_SAMPLE);
    const readerByAgentFlag = adapterFor(["pi"])!.transcript!(PI_ID, workDir, {
      launchArgv: ["pi", "--agent-dir", customAgent],
    });
    expect(readerByAgentFlag.read()?.turns).toHaveLength(2);

    // 3. `PI_CODING_AGENT_SESSION_DIR` env var.
    const prevSessDir = process.env.PI_CODING_AGENT_SESSION_DIR;
    process.env.PI_CODING_AGENT_SESSION_DIR = customSessions;
    try {
      expect(readPiTranscript(PI_ID, workDir)?.turns).toHaveLength(2);
    } finally {
      if (prevSessDir === undefined) delete process.env.PI_CODING_AGENT_SESSION_DIR;
      else process.env.PI_CODING_AGENT_SESSION_DIR = prevSessDir;
    }
  });

  test("pollTerminalAnswer requires terminal stop reason (end_turn / stop), ignores mid-turn tool text, and honors priorTurnCount", () => {
    const workDir = join(home, "poll-work");
    mkdirSync(workDir, { recursive: true });
    const realWorkDir = realpathSync(workDir);

    // Claude: mid-turn text + tool_use (not end_turn) must NOT end the turn; end_turn does.
    const claudeDir = join(home, "poll-claude");
    const claudeProj = join(claudeDir, "projects", claudeCwdSlug(realWorkDir));
    mkdirSync(claudeProj, { recursive: true });
    const claudeFile = join(claudeProj, `${CLAUDE_ID}.jsonl`);
    const since = Date.parse("2026-12-10T15:25:40.000Z");

    const claudeReader = adapterFor(["claude"])!.transcript!(CLAUDE_ID, workDir, {
      claudeConfigDir: claudeDir,
    });
    // Missing file -> undefined.
    expect(claudeReader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toBeUndefined();

    // Mid-turn text with stop_reason: null (streaming) or tool_use -> undefined.
    const step1 = [
      JSON.stringify({
        type: "user",
        timestamp: "2026-12-10T15:25:41.000Z",
        message: { role: "user", content: "Inspect files" },
      }),
      JSON.stringify({
        type: "assistant",
        timestamp: "2026-12-10T15:25:42.000Z",
        message: {
          id: "m1",
          role: "assistant",
          stop_reason: null,
          content: [{ type: "text", text: "Let me check..." }],
        },
      }),
    ].join("\n");
    writeFileSync(claudeFile, `${step1}\n`);
    expect(claudeReader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toBeUndefined();

    const step2 = JSON.stringify({
      type: "assistant",
      timestamp: "2026-12-10T15:25:42.500Z",
      message: {
        id: "m1",
        role: "assistant",
        stop_reason: "tool_use",
        content: [{ type: "tool_use", id: "t1", name: "Read", input: {} }],
      },
    });
    writeFileSync(claudeFile, `${step1}\n${step2}\n`);
    expect(claudeReader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toBeUndefined();

    // Final assistant message with stop_reason: "end_turn" -> ends turn!
    const step3 = JSON.stringify({
      type: "assistant",
      timestamp: "2026-12-10T15:25:44.000Z",
      message: {
        id: "m2",
        role: "assistant",
        stop_reason: "end_turn",
        content: [{ type: "text", text: "All done." }],
      },
    });
    writeFileSync(claudeFile, `${step1}\n${step2}\n${step3}\n`);
    expect(claudeReader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toEqual({
      text: "All done.",
      cut: false,
    });
    // On a follow-up turn (`priorTurnCount: 1`), turn 1's old end_turn must NOT end turn 2.
    expect(claudeReader.pollTerminalAnswer(since, { priorTurnCount: 1 })).toBeUndefined();

    // Pi: stopReason: "toolUse" does NOT end; stopReason: "stop" DOES end.
    const piDir = join(home, "poll-pi");
    const piSess = join(piDir, "sessions", piCwdSlug(realWorkDir));
    mkdirSync(piSess, { recursive: true });
    const piFile = join(piSess, `${PI_ID}.jsonl`);
    const piReader = adapterFor(["pi"])!.transcript!(PI_ID, workDir, { piAgentDir: piDir });
    const piStep1 = [
      JSON.stringify({ type: "session", version: 3, id: PI_ID, timestamp: "2026-12-10T15:25:40Z" }),
      JSON.stringify({
        type: "message",
        id: "u1",
        parentId: null,
        timestamp: "2026-12-10T15:25:41Z",
        message: { role: "user", content: [{ type: "text", text: "Check" }] },
      }),
      JSON.stringify({
        type: "message",
        id: "a1",
        parentId: "u1",
        timestamp: "2026-12-10T15:25:42Z",
        message: {
          role: "assistant",
          stopReason: "toolUse",
          content: [
            { type: "text", text: "Running tool..." },
            { type: "toolCall", id: "c1", name: "read", arguments: {} },
          ],
        },
      }),
    ].join("\n");
    writeFileSync(piFile, `${piStep1}\n`);
    expect(piReader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toBeUndefined();

    const piStep2 = JSON.stringify({
      type: "message",
      id: "a2",
      parentId: "a1",
      timestamp: "2026-12-10T15:25:44Z",
      message: {
        role: "assistant",
        stopReason: "stop",
        content: [{ type: "text", text: "Pi done." }],
      },
    });
    writeFileSync(piFile, `${piStep1}\n${piStep2}\n`);
    expect(piReader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toEqual({
      text: "Pi done.",
      cut: false,
    });
  });

  test("pollTerminalAnswer parses only newly appended lines, handles partial writes, and falls back on shrink or replace", () => {
    const workDir = join(home, "inc-work");
    mkdirSync(workDir, { recursive: true });
    const realWorkDir = realpathSync(workDir);
    const claudeDir = join(home, "inc-claude");
    const claudeProj = join(claudeDir, "projects", claudeCwdSlug(realWorkDir));
    mkdirSync(claudeProj, { recursive: true });
    const claudeFile = join(claudeProj, `${CLAUDE_ID}.jsonl`);
    const since = Date.parse("2026-12-10T15:25:40.000Z");

    const reader = adapterFor(["claude"])!.transcript!(CLAUDE_ID, workDir, {
      claudeConfigDir: claudeDir,
    });

    // Seed with 1 user line + 20 intermediate assistant tool-use lines.
    const initialLines = [
      JSON.stringify({
        type: "user",
        timestamp: "2026-12-10T15:25:41.000Z",
        message: { role: "user", content: "Do lots of steps" },
      }),
      ...Array.from({ length: 20 }, (_, i) =>
        JSON.stringify({
          type: "assistant",
          timestamp: `2026-12-10T15:25:${String(42 + Math.floor(i / 2)).padStart(2, "0")}.000Z`,
          message: {
            id: `m-${i}`,
            role: "assistant",
            stop_reason: "tool_use",
            content: [{ type: "tool_use", id: `t-${i}`, name: "Read", input: {} }],
          },
        }),
      ),
    ];
    writeFileSync(claudeFile, `${initialLines.join("\n")}\n`);
    expect(reader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toBeUndefined();

    const finalLine = JSON.stringify({
      type: "assistant",
      timestamp: "2026-12-10T15:25:59.000Z",
      message: {
        id: "m-final",
        role: "assistant",
        stop_reason: "end_turn",
        content: [{ type: "text", text: "Incremental ok." }],
      },
    });

    // Append a partial (cut mid-write) line: returns undefined without re-parsing the 21 old lines.
    const parseSpy = spyOn(JSON, "parse");
    try {
      const cutAt = Math.floor(finalLine.length / 2);
      appendFileSync(claudeFile, finalLine.slice(0, cutAt));
      expect(reader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toBeUndefined();
      expect(parseSpy).toHaveBeenCalledTimes(1);

      // Finish writing the partial line + newline: parses only that 1 completed line.
      parseSpy.mockClear();
      appendFileSync(claudeFile, `${finalLine.slice(cutAt)}\n`);
      expect(reader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toEqual({
        text: "Incremental ok.",
        cut: false,
      });
      expect(parseSpy).toHaveBeenCalledTimes(1);

      // Unchanged file on next poll: zero parses.
      parseSpy.mockClear();
      expect(reader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toEqual({
        text: "Incremental ok.",
        cut: false,
      });
      expect(parseSpy).toHaveBeenCalledTimes(0);

      // File shrinks (truncated & rewritten shorter): falls back to full read.
      const shrunk = [
        JSON.stringify({
          type: "user",
          timestamp: "2026-12-10T15:26:00.000Z",
          message: { role: "user", content: "Short" },
        }),
        JSON.stringify({
          type: "assistant",
          timestamp: "2026-12-10T15:26:01.000Z",
          message: {
            id: "m-shrunk",
            role: "assistant",
            stop_reason: "end_turn",
            content: [{ type: "text", text: "Shrunk ok." }],
          },
        }),
      ].join("\n");
      writeFileSync(claudeFile, `${shrunk}\n`);
      expect(reader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toEqual({
        text: "Shrunk ok.",
        cut: false,
      });

      // File replaced (atomic rename -> new inode, even when larger): falls back to full read.
      const replacedFile = join(claudeProj, `${CLAUDE_ID}.tmp`);
      const replaced = [
        ...initialLines,
        JSON.stringify({
          type: "assistant",
          timestamp: "2026-12-10T15:26:05.000Z",
          message: {
            id: "m-replaced",
            role: "assistant",
            stop_reason: "end_turn",
            content: [{ type: "text", text: "Replaced ok." }],
          },
        }),
      ].join("\n");
      writeFileSync(replacedFile, `${replaced}\n`);
      renameSync(replacedFile, claudeFile);
      expect(reader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toEqual({
        text: "Replaced ok.",
        cut: false,
      });

      // In-place rewrite (same inode) that grows the file: tail check notices the rewrite and
      // falls back to a full read instead of slicing into the middle of rewritten lines.
      const beforeIno = statSync(claudeFile).ino;
      const beforeSize = statSync(claudeFile).size;
      const grownAnswer = `Grown in place ok: ${"x".repeat(beforeSize + 512)}`;
      const rewrittenInPlace = [
        JSON.stringify({
          type: "user",
          timestamp: "2026-12-10T15:26:10.000Z",
          message: { role: "user", content: "Rewritten in place" },
        }),
        JSON.stringify({
          type: "assistant",
          timestamp: "2026-12-10T15:26:11.000Z",
          message: {
            id: "m-rewritten-grow",
            role: "assistant",
            stop_reason: "end_turn",
            content: [{ type: "text", text: grownAnswer }],
          },
        }),
      ].join("\n");
      writeFileSync(claudeFile, `${rewrittenInPlace}\n`);
      expect(statSync(claudeFile).ino).toBe(beforeIno);
      expect(statSync(claudeFile).size).toBeGreaterThan(beforeSize);
      expect(reader.pollTerminalAnswer(since, { priorTurnCount: 0 })).toEqual({
        text: grownAnswer,
        cut: false,
      });
    } finally {
      parseSpy.mockRestore();
    }
  });
});
