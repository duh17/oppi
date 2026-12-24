import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { SessionManager } from "@earendil-works/pi-coding-agent";
import { afterEach, describe, expect, it } from "vitest";

import { PromptContextJournal } from "../src/prompt-context-journal.js";
import { readSessionTracePageFromFiles } from "../src/trace-paging.js";
import { PROMPT_CONTEXT_ENTRY_TYPE, withPromptContext } from "../src/shared/prompt-context.js";
import type { PromptContextItem } from "../src/types.js";

const items: PromptContextItem[] = [
  {
    source: "file",
    path: "Sources/App.swift",
    startLine: 12,
    endLine: 14,
    quote: "let total = items.count",
    note: "Rename total; it shadows the property.",
  },
];

const cleanups: Array<() => void> = [];
afterEach(() => {
  for (const cleanup of cleanups.splice(0).reverse()) cleanup();
});

function sessionFile(id: string): { manager: SessionManager; cwd: string } {
  const dir = mkdtempSync(join(tmpdir(), "oppi-prompt-context-journal-"));
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  const cwd = join(dir, "work");
  const manager = SessionManager.create(cwd, join(dir, "sessions"), { id });
  return { manager, cwd };
}

type AppendedMessage = Parameters<SessionManager["appendMessage"]>[0];

function userMessage(text: string): AppendedMessage {
  return { role: "user", content: text, timestamp: Date.now() };
}

function assistantMessage(text: string): AppendedMessage {
  return {
    role: "assistant",
    content: [{ type: "text", text }],
    api: "anthropic-messages",
    provider: "anthropic",
    model: "claude-sonnet",
    usage: {
      input: 0,
      output: 0,
      cacheRead: 0,
      cacheWrite: 0,
      totalTokens: 0,
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
    },
    stopReason: "stop",
    timestamp: Date.now(),
  } as AppendedMessage;
}

function customEntries(manager: SessionManager): Array<{ customType?: string; data?: unknown }> {
  return manager
    .getEntries()
    .filter((entry) => entry.type === "custom")
    .map((entry) => entry as { customType?: string; data?: unknown });
}

describe("the classic runtime's record of a placed message", () => {
  it("writes nothing when the message is sent, and the record when Pi starts it", () => {
    const { manager } = sessionFile("pending-1");
    const journal = new PromptContextJournal(manager);
    const placed = withPromptContext("Please fix these.", items);

    journal.place({ ...placed, items });
    expect(customEntries(manager)).toEqual([]);

    // Pi persists the user message at `message_end`, after the hook.
    journal.noteMessageStart(placed.text);
    manager.appendMessage(userMessage(placed.text));

    expect(customEntries(manager)).toEqual([
      {
        type: "custom",
        id: expect.any(String),
        parentId: null,
        timestamp: expect.any(String),
        customType: PROMPT_CONTEXT_ENTRY_TYPE,
        data: { version: 1, block: placed.text.slice(0, placed.textOffset), context: items },
      },
    ]);
    // The record comes first in the file and is the message's parent, so a page that shows the
    // message holds its record too.
    const entries = manager.getEntries();
    expect(entries.map((entry) => entry.type)).toEqual(["custom", "message"]);
    expect(entries[1]!.parentId).toBe(entries[0]!.id);
  });

  it("matches a message that carried images by its text", () => {
    const { manager } = sessionFile("pending-images");
    const journal = new PromptContextJournal(manager);
    const placed = withPromptContext("Please fix these.", items);
    journal.place({ ...placed, items });

    journal.noteMessageStart([
      { type: "text", text: placed.text },
      { type: "image", data: "AAAA", mimeType: "image/png" },
    ]);

    expect(customEntries(manager)).toHaveLength(1);
  });

  it("writes nothing for a message the coordinator did not send with places", () => {
    const { manager } = sessionFile("pending-plain");
    const journal = new PromptContextJournal(manager);
    const placed = withPromptContext("Please fix these.", items);
    journal.place({ ...placed, items });

    journal.noteMessageStart("A typed follow-up with no comments.");
    journal.noteMessageStart(withPromptContext("Other places.", [items[0]!]).text);

    expect(customEntries(manager)).toEqual([]);
  });

  it("writes each record once, for the message it belongs to", () => {
    const { manager } = sessionFile("pending-twice");
    const journal = new PromptContextJournal(manager);
    const placed = withPromptContext("Please fix these.", items);
    journal.place({ ...placed, items });

    journal.noteMessageStart(placed.text);
    journal.noteMessageStart(placed.text);

    expect(customEntries(manager)).toHaveLength(1);
  });

  it("keeps a placement through the run it was queued behind", () => {
    const { manager } = sessionFile("pending-queued");
    const journal = new PromptContextJournal(manager);
    const placed = withPromptContext("Please fix these.", items);
    // Sent while the session is busy: the record must wait for the message, not the send.
    journal.place({ ...placed, items });
    for (let index = 0; index < 40; index += 1) {
      manager.appendMessage(assistantMessage(`step ${index + 1}`));
    }

    journal.noteMessageStart(placed.text);

    const entries = manager.getEntries();
    expect(entries.at(-1)?.type).toBe("custom");
    expect(customEntries(manager)).toHaveLength(1);
  });

  it("keeps the record of a message the page ends on", () => {
    const { manager } = sessionFile("page-ends-on-message");
    const journal = new PromptContextJournal(manager);
    const placed = withPromptContext("Please fix these.", items);
    journal.place({ ...placed, items });
    journal.noteMessageStart(placed.text);
    manager.appendMessage(userMessage(placed.text));
    manager.appendMessage(assistantMessage("Renamed it."));

    // Two events fill the page: the answer and the message. The record draws no row, so it is
    // kept only because it is the message's parent.
    const page = readSessionTracePageFromFiles([manager.getSessionFile()!], { targetEvents: 2 });
    expect(page.trace.map((event) => event.type)).toEqual(["user", "assistant"]);
    expect(page.trace[0]).toMatchObject({ text: "Please fix these.", context: items });
  });

  it("keeps a queued message's record inside the history page that shows it", () => {
    const { manager } = sessionFile("page-boundary");
    const journal = new PromptContextJournal(manager);
    // A run longer than one history page (450 events) before the queued message is delivered.
    for (let index = 0; index < 600; index += 1) {
      manager.appendMessage(assistantMessage(`step ${index + 1} ${"x".repeat(80)}`));
    }
    const placed = withPromptContext("Please fix these.", items);
    // Sent while the session was busy; delivered at the end of the run.
    journal.place({ ...placed, items });
    journal.noteMessageStart(placed.text);
    manager.appendMessage(userMessage(placed.text));

    const file = manager.getSessionFile();
    expect(file).toBeDefined();
    const page = readSessionTracePageFromFiles([file!]);
    // The page starts inside the run: a record written when the message was sent would sit
    // outside it, and the bubble would show the block.
    expect(page.page.hasOlder).toBe(true);
    const user = page.trace.find((event) => event.type === "user");
    expect(user).toMatchObject({ text: "Please fix these.", context: items });
    expect(JSON.stringify(user)).not.toContain("pane-context");
  });
});
