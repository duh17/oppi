import type { AgentSessionEvent, SessionEntry } from "@earendil-works/pi-coding-agent";

import {
  asCacheMissAssistantMessage,
  observeCacheMiss,
  resetCacheMissTracker,
  shouldShowAnswerNotice,
  type CacheMissModelPriceSource,
  type CacheMissTrackerState,
} from "./cache-miss.js";
import { formatCacheMissNotice } from "./shared/cache-miss-notice.js";
import {
  handleExtensionUIRequest as handleExtensionUIRequestState,
  settleExtensionUIRequest,
} from "./extension-ui-state.js";
import type { ExtensionAudioStreamEvent, PiMessage, SessionBackendEvent } from "./pi-events.js";
import { createLogger } from "./logger.js";
import {
  resolvePersistedMessageEntry,
  resolvePersistedMessageEntrySlow,
  sessionTreeFromUnknown,
  type CanonicalSessionTree,
  type PendingCanonicalMessage,
} from "./canonical-message.js";
import {
  extractAssistantText,
  extractToolFullOutputPath,
  projectAssistantMessageContent,
  normalizeUserFacingError,
  translatePiEvent,
} from "./session-protocol.js";
import { hasToolMediaDetails, materializeAgentEventMedia } from "./session-agent-event-media.js";
import {
  detectReasoningDrop,
  formatCacheWarmingNotice,
  formatCompactionCostNotice,
  formatReasoningDropNotice,
  isNewReasoningDrop,
  noticesOff,
  type NoticeSettings,
  type ReasoningDropSummary,
  type SessionNotice,
} from "./notices.js";
import { agentMessageText, type AgentMessageData } from "./shared/agent-message.js";
import {
  userInputText,
  stripPromptContext,
  recordedPromptContext,
  promptContextRecords,
  type UserInputData,
} from "./shared/prompt-context.js";
import type { EventProcessorSessionState, SessionEventProcessor } from "./session-events.js";
import type { AgentBackend, BackendRunState } from "./agent-backend.js";
import type { SessionStopCoordinator } from "./session-stop.js";
import type { SessionTurnCoordinator, TurnSessionState } from "./session-turns.js";
import { materializeToolMediaDetails } from "./session-attachments.js";
import { attachedFilesBlock } from "./chat-attachments.js";
import { recordStartedQueueItem } from "./session-queue-utils.js";
import { buildSessionSummary, sessionSummaryFingerprint } from "./session-summary.js";
import { normalizeMutationToolName } from "./shared/tool-mutations.js";
import { projectVisibleCustomMessage, type SessionEntry as TraceSessionEntry } from "./trace.js";
import type { SessionMessageSubscriber } from "./session-broadcast.js";
import type { ServerMessage, SessionSummary } from "./types.js";

export interface SessionAgentEventState extends EventProcessorSessionState, TurnSessionState {
  subscribers: Set<SessionMessageSubscriber>;
  sdkBackend?: AgentBackend;
  toolFullOutputPaths: Map<string, string>;
  cacheMissTracker: CacheMissTrackerState;
  /** Pi's notice switches, read from the backend at each event; Oppi keeps no copy. */
  notices: NoticeSettings;
  /** The drop the previous answer reported, so a repeated report does not show twice. */
  lastReasoningDrop?: ReasoningDropSummary;
  /**
   * The summary last broadcast, so an unchanged one is not sent again. It lives on the running
   * session and goes with it: a map keyed by session id kept one per session ever started.
   */
  lastSummaryFingerprint?: string;
  cacheMissModelPriceSource?: CacheMissModelPriceSource;
}

const log = createLogger({ base: { component: "session_agent_events" } });

export interface SessionAgentEventCoordinatorDeps {
  getActiveSession: (key: string) => SessionAgentEventState | undefined;
  eventProcessor: SessionEventProcessor;
  stopCoordinator: Pick<SessionStopCoordinator, "finishPendingStopOnAgentEnd">;
  turnCoordinator: SessionTurnCoordinator;
  broadcast: (key: string, message: ServerMessage) => void;
  resetIdleTimer: (key: string) => void;
  handleSessionSettled?: (key: string) => void;
  markQueuedMessageStarted?: (key: string, message: PiMessage) => void;
  refreshQueuedMessages?: (key: string) => void;
  schedulePostCompactionQueueFlush?: (key: string) => void;
  resumeQueuedCompactions?: (key: string) => void;
  dataDir?: string;
  trustedAttachmentSourceRoots?: string[];
}

function customMessageRecord(message: object): {
  display?: boolean;
  content?: unknown;
} {
  return message as { display?: boolean; content?: unknown };
}

function sameCustomContent(entry: { content?: unknown }, message: object): boolean {
  return JSON.stringify(entry.content) === JSON.stringify(customMessageRecord(message).content);
}

export class SessionAgentEventCoordinator {
  // Rare lifecycle events that explain incidents from server.log alone: a few
  // hundred lines over weeks, against tens of thousands of agent_* lines.
  private static readonly INFO_LOGGED_EVENT_TYPES = new Set<AgentSessionEvent["type"]>([
    "compaction_start",
    "compaction_end",
    "auto_retry_start",
    "auto_retry_end",
  ]);

  // Debug only: turn telemetry (`server.turn`) already records each turn at info.
  private static readonly DEBUG_LOGGED_EVENT_TYPES = new Set<AgentSessionEvent["type"]>([
    "agent_start",
    "agent_end",
    "agent_settled",
    "turn_start",
    "turn_end",
    "message_end",
    "tool_execution_start",
    "tool_execution_end",
  ]);

  private static readonly SUMMARY_BROADCAST_TYPES = new Set<AgentSessionEvent["type"]>([
    "agent_start",
    "agent_end",
    "agent_settled",
    // Compaction is a program status of its own ("Compacting context", then done).
    "compaction_start",
    "compaction_end",
    "session_info_changed",
  ]);

  private static readonly CHANGE_SUMMARY_TOOL_NAMES = new Set(["edit", "write"]);

  private readonly pendingCanonicalByKey = new Map<
    string,
    PendingCanonicalMessage & { notices?: SessionNotice[] }
  >();

  constructor(private readonly deps: SessionAgentEventCoordinatorDeps) {}

  handlePiEvent(key: string, data: SessionBackendEvent): void {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      return;
    }

    this.flushPendingCanonicalMessage(key, active);

    if (data.type === "entry_appended" && data.entry.type === "custom_message") {
      this.deps.resetIdleTimer(key);
      this.broadcastVisibleCustomMessage(key, active, data.entry);
      return;
    }

    if (data.type === "message_end" && data.message.role === "custom") {
      this.deps.resetIdleTimer(key);
      this.broadcastCustomMessageEnd(key, active, data);
      return;
    }

    if (data.type === "queue_item_started") {
      // A native queue (durable) placed a queued steer or follow-up into the run. Its
      // display text is what was typed; an attachment-only input records its
      // "Attached files:" block, as admission does.
      const text = data.item.message.trim()
        ? data.item.message
        : attachedFilesBlock(
            (data.item.attachments ?? []).map((ref) => ({
              name: ref.name,
              path: ref.workspacePath,
            })),
          );
      if (text) recordStartedQueueItem(active.session, text);
      this.deps.broadcast(key, data);
      return;
    }

    if (data.type === "queue_update" && active.sdkBackend?.abortClearsQueuedModelTurns) {
      this.deps.refreshQueuedMessages?.(key);
      return;
    }

    if (data.type === "notice") {
      this.deps.broadcast(key, { type: "notice", id: data.id, message: data.message });
      return;
    }

    if (data.type === "extension_ui_request") {
      handleExtensionUIRequestState(active, data, {
        broadcast: (message) => this.deps.broadcast(key, message),
      });
      return;
    }

    if (data.type === "extension_ui_request_settled") {
      settleExtensionUIRequest(active, data.id, {
        broadcastSettled: (message) => this.deps.broadcast(key, message),
        broadcastIfMissing: true,
      });
      this.handleSessionSettled(key);
      return;
    }

    if (data.type === "extension_error") {
      log.error("session_agent_events.extension.error", {
        sessionId: active.session.id,
        extensionPath: data.extensionPath,
        error: data.error,
      });
      this.deps.resetIdleTimer(key);
      return;
    }

    if (data.type === "prompt_error") {
      const error = normalizeUserFacingError(data.error);
      log.error("session_agent_events.prompt.error", {
        sessionId: active.session.id,
        error,
        rawError: data.error,
      });
      this.deps.broadcast(key, { type: "error", error });
      this.handleSessionSettled(key);
      return;
    }

    if (data.type === "extension_audio_stream") {
      this.handleExtensionAudioStream(key, data);
      this.deps.resetIdleTimer(key);
      return;
    }

    const event = materializeAgentEventMedia({
      event: data,
      dataDir: this.deps.dataDir,
      sessionId: active.session.id,
      trustedSourceRoots: this.deps.trustedAttachmentSourceRoots,
    });

    active.cacheMissTracker ??= {};
    active.notices ??= noticesOff();
    if (active.sdkBackend) {
      // A backend the coordinator is driven with directly (a test double of one path) may carry
      // neither; keep what the state already has rather than clearing every notice.
      if (active.sdkBackend.notices) active.notices = active.sdkBackend.notices;
      if (active.sdkBackend.cacheMissModelPriceSource)
        active.cacheMissModelPriceSource = active.sdkBackend.cacheMissModelPriceSource;
    }

    // This answer's notices ride with its `message_end`, so each row lands under the answer
    // Pi's transcript shows it under. A compaction's cost and a warmed cache follow theirs.
    const answerNotices: SessionNotice[] = [];
    const eventNotices: SessionNotice[] = [];
    if (event.type === "compaction_end" && !event.aborted && event.result) {
      resetCacheMissTracker(active.cacheMissTracker);
      if (active.notices.compactionCosts) {
        const cost = formatCompactionCostNotice({
          kind: "compaction",
          tokensBefore: event.result.tokensBefore,
          usage: event.result.usage,
        });
        if (cost) eventNotices.push(cost);
      }
    } else if (event.type === "message_end") {
      const assistantMessage = asCacheMissAssistantMessage(event.message);
      if (assistantMessage) {
        const detected = observeCacheMiss(
          active.cacheMissTracker,
          assistantMessage,
          active.cacheMissModelPriceSource,
        );
        if (active.notices.cacheMisses && detected && shouldShowAnswerNotice(assistantMessage)) {
          answerNotices.push({
            id: detected.id,
            kind: "cacheMisses",
            message: formatCacheMissNotice(detected),
          });
        }
        if (shouldShowAnswerNotice(assistantMessage)) {
          const detectedDrop = detectReasoningDrop(event.message);
          if (
            active.notices.reasoningDrops &&
            detectedDrop &&
            isNewReasoningDrop(active.lastReasoningDrop, detectedDrop)
          ) {
            const dropped = formatReasoningDropNotice(event.message, assistantMessage);
            if (dropped) answerNotices.push(dropped);
          }
          // Every answer replaces it: Pi compares with the answer right before this one.
          active.lastReasoningDrop = detectedDrop
            ? { droppedType: detectedDrop.diagnostic.droppedType, count: detectedDrop.count }
            : undefined;
        }
      }
    } else if (event.type === "entry_appended") {
      const entry = event.entry as { type?: unknown; kind?: unknown };
      if (active.notices.cacheWarming && entry?.type === "usage" && entry.kind === "cache_warm") {
        const warmed = formatCacheWarmingNotice(event.entry as { id: string });
        if (warmed) eventNotices.push(warmed);
      }
    }

    if (SessionAgentEventCoordinator.INFO_LOGGED_EVENT_TYPES.has(event.type)) {
      this.logPiEvent("info", active, event);
    } else if (SessionAgentEventCoordinator.DEBUG_LOGGED_EVENT_TYPES.has(event.type)) {
      this.logPiEvent("debug", active, event);
    }

    if (event.type === "message_start" && event.message.role === "user") {
      this.deps.markQueuedMessageStarted?.(key, event.message);
    }

    // pi may not always emit user message_start for queued steer/follow-up.
    // Reconcile from SDK queue on each turn_start so queue chips cannot linger
    // when dequeues happen without a matching message_start payload.
    if (event.type === "turn_start") {
      this.deps.markQueuedMessageStarted?.(key, {});
    }

    const ctx = this.deps.eventProcessor.translationContext(active);
    ctx.getToolDefinition = (name) => active.sdkBackend?.toolDefinition(name);
    const messages = translatePiEvent(event, ctx);
    active.currentThinkingContentIndex = ctx.currentThinkingContentIndex;

    if (event.type === "tool_execution_update" || event.type === "tool_execution_end") {
      const toolCallId =
        typeof event.toolCallId === "string" && event.toolCallId.length > 0
          ? event.toolCallId
          : null;

      if (toolCallId) {
        const fullOutputPath = extractToolFullOutputPath(
          event.type === "tool_execution_end"
            ? event.result?.details
            : event.partialResult?.details,
        );
        // Pi's file is the full log for an explicit open. Publish it as soon as it is named.
        if (fullOutputPath) {
          active.toolFullOutputPaths.set(toolCallId, fullOutputPath);
        }
      }
    }

    for (const message of messages) {
      if (
        message.type === "tool_end" &&
        message.details !== undefined &&
        this.deps.dataDir &&
        hasToolMediaDetails(message.details)
      ) {
        try {
          this.deps.broadcast(key, {
            ...message,
            details: materializeToolMediaDetails({
              dataDir: this.deps.dataDir,
              sessionId: active.session.id,
              toolCallId: message.toolCallId,
              details: message.details,
              trustedSourceRoots: this.deps.trustedAttachmentSourceRoots,
            }),
          });
        } catch (error) {
          log.error("session_agent_events.tool_media_attachment_materialize.failed", {
            sessionId: active.session.id,
            toolCallId: message.toolCallId,
            tool: message.tool,
            error: error instanceof Error ? error.message : String(error),
          });
          this.deps.broadcast(key, message);
        }
      } else {
        this.deps.broadcast(key, message);
      }
    }

    this.broadcastNotices(key, eventNotices);

    if (event.type === "agent_start") {
      this.deps.turnCoordinator.markNextTurnStarted(key, active);
    }

    // A backend that reports run state settles through `handleRunState`, which saves and
    // broadcasts the settled summary right after this event.
    const runStateFromEvents = active.sdkBackend?.reportsRunState !== true;
    try {
      this.deps.eventProcessor.updateSessionFromEvent(key, active, event, runStateFromEvents);
    } finally {
      // Pi settlement is authoritative even if projection persistence fails.
      // Do not strand a compact that was accepted during the active turn.
      if (event.type === "agent_settled" && runStateFromEvents) this.runSettled(key);
    }

    if (event.type === "agent_end") {
      this.deps.stopCoordinator.finishPendingStopOnAgentEnd(key, active);
    }

    if (event.type === "compaction_end" && !event.aborted && !event.willRetry) {
      this.deps.schedulePostCompactionQueueFlush?.(key);
    }

    if (event.type === "message_end") {
      const role = event.message.role;
      if (role === "assistant" || role === "user") {
        this.queueOrBroadcastMessageEnd(key, active, event, answerNotices);
      }
    }

    if (
      this.shouldBroadcastSessionSummaryAfterUpdate(event) &&
      (runStateFromEvents || event.type !== "agent_settled")
    ) {
      this.broadcastSessionSummaryIfChanged(key, active, event.type);
    }

    if (event.type !== "agent_settled") {
      this.deps.resetIdleTimer(key);
    }
  }

  /**
   * A durable run started, progressed or settled, read from its conversation view
   * (`DurableBackend`), so status holds busy through a failed run Oppi continues. Session and
   * program status follow it; its agent_* events still reach the other consumers through
   * `handlePiEvent`: a start's summary goes out with the agent_start that follows it, so status
   * and program status change in one frame.
   */
  handleRunState(key: string, state: BackendRunState): void {
    const active = this.deps.getActiveSession(key);
    if (!active) return;
    let programChanged: boolean;
    try {
      programChanged = this.deps.eventProcessor.updateSessionFromRunState(key, active, state);
    } finally {
      // As at a classic agent_settled: settlement holds even if saving fails.
      if (state === "settled") this.runSettled(key);
    }
    if (state === "settled") this.broadcastSessionSummaryIfChanged(key, active, "run_settled");
    // A compaction's status ("Compacting context", then its outcome) reaches the session list.
    // Only when program status changed: the summary also carries `lastActivity`, which the
    // run's events move, so an ungated progress would send an extra summary before the settle.
    else if (state !== "started" && programChanged)
      this.broadcastSessionSummaryIfChanged(key, active, "run_progress");
  }

  private runSettled(key: string): void {
    this.deps.resumeQueuedCompactions?.(key);
    this.handleSessionSettled(key);
  }

  private handleSessionSettled(key: string): void {
    (this.deps.handleSessionSettled ?? this.deps.resetIdleTimer)(key);
  }

  private sessionTreeFor(active: SessionAgentEventState): CanonicalSessionTree | undefined {
    return sessionTreeFromUnknown(active.sdkBackend?.sessionTree?.());
  }

  /**
   * The items a classic message was sent with, from the record the backend wrote beside it in
   * the session file. Read only for a message that starts with the block: every other message
   * skips the session's entries.
   */
  private recordedUserInput(
    active: SessionAgentEventState,
    text: string,
  ): UserInputData | undefined {
    if (stripPromptContext(text) === text) return undefined;
    const entries = this.sessionTreeFor(active)?.getEntries?.();
    return entries ? recordedPromptContext(text, promptContextRecords(entries)) : undefined;
  }

  private flushPendingCanonicalMessage(key: string, active: SessionAgentEventState): void {
    const pending = this.pendingCanonicalByKey.get(key);
    if (!pending) {
      return;
    }
    this.pendingCanonicalByKey.delete(key);

    const tree = this.sessionTreeFor(active);
    let entry = tree ? resolvePersistedMessageEntry(tree, pending) : null;
    if (!entry && tree) {
      entry = resolvePersistedMessageEntrySlow(tree, pending);
    }
    if (!entry) {
      log.error("session_agent_events.canonical_message.resolve_failed", {
        sessionId: active.session.id,
        expectedRole: pending.event.message.role,
        capturedLeaf: pending.preAppendLeafId,
        observedLeaf: tree?.getLeafId() ?? null,
        eventType: pending.event.type,
      });
    }
    this.broadcastResolvedMessageEnd(key, active, pending.event, entry, pending.notices);
  }

  private queueOrBroadcastMessageEnd(
    key: string,
    active: SessionAgentEventState,
    event: Extract<AgentSessionEvent, { type: "message_end" }>,
    notices?: SessionNotice[],
  ): void {
    const incomingEntryId =
      "entryId" in event && typeof event.entryId === "string" && event.entryId.length > 0
        ? event.entryId
        : undefined;
    if (incomingEntryId) {
      this.broadcastResolvedMessageEnd(
        key,
        active,
        event,
        {
          type: "message",
          id: incomingEntryId,
          parentId: null,
          timestamp: "",
          message: event.message,
        },
        notices,
      );
      return;
    }

    const tree = this.sessionTreeFor(active);
    if (!tree) {
      this.broadcastResolvedMessageEnd(key, active, event, null, notices);
      return;
    }

    const leaf = tree.getLeafEntry();
    if (leaf?.type === "message" && leaf.message === event.message) {
      this.broadcastResolvedMessageEnd(key, active, event, leaf, notices);
      return;
    }

    this.pendingCanonicalByKey.set(key, {
      preAppendLeafId: tree.getLeafId(),
      event,
      ...(notices ? { notices } : {}),
    });
    queueMicrotask(() => {
      const current = this.deps.getActiveSession(key);
      if (!current) {
        this.pendingCanonicalByKey.delete(key);
        return;
      }
      this.flushPendingCanonicalMessage(key, current);
    });
  }

  private broadcastResolvedMessageEnd(
    key: string,
    active: SessionAgentEventState,
    event: Extract<AgentSessionEvent, { type: "message_end" }> | PendingCanonicalMessage["event"],
    entry: Extract<SessionEntry, { type: "message" }> | null,
    notices?: SessionNotice[],
  ): void {
    const message = entry?.message ?? event.message;
    const role = message.role;
    const entryId = entry?.id;
    if (role === "assistant") {
      this.deps.broadcast(key, {
        type: "message_end",
        role,
        content: extractAssistantText(message),
        ...(entryId ? { entryId } : {}),
        assistantContent: projectAssistantMessageContent(
          message,
          entryId ? { entryId } : undefined,
        ),
      });
    } else if (role === "user") {
      // The durable adapter attaches an agent message's origin and a user input's context; the
      // classic runtime records the input's items in the session file instead.
      const attached = event as {
        agentMessage?: AgentMessageData;
        userInput?: UserInputData;
      };
      const content = extractAssistantText(message);
      const userInput = attached.userInput ?? this.recordedUserInput(active, content);
      this.deps.broadcast(key, {
        type: "message_end",
        role,
        content: attached.agentMessage
          ? agentMessageText(content, attached.agentMessage)
          : userInput
            ? userInputText(content, userInput)
            : content,
        ...(entryId ? { entryId } : {}),
        ...(attached.agentMessage ? { origin: attached.agentMessage.origin } : {}),
        ...(userInput ? { context: userInput.context } : {}),
      });
    }
    this.broadcastNotices(key, notices);
  }

  /**
   * One notice row per kind through the frame its timeline row already has: a cache miss keeps
   * the `cache_miss` frame, every other kind the generic `notice` frame. Both reconcile with the
   * row history derives from the same entry, because the ids are the same.
   */
  private broadcastNotices(key: string, notices: readonly SessionNotice[] | undefined): void {
    for (const notice of notices ?? []) {
      this.deps.broadcast(
        key,
        notice.kind === "cacheMisses"
          ? { type: "cache_miss", id: notice.id, message: notice.message }
          : { type: "notice", id: notice.id, message: notice.message },
      );
    }
  }

  private broadcastCustomMessageEnd(
    key: string,
    active: SessionAgentEventState,
    event: Extract<AgentSessionEvent, { type: "message_end" }>,
  ): void {
    if (customMessageRecord(event.message).display === false) return;
    const tree = this.sessionTreeFor(active);
    const preAppendLeafId = tree?.getLeafId() ?? null;
    const leafAtEvent = tree?.getLeafEntry();
    queueMicrotask(() => {
      const current = this.deps.getActiveSession(key);
      if (!current) return;
      const laterTree = this.sessionTreeFor(current);
      const laterLeaf = laterTree?.getLeafEntry();
      // Append-then-emit already made this batch the leaf. Emit-then-append
      // still has the previous leaf here. Send that entry either way; an
      // already-visible row is only an upsert.
      if (leafAtEvent?.type === "custom_message" && sameCustomContent(leafAtEvent, event.message)) {
        this.broadcastVisibleCustomMessage(key, current, leafAtEvent);
      }
      if (
        laterLeaf?.type === "custom_message" &&
        laterLeaf.id !== leafAtEvent?.id &&
        laterLeaf.parentId === preAppendLeafId &&
        sameCustomContent(laterLeaf, event.message)
      ) {
        this.broadcastVisibleCustomMessage(key, current, laterLeaf);
      }
    });
  }

  private broadcastVisibleCustomMessage(
    key: string,
    active: SessionAgentEventState,
    entry: SessionEntry,
  ): void {
    const tree = this.sessionTreeFor(active);
    const parent =
      tree && typeof entry.parentId === "string" ? tree.getEntry(entry.parentId) : undefined;
    const projected = projectVisibleCustomMessage(
      entry as TraceSessionEntry,
      parent as TraceSessionEntry | undefined,
    );
    if (!projected) return;
    this.deps.broadcast(key, {
      type: "custom_card",
      id: projected.id,
      text: projected.text,
      presentation: projected.presentation,
    });
  }

  private shouldBroadcastSessionSummaryAfterUpdate(event: AgentSessionEvent): boolean {
    if (SessionAgentEventCoordinator.SUMMARY_BROADCAST_TYPES.has(event.type)) {
      return true;
    }

    if (event.type !== "tool_execution_start") {
      return false;
    }

    const toolName = normalizeMutationToolName(event.toolName);
    return SessionAgentEventCoordinator.CHANGE_SUMMARY_TOOL_NAMES.has(toolName);
  }

  private logPiEvent(
    level: "debug" | "info",
    active: SessionAgentEventState,
    event: AgentSessionEvent,
  ): void {
    const toolName =
      "toolName" in event && typeof event.toolName === "string" ? event.toolName : undefined;
    log[level]("session_agent_events.pi_event", {
      sessionId: active.session.id,
      eventType: event.type,
      toolName,
      subscriberCount: active.subscribers.size,
    });
  }

  private broadcastSessionSummaryIfChanged(
    key: string,
    active: SessionAgentEventState,
    reason: AgentSessionEvent["type"] | "run_settled" | "run_progress",
  ): void {
    const summary = buildSessionSummary(active.session);
    const fingerprint = sessionSummaryFingerprint(summary);
    if (active.lastSummaryFingerprint === fingerprint) {
      log.debug("session_agent_events.summary_skipped", {
        sessionId: active.session.id,
        reason,
      });
      return;
    }

    active.lastSummaryFingerprint = fingerprint;
    this.broadcastSessionSummary(key, active, summary, reason);
  }

  private broadcastSessionSummary(
    key: string,
    active: SessionAgentEventState,
    summary: SessionSummary,
    reason: AgentSessionEvent["type"] | "run_settled" | "run_progress",
  ): void {
    log.debug("session_agent_events.summary_update", {
      sessionId: active.session.id,
      status: summary.status,
      reason,
    });

    const message: ServerMessage = { type: "session_summary", summary };
    this.deps.broadcast(key, message);
  }

  private handleExtensionAudioStream(key: string, event: ExtensionAudioStreamEvent): void {
    this.deps.broadcast(key, {
      type: "audio_stream",
      kind: event.kind,
      id: event.id,
      event: event.event,
      mimeType: event.mimeType,
      sampleRate: event.sampleRate,
      channels: event.channels,
      chunkIndex: event.chunkIndex,
      audioBase64: event.audioBase64,
      text: event.text,
      durationSeconds: event.durationSeconds,
      metrics: event.metrics,
      playbackBehavior: event.playbackBehavior,
    });
  }
}
