// One phone's live view of a conversation: Oppi's conversation stream (`attach`, `snapshot`, `update`, `older`,
// dev/architecture-server/durable-conversation-stream.md) over the view Roam's `AgentConversation` gives. Both are the
// same Durable entries and documents, so a frame is a projection and a diff, never a translation.

import {
  type AttachRequest,
  calculateContextTokens,
  CONVERSATION_CLIENT_DOCS,
  type DocPresenter,
  diffRevisions,
  type Entry,
  type EntryView,
  estimateMessageTokens,
  type JsonRecord,
  MobileRendererRegistry,
  previewToolOutput,
  renderToolCall,
  toolCallsOf,
} from "./core/oppi.js";
import { entryView, saidText } from "./entries.ts";

/** Durable's conversation view as Roam sends it. */
export type View = {
  readonly entries: readonly Entry[];
  readonly before?: number;
  readonly docs: Readonly<Record<string, JsonRecord>>;
};
export type Frame = { readonly type: "snapshot" | "update" | "older"; readonly [key: string]: unknown };

/** Durable commits partial text about this often; faster frames gain nothing. */
const FRAME_MS = 100;

type QueuedItem = {
  readonly id: number;
  readonly mode: string;
  readonly content?: unknown;
  readonly createdAt?: number;
  readonly entry?: { readonly kind: string; readonly data?: unknown };
};

/** The entries the model reads now: the newest head entry (a compaction or a reset) first, then those it keeps. */
export function activeEntries(view: Pick<View, "entries">): { head: Entry | undefined; entries: readonly Entry[] } {
  const head = view.entries.findLast((entry) => entry.head !== undefined);
  if (head === undefined) return { head, entries: view.entries };
  const from = head.head as number;
  return { head, entries: [head, ...view.entries.filter((entry) => entry.head === undefined && entry.id >= from)] };
}

/** Answers the model doesn't read again, by how they ended. */
const UNCOUNTED = new Set(["aborted", "error", "deferred"]);

/** What a block Roam's feed emptied (a mention's expansion) held for the model. */
type Emptied = { readonly emptied?: { readonly type: string; readonly chars?: number } };

/** `message`'s size, estimated by pi-ai; an emptied block counts as what it held, as in Roam's own figures. */
function estimated(message: JsonRecord): number {
  let held = 0;
  if (Array.isArray(message.content))
    for (const { emptied } of message.content as readonly Emptied[])
      if (emptied) held += emptied.type === "image" ? 4800 : (emptied.chars ?? 0);
  return estimateMessageTokens(message) + Math.ceil(held / 3.5);
}

/**
 * The context's size, as Roam's page counts it: what the newest answer measured, and an estimate of what came after.
 * From a compaction to the next answer all of it is an estimate, never nothing: without a new size the app keeps the
 * last. Undefined before anything was said, or when no measure is among the entries the view holds.
 */
export function contextTokens(view: Pick<View, "entries" | "before">): number | undefined {
  const { head, entries } = activeEntries(view);
  let tokens = 0;
  for (const entry of entries.toReversed())
    for (const message of (entry.model ?? []).toReversed()) {
      if (message.role === "assistant") {
        if (UNCOUNTED.has(String(message.stopReason))) continue;
        // An answer kept from before the compaction measured what the context was then.
        const measured = entry.id > (head?.id ?? 0) ? calculateContextTokens(message.usage) : 0;
        if (measured > 0) return tokens + measured;
      }
      tokens += estimated(message);
    }
  return tokens > 0 && (head !== undefined || view.before === undefined) ? tokens : undefined;
}

/** Projects one session's entries and documents for the app, each entry once. */
export class Projector {
  readonly #renderers = new MobileRendererRegistry();
  readonly #views = new WeakMap<Entry, EntryView>();
  readonly #session: string;
  /** A model provider's name for the app, by its Roam thing id. */
  readonly #providerName: (provider: string) => string;

  constructor(session: string, providerName: (provider: string) => string) {
    this.#session = session;
    this.#providerName = providerName;
  }

  entry(entry: Entry, previewBytes?: number): EntryView {
    let view = this.#views.get(entry);
    if (view === undefined) {
      view = entryView(entry, this.#session, this.#renderers);
      this.#views.set(entry, view);
    }
    return previewBytes === undefined ? view : previewToolOutput(view, previewBytes);
  }

  docs(view: View): Map<string, JsonRecord> {
    const presenter = this.#presenter(view);
    const docs = new Map<string, JsonRecord>();
    for (const spec of CONVERSATION_CLIENT_DOCS) {
      const value = view.docs[spec.kind];
      if (value === undefined) continue;
      docs.set(spec.kind, spec.project(spec.kind === "pi.agent" ? this.#agent(value) : value, presenter));
    }
    return docs;
  }

  /** The messages waiting for the agent, as the app's queue shows them. */
  queue(view: View): JsonRecord {
    const spec = CONVERSATION_CLIENT_DOCS.find(({ kind }) => kind === "pi.inbox");
    const inbox = view.docs["pi.inbox"];
    return spec && inbox ? spec.project(inbox, this.#presenter(view)) : { steering: [], followUp: [] };
  }

  #agent(agent: JsonRecord): JsonRecord {
    const model = agent.model as { provider: string; modelId: string } | undefined;
    return model ? { ...agent, model: { ...model, provider: this.#providerName(model.provider) } } : agent;
  }

  #presenter(view: View): DocPresenter {
    const queued = ((view.docs["pi.inbox"]?.items as readonly QueuedItem[] | undefined) ?? []).filter(
      (item) => item.mode !== "write",
    );
    return {
      call: (name, args) => renderToolCall(this.#renderers, name, args),
      committedCall: (callId) => {
        for (const entry of view.entries.toReversed())
          for (const message of entry.model ?? []) {
            const call = message.role === "assistant" ? toolCallsOf(message).find(({ id }) => id === callId) : undefined;
            if (call) return call;
          }
        return undefined;
      },
      queuedInput: (id) => {
        const item = queued.find((each) => each.id === id);
        return item && { id: String(id), message: saidText(item.content, item.entry), createdAt: item.createdAt ?? 0 };
      },
      rowStream: () => undefined,
      taskStartedAt: () => undefined,
      nestedCallDisplay: (name, details) => this.#renderers.toolDisplay(name, undefined, details),
    };
  }
}

/** One attached socket: what it was sent, and when it may be sent more. */
export class ChatStream {
  readonly #conversation: number;
  readonly #projector: Projector;
  readonly #send: (frame: Frame) => void;
  #view: View;
  #attached: AttachRequest | undefined;
  #sentHead = 0;
  #sentTip = 0;
  #sentDocs = new Map<string, JsonRecord>();
  #timer: NodeJS.Timeout | undefined;
  #lastSentAt = 0;

  constructor(conversation: number, view: View, projector: Projector, send: (frame: Frame) => void) {
    this.#conversation = conversation;
    this.#view = view;
    this.#projector = projector;
    this.#send = send;
  }

  /** Starts (or restarts) the stream: an `update` from the app's newest entry when it still holds, else a `snapshot`. */
  attach(request: AttachRequest): void {
    this.detach();
    this.#attached = request;
    const { head, entries } = activeEntries(this.#view);
    const after = request.afterEntryId;
    if (request.mode !== "live" && after !== undefined && after >= (head?.id ?? 0) && entries.some(({ id }) => id === after)) {
      this.#sentHead = head?.id ?? 0;
      this.#sentTip = after;
      this.#sentDocs = new Map();
      this.#update(true);
    } else this.#snapshot();
  }

  detach(): void {
    clearTimeout(this.#timer);
    this.#timer = undefined;
    this.#attached = undefined;
  }

  /** The conversation's next view. */
  advance(view: View): void {
    this.#view = view;
    if (this.#attached === undefined || this.#timer !== undefined) return;
    this.#timer = setTimeout(
      () => {
        this.#timer = undefined;
        if (this.#attached) this.#update(false);
      },
      Math.max(0, this.#lastSentAt + FRAME_MS - Date.now()),
    );
  }

  #emit(frame: Frame): void {
    this.#lastSentAt = Date.now();
    this.#send(frame);
  }

  #docs(): Map<string, JsonRecord> {
    const docs = this.#projector.docs(this.#view);
    if (this.#attached?.mode === "live")
      for (const { kind, live } of CONVERSATION_CLIENT_DOCS) if (!live) docs.delete(kind);
    return docs;
  }

  #snapshot(): void {
    const live = this.#attached?.mode === "live";
    const { head, entries } = activeEntries(this.#view);
    this.#sentHead = head?.id ?? 0;
    this.#sentTip = Math.max(0, ...entries.map(({ id }) => id));
    this.#sentDocs = this.#docs();
    this.#emit({
      type: "snapshot",
      conversationId: this.#conversation,
      head: live ? 0 : this.#sentHead,
      hasOlder: !live && (head !== undefined || this.#view.before !== undefined),
      entries: live ? [] : entries.map((entry) => this.#projector.entry(entry, this.#attached?.previewBytes)),
      docs: Object.fromEntries(this.#sentDocs),
    });
  }

  #update(resume: boolean): void {
    const live = this.#attached?.mode === "live";
    const { head, entries: active } = activeEntries(this.#view);
    if (!live && (head?.id ?? 0) !== this.#sentHead) {
      this.#snapshot();
      return;
    }
    const fresh = live ? [] : active.filter(({ id }) => id > this.#sentTip);
    // A result that lands while attached goes whole: the app may hold its running output.
    const entries = fresh.map((entry) => this.#projector.entry(entry, resume ? this.#attached?.previewBytes : undefined));
    this.#sentTip = Math.max(this.#sentTip, ...fresh.map(({ id }) => id));
    const next = this.#docs();
    const docs: Record<string, unknown> = {};
    for (const { kind } of CONVERSATION_CLIENT_DOCS) {
      const previous = this.#sentDocs.get(kind);
      const value = next.get(kind);
      if (value === undefined) {
        if (previous !== undefined || resume) docs[kind] = null;
        continue;
      }
      const ops = previous === undefined ? [["r", value]] : diffRevisions(previous, value);
      if (ops.length > 0) docs[kind] = ops;
    }
    this.#sentDocs = next;
    const changed = Object.keys(docs).length > 0;
    if (!resume && entries.length === 0 && !changed) return;
    this.#emit({
      type: "update",
      conversationId: this.#conversation,
      ...(entries.length > 0 || resume ? { entries } : {}),
      ...(changed ? { docs } : {}),
    });
  }
}
