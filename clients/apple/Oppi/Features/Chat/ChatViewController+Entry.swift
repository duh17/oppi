import UIKit

// A link to one entry of this chat (`oppi://session/<id>?at=<entry>`): the chat shows it as a row picked in
// its outline shows, wherever in its history it lies.

extension ChatViewController {
    /// Shows the entry a link opened this chat at (`ScenePanes.pendingEntry`), once the chat holds what its
    /// server has now and has taken its first place: a jump before that would be undone by it. Read in the
    /// update pass, so a chat already on screen shows it too.
    func openPendingEntry() {
        guard appNavigation.panes.pendingEntry(for: sessionId) != nil,
              sessionManager.showsHostState, !sessionManager.needsInitialScroll, !scrollController.needsInitialScroll,
              !AppScenePhase.shared.pausesTimelinePresentation else { return }
        Task { @MainActor [weak self] in
            guard let self, viewIfLoaded?.window != nil,
                  let entry = appNavigation.panes.takePendingEntry(for: sessionId) else { return }
            await Self.show(entry: entry, manager: sessionManager, scrollController: scrollController, connection: connection)
        }
    }

    /// An entry that isn't there leaves the chat at its end; one a page of history was missing for leaves it
    /// where it is, and says so.
    static func show(
        entry: Int, manager: ChatSessionManager, scrollController: ChatScrollController, connection: ServerConnection
    ) async {
        let (outcome, rowId) = await manager.loadOlderHistory(throughEntry: entry)
        if let rowId {
            scrollController.scrollTargetID = rowId
            return
        }
        if outcome == .notInHistory { scrollController.requestScrollToBottom() }
        reportOlderHistoryJump(outcome, connection: connection)
    }
}
