/**
 * Durable conversation stream (experimental): a client replica of one
 * conversation's `{ entries, docs }`.
 *
 * One `ConversationRoom` per attached conversation holds the active entries and
 * the client-visible documents, advanced synchronously from the Harness commit
 * publications, so it never holds half a commit. Each attached socket has a
 * `ConversationStreamSubscription` that remembers what it sent and, at most every
 * 100 ms, sends what changed: new entries plus Chord ops per document
 * (`diffRevisions`, so grown text is an append). A head move (reset or
 * compaction) or an unusable resume cursor sends a full snapshot instead.
 *
 * Entries carry the presentation trace history gives them: input cards and hidden
 * recovered partials. Both depend on state outside the entry (input-card receipts, task
 * records), so the room decides them in asynchronous passes with the trace's own helpers
 * and holds frames while a pass runs. A presentation that changes after an entry was
 * sent goes out again as an upsert of that entry. The same passes decide how `pi.inbox`
 * shows each queued input (its stored display, or hidden when generated).
 *
 * A durable session's socket gets no classic event that the entries and documents restate
 * (`restatedByConversationStream` in `stream.ts`).
 */
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { diffRevisions } from "@earendil-works/chord/delta";
import type { WatchCall } from "@earendil-works/chord/watch";
import {
  InboxDoc,
  LiveDoc,
  type CommitPublication,
  type ConversationId,
  type ConversationView,
  type Observation,
  type EntryId,
  type EntryRecord,
  type Harness,
  type InboxState,
  type JsonObject,
  type TaskId,
} from "@earendil-works/pi-durable";
import { DurableInputCards } from "./durable-ui.js";
import { readQueuedInput, type QueuedInput } from "./durable-request-content.js";
import { CONVERSATION_CLIENT_DOCS, type ClientDocSpec } from "./durable-client-docs.js";
import {
  previewToolOutput,
  projectEntry,
  renderToolCall,
  toolCallsOf,
  type DocPresenter,
  type ToolPresenter,
  type MessageMediaStore,
} from "./shared/durable-conversation-view.js";
import {
  isAbortedAttempt,
  isRecoveredPartial,
  readCacheMissSeed,
  readRetryEvidence,
  trackDurableCacheMisses,
} from "./durable-history-rules.js";
import type { CacheMissTrackerState } from "./cache-miss.js";
import type { CacheMissNotice } from "./shared/cache-miss-notice.js";
import type { NoticeSource } from "./notices.js";
import type { OppiToolLiveStream } from "./durable-extension-api.js";
import { readDurableInputCards } from "./durable-input-cards.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import type { MobileRendererRegistry } from "./shared/mobile-renderer.js";
import type {
  ConversationDocOp,
  ConversationEntryCard,
  ConversationEntryView,
  ConversationStreamServerMessage,
  ConversationToolCallView,
  MessageQueueItem,
  ToolDisplay,
} from "./types.js";

const log = createLogger({ base: { component: "durable-conversation-stream" } });

/** Durable commits partials and tool output at most this often; faster frames gain nothing. */
export const CONVERSATION_FRAME_INTERVAL_MS = 100;

const CLIENT_DOC_KINDS = new Set(CONVERSATION_CLIENT_DOCS.map((spec) => spec.kind));
const INPUT_CARDS_KIND = DurableInputCards.definition.kind;
const INBOX_KIND = InboxDoc.definition.kind;
const LIVE_KIND = LiveDoc.definition.kind;

/** `older` pages: visible entries per request by default, and at most. */
export const CONVERSATION_OLDER_LIMIT = 100;
/**
 * Active entries a snapshot covers at most; older ones page in through `older`, like
 * trace history pages. Without it a long uncompacted conversation sent its whole
 * context as one frame (megabytes once it held images) on every fresh attach.
 */
export const CONVERSATION_SNAPSHOT_LIMIT = 100;
export const CONVERSATION_OLDER_MAX = 500;

type SendFrame = (frame: ConversationStreamServerMessage) => void;

/**
 * `full`: entries and every client document. `live`: the live tail only, the documents marked
 * `live` and no entries, so a client can show a conversation it has not opened (a subagent's)
 * without its history.
 */
export type ConversationStreamMode = "full" | "live";
const LIVE_DOCS = CONVERSATION_CLIENT_DOCS.filter((spec) => spec.live);
type OlderFrame = Extract<ConversationStreamServerMessage, { type: "older" }>;

/**
 * Each entry view's preview (`previewToolOutput`) for the `previewBytes` it was last asked for.
 * Keyed by the room's cached view, so a presentation change, which replaces the view, drops it.
 */
const PREVIEWS = new WeakMap<
  ConversationEntryView,
  { previewBytes: number; view: ConversationEntryView }
>();

/** `entries` as a socket that attached with `previewBytes` gets them; all of them without it. */
function previewed(
  entries: ConversationEntryView[],
  previewBytes: number | undefined,
): ConversationEntryView[] {
  if (previewBytes === undefined) return entries;
  return entries.map((entry) => {
    const cached = PREVIEWS.get(entry);
    if (cached?.previewBytes === previewBytes) return cached.view;
    const view = previewToolOutput(entry, previewBytes);
    PREVIEWS.set(entry, { previewBytes, view });
    return view;
  });
}

function isUserEntry(entry: EntryRecord): boolean {
  return entry.model?.[0]?.role === "user";
}

function sameCard(
  left: ConversationEntryCard | undefined,
  right: ConversationEntryCard | undefined,
): boolean {
  return JSON.stringify(left) === JSON.stringify(right);
}

class ConversationRoom implements DocPresenter {
  readonly subscribers = new Set<ConversationStreamSubscription>();
  closed = false;
  /** Active entries in display order: the head entry first, when there is one. */
  entries: EntryRecord[] = [];
  /** Id of the newest head entry, or 0. */
  head = 0;
  /** Largest active entry id. */
  tip = 0;
  hasOlder = false;
  private readonly ids = new Set<number>();
  private readonly committed = new Map<string, JsonObject>();
  private readonly projected = new Map<string, JsonObject>();
  private readonly dirty = new Set<string>();
  private readonly entryViews = new Map<number, ConversationEntryView>();
  private readonly calls = new Map<string, { name: string; args: unknown }>();
  private readonly callViews = new WeakMap<
    object,
    { name: string; view: ConversationToolCallView }
  >();
  /** Active aborted attempts by id: the entries `isRecoveredPartial` may hide. */
  private readonly attempts = new Map<number, EntryRecord>();
  /** Active extension-generated inputs, shown as their card. */
  private readonly inputCards = new Map<number, ConversationEntryCard>();
  /** Active entries the trace hides. */
  private readonly hidden = new Set<number>();
  /** How the queue shows each queued user input in `pi.inbox`; generated inputs are absent. */
  private readonly queued = new Map<number, MessageQueueItem>();
  /**
   * Fed each entry as the room adds it, in id order, after `readCacheMissSeed` of the first, so
   * it holds what a replay of the whole history would, compactions included.
   */
  private readonly cacheMissTracker: CacheMissTrackerState = {};
  /** The cache-miss notice each active answer paid for. Fixed once the answer is added. */
  private readonly cacheMisses = new Map<number, CacheMissNotice>();
  /** Revision of each entry's latest presentation change. */
  private readonly revisions = new Map<number, number>();
  /** Increases with every presentation change. */
  revision = 0;
  /** Presentation passes queued or running. Frames wait until none is. */
  private passes = 0;
  private passChain: Promise<void> = Promise.resolve();
  /** Publications that arrive while the room loads; replayed over the loaded state. */
  private pending: CommitPublication[] | undefined = [];
  /**
   * `pi.live` as memory holds it. Streamed text and tool output are deferred commits that
   * pi-durable stores (and publishes) up to a second later, so the room takes this document
   * from a view observer, which sees each one as memory adopts it, and ignores its
   * publications. The observer advances inside the commit's adoption and the commit observer
   * a microtask later, so an entry and the `pi.live` change of its commit share a frame.
   */
  private live: JsonObject | undefined;
  private liveSeen = false;
  /** Start times of tasks running nested calls (`taskStartedAt`), and the reads in flight. */
  private readonly taskStarts = new Map<number, number>();
  private readonly readingTasks = new Set<number>();
  private readonly liveObservation: Promise<Observation<ConversationView>>;
  private readonly detach: Array<() => void> = [];
  /**
   * Settles when the room has loaded. Rejects when the load fails or the room closed
   * first (the Harness closed), so no waiter ever receives a closed room it must retry.
   */
  readonly ready: Promise<void>;

  /** Starts loading at once; callers await `ready`. */
  constructor(
    private readonly harness: Harness,
    readonly conversationId: ConversationId,
    private readonly renderers: MobileRendererRegistry,
    /** Where this conversation's user-message and tool-result media is stored. */
    private readonly media?: MessageMediaStore,
    /** Present while the session shows cache-miss notices; read when notices are derived. */
    private readonly notices?: () => NoticeSource | undefined,
  ) {
    // Subscribe before reading so no commit falls between the read and the listener.
    const commits = harness.observeCommits({
      advance: (publication) => this.publish(publication),
      end: () => {},
    });
    this.detach.push(() => commits.detach());
    this.detach.push(harness.subscribeClose(() => this.close()));
    // The smallest window: the room reads only the view's documents.
    this.liveObservation = harness.observeConversation(
      conversationId,
      { advance: (call) => this.observeLive(call), end: () => {} },
      context,
      { min: 1 },
    );
    this.liveObservation.then(
      (observation) => {
        if (this.closed) observation.detach();
        else this.detach.push(() => observation.detach());
      },
      () => {},
    );
    this.ready = this.load().then(
      () => {
        if (this.closed)
          throw new Error(`Conversation stream ${conversationId} closed while it loaded`);
      },
      (error: unknown) => {
        this.close();
        throw error;
      },
    );
  }

  private async load(): Promise<void> {
    const conversation = await this.harness.conversation(this.conversationId, context);
    if (!conversation) throw new Error(`Durable conversation ${this.conversationId} is missing`);
    const observation = await this.liveObservation;
    if (!this.liveSeen) this.live = observation.value.docs[LIVE_KIND];
    // The active transcript, not the conversation view: the view's entries are a window.
    const active = await conversation.context(context);
    // Installed whole, not through `addEntry`: the context lists the head marker first, then
    // the entries it keeps, whose ids are below the marker's and which `addEntry` drops.
    this.entries = [...active.entries];
    if (active.head) this.head = active.head.id;
    for (const entry of this.entries) this.index(entry);
    let first: number | undefined;
    for (const entry of this.entries) first = Math.min(first ?? entry.id, entry.id);
    // In id order the head entry follows the entries it keeps, as it does in the history.
    if (this.notices && first !== undefined)
      this.trackCacheMisses([
        ...(await readCacheMissSeed(conversation, first)),
        ...[...this.entries].sort((left, right) => left.id - right.id),
      ]);
    for (const spec of CONVERSATION_CLIENT_DOCS) {
      if (spec.kind === LIVE_KIND) continue;
      const value = await this.harness.snapshot(spec.doc, this.conversationId, context);
      if (value) this.setDoc(spec.kind, value);
    }
    this.applyLive();
    if (first !== undefined && first > 1) {
      const older = await conversation.entries(
        { maxEntryId: (first - 1) as EntryId },
        1,
        undefined,
        context,
      );
      this.hasOlder ||= older.items.length > 0;
    }
    await this.presentPass(this.entries.filter(isUserEntry), true, true);
    // Replaying commits the read already saw is idempotent: entries are keyed by id,
    // head moves re-select the same suffix, and each document ends at its newest value.
    const pending = this.pending ?? [];
    this.pending = undefined;
    for (const publication of pending) this.apply(publication);
    // `pi.live` that changed after the read above was only recorded; publications no longer
    // carry it, so apply the newest one here.
    this.applyLive();
    await this.settled();
  }

  /** A presentation pass is queued or running; frames wait for it. */
  get presenting(): boolean {
    return this.passes > 0;
  }

  /** Resolves when no presentation pass is queued or running. */
  async settled(): Promise<void> {
    while (this.passes > 0) await this.passChain;
  }

  /** Queue a presentation pass; subscribers flush when the last one ends. */
  private present(users: EntryRecord[], partials: boolean, inbox: boolean): void {
    this.passes += 1;
    this.passChain = this.passChain
      .then(() => this.presentPass(users, partials, inbox))
      .catch((error: unknown) => {
        // A Harness that closes mid-pass rejects its reads; the room closes with it.
        if (this.closed) return;
        log.error("conversation_stream.present_failed", {
          conversationId: this.conversationId,
          error: safeErrorMessage(error),
        });
        // Flushing now would send entries whose card or hiding is undecided (a raw
        // extension input, a recovered partial). End the room instead; each owner
        // re-attaches from its cursor to a fresh room, which decides on load.
        this.close(true);
      })
      .finally(() => {
        this.passes -= 1;
        if (this.passes === 0 && !this.closed && !this.pending)
          for (const subscriber of this.subscribers) subscriber.notify();
      });
  }

  /**
   * Decide input cards for `users`, hiding for every active attempt, and with `inbox` how
   * the queue shows each queued input, with the helpers trace history and `get_queue` use
   * (`readDurableInputCards`, `isRecoveredPartial`, `readQueuedInput`).
   */
  private async presentPass(
    users: readonly EntryRecord[],
    partials: boolean,
    inbox: boolean,
  ): Promise<void> {
    const targets = users.filter((entry) => this.ids.has(entry.id));
    if (targets.length) {
      const cards = await readDurableInputCards(
        this.harness,
        targets.map((entry) => entry.conversationId),
      );
      for (const entry of targets)
        if (this.ids.has(entry.id))
          this.setInputCard(entry.id, cards.entries.get(entry.id as EntryId));
    }
    if (inbox) await this.presentQueue();
    if (!partials) return;
    for (const entry of [...this.attempts.values()]) {
      const hidden = await isRecoveredPartial(entry, this.harness, this.entries);
      if (this.attempts.has(entry.id)) this.setHidden(entry.id, hidden);
    }
  }

  /**
   * The queue items of the inputs `pi.inbox` holds now. A generated input (an input-card
   * receipt) is left out, as `get_queue` leaves it out; its card metadata can land after the
   * input, so every pass checks every queued input again. A display never changes once
   * stored, so each input's item is read once.
   */
  private async presentQueue(): Promise<void> {
    const items = (this.committed.get(INBOX_KIND) as InboxState | undefined)?.items ?? [];
    const inputs = items.filter((item): item is QueuedInput => item.mode !== "write");
    const generated = inputs.length
      ? (await readDurableInputCards(this.harness, [this.conversationId])).submissions
      : new Set<number>();
    const shown = new Map<number, MessageQueueItem>();
    for (const input of inputs) {
      if (generated.has(input.id)) continue;
      shown.set(
        input.id,
        this.queued.get(input.id) ??
          (await readQueuedInput(this.harness, this.conversationId, input)),
      );
    }
    // Inputs that arrived during the reads are decided by the pass their commit queued.
    this.queued.clear();
    for (const [id, item] of shown) this.queued.set(id, item);
    if (this.committed.has(INBOX_KIND)) this.dirty.add(INBOX_KIND);
  }

  queuedInput(id: number): MessageQueueItem | undefined {
    return this.queued.get(id);
  }

  private setInputCard(id: number, card: ConversationEntryCard | undefined): void {
    if (sameCard(this.inputCards.get(id), card)) return;
    if (card) this.inputCards.set(id, card);
    else this.inputCards.delete(id);
    this.changed(id);
  }

  private setHidden(id: number, hidden: boolean): void {
    if (this.hidden.has(id) === hidden) return;
    if (hidden) this.hidden.add(id);
    else this.hidden.delete(id);
    this.changed(id);
  }

  /**
   * Feed entries the room just added (id order) to its tracker, like Pi's transcript replay: a
   * compaction or reset starts a new context, so the first answer after it is compared with
   * nothing, while the answers a compaction keeps keep their notices. O(entries added). While
   * the session hides notices the tracker still follows, and the answers get none.
   */
  private trackCacheMisses(entries: readonly EntryRecord[]): void {
    const source = this.notices?.();
    const notices = trackDurableCacheMisses(this.cacheMissTracker, entries, source?.models);
    if (!source) return;
    for (const [id, notice] of notices) {
      if (!this.ids.has(id)) continue;
      this.cacheMisses.set(id, notice);
      this.changed(id);
    }
  }

  private changed(id: number): void {
    this.entryViews.delete(id);
    this.revision += 1;
    this.revisions.set(id, this.revision);
  }

  /** View observer: synchronous, never throws, never calls Session APIs. */
  private observeLive(call: WatchCall<ConversationView>): void {
    if (this.closed || call.kind !== "value") return;
    this.liveSeen = true;
    const live = call.value.docs[LIVE_KIND];
    if (live === this.live) return;
    this.live = live;
    if (this.pending) return;
    this.applyLive();
    for (const subscriber of this.subscribers) subscriber.notify();
  }

  private applyLive(): void {
    // No nested call runs: the start times read so far are of tasks that ended.
    if (!this.live?.nestedTools) this.taskStarts.clear();
    if (this.live) this.setDoc(LIVE_KIND, this.live);
    else this.dropDoc(LIVE_KIND);
  }

  /** Commit observer: synchronous, never throws, never calls Session APIs. */
  private publish(publication: CommitPublication): void {
    if (this.closed) return;
    if (this.pending) {
      this.pending.push(publication);
      return;
    }
    try {
      if (!this.apply(publication)) return;
    } catch (error) {
      log.error("conversation_stream.apply_failed", {
        conversationId: this.conversationId,
        error: safeErrorMessage(error),
      });
      // A half-applied publication leaves the room out of step with the store, and the
      // next commit would build on that state. End the room like a failed presentation
      // pass: each owner re-attaches from its cursor to a fresh room that loads from the
      // store. Closing here is safe for a commit listener: it only runs the detaches and
      // the subscribers' synchronous `lose()`, and the owner's re-attach is asynchronous.
      this.close(true);
      return;
    }
    for (const subscriber of this.subscribers) subscriber.notify();
  }

  private apply(publication: CommitPublication): boolean {
    let changed = false;
    let cardsChanged = false;
    let inboxChanged = false;
    let attemptTaskChanged = false;
    const entries: EntryRecord[] = [];
    for (const change of publication.changes) {
      if (change.type === "entry") {
        if (change.value.conversationId === this.conversationId) entries.push(change.value);
        continue;
      }
      if (change.type === "task") {
        // A task's state decides whether its aborted attempts are hidden.
        const taskId = change.value.id;
        for (const attempt of this.attempts.values())
          if (attempt.byTaskId === taskId) attemptTaskChanged = true;
        continue;
      }
      if (
        change.type !== "document" ||
        change.conversationId !== this.conversationId ||
        change.record.key !== undefined
      )
        continue;
      if (change.record.kind === INPUT_CARDS_KIND) {
        cardsChanged = true;
        continue;
      }
      // `pi.live` comes from the view observer; a publication of it can be a second old.
      if (!CLIENT_DOC_KINDS.has(change.record.kind) || change.record.kind === LIVE_KIND) continue;
      if (change.record.kind === INBOX_KIND) inboxChanged = true;
      if (change.kind === "change") this.setDoc(change.record.kind, change.value);
      else this.dropDoc(change.record.kind);
      changed = true;
    }
    entries.sort((left, right) => left.id - right.id);
    const added = entries.filter((entry) => this.addEntry(entry));
    if (this.notices) this.trackCacheMisses(added);
    if (added.length || cardsChanged || inboxChanged || attemptTaskChanged) {
      // Card metadata is published before its input, but a late one still applies to it.
      const users = cardsChanged ? this.entries.filter(isUserEntry) : added.filter(isUserEntry);
      const partials = this.attempts.size > 0 && (added.length > 0 || attemptTaskChanged);
      const inbox = inboxChanged || cardsChanged;
      if (users.length || partials || inbox) this.present(users, partials, inbox);
    }
    return changed || added.length > 0;
  }

  private setDoc(kind: string, value: JsonObject): void {
    this.committed.set(kind, value);
    this.dirty.add(kind);
  }

  private dropDoc(kind: string): void {
    this.committed.delete(kind);
    this.projected.delete(kind);
    this.dirty.delete(kind);
  }

  private addEntry(entry: EntryRecord): boolean {
    const from = entry.head;
    if (from !== undefined) {
      if (entry.id === this.head) return false;
      // A head entry keeps the entries from its head, which are always a suffix, and goes first.
      const kept = this.entries.filter(
        (candidate) => candidate.head === undefined && candidate.id >= from,
      );
      if (this.head !== 0 || kept.length < this.entries.length) this.hasOlder = true;
      this.entries = [entry, ...kept];
      this.head = entry.id;
      this.ids.clear();
      this.calls.clear();
      this.attempts.clear();
      for (const candidate of this.entries) this.index(candidate);
      for (const id of [...this.entryViews.keys()])
        if (!this.ids.has(id)) this.entryViews.delete(id);
      for (const id of [...this.inputCards.keys()])
        if (!this.ids.has(id)) this.inputCards.delete(id);
      for (const id of [...this.hidden]) if (!this.ids.has(id)) this.hidden.delete(id);
      for (const id of [...this.cacheMisses.keys()])
        if (!this.ids.has(id)) this.cacheMisses.delete(id);
      for (const id of [...this.revisions.keys()]) if (!this.ids.has(id)) this.revisions.delete(id);
      this.markToolViewsDirty();
      return true;
    }
    // Ids at or below the head entry are either kept already or were dropped by it.
    if (this.ids.has(entry.id) || entry.id < this.head) return false;
    this.entries = [...this.entries, entry];
    this.index(entry);
    if (entry.model?.some((message) => message.role === "assistant")) this.markToolViewsDirty();
    return true;
  }

  private index(entry: EntryRecord): void {
    this.ids.add(entry.id);
    this.tip = Math.max(this.tip, entry.id);
    if (isAbortedAttempt(entry)) this.attempts.set(entry.id, entry);
    for (const message of entry.model ?? [])
      if (message.role === "assistant")
        for (const call of toolCallsOf(message))
          this.calls.set(call.id, { name: call.name, args: call.args });
  }

  /** Documents whose view reads committed tool calls (`pi.live`) are projected again. */
  private markToolViewsDirty(): void {
    for (const kind of this.committed.keys()) this.dirty.add(kind);
  }

  has(entryId: number): boolean {
    return this.ids.has(entryId);
  }

  entryView(entry: EntryRecord): ConversationEntryView {
    let view = this.entryViews.get(entry.id);
    if (!view) {
      view = projectEntry(
        entry,
        this.renderers,
        this,
        {
          inputCard: this.inputCards.get(entry.id),
          hidden: this.hidden.has(entry.id),
          cacheMiss: this.cacheMisses.get(entry.id),
        },
        this.media,
      );
      this.entryViews.set(entry.id, view);
    }
    return view;
  }

  /**
   * Smallest entry id a snapshot sends: the oldest of the newest
   * `CONVERSATION_SNAPSHOT_LIMIT` active entries, or 0 when they all fit. It only cuts
   * entries after the head entry, so a snapshot never splits the head marker from the
   * entries it keeps. Hidden entries count too, so the floor only rises until the head
   * moves: every client still holds the entries from the current floor on.
   */
  windowFloor(): number {
    const index = this.entries.length - CONVERSATION_SNAPSHOT_LIMIT;
    const entry = index > 0 ? this.entries[index] : undefined;
    return entry && entry.id > this.head ? entry.id : 0;
  }

  /** Active entries a snapshot shows from `floor` on, in display order. */
  visibleEntries(floor: number): ConversationEntryView[] {
    return this.entries
      .filter((entry) => entry.id >= floor && !this.hidden.has(entry.id))
      .map((entry) => this.entryView(entry));
  }

  /** Shown active entries after `entryId`, in order. Only valid while `entryId >= head`. */
  entriesAfter(entryId: number): ConversationEntryView[] {
    let start = this.entries.length;
    while (start > 0 && (this.entries[start - 1]?.id ?? 0) > entryId) start -= 1;
    return this.entries
      .slice(start)
      .filter((entry) => !this.hidden.has(entry.id))
      .map((entry) => this.entryView(entry));
  }

  /**
   * Active entries from `floor` up to `entryId` whose presentation changed after
   * `revision`, by id.
   */
  changedSince(revision: number, floor: number, entryId: number): ConversationEntryView[] {
    return this.restate(
      (entry) =>
        entry.id >= floor && entry.id <= entryId && (this.revisions.get(entry.id) ?? 0) > revision,
    );
  }

  /**
   * Active entries from `floor` up to `entryId` whose presentation is not their content
   * alone: aborted attempts, shown or hidden, and input cards. A resumed client may hold
   * either form.
   */
  presentedUpTo(floor: number, entryId: number): ConversationEntryView[] {
    return this.restate(
      (entry) =>
        entry.id >= floor &&
        entry.id <= entryId &&
        (this.attempts.has(entry.id) || this.inputCards.has(entry.id)),
    );
  }

  private restate(select: (entry: EntryRecord) => boolean): ConversationEntryView[] {
    return this.entries
      .filter(select)
      .sort((left, right) => left.id - right.id)
      .map((entry) => this.entryView(entry));
  }

  /** Current client documents. Values are immutable and shared by every subscriber. */
  clientDocs(): ReadonlyMap<string, JsonObject> {
    for (const kind of this.dirty) {
      const spec = CONVERSATION_CLIENT_DOCS.find((candidate) => candidate.kind === kind);
      const value = this.committed.get(kind);
      if (spec && value) this.projected.set(kind, spec.project(value, this));
    }
    this.dirty.clear();
    return this.projected;
  }

  call(name: string, args: unknown): ConversationToolCallView {
    if (typeof args !== "object" || args === null)
      return renderToolCall(this.renderers, name, args);
    const cached = this.callViews.get(args);
    if (cached?.name === name) return cached.view;
    const view = renderToolCall(this.renderers, name, args);
    this.callViews.set(args, { name, view });
    return view;
  }

  rowStream(callId: string): OppiToolLiveStream | undefined {
    return ROW_STREAMS.get(this.harness)?.get(this.conversationId)?.get(callId);
  }

  /** `showStreamOnRow` changed a row: send `pi.live` again with it. */
  rowStreamsChanged(): void {
    this.liveChanged();
  }

  /**
   * Read once per task, as `pi.live` first shows it running: the record's start survives
   * restarts, which a first-seen time here would not. `pi.live` is sent again once it is known.
   */
  taskStartedAt(taskId: number): number | undefined {
    const known = this.taskStarts.get(taskId);
    if (known !== undefined || this.readingTasks.has(taskId)) return known;
    this.readingTasks.add(taskId);
    this.harness.getTask(taskId as TaskId, context).then(
      (task) => {
        this.readingTasks.delete(taskId);
        if (task?.startedAt === undefined) return;
        this.taskStarts.set(taskId, task.startedAt);
        this.liveChanged();
      },
      () => this.readingTasks.delete(taskId),
    );
    return undefined;
  }

  /** Send `pi.live` again: its projection changed, not its value. */
  private liveChanged(): void {
    if (this.closed || this.pending || !this.live) return;
    this.applyLive();
    for (const subscriber of this.subscribers) subscriber.notify();
  }

  committedCall(callId: string): { name: string; args: unknown } | undefined {
    return this.calls.get(callId);
  }

  nestedCallDisplay(name: string, details: unknown): ToolDisplay | undefined {
    return this.renderers.toolDisplay(name, undefined, details);
  }

  join(subscriber: ConversationStreamSubscription): void {
    this.subscribers.add(subscriber);
  }

  leave(subscriber: ConversationStreamSubscription): void {
    this.subscribers.delete(subscriber);
    if (this.subscribers.size === 0) this.close();
  }

  /** `lost`: the room failed, so subscribers report the loss to their owners. */
  close(lost = false): void {
    if (this.closed) return;
    this.closed = true;
    for (const detach of this.detach.splice(0)) detach();
    for (const subscriber of [...this.subscribers])
      if (lost) subscriber.lose();
      else subscriber.dispose();
    const rooms = ROOMS.get(this.harness);
    if (rooms?.get(this.conversationId) === this) rooms.delete(this.conversationId);
  }
}

/** Clock and timer source for frame pacing (`Date.now` and `setTimeout` by default). */
export type ConversationStreamClock = {
  now: () => number;
  setTimer: (fn: () => void, ms: number) => () => void;
};

const SYSTEM_CLOCK: ConversationStreamClock = {
  now: () => Date.now(),
  setTimer: (fn, ms) => {
    const handle = setTimeout(fn, ms);
    return () => clearTimeout(handle);
  },
};

/** One socket's view of a room: what it has sent, and when it may send again. */
export class ConversationStreamSubscription {
  private sentHead = 0;
  private sentTip = 0;
  /** The room's presentation revision as of the last frame. */
  private sentRevision = 0;
  /**
   * Oldest entry id this client is known to hold from its first frame on. Presentation
   * changes below it are not restated: a restated entry the client lacks would land
   * before its window and make `older` skip the entries between. Pages the client loaded
   * through `older` keep the presentation they had, like trace history pages.
   */
  private sentFloor = 0;
  private sentDocs = new Map<string, JsonObject>();
  private timer: (() => void) | undefined;
  private lastSentAt = 0;
  private disposed = false;

  private readonly docs: readonly ClientDocSpec[];

  constructor(
    private readonly room: ConversationRoom,
    private readonly send: SendFrame,
    private readonly onLost?: () => void,
    private readonly mode: ConversationStreamMode = "full",
    /** `attach.previewBytes`: cut finished tool output in snapshots and resume updates. */
    private readonly previewBytes?: number,
    private readonly clock: ConversationStreamClock = SYSTEM_CLOCK,
  ) {
    this.docs = mode === "live" ? LIVE_DOCS : CONVERSATION_CLIENT_DOCS;
  }

  /**
   * The newest entry id sent; a new subscription started after it resumes this socket. A live
   * subscription sends no entries and has none.
   */
  get cursor(): number {
    return this.mode === "live" ? 0 : this.sentTip;
  }

  /**
   * First frame. A cursor that is a known active entry at or after the head resumes
   * with an `update` of the entries after it and every document whole; anything else
   * (no cursor, unknown id, or a head that moved past it) is a `snapshot`.
   */
  start(afterEntryId: number | undefined): void {
    if (
      this.mode === "full" &&
      afterEntryId !== undefined &&
      afterEntryId >= this.room.head &&
      this.room.has(afterEntryId)
    ) {
      this.sentHead = this.room.head;
      this.sentTip = afterEntryId;
      // The client's window is unknown; its snapshot floor was at most the current one.
      this.sentFloor = this.room.windowFloor();
      this.flush(true);
    } else this.sendSnapshot();
  }

  notify(): void {
    if (this.disposed || this.timer) return;
    const wait = Math.max(0, this.lastSentAt + CONVERSATION_FRAME_INTERVAL_MS - this.clock.now());
    // Even a zero wait yields, so commits published in the same turn share a frame.
    this.timer = this.clock.setTimer(() => {
      this.timer = undefined;
      if (!this.disposed) this.flush(false);
    }, wait);
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.timer?.();
    this.timer = undefined;
    this.room.leave(this);
  }

  /** The room failed: end this subscription and tell its owner, which may re-attach. */
  lose(): void {
    if (this.disposed) return;
    this.dispose();
    this.onLost?.();
  }

  private emit(frame: ConversationStreamServerMessage): void {
    this.lastSentAt = this.clock.now();
    this.send(frame);
  }

  /** This subscription's documents, current. */
  private currentDocs(): Map<string, JsonObject> {
    const all = this.room.clientDocs();
    const docs = new Map<string, JsonObject>();
    for (const { kind } of this.docs) {
      const value = all.get(kind);
      if (value !== undefined) docs.set(kind, value);
    }
    return docs;
  }

  private sendSnapshot(): void {
    const docs = this.currentDocs();
    this.sentHead = this.room.head;
    this.sentTip = this.room.tip;
    this.sentRevision = this.room.revision;
    this.sentFloor = this.room.windowFloor();
    this.sentDocs = docs;
    const live = this.mode === "live";
    this.emit({
      type: "snapshot",
      conversationId: this.room.conversationId,
      head: live ? 0 : this.room.head,
      hasOlder: !live && (this.room.hasOlder || this.sentFloor > 0),
      entries: live ? [] : previewed(this.room.visibleEntries(this.sentFloor), this.previewBytes),
      docs: Object.fromEntries(docs),
    });
  }

  /**
   * `resume` sends every document whole (or `null`), since the client's copies are unknown,
   * and restates every held entry whose presentation may differ from the client's copy.
   */
  private flush(resume: boolean): void {
    // The room notifies again when its presentation pass ends.
    if (this.room.presenting) return;
    const live = this.mode === "live";
    // A live subscription holds no entries, so a head move changes nothing it sent.
    if (!live && this.room.head !== this.sentHead) {
      this.sendSnapshot();
      return;
    }
    const restated = live
      ? []
      : resume
        ? this.room.presentedUpTo(this.sentFloor, this.sentTip)
        : this.room.changedSince(this.sentRevision, this.sentFloor, this.sentTip);
    const sent = live ? [] : [...restated, ...this.room.entriesAfter(this.sentTip)];
    // Entries that land while attached arrive whole: the client may hold their running output.
    const entries = resume ? previewed(sent, this.previewBytes) : sent;
    this.sentRevision = this.room.revision;
    const current = this.room.clientDocs();
    const docs: Record<string, ConversationDocOp[] | null> = {};
    for (const { kind } of this.docs) {
      const previous = this.sentDocs.get(kind);
      const next = current.get(kind);
      if (next === undefined) {
        if (previous !== undefined || resume) docs[kind] = null;
        this.sentDocs.delete(kind);
        continue;
      }
      if (next === previous) continue;
      const ops = previous === undefined ? [["r", next] as const] : diffRevisions(previous, next);
      this.sentDocs.set(kind, next);
      if (ops.length) docs[kind] = ops;
    }
    this.sentTip = this.room.tip;
    const hasDocs = Object.keys(docs).length > 0;
    if (!resume && !entries.length && !hasDocs) return;
    this.emit({
      type: "update",
      conversationId: this.room.conversationId,
      ...(entries.length || resume ? { entries } : {}),
      ...(hasDocs ? { docs } : {}),
    });
  }
}

/** Open rooms, loading or loaded. A room removes itself when it closes. */
const ROOMS = new WeakMap<Harness, Map<ConversationId, ConversationRoom>>();

/**
 * Streams extensions named on running calls' rows (`oppiHost().sessionLiveStreams`), by
 * conversation and call id. A room shows each in its call's `pi.live` slot as
 * `details.liveStream`, so clients show it under that row while the call runs; the stored result
 * keeps it only if the extension returns it there.
 */
const ROW_STREAMS = new WeakMap<Harness, Map<ConversationId, Map<string, OppiToolLiveStream>>>();

/** Shows `stream` on call `callId`'s row while it runs; `undefined` clears it (the call ended). */
export function showStreamOnRow(
  harness: Harness,
  conversationId: ConversationId,
  callId: string,
  stream: OppiToolLiveStream | undefined,
): void {
  let conversations = ROW_STREAMS.get(harness);
  if (!conversations) ROW_STREAMS.set(harness, (conversations = new Map()));
  const rows = conversations.get(conversationId) ?? new Map<string, OppiToolLiveStream>();
  const shown = rows.get(callId);
  if (stream && shown?.name === stream.name && shown.label === stream.label) return;
  if (!stream && !shown) return;
  if (stream) rows.set(callId, stream);
  else rows.delete(callId);
  if (rows.size) conversations.set(conversationId, rows);
  else conversations.delete(conversationId);
  ROOMS.get(harness)?.get(conversationId)?.rowStreamsChanged();
}

/** Takes stream `name` off every row of the conversation that shows it; how many it was on. */
export function hideStreamFromRows(
  harness: Harness,
  conversationId: ConversationId,
  name: string,
): number {
  const rows = ROW_STREAMS.get(harness)?.get(conversationId);
  const calls = [...(rows ?? [])].filter(([, stream]) => stream.name === name);
  for (const [callId] of calls) showStreamOnRow(harness, conversationId, callId, undefined);
  return calls.length;
}

async function roomFor(
  harness: Harness,
  conversationId: ConversationId,
  renderers: MobileRendererRegistry,
  scope?: MessageMediaStore,
  notices?: () => NoticeSource | undefined,
): Promise<ConversationRoom> {
  let rooms = ROOMS.get(harness);
  if (!rooms) {
    rooms = new Map();
    ROOMS.set(harness, rooms);
  }
  let room = rooms.get(conversationId);
  if (!room) {
    room = new ConversationRoom(harness, conversationId, renderers, scope, notices);
    rooms.set(conversationId, room);
  }
  await room.ready;
  return room;
}

/**
 * Attach one socket to a conversation. Sends the first frame before resolving;
 * `dispose()` ends it. Rooms are shared per conversation and close with their
 * last subscriber.
 */
export async function attachConversationStream(options: {
  harness: Harness;
  conversationId: ConversationId;
  renderers: MobileRendererRegistry;
  /** Where the conversation's user-message and tool-result media is stored. */
  media?: MessageMediaStore;
  /** Present while the session shows cache-miss notices, which entries then carry. */
  notices?: () => NoticeSource | undefined;
  /** Default `full`. */
  mode?: ConversationStreamMode;
  /** `full` mode's resume cursor. */
  afterEntryId?: number;
  /** `attach.previewBytes`: cut finished tool output in the first frame (`previewToolOutput`). */
  previewBytes?: number;
  /** Clock and timer source for frame pacing (`Date.now` and `setTimeout` by default). */
  clock?: ConversationStreamClock;
  send: SendFrame;
  /** The room failed after this subscription started; re-attach from `cursor` to resume. */
  onLost?: () => void;
}): Promise<ConversationStreamSubscription> {
  for (;;) {
    const room = await roomFor(
      options.harness,
      options.conversationId,
      options.renderers,
      options.media,
      options.notices,
    );
    // The first frame shows decided presentation only.
    await room.settled();
    // The last subscriber may have left this loaded room while we waited for it. It removed
    // itself from ROOMS, so the retry opens a new room.
    if (room.closed) continue;
    if (room.presenting) continue;
    const subscription = new ConversationStreamSubscription(
      room,
      options.send,
      options.onLost,
      options.mode,
      options.previewBytes,
      options.clock,
    );
    room.join(subscription);
    try {
      subscription.start(options.afterEntryId);
    } catch (error) {
      // No owner will ever dispose a subscription whose attach failed; leaving it in the
      // room would send it frames, and each retry would leak another.
      subscription.dispose();
      throw error;
    }
    return subscription;
  }
}

/**
 * The `older` page: up to `limit` shown entries before `beforeEntryId`, oldest first, with
 * the presentation the stream and trace history give them. Reads `conversation.entries()`
 * newest first, like the trace pages do.
 */
export async function readOlderConversationEntries(options: {
  harness: Harness;
  conversationId: ConversationId;
  renderers: MobileRendererRegistry;
  /** Where the conversation's user-message and tool-result media is stored. */
  media?: MessageMediaStore;
  /** Present while the session shows cache-miss notices, which entries then carry. */
  notices?: NoticeSource;
  beforeEntryId: number;
  limit?: number;
  /** The socket's `attach.previewBytes`: cut finished tool output (`previewToolOutput`). */
  previewBytes?: number;
}): Promise<OlderFrame> {
  const { harness, conversationId, renderers, beforeEntryId } = options;
  const limit = Math.min(
    Math.max(1, options.limit ?? CONVERSATION_OLDER_LIMIT),
    CONVERSATION_OLDER_MAX,
  );
  const conversation = await harness.conversation(conversationId, context);
  if (!conversation) throw new Error(`Durable conversation ${conversationId} is missing`);
  const scanned: EntryRecord[] = [];
  const shown: EntryRecord[] = [];
  // Recovery evidence past the page: only the first assistant entry after it (`readRetryEvidence`).
  let after: EntryRecord[] | undefined;
  let cursor;
  if (beforeEntryId > 1)
    do {
      const page = await conversation.entries(
        { maxEntryId: (beforeEntryId - 1) as EntryId },
        limit,
        cursor,
        context,
      );
      cursor = page.next;
      scanned.push(...page.items);
      for (const entry of page.items) {
        if (isAbortedAttempt(entry)) {
          after ??= await readRetryEvidence(conversation, beforeEntryId - 1);
          if (await isRecoveredPartial(entry, harness, [...scanned, ...after])) continue;
        }
        shown.push(entry);
      }
    } while (shown.length < limit && cursor !== undefined);
  const page = shown.slice(0, limit).reverse();
  const users = page.filter(isUserEntry);
  const cards = users.length
    ? (
        await readDurableInputCards(
          harness,
          users.map((entry) => entry.conversationId),
        )
      ).entries
    : new Map<EntryId, ConversationEntryCard>();
  // `scanned` is newest first and contiguous; the seed compares its oldest answer.
  const oldest = scanned.at(-1);
  const notices =
    options.notices && oldest
      ? trackDurableCacheMisses(
          {},
          [...(await readCacheMissSeed(conversation, oldest.id)), ...[...scanned].reverse()],
          options.notices.models,
        )
      : new Map<number, CacheMissNotice>();
  const tools: ToolPresenter = {
    call: (name, args) => renderToolCall(renderers, name, args),
    committedCall: () => undefined,
  };
  return {
    type: "older",
    conversationId,
    entries: page.map((entry) => {
      const view = projectEntry(
        entry,
        renderers,
        tools,
        { inputCard: cards.get(entry.id as EntryId), cacheMiss: notices.get(entry.id) },
        options.media,
      );
      return options.previewBytes === undefined
        ? view
        : previewToolOutput(view, options.previewBytes);
    }),
    hasOlder: shown.length > limit || cursor !== undefined,
  };
}
