import { createHash } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import {
  ConversationBusy,
  InboxDoc,
  LiveDoc,
  defineDocFamily,
  type Conversation,
  type ConversationId,
  type EntryId,
  type Harness,
  type InboxState,
  type InputEntry,
  type RunFailure,
  type SettledSubmissionRecord,
  type Submission,
  type UserInput,
} from "@earendil-works/pi-durable";
import { resolveDurableInputCards } from "./durable-input-cards.js";
import { continuesAfter } from "./durable-failure-cards.js";
import { settleRunFailure } from "./durable-model-switch.js";
import { DURABLE_CONTINUE_REQUEST_ID_PREFIX } from "./durable-request-ids.js";
import type { SessionHost } from "./durable-harness.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { canonicalJson } from "./turn-cache.js";
import type { ChatAttachmentRef, MessageQueueItem, PromptContextItem } from "./types.js";

const log = createLogger({ base: { component: "durable-agent-controller" } });

/** SHA-256 of an input's content as key-sorted JSON: an identical replay, images included, matches. */
function contentHash(content: unknown): string {
  return createHash("sha256").update(canonicalJson(content)).digest("hex");
}

// Submission records omit content after queued input withdrawal. Keep a fingerprint of it
// durable, so a later replay cannot silently change that input. The content itself lives in
// the inbox item while queued and the `pi.user` entry once placed; nothing reads a withdrawn
// input's content, so only its hash stays here (`hash` is empty when none was recorded).
const RequestContent = defineDocFamily<{ hash: string; display?: string }, null>({
  kind: "oppi.request-content",
  version: 2,
  family: true,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ hash: "" }),
  // Version 1 kept the content JSON itself. Reads hash it; members are written once, so one
  // a version 1 wrote keeps its stored bytes.
  migrate: (value) => {
    const { content, display } = value as { content: string; display?: string };
    return {
      hash: content ? contentHash(JSON.parse(content)) : "",
      ...(display !== undefined ? { display } : {}),
    };
  },
  // One member per request, written once.
  checkpointWhen: () => false,
});

/** What the queue shows for an input instead of its model content. */
export interface RequestDisplay {
  message: string;
  attachments: ChatAttachmentRef[];
  /** Places from panes the input carries, as sent: the queue shows them as chips, and Stop
   *  stages them again when it brings the input back to the composer. */
  context?: PromptContextItem[];
  createdAt: number;
  kind?: string;
}

/** The display a prompt stored for `requestId`, if it gave one. */
export async function readRequestDisplay(
  harness: Harness,
  conversationId: ConversationId,
  requestId: string,
): Promise<RequestDisplay | undefined> {
  const metadata = await harness.snapshot(
    RequestContent,
    conversationId,
    requestId,
    BACKGROUND_CONTEXT,
  );
  return metadata?.display ? (JSON.parse(metadata.display) as RequestDisplay) : undefined;
}

/** A queued user input: an inbox item other than a write. */
export type QueuedInput = Exclude<InboxState["items"][number], { mode: "write" }>;

/**
 * How the queue shows a queued input: the display its prompt stored (an expanded Skill,
 * attachments), else the text of its content. `get_queue` and the conversation stream's
 * `pi.inbox` view both read it here.
 */
export async function readQueuedInput(
  harness: Harness,
  conversationId: ConversationId,
  item: QueuedInput,
): Promise<MessageQueueItem> {
  const receipt = await harness.submission(item.id, BACKGROUND_CONTEXT);
  const record = await receipt?.status(BACKGROUND_CONTEXT);
  const display = record?.requestId
    ? await readRequestDisplay(harness, conversationId, record.requestId)
    : undefined;
  const text =
    typeof item.content === "string"
      ? item.content
      : item.content.map((block) => (block.type === "text" ? block.text : "")).join("");
  return {
    id: String(item.id),
    message: display?.message ?? text,
    ...(display?.attachments?.length ? { attachments: display.attachments } : {}),
    ...(display?.context?.length ? { context: display.context } : {}),
    createdAt: display?.createdAt ?? 0,
  };
}

export interface PromptOptions {
  /** Durable identity of this input: the same id with the same content is the same input. */
  requestId: string;
  /** Omitted: a busy conversation rejects the input. */
  whenBusy?: "steer" | "followUp";
  /** Place the input as this entry instead of `pi.user` (an agent message). */
  entry?: InputEntry;
  /** Queue display when it differs from the content (an expanded Skill, attachments). */
  display?: { message: string; attachments: ChatAttachmentRef[]; context?: PromptContextItem[] };
  /** Once aborted, admission is refused. An admitted input's failure card does not depend on it. */
  signal?: AbortSignal;
  /** Runs inside admission, after a new (not duplicate) input is submitted. */
  onAccepted?: () => void;
}

export interface PromptResult {
  submission: Submission;
  duplicate: boolean;
  /** The settled record; an unanswered input's failure card is written before this resolves. */
  settled: Promise<SettledSubmissionRecord>;
}

export interface QueuedInputs {
  steering: MessageQueueItem[];
  followUp: MessageQueueItem[];
}

/**
 * Input and run control of one conversation. `SessionHost.controller` keeps one per open
 * conversation, so every caller (the session socket's `DurableBackend` facade) shares one
 * admission chain and one request-id dedupe.
 */
export class DurableAgentController {
  private admissions: Promise<void> = Promise.resolve();
  private closed = false;

  constructor(
    private readonly harness: Harness,
    private readonly conversation: Conversation,
    private readonly host: SessionHost,
  ) {}

  /** The host dropped this controller; settlements after this leave cards to attach reconcile. */
  close(): void {
    this.closed = true;
  }

  async prompt(content: UserInput, options: PromptOptions): Promise<PromptResult> {
    this.host.assertSchedulingReady();
    const { requestId } = options;
    // Shared lifecycle permits allow concurrent prompts. Serialize only durable
    // admission so two copies of one request cannot both append a local user row.
    const admission = this.admissions.then(async () => {
      options.signal?.throwIfAborted();
      this.host.assertSchedulingReady();
      const { existing, joinsKept } = await this.conversation.commit(async (tx) => {
        const record = await tx.submissionByRequest(this.conversation.id, requestId);
        const inbox = (await tx.doc(InboxDoc, this.conversation.id)).items;
        // A Stop keeps a background job's result queued (`onAbort: "keep"`). An idle conversation
        // queues new input behind it and places one follow-up per boundary, so the result would
        // take a turn of its own before this input. Admitted as a steer, the input joins the
        // result's boundary (one steer and one follow-up), and one run answers both, the result
        // first. Should a run start before the admission below, the steer joins that run, which
        // places the result: still one turn.
        const joinsKept =
          (await tx.doc(LiveDoc, this.conversation.id)).run === undefined &&
          inbox.some((item) => item.mode === "followUp" && item.onAbort === "keep");
        const queued =
          record && record.entry === undefined
            ? inbox.find((item) => item.id === record.id)
            : undefined;
        const stored =
          record?.entry !== undefined
            ? (await tx.entry(record.entry))?.model?.find((item) => item.role === "user")?.content
            : queued && queued.mode !== "write"
              ? queued.content
              : undefined;
        const fingerprint = await tx.doc(RequestContent, this.conversation.id, requestId, null);
        if (!record) {
          fingerprint.hash = contentHash(content);
          if (options.display)
            fingerprint.display = JSON.stringify({
              ...options.display,
              createdAt: Date.now(),
              kind: options.whenBusy,
            } satisfies RequestDisplay);
          return { existing: undefined, joinsKept };
        }
        if (
          stored !== undefined
            ? !isDeepStrictEqual(content, stored)
            : fingerprint.hash !== contentHash(content)
        )
          throw new Error(
            "clientTurnId conflict: the stored durable submission has different content",
          );
        return { existing: record, joinsKept };
      }, BACKGROUND_CONTEXT);
      const submission = await this.conversation.submit(
        {
          type: "input",
          content,
          requestId,
          whenBusy: joinsKept ? "steer" : (options.whenBusy ?? "reject"),
          ...(options.entry ? { entry: options.entry } : {}),
        },
        BACKGROUND_CONTEXT,
      );
      if (!existing) options.onAccepted?.();
      return { submission, duplicate: existing !== undefined };
    });
    this.admissions = admission.then(
      () => undefined,
      () => undefined,
    );
    const { submission, duplicate } = await admission;
    // Admission, not the whole generation, is the prompt. Abort must not wait
    // behind a stream, and a duplicate can find its settled submission.
    // An input its run left unanswered gets that run's card, also with no session attached.
    const settled = submission.wait(BACKGROUND_CONTEXT).then(async (record) => {
      if (this.closed || record.status !== "unanswered" || record.type !== "input") return record;
      try {
        const failure = (
          await this.harness.snapshot(LiveDoc, this.conversation.id, BACKGROUND_CONTEXT)
        )?.runFailure;
        if (failure?.inputs.includes(record.id)) await this.settleRunFailure(failure);
      } catch (error) {
        log.warn("durable_failure.run_card_failed", {
          submissionId: record.id,
          error: safeErrorMessage(error),
        });
      }
      return record;
    });
    // Callers that do not watch the settlement must not leave a rejection unhandled.
    settled.catch(() => undefined);
    return { submission, duplicate, settled };
  }

  steer(content: UserInput, options: Omit<PromptOptions, "whenBusy">): Promise<PromptResult> {
    return this.prompt(content, { ...options, whenBusy: "steer" });
  }

  followUp(content: UserInput, options: Omit<PromptOptions, "whenBusy">): Promise<PromptResult> {
    return this.prompt(content, { ...options, whenBusy: "followUp" });
  }

  /**
   * Queued user inputs, without generated input cards. `stamp` sees the raw inbox inside the
   * commit that read it; its result comes back as `version`.
   */
  async queue(
    stamp: (inbox: InboxState["items"]) => number,
  ): Promise<QueuedInputs & { version: number }> {
    await this.admissions;
    const { internal, items, version } = await this.conversation.commit(async (tx) => {
      // Cards and inbox membership must share a mutation line: a generated
      // report admitted after the card read must not flash as user input.
      const { submissions: internal } = await resolveDurableInputCards(tx, this.conversation.id);
      const inbox = await tx.doc(InboxDoc, this.conversation.id);
      const items = JSON.parse(JSON.stringify(inbox.items)) as InboxState["items"];
      // Stamp while this snapshot is the newest inbox: a placement that commits during the
      // display reads below gets a later version, so clients drop this snapshot, not its update.
      return { internal, items, version: stamp(items) };
    }, BACKGROUND_CONTEXT);
    const queue: QueuedInputs & { version: number } = { version, steering: [], followUp: [] };
    for (const item of items) {
      if (item.mode === "write" || internal.has(item.id)) continue;
      queue[item.mode === "steer" ? "steering" : "followUp"].push(await this.queueItem(item));
    }
    return queue;
  }

  /** Withdraw one queued user input, or all of them; returns what was withdrawn. */
  async cancelQueued(itemId?: string): Promise<QueuedInputs> {
    const withdrawn: QueuedInputs = { steering: [], followUp: [] };
    // Snapshot identities only. Each commit checks current inbox membership and
    // current internal-card receipts; placement in between is a successful no-op.
    const inbox = await this.harness.snapshot(InboxDoc, this.conversation.id, BACKGROUND_CONTEXT);
    const ids = (inbox?.items ?? [])
      .filter(
        (item) => item.mode !== "write" && (itemId === undefined || String(item.id) === itemId),
      )
      .map((item) => item.id);
    for (const id of ids) {
      const item = await this.conversation.commit(async (tx) => {
        const inbox = await tx.doc(InboxDoc, this.conversation.id);
        const { submissions } = await resolveDurableInputCards(tx, this.conversation.id);
        const index = inbox.items.findIndex(
          (item) => item.id === id && item.mode !== "write" && !submissions.has(item.id),
        );
        const item = inbox.items[index];
        if (!item || item.mode === "write") return undefined;
        // Mirrors pi-durable inbox.js withdrawQueuedInputs/removeInboxItem.
        // Membership on this mutation line means queued in this conversation;
        // placement and settlement remove it atomically. Never re-admit inputs.
        const snapshot = JSON.parse(JSON.stringify(item)) as typeof item;
        tx.settleSubmission(item.id, { status: "unanswered", reason: "aborted" });
        inbox.items.splice(index, 1);
        return snapshot;
      }, BACKGROUND_CONTEXT);
      if (item)
        withdrawn[item.mode === "steer" ? "steering" : "followUp"].push(await this.queueItem(item));
    }
    return withdrawn;
  }

  private queueItem(item: QueuedInput): Promise<MessageQueueItem> {
    return readQueuedInput(this.harness, this.conversation.id, item);
  }

  /**
   * Continue after a run that ended without an answer, when `continuesAfter` says so:
   * - A failed run (`model_error`, `no_model`) with inputs queued behind it starts them, as
   *   classic goes on with its queued messages after a failed run. Call it once the run's
   *   failure card is written. pi-durable's `afterFailedRun: "continue"` would place them in
   *   the commit that fails the run, ahead of that card, which Oppi can only write in a later
   *   commit, so the Harness keeps its default (`keep`).
   * - A run a host stop cut off mid-request with no retry left (`interrupted`) picks up where it
   *   was, as pi-durable 1.4.0 resent such a request on open.
   * A continue places the queued inputs, which join a run on the context as it is. It must come
   * before any table write of its commit and places those inputs in it, so it cannot share the
   * card's commit. The request id makes a repeat a no-op. Resolves `running` when a run follows
   * (this one, or one a prompt started meanwhile, which a continue never joins) and `idle`
   * otherwise.
   */
  async continueAfterFailedRun(failed: RunFailure): Promise<"running" | "idle"> {
    const id = this.conversation.id;
    const inbox = await this.harness.snapshot(InboxDoc, id, BACKGROUND_CONTEXT);
    if (await continuesAfter(this.harness, failed, inbox?.items ?? []))
      try {
        await this.conversation.submit(
          { type: "continue", requestId: `${DURABLE_CONTINUE_REQUEST_ID_PREFIX}${failed.taskId}` },
          BACKGROUND_CONTEXT,
        );
      } catch (error) {
        if (!(error instanceof ConversationBusy)) throw error;
      }
    return (await this.harness.snapshot(LiveDoc, id, BACKGROUND_CONTEXT))?.run !== undefined
      ? "running"
      : "idle";
  }

  /**
   * After a run that ended without an answer, whoever saw it end: an automatic switch to the
   * session's next fallback model, or the run's failure card (`settleRunFailure`).
   */
  settleRunFailure(failure: RunFailure): Promise<"continued" | "failed"> {
    return settleRunFailure(
      this.harness,
      this.conversation,
      failure,
      this.host.modelFallbacks.get(this.conversation.id),
    );
  }

  abort(): Promise<void> {
    return this.host.abortConversation(this.conversation.id);
  }

  /** Compact now; resolves with the summary once the compaction entry is placed. */
  async compact(instructions?: string): Promise<{ summary: string; firstKeptEntryId: string }> {
    this.host.assertSchedulingReady();
    const id = await this.conversation.compact(instructions, BACKGROUND_CONTEXT);
    const task = await this.harness.waitForTask(id, BACKGROUND_CONTEXT);
    const outcome = task.state.outcome;
    if (outcome.status !== "completed" || outcome.result.submissionId === undefined)
      throw new Error("Server durable compaction did not produce a summary");
    const submission = await this.harness.submission(
      outcome.result.submissionId,
      BACKGROUND_CONTEXT,
    );
    const placed = await submission?.wait(BACKGROUND_CONTEXT);
    if (placed?.status !== "done" || placed.entry === undefined)
      throw new Error("Server durable compaction was not placed");
    const entry = await this.conversation.commit(
      (tx) => tx.entry(placed.entry),
      BACKGROUND_CONTEXT,
    );
    const message = entry?.model?.[0];
    if (!message || message.role !== "user")
      throw new Error("Server durable compaction summary is unavailable");
    const summary =
      typeof message.content === "string"
        ? message.content
        : message.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("");
    return { summary, firstKeptEntryId: String(entry?.head) };
  }

  /** A new ownerless conversation branched at `entryId`; see `SessionHost.forkConversation`. */
  fork(entryId: EntryId): Promise<ConversationId | undefined> {
    return this.host.forkConversation(this.conversation.id, entryId);
  }
}
