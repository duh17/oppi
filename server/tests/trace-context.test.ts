import { describe, it, expect, beforeEach, afterEach } from "vitest";
import { buildSessionContext, parseJsonl, findToolOutput } from "../src/trace.js";
import { OPPI_LIFECYCLE_CUSTOM_TYPE } from "../src/lifecycle-journal-extension.js";
import { noticesOff, type NoticeSettings } from "../src/notices.js";
import { writeFileSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";

// ─── Helpers ───

function entry(
  type: string,
  id: string,
  parentId: string | null,
  extra: Record<string, unknown> = {},
) {
  return { type, id, parentId, timestamp: "2025-01-01T00:00:00Z", ...extra };
}

function msg(
  id: string,
  parentId: string | null,
  role: string,
  content: unknown,
  extra: Record<string, unknown> = {},
) {
  return entry("message", id, parentId, { message: { role, content, ...extra } });
}

function toJsonl(entries: Record<string, unknown>[]): string {
  return entries.map((e) => JSON.stringify(e)).join("\n") + "\n";
}

// ─── buildSessionContext ───

describe("buildSessionContext", () => {
  it("builds linear chain of user + assistant messages", () => {
    const entries = [
      msg("1", null, "user", "hello"),
      msg("2", "1", "assistant", "hi there"),
      msg("3", "2", "user", "thanks"),
    ];

    const events = buildSessionContext(entries);
    expect(events).toHaveLength(3);
    expect(events[0].type).toBe("user");
    expect(events[0].text).toBe("hello");
    expect(events[1].type).toBe("assistant");
    expect(events[1].text).toBe("hi there");
    expect(events[2].type).toBe("user");
    expect(events[2].text).toBe("thanks");
  });

  it("respects an explicit leaf override when rewinding to an earlier tree node", () => {
    const entries = [
      msg("u1", null, "user", "root"),
      msg("a1", "u1", "assistant", "first reply"),
      msg("u2", "a1", "user", "rewind target"),
      msg("a2", "u2", "assistant", "newest leaf in file"),
    ];

    const events = buildSessionContext(entries, { view: "full", leafId: "u2" });

    expect(events.map((event) => event.id)).toEqual(["u1", "a1", "u2"]);
    expect(events.at(-1)?.text).toBe("rewind target");
  });

  it("returns an empty context when the live leaf is explicitly reset to null", () => {
    const entries = [msg("u1", null, "user", "root"), msg("a1", "u1", "assistant", "first reply")];

    expect(buildSessionContext(entries, { view: "full", leafId: null })).toEqual([]);
  });

  it("returns an empty context when an explicit leaf override is missing from the file", () => {
    const entries = [
      msg("u1", null, "user", "root"),
      msg("a1", "u1", "assistant", "first reply"),
      msg("u2", "a1", "user", "newest leaf in file"),
    ];

    expect(buildSessionContext(entries, { view: "full", leafId: "missing-leaf" })).toEqual([]);
  });

  it("handles assistant content blocks (text + thinking + toolCall)", () => {
    const entries = [
      msg("1", null, "user", "help"),
      msg("2", "1", "assistant", [
        { type: "thinking", thinking: "let me think..." },
        { type: "text", text: "here is the answer" },
        { type: "toolCall", id: "tc1", name: "bash", arguments: { command: "ls" } },
      ]),
    ];

    const events = buildSessionContext(entries);
    expect(events).toHaveLength(4); // user + thinking + text + toolCall
    expect(events[0].type).toBe("user");
    expect(events[1].type).toBe("thinking");
    expect(events[1].thinking).toBe("let me think...");
    expect(events[2].type).toBe("assistant");
    expect(events[2].text).toBe("here is the answer");
    expect(events[3].type).toBe("toolCall");
    expect(events[3].tool).toBe("bash");
    expect(events[3].args).toEqual({ command: "ls" });
  });

  it("handles toolResult messages", () => {
    const entries = [
      msg("1", null, "user", "list files"),
      msg("2", "1", "assistant", [
        { type: "toolCall", id: "tc1", name: "bash", arguments: { command: "ls" } },
      ]),
      msg("3", "2", "toolResult", "file1.txt\nfile2.txt", {
        toolCallId: "tc1",
        toolName: "bash",
      }),
    ];

    const events = buildSessionContext(entries);
    const result = events.find((e) => e.type === "toolResult");
    expect(result).toBeDefined();
    expect(result!.output).toBe("file1.txt\nfile2.txt");
    expect(result!.toolCallId).toBe("tc1");
    expect(result!.toolName).toBe("bash");
  });

  it("preserves tool result details for extension rendering parity", () => {
    const entries = [
      msg("1", null, "user", "create a todo"),
      msg("2", "1", "assistant", [
        {
          type: "toolCall",
          id: "tc1",
          name: "todo",
          arguments: { action: "create", title: "test" },
        },
      ]),
      msg("3", "2", "toolResult", "Todo created", {
        toolCallId: "tc1",
        toolName: "todo",
        details: {
          expandedText: "# My Todo\n\nCreated successfully",
          presentationFormat: "markdown",
        },
      }),
    ];

    const events = buildSessionContext(entries);
    const result = events.find((e) => e.type === "toolResult");
    expect(result).toBeDefined();
    expect(result!.output).toBe("Todo created");
    expect(result!.details).toEqual({
      expandedText: "# My Todo\n\nCreated successfully",
      presentationFormat: "markdown",
    });
  });

  it("omits details when toolResult has no details field", () => {
    const entries = [
      msg("1", null, "user", "list files"),
      msg("2", "1", "assistant", [
        { type: "toolCall", id: "tc1", name: "bash", arguments: { command: "ls" } },
      ]),
      msg("3", "2", "toolResult", "file1.txt", {
        toolCallId: "tc1",
        toolName: "bash",
      }),
    ];

    const events = buildSessionContext(entries);
    const result = events.find((e) => e.type === "toolResult");
    expect(result).toBeDefined();
    expect(result!.details).toBeUndefined();
  });

  it("handles compaction — hides pre-compaction messages", () => {
    const entries = [
      msg("1", null, "user", "old message 1"),
      msg("2", "1", "assistant", "old response 1"),
      msg("3", "2", "user", "old message 2"),
      msg("4", "3", "assistant", "old response 2"),
      // Compaction: keep from entry 3 onward
      entry("compaction", "5", "4", {
        summary: "Prior conversation about setup",
        firstKeptEntryId: "3",
        tokensBefore: 5000,
      }),
      msg("6", "5", "user", "new message after compaction"),
      msg("7", "6", "assistant", "new response"),
    ];

    const events = buildSessionContext(entries);

    // Should have: compaction summary + kept entries (3,4) + post-compaction (6,7)
    const types = events.map((e) => e.type);
    expect(types[0]).toBe("compaction");
    expect(events[0].text).toContain("5,000 tokens");
    expect(events[0].text).toContain("Prior conversation about setup");

    // Old messages 1 and 2 should be hidden
    const texts = events
      .filter((e) => e.type === "user" || e.type === "assistant")
      .map((e) => e.text);
    expect(texts).not.toContain("old message 1");
    expect(texts).not.toContain("old response 1");

    // Kept + post-compaction messages should be present
    expect(texts).toContain("old message 2");
    expect(texts).toContain("new message after compaction");
    expect(texts).toContain("new response");
  });

  it("returns empty for empty entries", () => {
    expect(buildSessionContext([])).toEqual([]);
  });

  it("returns empty when no entries have ids", () => {
    const entries = [{ type: "session", id: "", parentId: null }] as Parameters<
      typeof buildSessionContext
    >[0];
    expect(buildSessionContext(entries)).toEqual([]);
  });

  it("handles model_change entries", () => {
    const entries = [
      msg("1", null, "user", "hi"),
      entry("model_change", "2", "1", { modelId: "claude-4-sonnet" }),
      msg("3", "2", "assistant", "hello"),
    ];

    const events = buildSessionContext(entries);
    const modelChange = events.find((e) => e.type === "system" && e.text?.includes("Model:"));
    expect(modelChange).toBeDefined();
    expect(modelChange!.text).toContain("claude-4-sonnet");
  });

  it("handles thinking_level_change entries", () => {
    const entries = [
      msg("1", null, "user", "hi"),
      entry("thinking_level_change", "2", "1", { thinkingLevel: "high" }),
      msg("3", "2", "assistant", "hello"),
    ];

    const events = buildSessionContext(entries);
    const change = events.find((e) => e.type === "system" && e.text?.includes("Thinking level:"));
    expect(change).toBeDefined();
    expect(change!.text).toContain("high");
  });

  it("handles branch_summary entries", () => {
    const entries = [
      entry("branch_summary", "1", null, { summary: "Earlier debugging session" }),
      msg("2", "1", "user", "continue"),
    ];

    const events = buildSessionContext(entries);
    const branch = events.find((e) => e.type === "system" && e.text?.includes("Branch"));
    expect(branch).toBeDefined();
    expect(branch!.text).toContain("Earlier debugging session");
  });

  it("handles custom_message entries", () => {
    const entries = [
      msg("1", null, "user", "hi"),
      entry("custom_message", "2", "1", {
        content: "Extension notification: build complete",
        display: true,
      }),
    ];

    const events = buildSessionContext(entries);
    const custom = events.find((e) => e.text?.includes("Extension notification"));
    expect(custom).toBeDefined();
  });

  it("skips custom_message with display:false", () => {
    const entries = [
      msg("1", null, "user", "hi"),
      entry("custom_message", "2", "1", {
        content: "hidden message",
        display: false,
      }),
    ];

    const events = buildSessionContext(entries);
    expect(events.find((e) => e.text?.includes("hidden"))).toBeUndefined();
  });

  it("formats structured custom messages instead of rendering raw XML", () => {
    const entries = [
      msg("1", null, "user", "run a subagent"),
      entry("custom_message", "2", "1", {
        content: `<task-notification>
<task-id>agent-1</task-id>
<status>Wrapped up (turn limit)</status>
<summary>Agent "Test subagent launch" steered</summary>
<result>/path/to/subagents-extension.test.ts tests the subagents extension.</result>
<usage><total_tokens>19775</total_tokens><tool_uses>4</tool_uses></usage>
</task-notification>`,
        display: true,
      }),
    ];

    const events = buildSessionContext(entries);
    const custom = events.find((event) => event.id === "2");
    expect(custom?.text).toContain("Task Notification");
    expect(custom?.text).toContain("Status: Wrapped up (turn limit)");
    expect(custom?.text).toContain('Summary: Agent "Test subagent launch" steered');
    expect(custom?.text).toContain(
      "Result: /path/to/subagents-extension.test.ts tests the subagents extension.",
    );
    expect(custom?.text).not.toContain("<task-notification>");
    expect(custom?.presentation).toMatchObject({
      kind: "custom",
      title: "Task Notification",
      status: "Wrapped up (turn limit)",
    });
  });

  it("suppresses structured custom messages when a parent custom persistence entry exists", () => {
    const entries = [
      msg("1", null, "user", "run a subagent"),
      entry("custom", "record-1", "1", {
        customType: "subagents:record",
        data: {
          id: "agent-1",
          type: "Explore",
          description: "Test subagent launch",
          status: "steered",
          result: "Readable result",
        },
      }),
      entry("custom_message", "raw-xml", "record-1", {
        content: `<task-notification><task-id>agent-1</task-id><status>Wrapped up</status><result>Raw result</result></task-notification>`,
        display: true,
      }),
      msg("3", "raw-xml", "assistant", "done"),
    ];

    const events = buildSessionContext(entries);
    expect(events.find((event) => event.id === "record-1")).toBeUndefined();
    expect(events.find((event) => event.id === "raw-xml")).toBeUndefined();
    expect(events.map((event) => event.text ?? "").join("\n")).not.toContain("<task-notification>");
  });

  it("keeps a background-job result visible when it follows the idle-wake lifecycle entry", () => {
    const entries = [
      msg("1", null, "user", "start a job"),
      msg("2", "1", "assistant", "started"),
      entry("custom", "life-1", "2", {
        customType: OPPI_LIFECYCLE_CUSTOM_TYPE,
        data: { version: 1, event: "agent_start" },
      }),
      entry("custom_message", "job-result", "life-1", {
        customType: "background-job",
        content: "Background job bash-108 finished\nexit 0",
        display: true,
      }),
      msg("3", "job-result", "assistant", "job done"),
    ];

    const events = buildSessionContext(entries);
    expect(events.find((event) => event.id === "job-result")?.text).toContain("bash-108");
  });

  it("skips custom records because appendEntry is extension persistence state", () => {
    const entries = [
      msg("1", null, "user", "run build"),
      entry("custom", "2", null, {
        customType: "extension:notice",
        data: {
          id: "notice-1",
          type: "build",
          description: "Build pipeline finished",
          status: "completed",
          result: "All checks passed",
        },
      }),
      msg("3", "1", "assistant", "done"),
    ];

    const events = buildSessionContext(entries);
    expect(events.find((event) => event.id === "2")).toBeUndefined();
    expect(events.map((event) => event.text ?? "").join("\n")).not.toContain(
      "Build pipeline finished",
    );
  });

  it("does not leak subagent records from an inactive branch", () => {
    const entries = [
      msg("1", null, "user", "review these changes"),
      msg("2", "1", "assistant", "starting review"),
      entry("custom", "custom-active", "2", {
        customType: "subagents:record",
        data: {
          id: "active-agent",
          type: "general-purpose",
          description: "Active review",
          status: "completed",
          result: "Relevant result",
        },
      }),
      msg("3", "custom-active", "assistant", "active branch done"),
      msg("side-user", "1", "user", "try a different review"),
      entry("custom", "custom-side", "side-user", {
        customType: "subagents:record",
        data: {
          id: "side-agent",
          type: "general-purpose",
          description: "Inactive review",
          status: "completed",
          result: "Stale result",
        },
      }),
      msg("side-assistant", "custom-side", "assistant", "inactive branch done"),
    ];

    const events = buildSessionContext(entries, { leafId: "3" });
    expect(events.find((event) => event.id === "custom-active")).toBeUndefined();
    expect(events.find((event) => event.id === "custom-side")).toBeUndefined();
    expect(events.map((event) => event.text ?? event.output ?? "").join("\n")).not.toContain(
      "Stale result",
    );
  });

  it("handles toolResult with isError flag", () => {
    const entries = [
      msg("1", null, "user", "run broken"),
      msg("2", "1", "assistant", [
        { type: "toolCall", id: "tc1", name: "bash", arguments: { command: "exit 1" } },
      ]),
      msg("3", "2", "toolResult", "command failed", {
        toolCallId: "tc1",
        toolName: "bash",
        isError: true,
      }),
    ];

    const events = buildSessionContext(entries);
    const result = events.find((e) => e.type === "toolResult");
    expect(result!.isError).toBe(true);
  });

  it("projects a lifecycle-v1 tool start and end in order", () => {
    const entries = [
      msg("assistant", null, "assistant", [
        { type: "toolCall", id: "call-1", name: "read", arguments: { path: "SKILL.md" } },
      ]),
      entry("custom", "lifecycle-start", "assistant", {
        customType: "oppi-lifecycle",
        data: {
          version: 1,
          event: "tool_execution_start",
          toolCallId: "call-1",
          toolName: "read",
        },
      }),
      entry("custom", "lifecycle-end", "lifecycle-start", {
        customType: "oppi-lifecycle",
        data: {
          version: 1,
          event: "tool_execution_end",
          toolCallId: "call-1",
          toolName: "read",
          isError: false,
        },
      }),
      msg("result", "lifecycle-end", "toolResult", "done", {
        toolCallId: "call-1",
        toolName: "read",
        isError: false,
      }),
    ];

    const events = buildSessionContext(entries, { view: "full" });

    expect(events.map((event) => event.type)).toEqual(["toolCall", "toolResult"]);
    expect(events[1]?.lifecycleBefore).toEqual([
      {
        id: "lifecycle-start",
        event: "toolStart",
        timestamp: "2025-01-01T00:00:00Z",
        toolCallId: "call-1",
        toolName: "read",
      },
      {
        id: "lifecycle-end",
        event: "toolEnd",
        timestamp: "2025-01-01T00:00:00Z",
        toolCallId: "call-1",
        toolName: "read",
        isError: false,
      },
    ]);
  });

  it("ignores lifecycle entries that are not version 1", () => {
    const entries = [
      msg("assistant", null, "assistant", [
        { type: "toolCall", id: "call-1", name: "read", arguments: { path: "SKILL.md" } },
      ]),
      entry("custom", "lifecycle-start", "assistant", {
        customType: "oppi-lifecycle",
        data: {
          version: 2,
          event: "tool_execution_start",
          toolCallId: "call-1",
          toolName: "read",
          eventId: `trace-event-v1_${"a".repeat(64)}`,
        },
      }),
      entry("custom", "lifecycle-end", "lifecycle-start", {
        customType: "oppi-lifecycle",
        data: {
          version: 1,
          event: "tool_execution_end",
          toolCallId: "call-1",
          toolName: "read",
          isError: false,
        },
      }),
      msg("result", "lifecycle-end", "toolResult", "done", {
        toolCallId: "call-1",
        toolName: "read",
        isError: false,
      }),
    ];

    const events = buildSessionContext(entries, { view: "full" });

    expect(events.map((event) => event.type)).toEqual(["toolCall", "toolResult"]);
    expect(events[1]?.lifecycleBefore).toEqual([
      {
        id: "lifecycle-end",
        event: "toolEnd",
        timestamp: "2025-01-01T00:00:00Z",
        toolCallId: "call-1",
        toolName: "read",
        isError: false,
      },
    ]);
  });

  it("full view includes pre-compaction messages", () => {
    const entries = [
      msg("1", null, "user", "old message"),
      entry("compaction", "2", "1", { summary: "compacted", firstKeptEntryId: "1" }),
      msg("3", "2", "user", "new message"),
    ];

    const events = buildSessionContext(entries, { view: "full" });
    const userTexts = events.filter((e) => e.type === "user").map((e) => e.text);
    expect(userTexts).toContain("old message");
    expect(userTexts).toContain("new message");
  });

  it("handles media content blocks in assistant messages", () => {
    const entries = [
      msg("1", null, "user", "show me a chart"),
      msg("2", "1", "assistant", [
        { type: "text", text: "Here is the chart:" },
        { type: "image", data: "aGVsbG8=", mimeType: "image/png" },
      ]),
    ];

    // Image blocks don't show in assistant events (they're in separate blocks)
    const events = buildSessionContext(entries);
    expect(events.length).toBeGreaterThanOrEqual(2);
  });

  it("handles toolCall with partialJson instead of arguments", () => {
    const entries = [
      msg("1", null, "user", "do stuff"),
      msg("2", "1", "assistant", [
        {
          type: "toolCall",
          id: "tc1",
          name: "bash",
          partialJson: '{"command":"echo hello"}',
        },
      ]),
    ];

    const events = buildSessionContext(entries);
    const tc = events.find((e) => e.type === "toolCall");
    expect(tc).toBeDefined();
    expect(tc!.args).toEqual({ command: "echo hello" });
  });
});

// ─── parseJsonl ───

describe("parseJsonl", () => {
  it("parses JSONL string into events", () => {
    const jsonl = toJsonl([msg("1", null, "user", "hello"), msg("2", "1", "assistant", "world")]);

    const events = parseJsonl(jsonl);
    expect(events).toHaveLength(2);
    expect(events[0].text).toBe("hello");
    expect(events[1].text).toBe("world");
  });

  it("skips malformed lines", () => {
    const jsonl =
      JSON.stringify(msg("1", null, "user", "valid")) +
      "\n{bad json}\n" +
      JSON.stringify(msg("2", "1", "assistant", "also valid")) +
      "\n";

    const events = parseJsonl(jsonl);
    expect(events).toHaveLength(2);
  });

  it("handles empty input", () => {
    expect(parseJsonl("")).toEqual([]);
    expect(parseJsonl("\n\n")).toEqual([]);
  });
});

// ─── findToolOutput ───

describe("findToolOutput", () => {
  let tmpDir: string;

  beforeEach(() => {
    tmpDir = mkdtempSync(join(tmpdir(), "trace-test-"));
  });

  afterEach(() => {
    rmSync(tmpDir, { recursive: true, force: true });
  });

  it("finds tool output by toolCallId", () => {
    const jsonl = toJsonl([
      msg("1", null, "user", "list files"),
      msg("2", "1", "assistant", [
        { type: "toolCall", id: "tc1", name: "bash", arguments: { command: "ls" } },
      ]),
      msg("3", "2", "toolResult", "file1.txt\nfile2.txt", {
        toolCallId: "tc1",
        toolName: "bash",
      }),
    ]);

    const path = join(tmpDir, "session.jsonl");
    writeFileSync(path, jsonl);

    const result = findToolOutput(path, "tc1");
    expect(result).not.toBeNull();
    expect(result!.text).toBe("file1.txt\nfile2.txt");
    expect(result!.isError).toBe(false);
  });

  it("returns null for nonexistent toolCallId", () => {
    const jsonl = toJsonl([msg("1", null, "user", "hi"), msg("2", "1", "assistant", "hello")]);

    const path = join(tmpDir, "session.jsonl");
    writeFileSync(path, jsonl);

    expect(findToolOutput(path, "nonexistent")).toBeNull();
  });

  it("returns null for nonexistent file", () => {
    expect(findToolOutput(join(tmpDir, "nope.jsonl"), "tc1")).toBeNull();
  });

  it("detects error results", () => {
    const jsonl = toJsonl([
      msg("1", null, "user", "break it"),
      msg("2", "1", "assistant", [
        { type: "toolCall", id: "tc1", name: "bash", arguments: { command: "exit 1" } },
      ]),
      msg("3", "2", "toolResult", "exit code 1", {
        toolCallId: "tc1",
        toolName: "bash",
        isError: true,
      }),
    ]);

    const path = join(tmpDir, "session.jsonl");
    writeFileSync(path, jsonl);

    const result = findToolOutput(path, "tc1");
    expect(result!.isError).toBe(true);
  });
});

const ALL_NOTICES: NoticeSettings = {
  cacheMisses: true,
  cacheWarming: true,
  compactionCosts: true,
  reasoningDrops: true,
};

describe("notices in history", () => {
  const usage = (input: number, cacheRead: number) => ({
    input,
    output: 10,
    cacheRead,
    cacheWrite: 0,
    totalTokens: input + cacheRead + 10,
    cost: { input: input * 1e-5, output: 0, cacheRead: 0, cacheWrite: 0, total: input * 1e-5 },
  });
  const answer = (
    id: string,
    parentId: string,
    timestamp: number,
    input: number,
    cacheRead: number,
    content: unknown = "answer",
  ) =>
    msg(id, parentId, "assistant", content, {
      provider: "anthropic",
      model: "claude-sonnet",
      timestamp,
      stopReason: "stop",
      usage: usage(input, cacheRead),
    });
  const notices = (events: ReturnType<typeof buildSessionContext>) =>
    events.filter((event) => event.cacheMiss);

  // A warm answer, then one that re-billed 100k tokens after 7 idle minutes.
  const history = [
    msg("1", null, "user", "hi"),
    answer("2", "1", 1_000, 0, 100_000),
    msg("3", "2", "user", "again"),
    answer("4", "3", 1_000 + 7 * 60_000, 100_000, 0, [
      { type: "toolCall", id: "tc1", name: "bash", arguments: { command: "ls" } },
    ]),
    msg("5", "4", "toolResult", "ok", { toolCallId: "tc1", toolName: "bash" }),
  ];

  it("places one notice after the answer that paid, before its tool result", () => {
    const events = buildSessionContext(history, { notices: { settings: ALL_NOTICES } });

    expect(notices(events)).toEqual([
      expect.objectContaining({
        id: `cache-miss:${1_000 + 7 * 60_000}:anthropic/claude-sonnet`,
        type: "system",
        text: "Cache miss after 7m idle: 100k tokens re-billed (~$1.00)",
      }),
    ]);
    const ids = events.map((event) => event.id);
    // The tool call is part of the answer that paid, so the notice follows it.
    expect(events[ids.indexOf(notices(events)[0]!.id) - 1]?.type).toBe("toolCall");
    expect(ids.indexOf(notices(events)[0]!.id)).toBe(ids.indexOf("result-5") - 1);
  });

  it("shows nothing unless notices are on", () => {
    expect(notices(buildSessionContext(history))).toEqual([]);
  });

  it("shows nothing for an answer after a compaction, even in the context view", () => {
    const compacted = [
      history[0]!,
      answer("2", "1", 1_000, 0, 100_000),
      entry("compaction", "3", "2", { summary: "s", firstKeptEntryId: "2", tokensBefore: 1 }),
      msg("4", "3", "user", "again"),
      answer("5", "4", 1_000 + 7 * 60_000, 100_000, 0),
    ];

    expect(notices(buildSessionContext(compacted, { notices: { settings: ALL_NOTICES } }))).toEqual(
      [],
    );
  });

  it("shows a reasoning drop after the answer whose request lost it", () => {
    const dropped = msg("1", null, "assistant", "answer", {
      provider: "openai",
      model: "gpt-6",
      timestamp: 2_000,
      stopReason: "stop",
      usage: usage(10, 0),
      diagnostics: [
        {
          type: "openai_input_transformations",
          details: { transformations: [{ type: "reasoning", reason: "prefix_mismatch" }] },
        },
      ],
    });

    expect(notices(buildSessionContext([dropped], { notices: { settings: ALL_NOTICES } }))).toEqual(
      [
        expect.objectContaining({
          id: "reasoning-drop:2000:openai/gpt-6",
          type: "system",
          text: "OpenAI dropped 1 reasoning item: prefix_mismatch (details in session)",
        }),
      ],
    );
    expect(notices(buildSessionContext([dropped]))).toEqual([]);
  });

  it("shows a repeated reasoning report once, and a bigger loss again", () => {
    const dropped = (id: string, parentId: string | null, timestamp: number, count: number) =>
      msg(id, parentId, "assistant", "answer", {
        provider: "anthropic",
        model: "claude-sonnet",
        timestamp,
        stopReason: "stop",
        usage: usage(10, 0),
        diagnostics: [
          {
            type: "anthropic_input_transformations",
            details: {
              transformations: Array.from({ length: count }, () => ({
                type: "thinking_dropped",
                reason: "recovered",
              })),
            },
          },
        ],
      });
    const entries = [
      dropped("1", null, 1_000, 1),
      dropped("2", "1", 2_000, 1),
      dropped("3", "2", 3_000, 2),
    ];

    expect(
      notices(buildSessionContext(entries, { notices: { settings: ALL_NOTICES } })).map(
        (notice) => notice.text,
      ),
    ).toEqual([
      "Anthropic dropped 1 thinking block: recovered (details in session)",
      "Anthropic dropped 2 thinking blocks: recovered (details in session)",
    ]);
  });

  it("shows what a compaction billed after its summary", () => {
    const compacted = [
      msg("1", null, "user", "hi"),
      entry("compaction", "2", "1", {
        summary: "s",
        firstKeptEntryId: "1",
        tokensBefore: 80_000,
        usage: {
          input: 30_000,
          output: 2_000,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: 32_000,
          cost: { input: 0.3, output: 0.1, cacheRead: 0, cacheWrite: 0, total: 0.4 },
        },
      }),
    ];

    const events = buildSessionContext(compacted, { notices: { settings: ALL_NOTICES } });
    expect(notices(events)).toEqual([
      expect.objectContaining({ type: "system", text: "Compaction: 32k tokens billed (~$0.40)" }),
    ]);
    const ids = events.map((event) => event.id);
    expect(events[ids.indexOf(notices(events)[0]!.id) - 1]?.type).toBe("compaction");
  });

  it("shows each warmed cache where its usage entry sits", () => {
    const warmed = [
      msg("1", null, "user", "hi"),
      entry("usage", "2", "1", {
        kind: "cache_warm",
        provider: "anthropic",
        model: "claude",
        note: "extension override",
        usage: {
          input: 0,
          output: 1,
          cacheRead: 20_000,
          cacheWrite: 0,
          totalTokens: 20_001,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0.00042 },
        },
      }),
    ];

    expect(notices(buildSessionContext(warmed, { notices: { settings: ALL_NOTICES } }))).toEqual([
      expect.objectContaining({
        id: "cache-warm:2",
        type: "system",
        text: "Cache warmed (extension override): $0.00042",
      }),
    ]);
  });

  it("follows each kind's own switch", () => {
    const entries = [
      msg("1", null, "user", "hi"),
      entry("compaction", "2", "1", {
        summary: "s",
        firstKeptEntryId: "1",
        tokensBefore: 80_000,
        usage: {
          input: 30_000,
          output: 2_000,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: 32_000,
          cost: { input: 0.3, output: 0.1, cacheRead: 0, cacheWrite: 0, total: 0.4 },
        },
      }),
    ];

    expect(
      notices(
        buildSessionContext(entries, {
          notices: { settings: { ...noticesOff(), cacheMisses: true } },
        }),
      ),
    ).toEqual([]);
  });
});
