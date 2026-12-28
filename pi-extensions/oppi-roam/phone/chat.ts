// One phone's live view of a conversation: Oppi's conversation stream (`attach`, `snapshot`, `update`, `older`,
// dev/architecture-server/durable-conversation-stream.md) over the view Roam's `AgentConversation` gives. Both are the
// same Durable entries and documents, so a frame is a projection and a diff, never a translation.

import { drawnInput, inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import {
  type AttachRequest,
  calculateContextTokens,
  type DocPresenter,
  diffRevisions,
  type Entry,
  type EntryView,
  estimateMessageTokens,
  type JsonRecord,
  liveView,
  previewToolOutput,
  queueView,
  renderToolCall,
  toolCallsOf,
} from "../core/oppi.js";
import { type About, ASKED, cardOf, failedAnswer, requestOf, saidByPlugin } from "./cards.ts";
import { type Folder, saidFrom, shownEntry } from "./entries.ts";
import { restageUpload } from "./files.ts";
import { failureWords } from "./places.ts";
import type { SenderNames } from "./plugin-senders.ts";
import { type OwnAgents, RoamRenderers } from "./senders.ts";
import type { SaidPaths } from "./said-paths.ts";
import type { ChatApps } from "../mcp-apps/server.ts";
import type { ChatThings } from "./things.ts";

/** Durable's conversation view as Roam sends it. */
export type View = {
  readonly entries: readonly Entry[];
  readonly before?: number;
  readonly docs: Readonly<Record<string, JsonRecord>>;
};
export type Frame = { readonly type: "snapshot" | "update" | "older" | "newer"; readonly [key: string]: unknown };

/** The documents the app keeps a copy of, in Oppi's order; `live`: also for a phone that asked for the live tail alone. */
const DOCS: readonly { readonly kind: string; readonly live?: true; project?(value: JsonRecord, presenter: DocPresenter): JsonRecord }[] = [
  { kind: "pi.live", live: true, project: liveView },
  { kind: "pi.inbox", live: true, project: queueView },
  { kind: "pi.agent", project: (value) => value },
  { kind: "pi.usage", project: (value) => value },
  // Oppi's own, which no Roam conversation has: a phone that resumes is told so.
  { kind: "oppi.extension-ui" },
];

/** Above every id Roam gives, so it stands last and is taken for none of them: a phone that has it starts over. */
const RUN_FAILED = Number.MAX_SAFE_INTEGER;
/** A run a person or a reset ended is no failure to tell of. */
const QUIET: ReadonlySet<unknown> = new Set(["aborted", "reset"]);
/**
 * Why the newest run ended without an answer, as Roam's page shows it below the chat until the next run; undefined while
 * one goes on, and when the failed answer above says it already.
 */
function runFailure({ docs, entries }: View): { readonly task: unknown; readonly view: EntryView } | undefined {
  const { run, runFailure: failure } = docs["pi.live"] ?? {};
  const { taskId, reason, detail } = (failure ?? {}) as { readonly taskId?: unknown; readonly reason?: string; readonly detail?: string };
  if (run !== undefined || reason === undefined || QUIET.has(reason)) return undefined;
  const last = entries.at(-1);
  if (reason === "model_error" && failedAnswer(last) !== undefined) return undefined;
  const card = { kind: "custom", title: "The run ended without an answer", body: detail?.trim() || (failureWords(reason) ?? reason), accent: "error", at: Number(last?.model?.[0]?.timestamp ?? 0) };
  return { task: taskId, view: { id: RUN_FAILED, kind: "pi.live", inputCard: true, card } };
}

/**
 * What a frame carries of one tool output, in bytes; a tap loads the whole. The app closes a chat for good at a frame over
 * 16 MiB, and JSON writes a control character of a terminal in six.
 */
const OUTPUT_MAX = 2 * 1024 * 1024;

/**
 * An app that comes back holds the entries up to its newest one without a gap: at least so many, the fewest a chat's view
 * begins with, or all there were. One it lacks would come up in the wrong place, and hide those it never loaded.
 */
const HELD = 50;

/** Durable commits partial text about this often; faster frames gain nothing. */
const FRAME_MS = 100;

export type QueuedItem = {
  readonly id: number;
  readonly mode: string;
  readonly content?: unknown;
  readonly createdAt?: number;
  readonly entry?: { readonly kind: string; readonly data?: unknown };
};

/** Whether queued inbox item `item` is a typed message belonging to `person` (not a write, drawn widget input, or another sender's). */
export function isOwnQueuedItem(item: QueuedItem, person: string | undefined): boolean {
  if (person === undefined || item.mode === "write") return false;
  if (drawnInput(item.entry) !== undefined) return false;
  const author = inputAuthor(item.entry);
  return author?.kind === "person" && author.person === person;
}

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

/** Projects one session's entries and documents for the app, each entry once; a plugin's message anew when its sender's name comes. */
export class Projector {
  readonly #renderers = new RoamRenderers();
  readonly #views = new WeakMap<Entry, EntryView>();
  readonly #session: string;
  /** A model provider's name for the app, by its Roam thing id. */
  readonly #providerName: (provider: string) => string;
  readonly #about: About;
  readonly #ownQueued: (item: QueuedItem) => boolean;
  /** Where the phone's own words find files again. */
  readonly #folders: () => readonly Folder[];
  readonly #own: OwnAgents | undefined;
  readonly #names: SenderNames | undefined;
  readonly #things: ChatThings | undefined;
  readonly #apps: ChatApps | undefined;
  /** The entries drawn with a sender a plugin may name. */
  readonly #signed = new Map<number, Entry>();

  constructor(
    session: string,
    providerName: (provider: string) => string,
    about: About = () => undefined,
    ownQueued: (item: QueuedItem) => boolean = () => true,
    folders: () => readonly Folder[] = () => [],
    own?: OwnAgents,
    names?: SenderNames,
    things?: ChatThings,
    apps?: ChatApps,
  ) {
    this.#session = session;
    this.#providerName = providerName;
    this.#about = about;
    this.#ownQueued = ownQueued;
    this.#folders = folders;
    this.#own = own;
    this.#names = names;
    this.#things = things;
    this.#apps = apps;
  }

  entry(entry: Entry, previewBytes?: number): EntryView {
    let view = this.#views.get(entry);
    if (view === undefined) {
      view = previewToolOutput(shownEntry(entry, this.#session, this.#renderers, this.#about, this.#own, this.#names, this.#things, this.#apps), OUTPUT_MAX);
      this.#views.set(entry, view);
      if ((view.origin as { source?: string } | undefined)?.source !== undefined) this.#signed.set(entry.id, entry);
    }
    return previewBytes === undefined ? view : previewToolOutput(view, previewBytes);
  }

  /** Roam's own line that a request is settled, for an app whose card of it isn't drawn anew. */
  settledLine(entry: Entry): EntryView {
    return { id: entry.id, kind: entry.kind, inputCard: true, card: { kind: "custom", ...cardOf(entry, this.#about) } };
  }

  /**
   * Once the plugins have said who their messages are from: those of `sent` that are drawn otherwise now, and those of
   * `before`, which the app has from another time, that were given a name.
   */
  async renamed(sent: readonly EntryView[], before: readonly Entry[]): Promise<EntryView[]> {
    const names = this.#names;
    if (names === undefined) return [];
    const signed = [...sent, ...before.map((entry) => ({ ...this.entry(entry), origin: undefined }))].flatMap((view) => {
      const entry = this.#signed.get(view.id);
      const said = entry && saidByPlugin(entry);
      return said ? [{ view, entry, said: { id: view.id, ...said } }] : [];
    });
    await names.learn(signed.map(({ said }) => said));
    return signed.flatMap(({ view, entry }) => {
      const { name, icon } = (view.origin ?? {}) as { name?: string; icon?: { name: string } };
      const given = names.given(entry.id);
      if (given === undefined || (given.name === name && given.symbol === icon?.name)) return [];
      this.#views.delete(entry);
      return [this.entry(entry)];
    });
  }

  /** Entry `entry` drawn anew: something it shows came after it. */
  again(entry: Entry): EntryView {
    this.#views.delete(entry);
    return this.entry(entry);
  }

  docs(view: View): Map<string, JsonRecord> {
    const presenter = this.#presenter(view);
    const docs = new Map<string, JsonRecord>();
    for (const { kind, project } of DOCS) {
      const value = view.docs[kind];
      if (value === undefined || project === undefined) continue;
      docs.set(kind, project(kind === "pi.agent" ? this.#agent(value) : value, presenter));
    }
    return docs;
  }

  /** The caller's own queued items in `view`'s `pi.inbox`, in inbox order. */
  queuedItems(view: View): QueuedItem[] {
    const items = (view.docs["pi.inbox"]?.items as readonly QueuedItem[] | undefined) ?? [];
    return items.filter((item) => item.mode !== "write" && this.#ownQueued(item));
  }

  /** The messages waiting for the agent, as the app's queue shows them (optionally omitting already-withdrawn ids). */
  queue(view: View, exclude?: ReadonlySet<number>): JsonRecord {
    const inbox = view.docs["pi.inbox"];
    return inbox ? queueView(inbox, this.#presenter(view, exclude)) : { steering: [], followUp: [] };
  }

  #agent(agent: JsonRecord): JsonRecord {
    const model = agent.model as { provider: string; modelId: string } | undefined;
    return model ? { ...agent, model: { ...model, provider: this.#providerName(model.provider) } } : agent;
  }

  #presenter(view: View, exclude?: ReadonlySet<number>): DocPresenter {
    const queued = this.queuedItems(view);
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
        if (exclude?.has(id)) return undefined;
        const item = queued.find((each) => each.id === id);
        if (item === undefined) return undefined;
        const { raw, text, files, comments, lossless } = saidFrom(item.content, item.entry, this.#folders());
        const createdAt = item.createdAt ?? 0;
        if (!lossless) return { id: String(id), message: raw, carried: false, createdAt };
        const attachments = files.map((file) =>
          restageUpload(this.#session, file.label, file.subject, file.mimeType, `item:${id}:${file.index}`),
        );
        return {
          id: String(id),
          message: text,
          ...(attachments.length > 0 ? { attachments } : {}),
          ...(comments.length > 0 ? { context: comments } : {}),
          createdAt,
        };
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
  readonly #onError: ((error: unknown) => void) | undefined;
  #view: View;
  #attached: AttachRequest | undefined;
  #sentHead = 0;
  #sentTip = 0;
  #sentDocs = new Map<string, JsonRecord>();
  /** The task whose failure the app shows last. */
  #sentFailure: unknown;
  #timer: NodeJS.Timeout | undefined;
  #lastSentAt = 0;
  /** Another one whenever the app may hold other entries than before. */
  #holding = {};
  readonly #paths: SaidPaths | undefined;
  /** The frames that wait for what their messages name, and those behind them. */
  #line: Promise<void> | undefined;

  constructor(conversation: number, view: View, projector: Projector, send: (frame: Frame) => void, onError?: (error: unknown) => void, paths?: SaidPaths) {
    this.#conversation = conversation;
    this.#view = view;
    this.#projector = projector;
    this.#send = send;
    this.#onError = onError;
    this.#paths = paths;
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
      this.#sentFailure = undefined;
      this.#update(true);
    } else this.#snapshot();
  }

  /** What the app asked long tool outputs to be cut to, in bytes; undefined for whole ones. */
  get previewBytes(): number | undefined {
    return this.#attached?.previewBytes;
  }

  detach(): void {
    clearTimeout(this.#timer);
    this.#timer = undefined;
    this.#attached = undefined;
    this.#holding = {};
  }

  /**
   * After `sent` went to the app: sends those once more that are drawn otherwise when their senders' names are known, and
   * those of `before` that have one. What it sends is never looked at again.
   */
  async named(sent: readonly EntryView[], before: readonly Entry[] = []): Promise<void> {
    const holding = this.#holding;
    try {
      const entries = await this.#projector.renamed(sent, before);
      // One the app no longer has would come up again in the wrong place.
      if (entries.length > 0 && this.#holding === holding) this.#emit({ type: "update", conversationId: this.#conversation, entries });
    } catch (error) {
      this.detach();
      this.#onError?.(error);
    }
  }

  /** Sends entry `entry` once more, drawn anew, if the app holds it. One it gets later is drawn so anyway. */
  again(entry: Entry): void {
    const view = this.#projector.again(entry);
    if (this.#attached === undefined || this.#attached.mode === "live" || entry.id > this.#sentTip) return;
    if (!activeEntries(this.#view).entries.some(({ id }) => id === entry.id)) return;
    this.#emit({ type: "update", conversationId: this.#conversation, entries: [previewToolOutput(view, this.#attached.previewBytes ?? OUTPUT_MAX)] });
  }

  /** The conversation's next view. */
  advance(view: View): void {
    this.#view = view;
    if (this.#attached === undefined || this.#timer !== undefined) return;
    this.#timer = setTimeout(
      () => {
        this.#timer = undefined;
        if (!this.#attached) return;
        try {
          this.#update(false);
        } catch (error) {
          this.detach();
          this.#onError?.(error);
        }
      },
      Math.max(0, this.#lastSentAt + FRAME_MS - Date.now()),
    );
  }

  #emit(frame: Frame): void {
    this.#lastSentAt = Date.now();
    void this.send(frame, this.#holding);
  }

  /** Sends `frame` in turn, with what its messages name; not once the app holds other entries than `holding`. */
  send(frame: Frame, holding?: object): Promise<void> {
    const entries = frame.entries as readonly EntryView[] | undefined;
    const named = entries && this.#paths?.add(entries);
    if (named === undefined && this.#line === undefined) {
      this.#send(frame);
      return Promise.resolve();
    }
    const line: Promise<void> = (this.#line ?? Promise.resolve())
      .then(async () => {
        const shown = await named;
        if (holding === undefined || this.#holding === holding) this.#send(shown ? { ...frame, entries: shown } : frame);
      })
      .catch((error: unknown) => {
        this.detach();
        this.#onError?.(error);
      })
      .finally(() => {
        if (this.#line === line) this.#line = undefined;
      });
    this.#line = line;
    return line;
  }

  /** Once all that waits is sent. */
  async sent(): Promise<void> {
    await this.#line;
  }

  #docs(): Map<string, JsonRecord> {
    const docs = this.#projector.docs(this.#view);
    if (this.#attached?.mode === "live")
      for (const { kind, live } of DOCS) if (!live) docs.delete(kind);
    return docs;
  }

  #snapshot(): void {
    this.#holding = {};
    const live = this.#attached?.mode === "live";
    const { head, entries } = activeEntries(this.#view);
    this.#sentHead = head?.id ?? 0;
    this.#sentTip = Math.max(0, ...entries.map(({ id }) => id));
    this.#sentDocs = this.#docs();
    const failure = live ? undefined : runFailure(this.#view);
    this.#sentFailure = failure?.task;
    const shown = live ? [] : entries.map((entry) => this.#projector.entry(entry, this.#attached?.previewBytes));
    this.#emit({
      type: "snapshot",
      conversationId: this.#conversation,
      head: live ? 0 : this.#sentHead,
      hasOlder: !live && (head !== undefined || this.#view.before !== undefined),
      entries: [...shown, ...(failure ? [failure.view] : [])],
      docs: Object.fromEntries(this.#sentDocs),
    });
    void this.named(shown);
  }

  #update(resume: boolean): void {
    const live = this.#attached?.mode === "live";
    const { head, entries: active } = activeEntries(this.#view);
    // The app drops an entry only for a snapshot.
    if (!live && ((head?.id ?? 0) !== this.#sentHead || runFailure(this.#view)?.task !== this.#sentFailure)) {
      this.#snapshot();
      return;
    }
    const fresh = live ? [] : active.filter(({ id }) => id > this.#sentTip);
    // What the app has from before it was away may lack a name that came, or has another by now.
    const held = resume ? active.filter(({ id }) => id <= this.#sentTip).slice(-HELD) : [];
    const before = held.filter(({ model }) => model?.[0]?.role === "user");
    // Nor does it know how a request it has the card of stands by now.
    const asked = held.filter(({ kind }) => kind === ASKED);
    // A result that lands while attached goes whole: the app may hold its running output.
    const entries = [...asked, ...fresh].map((entry) => this.#projector.entry(entry, resume ? this.#attached?.previewBytes : undefined));
    if (resume) {
      const drawn = new Set([...asked, ...fresh].flatMap((entry) => (entry.kind === ASKED ? [requestOf(entry)] : [])));
      // The card is further back: it stays as the app has it, so the line says what came of it.
      for (const [at, entry] of fresh.entries()) if (entry.kind === "pi.things.request-status" && !drawn.has(requestOf(entry))) entries[asked.length + at] = this.#projector.settledLine(entry);
    }
    this.#sentTip = Math.max(this.#sentTip, ...fresh.map(({ id }) => id));
    const next = this.#docs();
    const docs: Record<string, unknown> = {};
    for (const { kind } of DOCS) {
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
    void this.named(entries, before);
  }
}
