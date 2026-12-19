/**
 * Client projection of a durable conversation for the conversation stream:
 * which documents clients replicate, the fields entries and `pi.live` carry (tool presentation
 * included), and the queue `pi.inbox` shows. Pure functions over committed values and decided
 * presentation; the room in `durable-conversation-stream.ts` owns state and delivery.
 */
import type { Message } from "@earendil-works/pi-ai";
import {
  AgentDoc,
  InboxDoc,
  LiveDoc,
  UsageDoc,
  type ConversationDocToken,
  type EntryRecord,
  type InboxState,
  type JsonObject,
  type LiveState,
  type NestedToolSlot,
  type ToolSlot,
} from "@earendil-works/pi-durable";
import type { JsonValue } from "@earendil-works/chord/json";
import type { OppiToolLiveStream } from "./durable-extension-api.js";
import { DurableUIClientDoc, entryDisplay, sanitizeTranscriptCard } from "./durable-ui.js";
import { DURABLE_FAILURE_ENTRY_KIND } from "./transcript-card.js";
import { agentMessageOrigin } from "../plugins/subagents/agent-message.js";
import { userInputData } from "./prompt-context.js";
import { normalizeAudioPresentationDetails } from "./audio-presentation.js";
import { clientToolResult } from "./durable-tool-result-content.js";
import { formatCacheMissNotice, type CacheMissNotice } from "./cache-miss.js";
import type { MobileRendererRegistry } from "./mobile-renderer.js";
import { resolveToolArguments } from "./tool-call-arguments.js";
import { durableNestedCalls } from "./tool-nested-calls.js";
import { liveNestedCallsWith, type NestedCallDisplay } from "./tool-nested-calls-core.js";
import type {
  ConversationEntryCard,
  ConversationEntryView,
  ConversationMessageView,
  ConversationQueueView,
  ConversationToolCallView,
  ConversationToolResultView,
  MessageQueueItem,
  NestedToolCalls,
  ToolDisplay,
} from "./types.js";
import { sanitizeToolResultDetails } from "./visual-schema.js";
import { asRecord } from "./json-shape.js";
import { utf8ByteLength, utf8Prefix } from "./utf8.js";

/**
 * Visibility metadata: a conversation document clients replicate. Every other
 * document stays on the server. `view` projects the committed value for clients
 * and must be pure; without it the committed value is sent as is.
 */
export interface ClientDoc<T extends JsonObject> {
  readonly doc: ConversationDocToken<T>;
  readonly client: true;
  /** Part of the live tail: also sent to a `live` mode attach, which gets no entries. */
  readonly live?: true;
  readonly view?: (value: T, presenter: DocPresenter) => object;
}

/** Tool presentation shared by entry views and the live view. */
export interface ToolPresenter {
  call(name: string, args: unknown): ConversationToolCallView;
  /** Name and arguments of a committed tool call in the active entries. */
  committedCall(callId: string): { name: string; args: unknown } | undefined;
}

/**
 * Presentation a document view reads: tools, and how the queue shows each queued input.
 * The room decides queued inputs in its presentation passes (`readQueuedInput`, input-card
 * receipts), since both depend on state outside `pi.inbox`.
 */
export interface DocPresenter extends ToolPresenter {
  /** The queue item for submission `id`; undefined for an extension-generated input. */
  queuedInput(id: number): MessageQueueItem | undefined;
  /**
   * The live stream an extension named on running call `callId`'s row
   * (`oppiHost().sessionLiveStreams`), which its `pi.live` slot shows as `details.liveStream`.
   */
  rowStream(callId: string): OppiToolLiveStream | undefined;
  /**
   * When running task `taskId` started (its record's `startedAt`), once the room has read it;
   * a nested call's live record shows it as `startedAt`.
   */
  taskStartedAt(taskId: number): number | undefined;
  /** How a nested call to tool `name` is named and drawn, from its `details` when it has them. */
  nestedCallDisplay(name: string, details: unknown): ToolDisplay | undefined;
}

/** A client document with its value type erased, for iteration. */
export interface ClientDocSpec {
  readonly kind: string;
  readonly live: boolean;
  readonly doc: ConversationDocToken<JsonObject>;
  project(value: JsonObject, presenter: DocPresenter): JsonObject;
}

function clientDoc<T extends JsonObject>(spec: ClientDoc<T>): ClientDocSpec {
  const view = spec.view;
  return {
    kind: spec.doc.definition.kind,
    live: spec.live === true,
    doc: spec.doc as unknown as ConversationDocToken<JsonObject>,
    project: (value, presenter) => (view ? view(value as T, presenter) : value) as JsonObject,
  };
}

/**
 * The documents clients replicate. Pi built-ins Oppi shows (`pi.provider` stays
 * private), then extension documents that declare themselves client-visible.
 */
export const CONVERSATION_CLIENT_DOCS: readonly ClientDocSpec[] = [
  clientDoc({
    doc: LiveDoc,
    client: true,
    live: true,
    view: (value, presenter) => liveView(value, presenter, liveProjection),
  }),
  clientDoc({ doc: InboxDoc, client: true, live: true, view: queueView }),
  clientDoc({ doc: AgentDoc, client: true }),
  clientDoc({ doc: UsageDoc, client: true }),
  clientDoc(DurableUIClientDoc),
];

function argsRecord(args: unknown): Record<string, unknown> {
  return asRecord(args) ?? {};
}

/** Tool calls in an assistant message, in content order. */
export function toolCallsOf(message: unknown): Array<{ id: string; name: string; args: unknown }> {
  const content = asRecord(message)?.content;
  if (!Array.isArray(content)) return [];
  const calls = [];
  for (const block of content) {
    const record = asRecord(block);
    if (record?.type !== "toolCall") continue;
    if (typeof record.id !== "string" || typeof record.name !== "string") continue;
    calls.push({ id: record.id, name: record.name, args: resolveToolArguments(record) });
  }
  return calls;
}

/** The same call presentation as classic `tool_start`. */
export function renderToolCall(
  renderers: MobileRendererRegistry,
  name: string,
  args: unknown,
): ConversationToolCallView {
  const callSegments = renderers.renderCall(name, argsRecord(args));
  const display = renderers.toolDisplay(name);
  const inputPresentation = renderers.inputPresentation(name);
  const outputPresentation = renderers.outputPresentation(name);
  return {
    ...(callSegments ? { callSegments } : {}),
    ...(display ? { display } : {}),
    ...(inputPresentation ? { inputPresentation } : {}),
    ...(outputPresentation ? { outputPresentation } : {}),
  };
}

/** The same result presentation as classic `tool_end` and trace history. */
function renderToolResult(
  renderers: MobileRendererRegistry,
  message: Extract<Message, { role: "toolResult" }>,
  rawDetails: unknown,
  details: unknown,
  output: string,
): ConversationToolResultView {
  const resultSegments = renderers.renderResult(
    message.toolName,
    details,
    message.isError === true,
    output,
  );
  const outputPresentation = renderers.outputPresentation(message.toolName, rawDetails);
  const display = renderers.toolDisplay(message.toolName, undefined, rawDetails);
  const nestedCalls = durableNestedCalls(message.toolCallId, rawDetails, (name, callDetails) =>
    renderers.toolDisplay(name, undefined, callDetails),
  );
  return {
    ...(resultSegments ? { resultSegments } : {}),
    ...(outputPresentation ? { outputPresentation } : {}),
    outputAvailability: renderers.outputAvailability(rawDetails),
    ...(display ? { display } : {}),
    ...(nestedCalls ? { nestedCalls } : {}),
  };
}

/**
 * How the trace shows an entry beyond its content, decided by the caller from state outside
 * the entry: `inputCard` from `readDurableInputCards`, `hidden` from `isRecoveredPartial`,
 * `cacheMiss` from the conversation's earlier answers (`replayCacheMissHistory`).
 */
export interface EntryPresentation {
  inputCard?: ConversationEntryCard;
  hidden?: boolean;
  cacheMiss?: CacheMissNotice;
}

/**
 * Message fields clients read, by role (`ConversationTraceProjector` and
 * `ConversationLiveTail` in the Apple client). The rest stays on the server: provider
 * replay state (request controls), provider diagnostics (input transformations), usage,
 * timing, and system prompt sections. Providers may add any field, and some grow with
 * the transcript; in one long session they were over a third of a snapshot. Roles not
 * listed arrive whole.
 */
const CLIENT_MESSAGE_FIELDS = new Map<string, readonly string[]>([
  ["user", ["role", "content", "timestamp"]],
  // `stopReason` and `errorMessage` are small and say why an answer ended.
  ["assistant", ["role", "content", "timestamp", "stopReason", "errorMessage"]],
  ["toolResult", ["role", "content", "timestamp", "toolCallId", "toolName", "isError", "details"]],
  // Clients show nothing for system messages; their sections are the whole system prompt.
  ["system", ["role", "timestamp"]],
]);

/**
 * Content block fields clients read, by block type. Thinking and text signatures are
 * provider replay state. A tool call's arguments are resolved here from `arguments` and
 * `partialJson`, so clients get one answer and never the raw stream text. Block types not
 * listed (audio) arrive whole. An image block of a user message or tool result leaves as either
 * its bytes or, once stored, a reference (`attachment`) to them.
 */
const CLIENT_BLOCK_FIELDS = new Map<string, readonly string[]>([
  ["text", ["type", "text"]],
  ["thinking", ["type", "thinking"]],
  ["toolCall", ["type", "id", "name", "arguments"]],
  ["image", ["type", "data", "mimeType", "attachment"]],
]);

/**
 * Where the bytes of a conversation's user-message and tool-result media live: the session
 * bound to it and its attachment store. `trustedSourceRoots` are the local folders a tool may
 * hand over by `audio.path`; without it such a record is dropped, as classic drops it.
 */
export interface MessageMediaStoreScope {
  dataDir: string;
  sessionId: string;
  trustedSourceRoots?: string[];
}

/**
 * A scope's attachment store as projection uses it (`messageMediaStore` in
 * `durable-message-media.ts`), passed in so this module needs no file system.
 */
export interface MessageMediaStore {
  /** Stores the images of a user message's or tool result's content; the stored ones by block. */
  storeImages(
    content: unknown,
    toolCallId?: string,
  ): Array<{ blockIndex: number; details: Record<string, unknown> }>;
  /** A tool result's `details` with an audio clip it hands over stored (`storeToolResultAudio`). */
  storeToolResultAudio(toolCallId: string, details: unknown): unknown;
  /** The stored media a tool result references, as `details.media` lists it. */
  toolResultMedia(
    toolCallId: string,
    content: unknown,
    details: unknown,
  ): Record<string, unknown>[];
}

function pick(source: Record<string, unknown>, fields: readonly string[]): Record<string, unknown> {
  const picked: Record<string, unknown> = {};
  for (const field of fields) if (source[field] !== undefined) picked[field] = source[field];
  return picked;
}

/** `block` with only the fields clients read (`CLIENT_BLOCK_FIELDS`). */
function projectBlock(block: unknown, attachment?: Record<string, unknown>): unknown {
  const record = asRecord(block);
  if (record && attachment) {
    // A stored image: the client renders it from the session attachment route.
    return {
      type: "image",
      ...(typeof record.mimeType === "string" ? { mimeType: record.mimeType } : {}),
      attachment,
    };
  }
  const fields = typeof record?.type === "string" && CLIENT_BLOCK_FIELDS.get(record.type);
  if (!record || !fields) return block;
  const view = pick(record, fields);
  if (record.type !== "toolCall") return view;
  const args = resolveToolArguments(record);
  if (args === undefined) delete view.arguments;
  else view.arguments = args;
  return view;
}

/** Projects one content block; the live tail passes a cached one (see `LiveProjection`). */
type BlockProjector = (block: unknown, attachment?: Record<string, unknown>) => unknown;

/** `message` with only the fields clients read (`CLIENT_MESSAGE_FIELDS`). */
function projectMessage(
  message: Message,
  media?: MessageMediaStore,
  project: BlockProjector = projectBlock,
): ConversationMessageView {
  const record = message as unknown as ConversationMessageView;
  const fields = CLIENT_MESSAGE_FIELDS.get(record.role);
  if (!fields) return record;
  const view = pick(record, fields) as ConversationMessageView;
  if (!Array.isArray(view.content)) return view;
  // The images of a user message or tool result move into the session attachment store at
  // projection time, so the stream carries a reference and never the bytes (the model still
  // gets them). One screenshot is megabytes of base64: a snapshot inlining a few dozen of
  // them outgrew what a client accepts in one WebSocket message.
  const toolCallId =
    record.role === "toolResult" && typeof record.toolCallId === "string"
      ? record.toolCallId
      : undefined;
  const storedByIndex =
    media && (record.role === "user" || toolCallId)
      ? new Map(
          media
            .storeImages(view.content, toolCallId)
            .map((stored) => [stored.blockIndex, stored.details]),
        )
      : undefined;
  view.content = view.content.map((block, index) => project(block, storedByIndex?.get(index)));
  return view;
}

/**
 * Identity-preserving projection of `pi.live` (`liveView`).
 *
 * A document goes out as `diffRevisions(previous, next)` and skips any subtree whose values
 * are `===`, so a source block the commit did not touch must project to the identical object;
 * otherwise every 100 ms frame would resend the whole answer instead of its new text.
 * pi-durable revisions share structure (only the changed path is copied per commit), so a
 * WeakMap keyed by the source block, message, and generation restores that sharing on the
 * projected side. Keys are the committed values; nothing here keeps them alive.
 */
class LiveProjection {
  private readonly blocks = new WeakMap<object, object>();
  private readonly messages = new WeakMap<object, ConversationMessageView>();
  private readonly generations = new WeakMap<object, object>();
  private readonly nested = new WeakMap<object, Record<string, NestedToolCalls>>();

  block(block: unknown): unknown {
    if (typeof block !== "object" || block === null) return block;
    const cached = this.blocks.get(block);
    if (cached) return cached;
    const view = projectBlock(block) as object;
    this.blocks.set(block, view);
    return view;
  }

  message(message: Message): ConversationMessageView {
    const cached = this.messages.get(message);
    if (cached) return cached;
    const view = projectMessage(message, undefined, (block) => this.block(block));
    this.messages.set(message, view);
    return view;
  }

  /** `generation` with its committed partial projected like an entry's message. */
  generation(generation: object): object {
    const cached = this.generations.get(generation);
    if (cached) return cached;
    const source = generation as { message?: unknown };
    const message = asRecord(source.message);
    const view = message
      ? { ...source, message: this.message(source.message as Message) }
      : { ...source };
    this.generations.set(generation, view);
    return view;
  }

  /**
   * `pi.live.nestedTools` as the calls each model-issued call made, keyed by its call ID,
   * in the shape and limits of a result's `nestedCalls`. Calls a nested call made count
   * toward its model-issued ancestor, as classic Pi records them. Slot IDs are the IDs the
   * committed result lists, so a landing restates each call in place.
   */
  nestedCalls(
    slots: readonly NestedToolSlot[],
    displayFor: NestedCallDisplay,
  ): Record<string, NestedToolCalls> {
    const cached = this.nested.get(slots);
    if (cached) return cached;
    const view = liveNestedCallsWith(slots, displayFor);
    this.nested.set(slots, view);
    return view;
  }
}

/**
 * `EntryRecord` without storage internals, plus the presentation trace history gives it
 * (`projectEntries` in `durable-history.ts`): tool rendering, cards, and hiding. Model
 * messages carry only the fields clients read (`projectMessage`).
 */
export function projectEntry(
  entry: EntryRecord,
  renderers: MobileRendererRegistry,
  tools: ToolPresenter,
  presentation: EntryPresentation = {},
  scope?: MessageMediaStore,
): ConversationEntryView {
  const view: ConversationEntryView = { id: entry.id, kind: entry.kind };
  const note = entryDisplay(entry);
  if (presentation.hidden || (note && "hidden" in note)) return { ...view, hidden: true };
  // Like the trace, an extension-generated input shows only its card, never the raw input.
  if (presentation.inputCard) return { ...view, card: presentation.inputCard, inputCard: true };
  // A context note with a card, or a reset, shows the card, as the trace does, not the text the
  // model reads.
  if (note) return { ...view, card: note.card };
  if (entry.model) {
    const model: ConversationMessageView[] = [];
    for (const message of entry.model) {
      // The stored tool result ends with the diagnostics block pi-durable adds for the model.
      const client = clientToolResult(message, entry.data);
      const projected = projectMessage(client, scope);
      model.push(projected);
      if (message.role !== "toolResult" || client?.role !== "toolResult") continue;
      // Trace history normalizes audio and strips server-private paths at the client
      // boundary; so does the stream. A tool that hands its clip over by local path or base64
      // (`audio_presentation`) is stored first, as classic stores it as the event arrives
      // (`materializeAgentEventMedia`): the card then plays from the session attachment route
      // and neither the path nor the bytes reach a client.
      const raw =
        message.details === undefined
          ? undefined
          : normalizeAudioPresentationDetails(message.details);
      const materialized =
        raw !== undefined && scope ? scope.storeToolResultAudio(message.toolCallId, raw) : raw;
      const sanitized =
        materialized === undefined ? undefined : sanitizeToolResultDetails(materialized).details;
      // Stored media is listed in `details.media`, as trace history lists it, which is where
      // a tool row looks for the images it paints.
      const media = scope
        ? scope.toolResultMedia(message.toolCallId, message.content, materialized)
        : [];
      const details = media.length ? { ...(asRecord(sanitized) ?? {}), media } : sanitized;
      if (details !== undefined) projected.details = details;
      const output = client.content.flatMap((block) => (block.type === "text" ? [block.text] : []));
      view.toolResult = renderToolResult(renderers, message, raw, details, output.join(""));
    }
    view.model = model;
    const calls = entry.model.flatMap((message) =>
      message.role === "assistant" ? toolCallsOf(message) : [],
    );
    if (calls.length) {
      view.toolCalls = {};
      for (const call of calls) view.toolCalls[call.id] = tools.call(call.name, call.args);
    }
  }
  // Raw `data` stays on the server: it is extension bookkeeping that can hold private paths.
  // Clients get only what trace history derives from it: an agent message's validated
  // origin, a user input's validated context items, and a sanitized card.
  const agentMessage = agentMessageOrigin(entry.kind, entry.data);
  if (agentMessage) {
    view.origin = agentMessage.origin;
    if (agentMessage.textOffset) view.textOffset = agentMessage.textOffset;
  }
  // A user input with places from panes: the typed text starts at `textOffset`.
  const userInput = userInputData(entry.kind, entry.data);
  if (userInput) {
    view.textOffset = userInput.textOffset;
    view.context = userInput.context;
  }
  if (!entry.model?.length) {
    const data = asRecord(entry.data);
    const card = sanitizeTranscriptCard(data?.card, {
      allowActions: entry.kind === DURABLE_FAILURE_ENTRY_KIND,
    });
    if (card) view.card = card;
  }
  if (presentation.cacheMiss) {
    view.cacheMiss = {
      id: presentation.cacheMiss.id,
      message: formatCacheMissNotice(presentation.cacheMiss),
    };
  }
  return view;
}

/**
 * `view` with its tool result's text cut to the first `previewBytes` UTF-8 bytes, for a socket
 * that attached with `previewBytes` (`ConversationToolResultView.outputTruncated`). Everything
 * else (details, presentation computed from the whole text) stays. Only a result made of text
 * blocks is cut: the whole text a client fetches (`readDurableToolOutput`) joins them with `\n`,
 * as the client does, and media would come back as data URIs instead of stored references.
 * Returns `view` itself when nothing is cut.
 */
export function previewToolOutput(
  view: ConversationEntryView,
  previewBytes: number,
): ConversationEntryView {
  if (!view.toolResult || !view.model) return view;
  const index = view.model.findIndex((message) => message.role === "toolResult");
  const message = view.model[index];
  const content = message?.content;
  if (!Array.isArray(content)) return view;
  const texts: string[] = [];
  for (const block of content) {
    const record = asRecord(block);
    if (record?.type !== "text" || typeof record.text !== "string") return view;
    if (record.text) texts.push(record.text);
  }
  const text = texts.join("\n");
  const totalBytes = utf8ByteLength(text);
  if (totalBytes <= previewBytes) return view;
  const model = [...view.model];
  model[index] = { ...message, content: [{ type: "text", text: utf8Prefix(text, previewBytes) }] };
  return {
    ...view,
    model,
    toolResult: { ...view.toolResult, outputTruncated: true, outputTotalBytes: totalBytes },
  };
}

/**
 * `pi.inbox` as the queue shows it: the queued user inputs the presenter decided, steers and
 * follow-ups in inbox order. Writes and generated inputs stay out, and model content (image
 * data included) never leaves the server.
 */
function queueView(value: InboxState, presenter: DocPresenter): ConversationQueueView {
  const queue: ConversationQueueView = { steering: [], followUp: [] };
  for (const item of value.items) {
    if (item.mode === "write") continue;
    const shown = presenter.queuedInput(item.id);
    if (shown) queue[item.mode === "steer" ? "steering" : "followUp"].push(shown);
  }
  return queue;
}

/**
 * `pi.live` plus `toolCalls`: presentation by call id for the streaming answer's tool
 * calls and the running tool round. Slot `details` are sanitized like results.
 * `nestedTools` leaves as `nestedCalls` (`LiveProjection.nestedCalls`), each running call with
 * its `startedAt`: their raw arguments and usage stay on the server, and details are sanitized.
 */
function liveView(value: LiveState, tools: DocPresenter, live: LiveProjection): object {
  const toolCalls: Record<string, ConversationToolCallView> = {};
  for (const call of toolCallsOf(value.generation?.message))
    toolCalls[call.id] = tools.call(call.name, call.args);
  const committed = value.tools ?? [];
  // Copied only when a slot's details need sanitizing or a row stream.
  let slots: ToolSlot[] | undefined;
  for (const [index, slot] of committed.entries()) {
    toolCalls[slot.callId] ??= tools.call(slot.name, tools.committedCall(slot.callId)?.args ?? {});
    const stream = tools.rowStream(slot.callId);
    if (slot.details === undefined && !stream) continue;
    let details =
      slot.details === undefined ? undefined : sanitizeToolResultDetails(slot.details).details;
    if (stream) {
      const own = asRecord(details) ?? {};
      details = { ...own, liveStream: own.liveStream ?? stream };
    }
    if (details === slot.details) continue;
    slots ??= [...committed];
    slots[index] = { ...slot, details: details as JsonValue };
  }
  // Projected like an entry's messages, so provider replay state (signatures) and the raw
  // streaming `partialJson` stay on the server.
  let projected: object = value.generation
    ? { ...value, generation: live.generation(value.generation) }
    : value;
  if (value.nestedTools) {
    const { nestedTools: _slots, ...rest } = projected as LiveState;
    const nestedCalls = withStartedAt(
      live.nestedCalls(value.nestedTools, (name, details) =>
        tools.nestedCallDisplay(name, details),
      ),
      value.nestedTools,
      tools,
    );
    projected = Object.keys(nestedCalls).length ? { ...rest, nestedCalls } : rest;
  }
  if (!Object.keys(toolCalls).length && !slots) return projected;
  return {
    ...projected,
    ...(slots ? { tools: slots } : {}),
    ...(Object.keys(toolCalls).length ? { toolCalls } : {}),
  };
}

/**
 * `view` with `startedAt` on each running call whose task start the presenter knows. Copied only
 * when one does: `view` is shared by every room.
 */
function withStartedAt(
  view: Record<string, NestedToolCalls>,
  slots: readonly NestedToolSlot[],
  presenter: DocPresenter,
): Record<string, NestedToolCalls> {
  const started = new Map<string, number>();
  for (const slot of slots) {
    if (slot.status === "done" || slot.status === "pending") continue;
    const at = presenter.taskStartedAt(slot.taskId);
    if (at !== undefined) started.set(slot.callId, at);
  }
  if (!started.size) return view;
  const copy: Record<string, NestedToolCalls> = {};
  for (const [root, calls] of Object.entries(view))
    copy[root] = {
      ...calls,
      calls: calls.calls.map((call) => {
        const at = started.get(call.id);
        return at === undefined ? call : { ...call, startedAt: at };
      }),
    };
  return copy;
}

/** Shared by every room: the source values it keys on are the store's own revisions. */
const liveProjection = new LiveProjection();
