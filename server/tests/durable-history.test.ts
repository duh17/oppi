import {} from "node:fs";
import { join } from "node:path";
import { afterEach, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import {
  Harness,
  createRegistry,
  type ConversationId,
  type EntryId,
  type EntryRecord,
  type TaskId,
} from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { commitWrites } from "@earendil-works/pi-durable/testing";
import type { AssistantMessage, Message, ToolResultMessage } from "@earendil-works/pi-ai";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import {
  readDurableSearchAddition,
  readDurableSearchTranscript,
  readDurableToolOutput,
  readDurableTrace,
  readDurableTracePage,
  readDurableTraceOutline,
} from "../src/durable-history.js";
import { readOlderConversationEntries } from "../src/durable-conversation-stream.js";
import { SEARCH_USER_MESSAGE_CAP } from "../src/search-transcript.js";
import { createLiveEntryRendererSet, type TraceEvent } from "../src/trace.js";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { makeTempDir } from "./harness/temp-dir.js";

const harnesses: Harness[] = [];
afterEach(async () => {
  await Promise.all(harnesses.splice(0).map((harness) => harness.close(context)));
});

const IMAGE_BASE64 = Buffer.from("durable-history-image-bytes").toString("base64");

/** A tool result's diagnostics as pi-durable stores them, and the block it renders into the content. */
const TOOL_DIAGNOSTICS = [
  { severity: "info" as const, message: "full output saved" },
  {
    severity: "warn" as const,
    message: "Output truncated to its end: 12 lines, 900 bytes dropped",
  },
];
const RENDERED_DIAGNOSTICS =
  "<harness>\n[info] full output saved\n[warn] Output truncated to its end: 12 lines, 900 bytes dropped\n</harness>";

function assistant(
  text: string,
  stopReason: AssistantMessage["stopReason"],
  tool = false,
  toolName = "bash",
): AssistantMessage {
  return {
    role: "assistant",
    content: [
      { type: "text", text },
      ...(tool
        ? [
            {
              type: "toolCall" as const,
              id: "stub-tool",
              name: toolName,
              arguments: { command: "echo output" },
            },
          ]
        : []),
    ],
    api: "faux",
    provider: "faux",
    model: "faux-1",
    timestamp: 1,
    stopReason,
    usage: {
      input: 0,
      output: 0,
      cacheRead: 0,
      cacheWrite: 0,
      totalTokens: 0,
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
    },
  };
}

async function history(options: {
  stopped: boolean;
  tool?: boolean;
  /** The crash stub's tool call name, `bash` by default. */
  toolName?: string;
  /** Store the tool result the way pi-durable does: its diagnostics rendered into the content. */
  diagnostics?: boolean;
  /** The tool result's content; one line of text by default. */
  toolContent?: ToolResultMessage["content"];
  /** Store the tool result failed, as a tool that threw does. */
  toolIsError?: boolean;
  prefix?: number;
  /** Completed turns (a user entry, then an answer no task attempts) before the crash stub. */
  answered?: number;
  /** Completed turns after the tool result, so it sits deep in the history when later paged. */
  after?: number;
  card?: boolean;
  image?: boolean;
  /** A compaction after "between two" that keeps the history from "between one" on. */
  compact?: boolean;
}) {
  const dir = makeTempDir("oppi-durable-history-");
  const storage = await openNodeSqliteStorage(join(dir, "history.sqlite"));
  const id = await storage.mintId<ConversationId>();
  const taskId = await storage.mintId<TaskId>();
  const records: EntryRecord[] = [];
  async function append(model: Message[], byTaskId?: TaskId, data?: unknown) {
    records.push({
      id: await storage.mintId<EntryId>(),
      conversationId: id,
      kind: `pi.${model[0]!.role}`,
      model,
      ...(byTaskId ? { byTaskId } : {}),
      ...(data === undefined ? {} : { data }),
    });
  }
  for (let index = 0; index < (options.prefix ?? 0); index++)
    await append([{ role: "user", content: `older ${index}`, timestamp: index }]);
  for (let index = 0; index < (options.answered ?? 0); index++) {
    await append([{ role: "user", content: `turn ${index}`, timestamp: index }]);
    await append([assistant(`answer ${index}`, "stop")]);
  }
  await append([assistant("crash stub", "aborted", options.tool, options.toolName)], taskId);
  if (options.tool)
    await append(
      [
        {
          role: "toolResult",
          toolCallId: "stub-tool",
          toolName: "bash",
          content: [
            ...(options.toolContent ?? [{ type: "text" as const, text: "retained result" }]),
            ...(options.diagnostics ? [{ type: "text" as const, text: RENDERED_DIAGNOSTICS }] : []),
          ],
          isError: options.toolIsError === true,
          timestamp: 2,
        },
      ],
      undefined,
      options.diagnostics ? { diagnostics: TOOL_DIAGNOSTICS } : undefined,
    );
  if (options.image)
    await append([
      {
        role: "user",
        content: [
          { type: "text", text: "a photo" },
          { type: "image", data: IMAGE_BASE64, mimeType: "image/png" },
        ],
        timestamp: 3,
      },
    ]);
  for (let index = 0; index < (options.after ?? 0); index++) {
    await append([{ role: "user", content: `later turn ${index}`, timestamp: 6 }]);
    await append([assistant(`later answer ${index}`, "stop")]);
  }
  await append([{ role: "user", content: "between one", timestamp: 3 }]);
  await append([{ role: "user", content: "between two", timestamp: 4 }]);
  if (options.compact)
    records.push({
      id: await storage.mintId<EntryId>(),
      conversationId: id,
      kind: "pi.compaction",
      head: records.at(-2)!.id,
      model: [{ role: "user", content: "<summary>earlier work</summary>", timestamp: 5 }],
      data: { reason: "manual" },
    });
  if (options.card)
    records.push({
      id: await storage.mintId<EntryId>(),
      conversationId: id,
      kind: "transcript-card",
      data: { text: "saved card" },
    });
  await append([assistant("retry", options.stopped ? "aborted" : "stop")], taskId);
  // Seed immutable crash/recovery records through the real storage boundary;
  // no scheduler or simulated page/trace implementation is involved.
  await commitWrites(
    storage,
    [
      { type: "conversation", value: { id } },
      {
        type: "task",
        value: {
          id: taskId,
          conversationId: id,
          kind: "pi.generation",
          version: 1,
          input: null,
          background: false,
          abortRequested: options.stopped,
          state: {
            status: "terminal",
            outcome: options.stopped
              ? { status: "aborted" }
              : { status: "completed", result: null },
          },
        },
      },
      ...records.map((value) => ({ type: "entry" as const, value })),
    ],
    context,
  );
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const harness = await Harness.open(storage, { models, registry: createRegistry() }, context);
  harnesses.push(harness);
  const conversation = (await harness.conversation(id, context))!;
  vi.spyOn(harness, "conversation").mockResolvedValue(conversation);
  const reads = vi.spyOn(conversation, "entries");
  const resume = vi.spyOn(harness, "resume");
  return { id, harness, reads, resume, records };
}

async function pages(f: Awaited<ReturnType<typeof history>>) {
  const trace: TraceEvent[] = [];
  let cursor: string | undefined;
  do {
    const page = await readDurableTracePage(f.harness, f.id, { targetEvents: 2, cursor });
    expect(page.page.staleCursor).toBe(false);
    expect(page.trace.length).toBeGreaterThan(0);
    trace.unshift(...page.trace);
    cursor = page.page.olderCursor ?? undefined;
  } while (cursor);
  return trace;
}

it.each([false, true])(
  "keeps crash retry history identical across a cursor between attempts (stopped=%s)",
  async (stopped) => {
    const f = await history({ stopped });
    const full = await readDurableTrace(f.harness, f.id, "full");
    expect(full.filter((event) => event.type === "assistant").map((event) => event.text)).toEqual([
      "retry",
    ]);
    expect(await pages(f)).toEqual(full);
    expect(f.resume).not.toHaveBeenCalled();
  },
);

// Scrolled-back chat (`older`) and the trace decide a stub's retry with the same rule, even
// when the stub and its retry sit on different pages.
it.each([false, true])(
  "pages older chat entries past a crash stub whose retry is on the newer page (stopped=%s)",
  async (stopped) => {
    const f = await history({ stopped });
    const retry = f.records.at(-1)!;
    const older = (beforeEntryId: number) =>
      readOlderConversationEntries({
        harness: f.harness,
        conversationId: f.id,
        renderers: new MobileRendererRegistry(),
        beforeEntryId,
        limit: 2,
      });
    // Newest page: "between two" and the retry. The page before it holds "between one"
    // and hides the crash stub (records[0]), whose retry is only on the newer page.
    const newest = await older(retry.id + 1);
    expect(newest.entries.map((entry) => entry.id)).toEqual([f.records[2]!.id, retry.id]);
    const previous = await older(f.records[2]!.id);
    expect(previous.entries.map((entry) => entry.id)).toEqual([f.records[1]!.id]);
    expect(previous.hasOlder).toBe(false);
  },
);

it("retains a hidden stub's tool result without scanning the whole newest history", async () => {
  const f = await history({ stopped: true, tool: true, prefix: 2000 });
  const newest = await readDurableTracePage(f.harness, f.id, { targetEvents: 2 });
  expect(newest.trace.map((event) => event.text)).toEqual(["between two", "retry"]);
  expect(f.reads).toHaveBeenCalledTimes(2);
  expect(f.reads.mock.results.filter((result) => result.type === "return")).toHaveLength(2);
  const rowCounts = await Promise.all(
    f.reads.mock.results.map(async (result) => (await result.value).items.length),
  );
  expect(rowCounts.reduce((a, b) => a + b, 0)).toBeLessThanOrEqual(33);
  const full = await readDurableTrace(f.harness, f.id, "full");
  const result = full.find((event) => event.type === "toolResult");
  expect(result).toMatchObject({ toolCallId: "stub-tool", output: "retained result" });
  expect(await pages(f)).toEqual(full);
  expect(f.resume).not.toHaveBeenCalled();
});

async function rowsRead(f: Awaited<ReturnType<typeof history>>): Promise<number> {
  const pages = await Promise.all(f.reads.mock.results.map(async (result) => await result.value));
  return pages.reduce((total, page) => total + page.items.length, 0);
}

// Search finds what a compaction hid from the model: the transcript covers the whole history.
it("reads a search transcript from before the newest compaction, without its summary", async () => {
  const f = await history({ stopped: false, prefix: 250, compact: true });
  const transcript = await readDurableSearchTranscript(f.harness, f.id);
  expect(transcript.userMessages.split("\n")).toEqual([
    ...Array.from({ length: 250 }, (_, index) => `older ${index}`),
    "between one",
    "between two",
  ]);
  expect(transcript.assistantMessages).toBe("retry");
  expect(transcript.userMessages).not.toContain("earlier work");
  expect(f.resume).not.toHaveBeenCalled();
});

it("keeps the newest user text when the history outgrows the search cap", async () => {
  const f = await history({ stopped: false, prefix: 6000, compact: true });
  const { userMessages } = await readDurableSearchTranscript(f.harness, f.id);
  expect(userMessages.length).toBeLessThanOrEqual(SEARCH_USER_MESSAGE_CAP);
  expect(userMessages.endsWith("older 5999\nbetween one\nbetween two")).toBe(true);
  expect(userMessages).not.toContain("older 0\n");
});

it("reads the whole history for a search transcript when no compaction hides any of it", async () => {
  const f = await history({ stopped: false, prefix: 250 });
  const transcript = await readDurableSearchTranscript(f.harness, f.id);
  expect(transcript.userMessages.split("\n")).toEqual([
    ...Array.from({ length: 250 }, (_, index) => `older ${index}`),
    "between one",
    "between two",
  ]);
  expect(transcript.assistantMessages).toBe("retry");
  expect(await rowsRead(f)).toBe(254);
});

// Turn-end indexing appends the entries after the indexed marker instead of re-reading the
// conversation, so a long conversation costs the turn, not its whole history.
it("reads only the entries after the marker for a search addition", async () => {
  const f = await history({ stopped: false, answered: 150 });
  // Indexed through the last completed turn; new: the crash stub, "between one", "between two",
  // and the retry that hides the stub.
  const after = f.records[299]!.id;
  const tip = f.records.at(-1)!.id;
  f.reads.mockClear();
  const addition = await readDurableSearchAddition(f.harness, f.id, after, tip);
  expect(addition).toEqual({
    userMessages: "between one\nbetween two",
    assistantMessages: "retry",
    toolNames: "",
  });
  // The 300 completed entries stay unread apart from the page that finds the newest answer.
  expect(await rowsRead(f)).toBeLessThanOrEqual(40);
  expect(f.resume).not.toHaveBeenCalled();
});

it("leaves a search addition to a full read when the indexed answer was an aborted attempt", async () => {
  const f = await history({ stopped: false });
  const stub = f.records[0]!;
  const tip = f.records.at(-1)!.id;
  // The retry among the new entries hides the stub's text already in the row: only a full read
  // gets that right.
  expect(await readDurableSearchAddition(f.harness, f.id, stub.id, tip)).toBeNull();
  const full = await readDurableSearchTranscript(f.harness, f.id);
  expect(full.assistantMessages).toBe("retry");
});

it("hides a crash stub from a paged search read when its retry is on the next page", async () => {
  // Search reads 200 entries a page: the stub is the last entry of the first, the retry sits past it.
  const f = await history({ stopped: false, prefix: 199 });
  expect(f.records[199]!.model?.[0]?.role).toBe("assistant");
  const transcript = await readDurableSearchTranscript(f.harness, f.id);
  expect(transcript.assistantMessages).toBe("retry");
  expect(transcript.userMessages.split("\n").slice(-2)).toEqual(["between one", "between two"]);
});

it("reads a full search transcript only through the entry a marker names", async () => {
  const f = await history({ stopped: false, prefix: 5 });
  const through = f.records[3]!.id;
  const transcript = await readDurableSearchTranscript(f.harness, f.id, through);
  expect(transcript.userMessages.split("\n")).toEqual(["older 0", "older 1", "older 2", "older 3"]);
  expect(transcript.assistantMessages).toBe("");
});

it("stops at the marker's entry when a tool name with whitespace forces one whole extraction", async () => {
  const f = await history({ stopped: true, tool: true, toolName: "run shell" });
  const through = f.records.find(
    (entry) => entry.model?.[0]?.role === "user" && entry.model[0].content === "between one",
  )!.id;
  const transcript = await readDurableSearchTranscript(f.harness, f.id, through);
  // "between two" and the retry come after the marker: the next sync indexes them.
  expect(transcript).toEqual({
    userMessages: "between one",
    assistantMessages: "crash stub",
    toolNames: "run shell",
  });
});

it("never replays a tool result's model-only diagnostics, and keeps its warn note", async () => {
  const f = await history({ stopped: false, tool: true, diagnostics: true });
  const output = `retained result\n${TOOL_DIAGNOSTICS[1]!.message}`;
  const full = await readDurableTrace(f.harness, f.id, "full");
  expect(full.find((event) => event.type === "toolResult")).toMatchObject({
    toolCallId: "stub-tool",
    output,
  });
  // Paging reads the same entries through the same projection, so a page carries no block either.
  const paged = await pages(f);
  expect(paged.filter((event) => event.type === "toolResult").map((event) => event.output)).toEqual(
    [output],
  );
  expect(JSON.stringify([...full, ...paged])).not.toContain("<harness>");
  expect(JSON.stringify(full)).not.toContain("full output saved");
  expect(f.resume).not.toHaveBeenCalled();
});

it("uses the same renderer set for cards and invalidates cursors when its version changes", async () => {
  const f = await history({ stopped: true, card: true });
  const entryRenderers = createLiveEntryRendererSet([
    ["transcript-card", () => ({ render: () => ["saved card"] })],
  ]);
  const full = await readDurableTrace(f.harness, f.id, "full", entryRenderers);
  const page = await readDurableTracePage(f.harness, f.id, { targetEvents: 2, entryRenderers });
  const outline = await readDurableTraceOutline(
    f.harness,
    f.id,
    new MobileRendererRegistry(),
    entryRenderers,
  );
  expect(full.some((event) => event.presentation?.kind === "custom")).toBe(true);
  expect(page.trace).toEqual(full.slice(-2));
  expect(outline.outline.entries.some((entry) => entry.kind === "custom")).toBe(true);
  expect(page.page.traceVersion).toContain(`:r${entryRenderers.version}`);
  expect(outline.outline.traceVersion).toBe(page.page.traceVersion);
  const changed = createLiveEntryRendererSet([
    ["transcript-card", () => ({ render: () => ["new card renderer"] })],
  ]);
  const stale = await readDurableTracePage(f.harness, f.id, {
    cursor: page.page.olderCursor!,
    entryRenderers: changed,
  });
  expect(stale.page.staleCursor).toBe(true);
});

it("stores a user photo in the attachment store and emits a media ref", async () => {
  const f = await history({ stopped: false, image: true });
  const dataDir = makeTempDir("oppi-durable-history-images-");
  const images = { dataDir, sessionId: "session-1" };
  const photo = (events: TraceEvent[]) => events.find((event) => event.text?.startsWith("a photo"));

  const stored = photo(await readDurableTrace(f.harness, f.id, "full", undefined, images));
  expect(stored?.text).toBe("a photo");
  expect(stored?.media).toHaveLength(1);
  const storedPage = photo(
    (
      await readDurableTracePage(f.harness, f.id, {
        attachmentDataDir: dataDir,
        attachmentSessionId: "session-1",
      })
    ).trace,
  );
  expect(storedPage?.media).toHaveLength(1);
});

// The phone expands a tool row wherever it sits: an old call answers with the payload the trace
// shows, and the second lookup of it reads the result's own entry instead of the history above.
it("finds an old tool result in a long conversation with the payload the trace shows", async () => {
  const f = await history({
    stopped: false,
    tool: true,
    diagnostics: true,
    prefix: 200,
    answered: 100,
    after: 900,
  });
  expect(f.records.length).toBeGreaterThan(2000);
  const output = await readDurableToolOutput(f.harness, f.id, "stub-tool");
  const shown = (await readDurableTrace(f.harness, f.id, "full")).find(
    (event) => event.type === "toolResult",
  );
  expect(shown?.toolCallId).toBe("stub-tool");
  expect(output).toEqual({ text: shown?.output, isError: false });
  expect(output?.text).toBe(`retained result\n${TOOL_DIAGNOSTICS[1]!.message}`);
  expect(f.resume).not.toHaveBeenCalled();
});

// The phone paints a tool row from both: the pictures history lists in `details.media`, and any
// left in the text it fetches when the row opens. A picture in both showed twice.
it("lists each picture of a tool result once, in history or in the fetched text", async () => {
  const picture = { type: "image" as const, data: IMAGE_BASE64, mimeType: "image/png" };
  // Base64 the store refuses, so its bytes stay inline.
  const unstorable = { ...picture, data: "not base64!" };
  const inline = `data:image/png;base64,${unstorable.data}`;
  const toolContent = [picture, unstorable, picture];
  const f = await history({ stopped: false, tool: true, toolContent });
  const media = { dataDir: makeTempDir("oppi-durable-history-media-"), sessionId: "session-1" };

  const shown = (await readDurableTrace(f.harness, f.id, "full", undefined, media)).find(
    (event) => event.type === "toolResult",
  );
  // Two blocks are two pictures, even when their bytes are the same.
  expect((shown?.details as { media: unknown[] }).media).toHaveLength(2);
  expect(shown?.output).toBe(inline);
  expect(await readDurableToolOutput(f.harness, f.id, "stub-tool", media)).toEqual({
    text: inline,
    isError: false,
  });
});

it("answers a second lookup of an old tool result with one entry read", async () => {
  const f = await history({ stopped: false, tool: true, prefix: 100, after: 600 });
  const first = await readDurableToolOutput(f.harness, f.id, "stub-tool");
  expect(first).toEqual({ text: "retained result", isError: false });
  // Nothing indexed the history yet: the first lookup scans down to the result.
  expect(await rowsRead(f)).toBeGreaterThan(500);
  f.reads.mockClear();
  expect(await readDurableToolOutput(f.harness, f.id, "stub-tool")).toEqual(first);
  expect(f.reads).toHaveBeenCalledTimes(1);
  expect(await rowsRead(f)).toBe(1);
});

// A result the session writes while the store is open reaches the index through its commit, so
// expanding that row costs one entry read even before anything else scanned the conversation.
it("records a result committed while the store is open", async () => {
  const f = await history({ stopped: false, tool: true });
  // The first lookup is what starts following the store's commits.
  expect(await readDurableToolOutput(f.harness, f.id, "stub-tool")).toEqual({
    text: "retained result",
    isError: false,
  });
  await f.harness.commit(
    (tx) =>
      tx.appendEntry(f.id, {
        kind: "pi.tool-result",
        model: [
          {
            role: "toolResult",
            toolCallId: "late-tool",
            toolName: "bash",
            content: [{ type: "text", text: "late output" }],
            isError: false,
            timestamp: 9,
          },
        ],
      }),
    context,
  );
  f.reads.mockClear();
  expect(await readDurableToolOutput(f.harness, f.id, "late-tool")).toEqual({
    text: "late output",
    isError: false,
  });
  expect(await rowsRead(f)).toBe(1);
});

it("keeps a failed result's error flag", async () => {
  const f = await history({
    stopped: false,
    tool: true,
    toolIsError: true,
    prefix: 100,
    after: 500,
  });
  const failed = { text: "retained result", isError: true };
  expect(await readDurableToolOutput(f.harness, f.id, "stub-tool")).toEqual(failed);
  f.reads.mockClear();
  expect(await readDurableToolOutput(f.harness, f.id, "stub-tool")).toEqual(failed);
  expect(await rowsRead(f)).toBe(1);
});

// A compaction moves the head and leaves the entries behind it; an indexed result keeps reading
// its own entry across one, so nothing has to invalidate the index.
it("reads an indexed result a later compaction left behind the head", async () => {
  const f = await history({ stopped: false, tool: true, prefix: 600, compact: true });
  const first = await readDurableToolOutput(f.harness, f.id, "stub-tool");
  expect(first).toEqual({ text: "retained result", isError: false });
  f.reads.mockClear();
  expect(await readDurableToolOutput(f.harness, f.id, "stub-tool")).toEqual(first);
  expect(await rowsRead(f)).toBe(1);
});

// A retried tool stores more than one result for one call id. The newest answers, as the scan
// reads them, and the index keeps that one rather than the older it reached on its way.
it("keeps the newest result when a call stored more than one", async () => {
  const f = await history({ stopped: false, tool: true });
  const store = (text: string) =>
    f.harness.commit(
      (tx) =>
        tx.appendEntry(f.id, {
          kind: "pi.tool-result",
          model: [
            {
              role: "toolResult",
              toolCallId: "retried-tool",
              toolName: "bash",
              content: [{ type: "text", text }],
              isError: false,
              timestamp: 9,
            },
          ],
        }),
      context,
    );
  await store("first attempt");
  await store("second attempt");
  expect(await readDurableToolOutput(f.harness, f.id, "retried-tool")).toEqual({
    text: "second attempt",
    isError: false,
  });
  f.reads.mockClear();
  expect(await readDurableToolOutput(f.harness, f.id, "retried-tool")).toEqual({
    text: "second attempt",
    isError: false,
  });
  expect(await rowsRead(f)).toBe(1);
});
