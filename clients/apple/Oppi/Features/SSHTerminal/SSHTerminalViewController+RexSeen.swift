import Foundation

/// Per-pane seen tracking for Rex panes viewed in `SSHTerminalViewController`.
///
/// Marks the active Rex pane as viewed while the terminal screen is visible and
/// foregrounded, and clears the viewing slot (marking the outgoing pane seen
/// through its newest outcome) on pane switch, screen disappear, channel swap,
/// backgrounding, or pane hide.
extension SSHTerminalViewController {
    /// Seen timestamp for the currently shown Rex pane, or `.distantFuture` for
    /// a plain (non-Rex) SSH terminal.
    var currentRexPaneSeenAt: Date? {
        guard let model = channel.rex else { return .distantFuture }
        return rexSeen.store.seenAt(sessionID: model.sessionID, blockID: model.state.shown)
    }

    /// Updates `rexSeen` to reflect whether this screen is actively viewing a
    /// Rex pane right now.
    func syncRexPaneSeen(active: Bool) {
        let previousOutcomeAt = previousRexViewingOutcomeAt()
        guard active, let model = channel.rex else {
            rexSeen.store.setViewing(
                sessionID: nil,
                blockID: nil,
                viewer: rexSeen.id,
                previousOutcomeAt: previousOutcomeAt
            )
            return
        }
        let shown = model.state.shown
        rexSeen.store.setViewing(
            sessionID: model.sessionID,
            blockID: shown,
            viewer: rexSeen.id,
            outcomeAt: rexPaneOutcomeAt(sessionID: model.sessionID, blockID: shown),
            previousOutcomeAt: previousOutcomeAt
        )
    }

    /// Newest known outcome timestamp for `(sessionID, blockID)` across Rex's
    /// live session state, the monitor snapshot, and this terminal's own OSC
    /// 7501 store (when it is the shown pane).
    func rexPaneOutcomeAt(sessionID: String, blockID: String) -> Date? {
        var candidates: [Date] = []
        if let model = channel.rex, model.sessionID == sessionID {
            if let time = model.state.panes.first(where: { $0.blockID == blockID })?.lastActivity {
                candidates.append(time)
            }
            if model.state.shown == blockID, let time = channel.programStatus.latestSince {
                candidates.append(time)
            }
        }
        if let time = rex.snapshot?.pane(session: sessionID, block: blockID)?.lastActivity {
            candidates.append(time)
        }
        return candidates.max()
    }

    private func previousRexViewingOutcomeAt() -> Date? {
        guard let previous = rexSeen.store.viewingPane(for: rexSeen.id) else { return nil }
        return rexPaneOutcomeAt(sessionID: previous.sessionID, blockID: previous.blockID)
    }

    /// What the Rex pane switcher's icon says (`SSHTerminalRexPillStatus`): the
    /// shown pane's program status and OSC 9;4 progress, and how many other
    /// panes need you; none of it when the person turned it off.
    func rexPillStatus(headline: SessionStatusKind?, progress: SSHTerminalProgressReport?) -> SSHTerminalRexPillStatus {
        guard rexPanelSettings.showsStatusOnIcon else { return .none }
        let state = channel.rex?.state
        let shownStatus = state?.panes.first { $0.blockID == state?.shown }?.status(seenAt: currentRexPaneSeenAt)
        return SSHTerminalRexPillStatus(
            // The terminal's own OSC 7501 reports, else what Rex reports for the pane.
            headline: headline ?? shownStatus,
            progress: progress,
            needsYou: rex.failure == nil
                ? SSHTerminalRexPanelContent.needsYou(state: state, snapshot: rex.snapshot, sessionID: channel.rex?.sessionID) : 0
        )
    }
}
