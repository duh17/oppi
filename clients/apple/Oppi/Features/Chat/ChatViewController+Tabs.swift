import UIKit

// The chat's panels as tabs (`ChatTabsSwitch`): what opens, shows, closes,
// keeps and steps, and what its attached leaf and stack back gestures do while
// a tab covers the chat.

extension ChatViewController {
    /// Whether this chat keeps panels as tabs: the switch allows it, the chat
    /// sits in a pane host's primary, and the window is wide or the switch
    /// covers compact screens without a system rail.
    var usesTabs: Bool {
        let level = ChatTabsSwitch.level
        guard level != .off, PaneHostController.hosting(self) != nil else { return false }
        return AdaptiveWidth.isWide(traitCollection)
            || (level == .everywhere && !SystemVerticalBar.traitIsActive(traitCollection))
    }

    /// Whether the shown tab is drawn under the bar, covering the chat.
    var tabCoversChat: Bool { attachedLeaf.isUnderBar }

    /// Shows an open tab, or the chat for nil, closing nothing.
    func showTab(_ panel: ChatPanel?) {
        guard usesTabs else { return }
        model.tabs.show(panel)
        syncShownPanel()
        writeTabs()
    }

    /// Closes a tab. A closed shown tab is followed by the chat when it
    /// covers the chat, else by its neighbour.
    func closeTab(_ panel: ChatPanel) {
        guard usesTabs else { return }
        let closed = model.tabs.close(panel, then: tabCoversChat ? .chat : .neighbour)
        guard closed else { return }
        cleanClosedTabs([panel])
        syncShownPanel()
        writeTabs()
    }

    /// Closes every tab other than `panel`.
    func closeOtherTabs(than panel: ChatPanel) {
        guard usesTabs else { return }
        let closed = model.tabs.closeOthers(than: panel)
        cleanClosedTabs(closed)
        syncShownPanel()
        writeTabs()
    }

    /// Keeps a preview tab as a tab of its own.
    func keepTab(_ panel: ChatPanel) {
        guard usesTabs else { return }
        model.tabs.keep(panel)
        writeTabs()
    }

    /// Walks the row "chat, then the open tabs", stopping at both ends.
    func stepTab(by delta: Int) {
        guard usesTabs else { return }
        model.tabs.step(by: delta)
        syncShownPanel()
        writeTabs()
    }

    /// Called in `updateProperties()` just before `updateAttachedLeaf()`. With the switch off it does nothing, and
    /// outside a pane host there are no tabs.
    func updateTabs() {
        let level = ChatTabsSwitch.level
        guard level != .off, PaneHostController.hosting(self) != nil else { return }
        let uses = usesTabs
        attachedLeaf.keepLimit = uses ? 2 : 0
        attachedLeaf.coversBelowBar = uses
            && level == .everywhere
            && !SystemVerticalBar.traitIsActive(traitCollection)
        if uses { enterTabs() } else { leaveTabs() }
        if !uses || didRestoreTabs, appNavigation.panes.takeReveal(for: sessionId), uses { showItself() }

        let covered = tabCoversChat
        if covered != view.accessibilityElementsHidden {
            view.accessibilityElementsHidden = covered
            // The field being typed in is behind the tab now.
            if covered { view.endEditing(true) }
        }
        updateTabPopHold()
    }

    /// Brings the remembered tabs back, once, and takes in the panel that was open as the window became wide enough
    /// for tabs.
    private func enterTabs() {
        let enters = !tabsInUse
        tabsInUse = true
        var tabs = model.tabs
        var closed: [ChatPanel] = []
        let restores = !didRestoreTabs && resolvedServerId != nil
        if restores, let serverId = resolvedServerId {
            didRestoreTabs = true
            let key = ChatTabsKey(serverId: serverId, sessionId: sessionId)
            if let stored = appNavigation.panes.chatTabs.tabs(for: key) {
                let own = tabs
                tabs = stored.map { $0.commenting(in: .activeSession(reviewCommentSelectionRouter)) }
                for panel in own.order { closed += tabs.open(panel, preview: panel == own.preview) }
                if !own.order.isEmpty { tabs.show(own.shown) }
            }
        }
        if enters, let open = model.panel { closed += tabs.open(open, preview: open.opensAsPreview) }
        // `showPanel` while the chat was held under a lock (with no pane host, so no tabs) changes the panel alone;
        // the shown tab decides when the chat comes back.
        guard enters || restores || model.panel != model.tabs.shown else { return }
        if tabs != model.tabs { model.tabs = tabs }
        cleanClosedTabs(closed)
        syncShownPanel()
        writeTabs()
    }

    /// The window is too narrow for tabs. The open panel goes on as it does there (`updateAttachedLeaf`) and is closed
    /// there, so it is no tab meanwhile; the others wait.
    private func leaveTabs() {
        guard tabsInUse else { return }
        tabsInUse = false
        guard let shown = model.tabs.shown else { return }
        _ = model.tabs.close(shown, then: .chat)
        writeTabs()
    }

    /// Somebody asked for the chat itself (a notification, a link): no tab comes over it, neither the one it had nor
    /// the panel a relaunch brings back. Beside it they are in nobody's way.
    private func showItself() {
        if let shown = model.tabs.shown, wouldCover(shown) { showTab(nil) }
        if let waiting = appNavigation.panes.pendingPanel(for: sessionId).flatMap(ChatPanel.init(waiting:)), wouldCover(waiting) {
            _ = appNavigation.panes.takePendingPanel(for: sessionId)
        }
    }

    private func wouldCover(_ panel: ChatPanel) -> Bool {
        attachedLeaf.opensUnderBar(PaneReadingWidth.widths(for: panelRole(panel)))
    }

    /// A covering tab's Back closes the tab, so the stack's own swipes rest. Not during a transition: that may be the
    /// swipe that brings the chat back, and switching it off would end it.
    private func updateTabPopHold(afterTransition: Bool = false) {
        guard tabCoversChat else { return tabPopHold.hold(nil) }
        if !afterTransition, let transitionCoordinator {
            transitionCoordinator.animate(alongsideTransition: nil) { [weak self] _ in
                self?.updateTabPopHold(afterTransition: true)
            }
            return
        }
        tabPopHold.hold(screen.navigationController, edge: true)
    }

    // MARK: - Helpers

    /// `panel` always equals the shown tab while tabs are in use. Share starts anew each time it shows
    /// (`shareSessionFromTitleMenu`), so the leaf keeps no old one.
    func syncShownPanel() {
        guard model.panel != model.tabs.shown else { return }
        if model.panel == .share { attachedLeaf.forget(AnyHashable(ChatPanel.share)) }
        model.panel = model.tabs.shown
    }

    /// Every tab that closes, by any way, runs its cleanup and is dropped
    /// from the leaf before the leaf shows anything else.
    func cleanClosedTabs(_ closed: [ChatPanel]) {
        for panel in closed {
            switch panel {
            case .share:
                cancelSharePreflight()
            case .reader(let target):
                root?.chatReaderPayloadStore.remove(target)
            default:
                break
            }
            attachedLeaf.forget(AnyHashable(panel))
        }
    }

    /// Writes the tabs this chat remembers, without the ones that do not survive their chat, and nothing that leads
    /// back to this chat. An incognito chat never writes, nor one whose session is not known yet.
    func writeTabs() {
        guard let session, session.ephemeral != true, let serverId = resolvedServerId else { return }
        var saved = model.tabs
        for panel in saved.order where !panel.survivesItsChat {
            _ = saved.close(panel, then: .chat)
        }
        appNavigation.panes.chatTabs.store(
            saved.map { $0.commenting(in: nil) },
            for: ChatTabsKey(serverId: serverId, sessionId: sessionId)
        )
    }
}

private extension ChatPanel {
    /// The panel waiting for a chat (`ScenePanes.pendingPanel`), as `openPendingPanel` opens it.
    init?(waiting route: PaneRoute) {
        switch route {
        case .files: self = .files
        case .git: self = .git
        case .panel(_, let id, _, let page): self = .panel(id, page: page)
        case .read(_, let url): self = .read(url)
        default: return nil
        }
    }

    /// The same panel; a comment made in it goes to `scope`.
    func commenting(in scope: ReviewCommentSelectionScope?) -> ChatPanel {
        guard case .timeline(var target) = self else { return self }
        target.reviewCommentSelectionScope = scope
        return .timeline(target)
    }
}
