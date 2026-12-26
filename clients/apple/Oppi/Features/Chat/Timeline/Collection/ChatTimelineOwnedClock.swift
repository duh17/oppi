import Observation
import UIKit

/// Cold SwiftUI chrome for the outline toolbar button. The owned clock writes
/// this only when the timeline becomes empty or nonempty, or a session binds.
@MainActor
@Observable
final class ChatTimelineOutlineAvailability {
    var isAvailable = false
}

/// Presentation state the collection controller owns so the chat screen is
/// not the streaming clock. `ChatViewController` pushes chrome through
/// `update(configuration:collectionView:)`; reducer tokens apply here.
@MainActor
final class ChatTimelineOwnedClockState {
    var isObserving = false
    var didScheduleAttachRetry = false
    var renderWindow = TimelineRenderWindowPolicy.standardWindow
    var expandedQuietTurnIDs: Set<String> = []
    var quietSettledEnds: [String: Date] = [:]
    var pendingScrollCommand: ChatTimelineScrollCommand?
    var scrollCommandNonce = 0
    var lastScrollToBottomNonce: UInt = 0
    var lastConfiguration: ChatTimelineConfiguration?
    /// The working row's visibility the last projection was built from. The
    /// configuration holds `extensionSurface` by reference (a `final class` the
    /// extension mutates in place), so both sides of a chrome diff read the same,
    /// already-changed surface: the diff needs the value the rows were configured
    /// with. Same bug class as the reducer's expanded set.
    var configuredWorkingVisible: Bool?
    var emptyOverlay: ChatEmptyStateView?
    /// Bumped on session bind and dismantle so deferred chrome publishes cannot
    /// land on a stale reducer.
    var bindEpoch: UInt64 = 0
    var isApplyingHostChrome = false
    #if DEBUG
        var outlineAvailabilityPublishedDuringHostUpdate = false
        var outlineAvailabilityMutationCount: UInt64 = 0
        var outlinePublicationCompletionGeneration: UInt64 = 0
        var sourceChangeCompletionGeneration: UInt64 = 0
        /// Off until a test asks: recording allocates per apply. On, it keeps the
        /// last applies' rows and busy state, bounded so a long run cannot grow it.
        var isRecordingApplySnapshots = false
        var applySnapshots: [ChatTimelineOwnedApplySnapshot] = []
        static let applySnapshotLimit = 64

        func recordApplySnapshot(_ snapshot: ChatTimelineOwnedApplySnapshot) {
            applySnapshots.append(snapshot)
            if applySnapshots.count > Self.applySnapshotLimit {
                applySnapshots.removeFirst(applySnapshots.count - Self.applySnapshotLimit)
            }
        }
    #endif

    func resetPresentationState() {
        renderWindow = TimelineRenderWindowPolicy.standardWindow
        expandedQuietTurnIDs.removeAll()
        quietSettledEnds.removeAll()
        pendingScrollCommand = nil
        scrollCommandNonce = 0
        lastScrollToBottomNonce = 0
        didScheduleAttachRetry = false
    }
}

extension ChatTimelineController {
    func updateHostChrome(
        configuration: ChatTimelineConfiguration,
        to collectionView: UICollectionView
    ) {
        let previous = ownedClock.lastConfiguration
        let sessionChanged = previous.map {
            $0.sessionId != configuration.sessionId
                || $0.serverId != configuration.serverId
                || $0.workspaceId != configuration.workspaceId
                || $0.routeScope != configuration.routeScope
                || $0.reducer !== configuration.reducer
        } ?? true
        if sessionChanged {
            ownedClock.resetPresentationState()
        }
        if previous?.quietModeEnabled == true, !configuration.quietModeEnabled {
            ownedClock.expandedQuietTurnIDs.removeAll()
        }

        ownedClock.isApplyingHostChrome = true
        defer { ownedClock.isApplyingHostChrome = false }

        let workingVisible = configuration.extensionSurface?.layout.working?.visible

        if sessionChanged {
            ownedClock.bindEpoch &+= 1
        }
        ownedClock.lastConfiguration = configuration
        self.collectionView = collectionView

        if sessionChanged, ownedClock.isObserving {
            trackOwnedTimelineSources()
        }

        let chromeChanged = ownedProjectionChromeChanged(
            from: previous,
            to: configuration,
            workingVisible: workingVisible
        )
        ownedClock.configuredWorkingVisible = workingVisible
        if previous == nil || sessionChanged || chromeChanged {
            applyOwnedProjection(to: collectionView)
        }

        startOwnedTimelineObservationIfNeeded()
    }

    func stopOwnedTimelineObservation() {
        ownedClock.bindEpoch &+= 1
        ownedClock.isObserving = false
        ownedClock.didScheduleAttachRetry = false
        collectionView?.backgroundView = nil
        ownedClock.emptyOverlay = nil
    }

    func applyOwnedProjection(to collectionView: UICollectionView? = nil) {
        guard let collectionView = collectionView ?? self.collectionView else { return }
        guard var config = ownedClock.lastConfiguration else { return }
        let reducer = config.reducer

        // Busy is the runtime's answer, read here beside the rows: a frame that
        // ends a run and the answer it landed then paint in one apply, so the
        // working indicator never outlives the row it was waiting on.
        if let sessionManager = config.sessionManager {
            let isBusy = sessionManager.isBusy
            config.isBusy = isBusy
            config.showsWorkingIndicator = isBusy && (config.extensionSurface?.layout.working?.visible ?? true)
        }

        ChatTimelinePerf.recordControllerOwnedApply()

        ownedClock.renderWindow = TimelineRenderWindowPolicy.syncedWindow(
            currentWindow: ownedClock.renderWindow,
            totalItems: reducer.items.count
        )

        let expandedTurnsBeforeScroll = ownedClock.expandedQuietTurnIDs
        var projection = makeOwnedProjection(reducer: reducer, configuration: config)
        consumeOwnedScrollTargetIfNeeded(
            reducer: reducer,
            projection: projection
        )
        if ownedClock.expandedQuietTurnIDs != expandedTurnsBeforeScroll {
            projection = makeOwnedProjection(reducer: reducer, configuration: config)
        }

        var window = ownedClock.renderWindow
        if let command = ownedClock.pendingScrollCommand, command.anchor == .top,
           let index = reducer.items.firstIndex(where: { $0.id == command.id }) {
            window = max(window, reducer.items.count - index)
        }
        ownedClock.renderWindow = TimelineRenderWindowPolicy.syncedWindow(
            currentWindow: window,
            totalItems: reducer.items.count
        )

        let renderedItemIDs = Set(reducer.items.suffix(ownedClock.renderWindow).map(\.id))
        var visibleRows = projection.rows(forRenderedItemIDs: renderedItemIDs)
        let bottomItemID: String? = {
            let standalone = config.showsWorkingIndicator
                && ChatTimelineApplyPlan.workingRowLine(in: visibleRows, showsWorkingIndicator: true) == nil
            return standalone ? Self.workingIndicatorID : visibleRows.last?.id
        }()

        consumeOwnedInitialScrollIfNeeded(
            reducer: reducer,
            sessionManager: config.sessionManager,
            projection: projection,
            bottomItemID: bottomItemID
        )
        consumeOwnedScrollToBottomIfNeeded(bottomItemID: bottomItemID)

        if ownedClock.renderWindow != window || ownedClock.pendingScrollCommand != nil {
            // A viewport change only filters the projection; it cannot change
            // tool semantics or folded groups.
            let nextRenderedIDs = Set(reducer.items.suffix(ownedClock.renderWindow).map(\.id))
            visibleRows = projection.rows(forRenderedItemIDs: nextRenderedIDs)
        }

        let nextSettled = projection.settledEnds
        if nextSettled != ownedClock.quietSettledEnds {
            ownedClock.quietSettledEnds = nextSettled
        }

        // A subagent the parent waits on shows its live tail right after the running call's row.
        let childTails = config.sessionManager?.inlineChildTails ?? [:]
        visibleRows = TimelineDisplayRow.insertingChildTails(childTails, into: visibleRows)
        // A stream a tool of the running turn names shows live after the newest row naming it.
        let liveStreams = TimelineLiveStreamTail.tails(
            items: reducer.items,
            isBusy: config.isBusy,
            serverID: config.serverId,
            details: { reducer.toolDetailsStore.details(for: $0) }
        )
        visibleRows = TimelineDisplayRow.insertingLiveStreams(liveStreams, into: visibleRows)
        // The view of a call whose MCP server has one stands after the call's row for good.
        if config.mcpApps != nil, reducer.toolDetailsStore.hasApps {
            let apps = TimelineMcpAppTail.tails(items: reducer.items, apps: { reducer.toolDetailsStore.apps(for: $0) })
            visibleRows = TimelineDisplayRow.insertingMcpApps(apps, into: visibleRows)
        }

        let items = visibleRows.compactMap { row -> ChatItem? in
            if case .item(let item) = row { return item }
            return nil
        }
        let workLineByID = Dictionary(uniqueKeysWithValues: visibleRows.compactMap { row -> (String, QuietTimelineWorkLine)? in
            guard case .quietWork(let workLine) = row else { return nil }
            return (workLine.id, workLine)
        })
        let hiddenCount = max(0, reducer.items.count - min(ownedClock.renderWindow, reducer.items.count))

        config.items = items
        config.displayRows = visibleRows
        config.workLineByID = workLineByID
        config.childTailByID = Dictionary(uniqueKeysWithValues: visibleRows.compactMap { row in
            if case .childTail(let tail) = row { (row.id, tail) } else { nil }
        })
        config.liveStreamByID = Dictionary(uniqueKeysWithValues: visibleRows.compactMap { row in
            if case .liveStream(let tail) = row { (row.id, tail) } else { nil }
        })
        config.mcpAppByID = Dictionary(uniqueKeysWithValues: visibleRows.compactMap { row in
            if case .mcpApp(let tail) = row { (row.id, tail) } else { nil }
        })
        config.fullTimelineItemIDs = projection.fullTimelineItemIDs
        config.hiddenCount = hiddenCount
        config.hasOlderServerPage = config.sessionManager?.hasOlderTracePage ?? config.hasOlderServerPage
        config.streamingAssistantID = reducer.streamingAssistantID
        config.liveRowIDs = reducer.liveRowIDs
        config.scrollCommand = ownedClock.pendingScrollCommand
        config.onQuietWorkLineToggle = { [weak self] turnID in
            self?.handleOwnedQuietToggle(turnID)
        }
        config.onShowEarlier = { [weak self] in
            self?.handleOwnedShowEarlier()
        }

        apply(configuration: config, to: collectionView)
        #if DEBUG
            if ownedClock.isRecordingApplySnapshots {
                ownedClock.recordApplySnapshot(
                    ChatTimelineOwnedApplySnapshot(
                        itemIDs: config.items.map(\.id),
                        renderVersion: reducer.renderVersion,
                        isBusy: config.isBusy,
                        showsWorkingIndicator: config.showsWorkingIndicator
                    )
                )
            }
        #endif
        config.scrollController.itemCount = visibleRows.count
        _ = config.scrollController.consumeHasNewItems()
        updateOwnedEmptyOverlay(
            isEmpty: reducer.items.isEmpty,
            configuration: config,
            collectionView: collectionView
        )
        publishOwnedOutlineAvailability(isEmpty: reducer.items.isEmpty)
    }

    #if DEBUG
        var isObservingOwnedTimelineForTesting: Bool { ownedClock.isObserving }
        var ownedTimelineRenderWindowForTesting: Int { ownedClock.renderWindow }
        var outlineAvailabilityPublishedDuringHostUpdateForTesting: Bool {
            ownedClock.outlineAvailabilityPublishedDuringHostUpdate
        }
        var outlineAvailabilityMutationCountForTesting: UInt64 {
            ownedClock.outlineAvailabilityMutationCount
        }
        var outlinePublicationCompletionGenerationForTesting: UInt64 {
            ownedClock.outlinePublicationCompletionGeneration
        }
        var ownedSourceChangeCompletionGenerationForTesting: UInt64 {
            ownedClock.sourceChangeCompletionGeneration
        }

        func resetOutlineAvailabilityPublishDiagnosticForTesting() {
            ownedClock.outlineAvailabilityPublishedDuringHostUpdate = false
            ownedClock.outlineAvailabilityMutationCount = 0
        }

        var ownedApplySnapshotsForTesting: [ChatTimelineOwnedApplySnapshot] { ownedClock.applySnapshots }

        /// Records this apply and every later one until the test ends.
        func startRecordingOwnedApplySnapshotsForTesting() {
            ownedClock.applySnapshots.removeAll()
            ownedClock.isRecordingApplySnapshots = true
        }
    #endif
}

#if DEBUG
    /// One owned apply: the rows it pushed, the reducer version they came from,
    /// and the busy state stamped on that same apply.
    struct ChatTimelineOwnedApplySnapshot {
        let itemIDs: [String]
        let renderVersion: Int
        let isBusy: Bool
        let showsWorkingIndicator: Bool
    }
#endif

extension ChatTimelineController {
    private func startOwnedTimelineObservationIfNeeded() {
        guard ownedClock.lastConfiguration?.ownsTimelineProjection == true else { return }
        if !ownedClock.isObserving {
            ownedClock.isObserving = true
            trackOwnedTimelineSources()
            scheduleOwnedAttachRetryIfNeeded()
        }
    }

    private func trackOwnedTimelineSources() {
        guard ownedClock.isObserving else { return }
        let configuration = ownedClock.lastConfiguration
        let observedEpoch = ownedClock.bindEpoch
        withObservationTracking {
            if let reducer = configuration?.reducer {
                _ = reducer.renderVersion
                _ = reducer.streamingAssistantID
            }
            if let scrollController = configuration?.scrollController {
                _ = scrollController.scrollTargetID
                _ = scrollController.scrollToBottomNonce
                _ = scrollController.needsInitialScroll
            }
            if let sessionManager = configuration?.sessionManager {
                _ = sessionManager.needsInitialScroll
                _ = sessionManager.hasOlderTracePage
                _ = sessionManager.inlineChildTails
                _ = sessionManager.isBusy
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleOwnedTimelineSourceChange(observedEpoch: observedEpoch)
            }
        }
    }

    private func handleOwnedTimelineSourceChange(observedEpoch: UInt64) {
        #if DEBUG
            defer { ownedClock.sourceChangeCompletionGeneration &+= 1 }
        #endif
        guard ownedClock.isObserving, ownedClock.bindEpoch == observedEpoch else { return }
        trackOwnedTimelineSources()
        applyOwnedProjection()
    }

    private func scheduleOwnedAttachRetryIfNeeded() {
        guard !ownedClock.didScheduleAttachRetry else { return }
        ownedClock.didScheduleAttachRetry = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.ownedClock.isObserving else { return }
            self.applyOwnedProjection()
        }
    }

    private func publishOwnedOutlineAvailability(isEmpty: Bool) {
        guard let availability = ownedClock.lastConfiguration?.outlineAvailability else { return }
        let next = !isEmpty
        guard availability.isAvailable != next else { return }
        if ownedClock.isApplyingHostChrome {
            let epoch = ownedClock.bindEpoch
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.commitOwnedOutlineAvailability(
                        availability: availability,
                        epoch: epoch
                    )
                }
            }
            return
        }
        setOwnedOutlineAvailability(next, on: availability)
    }

    private func commitOwnedOutlineAvailability(
        availability: ChatTimelineOutlineAvailability,
        epoch: UInt64
    ) {
        #if DEBUG
            defer { ownedClock.outlinePublicationCompletionGeneration &+= 1 }
        #endif
        guard ownedClock.bindEpoch == epoch else { return }
        guard let configuration = ownedClock.lastConfiguration,
              configuration.outlineAvailability === availability else { return }
        let current = !configuration.reducer.items.isEmpty
        guard availability.isAvailable != current else { return }
        setOwnedOutlineAvailability(current, on: availability)
    }

    private func setOwnedOutlineAvailability(
        _ isAvailable: Bool,
        on availability: ChatTimelineOutlineAvailability
    ) {
        #if DEBUG
            let duringHostUpdate = ownedClock.isApplyingHostChrome
        #endif
        availability.isAvailable = isAvailable
        #if DEBUG
            ownedClock.outlineAvailabilityMutationCount &+= 1
            if duringHostUpdate {
                ownedClock.outlineAvailabilityPublishedDuringHostUpdate = true
            }
        #endif
    }

    private func ownedProjectionChromeChanged(
        from previous: ChatTimelineConfiguration?,
        to next: ChatTimelineConfiguration,
        workingVisible: Bool?
    ) -> Bool {
        guard let previous else { return true }
        // A live read of `extensionSurface` on either side compares the surface
        // with itself: both configurations point at the one object, and the
        // extension changed it before this push. The value the last projection
        // was built from is the only one that says whether rows must rebuild.
        return ownedClock.configuredWorkingVisible != workingVisible
            || previous.quietModeEnabled != next.quietModeEnabled
            || previous.chromeStyle != next.chromeStyle
            || previous.extensionHiddenThinkingLabel != next.extensionHiddenThinkingLabel
            || previous.agentId != next.agentId
            || previous.agentIcon != next.agentIcon
            || previous.emptyChat?.greeting != next.emptyChat?.greeting
            || previous.readAloudAvailable != next.readAloudAvailable
            || (previous.mcpApps != nil) != (next.mcpApps != nil)
            || previous.iconAssetCache !== next.iconAssetCache
            || previous.topOverlap != next.topOverlap
            || previous.bottomOverlap != next.bottomOverlap
    }

    private func makeOwnedProjection(
        reducer: TimelineReducer,
        configuration: ChatTimelineConfiguration
    ) -> QuietTimelineProjection {
        QuietTimelineProjection.make(
            items: reducer.items,
            isQuiet: configuration.quietModeEnabled,
            isBusy: configuration.isBusy,
            expandedTurnIDs: ownedClock.expandedQuietTurnIDs,
            toolInspection: { reducer.toolInspection(for: $0) },
            isInteractiveTool: { reducer.isInteractiveTool($0) },
            settledEnds: ownedClock.quietSettledEnds
        )
    }

    private func issueOwnedScrollCommand(
        id: String,
        anchor: ChatTimelineScrollCommand.Anchor,
        animated: Bool
    ) {
        ownedClock.scrollCommandNonce &+= 1
        ownedClock.pendingScrollCommand = ChatTimelineScrollCommand(
            id: id,
            anchor: anchor,
            animated: animated,
            nonce: ownedClock.scrollCommandNonce
        )
    }

    private func consumeOwnedScrollTargetIfNeeded(
        reducer: TimelineReducer,
        projection: QuietTimelineProjection
    ) {
        guard let scrollController, let requestedID = scrollController.scrollTargetID else { return }
        let jumpTargetID = projection.jumpTargetItemID(for: requestedID)
        if jumpTargetID != requestedID {
            scrollController.scrollTargetID = jumpTargetID
        }
        let visibleRowIDs = Set(
            projection.rows(
                forRenderedItemIDs: Set(reducer.items.suffix(ownedClock.renderWindow).map(\.id))
            ).map(\.id)
        )
        if let targetID = scrollController.scrollTargetID, !visibleRowIDs.contains(targetID) {
            if let workLine = projection.rows.compactMap({ row -> QuietTimelineWorkLine? in
                guard case .quietWork(let workLine) = row,
                      workLine.sourceItemIDs.contains(targetID) else { return nil }
                return workLine
            }).first {
                ownedClock.expandedQuietTurnIDs.insert(workLine.turnID)
            }
            ownedClock.renderWindow = reducer.items.count
        }
        scrollController.handleScrollTarget { [weak self] target in
            self?.prepareNavigationArrivalHaptic()
            self?.issueOwnedScrollCommand(id: target, anchor: .top, animated: false)
        }
    }

    private func consumeOwnedInitialScrollIfNeeded(
        reducer _: TimelineReducer,
        sessionManager: ChatSessionManager?,
        projection: QuietTimelineProjection,
        bottomItemID: String?
    ) {
        guard let scrollController, scrollController.scrollTargetID == nil else { return }
        if let sessionManager, sessionManager.needsInitialScroll {
            sessionManager.needsInitialScroll = false
            scrollController.needsInitialScroll = true
        }
        guard scrollController.needsInitialScroll else { return }
        guard let bottomItemID else { return }
        guard let placement = scrollController.initialPlacement(
            availableFullTimelineItemIDs: projection.fullTimelineItemIDs,
            bottomItemID: bottomItemID
        ) else {
            return
        }

        switch placement {
        case .bottom(let itemID):
            issueOwnedScrollCommand(id: itemID, anchor: .bottom, animated: false)
        case .viewport(let restoration):
            if let itemIndex = projection.fullTimelineItemIDs.firstIndex(of: restoration.itemID) {
                ownedClock.renderWindow = max(
                    ownedClock.renderWindow,
                    projection.fullTimelineItemIDs.count - itemIndex
                )
            }
            issueOwnedScrollCommand(
                id: restoration.itemID,
                anchor: .viewport(relativeY: restoration.relativeY),
                animated: false
            )
        }
    }

    private func consumeOwnedScrollToBottomIfNeeded(bottomItemID: String?) {
        guard let scrollController else { return }
        let nonce = scrollController.scrollToBottomNonce
        guard nonce != ownedClock.lastScrollToBottomNonce else { return }
        ownedClock.lastScrollToBottomNonce = nonce
        guard let bottomItemID else { return }
        issueOwnedScrollCommand(id: bottomItemID, anchor: .bottom, animated: true)
    }

    private func handleOwnedQuietToggle(_ turnID: String) {
        ownedClock.expandedQuietTurnIDs.formSymmetricDifference([turnID])
        applyOwnedProjection()
    }

    private func handleOwnedShowEarlier() {
        guard let config = ownedClock.lastConfiguration else { return }
        let reducer = config.reducer
        switch TimelineRenderWindowPolicy.showEarlierAction(
            currentWindow: ownedClock.renderWindow,
            totalItems: reducer.items.count,
            step: config.renderWindowStep,
            hasOlderServerPage: config.sessionManager?.hasOlderTracePage ?? config.hasOlderServerPage
        ) {
        case .revealLocal(let newWindow):
            ownedClock.renderWindow = newWindow
            applyOwnedProjection()
        case .fetchOlderPage:
            let loadOlderPage = config.loadOlderPage
            let step = config.renderWindowStep
            Task { @MainActor [weak self] in
                guard let self, let loadOlderPage else { return }
                let didLoad = await loadOlderPage()
                if didLoad {
                    self.ownedClock.renderWindow = min(
                        reducer.items.count,
                        self.ownedClock.renderWindow + step
                    )
                    self.applyOwnedProjection()
                }
            }
        case .none:
            break
        }
    }
}
