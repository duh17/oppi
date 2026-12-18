/**
 * Classic Pi session events for one durable conversation, derived from its state.
 *
 * The session socket's classic consumers (`SessionEventProcessor`, Live Voice, the trace and
 * telemetry) still read Pi `AgentSessionEvent`s. Durable has no event API: everything they
 * carried is state in the conversation view (`pi.live`, `pi.inbox`, entries), so each view
 * value is diffed against the previous one and the difference is told as events, in the order
 * the coding agent tells them.
 *
 * The view watch is the one ordered source for entries and `pi.live`, so an entry and the
 * live state its commit cleared always arrive together; it sees deferred progress commits at
 * once, before pi-durable stores them. Commit publications add only what no view holds: task
 * faults and nested call results. Why a run gave no answer is `pi.live.runFailure`; which
 * queued input was placed is read from its submission record when it leaves `pi.inbox`.
 */
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import type { AgentSessionEvent } from "@earendil-works/pi-coding-agent";
import type { AssistantMessage, AssistantMessageEvent } from "@earendil-works/pi-ai";
import {
  CompactionEntry,
  NestedCallDoc,
  UserEntry,
  type CommitObservation,
  type CommitPublication,
  type CompactionResult,
  type Conversation,
  type ConversationRetryPolicy,
  type ConversationView,
  type ConversationWatch,
  type EntryId,
  type EntryRecord,
  type Harness,
  type InboxState,
  type JsonObject,
  type LiveState,
  type NestedToolExecutionResult,
  type NestedToolSlot,
  type RunFailure,
  type SubmissionId,
  type SubmissionRecord,
  type TaskId,
  type ToolSlot,
} from "@earendil-works/pi-durable";
import {
  AGENT_MESSAGE_ENTRY_KIND,
  agentMessageOrigin,
} from "../plugins/subagents/agent-message.js";
import { USER_INPUT_ENTRY_KIND, userInputData } from "./prompt-context.js";
import type { BackendCompactionEnd, BackendRunState } from "./agent-backend.js";
import { continuesAfter, runFailureText } from "./durable-failure-cards.js";
import { willFallbackSwitch, type ModelFallback } from "./durable-model-switch.js";
import { compactionSummary, isRecoveredPartial } from "./durable-history-rules.js";
import { durableContextTokens } from "./durable-session-stats.js";
import { readDurableInputCards } from "./durable-input-cards.js";
import { clientToolResult } from "./durable-tool-result-content.js";
import { hideStreamFromRows, showStreamOnRow } from "./durable-conversation-stream.js";
import type { OppiToolLiveStream } from "./durable-extension-api.js";

type PlacedInput = Extract<SubmissionRecord, { type: "input"; status: "placed" | "done" }>;
type Slot = ToolSlot | NestedToolSlot;

/** A task that faulted or was orphaned: its card and live error. */
type DurableTaskFailure = { taskId: TaskId; kind: string; message: string };

/** What one view value (or one batch of task faults) told, in order. */
export type ClassicFrame = {
  /** Pi events, in the coding agent's order. */
  events: AgentSessionEvent[];
  /** Entries this value added, in id order, shown or not. */
  appended: EntryRecord[];
  /** Queued inputs this value placed. */
  placed: PlacedInput[];
  /** Why the run this value ended gave no answer (`pi.live.runFailure`). */
  runFailure?: RunFailure;
  /** The newest answer this value showed (its `message_end`). */
  answer?: AssistantMessage;
  /** How the compactions this value ended went (their `compaction_end`). */
  compactionsEnded: BackendCompactionEnd[];
  /** Set when this value began or ended a compaction: whether one still runs. */
  compacting?: boolean;
  inboxChanged: boolean;
  /** A run began: the value's `pi.live.run`, or one folded inside the value. */
  runStarted: boolean;
  /** The value shows a new `pi.live.run`, not only a run folded inside it. */
  newRun: boolean;
  runEnded: boolean;
  /** No run follows the one this value ended: it tells `agent_settled`. */
  settled: boolean;
  /**
   * A run Oppi continues (`continuesAfter` or `willFallbackSwitch`): one a host stop cut off
   * (`interrupted`), one that failed (`model_error`, `no_model`) with inputs queued behind it, or
   * a quota `model_error` whose Agent has an untried fallback model. Its `agent_settled` is held
   * until the continue starts a run (`settle` when none does).
   */
  continuation?: RunFailure;
  /** `runFailure` is being handed to an automatic fallback model switch: suppress live error and tracker error. */
  fallbackSwitch?: boolean;
  taskFailures: DurableTaskFailure[];
};

const NESTED_CALL_KIND = NestedCallDoc.definition.kind;

type Compacting = { reason: string; tokensBefore: number; result?: CompactionResult };

function liveOf(view: ConversationView): LiveState {
  return (view.docs["pi.live"] as LiveState | undefined) ?? {};
}

/**
 * Whether `now` holds the run `was` held. pi-durable names no run: `taskId` is its generation's,
 * handed to a new one each tool round (`handOver`), and `inputs` empties once the run answered and
 * waits for its `afterRun` tasks (`holdRun`), keeping that generation. Every run starts with
 * inputs and keeps its first until that hold, so the first input names a run; an empty list is the
 * run that held it. A value that folds a run's end with the next run's start, answer, and hold
 * reads as the first run held; its `taskId` tells only a run already held when `was` was taken.
 */
function sameRun(was: LiveState["run"], now: LiveState["run"]): boolean {
  if (was === undefined || now === undefined) return was === now;
  const [first] = now.inputs;
  if (first !== undefined) return first === was.inputs[0];
  return was.inputs.length > 0 || now.taskId === was.taskId;
}

function inboxOf(view: ConversationView): InboxState["items"] {
  return (view.docs["pi.inbox"] as InboxState | undefined)?.items ?? [];
}

function pi(event: object): AgentSessionEvent {
  return event as AgentSessionEvent;
}

function emptyFrame(): ClassicFrame {
  return {
    events: [],
    appended: [],
    placed: [],
    compactionsEnded: [],
    inboxChanged: false,
    runStarted: false,
    newRun: false,
    runEnded: false,
    settled: false,
    taskFailures: [],
  };
}

/**
 * Newest assistant written after the latest user input: `pi.user`, a user input with context,
 * or an agent message.
 * Compaction summaries and reset handoffs are user-role but not a new turn.
 * An assistant older than that user entry belongs to a finished turn.
 */
function newestAssistantOfActiveRun(entries: readonly EntryRecord[]): AssistantMessage | undefined {
  let lastUserId = -1;
  let newest: { id: number; message: AssistantMessage } | undefined;
  for (const entry of entries) {
    const message = entry.model?.[0];
    if (
      (UserEntry.is(entry) ||
        entry.kind === AGENT_MESSAGE_ENTRY_KIND ||
        entry.kind === USER_INPUT_ENTRY_KIND) &&
      entry.id > lastUserId
    )
      lastUserId = entry.id;
    if (message?.role === "assistant" && (!newest || entry.id > newest.id))
      newest = { id: entry.id, message };
  }
  if (!newest || newest.id < lastUserId) return undefined;
  return newest.message;
}

/** Prefix growth stays a suffix delta. A rewrite carries the whole current text. */
function contentDelta(previous: string, next: string): string | undefined {
  if (next === previous) return undefined;
  return next.startsWith(previous) ? next.slice(previous.length) : next;
}

/**
 * How the streamed answer's text and thinking grew from `prev` to `next`, block by block, as
 * deltas: the context gauge, turn TTFT, and Live Voice read them. Built from the values, not
 * from watch operations, so a folded or replaced value reads the same.
 */
function messageUpdates(
  prev: AssistantMessage | undefined,
  next: AssistantMessage,
): AssistantMessageEvent[] {
  const events: AssistantMessageEvent[] = [];
  for (const [contentIndex, block] of next.content.entries()) {
    if (block.type !== "text" && block.type !== "thinking") continue;
    const kind = block.type;
    const old = prev?.content[contentIndex];
    const text = block.type === "text" ? block.text : block.thinking;
    const oldText =
      old?.type === "text" && kind === "text"
        ? old.text
        : old?.type === "thinking" && kind === "thinking"
          ? old.thinking
          : "";
    const delta = contentDelta(oldText, text);
    if (delta)
      events.push({
        type: `${kind}_delta`,
        contentIndex,
        delta,
        partial: next,
      } as AssistantMessageEvent);
  }
  return events;
}

/** What a nested call gave its script, as the text a tool row shows. */
function nestedResultText(result: NestedToolExecutionResult): string {
  const value = result.structuredOutput;
  if (value !== undefined) return typeof value === "string" ? value : JSON.stringify(value);
  return result.diagnostics
    .filter((diagnostic) => diagnostic.severity === "error")
    .map((diagnostic) => diagnostic.message)
    .join("\n");
}

function dummyAssistant(): AssistantMessage {
  return {
    role: "assistant",
    content: [],
    api: "anthropic-messages",
    provider: "faux",
    model: "faux-1",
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
  };
}

function isNested(slot: Slot): slot is NestedToolSlot {
  return "parentCallId" in slot;
}

/** Slots of one value by identity: a model-issued call by call id, a nested one by task id. */
function slotsOf(live: LiveState): Map<string, Slot> {
  const slots = new Map<string, Slot>();
  for (const slot of live.tools ?? []) slots.set(`call:${slot.callId}`, slot);
  for (const slot of live.nestedTools ?? []) slots.set(`task:${slot.taskId}`, slot);
  return slots;
}

/**
 * A call that started and has not ended: running, or parked (`sleeping`, `waiting`) until a signal
 * or its tasks wake it. A parked call is still the same call, so a wake is not a second start.
 */
function started(slot: Slot | undefined): boolean {
  return slot?.status === "running" || slot?.status === "sleeping" || slot?.status === "waiting";
}

function parentOf(slot: Slot): { parentToolCallId?: string } {
  return isNested(slot) ? { parentToolCallId: slot.parentCallId } : {};
}

/** A live conversation's tool rows, to show a stream under (`oppi stream show`, plugins). */
export type DurableToolRows = Pick<DurableClassicEvents, "showLiveStream" | "hideLiveStream">;

/**
 * One serialized consumer of a conversation's view watch. `frame` diffs each value against the
 * last; it never waits for progress inside the watch, so changes that land meanwhile arrive
 * folded into the next value.
 */
export class DurableClassicEvents {
  inputCards: Awaited<ReturnType<typeof readDurableInputCards>> = {
    entries: new Map(),
    submissions: new Set(),
  };
  /** The last value told; the acquisition value before `start`. */
  private current: ConversationView;
  /** Largest entry id told. */
  private tip: number;
  /** The streamed answer as told so far. */
  private shown?: AssistantMessage;
  /** Arguments of each call told as started, for its updates and end. */
  private readonly toolArgs = new Map<string, JsonObject>();
  private readonly compacting = new Map<TaskId, Compacting>();
  private retry?: { attempt: number; error: string; taskId?: TaskId };
  /** Nested call results from commit publications, by the nested call's task. */
  private readonly nestedResults = new Map<TaskId, NestedToolExecutionResult>();
  private settleHeld = false;
  private chain: Promise<void> = Promise.resolve();
  private commits?: CommitObservation;
  private stopped = false;

  private constructor(
    private readonly harness: Harness,
    private readonly conversation: Conversation,
    private readonly watch: ConversationWatch,
    private readonly retryPolicy: () => Partial<ConversationRetryPolicy>,
    private readonly modelFallback?: () => ModelFallback | undefined,
  ) {
    this.current = watch.value;
    this.tip = Math.max(0, ...watch.value.entries.map((entry) => entry.id));
  }

  static async open(
    harness: Harness,
    conversation: Conversation,
    retryPolicy: () => Partial<ConversationRetryPolicy>,
    modelFallback?: () => ModelFallback | undefined,
  ): Promise<DurableClassicEvents> {
    const watch = await conversation.watch(context);
    const events = new DurableClassicEvents(
      harness,
      conversation,
      watch,
      retryPolicy,
      modelFallback,
    );
    try {
      await events.refreshInputCards();
    } catch (error) {
      await watch.stop();
      throw error;
    }
    return events;
  }

  /** The conversation view as last told: its documents are what the events said. */
  get view(): ConversationView {
    return this.current;
  }

  /** A compaction began and has not ended, as the events told it. */
  get isCompacting(): boolean {
    return this.compacting.size > 0;
  }

  private async refreshInputCards(): Promise<void> {
    this.inputCards = await readDurableInputCards(this.harness, [
      this.conversation.id,
      ...this.current.entries.map((entry) => entry.conversationId),
    ]);
  }

  /**
   * Re-bind a live run without inventing another input. `recovering`: startup recovery resends
   * the request, so its old partial is not shown.
   */
  snapshot(recovering: boolean): AgentSessionEvent[] {
    const live = liveOf(this.current);
    const events: AgentSessionEvent[] = [];
    if (live.run) events.push(pi({ type: "agent_start" }));
    const message = live.generation?.message as AssistantMessage | undefined;
    // A recovering attach never shows the old partial: startup resends its request. It is
    // recorded as shown, so a later value that still holds it does not stream it either.
    if (message && recovering) this.shown = message;
    else if (message) events.push(...this.streamed(message));
    for (const slot of slotsOf(live).values()) {
      if (!started(slot)) continue;
      events.push(this.toolStart(slot, this.current.entries), ...this.toolUpdate(slot));
    }
    const retry = live.generation?.retry;
    if (retry && live.generation) {
      this.retry = { attempt: live.generation.attempt, error: retry.error };
      events.push(this.retryStart(live.generation.attempt, retry, Date.now()));
    }
    for (const status of live.compactions ?? []) {
      this.compacting.set(status.taskId, {
        reason: status.trigger,
        tokensBefore: durableContextTokens(this.current.entries),
      });
      events.push(pi({ type: "compaction_start", reason: status.trigger }));
    }
    return events;
  }

  /**
   * Deliver every later value, and task faults from commits, to `listener`, one frame at a
   * time. A listener that throws ends the watch, as the event stream did.
   */
  start(listener: (frame: ClassicFrame) => Promise<void>): void {
    this.commits = this.harness.observeCommits({
      advance: (publication) => this.publish(publication, listener),
      end: () => {},
    });
    this.watch.start(async (call) => {
      if (call.kind === "value")
        await this.enqueue(async () => listener(await this.frame(call.value)));
    });
  }

  async stop(): Promise<void> {
    this.stopped = true;
    this.commits?.detach();
    this.commits = undefined;
    await this.watch.stop();
    await this.chain;
  }

  /**
   * Names `stream` on the row of the model-issued call running now (the newest, when several
   * run) until that call ends (`showStreamOnRow`). Returns the call's id; undefined while no call
   * runs. Any tool's row takes it, so an extension can show work it watches under the call that
   * caused it, such as a code mode script driving a browser.
   */
  showLiveStream(stream: OppiToolLiveStream): string | undefined {
    const slot = [...(liveOf(this.current).tools ?? [])].reverse().find(started);
    if (!slot) return undefined;
    showStreamOnRow(this.harness, this.conversation.id, slot.callId, stream);
    return slot.callId;
  }

  /** Takes stream `name` off the rows that show it; how many it was on. */
  hideLiveStream(name: string): number {
    return hideStreamFromRows(this.harness, this.conversation.id, name);
  }

  /** The held `agent_settled`, when no run followed the failed one after all. */
  settle(): AgentSessionEvent[] {
    if (!this.settleHeld) return [];
    this.settleHeld = false;
    return [pi({ type: "agent_settled" })];
  }

  private enqueue(work: () => Promise<void>): Promise<void> {
    const next = this.chain.then(() => (this.stopped ? undefined : work()));
    this.chain = next.catch(() => {});
    return next;
  }

  /** Commit listener: synchronous, never throws, never calls Session APIs. */
  private publish(
    publication: CommitPublication,
    listener: (frame: ClassicFrame) => Promise<void>,
  ): void {
    const failures: DurableTaskFailure[] = [];
    for (const change of publication.changes) {
      if (
        change.type === "document" &&
        change.kind === "change" &&
        change.record.kind === NESTED_CALL_KIND &&
        change.conversationId === this.conversation.id
      ) {
        const state = change.value as { taskId?: TaskId; result?: NestedToolExecutionResult };
        if (state.taskId !== undefined && state.result !== undefined)
          this.nestedResults.set(state.taskId, state.result);
      }
      if (change.type !== "task" || change.value.conversationId !== this.conversation.id) continue;
      const task = change.value;
      if (task.state.status !== "terminal") continue;
      if (task.kind === "pi.generation" || task.kind === "pi.compaction") continue;
      const outcome = task.state.outcome;
      if (outcome.status === "faulted" || outcome.status === "orphaned")
        failures.push({
          taskId: task.id,
          kind: task.kind,
          message: outcome.status === "faulted" ? outcome.error.message : outcome.reason,
        });
    }
    if (failures.length)
      void this.enqueue(() => listener({ ...emptyFrame(), taskFailures: failures })).catch(
        () => {},
      );
  }

  /** The events between the last value told and `next`. */
  async frame(next: ConversationView): Promise<ClassicFrame> {
    const frame = emptyFrame();
    const prev = this.current;
    const was = liveOf(prev);
    const now = liveOf(next);
    const out = frame.events;
    const appended = next.entries
      .filter((entry) => entry.id > this.tip)
      .sort((left, right) => left.id - right.id);
    frame.appended = appended;
    frame.inboxChanged = prev.docs["pi.inbox"] !== next.docs["pi.inbox"];
    this.current = next;
    this.tip = Math.max(this.tip, ...appended.map((entry) => entry.id));
    if (appended.length || frame.inboxChanged) await this.refreshInputCards();

    // Reads first, so the events below are built from one consistent picture.
    const startedCompactions = (now.compactions ?? []).filter(
      (status) => !(was.compactions ?? []).some((old) => old.taskId === status.taskId),
    );
    for (const status of startedCompactions)
      this.compacting.set(status.taskId, {
        reason: status.trigger,
        tokensBefore: durableContextTokens(next.entries),
      });
    const hidden = new Set<number>();
    for (const entry of appended) {
      const message = entry.model?.[0];
      if (
        CompactionEntry.is(entry) ||
        this.inputCards.entries.has(entry.id) ||
        (await isRecoveredPartial(entry, this.harness, next.entries)) ||
        // Overflow compaction is admitted in the same commit as the failed response it retries.
        (message?.role === "assistant" &&
          message.stopReason === "error" &&
          startedCompactions.some((status) => status.trigger === "overflow"))
      )
        hidden.add(entry.id);
    }
    const compactionEnds = await this.compactionEnds(was, now, appended, frame.inboxChanged);
    frame.compactionsEnded = compactionEnds.ended;
    if (startedCompactions.length || compactionEnds.ended.length)
      frame.compacting = this.compacting.size > 0;
    const nestedEnds = await this.nestedEnds(was, now, next.entries);
    const runChanged = !sameRun(was.run, now.run);
    const runStarted = now.run !== undefined && runChanged;
    const runs = await this.endedRuns(was, now, runChanged, runStarted, appended, hidden);
    frame.runEnded = runs.length > 0;
    frame.newRun = runStarted;
    frame.runStarted = runStarted || runs.some((run) => run.folded);
    frame.placed = await this.placedInputs(prev, next);
    frame.runFailure = [...runs].reverse().find((run) => run.failure)?.failure;
    const fallbackSwitch =
      frame.runFailure !== undefined &&
      (await willFallbackSwitch(
        this.harness,
        this.conversation.id,
        frame.runFailure,
        this.modelFallback?.(),
      ));
    if (fallbackSwitch) {
      frame.fallbackSwitch = true;
      for (const entry of appended) {
        const message = entry.model?.[0];
        if (message?.role === "assistant" && message.stopReason === "error") hidden.add(entry.id);
      }
    }

    // 1.5.0 folds the commits made while this listener runs into one value, so one value can
    // end a tool round and stream the next answer, or hold a whole run. Progress of what was
    // already shown goes first; then entries and ends, turn and run boundaries, and last the
    // progress of what began.
    if (runs[0]?.folded && !was.run) out.push(pi({ type: "agent_start" }));
    const before = slotsOf(was);
    const after = slotsOf(now);
    const message = now.generation?.message as AssistantMessage | undefined;
    if (
      message &&
      this.shown &&
      message !== this.shown &&
      this.shown.timestamp === message.timestamp
    )
      out.push(...this.updates(this.shown, message));
    for (const [key, slot] of after) {
      const previous = before.get(key);
      if (slot.status !== "running" || previous?.status !== "running") continue;
      if (slot.output !== previous.output || slot.details !== previous.details)
        out.push(...this.toolUpdate(slot));
    }
    const generation = now.generation;
    const retry = generation?.retry;
    const retryStarted =
      generation !== undefined &&
      retry !== undefined &&
      (was.generation?.retry === undefined || was.generation.attempt !== generation.attempt);
    if (generation && retry && retryStarted) {
      const failed = appended.find((entry) => entry.model?.[0]?.role === "assistant");
      this.retry = {
        attempt: generation.attempt,
        error: retry.error,
        taskId: failed?.byTaskId ?? now.run?.taskId,
      };
      out.push(this.retryStart(generation.attempt, retry, Date.now()));
    }

    // Tools that end, entries in append order (a tool's end right before its result), and the
    // compaction a summary entry finishes.
    const ends: Array<{ slot: Slot; entry?: EntryRecord }> = [];
    for (const [key, previous] of before) {
      if (previous.status === "done" || isNested(previous)) continue;
      const slot = after.get(key) as ToolSlot | undefined;
      if (slot?.status === "done")
        ends.push({ slot, entry: appended.find((entry) => entry.id === slot.entry) });
      else if (slot === undefined)
        ends.push({ slot: previous, entry: resultOf(appended, previous.callId) });
    }
    for (const [key, slot] of after)
      if (!isNested(slot) && slot.status === "done" && !before.has(key))
        ends.push({ slot, entry: appended.find((entry) => entry.id === slot.entry) });
    for (const end of nestedEnds) out.push(end);
    for (const entry of appended) {
      for (const end of ends)
        if (end.entry === entry) out.push(...this.endTool(end.slot, next.entries, entry));
      out.push(...(compactionEnds.placed.get(entry.id) ?? []));
      const message = entry.model?.[0];
      if (!message) continue;
      if (hidden.has(entry.id)) {
        if (message.role === "assistant") this.shown = undefined;
        continue;
      }
      // A streamed answer already started with its first partial; one that landed whole (no
      // partial of it was shown) streams its content now, as Pi's start is empty then deltas.
      if (message.role !== "assistant") out.push(pi({ type: "message_start", message }));
      else if (!this.shown) out.push(...this.streamed(message));
      if (message.role === "assistant") {
        this.shown = undefined;
        frame.answer = message;
      }
      const agentMessage = agentMessageOrigin(entry.kind, entry.data);
      const userInput = userInputData(entry.kind, entry.data);
      out.push(
        pi({
          type: "message_end",
          message,
          entryId: String(entry.id),
          ...(agentMessage ? { agentMessage } : {}),
          ...(userInput ? { userInput } : {}),
        }),
      );
      if (
        this.retry &&
        !retryStarted &&
        message.role === "assistant" &&
        (!this.retry.taskId || this.retry.taskId === entry.byTaskId)
      ) {
        const success = ["stop", "length", "toolUse"].includes(message.stopReason);
        out.push(
          pi({
            type: "auto_retry_end",
            success,
            attempt: this.retry.attempt,
            ...(success ? {} : { finalError: message.errorMessage ?? this.retry.error }),
          }),
        );
        this.retry = undefined;
      }
    }
    for (const end of ends)
      if (end.entry === undefined) out.push(...this.endTool(end.slot, next.entries));
    out.push(...compactionEnds.unplaced);

    // Turn and run ends, then what began. Only a turn's end is told: it releases the tool-output
    // snapshots the translation held for full-output reads; nothing reads a turn's start.
    if (was.run !== undefined && was.run.taskId !== now.run?.taskId)
      out.push(pi({ type: "turn_end", message: this.shown ?? dummyAssistant(), toolResults: [] }));
    for (const [index, run] of runs.entries()) {
      // A run that began after another ended in this value starts here.
      if (run.folded && index > 0) out.push(pi({ type: "agent_start" }));
      if (run.folded)
        out.push(pi({ type: "turn_end", message: dummyAssistant(), toolResults: [] }));
      if (this.retry) {
        out.push(
          pi({
            type: "auto_retry_end",
            success: false,
            attempt: this.retry.attempt,
            finalError: this.retry.error,
          }),
        );
        this.retry = undefined;
      }
      const assistant = newestAssistantOfActiveRun(next.entries);
      // Durable's run end names no messages. The ending run's assistant goes last, as in Pi's
      // list: SessionEventProcessor records turn_error from it, and Live Voice says a failed or
      // stopped run failed. A run a fallback model takes over retries, so Live Voice stays quiet.
      const willRetry = fallbackSwitch && index === runs.length - 1;
      out.push(pi({ type: "agent_end", messages: assistant ? [assistant] : [], willRetry }));
      this.shown = undefined;
      this.toolArgs.clear();
      this.nestedResults.clear();
      // Classic settles once no run follows: hold it when another run starts in this value, when
      // a failed run left inputs queued, which a continue submission starts once its failure card
      // is written, or when a host stop cut the run off (`interrupted`), which a continue picks up
      // where it was, as 1.4.0's resend did (`DurableAgentController.continueAfterFailedRun`).
      if (index < runs.length - 1 || runStarted) {
        this.settleHeld = false;
        continue;
      }
      const failure = run.failure;
      if (
        failure &&
        (fallbackSwitch || (await continuesAfter(this.harness, failure, inboxOf(next))))
      ) {
        this.settleHeld = true;
        frame.continuation = failure;
      } else {
        frame.settled = true;
        out.push(pi({ type: "agent_settled" }));
      }
    }
    for (const status of startedCompactions)
      out.push(pi({ type: "compaction_start", reason: status.trigger }));
    if (runStarted) {
      this.settleHeld = false;
      out.push(pi({ type: "agent_start" }));
    }
    // What began: calls that started running, and an answer not shown before.
    for (const [key, slot] of after) {
      if (!started(slot) || started(before.get(key))) continue;
      out.push(this.toolStart(slot, next.entries), ...this.toolUpdate(slot));
    }
    const streaming = now.generation?.message as AssistantMessage | undefined;
    if (streaming && streaming !== this.shown && this.shown?.timestamp !== streaming.timestamp)
      out.push(...this.streamed(streaming));
    return frame;
  }

  /**
   * The runs this value ended, in order: the run shown before (`pi.live.run` left or changed),
   * then one that began and ended inside the value, which 1.5.0's folding hides from `run`.
   * Such a run shows as a new `runFailure`, or, when it answered, as an assistant entry
   * appended with no run before or after.
   */
  private async endedRuns(
    was: LiveState,
    now: LiveState,
    runChanged: boolean,
    runStarted: boolean,
    appended: readonly EntryRecord[],
    hidden: ReadonlySet<number>,
  ): Promise<Array<{ inputs: readonly SubmissionId[]; failure?: RunFailure; folded: boolean }>> {
    const runs: Array<{ inputs: readonly SubmissionId[]; failure?: RunFailure; folded: boolean }> =
      [];
    const ended = runChanged ? was.run : undefined;
    if (ended) {
      const failure = await this.failureOf(ended, now, runStarted);
      runs.push({ inputs: ended.inputs, folded: false, ...(failure ? { failure } : {}) });
    }
    const failure = now.runFailure;
    if (
      failure &&
      failure.taskId !== was.runFailure?.taskId &&
      failure.inputs[0] !== ended?.inputs[0]
    )
      runs.push({ inputs: failure.inputs, failure, folded: true });
    else if (
      runs.length === 0 &&
      !was.run &&
      !now.run &&
      appended.some((entry) => entry.model?.[0]?.role === "assistant" && !hidden.has(entry.id))
    )
      runs.push({ inputs: [], folded: true });
    return runs;
  }

  /** A first partial: an empty start, then its content as deltas, as Pi streams it. */
  private streamed(message: AssistantMessage): AgentSessionEvent[] {
    this.shown = message;
    return [pi({ type: "message_start", message }), ...this.updates(undefined, message)];
  }

  private updates(prev: AssistantMessage | undefined, next: AssistantMessage): AgentSessionEvent[] {
    this.shown = next;
    return messageUpdates(prev, next).map((assistantMessageEvent) =>
      pi({ type: "message_update", message: next, assistantMessageEvent }),
    );
  }

  private retryStart(
    attempt: number,
    retry: { at: number; error: string },
    now: number,
  ): AgentSessionEvent {
    return pi({
      type: "auto_retry_start",
      attempt,
      maxAttempts: this.retryPolicy().maxRetries ?? 3,
      delayMs: Math.max(0, retry.at - now),
      errorMessage: retry.error,
    });
  }

  private toolStart(slot: Slot, entries: readonly EntryRecord[]): AgentSessionEvent {
    // A nested slot carries what the call runs with; a model-issued call's are in its answer.
    const args = isNested(slot) ? slot.arguments : (callArguments(entries, slot.callId) ?? {});
    this.toolArgs.set(slot.callId, args);
    return pi({
      type: "tool_execution_start",
      toolCallId: slot.callId,
      toolName: slot.name,
      args,
      ...parentOf(slot),
    });
  }

  private toolUpdate(slot: Slot): AgentSessionEvent[] {
    const output = slot.output ?? "";
    if (!output && slot.details === undefined) return [];
    return [
      pi({
        type: "tool_execution_update",
        toolCallId: slot.callId,
        toolName: slot.name,
        args: this.toolArgs.get(slot.callId) ?? {},
        partialResult: {
          content: output ? [{ type: "text", text: output }] : [],
          ...(slot.details !== undefined && slot.details !== null ? { details: slot.details } : {}),
        },
        ...parentOf(slot),
      }),
    ];
  }

  /**
   * A call's end, after its start when none was told: a call that went from pending to done
   * inside one value (a fast call, or an unoffered one, which never runs). Change stats and git
   * status follow the start.
   */
  private endTool(
    slot: Slot,
    entries: readonly EntryRecord[],
    entry?: EntryRecord,
    nested?: NestedToolExecutionResult,
  ): AgentSessionEvent[] {
    const start = this.toolArgs.has(slot.callId) ? [] : [this.toolStart(slot, entries)];
    return [...start, this.toolEnd(slot, entry, nested)];
  }

  private toolEnd(
    slot: Slot,
    entry?: EntryRecord,
    nested?: NestedToolExecutionResult,
  ): AgentSessionEvent {
    const args = this.toolArgs.get(slot.callId) ?? {};
    this.toolArgs.delete(slot.callId);
    if (!isNested(slot))
      showStreamOnRow(this.harness, this.conversation.id, slot.callId, undefined);
    const base = { type: "tool_execution_end", toolCallId: slot.callId, toolName: slot.name, args };
    const message = entry?.model?.[0];
    if (message?.role === "toolResult") {
      // The stored message ends with the diagnostics block pi-durable adds for the model.
      const shown = clientToolResult(message, entry?.data);
      return pi({
        ...base,
        result: { content: shown.content, details: message.details },
        isError: message.isError === true,
        ...parentOf(slot),
      });
    }
    // A nested call writes no transcript entry; its result is what the script got.
    if (nested)
      return pi({
        ...base,
        result: {
          content: [{ type: "text", text: nestedResultText(nested) }],
          details: nested.details ?? {},
        },
        isError: nested.isError,
        ...parentOf(slot),
      });
    const summary = isNested(slot) ? slot.summary : undefined;
    return pi({
      ...base,
      result: { content: [{ type: "text", text: summary?.error ?? "" }], details: {} },
      isError: summary?.isError ?? true,
      ...parentOf(slot),
    });
  }

  /**
   * Nested calls that end in this value, children before the calls that made them (the list
   * holds parents first). Their result is in the caller's `NestedCallDoc`, which retires with the
   * caller, so a publication's copy is used first.
   */
  private async nestedEnds(
    was: LiveState,
    now: LiveState,
    entries: readonly EntryRecord[],
  ): Promise<AgentSessionEvent[]> {
    const current = new Map((now.nestedTools ?? []).map((slot) => [slot.taskId, slot]));
    const previous = new Map((was.nestedTools ?? []).map((slot) => [slot.taskId, slot]));
    const ending: NestedToolSlot[] = [];
    for (const old of [...previous.values()].reverse()) {
      if (old.status === "done") continue;
      const slot = current.get(old.taskId);
      if (slot === undefined || slot.status === "done") ending.push(slot ?? old);
    }
    for (const slot of [...current.values()].reverse())
      if (slot.status === "done" && !previous.has(slot.taskId)) ending.push(slot);
    const events: AgentSessionEvent[] = [];
    for (const slot of ending) {
      let result = this.nestedResults.get(slot.taskId);
      if (result === undefined) {
        const key = slot.callId.slice(slot.parentCallId.length + 1);
        const state = await this.harness.snapshot(NestedCallDoc, slot.parentTaskId, key, context);
        result = (state?.result as NestedToolExecutionResult | undefined) ?? undefined;
      }
      this.nestedResults.delete(slot.taskId);
      events.push(...this.endTool(slot, entries, undefined, result));
    }
    return events;
  }

  /**
   * Inputs that left `pi.inbox` placed, read from their records, so each starts its queue item.
   * An input that left it unanswered was withdrawn or aborted: a quiet end.
   */
  private async placedInputs(
    prev: ConversationView,
    next: ConversationView,
  ): Promise<PlacedInput[]> {
    const queued = new Set(inboxOf(next).map((item) => item.id));
    const placed: PlacedInput[] = [];
    for (const item of inboxOf(prev)) {
      if (item.mode === "write" || queued.has(item.id)) continue;
      const record = await (await this.harness.submission(item.id, context))?.status(context);
      if (record?.type === "input" && (record.status === "placed" || record.status === "done"))
        placed.push(record);
    }
    return placed;
  }

  /**
   * Why `ended` gave no answer: `pi.live.runFailure`. The next run's start removes it, so when
   * one starts within this value, its inputs' records say instead.
   */
  private async failureOf(
    ended: NonNullable<LiveState["run"]>,
    now: LiveState,
    runStarted: boolean,
  ): Promise<RunFailure | undefined> {
    const failure = now.runFailure;
    if (failure && failure.inputs[0] === ended.inputs[0]) return failure;
    if (!runStarted) return undefined;
    for (const id of ended.inputs) {
      const record = await (await this.harness.submission(id, context))?.status(context);
      if (record?.type === "input" && record.status === "unanswered")
        return {
          taskId: ended.taskId,
          inputs: [...ended.inputs],
          reason: record.reason as RunFailure["reason"],
          ...(typeof record.detail === "string" ? { detail: record.detail } : {}),
        };
    }
    return undefined;
  }

  /**
   * Compactions whose status left `pi.live`, and held successes whose summary this value
   * placed. A success waits for its summary entry, which a manual compaction places later
   * through a write submission; its end goes right where the summary lands.
   */
  private async compactionEnds(
    was: LiveState,
    now: LiveState,
    appended: readonly EntryRecord[],
    inboxChanged: boolean,
  ): Promise<{
    placed: Map<number, AgentSessionEvent[]>;
    unplaced: AgentSessionEvent[];
    ended: BackendCompactionEnd[];
  }> {
    const placed = new Map<number, AgentSessionEvent[]>();
    const unplaced: AgentSessionEvent[] = [];
    const ended: BackendCompactionEnd[] = [];
    const end = (
      active: Compacting,
      fields: { aborted?: boolean; errorMessage?: string; willRetry?: boolean; result?: object },
    ): AgentSessionEvent => {
      const { reason } = active;
      const aborted = fields.aborted ?? false;
      ended.push({
        reason,
        aborted,
        ...(fields.errorMessage ? { errorMessage: fields.errorMessage } : {}),
      });
      return pi({ type: "compaction_end", reason, aborted, willRetry: false, ...fields });
    };
    for (const status of was.compactions ?? []) {
      const taskId = status.taskId;
      if ((now.compactions ?? []).some((other) => other.taskId === taskId)) continue;
      const active = this.compacting.get(taskId);
      if (!active) continue;
      const failure = now.compactionFailure;
      if (failure?.taskId === taskId) {
        unplaced.push(end(active, { errorMessage: failure.error }));
        this.compacting.delete(taskId);
        continue;
      }
      const task = await this.harness.getTask(taskId as TaskId<CompactionResult>, context);
      const outcome = task && "outcome" in task.state ? task.state.outcome : undefined;
      if (outcome?.status === "completed") {
        active.result = outcome.result;
        if (outcome.result.entryId !== undefined || outcome.result.submissionId !== undefined)
          continue;
      }
      unplaced.push(
        end(active, {
          aborted: outcome?.status === "aborted",
          errorMessage:
            outcome?.status === "failed" || outcome?.status === "faulted"
              ? outcome.error.message
              : outcome?.status === "orphaned"
                ? outcome.reason
                : undefined,
        }),
      );
      this.compacting.delete(taskId);
    }
    if (!appended.length && !inboxChanged) return { placed, unplaced, ended };
    for (const [taskId, active] of this.compacting) {
      if (!active.result) continue;
      let entryId: EntryId | undefined = active.result.entryId;
      if (active.result.submissionId !== undefined) {
        const record = await (
          await this.harness.submission(active.result.submissionId, context)
        )?.status(context);
        if (record?.status === "unanswered") {
          unplaced.push(end(active, { aborted: true }));
          this.compacting.delete(taskId);
          continue;
        }
        entryId = record?.entry;
      }
      const entry = appended.find((candidate) => candidate.id === entryId);
      if (!entry || !CompactionEntry.is(entry)) continue;
      placed.set(entry.id, [
        ...(placed.get(entry.id) ?? []),
        end(active, {
          // Only a successful generation-owned overflow compaction retries the request.
          willRetry: active.reason === "overflow",
          result: {
            summary: compactionSummary(entry),
            firstKeptEntryId: String(entry.head),
            tokensBefore: active.tokensBefore,
          },
        }),
      ]);
      this.compacting.delete(taskId);
    }
    return { placed, unplaced, ended };
  }
}

/** The tool result for `callId` among `entries`. */
function resultOf(entries: readonly EntryRecord[], callId: string): EntryRecord | undefined {
  return entries.find((entry) => {
    const message = entry.model?.[0];
    return message?.role === "toolResult" && message.toolCallId === callId;
  });
}

/** The arguments the model gave call `callId`, from the newest answer that made it. */
function callArguments(entries: readonly EntryRecord[], callId: string): JsonObject | undefined {
  for (const entry of [...entries].reverse()) {
    const message = entry.model?.[0];
    if (message?.role !== "assistant") continue;
    for (const block of message.content)
      if (block.type === "toolCall" && block.id === callId) return block.arguments as JsonObject;
  }
  return undefined;
}

/** The error text of an assistant message that ended with `stopReason: "error"`. */
function asErrorText(message: unknown): string | undefined {
  const record = message as { stopReason?: unknown; errorMessage?: unknown } | undefined;
  return record?.stopReason === "error" &&
    typeof record.errorMessage === "string" &&
    record.errorMessage
    ? record.errorMessage
    : undefined;
}

/** A host stop Oppi continues: no failure the user sees. */
export function isContinuedStop(frame: ClassicFrame): boolean {
  return frame.runFailure?.reason === "interrupted" && frame.continuation !== undefined;
}

/**
 * Tells one classic frame's run state and Pi events in order. Program status: the run's newest
 * answer decides its outcome; a compaction shows while it runs and decides an idle session's
 * outcome when it ends. What ended before a new run (`newRun`) goes first, as its events precede
 * that run's agent_start; a run folded into the value starts before its own answer. `settled`
 * goes after the ended run's events, so a stop confirms at its end first; a run Oppi continues
 * settles later, if at all. A run that ended without an answer for a reason the session did not
 * choose (no model, a fault, a turn or restart limit) ends on that error, unless an errored answer
 * or compaction said why first, so the Session holds it until a Dismiss; a host stop Oppi
 * continues is no failure the user sees. Returns false when `stopped` cut the events short.
 */
export function tellClassicFrame(
  frame: ClassicFrame,
  isCompacting: () => boolean,
  onRunState: (state: BackendRunState) => void,
  onEvent: (event: ClassicFrame["events"][number]) => void,
  stopped: () => boolean = () => false,
): boolean {
  const answer = frame.answer;
  const progress =
    answer || frame.compacting !== undefined
      ? {
          ...(answer
            ? { answer: { stopReason: answer.stopReason, errorMessage: answer.errorMessage } }
            : {}),
          compactionsEnded: frame.compactionsEnded,
          compacting: frame.compacting ?? isCompacting(),
        }
      : undefined;
  const failure = frame.runFailure;
  const failedWith =
    failure && !isContinuedStop(frame) && !frame.fallbackSwitch && failure.reason !== "reset"
      ? runFailureText(failure)
      : undefined;
  // A frame that also starts the next run ends the old one first, so its result and failure
  // stay the old run's and the new run decides its own outcome.
  const tellEnded = (): void => {
    if (progress) onRunState(progress);
    if (failedWith !== undefined)
      onRunState({ failure: failedWith, compactionsEnded: [], compacting: isCompacting() });
  };
  if (frame.newRun) tellEnded();
  if (frame.runStarted) onRunState("started");
  for (const pi of frame.events) {
    if (stopped()) return false;
    onEvent(pi);
  }
  if (!frame.newRun) tellEnded();
  if (frame.settled) onRunState("settled");
  return true;
}

/**
 * The error texts the current run already showed live, so each failure shows once: an errored
 * answer is its own error row, and a failed blocking compaction fails its run with pi-durable's
 * `Compaction failed: <error>`, which its compaction row shows. A new run starts with nothing
 * shown; a run's settlement commits with its end, so its errors are in that frame or earlier.
 */
export class ShownRunErrors {
  private readonly shown = new Set<string>();

  /** Before a frame is told: a frame that starts a run and ends none starts with nothing shown. */
  begin(frame: ClassicFrame): void {
    if (frame.runStarted && !frame.runEnded) this.shown.clear();
  }

  /** An event told: what it shows already. */
  told(event: ClassicFrame["events"][number]): void {
    const ended = event.type === "message_end" ? asErrorText(event.message) : undefined;
    if (ended) this.shown.add(ended);
    if (event.type === "compaction_end" && event.errorMessage)
      this.shown.add(`Compaction failed: ${event.errorMessage}`);
  }

  /** True, and recorded as shown, when `error` is a text this run has not shown. */
  claim(error: string | undefined): error is string {
    if (!error || this.shown.has(error)) return false;
    this.shown.add(error);
    return true;
  }

  /** After a frame's settlement: a frame that ended a run ends its errors. */
  end(frame: ClassicFrame): void {
    if (frame.runEnded) this.shown.clear();
  }
}
