import Observation
import UIKit

/// Older rows a chat loads by itself while its rows don't fill the screen. With nothing to
/// scroll, the scroll delegate never asks for them.
struct EarlierRowsAutoFill {
    /// A check is owed: on the next turn, once a finger lifts, or once the chat can be read.
    var isCheckScheduled = false
    /// The older page in flight, whoever asked for it.
    var request: UUID?
    /// Where an older page last did not come: nothing asks there again by itself.
    var failure: ChatSessionManager.OlderHistoryPosition?
}

extension ChatTimelineController {
    /// The load-more row offers a retry instead of a spinner.
    var earlierRowsFailed: Bool {
        guard let failure = earlierRowsAutoFill.failure else { return false }
        return failure == ownedClock.lastConfiguration?.sessionManager?.olderHistoryPosition
    }

    /// Runs after every layout pass, so it only reads the geometry that pass left and puts
    /// the rest off to a later turn.
    func fillShortTimelineIfNeeded() {
        guard !earlierRowsAutoFill.isCheckScheduled, earlierRowsAutoFill.request == nil,
              let collectionView, collectionView.window != nil, isShorterThanScreen(collectionView) else { return }
        scheduleEarlierRowsCheck()
    }

    private func isShorterThanScreen(_ collectionView: UICollectionView) -> Bool {
        guard currentIDs.first == Self.loadMoreID else { return false }
        let insets = collectionView.adjustedContentInset
        let visibleHeight = collectionView.bounds.height - insets.top - insets.bottom
        // The load-more row and its gap go once nothing older is left: they fill nothing.
        let loadMoreHeight = collectionView.collectionViewLayout
            .layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.size.height ?? 0
        let rowsHeight = collectionView.contentSize.height - loadMoreHeight - ChatTimelineCachedHeightLayout.interItemSpacing
        return visibleHeight > 0 && rowsHeight < visibleHeight - 0.5
    }

    private func scheduleEarlierRowsCheck(after delay: TimeInterval = 0) {
        earlierRowsAutoFill.isCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.fillShortTimeline()
        }
    }

    private func fillShortTimeline() {
        earlierRowsAutoFill.isCheckScheduled = false
        guard let config = ownedClock.lastConfiguration, let collectionView, let window = collectionView.window else { return }
        guard isReadable(config, in: window) else {
            earlierRowsAutoFill.isCheckScheduled = true
            withObservationTracking {
                _ = isReadable(config, in: window)
            } onChange: { [weak self] in
                Task { @MainActor in self?.fillShortTimeline() }
            }
            return
        }
        // Rows that land under a finger push the end of the chat off screen, and a resting
        // finger lifts without a scroll callback.
        guard !collectionView.isTracking, !collectionView.isDragging, !collectionView.isDecelerating else {
            scheduleEarlierRowsCheck(after: 0.25)
            return
        }
        collectionView.layoutIfNeeded()
        guard isShorterThanScreen(collectionView) else { return }
        showEarlierRows(isAutomatic: true)
    }

    private func isReadable(_ config: ChatTimelineConfiguration, in window: UIWindow) -> Bool {
        guard AppScenePhase.shared.phase(of: window.windowScene) == .active, !AppLockService.shared.isLocked else { return false }
        guard let serverId = config.serverId else { return true }
        let locks = ScopedLockService.shared
        return !locks.isLocked(locks.sessionTarget(serverId: serverId, sessionId: config.sessionId, workspaceId: config.workspaceId))
    }

    /// Reveals hidden local rows at once, or asks the server for one older page.
    func showEarlierRows(isAutomatic: Bool) {
        guard let config = ownedClock.lastConfiguration else { return }
        switch TimelineRenderWindowPolicy.showEarlierAction(
            currentWindow: ownedClock.renderWindow,
            totalItems: config.reducer.items.count,
            step: config.renderWindowStep,
            hasOlderServerPage: config.sessionManager?.hasOlderTracePage ?? config.hasOlderServerPage
        ) {
        case .revealLocal(let newWindow):
            ownedClock.renderWindow = newWindow
            applyOwnedProjection()
        case .fetchOlderPage:
            guard !(isAutomatic && earlierRowsFailed) else { return }
            fetchOlderPage(config, isAutomatic: isAutomatic)
        case .none:
            break
        }
    }

    private func fetchOlderPage(_ config: ChatTimelineConfiguration, isAutomatic: Bool) {
        // Before its snapshot a durable chat has nothing to page from; the snapshot brings the next check.
        guard earlierRowsAutoFill.request == nil, config.sessionManager?.awaitsConversationSnapshot != true,
              let loadOlderPage = config.loadOlderPage else { return }
        let position = config.sessionManager?.olderHistoryPosition
        let request = UUID()
        earlierRowsAutoFill.request = request
        setEarlierRowsFailure(nil)
        Task { @MainActor [weak self] in
            let didLoad = await loadOlderPage(isAutomatic)
            // Another chat took the timeline over meanwhile.
            guard let self, earlierRowsAutoFill.request == request else { return }
            earlierRowsAutoFill.request = nil
            // A page that landed, or was dropped because the history moved, is no failure.
            setEarlierRowsFailure(config.sessionManager?.olderHistoryPosition == position ? position : nil)
            if didLoad {
                ownedClock.renderWindow = min(config.reducer.items.count, ownedClock.renderWindow + config.renderWindowStep)
            }
            applyOwnedProjection()
        }
    }

    private func setEarlierRowsFailure(_ failure: ChatSessionManager.OlderHistoryPosition?) {
        guard earlierRowsAutoFill.failure != failure else { return }
        earlierRowsAutoFill.failure = failure
        if let collectionView { reconfigureItems([Self.loadMoreID], in: collectionView) }
    }
}
