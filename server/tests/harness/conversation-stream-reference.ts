import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { InboxDoc, LiveDoc, type ConversationId, type Harness } from "@earendil-works/pi-durable";
import { readQueuedInput } from "../../src/durable-request-content.js";
import { CONVERSATION_CLIENT_DOCS } from "../../src/durable-client-docs.js";
import {
  projectEntry,
  renderToolCall,
  toolCallsOf,
  type DocPresenter,
} from "../../src/shared/durable-conversation-view.js";
import { isRecoveredPartial } from "../../src/durable-history-rules.js";
import { readDurableInputCards } from "../../src/durable-input-cards.js";
import type { MobileRendererRegistry } from "../../src/shared/mobile-renderer.js";
import type { ConversationEntryView, MessageQueueItem } from "../../src/types.js";

/**
 * The replica's upsert rule: replace an entry it holds; place one it does not hold in id
 * order after the head entry (which stays first).
 */
export function upsertEntries(
  entries: readonly ConversationEntryView[],
  head: number,
  incoming: readonly ConversationEntryView[],
): ConversationEntryView[] {
  const result = [...entries];
  for (const entry of incoming) {
    const index = result.findIndex((candidate) => candidate.id === entry.id);
    if (index >= 0) {
      result[index] = entry;
      continue;
    }
    const start = result[0]?.id === head && head !== 0 ? 1 : 0;
    let at = result.length;
    for (let candidate = start; candidate < result.length; candidate += 1)
      if (result[candidate]!.id > entry.id) {
        at = candidate;
        break;
      }
    result.splice(at, 0, entry);
  }
  return result;
}

/** Entries a replica shows: everything it holds except hidden ones. */
export function shownEntries(entries: readonly ConversationEntryView[]): ConversationEntryView[] {
  return entries.filter((entry) => !entry.hidden);
}

export interface ConversationReference {
  head: number;
  /** Shown active entries in display order. */
  entries: ConversationEntryView[];
  docs: Record<string, unknown>;
}

/**
 * What a replica must converge to, read from the Harness without a stream room: the
 * conversation's active entries with the presentation trace history gives them, and
 * the committed client documents, through the client projection, wire-roundtripped like a
 * frame.
 */
export async function conversationReference(
  harness: Harness,
  conversationId: ConversationId,
  renderers: MobileRendererRegistry,
): Promise<ConversationReference> {
  const conversation = await harness.conversation(conversationId, context);
  if (!conversation) throw new Error(`Durable conversation ${conversationId} is missing`);
  const view = await conversation.context(context);
  const calls = new Map<string, { name: string; args: unknown }>();
  for (const entry of view.entries)
    for (const message of entry.model ?? [])
      if (message.role === "assistant")
        for (const call of toolCallsOf(message))
          calls.set(call.id, { name: call.name, args: call.args });
  // The queue as `get_queue` reads it: queued inputs without generated ones.
  const generated = (await readDurableInputCards(harness, [conversationId])).submissions;
  const queued = new Map<number, MessageQueueItem>();
  for (const item of (await harness.snapshot(InboxDoc, conversationId, context))?.items ?? [])
    if (item.mode !== "write" && !generated.has(item.id))
      queued.set(item.id, await readQueuedInput(harness, conversationId, item));
  // When each running nested call's task started, as the room reads it.
  const starts = new Map<number, number>();
  for (const slot of (await harness.snapshot(LiveDoc, conversationId, context))?.nestedTools ??
    []) {
    const startedAt = (await harness.getTask(slot.taskId, context))?.startedAt;
    if (startedAt !== undefined) starts.set(slot.taskId, startedAt);
  }
  const tools: DocPresenter = {
    call: (name, args) => renderToolCall(renderers, name, args),
    committedCall: (callId) => calls.get(callId),
    queuedInput: (id) => queued.get(id),
    rowStream: () => undefined,
    taskStartedAt: (taskId) => starts.get(taskId),
    nestedCallDisplay: (name, details) => renderers.toolDisplay(name, undefined, details),
  };
  const docs: Record<string, unknown> = {};
  for (const spec of CONVERSATION_CLIENT_DOCS) {
    const value = await harness.snapshot(spec.doc, conversationId, context);
    if (value) docs[spec.kind] = spec.project(value, tools);
  }
  const cards = await readDurableInputCards(
    harness,
    view.entries.map((entry) => entry.conversationId),
  );
  const entries: ConversationEntryView[] = [];
  for (const entry of view.entries)
    if (!(await isRecoveredPartial(entry, harness, view.entries)))
      entries.push(
        projectEntry(entry, renderers, tools, { inputCard: cards.entries.get(entry.id) }),
      );
  const first = view.entries[0];
  return JSON.parse(
    JSON.stringify({ head: first?.head !== undefined ? first.id : 0, entries, docs }),
  ) as ConversationReference;
}
