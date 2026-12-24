import type {
  BranchSummaryEntry,
  CompactionResult,
  SessionStats,
} from "@earendil-works/pi-coding-agent";

import type { CacheMissModelPriceSource } from "./cache-miss.js";
import type { NoticeSettings } from "./notices.js";
import type { CanonicalSessionTree } from "./canonical-message.js";
import type { ExtensionUIResponsePayload } from "./extension-ui-contract.js";
import type { PiMessage, PiStateSnapshot } from "./pi-events.js";
import type { QueuedModelTurnBatch, SdkBackendDisposeResult } from "./sdk-backend.js";
import type { SessionRuntimeTransactionPermit } from "./session-runtime-transaction.js";
import type { SessionTreeManager } from "./session-tree.js";
import type { ThinkingLevel } from "./shared/thinking-levels.js";
import type { LiveEntryRendererSet } from "./trace.js";
import type { AiSharing, AiSharingRecipient } from "./shared/types/protocol.js";
import type { ChatAttachmentRef, MessageQueueState, PromptContextItem } from "./types.js";
import type { AgentMessageData } from "./shared/agent-message.js";

type BackendToolDefinition = { label?: string; namespace?: { name: string } };

/** How a compaction ended, as program status reads it. */
export type BackendCompactionEnd = { reason: string; aborted: boolean; errorMessage?: string };

/**
 * A run's change as session and program status read it: `started` when one runs, `settled` once
 * no run follows (a run Oppi continues settles only if the continue starts none). Between them,
 * a progress report: the newest answer shown (the latest decides the run's outcome, so a retried
 * error is replaced by its retry), compactions that ended, and whether one still runs. `failure`
 * is why a run ended without an answer: its outcome is that error, unless an errored answer or
 * compaction already said why.
 */
export type BackendRunState =
  | "started"
  | "settled"
  | {
      answer?: { stopReason?: string; errorMessage?: string };
      failure?: string;
      compactionsEnded: readonly BackendCompactionEnd[];
      compacting: boolean;
    };

/** Managed-session capabilities. No live Pi AgentSession escapes this seam. */
/** `run_card_action`'s answer: the model as `setModel` names it, and what the switch did. */
export type CardActionResult = {
  success: true;
  provider: string;
  id: string;
  name: string;
  thinkingLevel?: string;
  switched: boolean;
  continued: boolean;
};

/** The slash commands a session lists in the composer (`get_commands`). */
export type SessionCommandList = {
  commands: Array<{
    name: string;
    description?: string;
    source: "builtin" | "extension" | "prompt" | "skill";
    location?: "user" | "project" | "path";
    path?: string;
  }>;
};

export interface AgentBackend {
  readonly isDisposed: boolean;
  readonly isStreaming: boolean;
  readonly isCompacting: boolean;
  readonly isRuntimeLifecycleTransactionExclusive: boolean;
  readonly isQueueReconciliationRequired: boolean;
  /** Native abort atomically withdraws its inbox; no host queue replacement. */
  readonly abortClearsQueuedModelTurns?: boolean;
  /** Idle edits stay queued. The next real admission places them; do not start a prompt here. */
  readonly retainsIdleQueueUntilAdmission?: boolean;
  /**
   * Session and program status follow the backend's run state (`DurableBackend`'s
   * `onRunState`), not its `agent_*`, `message_end` and `compaction_*` events, which other
   * consumers still read.
   */
  readonly reportsRunState?: boolean;
  /** Abort owns UI cancellation; don't answer the waiting tool just before stopping it. */
  readonly cancelsExtensionUIOnAbort?: boolean;
  /** History lives in a store, not a Pi session file, so share has no file to require. */
  readonly persistsWithoutSessionFile?: boolean;
  /** Pi's own notice switches, read at each use; Oppi keeps no copy. */
  readonly notices: NoticeSettings;
  readonly cacheMissModelPriceSource: CacheMissModelPriceSource;
  /** Saved history in `replayCacheMissHistory` form: answers, with compaction and branch summaries as resets. */
  cacheMissHistory(): Promise<readonly unknown[]>;
  /**
   * The tail of `cacheMissHistory` that leaves a fresh tracker where a replay of all of it
   * would. A store-backed history reads only that tail; a session file is already in memory.
   */
  cacheMissSeed(): Promise<readonly unknown[]>;

  /**
   * Whether work this session started will wake it later: a running background job, or a
   * supervised child that reports back. The idle timeout waits while this is true, because
   * stopping the session drops that wake.
   */
  hasPendingWake(): Promise<boolean>;
  /**
   * Whether the session has a live run or queued input, read where the backend keeps it (a
   * durable store commits input before its events reach the session's projected status).
   */
  hasPendingWork(): Promise<boolean>;
  /**
   * Whether part of that pending wake dies with this server process, so a restart must
   * prompt the session to continue instead of leaving it idle.
   */
  readonly holdsWorkLostOnRestart: boolean;
  /**
   * Whether an extension holds a notice about work an earlier process lost, such as a
   * background job a restart or crash killed, queued for the session's next turn. A restart
   * resume prompts such a session so that turn runs instead of the session going cold.
   */
  readonly reportsLostWork: boolean;

  /**
   * Whether `prompt` takes `context` and places it as a model-only block the transcript hides.
   * Without it, the input coordinator puts the rendered block into the message text.
   */
  readonly placesPromptContext?: boolean;

  /**
   * Records the items of a message the coordinator sent with the rendered block in its text,
   * in the session's own record. The live echo and every replay read it back to show the typed
   * text and its places instead of the block. A backend without it sends plain text.
   */
  recordPromptContext?(
    placed: { text: string; textOffset: number },
    items: readonly PromptContextItem[],
  ): void;

  /**
   * Append a note from the server to the session's context without starting a turn: the model
   * reads it with its next request. Durable conversations take it through their store instead
   * (`DurableSessionAccess.appendContextNote`), also while the session is stopped.
   */
  appendContextNote?(text: string): Promise<void>;

  prompt(
    message: string,
    options?: {
      images?: Array<{ type: "image"; data: string; mimeType: string }>;
      context?: PromptContextItem[];
      /**
       * Another session sent this message, and the server knows that session. Durable stores it
       * as that session's message (`oppi.agent-message`), the header hidden behind its
       * `textOffset`; classic, fixes-only, keeps a plain user message.
       */
      agentMessage?: AgentMessageData;
      streamingBehavior?: "steer" | "followUp";
      clientTurnId?: string;
      /** What the sender's device allowed, kept for the side models that read this message. */
      sharing?: AiSharing;
      queueDisplay?: { message: string; attachments?: ChatAttachmentRef[] };
      onPreflightAccepted?: () => void;
    },
    permit?: SessionRuntimeTransactionPermit,
  ): Promise<void | { duplicate: true }>;
  /**
   * Who gets what is sent to `model`, or without one to the session's model now, on this
   * session's own runtime (`modelRecipient`). Undefined when the model does not resolve.
   */
  modelRecipient(model?: string): Promise<AiSharingRecipient | undefined>;
  abort(permit?: SessionRuntimeTransactionPermit): Promise<void>;
  abortBash(): void;
  dispose(permit?: SessionRuntimeTransactionPermit): Promise<SdkBackendDisposeResult>;
  captureEmergencyDisposalForStop(): (
    timeoutMs: number,
  ) => SdkBackendDisposeResult | Promise<SdkBackendDisposeResult>;
  /** Detach projection without cancelling recorded restart work, when supported. */
  detachForRestart?(): Promise<void>;
  withModelTurnAdmission<T>(
    commandType: string,
    operation: (permit: SessionRuntimeTransactionPermit) => Promise<T>,
  ): Promise<T>;
  withRuntimeLifecycleTransaction<T>(
    operationName: string,
    operation: (permit: SessionRuntimeTransactionPermit) => Promise<T>,
    options?: { allowDisposed?: boolean },
  ): Promise<T>;
  replaceQueuedModelTurns(
    batch: QueuedModelTurnBatch,
    rollback?: QueuedModelTurnBatch,
    permit?: SessionRuntimeTransactionPermit,
  ): Promise<void>;
  clearQueuedModelTurns(permit: SessionRuntimeTransactionPermit): void;
  nativeMessageQueue?(): Promise<MessageQueueState>;
  withdrawNativeQueue?(
    itemId: string | undefined,
    permit: SessionRuntimeTransactionPermit,
  ): Promise<MessageQueueState>;
  queuedMessages(): { steering: readonly string[]; followUp: readonly string[] };
  respondToExtensionUIRequest(response: ExtensionUIResponsePayload): boolean | Promise<boolean>;
  reloadResources(reloadRuntimeConfig?: () => void): Promise<{ success: true }>;
  /**
   * With `sharing`, takes the exact model only, and throws `AiSharingRequiredError` before it
   * changes anything when that does not cover it.
   */
  setModel(
    modelId: string,
    options?: { persist?: boolean; sharing?: AiSharing },
  ): Promise<{
    success: boolean;
    provider?: string;
    id?: string;
    name?: string;
    thinkingLevel?: string;
    error?: string;
  }>;
  /**
   * Run a card's action (`run_card_action`): a failure card's Switch model, whose result names the
   * model as `setModel`'s does. Only durable sessions write cards with actions.
   */
  runCardAction?(
    entryId: number,
    actionId: string,
    model: string | undefined,
  ): Promise<CardActionResult>;
  setThinkingLevel(level: ThinkingLevel, options?: { persist?: boolean }): void | Promise<void>;
  setSessionName(name: string): void;
  getStateSnapshot(): PiStateSnapshot;
  getSessionStats():
    (SessionStats & Record<string, unknown>) | Promise<SessionStats & Record<string, unknown>>;
  /** The text of one row of the stats' `promptSections`, by key. */
  promptSection(
    key: string,
  ): { key: string; text: string } | Promise<{ key: string; text: string }>;
  messages(): PiMessage[] | Promise<PiMessage[]>;
  forkMessages():
    Array<{ entryId: string; text: string }> | Promise<Array<{ entryId: string; text: string }>>;
  /** A Pi session's own tree, also its canonical entries; a durable session has `branchTree`. */
  sessionTree?(): SessionTreeManager & CanonicalSessionTree;
  /** A durable session's branches as one tree, read from its store. */
  branchTree?(): Promise<SessionTreeManager>;
  leafId(): string | null;
  toolDefinition(name: string): BackendToolDefinition | undefined;
  navigateTree(
    targetId: string,
    options?: {
      summarize?: boolean;
      customInstructions?: string;
      replaceInstructions?: boolean;
      label?: string;
    },
  ): Promise<{
    editorText?: string;
    cancelled: boolean;
    aborted?: boolean;
    summaryEntry?: BranchSummaryEntry;
  }>;
  commands(): Promise<SessionCommandList>;
  exportToHtml(outputPath: string): Promise<string>;
  compact(customInstructions?: string): Promise<CompactionResult>;
  getEntryRenderers(): LiveEntryRendererSet | undefined;
  appendAssistantMessage(content: string, fallbackModel?: string): void;
}
