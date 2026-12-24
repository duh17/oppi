import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { diffRevisions } from "@earendil-works/chord/delta";
import type { JsonObject } from "@earendil-works/chord/json";
import type { EntryRecord } from "@earendil-works/pi-durable";

import { CONVERSATION_CLIENT_DOCS } from "../src/durable-client-docs.js";
import {
  projectEntry,
  renderToolCall,
  type DocPresenter,
  type ToolPresenter,
} from "../src/shared/durable-conversation-view.js";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { getSessionAttachment } from "../src/session-attachments.js";
import { messageMediaStore } from "../src/durable-message-media.js";

const PNG_1X1 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";

const tools: ToolPresenter = {
  call: () => ({}),
  committedCall: () => undefined,
};

function userEntry(content: unknown[], id = 8): EntryRecord {
  return {
    id,
    conversationId: 3,
    kind: "pi.user",
    model: [{ role: "user", content, timestamp: 1_791_650_000_000 } as never],
  };
}

/** The projected content blocks of the entry's first model message. */
function projectedBlocks(entry: EntryRecord, dataDir: string) {
  const view = projectEntry(
    entry,
    new MobileRendererRegistry(),
    tools,
    {},
    messageMediaStore({
      dataDir,
      sessionId: "s-view",
    }),
  );
  const content = view.model?.[0]?.content;
  if (!Array.isArray(content)) throw new Error("expected content blocks");
  return content as Array<Record<string, unknown>>;
}

describe("conversation entry view: user message images", () => {
  let dataDir: string;

  beforeEach(() => {
    dataDir = mkdtempSync(join(tmpdir(), "oppi-conversation-view-"));
  });
  afterEach(() => {
    rmSync(dataDir, { recursive: true, force: true });
  });

  it("sends a stored image reference instead of its bytes", () => {
    const blocks = projectedBlocks(
      userEntry([
        { type: "text", text: "look at this" },
        { type: "image", data: PNG_1X1, mimeType: "image/png" },
      ]),
      dataDir,
    );

    expect(blocks).toHaveLength(2);
    expect(blocks[0]).toEqual({ type: "text", text: "look at this" });
    expect(blocks[1]).not.toHaveProperty("data");
    expect(blocks[1]?.type).toBe("image");
    expect(blocks[1]?.mimeType).toBe("image/png");
    expect(blocks[1]?.attachment).toMatchObject({
      kind: "image",
      mimeType: "image/png",
      sessionId: "s-view",
      fileName: "user-image.png",
      width: 1,
      height: 1,
    });
    expect(String((blocks[1]?.attachment as { id: string }).id)).toMatch(/^att_user_/);

    // The bytes are in the session attachment store, under this session.
    const manifest = JSON.parse(
      readFileSync(join(dataDir, "session-attachments", "s-view", "manifest.json"), "utf8"),
    ) as { attachments: Array<{ id: string }> };
    expect(manifest.attachments).toHaveLength(1);
    expect(manifest.attachments[0]?.id).toBe((blocks[1]?.attachment as { id: string }).id);
  });

  it("keeps the inline data URI for an image it cannot store", () => {
    const blocks = projectedBlocks(
      userEntry([{ type: "image", data: "not base64!", mimeType: "image/png" }]),
      dataDir,
    );

    expect(blocks[0]).toEqual({ type: "image", data: "not base64!", mimeType: "image/png" });
  });

  it("keeps block order when a message mixes a stored image and an inline fallback", () => {
    const blocks = projectedBlocks(
      userEntry([
        { type: "image", data: "not base64!", mimeType: "image/jpeg" },
        { type: "image", data: PNG_1X1, mimeType: "image/png" },
      ]),
      dataDir,
    );

    // The unstorable block keeps its bytes and its place; the stored one is a reference.
    expect(blocks[0]).toEqual({ type: "image", data: "not base64!", mimeType: "image/jpeg" });
    expect(blocks[1]).not.toHaveProperty("data");
    expect(String((blocks[1]?.attachment as { id: string }).id)).toMatch(/^att_user_/);
  });

  it("leaves images inline when projection has no attachment scope", () => {
    const view = projectEntry(
      userEntry([{ type: "image", data: PNG_1X1, mimeType: "image/png" }]),
      new MobileRendererRegistry(),
      tools,
    );
    const content = view.model?.[0]?.content as Array<Record<string, unknown>>;

    expect(content[0]).toEqual({ type: "image", data: PNG_1X1, mimeType: "image/png" });
  });

  it("stores the same image once across projections", () => {
    const entry = userEntry([{ type: "image", data: PNG_1X1, mimeType: "image/png" }]);
    const first = projectedBlocks(entry, dataDir)[0]?.attachment as { id: string };
    const second = projectedBlocks(entry, dataDir)[0]?.attachment as { id: string };

    expect(second.id).toBe(first.id);
    const manifest = JSON.parse(
      readFileSync(join(dataDir, "session-attachments", "s-view", "manifest.json"), "utf8"),
    ) as { attachments: unknown[] };
    expect(manifest.attachments).toHaveLength(1);
  });
});

describe("conversation entry view: tool result images", () => {
  let dataDir: string;

  beforeEach(() => {
    dataDir = mkdtempSync(join(tmpdir(), "oppi-conversation-view-"));
  });
  afterEach(() => {
    rmSync(dataDir, { recursive: true, force: true });
  });

  function toolResultEntry(content: unknown[], details?: unknown): EntryRecord {
    return {
      id: 12,
      conversationId: 3,
      kind: "pi.tool-result",
      model: [
        {
          role: "toolResult",
          toolCallId: "call-shot",
          toolName: "read",
          content,
          isError: false,
          ...(details !== undefined ? { details } : {}),
          timestamp: 1_791_650_000_000,
        } as never,
      ],
    };
  }

  // A snapshot of the newest entries inlined every screenshot a tool returned; a few dozen
  // of them outgrew the client's 16 MiB message limit and the session could not open.
  it("sends a stored reference and lists it in details.media instead of the bytes", async () => {
    const view = projectEntry(
      toolResultEntry([
        { type: "image", data: PNG_1X1, mimeType: "image/png" },
        { type: "text", text: "Read image file [image/png]" },
      ]),
      new MobileRendererRegistry(),
      tools,
      {},
      messageMediaStore({ dataDir, sessionId: "s-view" }),
    );

    expect(JSON.stringify(view)).not.toContain(PNG_1X1);
    const message = view.model?.[0] as {
      content: Array<Record<string, unknown>>;
      details?: unknown;
    };
    const attachment = message.content[0]?.attachment as Record<string, unknown>;
    expect(message.content[0]).toEqual({ type: "image", mimeType: "image/png", attachment });
    expect(attachment).toMatchObject({ kind: "image", mimeType: "image/png", width: 1, height: 1 });
    // The id the live tool event stores the image under, so both reach the same record.
    expect(String(attachment.id)).toMatch(/^att_call-shot_/);
    expect(message.content[1]).toEqual({ type: "text", text: "Read image file [image/png]" });
    expect(message.details).toEqual({ media: [attachment] });

    // The session attachment route serves the bytes.
    const stored = await getSessionAttachment(dataDir, "s-view", String(attachment.id));
    expect(stored && readFileSync(stored.path).toString("base64")).toBe(PNG_1X1);
  });

  it("keeps the tool's own details beside the stored media", () => {
    const view = projectEntry(
      toolResultEntry([{ type: "image", data: PNG_1X1, mimeType: "image/png" }], {
        expandedText: "one pixel",
      }),
      new MobileRendererRegistry(),
      tools,
      {},
      messageMediaStore({ dataDir, sessionId: "s-view" }),
    );
    const details = (view.model?.[0] as { details?: Record<string, unknown> }).details;
    expect(details?.expandedText).toBe("one pixel");
    expect(details?.media).toHaveLength(1);
  });
});

// Classic stores a tool's audio as the event arrives (`materializeAgentEventMedia`), so the voice
// card plays from the session attachment route. A durable session commits the result without that
// step, and its projection is the only place left to store the bytes.
describe("conversation entry view: tool result audio", () => {
  let dataDir: string;
  let audioRoot: string;

  beforeEach(() => {
    dataDir = mkdtempSync(join(tmpdir(), "oppi-conversation-view-"));
    audioRoot = mkdtempSync(join(tmpdir(), "oppi-voice-"));
  });
  afterEach(() => {
    rmSync(dataDir, { recursive: true, force: true });
    rmSync(audioRoot, { recursive: true, force: true });
  });

  const WAV = Buffer.from("RIFF\u0000\u0000\u0000\u0000WAVEfmt ", "latin1");

  function toolResultEntry(details: unknown): EntryRecord {
    return {
      id: 14,
      conversationId: 3,
      kind: "pi.tool-result",
      model: [
        {
          role: "toolResult",
          toolCallId: "call-voice",
          toolName: "speak",
          content: [{ type: "text", text: "Voice message" }],
          isError: false,
          details,
          timestamp: 1_791_650_000_000,
        } as never,
      ],
    };
  }

  type AudioDetails = {
    kind?: string;
    text?: string;
    playbackBehavior?: string;
    audio?: Record<string, unknown>;
    media?: Array<Record<string, unknown>>;
  };

  /** The projected `details` of the entry, projected with trusted audio roots when given. */
  function projectAudio(
    entry: EntryRecord,
    trustedSourceRoots?: string[],
  ): {
    details: AudioDetails;
    wire: string;
  } {
    const view = projectEntry(
      entry,
      new MobileRendererRegistry(),
      tools,
      {},
      messageMediaStore({
        dataDir,
        sessionId: "s-voice",
        ...(trustedSourceRoots ? { trustedSourceRoots } : {}),
      }),
    );
    const message = view.model?.[0] as { details?: AudioDetails };
    return { details: message.details ?? {}, wire: JSON.stringify(view) };
  }

  const manifest = () => {
    const path = join(dataDir, "session-attachments", "s-voice", "manifest.json");
    return existsSync(path)
      ? (JSON.parse(readFileSync(path, "utf8")) as { attachments: Array<{ id: string }> })
      : undefined;
  };

  it("stores a clip the tool handed over by path and sends the attachment the card plays", async () => {
    const sourcePath = join(audioRoot, "reply.wav");
    writeFileSync(sourcePath, WAV);

    const { details, wire } = projectAudio(
      toolResultEntry({
        kind: "audio_presentation",
        text: "Here is the recorded answer.",
        playbackBehavior: "playNow",
        audio: {
          kind: "audio",
          mimeType: "audio/wav",
          path: sourcePath,
          fileName: "reply.wav",
          durationSeconds: 2.5,
        },
      }),
      [audioRoot],
    );

    // The card keeps its transcript and playback behavior, and plays from stored bytes.
    expect(details.kind).toBe("audio_presentation");
    expect(details.text).toBe("Here is the recorded answer.");
    expect(details.playbackBehavior).toBe("playNow");
    expect(details.audio).toMatchObject({
      kind: "audio",
      mimeType: "audio/wav",
      fileName: "reply.wav",
      durationSeconds: 2.5,
    });
    expect(String(details.audio?.id)).toMatch(/^att_call-voice_/);
    expect(details.audio).not.toHaveProperty("path");
    expect(details.audio).not.toHaveProperty("base64");
    // The local path is server-private; the stream never carries it.
    expect(wire).not.toContain(audioRoot);
    // Listed like trace history lists stored media, which is where a tool row looks.
    expect(details.media).toEqual([details.audio]);

    const stored = await getSessionAttachment(dataDir, "s-voice", String(details.audio?.id));
    expect(stored?.record).toMatchObject({ kind: "audio", toolCallId: "call-voice" });
    expect(stored ? readFileSync(stored.path) : null).toEqual(WAV);
  });

  it("stores base64 audio bytes a tool inlined", async () => {
    const { details, wire } = projectAudio(
      toolResultEntry({
        kind: "audio_presentation",
        text: "Voice message",
        audio: { kind: "audio", mimeType: "audio/wav", base64: WAV.toString("base64") },
      }),
    );

    expect(String(details.audio?.id)).toMatch(/^att_call-voice_/);
    expect(wire).not.toContain(WAV.toString("base64"));
    const stored = await getSessionAttachment(dataDir, "s-voice", String(details.audio?.id));
    expect(stored ? readFileSync(stored.path) : null).toEqual(WAV);
  });

  it("drops an audio path outside the trusted roots and keeps the card", () => {
    const outsidePath = join(dataDir, "not-voice.wav");
    writeFileSync(outsidePath, WAV);

    const { details, wire } = projectAudio(
      toolResultEntry({
        kind: "audio_presentation",
        text: "Here it is.",
        audio: { kind: "audio", mimeType: "audio/wav", path: outsidePath },
      }),
      [audioRoot],
    );

    expect(details.text).toBe("Here it is.");
    expect(details.audio).toBeDefined();
    expect(details.audio).not.toHaveProperty("id");
    expect(details.audio).not.toHaveProperty("path");
    expect(wire).not.toContain("not-voice.wav");
    expect(details.media).toBeUndefined();
    expect(manifest()).toBeUndefined();
  });

  it("stores the same clip once across projections", async () => {
    const sourcePath = join(audioRoot, "reply.wav");
    writeFileSync(sourcePath, WAV);
    const entry = toolResultEntry({
      kind: "audio_presentation",
      text: "Here it is.",
      audio: { kind: "audio", mimeType: "audio/wav", path: sourcePath },
    });

    const first = projectAudio(entry, [audioRoot]).details.audio?.id;
    const second = projectAudio(entry, [audioRoot]).details.audio?.id;

    expect(second).toBe(first);
    expect(manifest()?.attachments).toHaveLength(1);
  });

  it("leaves audio as committed when projection has no media scope", () => {
    const view = projectEntry(
      toolResultEntry({
        kind: "audio_presentation",
        text: "Here it is.",
        audio: { kind: "audio", mimeType: "audio/wav", path: "/tmp/reply.wav" },
      }),
      new MobileRendererRegistry(),
      tools,
    );
    const details = (view.model?.[0] as { details?: AudioDetails }).details;

    expect(details?.audio).toMatchObject({ kind: "audio", path: "/tmp/reply.wav" });
  });
});

/** The projected content blocks of an assistant entry. */
function assistantBlocks(content: unknown[]): Array<Record<string, unknown>> {
  const entry: EntryRecord = {
    id: 9,
    conversationId: 3,
    kind: "pi.assistant",
    model: [{ role: "assistant", content, timestamp: 1_791_650_000_000 } as never],
  };
  const view = projectEntry(entry, new MobileRendererRegistry(), tools);
  const projected = view.model?.[0]?.content;
  if (!Array.isArray(projected)) throw new Error("expected content blocks");
  return projected as Array<Record<string, unknown>>;
}

describe("conversation entry view: tool call arguments", () => {
  it("resolves a falsy call's arguments from its partialJson and drops the raw text", () => {
    const [block] = assistantBlocks([
      {
        type: "toolCall",
        id: "call-1",
        name: "bash",
        arguments: "",
        partialJson: '{"command":"ls"}',
      },
    ]);

    expect(block).toEqual({
      type: "toolCall",
      id: "call-1",
      name: "bash",
      arguments: { command: "ls" },
    });
    expect(block).not.toHaveProperty("partialJson");
  });

  it("keeps a call's arguments as they are and drops its streamed text", () => {
    const [block] = assistantBlocks([
      {
        type: "toolCall",
        id: "call-2",
        name: "read",
        arguments: { path: "a.ts" },
        partialJson: '{"path":"a.ts"}',
      },
    ]);

    expect(block).toEqual({
      type: "toolCall",
      id: "call-2",
      name: "read",
      arguments: { path: "a.ts" },
    });
  });

  it("leaves a call without arguments when neither source is an object", () => {
    const [block] = assistantBlocks([
      { type: "toolCall", id: "call-3", name: "bash", partialJson: '{"comm' },
    ]);

    expect(block).toEqual({ type: "toolCall", id: "call-3", name: "bash" });
  });

  it("renders a falsy call's row from its resolved arguments", () => {
    const renderers = new MobileRendererRegistry();
    const entry: EntryRecord = {
      id: 9,
      conversationId: 3,
      kind: "pi.assistant",
      model: [
        {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "call-4",
              name: "bash",
              arguments: "",
              partialJson: '{"command":"ls -la"}',
            },
          ],
          timestamp: 1_791_650_000_000,
        } as never,
      ],
    };
    const view = projectEntry(entry, renderers, {
      call: (name, args) => renderToolCall(renderers, name, args),
      committedCall: () => undefined,
    });

    // The block and the row presentation read the same resolved arguments.
    expect(view.model?.[0]?.content).toEqual([
      { type: "toolCall", id: "call-4", name: "bash", arguments: { command: "ls -la" } },
    ]);
    const segments = view.toolCalls?.["call-4"]?.callSegments?.map((segment) => segment.text);
    expect(segments?.join("")).toContain("ls -la");
  });

  it("keeps text and thinking signatures on the server", () => {
    const blocks = assistantBlocks([
      { type: "thinking", thinking: "plan", signature: "c2ln" },
      { type: "text", text: "hi", signature: "c2ln" },
    ]);

    expect(blocks).toEqual([
      { type: "thinking", thinking: "plan" },
      { type: "text", text: "hi" },
    ]);
  });
});

describe("conversation entry view: tool result diagnostics", () => {
  const toolsForView: ToolPresenter = {
    call: () => ({}),
    committedCall: () => undefined,
  };
  const truncated = "Output truncated to its end: 12 lines, 900 bytes dropped";

  function toolResultEntry(content: unknown[], diagnostics: unknown[]): EntryRecord {
    return {
      id: 11,
      conversationId: 3,
      kind: "pi.tool-result",
      model: [
        {
          role: "toolResult",
          toolCallId: "call-1",
          toolName: "bash",
          content,
          isError: false,
          timestamp: 1_791_650_000_000,
        } as never,
      ],
      data: { diagnostics },
    } as EntryRecord;
  }

  it("sends the tool's output without the block pi-durable adds for the model", () => {
    const view = projectEntry(
      toolResultEntry(
        [
          { type: "text", text: "kept lines" },
          { type: "text", text: `<harness>\n[info] read\n[warn] ${truncated}\n</harness>` },
        ],
        [
          { severity: "info", message: "read" },
          { severity: "warn", message: truncated },
        ],
      ),
      new MobileRendererRegistry(),
      toolsForView,
    );

    expect(view.model?.[0]?.content).toEqual([{ type: "text", text: `kept lines\n${truncated}` }]);
    expect(JSON.stringify(view)).not.toContain("<harness>");
  });
});

describe("conversation live view", () => {
  const live = CONVERSATION_CLIENT_DOCS.find((spec) => spec.kind === "pi.live");
  if (!live) throw new Error("pi.live has no client projection");
  const presenter: DocPresenter = {
    call: () => ({}),
    committedCall: () => undefined,
    queuedInput: () => undefined,
    rowStream: () => undefined,
    taskStartedAt: () => undefined,
    nestedCallDisplay: () => undefined,
  };
  const project = (value: object) => live.project(value as JsonObject, presenter);

  type Streaming = {
    generation: { message: { content: Array<Record<string, unknown>> } };
    [key: string]: unknown;
  };
  const blocksOf = (view: JsonObject) =>
    ((view as Streaming).generation.message.content as Array<Record<string, unknown>>) ?? [];
  /** A `pi.live` revision whose generation answers with `content`. */
  const revision = (content: Array<Record<string, unknown>>, tools?: unknown[]): object => ({
    run: { taskId: 7, inputs: [3] },
    generation: {
      attempt: 1,
      message: { role: "assistant", content, stopReason: "pending", timestamp: 1_791_650_003_000 },
    },
    ...(tools ? { tools } : {}),
  });

  it("projects the streaming message like an entry and resolves a call's arguments", () => {
    const view = project(
      revision([
        { type: "thinking", thinking: "plan", signature: "c2ln" },
        {
          type: "toolCall",
          id: "call-1",
          name: "bash",
          arguments: "",
          partialJson: '{"command":"ls"}',
        },
      ]),
    );

    const message = (view as Streaming).generation.message as Record<string, unknown>;
    expect(Object.keys(message).sort()).toEqual(["content", "role", "stopReason", "timestamp"]);
    expect(blocksOf(view)).toEqual([
      { type: "thinking", thinking: "plan" },
      { type: "toolCall", id: "call-1", name: "bash", arguments: { command: "ls" } },
    ]);
    expect(JSON.stringify(view)).not.toContain("partialJson");
    expect(JSON.stringify(view)).not.toContain("signature");
  });

  it("projects an unchanged block and generation to the identical object", () => {
    // What a pi-durable commit does: the unchanged paths are shared, the grown one is new.
    const thinking = { type: "thinking", thinking: "plan", signature: "c2ln" };
    const answer = (text: string) => revision([thinking, { type: "text", text }]);
    const first = project(answer("Hel"));
    const next = project(answer("Hello"));

    expect(blocksOf(next)[0]).toBe(blocksOf(first)[0]);
    expect(blocksOf(next)[1]).not.toBe(blocksOf(first)[1]);
    // The changed block is still an append, so a frame costs the new text.
    expect(diffRevisions(first, next)).toEqual([
      ["a", ["generation", "message", "content", 1, "text"], "lo"],
    ]);

    // Nothing under the generation changed: a tool-round update reuses it whole.
    const shared = {
      attempt: 1,
      message: { role: "assistant", content: [thinking], timestamp: 2 },
    };
    const withTools = project({
      generation: shared,
      tools: [{ callId: "a", name: "bash", status: "running" }],
    });
    const laterTools = project({
      generation: shared,
      tools: [{ callId: "a", name: "bash", status: "running", output: "x" }],
    });
    expect((laterTools as Streaming).generation).toBe((withTools as Streaming).generation);
  });

  it("sends a script call's details sanitized, none over the limit, and when a running one started", () => {
    const slot = (key: string, taskId: number, status: string, details: unknown) => ({
      callId: `a/${key}`,
      parentCallId: "a",
      parentTaskId: 1,
      taskId,
      name: "probe",
      status,
      arguments: {},
      details,
      ...(status === "done" ? { summary: { isError: false } } : {}),
    });
    const view = live.project(
      {
        tools: [{ callId: "a", name: "codemode", status: "running" }],
        nestedTools: [
          slot("c1", 2, "done", { conversationId: 4, fullOutputPath: "/private/out" }),
          slot("c2", 3, "running", { text: "x".repeat(9 * 1024) }),
          slot("c3", 4, "sleeping", { conversationId: 5 }),
        ],
      } as unknown as JsonObject,
      { ...presenter, taskStartedAt: (taskId) => (taskId === 1 ? undefined : 1_000 + taskId) },
    ) as { nestedCalls: Record<string, { calls: Array<Record<string, unknown>> }> };

    const [done, large, parked] = view.nestedCalls.a!.calls;
    expect(done).toMatchObject({ status: "ok", details: { conversationId: 4 } });
    expect(done).not.toHaveProperty("startedAt");
    expect(JSON.stringify(view)).not.toContain("/private/out");
    expect(large).toMatchObject({ status: "running", startedAt: 1_003 });
    expect(large).not.toHaveProperty("details");
    expect(parked).toMatchObject({ details: { conversationId: 5 }, startedAt: 1_004 });
  });
});
