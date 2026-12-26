import CoreGraphics
import Foundation

@MainActor
struct ChatTimelineApplyPlan {
    /// The applied inputs the streaming fast path compares before skipping the
    /// full plan build. Plain values; the controller stores the last applied state.
    struct StructuralState {
        var streamingAssistantID: String?
        var showsWorkingIndicator = false
        var hiddenCount = 0
        var hasOlderServerPage = false
        var workLineByID: [String: QuietTimelineWorkLine] = [:]
        var childTailByID: [String: ConversationChildTail] = [:]
        var liveStreamByID: [String: TimelineLiveStreamTail] = [:]
        var mcpAppByID: [String: TimelineMcpAppTail] = [:]
        var extensionHiddenThinkingLabel: String?
    }

    let nextIDs: [String]
    let nextItemByID: [String: ChatItem]
    let nextWorkLineByID: [String: QuietTimelineWorkLine]
    /// The live work line drawn as the working row (`workingRowLine`); nil when
    /// the working row stands alone or does not show.
    let workingRowLineID: String?
    let removedIDs: Set<String>

    /// While the turn runs, its live folded work and the working indicator are
    /// one row: the work line's row draws the spinner and the extension's
    /// working text with the turn's time and steps after them, and keeps the
    /// line's tap. Nil when no work is folded yet (the indicator row stands
    /// alone) or the extension hid the working indicator (the line keeps its
    /// own pill or strip). The projection makes at most one line live.
    static func workingRowLine(in rows: [TimelineDisplayRow], showsWorkingIndicator: Bool) -> QuietTimelineWorkLine? {
        guard showsWorkingIndicator else { return nil }
        for row in rows.reversed() {
            if case .quietWork(let line) = row { return line.isLive ? line : nil }
        }
        return nil
    }

    static func build(
        items: [ChatItem],
        hiddenCount: Int,
        hasOlderServerPage: Bool = false,
        isBusy: Bool,
        showsWorkingIndicator: Bool? = nil,
        streamingAssistantID: String?
    ) -> Self {
        build(
            rows: items.map(TimelineDisplayRow.item),
            hiddenCount: hiddenCount,
            hasOlderServerPage: hasOlderServerPage,
            isBusy: isBusy,
            showsWorkingIndicator: showsWorkingIndicator,
            streamingAssistantID: streamingAssistantID
        )
    }

    static func build(
        rows: [TimelineDisplayRow],
        hiddenCount: Int,
        hasOlderServerPage: Bool = false,
        isBusy: Bool,
        showsWorkingIndicator: Bool? = nil,
        streamingAssistantID _: String?
    ) -> Self {
        var nextIDs: [String] = []
        nextIDs.reserveCapacity(rows.count + 2)

        if TimelineRenderWindowPolicy.showsShowEarlierControl(
            hiddenCount: hiddenCount,
            hasOlderServerPage: hasOlderServerPage
        ) {
            nextIDs.append(ChatTimelineController.loadMoreID)
        }

        var lastIndexByItemID: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            if case .item(let item) = row {
                lastIndexByItemID[item.id] = index
            }
        }

        var itemByID: [String: ChatItem] = [:]
        var workLineByID: [String: QuietTimelineWorkLine] = [:]
        for (index, row) in rows.enumerated() {
            switch row {
            case .item(let item):
                guard lastIndexByItemID[item.id] == index else { continue }
                itemByID[item.id] = item
                nextIDs.append(item.id)
            case .quietWork(let workLine):
                workLineByID[workLine.id] = workLine
                nextIDs.append(workLine.id)
            case .childTail, .liveStream, .mcpApp:
                // Its payload is `ChatTimelineConfiguration.childTailByID`, `liveStreamByID` or `mcpAppByID`.
                nextIDs.append(row.id)
            }
        }

        let workingRowLine = workingRowLine(in: rows, showsWorkingIndicator: showsWorkingIndicator ?? isBusy)
        if showsWorkingIndicator ?? isBusy, workingRowLine == nil {
            nextIDs.append(ChatTimelineController.workingIndicatorID)
        }

        return Self(
            nextIDs: nextIDs,
            nextItemByID: itemByID,
            nextWorkLineByID: workLineByID,
            workingRowLineID: workingRowLine?.id,
            removedIDs: []
        )
    }

    func withRemovedIDs(from currentIDs: [String]) -> Self {
        Self(
            nextIDs: nextIDs,
            nextItemByID: nextItemByID,
            nextWorkLineByID: nextWorkLineByID,
            workingRowLineID: workingRowLineID,
            removedIDs: Set(currentIDs).subtracting(nextIDs)
        )
    }

    /// Whether the rendered display rows differ from the current snapshot;
    /// show-earlier and working-indicator rows are controls, not structure.
    static func displayRowsChanged(
        currentIDs: [String],
        nextRows: [TimelineDisplayRow]
    ) -> Bool {
        let previousDisplayIDs = currentIDs.filter {
            $0 != ChatTimelineController.loadMoreID
                && $0 != ChatTimelineController.workingIndicatorID
        }
        return nextRows.map(\.id) != previousDisplayIDs
    }

    /// Whether an apply can skip the full plan build and use the streaming
    /// fast paths. Any changed structural, layout, or appearance input refuses it.
    static func isStructurallyUnchanged(
        displayRowsChanged: Bool,
        isBusy: Bool,
        previousIsBusy: Bool,
        previous: StructuralState,
        next: StructuralState,
        liveRowsChanged: Set<String>,
        expandedChanged: Set<String>,
        appearanceChanged: Bool
    ) -> Bool {
        !displayRowsChanged
            && next.streamingAssistantID == previous.streamingAssistantID
            && isBusy == previousIsBusy
            && liveRowsChanged.isEmpty
            && expandedChanged.isEmpty
            && next.showsWorkingIndicator == previous.showsWorkingIndicator
            && next.hiddenCount == previous.hiddenCount
            && next.hasOlderServerPage == previous.hasOlderServerPage
            && next.workLineByID == previous.workLineByID
            && next.childTailByID == previous.childTailByID
            && next.liveStreamByID == previous.liveStreamByID
            && next.mcpAppByID == previous.mcpAppByID
            && !appearanceChanged
            && next.extensionHiddenThinkingLabel == previous.extensionHiddenThinkingLabel
    }

    /// Any in-flight mutable row whose payload or streamed arguments changed.
    /// The streaming assistant is handled separately; a missing previous row counts.
    static func hasChangedMutableItem(
        items: [ChatItem],
        itemByID: [String: ChatItem],
        streamingAssistantID: String,
        toolArgsChangedIDs: Set<String>
    ) -> Bool {
        for item in items {
            let id = item.id
            guard id != streamingAssistantID else { continue }
            let previous = itemByID[id]
            guard TimelineSnapshotApplier.isStreamingMutableItem(item)
                || TimelineSnapshotApplier.isStreamingMutableItem(previous) else {
                continue
            }
            if previous != item || toolArgsChangedIDs.contains(id) {
                return true
            }
        }
        return false
    }

    /// Previous work lines replaced by a new line sharing a source item, for
    /// detached-reader anchor remapping.
    static func workLineReplacementIDs(
        previous: [String: QuietTimelineWorkLine],
        next: [String: QuietTimelineWorkLine]
    ) -> [String: String] {
        Dictionary(uniqueKeysWithValues:
            previous.compactMap { previousID, previousLine in
                guard next[previousID] == nil else { return nil }
                let previousSourceIDs = Set(previousLine.sourceItemIDs)
                guard let replacement = next.values.first(where: {
                    $0.sourceItemIDs.contains(where: previousSourceIDs.contains)
                }) else {
                    return nil
                }
                return (previousID, replacement.id)
            }
        )
    }

    /// Every row the full apply must redraw beyond payload diffs, in the order
    /// the side effects consume them.
    func reconfigureIDs(
        toolArgsChangedIDs: Set<String>,
        kindChangedIDs: [String],
        previousWorkingRowLineID: String?,
        assistantPresentationChanged: Bool,
        timelineBusyChanged: Bool,
        streamingAssistantID: String?,
        previousStreamingAssistantID: String?,
        liveRowsChanged: Set<String>,
        askRecapChangedIDs: [String],
        expandedChanged: Set<String>,
        rowWidth: CGFloat,
        previousFoldDecisionRowWidth: CGFloat,
        previousWorkLineByID: [String: QuietTimelineWorkLine],
        workLineByID: [String: QuietTimelineWorkLine],
        previousChildTailByID: [String: ConversationChildTail],
        childTailByID: [String: ConversationChildTail],
        previousLiveStreamByID: [String: TimelineLiveStreamTail],
        liveStreamByID: [String: TimelineLiveStreamTail],
        extensionHiddenThinkingLabel: String?,
        previousHiddenThinkingLabel: String?
    ) -> [String] {
        var forceReconfigureIDs = Array(toolArgsChangedIDs)
        forceReconfigureIDs += kindChangedIDs
        if previousWorkingRowLineID != workingRowLineID {
            forceReconfigureIDs += [previousWorkingRowLineID, workingRowLineID]
                .compactMap { $0 }.filter { nextWorkLineByID[$0] != nil }
        }
        if assistantPresentationChanged {
            forceReconfigureIDs.append(contentsOf:
                TimelineSnapshotApplier.assistantPresentationItemIDs(
                    nextIDs: nextIDs,
                    nextItemByID: nextItemByID
                )
            )
        }
        if timelineBusyChanged,
           let finalAssistantID = streamingAssistantID ?? previousStreamingAssistantID {
            // Completion can arrive before the reducer clears its streaming
            // ID. Reconfigure anyway so SafeSizingCell drops its monotonic
            // streaming-height cache and the final markdown gets a settled
            // non-streaming layout instead of retaining a blank tail.
            forceReconfigureIDs.append(finalAssistantID)
        }
        forceReconfigureIDs.append(contentsOf: liveRowsChanged.filter { nextItemByID[$0] != nil })
        forceReconfigureIDs.append(contentsOf: askRecapChangedIDs)
        forceReconfigureIDs.append(contentsOf: expandedChanged.filter { nextItemByID[$0] != nil })
        if rowWidth > 1, previousFoldDecisionRowWidth > 1,
           abs(rowWidth - previousFoldDecisionRowWidth) > 0.5 {
            forceReconfigureIDs.append(contentsOf: nextIDs.filter { id in
                guard let item = nextItemByID[id] else { return false }
                if case .agentMessage = item { return true }
                return false
            })
        }
        forceReconfigureIDs.append(contentsOf: Self.workLineReconfigureIDs(
            previous: previousWorkLineByID,
            next: workLineByID
        ))
        forceReconfigureIDs.append(contentsOf: Self.payloadReconfigureIDs(
            previous: previousChildTailByID,
            next: childTailByID
        ))
        forceReconfigureIDs.append(contentsOf: Self.payloadReconfigureIDs(
            previous: previousLiveStreamByID,
            next: liveStreamByID
        ))
        if extensionHiddenThinkingLabel != previousHiddenThinkingLabel {
            forceReconfigureIDs.append(contentsOf: nextIDs.filter { id in
                if case .thinking = nextItemByID[id] { return true }
                return false
            })
        }
        return forceReconfigureIDs
    }

    /// Synthetic rows (child tails, live streams) whose payload changed under the same ID.
    static func payloadReconfigureIDs<Payload: Equatable>(
        previous: [String: Payload],
        next: [String: Payload]
    ) -> [String] {
        next.compactMap { id, tail in
            guard let old = previous[id], old != tail else { return nil }
            return id
        }
        .sorted()
    }

    /// Same synthetic ID, new counts/live state. Diffable snapshots ignore payload
    /// changes unless these IDs are force-reconfigured.
    static func workLineReconfigureIDs(
        previous: [String: QuietTimelineWorkLine],
        next: [String: QuietTimelineWorkLine]
    ) -> [String] {
        next.compactMap { id, line in
            guard let old = previous[id], old != line else { return nil }
            return id
        }
        .sorted()
    }
}

@MainActor
extension ChatTimelineApplyPlan.StructuralState {
    init(
        configuration: ChatTimelineConfiguration,
        workLineByID: [String: QuietTimelineWorkLine]? = nil
    ) {
        self.init(
            streamingAssistantID: configuration.streamingAssistantID,
            showsWorkingIndicator: configuration.showsWorkingIndicator,
            hiddenCount: configuration.hiddenCount,
            hasOlderServerPage: configuration.hasOlderServerPage,
            workLineByID: workLineByID ?? configuration.workLineByID,
            childTailByID: configuration.childTailByID,
            liveStreamByID: configuration.liveStreamByID,
            mcpAppByID: configuration.mcpAppByID,
            extensionHiddenThinkingLabel: configuration.extensionHiddenThinkingLabel
        )
    }
}
