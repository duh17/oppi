import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import {
  createAssistantMessageEventStream,
  type AssistantMessage,
  type AssistantMessageEventStream,
  type Provider,
} from "@earendil-works/pi-ai";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxThinking,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import {
  Harness,
  createRegistry,
  type Conversation,
  type SubmissionDraft,
} from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { DurableInputCards } from "../src/durable-ui.js";
import { agentMessageEntry } from "../src/shared/agent-message.js";
import { userInputEntry, withPromptContext } from "../src/shared/prompt-context.js";
import {
  CONVERSATION_FRAME_INTERVAL_MS,
  attachConversationStream,
  readOlderConversationEntries,
  type ConversationStreamClock,
} from "../src/durable-conversation-stream.js";
import { readDurableTrace } from "../src/durable-history.js";
import { messageMediaStore } from "../src/durable-message-media.js";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { withMobileRenderSegments } from "../src/session-trace-service.js";
import type { ConversationStreamServerMessage } from "../src/types.js";

// Golden equivalence fixture for the Apple conversation replica: every stream frame one
// client received for a real Harness conversation, and the trace the same conversation
// reads as through the mobile trace route (`view=full`, presentation segments). The Apple
// test replays the frames and must project exactly that trace. Written only by
// `npm run protocol:fixtures:update`. The temp folder and the clock times the run produced are
// written as fixed stand-ins, so regenerating only changes the file when the stream changed.

export const CONVERSATION_STREAM_GOLDEN_FILE = fileURLToPath(
  new URL("../../protocol/conversation-stream-golden.json", import.meta.url),
);

const PNG_1X1 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const INTERRUPTED = Array.from({ length: 60 }, (_, index) => `partial${index}`).join(" ");

/** Stand-ins for the run's temp folder and for every clock time the run produced. */
const GOLDEN_DIR = "/tmp/oppi-conversation-golden";
const GOLDEN_TIME = 1_800_000_000_000;

/**
 * Yields past every queued microtask (SQLite reads, commit observers, presentation passes).
 * Determinism relies on presentation passes finishing within one `setImmediate`, which holds
 * because `node:sqlite` reads are synchronous; async file I/O in a presentation pass would make
 * frames timing-dependent again.
 */
const drainMicrotasks = () => new Promise<void>((resolve) => setImmediate(resolve));

/**
 * Virtual clock shared by `Harness` (`partialIntervalMs`, `outputIntervalMs`, `persistWithinMs`)
 * and `ConversationStreamSubscription` (`CONVERSATION_FRAME_INTERVAL_MS`). Timers fire only when
 * `advance()` steps time forward, removing wall-clock races from frame batching and partial flushes.
 */
class DeterministicClock implements ConversationStreamClock {
  private current: number;
  private nextId = 1;
  private readonly timers = new Map<number, { due: number; fn: () => void }>();

  constructor(start: number) {
    this.current = start;
  }

  now = (): number => this.current;

  setTimer = (fn: () => void, ms: number): (() => void) => {
    const id = this.nextId++;
    this.timers.set(id, { due: this.current + Math.max(0, ms), fn });
    return () => {
      this.timers.delete(id);
    };
  };

  async advance(ms: number): Promise<void> {
    await drainMicrotasks();
    const target = this.current + ms;
    for (;;) {
      let earliestId: number | undefined;
      let earliest: { due: number; fn: () => void } | undefined;
      for (const [id, timer] of this.timers) {
        if (timer.due > target) continue;
        if (
          !earliest ||
          timer.due < earliest.due ||
          (timer.due === earliest.due && id < earliestId!)
        ) {
          earliest = timer;
          earliestId = id;
        }
      }
      if (!earliest || earliestId === undefined) break;
      this.timers.delete(earliestId);
      this.current = earliest.due;
      earliest.fn();
      await drainMicrotasks();
    }
    this.current = target;
  }
}

function waitForAbort(signal: AbortSignal | undefined): Promise<void> {
  if (!signal || signal.aborted) return Promise.resolve();
  return new Promise<void>((resolve) => {
    signal.addEventListener("abort", () => resolve(), { once: true });
  });
}

/**
 * Rewrites the temp folder to `GOLDEN_DIR` and each `timestamp` or card `at` taken during the run
 * (epoch ms or its ISO form) to `GOLDEN_TIME`. Fixed times the script sets itself fall outside the
 * run and stay.
 */
function pinRunValues(
  value: unknown,
  dir: string,
  ranges: ReadonlyArray<readonly [number, number]>,
  key?: string,
): unknown {
  if (key === "timestamp" || key === "at") {
    if (typeof value === "number" && ranges.some(([lo, hi]) => value >= lo && value <= hi))
      return GOLDEN_TIME;
    if (typeof value === "string") {
      const ms = Date.parse(value);
      if (ranges.some(([lo, hi]) => ms >= lo && ms <= hi))
        return new Date(GOLDEN_TIME).toISOString();
    }
  }
  if (typeof value === "string") return value.split(dir).join(GOLDEN_DIR);
  if (Array.isArray(value)) return value.map((item) => pinRunValues(item, dir, ranges));
  if (value && typeof value === "object") {
    return Object.fromEntries(
      Object.entries(value).map(([name, inner]) => [
        name,
        pinRunValues(inner, dir, ranges, name),
      ]),
    );
  }
  return value;
}

type StreamScript = (
  outer: AssistantMessageEventStream,
  message: AssistantMessage,
  signal: AbortSignal | undefined,
) => Promise<void>;

export async function buildConversationStreamGolden(): Promise<string> {
  const start = Date.now();
  const clock = new DeterministicClock(GOLDEN_TIME);
  const flushFrames = () => clock.advance(CONVERSATION_FRAME_INTERVAL_MS);
  const dir = mkdtempSync(join(tmpdir(), "oppi-conversation-golden-"));
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });

  // Instant faux provider for deterministic usage/cache accounting; the wrapper below paces
  // streaming deltas and frame flushes against `clock` instead of wall-clock timers.
  const faux = fauxProvider();
  let callIndex = 0;
  let resolveInterruptedPartial!: () => void;
  const interruptedPartialFlushed = new Promise<void>((resolve) => {
    resolveInterruptedPartial = resolve;
  });

  const scripts = new Map<number, StreamScript>([
    // Turn 1: flush two live frames (initial partial + text append op) before the tool call lands.
    [
      1,
      async (outer, message) => {
        const partial: AssistantMessage = { ...message, content: [], stopReason: "pending" };
        outer.push({ type: "start", partial: structuredClone(partial) });

        const thinking = message.content[0];
        if (thinking?.type !== "thinking") throw new Error("expected thinking block in call 1");
        partial.content = [...partial.content, { type: "thinking", thinking: "" }];
        outer.push({ type: "thinking_start", contentIndex: 0, partial: structuredClone(partial) });
        partial.content[0] = { type: "thinking", thinking: thinking.thinking };
        outer.push({
          type: "thinking_delta",
          contentIndex: 0,
          delta: thinking.thinking,
          partial: structuredClone(partial),
        });
        outer.push({
          type: "thinking_end",
          contentIndex: 0,
          content: thinking.thinking,
          partial: structuredClone(partial),
        });

        const text = message.content[1];
        if (text?.type !== "text") throw new Error("expected text block in call 1");
        const firstChunk = text.text.slice(0, 16);
        const restChunk = text.text.slice(16);
        partial.content = [...partial.content, { type: "text", text: "" }];
        outer.push({ type: "text_start", contentIndex: 1, partial: structuredClone(partial) });
        partial.content[1] = { type: "text", text: firstChunk };
        outer.push({
          type: "text_delta",
          contentIndex: 1,
          delta: firstChunk,
          partial: structuredClone(partial),
        });
        await flushFrames();

        partial.content[1] = { type: "text", text: text.text };
        outer.push({
          type: "text_delta",
          contentIndex: 1,
          delta: restChunk,
          partial: structuredClone(partial),
        });
        await flushFrames();
        outer.push({
          type: "text_end",
          contentIndex: 1,
          content: text.text,
          partial: structuredClone(partial),
        });

        const toolCall = message.content[2];
        if (toolCall?.type !== "toolCall") throw new Error("expected toolCall block in call 1");
        partial.content = [
          ...partial.content,
          { type: "toolCall", id: toolCall.id, name: toolCall.name, arguments: {} },
        ];
        outer.push({ type: "toolcall_start", contentIndex: 2, partial: structuredClone(partial) });
        partial.content[2] = toolCall;
        outer.push({
          type: "toolcall_end",
          contentIndex: 2,
          toolCall,
          partial: structuredClone(partial),
        });

        outer.push({ type: "done", reason: "toolUse", message });
        outer.end(message);
      },
    ],
    // Turn 10 (interrupted): flush a deterministic partial onto `pi.live`, then hold until close aborts.
    [
      11,
      async (outer, message, signal) => {
        const partial: AssistantMessage = { ...message, content: [], stopReason: "pending" };
        outer.push({ type: "start", partial: structuredClone(partial) });
        const text = message.content[0];
        if (text?.type !== "text") throw new Error("expected text block in interrupted call");
        const chunk = text.text.slice(0, 32);
        partial.content = [{ type: "text", text: "" }];
        outer.push({ type: "text_start", contentIndex: 0, partial: structuredClone(partial) });
        partial.content[0] = { type: "text", text: chunk };
        outer.push({
          type: "text_delta",
          contentIndex: 0,
          delta: chunk,
          partial: structuredClone(partial),
        });
        await flushFrames();
        resolveInterruptedPartial();
        await waitForAbort(signal);
        const aborted: AssistantMessage = {
          ...structuredClone(partial),
          stopReason: "aborted",
          errorMessage: "Request was aborted",
          timestamp: clock.now(),
        };
        outer.push({ type: "error", reason: "aborted", error: aborted });
        outer.end(aborted);
      },
    ],
  ]);

  const gateStream = (
    inner: AssistantMessageEventStream,
    signal: AbortSignal | undefined,
  ): AssistantMessageEventStream => {
    const outer = createAssistantMessageEventStream();
    const index = ++callIndex;
    void (async () => {
      try {
        const message = await inner.result();
        // Flush commits queued before this model call (user/system, tool results, compactions).
        await flushFrames();
        const script = scripts.get(index);
        if (script) {
          await script(outer, message, signal);
          return;
        }
        outer.push({
          type: "start",
          partial: { ...message, content: [], stopReason: "pending" },
        });
        if (message.stopReason === "error" || message.stopReason === "aborted") {
          outer.push({ type: "error", reason: message.stopReason, error: message });
          outer.end(message);
          return;
        }
        outer.push({
          type: "done",
          reason: message.stopReason as "stop" | "length" | "toolUse",
          message,
        });
        outer.end(message);
      } catch (error) {
        const failed = fauxAssistantMessage([], {
          stopReason: "error",
          errorMessage: error instanceof Error ? error.message : String(error),
          timestamp: clock.now(),
        });
        outer.push({ type: "error", reason: "error", error: failed });
        outer.end(failed);
      }
    })();
    return outer;
  };

  const gatedProvider: Provider = {
    ...faux.provider,
    stream(model, transcriptContext, options) {
      return gateStream(
        faux.provider.stream(model, transcriptContext, options),
        options?.signal,
      );
    },
    streamSimple(model, transcriptContext, options) {
      return gateStream(
        faux.provider.streamSimple(model, transcriptContext, options),
        options?.signal,
      );
    },
  };

  models.registerNativeProvider(gatedProvider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });
  const registry = createRegistry();
  registry.install(CodingTools);
  const open = async () =>
    Harness.open(
      await openNodeSqliteStorage(join(dir, "golden.sqlite")),
      {
        models,
        registry,
        env: () => new NodeExecutionEnv({ cwd: dir }),
        now: clock.now,
        setTimer: clock.setTimer,
        // Manual compaction keeps only the newest turn, so older history exists to page.
        settings: {
          compaction: {
            enabled: false,
            reserveTokens: 16_384,
            keepRecentTokens: 20,
            backgroundTokens: 0,
          },
        },
      },
      context,
    );
  const renderers = new MobileRendererRegistry();
  // User-message and tool-result images are stored under the session, like the server does at
  // projection time.
  const media = { dataDir: dir, sessionId: "golden-session" };
  const mediaStore = messageMediaStore(media);
  const frames: ConversationStreamServerMessage[] = [];
  const record = (frame: ConversationStreamServerMessage) =>
    frames.push(JSON.parse(JSON.stringify(frame)) as ConversationStreamServerMessage);
  const held = new Set<number>();
  const hold = (frame: ConversationStreamServerMessage) => {
    if (frame.type === "snapshot") held.clear();
    for (const entry of frame.type === "update" ? (frame.entries ?? []) : frame.entries)
      held.add(entry.id);
  };

  let harness = await open();
  try {
    let conversation: Conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: {
          model: { provider: "faux", modelId: "faux-1" },
          tools: [...(CodingTools.tools ?? [])],
          cwd: dir,
        },
      },
      context,
    );
    const id = conversation.id;
    const attach = async (afterEntryId?: number) =>
      attachConversationStream({
        harness,
        conversationId: id,
        renderers,
        media: mediaStore,
        clock,
        ...(afterEntryId !== undefined ? { afterEntryId } : {}),
        send: (frame) => {
          record(frame);
          hold(frame);
        },
      });
    const turn = async (content: SubmissionDraft) => {
      const submission = await conversation.submit(content, context);
      await submission.wait(context);
      await conversation.waitForIdle(context);
      await flushFrames();
    };

    let subscription = await attach();
    faux.setResponses([
      // Thinking, text, and a bash call with terminal output.
      fauxAssistantMessage(
        [
          fauxThinking("The user wants a file listing."),
          fauxText("Listing the files."),
          fauxToolCall("bash", { command: "printf 'README.md\\nsrc\\n'" }, { id: "call-list" }),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("There are two entries: README.md and src."),
      // A failing tool call.
      fauxAssistantMessage(
        [fauxToolCall("bash", { command: "echo boom >&2; exit 3" }, { id: "call-fail" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("The command failed with exit code 3."),
      // A tool result holding an image: it leaves as a stored reference, never its bytes.
      fauxAssistantMessage([fauxToolCall("read", { path: "shot.png" }, { id: "call-shot" })], {
        stopReason: "toolUse",
      }),
      fauxAssistantMessage("The screenshot is a single pixel."),
      fauxAssistantMessage("Thanks for the job report."),
      fauxAssistantMessage("Noted the child's report."),
      fauxAssistantMessage("Renamed total; the PDF still holds."),
      fauxAssistantMessage("Summary of the work so far: listed files, ran a failing command."),
      fauxAssistantMessage(INTERRUPTED),
    ]);

    await turn({ type: "input", content: "List the files" });
    await turn({
      type: "input",
      content: [
        { type: "text", text: "Run the failing command for this image" },
        { type: "image", data: PNG_1X1, mimeType: "image/png" },
      ],
    });
    writeFileSync(join(dir, "shot.png"), Buffer.from(PNG_1X1, "base64"));
    await turn({ type: "input", content: "Read the screenshot" });

    // A display card: an entry without model messages whose data carries a card.
    await conversation.commit(async (tx) => {
      await tx.appendEntry(id, {
        kind: "oppi.notice",
        data: {
          card: {
            title: "Deploy finished",
            subtitle: "staging",
            status: "completed",
            body: "All checks passed.",
            fields: [{ label: "Duration", value: "42s" }],
            accent: "success",
            at: 1_791_650_000_000,
          },
        },
      });
    }, context);
    await flushFrames();

    // An extension-generated input: card metadata first, then the input it names.
    const report = "build ok\nexit 0";
    await conversation.commit(async (tx) => {
      const cards = await tx.doc(DurableInputCards, id);
      cards.requests["job-1"] = {
        title: "Background job 1",
        status: "completed",
        body: "make build",
        fields: [{ label: "Result", value: "Exit 0" }],
        accent: "success",
        output: { kind: "terminal", offset: 0, length: report.length, command: "make build" },
        at: 1_791_650_001_000,
      };
    }, context);
    await turn({ type: "input", content: report, requestId: "job-1" });

    // An agent message: another session's report, placed as `oppi.agent-message`. The
    // header before `textOffset` is for the model only.
    const header = "[Report from session Child]\n\n";
    await turn({
      type: "input",
      content: `${header}Child finished: 3 files changed.`,
      entry: agentMessageEntry(
        {
          kind: "session",
          sessionId: "child-session-1",
          name: "Child",
          intent: "report",
          outcome: "done",
        },
        header.length,
      ),
    });

    // A fresh start: a reset whose hand-off the model reads as a user message; it shows as its
    // card in the stream and the trace alike.
    await conversation.reset("Notes: the child changed 3 files; next, the rename.", context);
    await conversation.waitForIdle(context);
    await flushFrames();

    // A user input with places from panes, placed as `oppi.user-input`: the context block
    // before `textOffset` is for the model only; the entry keeps the places and quotes, without anchors.
    const places = [
      {
        source: "file" as const,
        path: "Sources/App.swift",
        startLine: 12,
        endLine: 14,
        quote: "let total = items.count",
        note: "Rename total.",
      },
      {
        source: "file" as const,
        path: "docs/field-guide.pdf",
        startPage: 2,
        quote: "Tents go above the tree line.",
        note: "Still true?",
      },
    ];
    const placed = withPromptContext("Please fix these.", places);
    await turn({
      type: "input",
      content: placed.text,
      entry: userInputEntry(placed.textOffset, places),
    });

    // A real compaction: the summary request is the next faux answer.
    await conversation.compact(undefined, context);
    await conversation.waitForIdle(context);
    await flushFrames();

    // A restart mid-answer: the retried attempt's partial must never show.
    const interrupted = await conversation.submit(
      { type: "input", content: "Explain it at length" },
      context,
    );
    void interrupted.wait(context).catch(() => undefined);
    await interruptedPartialFlushed;
    await harness.close(context);
    subscription.dispose();
    faux.setResponses([fauxAssistantMessage("A complete answer after the restart.")]);
    harness = await open();
    conversation = (await harness.conversation(id, context))!;
    subscription = await attach(Math.max(...held));
    harness.resume();
    await conversation.waitForIdle(context);
    await flushFrames();

    // Page the history the compaction left out, as a client scrolling up does.
    for (;;) {
      const frame = await readOlderConversationEntries({
        harness,
        conversationId: id,
        renderers,
        media: mediaStore,
        beforeEntryId: Math.min(...held),
      });
      record(frame);
      hold(frame);
      if (!frame.hasOlder) break;
    }
    subscription.dispose();

    const trace = withMobileRenderSegments(
      await readDurableTrace(harness, id, "full", undefined, media),
      renderers,
      true,
      [],
    );
    const recorded = pinRunValues(
      { frames, trace: JSON.parse(JSON.stringify(trace)) as unknown },
      dir,
      [
        [start, Date.now()],
        [GOLDEN_TIME, clock.now()],
      ],
    );
    return `${JSON.stringify(
      {
        _meta: {
          description:
            "Durable conversation stream golden: frames one client received, and the mobile trace of the same conversation. Updated by npm run protocol:fixtures:update",
        },
        ...(recorded as object),
      },
      null,
      2,
    )}\n`;
  } finally {
    await harness.close(context).catch(() => undefined);
    rmSync(dir, { recursive: true, force: true });
  }
}
