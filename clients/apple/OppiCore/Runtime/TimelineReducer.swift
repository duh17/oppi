// swiftlint:disable file_length
import Foundation

@MainActor
struct TimelineMarkdownPrewarmer {
    let cachePurgeItemThreshold: Int
    let cancel: () -> Void
    let clearCache: () -> Void
    let prewarm: ([String]) -> Void

    init(
        cachePurgeItemThreshold: Int = .max,
        cancel: @escaping () -> Void = {},
        clearCache: @escaping () -> Void = {},
        prewarm: @escaping ([String]) -> Void = { _ in }
    ) {
        self.cachePurgeItemThreshold = cachePurgeItemThreshold
        self.cancel = cancel
        self.clearCache = clearCache
        self.prewarm = prewarm
    }

    static let none = TimelineMarkdownPrewarmer()
}

@MainActor
struct TimelineReducerEnvironment {
    let markdownPrewarmer: TimelineMarkdownPrewarmer
    let logLoadSession: (String) -> Void

    init(
        markdownPrewarmer: TimelineMarkdownPrewarmer = .none,
        logLoadSession: @escaping (String) -> Void = { _ in }
    ) {
        self.markdownPrewarmer = markdownPrewarmer
        self.logLoadSession = logLoadSession
    }

    static let none = TimelineReducerEnvironment()
}

/// Reduces `AgentEvent` stream into a `[ChatItem]` timeline.
///
/// State machine that accumulates deltas into items, manages tool correlation,
/// and produces the item array that drives the chat collection timeline.
@MainActor @Observable
final class TimelineReducer { // swiftlint:disable:this type_body_length
    // No timeline trimming — the full session history is always preserved.
    // The collection view uses lazy rendering so item count doesn't affect
    // frame rate, only memory. A 1000-event session ≈ ~2MB — fine on any device.

    private(set) var items: [ChatItem] = []

    /// Incremented on timeline mutations so the chat timeline can react to row content
    /// updates (not only item insert/remove).
    private(set) var renderVersion: Int = 0

    // Turn-local buffers (reset on agentStart, finalized on agentEnd)
    private var currentAssistantID: String?
    /// Pi content-block index for the active assistant text stream. A changed
    /// index is a structural boundary even when no media event is projected.
    private var currentAssistantContentIndex: Int?
    /// Content indexes that belong to the open assistant run, including
    /// consecutive text blocks that share one bubble.
    private var assistantRunIndexes: [Int] = []
    private var assistantBuffer: String = ""
    /// Stable timestamp for the streaming assistant message — avoids
    /// creating a new Date() on every streaming upsert, which would cause
    /// unnecessary Equatable mismatches and ForEach re-diffs.
    private var currentAssistantTimestamp: Date?

    private var currentThinkingID: String?
    /// Content block index for the active thinking stream, when provided by the server.
    private var currentThinkingContentIndex: Int?
    /// Live thinking buffer. Unlike tool output previews, thinking is not
    /// truncated in the timeline; the row container handles viewport limits.
    private var thinkingBuffer: String = ""

    /// True between agentStart and agentEnd — used to keep the last assistant
    /// message in streaming render mode during tool calls (avoiding expensive
    /// streamingBody → finalizedBody transitions that cause layout cascades).
    private var turnInProgress = false
    /// The last assistant item ID created during this turn, preserved across
    /// `finalizeAssistantMessage()` so the view stays in streaming mode.
    private var lastAssistantIDThisTurn: String?
    /// Renderable text/thinking rows created for the current Pi assistant
    /// message. Cleared at each message_end, not agent_end: one agent run may
    /// contain several assistant messages around tool round-trips.
    private var assistantIDsThisMessage: [String] = []
    private var thinkingIDsThisMessage: [String] = []

    /// First item index that may hold live rows for the current assistant
    /// message. Rows below this index are authoritative history (trace loads,
    /// already-reconciled messages) and must never be adopted, removed, or
    /// moved by message_end reconciliation. Advanced to the current item count
    /// at each message_end boundary, full timeline rebuild, and reset — but
    /// deliberately not at agentStart, so a late-flushed text delta processed
    /// before its agentStart still belongs to the incoming message.
    private var messageRegionStart = 0
    /// Last timeline row from the most recent `message_end`. Live `cache_miss`
    /// and `notice` events follow that message and have no canonical id in the
    /// trace, so a history rebuild plus replay would otherwise append them under
    /// the last assistant bubble. Insert after this row instead.
    private var lastMessageEndAnchorID: String?

    /// The item ID currently being rendered in streaming mode.
    /// Non-nil while deltas arrive AND during tool-call gaps within a turn.
    /// This prevents MarkdownText from switching to finalizedBody (cache miss
    /// → placeholder → async parse → height change → collection layout cascade).
    var streamingAssistantID: String? {
        currentAssistantID ?? (turnInProgress ? lastAssistantIDThisTurn : nil)
    }

    /// Rows whose content the stream is still writing: every row of a running durable live
    /// tail (`pi.live` can rewrite any block of the answer in flight, not only the last),
    /// and the classic open thinking and assistant rows. A row leaves the set when its
    /// answer commits, its run ends, or its block closes. This is the liveness a
    /// full-screen reader follows; `isDone` on a thinking item only drives its spinner.
    var liveRowIDs: Set<String> {
        var ids: Set<String> = liveTailWasRunning ? Set(liveTailRowIDs) : []
        if let currentThinkingID { ids.insert(currentThinkingID) }
        if let currentAssistantID { ids.insert(currentAssistantID) }
        return ids
    }

    /// ID of the current in-flight compaction cycle's timeline item.
    ///
    /// Set on `compactionStart` (generates a new UUID or reuses the trace-derived ID).
    /// Used on `compactionEnd` to replace the start item in-place (collapse start+end
    /// into a single row). Cleared on `compactionEnd`, `reset`, and `loadSession`.
    ///
    /// When `loadSession` processes a `.compaction` trace event, this is set to the
    /// trace event's ID. If live WS `compaction_start`/`compaction_end` events arrive
    /// for the same compaction (race between trace rebuild and buffered WS events),
    /// they upsert the trace-derived item instead of appending duplicates.
    private var currentCompactionItemID: String?

    /// The in-progress compaction row a `compactionStart` action wrote (the manual Compact
    /// button's instant feedback; classic sessions then upsert it from compaction_start/end).
    ///
    /// A durable conversation stream sends no compaction events, so nothing ends this row.
    /// The stream owns the compaction row there: `pi.live.compactions` (`applyLiveTail`) and
    /// the compaction entry (`applyConversationCommitted`) both take this row out. Cleared on
    /// `compactionEnd` and `reset`.
    private var optimisticCompactionRowID: String?

    /// Expansion state — external from ChatItem payload to avoid Equatable cost.
    var expandedItemIDs: Set<String> = []
    private var extensionToolsExpanded: Bool?

    /// Separate store for full tool output.
    let toolOutputStore = ToolOutputStore()

    func toolOutput(for id: String) -> String {
        toolOutputStore.fullOutput(for: id)
    }

    /// Shared snapshot translation for secondary consumers. Output documents stay
    /// lazy; resolving summary facts never introduces another interpretation path.
    func toolInspection(for item: ChatItem, includeOutput: Bool = false) -> ToolInspection? {
        guard case .toolCall(let id, let tool, let summary, let preview, _, let isError, let isDone) = item else { return nil }
        return ToolContentDescriptorBuilder.inspect(tool: tool, argsSummary: summary, outputPreview: preview,
            isError: isError, isDone: isDone,
            context: .init(args: toolArgsStore.args(for: id), details: toolDetailsStore.details(for: id),
                fullOutput: toolOutput(for: id), inputPresentation: toolArgsStore.inputPresentation(for: id),
                nestedCalls: toolDetailsStore.nestedCalls(for: id), previewOnly: toolOutputStore.hasPreviewOnlyOutput(for: id),
                display: toolArgsStore.display(for: id), outputPresentation: toolArgsStore.outputPresentation(for: id),
                outputAvailability: toolArgsStore.outputAvailability(for: id)), includeOutput: includeOutput,
            includeFileContent: includeOutput)
    }

    /// Fact-only gates never need file content or diffs on replay/output load.
    func resolvedToolOutputPresentation(for id: String) -> ToolOutputPresentation? {
        let output = toolArgsStore.outputPresentation(for: id)
        guard let index = indexForID(id), case .toolCall(_, let tool, _, _, _, _, _) = items[index] else {
            return output
        }
        return BuiltInToolFacts.resolve(tool: tool, context: .init(
            inputPresentation: toolArgsStore.inputPresentation(for: id),
            outputPresentation: output
        )).outputPresentation
    }

    func isInteractiveTool(_ id: String) -> Bool {
        resolvedToolOutputPresentation(for: id)?.isInteractive == true
    }

    /// O(1) item lookup by ID — avoids linear scans on every streaming upsert.
    /// Invalidated on insert, remove, and reset.
    private let itemIndex = TimelineItemIndex()

    /// Separate store for structured tool args.
    let toolArgsStore = ToolArgsStore()

    /// Separate store for server-rendered styled segments.
    /// Populated from `callSegments`/`resultSegments` in tool_start/tool_end.
    let toolSegmentStore = ToolSegmentStore()

    /// Separate store for structured tool result details (`tool_end.details`).
    let toolDetailsStore = ToolDetailsStore()

    /// Start timestamps for in-progress tool calls (keyed by tool event ID).
    /// Used by the UI to display elapsed time on tool rows.
    private var toolStartTimes: [String: Date] = [:]

    /// Frozen elapsed seconds for completed tool calls (keyed by tool event ID).
    /// Computed once at tool_end so the displayed value doesn't drift on reconfiguration.
    private var toolElapsedSeconds: [String: Int] = [:]

    /// Calls closed by an agent/terminal boundary without canonical tool completion.
    /// Kept outside ToolOutputStore so interruption never becomes fabricated output.
    private var interruptedToolIDs: Set<String> = []

    /// Child executions project into the parent's Calls rather than timeline rows.
    private var liveNestedCalls = LiveNestedToolCalls()

    /// Most recent provider error row that can be rewritten into a retry notice.
    ///
    /// The protocol currently delivers a provider failure as `.error`, then emits
    /// `.retryStart` when auto-retry kicks in. We keep the last error row ID/message
    /// so the retry event can rewrite that row instead of appending a duplicate.
    private var retryMergeCandidate: (itemID: String, message: String)?

    /// The provider's error code behind an error row, by row id, which the row's text drops when it is made
    /// readable: a usage-limit error offers the plan's usage page (`ProviderSignInPresentation`).
    private var errorCodes: [String: String] = [:]

    func errorCode(for itemID: String) -> String? {
        errorCodes[itemID]
    }

    /// Start time recorded when a tool call began (running tools only).
    func toolStartTime(for id: String) -> Date? {
        toolStartTimes[id]
    }

    /// Frozen elapsed duration for a completed tool call.
    func toolElapsed(for id: String) -> Int? {
        toolElapsedSeconds[id]
    }

    func isToolInterrupted(_ id: String) -> Bool {
        interruptedToolIDs.contains(id)
    }

    /// Reconcile a terminal session when canonical Pi lifecycle is unavailable
    /// (pre-journal history, forced termination, or a missed live boundary).
    func finalizeTerminalArtifactsAsInterrupted() {
        let before = renderMutationCheckpoint()
        turnInProgress = false
        lastAssistantIDThisTurn = nil
        finalizeAssistantMessage()
        finalizeThinking()
        let interruptedTools = closeAllOrphanedTools()
        if interruptedTools || renderMutationCheckpoint() != before {
            bumpRenderVersion()
        }
    }

    func applyExtensionToolsExpanded(_ expanded: Bool) {
        extensionToolsExpanded = expanded
        let toolIDs = items.compactMap { item -> String? in
            guard case .toolCall(let id, _, _, _, _, _, _) = item,
                  !isInteractiveTool(id) else {
                return nil
            }
            return id
        }
        let before = expandedItemIDs
        if expanded {
            expandedItemIDs.formUnion(toolIDs)
        } else {
            expandedItemIDs.subtract(toolIDs)
        }
        if expandedItemIDs != before {
            bumpRenderVersion()
        }
    }

    /// Trace events from the last successful history load.
    /// Used for paged prepend and append-only reload detection.
    private var loadedTraceEvents: [TraceEvent] = []

    /// Trace event IDs from the last successful history load.
    /// Used to detect append-only reloads and avoid full rebuilds.
    private var loadedTraceEventIDs: [String] = []

    /// True when current timeline rows are an exact projection of the last
    /// loaded trace (no live/local mutations since then).
    private var timelineMatchesTrace = false

    /// Test seam: true when the most recent `loadSession` used incremental
    /// append/no-op mode instead of a destructive full rebuild.
    private(set) var _lastLoadWasIncrementalForTesting = false

    // MARK: - Live Event Replay Buffer
    //
    // When a busy session re-entry loads a trace from the server, live events
    // from the WebSocket may have already been processed. A naive loadSession()
    // would replace the timeline, losing those live events permanently (they
    // won't be re-delivered).
    //
    // The replay buffer captures live AgentEvents during the history reload
    // window. When the trace arrives, we apply loadSession(trace) then
    // processBatch(buffer) in a single @MainActor turn — no interleaving.

    private struct LiveReplayBuffer {
        let id: UUID
        var events: [AgentEvent]
    }

    /// When non-nil, both single-event and batched processing append events to
    /// this buffer in addition to processing them normally. Set when a history
    /// reload starts and consumed or discarded when that reload finishes.
    private var liveEventReplayBuffer: LiveReplayBuffer?

    /// True when any replay buffering is active.
    var isReplayBuffering: Bool { liveEventReplayBuffer != nil }

    func isReplayBuffering(id: UUID) -> Bool {
        liveEventReplayBuffer?.id == id
    }

    /// Start capturing live events for a scoped history reload.
    func beginHistoryReplayBuffer(id: UUID) {
        liveEventReplayBuffer = LiveReplayBuffer(id: id, events: [])
    }

    func discardHistoryReplayBuffer(id: UUID) {
        guard liveEventReplayBuffer?.id == id else { return }
        liveEventReplayBuffer = nil
    }

    /// Apply a trace and replay any buffered live events on top.
    ///
    /// This is the core fix for the busy re-entry gap bug:
    /// 1. loadSession(trace) rebuilds timeline from authoritative history
    /// 2. processBatch(buffer) re-creates live streaming state on top
    ///
    /// Both steps execute in a single @MainActor turn — no coalescer
    /// flush can interleave. The collection view sees one combined diff.
    ///
    /// Returns true if the trace was applied (false if no-op/skipped).
    @discardableResult
    func applyTraceWithLiveReplay(_ events: [TraceEvent], replayID: UUID) -> Bool {
        let buffer = liveEventReplayBuffer?.id == replayID ? liveEventReplayBuffer?.events ?? [] : []
        discardHistoryReplayBuffer(id: replayID)

        // Fresh trace is authoritative — orphan detection disabled.
        // The replay buffer re-creates any live items on top.
        loadSession(events, preserveOrphans: false)

        if !buffer.isEmpty {
            processBatch(buffer)
        }

        return true
    }

    private let environment: TimelineReducerEnvironment

    init(environment: TimelineReducerEnvironment = .none) {
        self.environment = environment
    }

    // MARK: - Reset

    /// Clear all state — call when switching sessions.
    func reset() {
        environment.markdownPrewarmer.cancel()

        let previousItemCount = items.count
        if previousItemCount >= environment.markdownPrewarmer.cachePurgeItemThreshold {
            environment.markdownPrewarmer.clearCache()
        }

        items.removeAll()
        itemIndex.clear()
        errorCodes.removeAll()
        clearTurnBuffers()
        messageRegionStart = 0
        lastMessageEndAnchorID = nil
        currentCompactionItemID = nil
        optimisticCompactionRowID = nil
        liveEventReplayBuffer = nil
        itemsMutationSeq = 0
        toolOutputStore.clearAll()
        toolArgsStore.clearAll()
        toolSegmentStore.clearAll()
        toolDetailsStore.clearAll()
        toolStartTimes.removeAll()
        toolElapsedSeconds.removeAll()
        interruptedToolIDs.removeAll()
        liveNestedCalls = LiveNestedToolCalls()
        retryMergeCandidate = nil
        loadedTraceEvents.removeAll()
        loadedTraceEventIDs.removeAll()
        timelineMatchesTrace = false
        _lastLoadWasIncrementalForTesting = false
        liveTailRowIDs.removeAll()
        liveToolOverlayIDs.removeAll()
        liveTailWasRunning = false
        liveTailNeedsTerminalPass = false
        localUserRowIDs.removeAll()
        liveAnswerRowIDs.removeAll()
        landedRowIDs.removeAll()
        newestCommittedEntry = 0
        renderVersion &+= 1
    }

    // Drop non-essential in-memory state on iOS memory warning.
    // Keeps visible timeline rows intact, but clears expandable payloads
    // and strips heavy data (base64 images) from retained items.
    // swiftlint:disable:next large_tuple
    func handleMemoryWarning() -> (toolOutputBytesCleared: Int, expandedItemsCollapsed: Int, imagesStripped: Int) {
        environment.markdownPrewarmer.cancel()

        let clearedBytes = toolOutputStore.totalBytes
        toolOutputStore.clearAll()
        toolArgsStore.clearAll()
        toolSegmentStore.clearAll()
        toolDetailsStore.clearAll()

        let expandedCount = expandedItemIDs.count
        expandedItemIDs.removeAll()

        // Strip base64 image data from user messages — these can be 1-2MB each.
        // The message text is preserved; images show "unavailable" placeholder.
        var imagesStripped = 0
        for (index, item) in items.enumerated() {
            if case .userMessage(let id, let text, let images, let ts, let context) = item, !images.isEmpty {
                imagesStripped += images.count
                items[index] = .userMessage(id: id, text: text, images: [], timestamp: ts, context: context)
            }
        }

        // Drop trace events — forces full rebuild on next loadSession
        // instead of incremental append, freeing the ID array and page source.
        loadedTraceEvents.removeAll()
        loadedTraceEventIDs.removeAll()
        timelineMatchesTrace = false

        bumpRenderVersion()

        return (
            toolOutputBytesCleared: clearedBytes,
            expandedItemsCollapsed: expandedCount,
            imagesStripped: imagesStripped
        )
    }

    // MARK: - Load Session (full history including tool calls)

    /// Rebuild timeline from pi session context.
    ///
    /// The server builds session context from JSONL entries using the same
    /// algorithm as pi TUI's `buildSessionContext()` — tree walk from leaf
    /// to root, compaction-aware (pre-compaction messages hidden).
    ///
    /// Includes tool calls, tool results, thinking blocks, compaction
    /// summaries, and system events (model/thinking level changes).
    ///
    /// - Parameter preserveOrphans: When true, locally-added user messages
    ///   not present in the trace are re-inserted after the rebuild. Set to
    ///   false when loading an authoritative fresh trace (e.g., from
    ///   `loadHistory`) to avoid "ghost" user messages at the bottom.
    func loadSession(_ events: [TraceEvent], preserveOrphans: Bool = true) {
        loadSession(events, mode: loadSessionMode(events: events), preserveOrphans: preserveOrphans)
    }

    private func loadSession(_ events: [TraceEvent], mode: HistoryLoadMode, preserveOrphans: Bool) {
        environment.markdownPrewarmer.cancel()

        let dateFormatter = Self.makeTraceDateFormatter()

        switch mode {
        case .noOp:
            _lastLoadWasIncrementalForTesting = true
            if loadedTraceEvents.isEmpty {
                loadedTraceEvents = events
            }
            return

        case .incremental(let appendStart):
            _lastLoadWasIncrementalForTesting = true

            clearTurnBuffers()

            var assistantTextsToCache: [String] = []
            assistantTextsToCache.reserveCapacity(events.count - appendStart)

            for event in events[appendStart...] {
                if let assistantText = applyTraceEvent(event, dateFormatter: dateFormatter, appendOnly: true) {
                    assistantTextsToCache.append(assistantText)
                }
            }

            loadedTraceEvents.append(contentsOf: events[appendStart...])
            loadedTraceEventIDs.append(contentsOf: events[appendStart...].map(\.id))
            messageRegionStart = items.count
            lastMessageEndAnchorID = nil
            bumpRenderVersion()
            timelineMatchesTrace = true

            environment.logLoadSession("[loadSession] incremental: +\(events.count - appendStart) events → \(self.items.count) items")

            environment.markdownPrewarmer.prewarm(assistantTextsToCache)
            return

        case .fullRebuild:
            _lastLoadWasIncrementalForTesting = false
        }

        // Input-card output is fetched on demand and absent from trace pages. Keep
        // complete retained output for unchanged references through a same-session
        // history rebuild (notably older-page prepend), or an expanded row goes blank.
        // The reducer is session-scoped; clear/reset still discards all cached bytes.
        let retainedCardOutput: [(String, TraceEventPresentation.Output, String)] = items.compactMap { item in
            guard case .customEvent(let id, _, let presentation) = item,
                  let output = presentation.terminalOutput,
                  toolOutputStore.hasCompleteOutput(for: id) else { return nil }
            return (id, output, toolOutputStore.fullOutput(for: id))
        }
        // Likewise a tool row's whole output fetched on expand, where the rebuilt history holds
        // only a preview of it (a trace page or conversation stream preview). Only fetched output:
        // streamed output may stop halfway, and must not pass as the whole result.
        let retainedToolOutput: [(String, String)] = events.compactMap { event in
            guard event.type == .toolResult,
                  event.outputTruncated == true || event.outputAvailability?.complete == false else { return nil }
            let id = event.toolCallId ?? event.id
            guard toolOutputStore.hasFetchedOutput(for: id) else { return nil }
            return (id, toolOutputStore.fullOutput(for: id))
        }
        loadedTraceEvents = events

        // Preserve locally-added user messages that aren't yet in the trace.
        // Race condition: user sends a message (appendUserMessage adds it locally),
        // then a background history reload completes with a stale trace that
        // predates the JSONL write. The full rebuild would clear the optimistic
        // user message, and streaming events never re-emit it. Capture orphans
        // here and re-append them after the rebuild.
        //
        // Disabled when `preserveOrphans` is false (fresh trace from loadHistory
        // is authoritative — orphans become "ghost" user messages at the bottom
        // without matching assistant responses).
        //
        // Fast path: skip orphan detection when there are no existing user messages
        // (common case for initial load or after reset).
        var orphanedUserMessages: [ChatItem]
        if !preserveOrphans {
            orphanedUserMessages = []
        } else {
            let existingUserMessages = items.filter { item in
                guard case .userMessage(let id, _, _, _, _) = item else { return false }
                // Receipts are rebuilt from interactive tool results, not
                // optimistic composer messages awaiting a JSONL echo.
                if let callID = Self.askAnswerToolCallID(itemID: id), isInteractiveTool(callID) {
                    return false
                }
                return true
            }
            orphanedUserMessages = existingUserMessages.isEmpty
                ? []
                : Self.unechoedUserMessages(existingUserMessages, in: events)
            // A live agent message carries its server entry id, so the trace row
            // matches by id: keep only the ones this (older) trace does not have yet.
            let liveAgentMessages = items.filter { item in
                if case .agentMessage = item { return true }
                return false
            }
            if !liveAgentMessages.isEmpty {
                let traceIDs = Set(events.lazy.filter { $0.type == .user }.map(\.id))
                orphanedUserMessages += liveAgentMessages.filter { !traceIDs.contains($0.id) }
            }
        }
        items.removeAll(keepingCapacity: false)
        itemIndex.clear()
        errorCodes.removeAll()
        clearTurnBuffers()
        toolOutputStore.clearAll()
        toolArgsStore.clearAll()
        toolSegmentStore.clearAll()
        toolDetailsStore.clearAll()
        toolStartTimes.removeAll()
        toolElapsedSeconds.removeAll()
        interruptedToolIDs.removeAll()
        liveNestedCalls = LiveNestedToolCalls()

        // Pre-size arrays to avoid reallocation during event processing.
        items.reserveCapacity(events.count)
        var assistantTextsToCache: [String] = []
        assistantTextsToCache.reserveCapacity(events.count / 4)

        // Build the trace-event-ID list in the same pass as event processing
        // to avoid a redundant second traversal of the events array.
        loadedTraceEventIDs.removeAll(keepingCapacity: false)
        loadedTraceEventIDs.reserveCapacity(events.count)

        for event in events {
            loadedTraceEventIDs.append(event.id)
            if let assistantText = applyTraceEvent(event, dateFormatter: dateFormatter, appendOnly: true) {
                assistantTextsToCache.append(assistantText)
            }
        }
        // A landed durable answer keeps its live row id through rebuilds too, so a
        // snapshot or a restated entry does not replace its cell.
        for (eventID, rowID) in landedRowIDs {
            guard let index = indexForID(eventID) else { continue }
            items[index] = items[index].replacingID(rowID)
            itemIndex.rekey(from: eventID, to: rowID, at: index)
        }

        for (id, source, text) in retainedCardOutput {
            guard let index = indexForID(id),
                  case .customEvent(_, _, let presentation) = items[index],
                  presentation.terminalOutput == source else { continue }
            toolOutputStore.replace(text, for: id)
        }
        for (id, text) in retainedToolOutput where toolOutputStore.hasPreviewOnlyOutput(for: id) {
            toolOutputStore.replace(text, for: id, fetched: true)
        }

        // Re-insert orphaned user messages at their chronological position.
        for orphan in orphanedUserMessages {
            guard indexForID(orphan.id) == nil else { continue }
            let insertIdx = Self.chronologicalInsertionIndex(for: orphan, in: items)
            items.insert(orphan, at: insertIdx)
        }
        // Only rebuild index when orphan insertion shifted item positions.
        // The appendOnly processing path builds the index incrementally,
        // so a full rebuild is redundant when no orphans were re-inserted.
        if !orphanedUserMessages.isEmpty {
            rebuildIndex()
        }
        messageRegionStart = items.count
        lastMessageEndAnchorID = nil
        bumpRenderVersion()
        // If we preserved orphans, the timeline no longer exactly matches the
        // trace — force a full rebuild on the next loadSession so the orphans
        // get reconciled once the trace catches up.
        timelineMatchesTrace = orphanedUserMessages.isEmpty

        let orphanInfo = orphanedUserMessages.isEmpty ? "" : " (preserved \(orphanedUserMessages.count) local user msgs)"
        environment.logLoadSession("[loadSession] full rebuild: \(events.count) events → \(self.items.count) items\(orphanInfo)")

        environment.markdownPrewarmer.prewarm(assistantTextsToCache)
    }

    /// The user rows in `rows` that no user event in `events` echoes, each event echoing one row.
    private static func unechoedUserMessages(
        _ rows: [ChatItem],
        in events: some Sequence<TraceEvent>
    ) -> [ChatItem] {
        var remainingTraceTexts = events.reduce(into: [String: Int]()) { counts, event in
            guard event.type == .user else { return }
            let key = Self.comparableTimelineUserText(event.text ?? "")
            counts[key, default: 0] += 1
        }
        var remainingImageEchoes = events.reduce(0) { count, event in
            guard event.type == .user, Self.traceUserEventCarriesImages(event) else {
                return count
            }
            return count + 1
        }
        return rows.filter { item in
            guard case .userMessage(_, let text, let images, _, _) = item else { return false }
            let key = Self.comparableTimelineUserText(text)
            if let count = remainingTraceTexts[key], count > 0 {
                remainingTraceTexts[key] = count - 1
                if !images.isEmpty, remainingImageEchoes > 0 {
                    remainingImageEchoes -= 1
                }
                return false
            }
            // The composer photo row is only a marker plus thumbnails.
            // Its trace echo carries the materialized files, so text does
            // not match. Pair one local image row with one image echo.
            if !images.isEmpty, remainingImageEchoes > 0 {
                remainingImageEchoes -= 1
                return false
            }
            return true
        }
    }

    /// Older history: the page that ends right before the oldest loaded event.
    ///
    /// The loaded timeline is one contiguous range of the session that ends at the live
    /// tail. Older pages grow it at the head and live events grow it at the tail, so the
    /// page's rows go in front of every row without rebuilding the rest: streaming rows,
    /// optimistic prompts, and client-only rows keep their place, ids, and state.
    @discardableResult
    func prependTracePage(_ olderEvents: [TraceEvent]) -> Bool {
        let heldIDs = Set(loadedTraceEventIDs)
        let page = olderEvents.filter { !heldIDs.contains($0.id) && indexForID($0.id) == nil }
        guard !page.isEmpty else { return false }

        // Project the page on its own: trace application appends rows and closes
        // unanswered calls among the rows it sees, which must be the page's alone.
        let tail = items
        let compactionItemID = currentCompactionItemID
        items = []
        itemIndex.clear()
        let dateFormatter = Self.makeTraceDateFormatter()
        var assistantTexts: [String] = []
        for event in page {
            if let text = applyTraceEvent(event, dateFormatter: dateFormatter, appendOnly: true) {
                assistantTexts.append(text)
            }
        }
        // A later run in the held trace ended any call the page left open, as a full
        // load would have closed it at that run's boundary.
        if loadedTraceEvents.contains(where: Self.startsOrSettlesRun) {
            closeAllOrphanedTools()
        }
        let pageRowCount = items.count
        items.append(contentsOf: tail)
        rebuildIndex()
        currentCompactionItemID = compactionItemID
        messageRegionStart += pageRowCount

        loadedTraceEvents.insert(contentsOf: page, at: 0)
        loadedTraceEventIDs.insert(contentsOf: page.map(\.id), at: 0)
        bumpRenderVersion()
        environment.logLoadSession("[prependTracePage] +\(page.count) events → \(pageRowCount) rows")
        environment.markdownPrewarmer.prewarm(assistantTexts)
        return true
    }

    private static func startsOrSettlesRun(_ event: TraceEvent) -> Bool {
        func boundary(_ lifecycle: TraceLifecycleEvent) -> Bool {
            lifecycle.event == .agentStart || lifecycle.event == .agentSettled
        }
        return (event.lifecycleBefore ?? []).contains(where: boundary)
            || (event.lifecycleAfter ?? []).contains(where: boundary)
    }

    func traceEventsForCache() -> [TraceEvent] {
        loadedTraceEvents
    }

    // MARK: - Durable conversation replica
    //
    // A durable session attached to the conversation stream feeds the timeline from its
    // replica instead of live AgentEvents (`ConversationStreamDriver`):
    //
    // - Committed rows: the replica's entries projected to trace events and loaded by
    //   `applyConversationCommitted`. That is `loadSession`, so an update that only appends
    //   entries takes the incremental path and a snapshot that changes history rebuilds.
    // - Live tail: `pi.live` through `applyLiveTail`. It writes the rows and stores streaming
    //   events write (assistant, thinking, and tool rows from `TimelineTurnAssembler`, running
    //   output in `toolOutputStore`, `streamingAssistantID` from the turn fields), but from
    //   the whole live document, so a frame replays no deltas and never touches committed
    //   rows. Rows of the answer in flight follow the committed rows; a running call's output
    //   goes onto its committed row.
    // - Landing: the frame that commits an answer also clears it from `pi.live`. The
    //   committed apply takes the live rows out and appends the committed ones, then
    //   `applyLiveTail` adds what is still live, in one main-actor turn: the timeline never
    //   shows both or neither. The committed text and thinking rows take over the live
    //   rows' ids (`adoptLandedAnswer`), so their cells are reconfigured, not replaced;
    //   `timelineItemID(for:)` maps the committed event id to the row, and rebuilds keep
    //   the mapping, so the row never changes id again. The cache saves committed events,
    //   so a reload from it starts on committed ids. Tool rows share their call id anyway.

    /// Rows `applyLiveTail` owns, in order.
    private var liveTailRowIDs: [String] = []
    /// Committed tool rows showing running output from `pi.live.tools`.
    private var liveToolOverlayIDs: Set<String> = []
    private var liveTailWasRunning = false
    /// Committed rows changed since the last live apply; an idle conversation's unanswered
    /// calls are interrupted again.
    private var liveTailNeedsTerminalPass = false
    /// Optimistic prompts (`appendUserMessage`), oldest first. A committed user entry
    /// replaces one.
    private var localUserRowIDs: [String] = []
    /// Live answer rows by block (`text-<i>`, `think-<i>`), for the landing to take over.
    private var liveAnswerRowIDs: [String: String] = [:]
    /// Numbers live answer row ids; a landed answer keeps its ids, so the next uses new ones.
    private var liveAnswerGeneration = 0
    /// Committed event id to the live row id it landed in; kept until `reset`.
    private var landedRowIDs: [String: String] = [:]
    /// Newest conversation entry this reducer has applied. Only entries above it are new
    /// turns: an older page, a snapshot's history, or a reload after a memory warning brings
    /// entries that are new to the trace but did not just land. Kept until `reset`.
    private(set) var newestCommittedEntry = 0

    /// Whether the person's message `text` is among the entries newer than `entry`.
    func hasUserEntry(saying text: String, after entry: Int) -> Bool {
        let text = Self.comparableTimelineUserText(text)
        return loadedTraceEvents.reversed()
            .prefix { Self.entryNumber(of: $0).map { $0 > entry } ?? true }
            .contains { event in
                event.type == .user && event.origin == nil && Self.entryNumber(of: event) != nil
                    && Self.comparableTimelineUserText(event.text ?? "") == text
            }
    }

    /// The row showing trace event `id`: the live row a landed answer kept, or `id`.
    func timelineItemID(for id: String) -> String {
        landedRowIDs[id] ?? id
    }

    /// Load the replica's committed rows. Follow with `applyLiveTail`.
    ///
    /// `appendStart`: the projection kept `events[..<appendStart]` exactly as the events it
    /// passed last time, so the incremental path need not compare them again (that check
    /// is linear in the conversation and was the whole cost of a landing frame).
    func applyConversationCommitted(_ events: [TraceEvent], appendStart: Int? = nil) {
        let landingRows = liveAnswerRowIDs
        removeLiveTail()
        // The prefix is still what this reducer loaded only if nothing else loaded since.
        let knownStart = appendStart.flatMap { start in
            start > 0 && start == loadedTraceEvents.count && start <= events.count
                && loadedTraceEventIDs.last == events[start - 1].id ? start : nil
        }
        // Without a known start, new events are the ones not loaded before this apply.
        let loadedBefore: Set<String> = knownStart == nil ? Set(loadedTraceEventIDs) : []
        let newestBefore = newestCommittedEntry
        for event in knownStart.map({ events[$0...] }) ?? events[...] {
            if let entry = Self.entryNumber(of: event) { newestCommittedEntry = max(newestCommittedEntry, entry) }
        }
        removeEchoedLocalUserRows(
            knownStart.map { Array(events[$0...]) } ?? events.filter { !loadedBefore.contains($0.id) },
            above: newestBefore
        )
        let feedback = landingRows.isEmpty ? [] : takeTrailingSystemRows()
        // Only a load without a known start can rebuild; an append keeps every row in place.
        var clientRows = knownStart == nil ? clientOnlyRows() : []
        let retainedErrorCodes: [String: String] = clientRows.isEmpty || errorCodes.isEmpty
            ? [:]
            : Dictionary(uniqueKeysWithValues: clientRows.compactMap { entry in
                errorCodes[entry.row.id].map { (entry.row.id, $0) }
            })
        // The replica owns every committed row. Live rows just came out, and local rows (an
        // optimistic prompt, an error) only append after committed ones, so the rows still
        // match the loaded trace and `loadSession` may append to it.
        timelineMatchesTrace = true
        // Committed rows the replica no longer holds (before a compaction) must go.
        if let knownStart {
            loadSession(
                events,
                mode: knownStart == events.count ? .noOp : .incremental(appendStart: knownStart),
                preserveOrphans: false
            )
        } else {
            loadSession(events, preserveOrphans: false)
        }
        if let knownStart {
            settleNewEvents(events[knownStart...], above: newestBefore, landingRows: landingRows, clientRows: &clientRows)
        } else {
            let newEvents = events.lazy.filter { !loadedBefore.contains($0.id) }
            settleNewEvents(newEvents, above: newestBefore, landingRows: landingRows, clientRows: &clientRows)
        }
        returnSystemRows(feedback, underRowsFrom: events[(knownStart ?? 0)...].lazy.filter { !loadedBefore.contains($0.id) })
        // A rebuild drops the client's rows; they come back after the row each followed,
        // or at the end, in their order.
        var restored = false
        for (row, after) in clientRows where indexForID(row.id) == nil {
            if let code = retainedErrorCodes[row.id] {
                errorCodes[row.id] = code
            }
            if let after, let index = indexForID(after) {
                items.insert(row, at: index + 1)
                rebuildIndex()
            } else {
                items.append(row)
                indexAppend(row)
            }
            restored = true
        }
        if restored { bumpItemsMutationSeq() }
        // The stream sends no compaction_start/end to upsert a loaded compaction row, so a
        // later compactionStart must not reuse that committed row's id.
        currentCompactionItemID = nil
        liveTailNeedsTerminalPass = true
    }

    /// Takes out the system rows at the timeline's end, shown under an answer that was live (what a Stop
    /// says): its committed rows are about to be appended there.
    private func takeTrailingSystemRows() -> [ChatItem] {
        var rows: [ChatItem] = []
        while case .systemEvent(let id, _)? = items.last, id != optimisticCompactionRowID, !loadedTraceEventIDs.contains(id) {
            rows.insert(items.removeLast(), at: 0)
        }
        if !rows.isEmpty { rebuildIndex() }
        return rows
    }

    /// Puts them back under the answer they were shown under, above a message that was committed after it.
    private func returnSystemRows(_ rows: [ChatItem], underRowsFrom newEvents: some Sequence<TraceEvent>) {
        guard !rows.isEmpty else { return }
        let nextMessage = newEvents.first { $0.type == .user }.flatMap { indexForID(timelineItemID(for: $0.id)) }
        items.insert(contentsOf: rows, at: nextMessage ?? items.count)
        rebuildIndex()
        bumpItemsMutationSeq()
    }

    private func settleNewEvents(
        _ newEvents: some Sequence<TraceEvent>,
        above newestBefore: Int,
        landingRows: [String: String],
        clientRows: inout [(row: ChatItem, after: String?)]
    ) {
        if !landingRows.isEmpty { adoptLandedAnswer(landingRows, newEvents: newEvents, above: newestBefore) }
        removeErrorRowsRestated(by: newEvents, clientRows: &clientRows)
        // The compaction entry landed: its committed row replaces the optimistic one.
        if newEvents.contains(where: { $0.type == .compaction && (Self.entryNumber(of: $0) ?? 0) > newestBefore }) {
            clientRows.removeAll { $0.row.id == optimisticCompactionRowID }
            removeOptimisticCompactionRow()
        }
    }

    /// Take out the row the Compact action showed before the stream reported the compaction.
    @discardableResult
    private func removeOptimisticCompactionRow() -> Bool {
        guard let id = optimisticCompactionRowID else { return false }
        optimisticCompactionRowID = nil
        if currentCompactionItemID == id { currentCompactionItemID = nil }
        guard indexForID(id) != nil else { return false }
        items.removeAll { $0.id == id }
        rebuildIndex()
        bumpItemsMutationSeq()
        return true
    }

    /// A durable run failure shows live as an error frame, then commits as a card with the
    /// same text (its body); the committed card replaces the error row.
    private func removeErrorRowsRestated(
        by newEvents: some Sequence<TraceEvent>,
        clientRows: inout [(row: ChatItem, after: String?)]
    ) {
        var bodies: Set<String> = []
        for event in newEvents where event.type == .system {
            guard let body = event.presentation?.body, !body.isEmpty else { continue }
            bodies.insert(UserFacingErrorText.normalize(body))
        }
        guard !bodies.isEmpty else { return }
        // Trace events make no error rows, so every error row is the client's.
        func restated(_ item: ChatItem) -> Bool {
            if case .error(_, let message) = item { bodies.contains(message) } else { false }
        }
        for entry in clientRows where restated(entry.row) {
            errorCodes.removeValue(forKey: entry.row.id)
        }
        clientRows.removeAll { restated($0.row) }
        guard items.contains(where: restated) else { return }
        for item in items where restated(item) {
            errorCodes.removeValue(forKey: item.id)
        }
        items.removeAll(where: restated)
        rebuildIndex()
        bumpItemsMutationSeq()
    }

    /// The newest assistant entry that just landed (above `newestBefore`) is the answer that
    /// was live: its text and thinking rows take the live rows' ids, block by block (same
    /// content index), so the collection reconfigures those cells instead of replacing them.
    /// Older assistants in the same load (an older page, a snapshot's history, an earlier
    /// answer committed in the same frame) keep their own ids.
    private func adoptLandedAnswer(
        _ landingRows: [String: String],
        newEvents: some Sequence<TraceEvent>,
        above newestBefore: Int
    ) {
        var entry: Substring?
        for event in newEvents where event.type == .assistant || event.type == .thinking {
            guard let block = Self.answerBlock(of: event), let number = Int(block.entry),
                  number > newestBefore, number > entry.flatMap({ Int($0) }) ?? 0 else { continue }
            entry = block.entry
        }
        guard let entry else { return }
        var adopted = false
        for event in newEvents where event.type == .assistant || event.type == .thinking {
            guard let block = Self.answerBlock(of: event), block.entry == entry else { continue }
            // The live rows came out before the load, so the id is free.
            guard let liveID = landingRows[block.key], let index = indexForID(event.id) else { continue }
            items[index] = items[index].replacingID(liveID)
            itemIndex.rekey(from: event.id, to: liveID, at: index)
            landedRowIDs[event.id] = liveID
            adopted = true
        }
        if adopted {
            liveAnswerGeneration += 1
            bumpItemsMutationSeq()
        }
    }

    /// The conversation entry a projected user, answer, or card event came from: its id, or
    /// the id before `-text-`/`-think-`. Tool events are keyed by call id and have none.
    private static func entryNumber(of event: TraceEvent) -> Int? {
        switch event.type {
        case .user, .assistant, .thinking, .system, .compaction:
            let head = event.id.prefix { $0.isASCII && $0.isNumber }
            return head.isEmpty ? nil : Int(head)
        default:
            return nil
        }
    }

    /// The entry id and live block key of a committed text or thinking event
    /// (`<entry>-text-<i>`, `<entry>-think-<i>`, or a plain-string answer `<entry>`).
    private static func answerBlock(of event: TraceEvent) -> (entry: Substring, key: String)? {
        let id = event.id
        switch event.type {
        case .thinking:
            guard let range = id.range(of: "-think-", options: .backwards) else { return nil }
            return (id[..<range.lowerBound], "think-\(id[range.upperBound...])")
        case .assistant:
            guard let range = id.range(of: "-text-", options: .backwards) else { return (id[...], "text-0") }
            return (id[..<range.lowerBound], "text-\(id[range.upperBound...])")
        default:
            return nil
        }
    }

    /// Show `pi.live`. Unchanged rows are left alone, so a text append rewrites one row.
    func applyLiveTail(_ tail: TimelineLiveTail) {
        let before = renderMutationCheckpoint()
        var changed = false
        // The tail's compaction row replaces the optimistic one: one row, not two.
        if tail.isCompacting { removeOptimisticCompactionRow() }

        var rows: [ChatItem] = []
        var answerRowIDs: [String: String] = [:]
        var streamingTextID: String?
        // "Last" means the last block that becomes a row: providers open a text block on
        // whitespace while still appending to the thinking block before it, and that empty
        // block must not mark the growing thinking row done.
        let lastRowPosition = tail.blocks.lastIndex(where: liveTailBlockMakesRow)
        for (position, block) in tail.blocks.enumerated() where liveTailBlockMakesRow(block) {
            let isLast = position == lastRowPosition
            switch block {
            case .text(let index, let text):
                let id = "pi.live-\(liveAnswerGeneration)-text-\(index)"
                answerRowIDs["text-\(index)"] = id
                rows.append(TimelineTurnAssembler.makeAssistantItem(
                    id: id,
                    text: text,
                    timestamp: liveRowTimestamp(id: id, tail: tail)
                ))
                if isLast { streamingTextID = id }
            case .thinking(let index, let text):
                let id = "pi.live-\(liveAnswerGeneration)-think-\(index)"
                answerRowIDs["think-\(index)"] = id
                rows.append(TimelineTurnAssembler.makeThinkingItem(
                    id: id,
                    preview: text,
                    hasMore: text.utf8.count > ChatItem.maxPreviewLength,
                    isDone: !isLast
                ))
            case .toolCall(let id, let name, let args, let view):
                rows.append(TimelineTurnAssembler.makeToolCallItem(
                    id: id,
                    tool: name.isEmpty ? "unknown" : name,
                    argsSummary: args.map { "\($0.key): \($0.value.summary())" }.joined(separator: ", "),
                    outputPreview: "",
                    outputByteCount: 0,
                    isError: false,
                    isDone: false
                ))
                let argsRevision = toolArgsStore.argsRevision(for: id)
                toolArgsStore.setPreview(args, for: id)
                if toolArgsStore.argsRevision(for: id) != argsRevision { changed = true }
                if let segments = view?.callSegments, toolSegmentStore.callSegments(for: id) != segments {
                    toolSegmentStore.setCallSegments(segments, for: id)
                    changed = true
                }
                if let input = view?.inputPresentation { toolArgsStore.setInputPresentation(input, for: id) }
                if let output = view?.outputPresentation { toolArgsStore.setOutputPresentation(output, for: id) }
                if let display = view?.display { toolArgsStore.setDisplay(display, for: id) }
            }
        }
        if tail.isCompacting {
            rows.append(.systemEvent(id: "pi.live-compaction", message: String(localized: "Compacting context...")))
        }
        if let retry = tail.retry {
            let error = UserFacingErrorText.normalize(retry.error)
            let message = retry.attempt.map { "Retrying (attempt \($0)): \(error)" } ?? "Retrying: \(error)"
            rows.append(.error(id: "pi.live-retry", message: message))
        }
        if replaceLiveTailRows(with: rows) { changed = true }
        liveAnswerRowIDs = answerRowIDs

        var overlays: Set<String> = []
        for tool in tail.tools {
            guard let index = indexForID(tool.id), case .toolCall = items[index] else { continue }
            overlays.insert(tool.id)
            if toolOutputStore.replace(tool.output, for: tool.id, previewOnly: tool.truncated, totalBytes: tool.totalBytes) {
                changed = true
            }
            if let details = tool.details, toolDetailsStore.details(for: tool.id) != details {
                toolDetailsStore.set(details, for: tool.id)
                changed = true
            }
            if tool.running, toolStartTimes[tool.id] == nil, toolElapsedSeconds[tool.id] == nil {
                toolStartTimes[tool.id] = Date()
                changed = true
            }
            if updateToolCallPreview(id: tool.id, isError: false) { changed = true }
        }
        for id in liveToolOverlayIDs.subtracting(overlays) {
            if toolElapsedSeconds[id] == nil, let startedAt = toolStartTimes[id] {
                toolElapsedSeconds[id] = max(0, Int(Date().timeIntervalSince(startedAt)))
            }
            // Ended without a result: show what is committed, nothing.
            if let index = indexForID(id), case .toolCall(_, _, _, _, _, _, false) = items[index] {
                toolOutputStore.clear(itemIDs: [id])
                _ = updateToolCallPreview(id: id, isError: false)
            }
            changed = true
        }
        liveToolOverlayIDs = overlays
        // A running call's calls so far. Its result lands with the same call ids in the frame
        // that drops them here, so they stay until the committed calls replace them.
        for (id, calls) in tail.nestedCalls where toolDetailsStore.nestedCalls(for: id) != calls {
            toolDetailsStore.setNestedCalls(calls, for: id)
            changed = true
        }

        turnInProgress = tail.isRunning
        currentAssistantID = streamingTextID
        lastAssistantIDThisTurn = tail.isRunning ? streamingTextID ?? latestAssistantIDInOpenTurn() : nil
        if !tail.isRunning, liveTailWasRunning || liveTailNeedsTerminalPass {
            // A call left unanswered when the run ended was interrupted.
            if closeAllOrphanedTools() { changed = true }
        }
        liveTailWasRunning = tail.isRunning
        liveTailNeedsTerminalPass = false

        if changed || renderMutationCheckpoint() != before {
            bumpRenderVersion()
        }
    }

    /// Whether a `pi.live` block shows as a live row: text and thinking with visible text,
    /// and calls that have no committed row (same id) yet.
    private func liveTailBlockMakesRow(_ block: TimelineLiveTail.Block) -> Bool {
        switch block {
        case .text(_, let text), .thinking(_, let text):
            !StringFastChecks.isEffectivelyEmpty(text)
        case .toolCall(let id, _, _, _):
            liveTailRowIDs.contains(id) || indexForID(id) == nil
        }
    }

    /// Live rows keep the answer's timestamp, or the one they were first shown with.
    private func liveRowTimestamp(id: String, tail: TimelineLiveTail) -> Date {
        if let index = indexForID(id), case .assistantMessage(_, _, let timestamp) = items[index] {
            return timestamp
        }
        return tail.timestamp ?? Date()
    }

    /// The newest assistant row of the open turn (after the last user row).
    private func latestAssistantIDInOpenTurn() -> String? {
        for item in items.reversed() {
            switch item {
            case .assistantMessage(let id, _, _): return id
            case .userMessage, .agentMessage: return nil
            default: continue
            }
        }
        return nil
    }

    /// Make the live rows `rows`, in place when only content or new trailing rows changed.
    private func replaceLiveTailRows(with rows: [ChatItem]) -> Bool {
        let ids = rows.map(\.id)
        let trailing = items.count >= liveTailRowIDs.count
            && items[(items.count - liveTailRowIDs.count)...].map(\.id) == liveTailRowIDs
        if ids == liveTailRowIDs || (trailing && ids.starts(with: liveTailRowIDs)) {
            var changed = false
            for row in rows.prefix(liveTailRowIDs.count) {
                guard let index = indexForID(row.id), items[index] != row else { continue }
                items[index] = row
                changed = true
            }
            for row in rows.dropFirst(liveTailRowIDs.count) {
                items.append(row)
                indexAppend(row)
                changed = true
            }
            liveTailRowIDs = ids
            if changed { bumpItemsMutationSeq() }
            return changed
        }
        removeLiveTailRows()
        for row in rows {
            items.append(row)
            indexAppend(row)
        }
        liveTailRowIDs = ids
        bumpItemsMutationSeq()
        return true
    }

    private func removeLiveTailRows() {
        guard !liveTailRowIDs.isEmpty else { return }
        let count = liveTailRowIDs.count
        if items.count >= count, items[(items.count - count)...].map(\.id) == liveTailRowIDs {
            items.removeLast(count)
            for id in liveTailRowIDs { itemIndex.remove(id: id) }
        } else {
            let ids = Set(liveTailRowIDs)
            items.removeAll { ids.contains($0.id) }
            rebuildIndex()
        }
        if !errorCodes.isEmpty {
            for id in liveTailRowIDs { errorCodes.removeValue(forKey: id) }
        }
        liveTailRowIDs = []
        liveAnswerRowIDs = [:]
        bumpItemsMutationSeq()
    }

    /// Before a committed apply: live rows out, and running output off committed rows so a
    /// result that lands now is not appended to it. `applyLiveTail` restores what is live.
    private func removeLiveTail() {
        removeLiveTailRows()
        if !liveToolOverlayIDs.isEmpty {
            toolOutputStore.clear(itemIDs: liveToolOverlayIDs)
        }
    }

    /// Drop the optimistic prompts that newly committed user entries land.
    ///
    /// A user entry that just landed (above `newestBefore`) replaces the oldest pending prompt
    /// with the same text, as classic history does (`comparableText` folds a committed
    /// `<skill>` block back to `/skill:name`). Entries that only became visible (an older page,
    /// a snapshot's history) and entries typed elsewhere take none, so an unsent prompt stays.
    /// A pending `/command` may land as what the server made of it (a prompt template filled in),
    /// so an entry that no pending text matches takes the oldest of those.
    /// Agent messages and input cards are not prompts.
    private func removeEchoedLocalUserRows(_ newEvents: [TraceEvent], above newestBefore: Int) {
        localUserRowIDs.removeAll { indexForID($0) == nil }
        guard !localUserRowIDs.isEmpty else { return }
        var pending: [(id: String, text: String, hasImages: Bool)] = localUserRowIDs.compactMap { id in
            guard let index = indexForID(id), case .userMessage(_, let text, let images, _, _) = items[index] else { return nil }
            return (id, Self.comparableTimelineUserText(text), !images.isEmpty)
        }
        var taken: Set<String> = []
        // Echoes that show an image, whether inline or as a stored reference. A photo row is a
        // marker plus thumbnails, so its text never matches the materialized echo.
        var imageEchoes = newEvents.reduce(0) { count, event in
            guard event.type == .user, event.origin == nil,
                  let entry = Self.entryNumber(of: event), entry > newestBefore,
                  Self.traceUserEventCarriesImages(event) else { return count }
            return count + 1
        }
        for event in newEvents where event.type == .user && event.origin == nil {
            guard let entry = Self.entryNumber(of: event), entry > newestBefore else { continue }
            let text = Self.comparableTimelineUserText(event.text ?? "")
            guard let match = pending.firstIndex(where: { $0.text == text })
                ?? pending.firstIndex(where: { $0.text.hasPrefix("/") }) else { continue }
            let row = pending.remove(at: match)
            taken.insert(row.id)
            // The echo that lands this row takes its image with it.
            if row.hasImages, imageEchoes > 0 { imageEchoes -= 1 }
        }
        if imageEchoes > 0 {
            for index in pending.indices where imageEchoes > 0 {
                guard pending[index].hasImages else { continue }
                taken.insert(pending[index].id)
                imageEchoes -= 1
            }
        }
        guard !taken.isEmpty else { return }
        items.removeAll { taken.contains($0.id) }
        rebuildIndex()
        localUserRowIDs.removeAll { taken.contains($0) }
        bumpItemsMutationSeq()
    }

    /// Rows only this client holds, which a rebuild from committed events drops: pending
    /// prompts, and rows only classic frames or local actions add (notices, errors, cache
    /// misses, system rows such as a session-ended reason, audio clips). Each comes with
    /// the row it followed, or nil when no committed row followed it (it trails the
    /// conversation and stays at the end).
    private func clientOnlyRows() -> [(row: ChatItem, after: String?)] {
        let pending = Set(localUserRowIDs)
        func mayBeClientOnly(_ item: ChatItem) -> Bool {
            switch item {
            case .notice, .error, .cacheMiss, .systemEvent, .audioClip: true
            case .userMessage(let id, _, _, _, _): pending.contains(id)
            default: false
            }
        }
        guard items.contains(where: mayBeClientOnly) else { return [] }
        // Trace rows carry their event id (a landed answer its live id); a tool result has
        // no row of its own, which does not matter here.
        let committed = Set(loadedTraceEventIDs.lazy.map { self.timelineItemID(for: $0) })
        let lastCommitted = items.lastIndex { committed.contains($0.id) } ?? -1
        var rows: [(row: ChatItem, after: String?)] = []
        for (index, item) in items.enumerated() where mayBeClientOnly(item) && !committed.contains(item.id) {
            rows.append((item, index > lastCommitted || index == 0 ? nil : items[index - 1].id))
        }
        return rows
    }

    @discardableResult
    private func applyTraceEvent(_ event: TraceEvent, dateFormatter: ISO8601DateFormatter, appendOnly: Bool = false) -> String? {
        for lifecycle in event.lifecycleBefore ?? [] {
            applyTraceLifecycleEvent(lifecycle, dateFormatter: dateFormatter)
        }
        let result = applyTraceEventBody(event, dateFormatter: dateFormatter, appendOnly: appendOnly)
        for lifecycle in event.lifecycleAfter ?? [] {
            applyTraceLifecycleEvent(lifecycle, dateFormatter: dateFormatter)
        }
        return result
    }

    private func applyTraceEventBody(_ event: TraceEvent, dateFormatter: ISO8601DateFormatter, appendOnly: Bool) -> String? {
        // Lazy date — only .user and .assistant actually need a parsed timestamp.
        // Avoids ~0.5μs of date parsing for thinking, toolCall, toolResult, system events.
        lazy var date = FastISO8601Parser.parse(event.timestamp, fallback: dateFormatter)

        switch event.type {
        case .user:
            let rawText = event.text ?? ""
            if let origin = event.origin {
                insertItem(.agentMessage(
                    id: event.id,
                    text: rawText,
                    origin: origin,
                    timestamp: date
                ), appendOnly: appendOnly)
                return nil
            }
            // `media` names the message's images in content order (stored references and
            // placeholders for the inline fallback); the text still holds only the fallbacks.
            let (cleanText, images) = UserMessageImageExtractor.images(
                from: rawText,
                media: event.media
            )
            insertItem(.userMessage(
                id: event.id,
                text: cleanText,
                images: images,
                timestamp: date,
                context: event.context ?? []
            ), appendOnly: appendOnly)
            return nil

        case .assistant:
            let text = event.text ?? ""
            // Skip whitespace-only assistant messages. The API often emits
            // a leading "\n\n" text block before thinking/tool content blocks
            // in the same response. These create empty bubbles in the UI.
            guard !StringFastChecks.isEffectivelyEmpty(text) else {
                return nil
            }
            insertItem(.assistantMessage(
                id: event.id,
                text: text,
                timestamp: date
            ), appendOnly: appendOnly)
            return text

        case .thinking:
            let thinking = event.thinking ?? ""
            // Some models (e.g. local GLM) emit a "\n" thinking block before
            // every tool call; a whitespace-only row renders as a blank gap.
            guard !StringFastChecks.isEffectivelyEmpty(thinking) else {
                return nil
            }
            insertItem(.thinking(
                id: event.id,
                preview: thinking,
                hasMore: thinking.utf8.count > ChatItem.maxPreviewLength,
                isDone: true
            ), appendOnly: appendOnly)
            return nil

        case .toolCall:
            let tool = event.tool ?? "unknown"
            let args = event.args ?? [:]
            // Build summary directly without intermediate array allocation.
            var argsSummary = ""
            var isFirst = true
            for (key, value) in args {
                if isFirst { isFirst = false } else { argsSummary += ", " }
                argsSummary += key
                argsSummary += ": "
                argsSummary += value.summary()
            }

            insertItem(.toolCall(
                id: event.id,
                tool: tool,
                argsSummary: ChatItem.preview(argsSummary),
                outputPreview: "",
                outputByteCount: 0,
                isError: false,
                isDone: false
            ), appendOnly: appendOnly)

            // Store structured args for smart rendering
            if let presentation = event.inputPresentation { toolArgsStore.setInputPresentation(presentation, for: event.id) }
            if let presentation = event.outputPresentation { toolArgsStore.setOutputPresentation(presentation, for: event.id) }
            if let display = event.display { toolArgsStore.setDisplay(display, for: event.id) }
            if !args.isEmpty {
                toolArgsStore.set(args, for: event.id)
            }
            if let callSegments = event.callSegments, !callSegments.isEmpty {
                toolSegmentStore.setCallSegments(callSegments, for: event.id)
            }
            return nil

        case .toolResult:
            let output = event.output ?? ""
            let matchId = event.toolCallId ?? event.id
            if let presentation = event.outputPresentation { toolArgsStore.setOutputPresentation(presentation, for: matchId) }
            if let availability = event.outputAvailability { toolArgsStore.setOutputAvailability(availability, for: matchId) }
            if let apps = event.apps { toolDetailsStore.setApps(apps, for: matchId) }
            if let nested = event.nestedCalls {
                toolDetailsStore.setNestedCalls(nested, for: matchId)
            } else if var recorded = toolDetailsStore.nestedCalls(for: matchId),
                      recorded.calls.contains(where: { $0.status == "running" }) {
                // A result without its calls (a stopped script): those still running never
                // finished, as Pi records them.
                for index in recorded.calls.indices where recorded.calls[index].status == "running" {
                    recorded.calls[index].status = "unfinished"
                }
                toolDetailsStore.setNestedCalls(recorded, for: matchId)
            }

            // Ask tool result — convert to user message, skip tool row update.
            if isInteractiveTool(matchId) {
                if let details = event.details {
                    toolDetailsStore.set(details, for: matchId)
                }
                let text = Self.formatAskAnswers(details: event.details)
                updateToolCallDone(id: matchId, isError: event.isError ?? false)
                if !text.isEmpty {
                    let ts = FastISO8601Parser.parse(event.timestamp, fallback: Self.sharedTraceDateFormatter)
                    insertItem(.userMessage(
                        id: Self.askAnswerItemID(toolCallID: matchId),
                        text: text,
                        timestamp: ts
                    ), appendOnly: appendOnly)
                }
                return nil
            }

            let outputByteCount = event.outputTotalBytes ?? event.outputAvailability?.totalBytes ?? output.utf8.count
            if event.outputTruncated == true || event.outputAvailability?.complete == false {
                toolOutputStore.replace(
                    output,
                    for: matchId,
                    previewOnly: true,
                    totalBytes: outputByteCount
                )
            } else {
                toolOutputStore.append(output, to: matchId)
            }
            // Store structured details so catch-up rendering matches streaming.
            if let details = event.details {
                toolDetailsStore.set(details, for: matchId)
            }
            if let resultSegments = event.resultSegments, !resultSegments.isEmpty {
                toolSegmentStore.setResultSegments(resultSegments, for: matchId)
            }
            if appendOnly {
                // During loadSession, skip the equality check, fullOutput
                // retrieval, and outputByteCount lookup — we have the output
                // right here and know its byte count.
                updateToolCallPreviewDirect(
                    id: matchId,
                    output: output,
                    outputByteCount: outputByteCount,
                    isError: event.isError ?? false
                )
            } else {
                updateToolCallPreview(id: matchId, isError: event.isError ?? false)
            }
            updateToolCallDone(id: matchId, isError: event.isError ?? false)
            return nil

        case .system:
            if event.cacheMiss == true {
                // A classic session's live `cache_miss` frame may have added this row before its
                // answer landed through an append: the committed notice takes that row.
                insertItem(
                    .cacheMiss(id: event.id, message: event.text ?? ""),
                    appendOnly: appendOnly && indexForID(event.id) == nil
                )
            } else if let presentation = event.presentation, presentation.kind == "custom" {
                insertItem(.customEvent(
                    id: event.id,
                    message: event.text ?? "",
                    presentation: presentation
                ), appendOnly: appendOnly)
            } else {
                insertItem(.systemEvent(
                    id: event.id,
                    message: event.text ?? ""
                ), appendOnly: appendOnly)
            }
            return nil

        case .compaction:
            let compactionMessage = event.text?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let message = compactionMessage.flatMap { $0.isEmpty ? nil : $0 } ?? "Context compacted"
            // Track the trace compaction ID so that if buffered live WS
            // compaction_start/compaction_end events arrive for the SAME
            // compaction, they upsert this item instead of appending duplicates.
            currentCompactionItemID = event.id
            insertItem(.systemEvent(
                id: event.id,
                message: message
            ), appendOnly: appendOnly)
            return nil

        }
    }

    private func applyTraceLifecycleEvent(
        _ lifecycle: TraceLifecycleEvent,
        dateFormatter: ISO8601DateFormatter
    ) {
        switch lifecycle.event {
        case .agentStart, .agentSettled:
            // agent_end is not the idle boundary (retries may follow). Interrupt
            // unresolved tools on start-of-next-run or authoritative settled.
            closeAllOrphanedTools()

        case .agentEnd, .turnStart, .turnEnd:
            break

        case .toolStart:
            guard let toolCallID = lifecycle.toolCallId else { return }
            if toolStartTimes[toolCallID] == nil, toolElapsedSeconds[toolCallID] == nil {
                toolStartTimes[toolCallID] = FastISO8601Parser.parse(
                    lifecycle.timestamp,
                    fallback: dateFormatter
                )
            }

        case .toolEnd:
            guard let toolCallID = lifecycle.toolCallId else { return }
            if toolElapsedSeconds[toolCallID] == nil,
               let startedAt = toolStartTimes[toolCallID] {
                let endedAt = FastISO8601Parser.parse(lifecycle.timestamp, fallback: dateFormatter)
                toolElapsedSeconds[toolCallID] = max(0, Int(endedAt.timeIntervalSince(startedAt)))
            }
            updateToolCallDone(id: toolCallID, isError: lifecycle.isError ?? false)
        }
    }

    /// Insert item — append-only when IDs are known-new (loadSession full rebuild),
    /// upsert otherwise (incremental append where IDs might already exist).
    private func insertItem(_ item: ChatItem, appendOnly: Bool) {
        if appendOnly {
            items.append(item)
            indexAppend(item)
        } else {
            upsertHistoryItem(item)
        }
    }

    private func upsertHistoryItem(_ item: ChatItem) {
        if let idx = indexForID(item.id) {
            items[idx] = item
        } else {
            items.append(item)
            indexAppend(item)
        }
    }

    /// Cached fallback formatter — lazily initialized, reused across loadSession calls.
    /// The fast parser handles 99%+ of timestamps; the formatter is only used for
    /// non-standard formats, so lazy init avoids paying creation cost every call.
    nonisolated(unsafe) private static let sharedTraceDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func makeTraceDateFormatter() -> ISO8601DateFormatter {
        sharedTraceDateFormatter
    }

    private enum HistoryLoadMode: Equatable {
        case noOp
        case incremental(appendStart: Int)
        case fullRebuild
    }

    private func loadSessionMode(events: [TraceEvent]) -> HistoryLoadMode {
        guard timelineMatchesTrace else { return .fullRebuild }
        guard !loadedTraceEventIDs.isEmpty else { return .fullRebuild }
        guard events.count >= loadedTraceEventIDs.count else { return .fullRebuild }

        for (index, loadedID) in loadedTraceEventIDs.enumerated() {
            guard events[index].id == loadedID,
                  index < loadedTraceEvents.count,
                  events[index] == loadedTraceEvents[index] else {
                return .fullRebuild
            }
        }

        let appendStart = loadedTraceEventIDs.count
        if appendStart == events.count {
            return .noOp
        }

        return .incremental(appendStart: appendStart)
    }

    // MARK: - Process Agent Events

    /// Process a batch of events with a single renderVersion bump.
    /// Use this from the coalescer to avoid per-event SwiftUI diffs.
    ///
    /// Perf note: text/thinking/tool-output deltas are high-frequency. In a
    /// batch, append to local accumulators and upsert affected rows once.
    func processBatch(_ events: [AgentEvent]) {
        // Capture live events for replay if buffering is active.
        // Events are still processed normally below — the buffer is
        // only consumed later by applyTraceWithLiveReplay().
        if liveEventReplayBuffer != nil {
            liveEventReplayBuffer?.events.append(contentsOf: events)
        }

        var hasPendingAssistantUpsert = false
        var hasPendingThinkingUpsert = false
        var didMutate = false

        var pendingAssistantDeltas: [String] = []

        // Keep tool output chunks segmented during accumulation to avoid
        // repeated O(n²) string concatenation in large output bursts.
        var pendingToolOutputChunksByID: [String: [String]] = [:]
        var pendingToolOutputIsError: [String: Bool] = [:]
        var pendingToolOutputOrder: [String] = []
        /// Tracks whether the last output for a tool was a replace (tail preview).
        var pendingToolOutputIsReplace: [String: Bool] = [:]
        var pendingToolOutputIsPreviewOnly: [String: Bool] = [:]
        var pendingToolOutputTotalBytes: [String: Int] = [:]

        func flushPendingUpserts() {
            if hasPendingThinkingUpsert {
                upsertThinking()
                hasPendingThinkingUpsert = false
                didMutate = true
            }

            if hasPendingAssistantUpsert {
                if !pendingAssistantDeltas.isEmpty {
                    assistantBuffer += pendingAssistantDeltas.joined()
                    pendingAssistantDeltas.removeAll(keepingCapacity: true)
                }
                upsertAssistantMessage()
                hasPendingAssistantUpsert = false
                didMutate = true
            }

            if !pendingToolOutputOrder.isEmpty {
                var didMutateToolOutputs = false

                for toolEventId in pendingToolOutputOrder {
                    var outputDidChange: Bool
                    let isReplace = pendingToolOutputIsReplace[toolEventId] ?? false
                    if let chunks = pendingToolOutputChunksByID[toolEventId], !chunks.isEmpty {
                        if isReplace, let lastChunk = chunks.last {
                            // Replace mode: keep only the latest preview snapshot.
                            outputDidChange = toolOutputStore.replace(
                                lastChunk,
                                for: toolEventId,
                                previewOnly: pendingToolOutputIsPreviewOnly[toolEventId] ?? false,
                                totalBytes: pendingToolOutputTotalBytes[toolEventId]
                            )
                        } else {
                            let mergedOutput = chunks.count == 1 ? chunks[0] : chunks.joined()
                            outputDidChange = toolOutputStore.append(mergedOutput, to: toolEventId)
                        }
                    } else {
                        outputDidChange = false
                    }

                    if let availability = toolArgsStore.outputAvailability(for: toolEventId), !availability.complete {
                        outputDidChange = toolOutputStore.replace(toolOutputStore.fullOutput(for: toolEventId), for: toolEventId,
                            previewOnly: true, totalBytes: availability.totalBytes) || outputDidChange
                    }
                    let previewDidChange = updateToolCallPreview(
                        id: toolEventId,
                        isError: pendingToolOutputIsError[toolEventId] ?? false
                    )

                    if outputDidChange || previewDidChange {
                        didMutateToolOutputs = true
                    }
                }
                pendingToolOutputChunksByID.removeAll(keepingCapacity: true)
                pendingToolOutputIsError.removeAll(keepingCapacity: true)
                pendingToolOutputOrder.removeAll(keepingCapacity: true)
                pendingToolOutputIsReplace.removeAll(keepingCapacity: true)
                pendingToolOutputIsPreviewOnly.removeAll(keepingCapacity: true)
                pendingToolOutputTotalBytes.removeAll(keepingCapacity: true)
                if didMutateToolOutputs {
                    didMutate = true
                }
            }
        }

        for event in events {
            if let nested = liveNestedCalls.reduce(event, current: { toolDetailsStore.nestedCalls(for: $0) }) {
                flushPendingUpserts()
                recordNestedPresentation(event)
                if toolDetailsStore.nestedCalls(for: nested.parent) != nested.calls {
                    toolDetailsStore.setNestedCalls(nested.calls, for: nested.parent)
                    didMutate = true
                }
                continue
            }
            switch event {
            case .textDelta(_, let delta, let contentIndex):
                // Text is a structural boundary. Pi streams content blocks in
                // order, so the thinking block before it has ended even though
                // message_end may still be far away.
                if hasPendingThinkingUpsert || currentThinkingID != nil {
                    flushPendingUpserts()
                    finalizeThinking()
                    didMutate = true
                }
                if assistantRunCrosses(contentIndex) {
                    flushPendingUpserts()
                    finalizeAssistantMessage()
                    assistantRunIndexes.removeAll(keepingCapacity: true)
                    didMutate = true
                }
                noteAssistantContentIndex(contentIndex)
                pendingAssistantDeltas.append(delta)
                hasPendingAssistantUpsert = true

            case .thinkingDelta(_, let delta, let contentIndex):
                // Thinking is a structural boundary. Finalize text that arrived
                // before it so later text starts a distinct adjacent run.
                if hasPendingAssistantUpsert || currentAssistantID != nil {
                    flushPendingUpserts()
                    finalizeAssistantMessage()
                    didMutate = true
                }
                // The item's preview holds the whole thinking text; skip no-op rerenders.
                if appendThinkingDelta(delta, contentIndex: contentIndex) {
                    hasPendingThinkingUpsert = true
                }

            case .toolOutput(let payload):
                let toolEventId = payload.toolEventId
                if pendingToolOutputChunksByID[toolEventId] == nil {
                    pendingToolOutputOrder.append(toolEventId)
                }
                pendingToolOutputIsError[toolEventId] = (pendingToolOutputIsError[toolEventId] ?? false) || payload.isError
                if let availability = payload.outputAvailability,
                   toolArgsStore.outputAvailability(for: toolEventId) != availability {
                    toolArgsStore.setOutputAvailability(availability, for: toolEventId)
                    didMutate = true
                }
                if let details = payload.details,
                   toolDetailsStore.details(for: toolEventId) != details {
                    toolDetailsStore.set(details, for: toolEventId)
                    didMutate = true
                }

                if payload.mode == .replace {
                    pendingToolOutputChunksByID[toolEventId] = [payload.output]
                    pendingToolOutputIsReplace[toolEventId] = true
                    pendingToolOutputIsPreviewOnly[toolEventId] = payload.truncated
                    if let totalBytes = payload.totalBytes {
                        pendingToolOutputTotalBytes[toolEventId] = totalBytes
                    } else {
                        pendingToolOutputTotalBytes.removeValue(forKey: toolEventId)
                    }
                } else if pendingToolOutputIsReplace[toolEventId] != true {
                    pendingToolOutputChunksByID[toolEventId, default: []].append(payload.output)
                }

            default:
                flushPendingUpserts()
                if processInternal(event) {
                    didMutate = true
                }
            }
        }

        flushPendingUpserts()
        if didMutate {
            bumpRenderVersion()
            timelineMatchesTrace = false
        }
    }

    /// Process a single event. Bumps renderVersion once.
    func process(_ event: AgentEvent) {
        // Manager-generated setup failures use this single-event path. Capture
        // them alongside streamed batches so a concurrent authoritative trace
        // rebuild cannot erase the only user-visible terminal error.
        if liveEventReplayBuffer != nil {
            liveEventReplayBuffer?.events.append(event)
        }
        _ = processInternal(event)
        bumpRenderVersion()
        timelineMatchesTrace = false
    }

    /// Monotonic counter incremented on every items-array mutation.
    /// Used by `RenderMutationCheckpoint` instead of copying the full array.
    private var itemsMutationSeq: UInt64 = 0

    @inline(__always)
    private func bumpItemsMutationSeq() {
        itemsMutationSeq &+= 1
    }

    /// Lightweight mutation checkpoint that avoids O(n) items-array copies.
    /// Uses a monotonic mutation counter for items changes and byte-counts
    /// for string buffers instead of full string comparisons.
    private struct RenderMutationCheckpoint: Equatable {
        let itemsMutationSeq: UInt64
        let assistantBufferBytes: Int
        let currentAssistantID: String?
        let currentAssistantTimestamp: Date?
        let thinkingBufferBytes: Int
        let currentThinkingID: String?
        let turnInProgress: Bool
        let lastAssistantIDThisTurn: String?
    }

    private func renderMutationCheckpoint() -> RenderMutationCheckpoint {
        .init(
            itemsMutationSeq: itemsMutationSeq,
            assistantBufferBytes: assistantBuffer.utf8.count,
            currentAssistantID: currentAssistantID,
            currentAssistantTimestamp: currentAssistantTimestamp,
            thinkingBufferBytes: thinkingBuffer.utf8.count,
            currentThinkingID: currentThinkingID,
            turnInProgress: turnInProgress,
            lastAssistantIDThisTurn: lastAssistantIDThisTurn
        )
    }
    /// Nested calls skip the top-level row. Record presentation only; their
    /// output belongs to the parent result, not a second store entry.
    private func recordNestedPresentation(_ event: AgentEvent) {
        switch event {
        case .toolStart(_, let id, _, _, _, _, _, let presentation, _),
             .toolUpdate(_, let id, _, _, _, _, _, let presentation, _),
             .toolEnd(_, let id, _, _, _, _, let presentation, _, _):
            if let presentation { toolArgsStore.setOutputPresentation(presentation, for: id) }
        default: break
        }
    }

    private func processInternal(_ event: AgentEvent) -> Bool {
        if let nested = liveNestedCalls.reduce(event, current: { toolDetailsStore.nestedCalls(for: $0) }) {
            recordNestedPresentation(event)
            guard toolDetailsStore.nestedCalls(for: nested.parent) != nested.calls else { return false }
            toolDetailsStore.setNestedCalls(nested.calls, for: nested.parent)
            return true
        }
        switch event {
        case .agentStart:
            let before = renderMutationCheckpoint()
            finalizeAssistantMessage()
            finalizeThinking()
            closeAllOrphanedTools()
            clearTurnBuffers()
            turnInProgress = true
            return renderMutationCheckpoint() != before

        case .agentEnd:
            // Close one low-level Pi run. Retries may follow, so do not treat
            // unresolved tools as interrupted until agent_settled (or an explicit
            // terminal finalize). Otherwise a busy mirrored session can show
            // in-progress tools as Interrupted.
            let before = renderMutationCheckpoint()
            turnInProgress = false
            lastAssistantIDThisTurn = nil
            finalizeAssistantMessage()
            finalizeThinking()
            return renderMutationCheckpoint() != before

        case .agentSettled:
            let before = renderMutationCheckpoint()
            turnInProgress = false
            lastAssistantIDThisTurn = nil
            finalizeAssistantMessage()
            finalizeThinking()
            closeAllOrphanedTools()
            return renderMutationCheckpoint() != before

        case .textDelta(_, let delta, let contentIndex):
            finalizeThinking()
            let crossedBoundary = assistantRunCrosses(contentIndex)
            if crossedBoundary {
                finalizeAssistantMessage()
                assistantRunIndexes.removeAll(keepingCapacity: true)
            }
            noteAssistantContentIndex(contentIndex)
            assistantBuffer += delta
            upsertAssistantMessage()
            return true

        case .thinkingDelta(_, let delta, let contentIndex):
            let before = renderMutationCheckpoint()
            finalizeAssistantMessage()
            if appendThinkingDelta(delta, contentIndex: contentIndex) {
                upsertThinking()
                return true
            }
            return renderMutationCheckpoint() != before

        case .messageEnd(_, let content, let assistantContent, _):
            let before = renderMutationCheckpoint()
            handleMessageEnd(content, assistantContent: assistantContent)
            return renderMutationCheckpoint() != before

        case .cacheMiss(_, let id, let message):
            return upsertLiveWarningRow(.cacheMiss(id: id, message: message), id: id)

        case .notice(_, let id, let message):
            return upsertLiveWarningRow(.notice(id: id, message: message), id: id)

        case .customCard(_, let id, let text, let presentation):
            return upsertCustomCard(id: id, message: text, presentation: presentation)

        case .toolStart(_, let toolEventId, let tool, let args, let callSegments, let inputPresentation, let display, let outputPresentation, _):
            let metadataChanged = (inputPresentation != nil && toolArgsStore.inputPresentation(for: toolEventId) != inputPresentation)
                || (display != nil && toolArgsStore.display(for: toolEventId) != display)
                || (outputPresentation != nil && toolArgsStore.outputPresentation(for: toolEventId) != outputPresentation)
            if let display { toolArgsStore.setDisplay(display, for: toolEventId) }
            if let inputPresentation { toolArgsStore.setInputPresentation(inputPresentation, for: toolEventId) }
            if let outputPresentation { toolArgsStore.setOutputPresentation(outputPresentation, for: toolEventId) }
            let startChanged = handleToolStart(
                toolEventId: toolEventId,
                tool: tool,
                args: args,
                callSegments: callSegments,
                startsExecution: true
            )
            return metadataChanged || startChanged

        case .toolUpdate(_, let toolEventId, let tool, let args, let callSegments, let inputPresentation, let display, let outputPresentation, _):
            let metadataChanged = (inputPresentation != nil && toolArgsStore.inputPresentation(for: toolEventId) != inputPresentation)
                || (display != nil && toolArgsStore.display(for: toolEventId) != display)
                || (outputPresentation != nil && toolArgsStore.outputPresentation(for: toolEventId) != outputPresentation)
            if let display { toolArgsStore.setDisplay(display, for: toolEventId) }
            if let inputPresentation { toolArgsStore.setInputPresentation(inputPresentation, for: toolEventId) }
            if let outputPresentation { toolArgsStore.setOutputPresentation(outputPresentation, for: toolEventId) }
            let startChanged = handleToolStart(
                toolEventId: toolEventId,
                tool: tool,
                args: args,
                callSegments: callSegments,
                startsExecution: false
            )
            return metadataChanged || startChanged

        case .toolOutput(let payload):
            let previousAvailability = toolArgsStore.outputAvailability(for: payload.toolEventId)
            if let availability = payload.outputAvailability { toolArgsStore.setOutputAvailability(availability, for: payload.toolEventId) }
            var outputDidChange: Bool
            if payload.mode == .replace {
                outputDidChange = toolOutputStore.replace(
                    payload.output,
                    for: payload.toolEventId,
                    previewOnly: payload.truncated,
                    totalBytes: payload.totalBytes
                )
            } else {
                outputDidChange = toolOutputStore.append(payload.output, to: payload.toolEventId)
            }
            if let availability = payload.outputAvailability, !availability.complete {
                outputDidChange = toolOutputStore.replace(toolOutputStore.fullOutput(for: payload.toolEventId), for: payload.toolEventId,
                    previewOnly: true, totalBytes: availability.totalBytes) || outputDidChange
            }
            let previousDetails = toolDetailsStore.details(for: payload.toolEventId)
            if let details = payload.details {
                toolDetailsStore.set(details, for: payload.toolEventId)
            }
            let previewDidChange = updateToolCallPreview(id: payload.toolEventId, isError: payload.isError)
            return outputDidChange || previewDidChange || toolDetailsStore.details(for: payload.toolEventId) != previousDetails
                || toolArgsStore.outputAvailability(for: payload.toolEventId) != previousAvailability

        case .toolEnd(_, let toolEventId, let details, let isError, let resultSegments, let nestedCalls, let outputPresentation, let outputAvailability, _):
            let factsChanged = (outputPresentation != nil && toolArgsStore.outputPresentation(for: toolEventId) != outputPresentation)
                || (outputAvailability != nil && toolArgsStore.outputAvailability(for: toolEventId) != outputAvailability)
            if let outputPresentation { toolArgsStore.setOutputPresentation(outputPresentation, for: toolEventId) }
            if let outputAvailability {
                if outputAvailability != toolArgsStore.outputAvailability(for: toolEventId), !outputAvailability.complete {
                    toolOutputStore.replace(toolOutputStore.fullOutput(for: toolEventId), for: toolEventId,
                                            previewOnly: true, totalBytes: outputAvailability.totalBytes)
                }
                toolArgsStore.setOutputAvailability(outputAvailability, for: toolEventId)
            }
            let callsChanged = nestedCalls != nil && toolDetailsStore.nestedCalls(for: toolEventId) != nestedCalls
            if let nestedCalls { toolDetailsStore.setNestedCalls(nestedCalls, for: toolEventId) }
            else if var recorded = toolDetailsStore.nestedCalls(for: toolEventId) {
                recorded.complete = liveNestedCalls.recordedAllCalls(for: toolEventId)
                toolDetailsStore.setNestedCalls(recorded, for: toolEventId)
            }
            let endChanged = handleToolEnd(toolEventId: toolEventId, details: details, isError: isError, resultSegments: resultSegments)
            return factsChanged || callsChanged || endChanged

        case .sessionEnded(_, let reason):
            let before = renderMutationCheckpoint()
            // A forced termination may not produce Pi agent_end. Preserve real
            // output, but stop unresolved rows in a distinct interrupted state.
            turnInProgress = false
            lastAssistantIDThisTurn = nil
            finalizeAssistantMessage()
            finalizeThinking()
            closeAllOrphanedTools()
            items.append(.systemEvent(id: UUID().uuidString, message: "Session ended: \(reason)"))
            return renderMutationCheckpoint() != before

        case .error(_, let message, let code):
            let normalized = UserFacingErrorText.normalize(message)
            let itemID = UUID().uuidString
            // A code inside the error's own text (a provider's error body) is more specific than the host's.
            if let code = UserFacingErrorText.code(in: message) ?? code {
                errorCodes[itemID] = code
            }
            items.append(.error(id: itemID, message: normalized))
            retryMergeCandidate = (itemID: itemID, message: normalized)
            return true

        case .compactionStart(_, let reason):
            return handleCompactionStart(reason: reason)

        case .compactionAbandoned:
            return removeOptimisticCompactionRow()

        case .compactionEnd(_, let aborted, let willRetry, let summary, let tokensBefore, let errorMessage):
            return handleCompactionEnd(
                aborted: aborted,
                willRetry: willRetry,
                summary: summary,
                tokensBefore: tokensBefore,
                errorMessage: errorMessage
            )

        case .retryStart(_, let attempt, let maxAttempts, _, let errorMessage):
            return handleRetryStart(
                attempt: attempt,
                maxAttempts: maxAttempts,
                errorMessage: UserFacingErrorText.normalize(errorMessage)
            )

        case .retryEnd(_, let success, _, let finalError):
            if !success, let err = finalError {
                items.append(.error(id: UUID().uuidString, message: "Retry failed: \(UserFacingErrorText.normalize(err))"))
                return true
            }
            return false

        case .commandResult(_, let command, _, let success, _, let error):
            return handleCommandResult(command: command, success: success, error: error)
        }
    }

    // MARK: - Event Handlers (extracted from processInternal)

    private func handleToolStart(toolEventId: String, tool: String, args: [String: JSONValue], callSegments: [StyledSegment]?, startsExecution: Bool) -> Bool {
        let before = renderMutationCheckpoint()
        let beforeExpandedItemIDs = expandedItemIDs
        let previousArgsRevision = toolArgsStore.argsRevision(for: toolEventId)
        let previousCallSegments = toolSegmentStore.callSegments(for: toolEventId)
        let existingToolState: (isError: Bool, isDone: Bool)?
        if let idx = indexForID(toolEventId),
           case .toolCall(_, _, _, _, _, let isError, let isDone) = items[idx] {
            // Interruption is inferred from a run boundary, not reported by Pi.
            // A first-connect ring replay over a fresh trace re-delivers the
            // running turn's agent_start before its tool_start; the start is
            // authoritative evidence that this call is still executing.
            if startsExecution, isDone, interruptedToolIDs.remove(toolEventId) != nil {
                existingToolState = (false, false)
            } else {
                existingToolState = (isError, isDone)
            }
        } else {
            existingToolState = nil
        }
        finalizeAssistantMessage()
        // A streamed tool call can take minutes to finish its arguments before
        // message_end. The preceding thinking block is complete now; leaving
        // it live keeps the fixed-height plain-text streaming bubble on screen.
        // A replayed event for a completed tool is not a new block boundary.
        if existingToolState?.isDone != true {
            finalizeThinking()
        }
        // Record start time only once real execution begins. Streaming
        // tool_update previews should not start the elapsed timer. A duplicate
        // start for a completed call is stale replay and must not restart timing.
        if startsExecution,
           existingToolState?.isDone != true,
           toolStartTimes[toolEventId] == nil {
            toolStartTimes[toolEventId] = Date()
        }
        let argsSummary = args.map { "\($0.key): \($0.value.summary())" }
            .joined(separator: ", ")
        let fullOutput = toolOutput(for: toolEventId)
        let outputPreview = ChatItem.preview(fullOutput)
        let outputByteCount = toolOutputStore.outputByteCount(for: toolEventId)

        if let idx = indexForID(toolEventId),
           let existingToolState {
            // Tool call IDs are unique. Replay/reconnect may deliver a duplicate
            // start, but terminal state is monotonic and must not regress.
            let newItem = TimelineTurnAssembler.makeToolCallItem(
                id: toolEventId,
                tool: tool,
                argsSummary: argsSummary,
                outputPreview: outputPreview,
                outputByteCount: outputByteCount,
                isError: existingToolState.isError,
                isDone: existingToolState.isDone
            )
            if items[idx] != newItem {
                items[idx] = newItem
                bumpItemsMutationSeq()
            }
        } else {
            let toolItem = TimelineTurnAssembler.makeToolCallItem(
                id: toolEventId,
                tool: tool,
                argsSummary: argsSummary,
                outputPreview: outputPreview,
                outputByteCount: outputByteCount,
                isError: false,
                isDone: false
            )
            if let existingIndex = indexForID(toolEventId) {
                items[existingIndex] = toolItem
                bumpItemsMutationSeq()
            } else {
                items.append(toolItem)
                indexAppend(toolItem)
                bumpItemsMutationSeq()
            }
        }
        if !args.isEmpty {
            if startsExecution {
                toolArgsStore.set(args, for: toolEventId)
            } else {
                toolArgsStore.setPreview(args, for: toolEventId)
            }
        }
        if let callSegments, !callSegments.isEmpty {
            toolSegmentStore.setCallSegments(callSegments, for: toolEventId)
        }
        if extensionToolsExpanded == true, !isInteractiveTool(toolEventId) {
            expandedItemIDs.insert(toolEventId)
        }
        return renderMutationCheckpoint() != before ||
            expandedItemIDs != beforeExpandedItemIDs ||
            toolArgsStore.argsRevision(for: toolEventId) != previousArgsRevision ||
            toolSegmentStore.callSegments(for: toolEventId) != previousCallSegments
    }

    private func handleToolEnd(toolEventId: String, details: JSONValue?, isError: Bool, resultSegments: [StyledSegment]?) -> Bool {
        // Settlement consumes the resolved interaction fact, including the
        // centralized old-server compatibility facts. The answer ID stays stable.
        if isInteractiveTool(toolEventId) {
            // Freeze elapsed time and mark tool row done (with empty output).
            if toolElapsedSeconds[toolEventId] == nil,
               let startedAt = toolStartTimes[toolEventId] {
                toolElapsedSeconds[toolEventId] = max(0, Int(Date().timeIntervalSince(startedAt)))
            }
            if let details {
                toolDetailsStore.set(details, for: toolEventId)
            }
            // Clear any leaked output so the tool row doesn't show raw text.
            toolOutputStore.clear(itemIDs: [toolEventId])
            if let idx = indexForID(toolEventId),
               case .toolCall(let id, let tool, let argsSummary, _, _, _, _) = items[idx] {
                items[idx] = .toolCall(
                    id: id, tool: tool, argsSummary: argsSummary,
                    outputPreview: "", outputByteCount: 0,
                    isError: isError, isDone: true
                )
                bumpItemsMutationSeq()
            } else {
                updateToolCallDone(id: toolEventId, isError: isError)
            }

            let answerId = Self.askAnswerItemID(toolCallID: toolEventId)
            let text = Self.formatAskAnswers(details: details)
            // Only inject user message if not already present (reconnect dedup).
            if !text.isEmpty, indexForID(answerId) == nil {
                let item = ChatItem.userMessage(
                    id: answerId,
                    text: text,
                    timestamp: Date()
                )
                items.append(item)
                indexAppend(item)
                bumpItemsMutationSeq()
            }
            return true
        }

        let before = renderMutationCheckpoint()
        let previousDetails = toolDetailsStore.details(for: toolEventId)
        let previousResultSegments = toolSegmentStore.resultSegments(for: toolEventId)
        // Freeze elapsed seconds so the value doesn't drift on later reconfigurations.
        if toolElapsedSeconds[toolEventId] == nil,
           let startedAt = toolStartTimes[toolEventId] {
            toolElapsedSeconds[toolEventId] = max(0, Int(Date().timeIntervalSince(startedAt)))
        }
        if let details {
            toolDetailsStore.set(details, for: toolEventId)
        }
        if let resultSegments, !resultSegments.isEmpty {
            toolSegmentStore.setResultSegments(resultSegments, for: toolEventId)
        }
        updateToolCallDone(id: toolEventId, isError: isError)
        return renderMutationCheckpoint() != before ||
            toolDetailsStore.details(for: toolEventId) != previousDetails ||
            toolSegmentStore.resultSegments(for: toolEventId) != previousResultSegments
    }

    private func handleRetryStart(attempt: Int, maxAttempts: Int, errorMessage: String) -> Bool {
        let retryMessage = "Retrying (\(attempt)/\(maxAttempts)): \(errorMessage)"
        defer { retryMergeCandidate = nil }

        if let candidate = retryMergeCandidate,
           let lastIndex = items.indices.last,
           items[lastIndex].id == candidate.itemID,
           case .error(let id, _) = items[lastIndex],
           candidate.message == errorMessage {
            items[lastIndex] = .error(id: id, message: retryMessage)
            bumpItemsMutationSeq()
            return true
        }

        items.append(.error(id: UUID().uuidString, message: retryMessage))
        return true
    }

    // Compaction
    //
    // compactionStart + compactionEnd are collapsed into a single timeline
    // item per compaction cycle. compactionStart creates (or reuses) an item
    // with a tracked `currentCompactionItemID`; compactionEnd replaces it
    // in-place with the final message.
    //
    // When `loadSession` processes a `.compaction` trace event, it sets
    // `currentCompactionItemID` to the trace event's ID. If buffered live
    // WS events for the same compaction arrive afterward, they upsert the
    // trace-derived item instead of appending duplicates.

    private func handleCompactionStart(reason: String?) -> Bool {
        let label = reason == "overflow" ? String(localized: "Context overflow — compacting...") : String(localized: "Compacting context...")
        let id = optimisticCompactionRowID ?? currentCompactionItemID ?? UUID().uuidString
        currentCompactionItemID = id
        optimisticCompactionRowID = id
        let item = ChatItem.systemEvent(id: id, message: label)
        if let idx = indexForID(id) {
            items[idx] = item
        } else {
            items.append(item)
            indexAppend(item)
        }
        return true
    }

    private func handleCompactionEnd(
        aborted: Bool,
        willRetry: Bool,
        summary: String?,
        tokensBefore: Int?,
        errorMessage: String?
    ) -> Bool {
        let message: String
        let cleanedError = errorMessage.map { UserFacingErrorText.normalize($0) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if aborted {
            message = String(localized: "Compaction cancelled")
        } else if let cleanedError, !cleanedError.isEmpty {
            message = "Compaction failed: \(cleanedError)"
        } else if willRetry {
            message = String(localized: "Context compacted — retrying...")
        } else {
            let tokenBadge = (tokensBefore ?? 0) > 0 ? " (\(SessionFormatting.tokenCountDecimal(tokensBefore ?? 0)) tokens)" : ""
            let cleanedSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            message = if let cleanedSummary, !cleanedSummary.isEmpty {
                "Context compacted\(tokenBadge): \(cleanedSummary)"
            } else {
                "Context compacted\(tokenBadge)"
            }
        }
        let id = currentCompactionItemID ?? UUID().uuidString
        let item = ChatItem.systemEvent(id: id, message: message)
        if let idx = indexForID(id) {
            items[idx] = item
        } else {
            items.append(item)
            indexAppend(item)
        }
        currentCompactionItemID = nil
        optimisticCompactionRowID = nil
        return true
    }

    // RPC results — model changes get a system event, others are silent
    private func handleCommandResult(command: String, success: Bool, error: String?) -> Bool {
        switch TimelineClientRow.commandResult(command: command, success: success, error: error) {
        case .error(let message):
            items.append(.error(id: UUID().uuidString, message: message))
            return true
        case .system(let message):
            items.append(.systemEvent(id: UUID().uuidString, message: message))
            return true
        case .notice, nil:
            return false
        }
    }

    // MARK: - User Message (from local prompt)

    /// Same projection used for optimistic rows and trace rows during orphan reload.
    private static func comparableTimelineUserText(_ text: String) -> String {
        UserMessageTextProjection.comparableText(
            UserMessageImageExtractor.extractImagesFromText(text).0
        )
    }

    /// The timeline already holds a row with this id (a trace entry id, for example).
    func hasItem(id: String) -> Bool {
        indexForID(id) != nil
    }

    /// The matching user row is still the open turn: nothing assistant, thinking,
    /// or tool-shaped has followed it. A historical match after a model reply is
    /// not open, so a later identical steer can still paint once.
    func hasOpenUserTurn(matching text: String) -> Bool {
        let comparable = UserMessageTextProjection.comparableText(text)
        guard let matchIndex = items.lastIndex(where: { item in
            guard case .userMessage(_, let existingText, _, _, _) = item else { return false }
            let existing = UserMessageTextProjection.comparableText(existingText)
            return comparable.isEmpty ? existing.isEmpty : existing == comparable
        }) else {
            return false
        }
        return !items[(matchIndex + 1)...].contains { item in
            switch item {
            case .assistantMessage, .thinking, .toolCall:
                return true
            default:
                return false
            }
        }
    }

    /// The latest composer photo row is the echo even when the server text
    /// has materialized paths or rewritten prose the composer never stored.
    func hasLatestImageUserMessage(matchingEcho text: String) -> Bool {
        guard let last = items.reversed().lazy.compactMap({ item -> (String, [ImageAttachment])? in
            guard case .userMessage(_, let existingText, let images, _, _) = item else { return nil }
            return (existingText, images)
        }).first, !last.1.isEmpty else {
            return false
        }
        let echoVisible = UserMessageTextProjection.visibleText(from: text)
        let localVisible = UserMessageTextProjection.visibleText(from: last.0)
        if echoVisible == localVisible { return true }
        let echoCarriesImages = !UserMessageTextProjection.attachmentPaths(from: text).isEmpty
            || Self.traceUserEventCarriesImages(text)
        return echoCarriesImages
    }

    private static func traceUserEventCarriesImages(_ event: TraceEvent) -> Bool {
        if let media = event.media, !media.isEmpty { return true }
        return traceUserEventCarriesImages(event.text ?? "")
    }

    private static func traceUserEventCarriesImages(_ text: String) -> Bool {
        text.contains("data:image/")
            || !UserMessageTextProjection.attachmentPaths(from: text).isEmpty
    }

    /// Live custom card. Same id as the history row, so a later trace load replaces it.
    @discardableResult
    private func upsertCustomCard(id: String, message: String, presentation: TraceEventPresentation) -> Bool {
        let item = ChatItem.customEvent(id: id, message: message, presentation: presentation)
        let before = renderMutationCheckpoint()
        if let index = indexForID(id) {
            items[index] = item
        } else {
            items.append(item)
            indexAppend(item)
        }
        bumpItemsMutationSeq()
        return renderMutationCheckpoint() != before
    }

    /// Live agent message. Keyed by its entry id, so a replayed `message_end` or a
    /// later trace load lands on the same row.
    func appendAgentMessage(id: String, text: String, origin: MessageOrigin) {
        guard indexForID(id) == nil else { return }
        let item = ChatItem.agentMessage(id: id, text: text, origin: origin, timestamp: Date())
        items.append(item)
        indexAppend(item)
        bumpRenderVersion()
        timelineMatchesTrace = false
    }

    @discardableResult
    func appendUserMessage(
        _ text: String,
        images: [ImageAttachment] = [],
        context: [PromptContextItem] = []
    ) -> String {
        let id = UUID().uuidString
        localUserRowIDs.append(id)
        items.append(.userMessage(
            id: id,
            text: text,
            images: images,
            timestamp: Date(),
            context: context
        ))
        bumpRenderVersion()
        timelineMatchesTrace = false
        return id
    }

    /// Remove a specific item by ID (e.g., retract optimistic user message on send failure).
    func removeItem(id: String) {
        // Removing a row below messageRegionStart shifts every later index
        // (including the first live row) one position left. Keep the adoption
        // region boundary aligned with the same rows so message_end
        // reconciliation still sees the first live row.
        let removedBelowRegion = items.indices.lazy
            .filter { self.items[$0].id == id && $0 < self.messageRegionStart }
            .count
        if removedBelowRegion > 0 {
            messageRegionStart -= removedBelowRegion
        }
        items.removeAll { $0.id == id }
        errorCodes.removeValue(forKey: id)
        itemIndex.remove(id: id)
        rebuildIndex()
        bumpRenderVersion()
        timelineMatchesTrace = false
    }

    // MARK: - Client Rows (attached durable sessions)

    /// Show a row no conversation entry or document carries. The replica path calls this
    /// directly, not through the coalescer; rebuilds from the replica keep these rows
    /// (`clientOnlyRows`). A notice with an id it already shows is updated in place.
    func appendClientRow(_ row: TimelineClientRow) {
        switch row {
        case .notice(let id, let message):
            guard upsertLiveWarningRow(.notice(id: id, message: message), id: id) else { return }
        case .error(let message):
            let item = ChatItem.error(id: UUID().uuidString, message: message)
            items.append(item)
            indexAppend(item)
        case .system(let message):
            let item = ChatItem.systemEvent(id: UUID().uuidString, message: message)
            items.append(item)
            indexAppend(item)
        }
        bumpItemsMutationSeq()
        bumpRenderVersion()
    }

    // MARK: - System Events (from local actions)

    /// Append a system event directly (not from the agent event pipeline).
    /// Used for local-only events like a reconnect notice or a fork confirmation.
    func appendSystemEvent(_ message: String) {
        items.append(.systemEvent(id: UUID().uuidString, message: message))
        bumpRenderVersion()
        timelineMatchesTrace = false
    }

    // periphery:ignore - used by OppiTests via @testable import
    /// Append a locally generated audio clip to the timeline.
    func appendAudioClip(title: String, fileURL: URL) {
        let item = ChatItem.audioClip(
            id: UUID().uuidString,
            title: title,
            fileURL: fileURL,
            timestamp: Date()
        )
        items.append(item)
        indexAppend(item)
        bumpRenderVersion()
        timelineMatchesTrace = false
    }

    // MARK: - Private

    private func clearTurnBuffers() {
        assistantBuffer = ""
        thinkingBuffer = ""
        currentAssistantID = nil
        currentAssistantContentIndex = nil
        currentAssistantTimestamp = nil
        currentThinkingID = nil
        currentThinkingContentIndex = nil
        turnInProgress = false
        lastAssistantIDThisTurn = nil
        assistantIDsThisMessage.removeAll(keepingCapacity: false)
        thinkingIDsThisMessage.removeAll(keepingCapacity: false)
        assistantRunIndexes.removeAll(keepingCapacity: false)
    }

    private func handleMessageEnd(
        _ content: String,
        assistantContent: [AssistantMessageContentPart]?
    ) {
        defer {
            rememberCacheMissAnchor(from: assistantContent)
            clearCurrentAssistantMessageTracking()
        }
        if let assistantContent {
            if assistantContent.contains(where: { $0.id != nil }) {
                reconcileCanonicalAssistantContent(assistantContent)
            } else {
                reconcileAssistantContent(assistantContent)
            }
            return
        }

        // Compatibility with servers that send only one aggregate assistant row.
        finalizeThinking()
        guard !content.isEmpty else {
            finalizeAssistantMessage()
            return
        }

        if shouldSuppressDuplicateMessageEnd(content) {
            finalizeAssistantMessage()
            return
        }

        if currentAssistantID == nil, let latestID = latestAssistantItemID() {
            let item = TimelineTurnAssembler.makeAssistantItem(
                id: latestID,
                text: content,
                timestamp: Date()
            )
            if let idx = indexForID(latestID) {
                items[idx] = item
                bumpItemsMutationSeq()
            }
        } else {
            assistantBuffer = content
            upsertAssistantMessage()
        }
        finalizeAssistantMessage()
    }

    /// Prefer this message's own rows, never the latest assistant in the whole
    /// timeline. After a trace rebuild the last assistant is often a later
    /// message, and that is the placement bug the cache-miss replay test covers.
    private func rememberCacheMissAnchor(from parts: [AssistantMessageContentPart]?) {
        var knownIDs = Set(assistantIDsThisMessage)
        knownIDs.formUnion(thinkingIDsThisMessage)
        if let currentAssistantID {
            knownIDs.insert(currentAssistantID)
        }
        if let parts {
            for part in parts {
                if let id = part.id {
                    knownIDs.insert(id)
                }
                if let toolCallId = part.toolCallId {
                    knownIDs.insert(toolCallId)
                }
            }
        }
        lastMessageEndAnchorID = items.reversed().first { knownIDs.contains($0.id) }?.id
    }

    private func reconcileCanonicalAssistantContent(_ parts: [AssistantMessageContentPart]) {
        finalizeAssistantMessage()
        finalizeThinking()

        var leftoverAssistant = liveProvisionalRowIDs(assistant: true)
        var leftoverThinking = liveProvisionalRowIDs(assistant: false)
        var previousID: String?

        for part in parts {
            switch part.kind {
            case "text":
                guard let text = part.content,
                      !StringFastChecks.isEffectivelyEmpty(text) else { continue }
                previousID = upsertCanonicalText(
                    text: text,
                    canonicalID: part.id,
                    leftover: &leftoverAssistant,
                    after: previousID
                ) ?? previousID

            case "thinking":
                guard let thinking = part.content,
                      !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                previousID = upsertCanonicalThinking(
                    thinking: thinking,
                    canonicalID: part.id,
                    leftover: &leftoverThinking,
                    after: previousID
                ) ?? previousID

            case "tool":
                if let toolCallId = part.toolCallId, indexForID(toolCallId) != nil {
                    previousID = toolCallId
                }

            default:
                continue
            }
        }

        for leftoverID in leftoverAssistant + leftoverThinking {
            if indexForID(leftoverID) != nil {
                removeItem(id: leftoverID)
            }
        }

        rebuildLiveCanonicalMessageOrder(from: parts)

        lastAssistantIDThisTurn = items.reversed().first(where: { item in
            if case .assistantMessage = item { return true }
            return false
        })?.id
    }

    /// Rebuild this message's live rows into `assistantContent` order.
    ///
    /// Canonical upsert rekeys and inserts in place; recovered thinking therefore
    /// lands after already-streamed text. Identity stays with that machinery.
    /// This splice only reorders live participants so the timeline matches JSONL.
    ///
    /// `messageRegionStart` is an adoption lower bound, not an insert index — a
    /// user prompt can sit in the live region ahead of this message. Anchor at
    /// the earliest participating live row, or leave items unchanged when none
    /// exist. Historical rows below the bound are never moved.
    private func rebuildLiveCanonicalMessageOrder(from parts: [AssistantMessageContentPart]) {
        var orderedLiveIDs: [String] = []
        var seen: Set<String> = []
        for part in parts {
            let partID: String?
            switch part.kind {
            case "text":
                guard let text = part.content,
                      !StringFastChecks.isEffectivelyEmpty(text) else { continue }
                partID = part.id
            case "thinking":
                guard let thinking = part.content,
                      !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                partID = part.id
            case "tool":
                partID = part.toolCallId
            default:
                continue
            }
            guard let partID, seen.insert(partID).inserted, let idx = indexForID(partID) else {
                continue
            }
            guard idx >= messageRegionStart else { continue }
            orderedLiveIDs.append(partID)
        }
        guard orderedLiveIDs.count >= 2 else { return }

        var insertionIndex = items.endIndex
        var orderedItems: [ChatItem] = []
        orderedItems.reserveCapacity(orderedLiveIDs.count)
        for id in orderedLiveIDs {
            guard let idx = indexForID(id) else { return }
            insertionIndex = min(insertionIndex, idx)
            orderedItems.append(items[idx])
        }
        guard orderedItems.count == orderedLiveIDs.count else { return }

        let removalIDs = Set(orderedLiveIDs)
        items.removeAll { removalIDs.contains($0.id) }
        items.insert(contentsOf: orderedItems, at: min(insertionIndex, items.endIndex))
        rebuildIndex()
        bumpItemsMutationSeq()
    }

    private func upsertCanonicalText(
        text: String,
        canonicalID: String?,
        leftover: inout [String],
        after previousID: String?
    ) -> String? {
        guard let canonicalID else { return nil }
        if let idx = indexForID(canonicalID) {
            let timestamp: Date
            if case .assistantMessage(_, _, let existing) = items[idx] {
                timestamp = existing
            } else {
                timestamp = Date()
            }
            items[idx] = TimelineTurnAssembler.makeAssistantItem(
                id: canonicalID,
                text: text,
                timestamp: timestamp
            )
            leftover.removeAll { $0 == canonicalID }
            bumpItemsMutationSeq()
            return canonicalID
        }

        if let provisionalID = leftover.first, indexForID(provisionalID) != nil {
            leftover.removeFirst()
            rekeyItem(from: provisionalID, to: canonicalID)
            if let idx = indexForID(canonicalID) {
                let timestamp: Date
                if case .assistantMessage(_, _, let existing) = items[idx] {
                    timestamp = existing
                } else {
                    timestamp = Date()
                }
                items[idx] = TimelineTurnAssembler.makeAssistantItem(
                    id: canonicalID,
                    text: text,
                    timestamp: timestamp
                )
                bumpItemsMutationSeq()
            }
            return canonicalID
        }

        insertCanonicalItem(
            TimelineTurnAssembler.makeAssistantItem(id: canonicalID, text: text, timestamp: Date()),
            after: previousID
        )
        return canonicalID
    }

    private func upsertCanonicalThinking(
        thinking: String,
        canonicalID: String?,
        leftover: inout [String],
        after previousID: String?
    ) -> String? {
        guard let canonicalID else { return nil }
        let item = TimelineTurnAssembler.makeThinkingItem(
            id: canonicalID,
            preview: thinking,
            hasMore: thinking.utf8.count > ChatItem.maxPreviewLength,
            isDone: true
        )
        if indexForID(canonicalID) != nil {
            if let idx = indexForID(canonicalID) {
                items[idx] = item
            }
            leftover.removeAll { $0 == canonicalID }
            bumpItemsMutationSeq()
            return canonicalID
        }
        if let provisionalID = leftover.first, indexForID(provisionalID) != nil {
            leftover.removeFirst()
            rekeyItem(from: provisionalID, to: canonicalID)
            if let idx = indexForID(canonicalID) {
                items[idx] = item
                bumpItemsMutationSeq()
            }
            return canonicalID
        }
        insertCanonicalItem(item, after: previousID)
        return canonicalID
    }

    /// Streaming rows for the current message, including live-region rows that
    /// were never registered in the per-message ID arrays. Busy re-entry and
    /// catch-up replay can deliver deltas without `agentStart`, so those arrays
    /// stay empty; exact-ID upsert still has to rekey or remove those rows.
    private func liveProvisionalRowIDs(assistant: Bool) -> [String] {
        var ids = assistant ? assistantIDsThisMessage : thinkingIDsThisMessage
        guard messageRegionStart < items.count else { return ids }
        var seen = Set(ids)
        for item in items[messageRegionStart...] {
            let rowID: String?
            switch item {
            case .assistantMessage(let id, _, _) where assistant:
                rowID = id
            case .thinking(let id, _, _, _) where !assistant:
                rowID = id
            default:
                rowID = nil
            }
            if let rowID, seen.insert(rowID).inserted {
                ids.append(rowID)
            }
        }
        return ids
    }

    private func rekeyItem(from oldID: String, to newID: String) {
        guard oldID != newID, let idx = indexForID(oldID) else { return }
        items[idx] = items[idx].replacingID(newID)
        itemIndex.remove(id: oldID)
        if expandedItemIDs.remove(oldID) != nil {
            expandedItemIDs.insert(newID)
        }
        if currentAssistantID == oldID { currentAssistantID = newID }
        if currentThinkingID == oldID { currentThinkingID = newID }
        if lastAssistantIDThisTurn == oldID { lastAssistantIDThisTurn = newID }
        if lastMessageEndAnchorID == oldID { lastMessageEndAnchorID = newID }
        rebuildIndex()
        bumpItemsMutationSeq()
    }

    private func upsertLiveWarningRow(_ item: ChatItem, id: String) -> Bool {
        if let index = indexForID(id) {
            guard items[index] != item else { return false }
            items[index] = item
            bumpItemsMutationSeq()
        } else {
            insertCanonicalItem(item, after: lastMessageEndAnchorID)
        }
        return true
    }

    private func insertCanonicalItem(_ item: ChatItem, after previousID: String?) {
        if let previousID, let previousIndex = indexForID(previousID) {
            let insertionIndex = previousIndex + 1
            items.insert(item, at: insertionIndex)
        } else {
            items.append(item)
        }
        rebuildIndex()
        bumpItemsMutationSeq()
    }

    private func reconcileAssistantContent(_ parts: [AssistantMessageContentPart]) {
        finalizeAssistantMessage()
        finalizeThinking()

        let referencedToolIDs = parts.compactMap { part in
            part.kind == "tool" ? part.toolCallId : nil
        }
        let targetIDs = Set(
            assistantIDsThisMessage + thinkingIDsThisMessage + referencedToolIDs
        )
        let existingByID = Dictionary(uniqueKeysWithValues: items.compactMap { item in
            targetIDs.contains(item.id) ? (item.id, item) : nil
        })

        var reusableAssistantIDs = assistantIDsThisMessage
        var reusableThinkingIDs = thinkingIDsThisMessage

        // Live rows for the current message that were never registered in the
        // per-message ID arrays — busy re-entry and catch-up replay deliver
        // deltas without agentStart, so the arrays stay empty. Adopt those
        // rows by content so the authoritative projection reuses them instead
        // of minting duplicates. `messageRegionStart` bounds the pool: rows
        // before it are history and must never be adopted or moved.
        var adoptedIDs: Set<String> = []
        var adoptionCandidates: [ChatItem] = []
        if messageRegionStart < items.count {
            for item in items[messageRegionStart...] {
                guard !targetIDs.contains(item.id) else { continue }
                switch item {
                case .assistantMessage, .thinking:
                    adoptionCandidates.append(item)
                default:
                    break
                }
            }
        }

        var authoritativeItems: [ChatItem] = []
        authoritativeItems.reserveCapacity(parts.count)

        for part in parts {
            switch part.kind {
            case "text":
                guard let text = part.content,
                      !StringFastChecks.isEffectivelyEmpty(text) else { continue }
                let id: String
                let timestamp: Date
                if !reusableAssistantIDs.isEmpty {
                    id = reusableAssistantIDs.removeFirst()
                    if case .assistantMessage(_, _, let existingTimestamp)? = existingByID[id] {
                        timestamp = existingTimestamp
                    } else {
                        timestamp = Date()
                    }
                } else if let adopted = adoptLiveRow(
                    from: &adoptionCandidates,
                    matchingText: text,
                    assistantKind: true
                ) {
                    id = adopted.id
                    adoptedIDs.insert(id)
                    if case .assistantMessage(_, _, let existingTimestamp) = adopted {
                        timestamp = existingTimestamp
                    } else {
                        timestamp = Date()
                    }
                } else {
                    id = UUID().uuidString
                    timestamp = Date()
                }
                authoritativeItems.append(TimelineTurnAssembler.makeAssistantItem(
                    id: id,
                    text: text,
                    timestamp: timestamp
                ))

            case "thinking":
                guard let thinking = part.content,
                      !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let id: String
                if !reusableThinkingIDs.isEmpty {
                    id = reusableThinkingIDs.removeFirst()
                } else if let adopted = adoptLiveRow(
                    from: &adoptionCandidates,
                    matchingText: thinking,
                    assistantKind: false
                ) {
                    id = adopted.id
                    adoptedIDs.insert(id)
                } else {
                    id = UUID().uuidString
                }
                authoritativeItems.append(TimelineTurnAssembler.makeThinkingItem(
                    id: id,
                    preview: thinking,
                    hasMore: thinking.utf8.count > ChatItem.maxPreviewLength,
                    isDone: true
                ))

            case "tool":
                if let toolCallId = part.toolCallId,
                   let toolItem = existingByID[toolCallId] {
                    authoritativeItems.append(toolItem)
                }

            default:
                // Media, malformed, and future blocks split text without
                // creating fabricated timeline rows.
                continue
            }
        }

        guard !targetIDs.isEmpty || !authoritativeItems.isEmpty else { return }
        let removalIDs = targetIDs.union(adoptedIDs)
        let insertionIndex = items.indices
            .filter { removalIDs.contains(items[$0].id) }
            .min() ?? items.endIndex
        items.removeAll { removalIDs.contains($0.id) }
        items.insert(contentsOf: authoritativeItems, at: min(insertionIndex, items.endIndex))
        rebuildIndex()
        bumpItemsMutationSeq()
        lastAssistantIDThisTurn = authoritativeItems.reversed().first(where: { item in
            if case .assistantMessage = item { return true }
            return false
        })?.id
    }

    /// Reuse an unregistered live row whose content matches an authoritative
    /// part. Exact (trimmed) content match only: adopting a merely similar row
    /// could rewrite real history, while leaving a partial-stream row for the
    /// message_end aggregate path's own content semantics.
    private func adoptLiveRow(
        from candidates: inout [ChatItem],
        matchingText text: String,
        assistantKind: Bool
    ) -> ChatItem? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for (index, item) in candidates.enumerated() {
            let candidateText: String
            switch item {
            case .assistantMessage(_, let rowText, _) where assistantKind:
                candidateText = rowText
            case .thinking(_, let preview, _, _) where !assistantKind:
                candidateText = preview
            default:
                continue
            }
            if candidateText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
                candidates.remove(at: index)
                return item
            }
        }
        return nil
    }

    private func clearCurrentAssistantMessageTracking() {
        currentAssistantContentIndex = nil
        assistantIDsThisMessage.removeAll(keepingCapacity: true)
        thinkingIDsThisMessage.removeAll(keepingCapacity: true)
        assistantRunIndexes.removeAll(keepingCapacity: true)
        messageRegionStart = items.count
    }

    /// Returns true when an indexed delta starts a distinct assistant text run.
    /// Does not move the current index; the caller records it after flushing the previous run.
    private func assistantRunCrosses(_ contentIndex: Int?) -> Bool {
        guard let contentIndex, let currentAssistantContentIndex else { return false }
        // Consecutive text/output_text blocks are one Markdown-safe run; a gap
        // means an unprojected structural block (media/future content) occurred.
        return contentIndex < currentAssistantContentIndex
            || contentIndex > currentAssistantContentIndex + 1
    }

    private func noteAssistantContentIndex(_ contentIndex: Int?) {
        guard let contentIndex else { return }
        currentAssistantContentIndex = contentIndex
        if !assistantRunIndexes.contains(contentIndex) {
            assistantRunIndexes.append(contentIndex)
        }
    }

    private func shouldSuppressDuplicateMessageEnd(_ content: String) -> Bool {
        let latestAssistantItem = items.reversed().first {
            if case .assistantMessage = $0 { return true }
            return false
        }

        return TimelineTurnAssembler.shouldSuppressDuplicateMessageEnd(
            content: content,
            turnInProgress: turnInProgress,
            currentAssistantID: currentAssistantID,
            latestAssistantItem: latestAssistantItem
        )
    }

    /// ID of the most recent assistant message in the timeline.
    private func latestAssistantItemID() -> String? {
        for item in items.reversed() {
            if case .assistantMessage(let id, _, _) = item { return id }
        }
        return nil
    }

    private func upsertAssistantMessage() {
        let id: String
        if let currentAssistantID {
            id = currentAssistantID
        } else if !turnInProgress,
                  let lastItem = items.last,
                  case .assistantMessage(let latestID, _, let latestTimestamp) = lastItem {
            // Recovery path: if a premature/synthetic end finalized the most
            // recent assistant row and more text arrives before a new turn
            // starts, resume that same row instead of appending a duplicate.
            id = latestID
            currentAssistantID = latestID
            currentAssistantTimestamp = latestTimestamp
        } else {
            id = UUID().uuidString
            currentAssistantID = id
            currentAssistantTimestamp = Date()
        }
        lastAssistantIDThisTurn = id
        if turnInProgress, !assistantIDsThisMessage.contains(id) {
            assistantIDsThisMessage.append(id)
        }

        let item = TimelineTurnAssembler.makeAssistantItem(
            id: id,
            text: assistantBuffer,
            timestamp: currentAssistantTimestamp ?? Date()
        )

        if let idx = indexForID(id) {
            items[idx] = item
        } else {
            items.append(item)
            indexAppend(item)
        }
        bumpItemsMutationSeq()
    }

    private func ensureCurrentThinkingID() -> String {
        if let currentThinkingID {
            return currentThinkingID
        }
        let id = UUID().uuidString
        currentThinkingID = id
        if turnInProgress, !thinkingIDsThisMessage.contains(id) {
            thinkingIDsThisMessage.append(id)
        }
        return id
    }

    private func thinkingPreviewText() -> String {
        thinkingBuffer
    }

    private func prepareThinkingBlock(contentIndex: Int?) {
        guard let contentIndex else { return }

        if let currentThinkingContentIndex {
            guard currentThinkingContentIndex != contentIndex else { return }
            if !thinkingBuffer.isEmpty {
                upsertThinking()
            }
            finalizeThinking()
        }

        currentThinkingContentIndex = contentIndex
    }

    /// Append a thinking delta into the live buffer.
    ///
    /// Thinking is intentionally not truncated in the timeline row; the row
    /// container manages viewport height and full-screen takes over for full
    /// reading.
    @discardableResult
    private func appendThinkingDelta(_ delta: String, contentIndex: Int? = nil) -> Bool {
        guard !delta.isEmpty else { return false }
        prepareThinkingBlock(contentIndex: contentIndex)

        let previousPreview = thinkingPreviewText()
        let previousHasMore = thinkingBuffer.utf8.count > ChatItem.maxPreviewLength

        thinkingBuffer += delta

        let newPreview = thinkingPreviewText()
        let newHasMore = thinkingBuffer.utf8.count > ChatItem.maxPreviewLength
        return newPreview != previousPreview || newHasMore != previousHasMore
    }

    private func upsertThinking() {
        let id = ensureCurrentThinkingID()

        let item = TimelineTurnAssembler.makeThinkingItem(
            id: id,
            preview: thinkingPreviewText(),
            hasMore: thinkingBuffer.utf8.count > ChatItem.maxPreviewLength
        )

        if let idx = indexForID(id) {
            items[idx] = item
        } else {
            // Thinking streams before text, so this normally appends in order.
            // Fallback: if thinking arrives via message_end recovery (after text
            // has already streamed), insert before the assistant message so the
            // timeline reads: thinking → response text.
            if let assistantID = currentAssistantID,
               let assistantIdx = indexForID(assistantID) {
                items.insert(item, at: assistantIdx)
                rebuildIndex()
            } else {
                items.append(item)
                indexAppend(item)
            }
        }
        bumpItemsMutationSeq()
    }

    private func finalizeAssistantMessage() {
        guard !assistantBuffer.isEmpty else {
            return
        }
        // If the buffer is only whitespace (e.g., "\n\n" before a tool call),
        // discard it instead of creating an empty bubble.
        if TimelineTurnAssembler.isWhitespaceOnly(assistantBuffer) {
            // Remove the in-progress item if it was already appended
            if let id = currentAssistantID {
                items.removeAll { $0.id == id }
                bumpItemsMutationSeq()
            }
            assistantBuffer = ""
            currentAssistantID = nil
            return
        }
        upsertAssistantMessage()
        assistantBuffer = ""
        currentAssistantID = nil
    }

    private func finalizeThinking() {
        if let thinkingID = currentThinkingID,
           let idx = indexForID(thinkingID),
           case .thinking(let id, let preview, let hasMore, _) = items[idx] {
            // Remove empty/whitespace-only thinking rows to avoid blank bubbles.
            if preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.remove(at: idx)
                rebuildIndex()
                bumpItemsMutationSeq()
            } else {
                // Mark the thinking item as done so the spinner stops.
                items[idx] = TimelineTurnAssembler.makeThinkingItem(
                    id: id,
                    preview: preview,
                    hasMore: hasMore,
                    isDone: true
                )
                bumpItemsMutationSeq()
            }
        }
        thinkingBuffer = ""
        currentThinkingID = nil
        currentThinkingContentIndex = nil
    }

    /// Close every tool call left open at an explicit Pi agent boundary.
    ///
    /// Interruption is lifecycle state, not tool output: never write a
    /// synthetic diagnostic into `ToolOutputStore`, whose contents must remain
    /// a projection of canonical Pi tool results.
    @discardableResult
    private func closeAllOrphanedTools() -> Bool {
        var didChange = false
        for idx in items.indices {
            guard case .toolCall(
                let id,
                let tool,
                let argsSummary,
                let outputPreview,
                let outputByteCount,
                _,
                let isDone
            ) = items[idx], !isDone else { continue }

            let doneItem = ChatItem.toolCall(
                id: id,
                tool: tool,
                argsSummary: argsSummary,
                outputPreview: outputPreview,
                outputByteCount: outputByteCount,
                isError: false,
                isDone: true
            )
            interruptedToolIDs.insert(id)

            if doneItem != items[idx] {
                items[idx] = doneItem
                bumpItemsMutationSeq()
                didChange = true
            }
        }
        return didChange
    }

    /// Fast path for loadSession: applies the preview update without equality
    /// checking or re-fetching fullOutput from the store.
    /// Direct preview update for loadSession — skips dictionary lookups for output
    /// since the caller already has the data.
    private func updateToolCallPreviewDirect(id: String, output: String, outputByteCount: Int, isError: Bool) {
        guard let idx = indexForID(id) else { return }
        guard let updated = TimelineTurnAssembler.makeUpdatedToolCallPreview(
            existing: items[idx],
            output: output,
            outputByteCount: outputByteCount,
            isError: isError
        ) else { return }
        items[idx] = updated
        bumpItemsMutationSeq()
    }

    @discardableResult
    private func updateToolCallPreview(id: String, isError: Bool) -> Bool {
        guard let idx = indexForID(id) else {
            return false
        }

        let fullOutput = toolOutput(for: id)
        let outputByteCount = toolOutputStore.outputByteCount(for: id)
        guard let updated = TimelineTurnAssembler.makeUpdatedToolCallPreview(
            existing: items[idx],
            output: fullOutput,
            outputByteCount: outputByteCount,
            isError: isError
        ) else {
            return false
        }

        if items[idx] == updated {
            return false
        }

        items[idx] = updated
        bumpItemsMutationSeq()
        return true
    }

    private func updateToolCallDone(id: String, isError: Bool = false) {
        interruptedToolIDs.remove(id)
        guard let idx = indexForID(id),
              let doneItem = TimelineTurnAssembler.makeDoneToolCall(existing: items[idx], isError: isError)
        else {
            return
        }

        items[idx] = doneItem
        bumpItemsMutationSeq()
    }

    // trimIfNeeded() removed — full timeline is always preserved.

    private func bumpRenderVersion() {
        renderVersion &+= 1
    }

    // MARK: - Indexed Helpers

    /// Find an item's index by ID using the O(1) cache.
    /// Falls back to linear scan if cache is stale (should not happen in practice).
    private func indexForID(_ id: String) -> Int? {
        itemIndex.indexForID(id, items: items)
    }

    /// Rebuild the full index. Call after bulk mutations (reset, loadSession, trim).
    private func rebuildIndex() {
        itemIndex.rebuildIndex(items)
    }

    /// Register a newly appended item in the index.
    private func indexAppend(_ item: ChatItem) {
        itemIndex.indexAppend(item, itemCount: items.count)
    }

    // MARK: - Orphan Positioning

    /// Find the chronologically correct insertion index for an orphaned
    /// user message within the rebuilt items array.
    ///
    /// Scans backward for the last item whose timestamp is ≤ the orphan's.
    /// Items without timestamps (tools, thinking, system events) are skipped;
    /// the orphan lands after the nearest preceding timestamped item (typically
    /// the assistant message it was responding to). Falls back to the end
    /// when no earlier timestamped item exists.
    static func chronologicalInsertionIndex(for orphan: ChatItem, in items: [ChatItem]) -> Int {
        guard let orphanTs = orphan.timestamp else {
            return items.endIndex
        }

        for i in stride(from: items.count - 1, through: 0, by: -1) {
            if let itemTs = items[i].timestamp, itemTs <= orphanTs {
                return i + 1
            }
        }

        return items.endIndex
    }

    // MARK: - Ask Answer Formatting

    /// Format ask tool details into a user-readable answer summary.
    ///
    /// Input: `{ questions: [...], answers: { id: value }, allIgnored: bool }`
    /// Output: compact Q/A markdown, or empty if all ignored.
    static func formatAskAnswers(details: JSONValue?) -> String {
        ToolCallFormatting.askAnswerSummary(details: details)
    }

    /// The user row an interactive call's answers are recapped in.
    nonisolated static func askAnswerItemID(toolCallID: String) -> String {
        askAnswerItemIDPrefix + toolCallID
    }

    /// The interactive call an answer recap row belongs to; nil for any other row.
    nonisolated static func askAnswerToolCallID(itemID: String) -> String? {
        guard itemID.hasPrefix(askAnswerItemIDPrefix) else { return nil }
        return String(itemID.dropFirst(askAnswerItemIDPrefix.count))
    }

    nonisolated private static let askAnswerItemIDPrefix = "ask-answer-"
}

/// A timeline row only this client holds: no conversation entry or document carries it.
/// An attached durable session shows these from classic frames and local actions with
/// `TimelineReducer.appendClientRow`; text is ready to show.
enum TimelineClientRow: Equatable, Sendable {
    case notice(id: String, message: String)
    case error(String)
    case system(String)

    /// What a command result shows: a failure, or the change a model or thinking command made.
    static func commandResult(command: String, success: Bool, error: String?) -> TimelineClientRow? {
        if !success, let error {
            return .error("\(command) failed: \(UserFacingErrorText.normalize(error))")
        }
        switch command {
        case "set_model": return .system(String(localized: "Model changed"))
        case "set_thinking_level": return .system(String(localized: "Thinking level changed"))
        default: return nil
        }
    }
}
