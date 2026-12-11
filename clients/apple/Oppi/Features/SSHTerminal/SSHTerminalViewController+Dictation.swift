import UIKit

/// Cached placement snapshot so `updateDictationTailPlacement()` avoids
/// redundant constraint writes and `setNeedsLayout()` calls per PTY chunk.
struct DictationPlacementSnapshot: Equatable {
    let isHidden: Bool
    let atTop: Bool
    let topClearance: CGFloat
    let availableHeight: CGFloat
}

/// Dictation bubble layout constraints and placement state owned by
/// `SSHTerminalViewController` (`SSHTerminalViewController+Dictation.swift`).
struct DictationPlacementState {
    var atBottom: NSLayoutConstraint?
    var atTop: NSLayoutConstraint?
    var topBound: NSLayoutConstraint?
    var bottomBound: NSLayoutConstraint?
    var placedAtTop: Bool?
    var hasMoved = false
    var lastApplied: DictationPlacementSnapshot?
    var lastPaneKey: SSHTerminalDictationPaneKey?
}

extension SSHTerminalViewController {
    var dictationTailAtBottom: NSLayoutConstraint? {
        get { dictationPlacement.atBottom }
        set { dictationPlacement.atBottom = newValue }
    }
    var dictationTailAtTop: NSLayoutConstraint? {
        get { dictationPlacement.atTop }
        set { dictationPlacement.atTop = newValue }
    }
    var dictationTailTopBound: NSLayoutConstraint? {
        get { dictationPlacement.topBound }
        set { dictationPlacement.topBound = newValue }
    }
    var dictationTailBottomBound: NSLayoutConstraint? {
        get { dictationPlacement.bottomBound }
        set { dictationPlacement.bottomBound = newValue }
    }
    var dictationBubblePlacedAtTop: Bool? {
        get { dictationPlacement.placedAtTop }
        set { dictationPlacement.placedAtTop = newValue }
    }
    var dictationBubbleHasMoved: Bool {
        get { dictationPlacement.hasMoved }
        set { dictationPlacement.hasMoved = newValue }
    }
    var lastAppliedDictationPlacement: DictationPlacementSnapshot? {
        get { dictationPlacement.lastApplied }
        set { dictationPlacement.lastApplied = newValue }
    }
    var lastDictationPaneKey: SSHTerminalDictationPaneKey? {
        get { dictationPlacement.lastPaneKey }
        set { dictationPlacement.lastPaneKey = newValue }
    }
}

/// Terminal screen wiring for the growing dictation bubble: identity-keyed
/// per-pane draft scoping, one-shot stable cursor-avoiding placement (with
/// cached constraint updates, grid-output re-check, and Rex minimap clearance),
/// overlay top/bottom bounds, Back to Live clearance, paste confirmation
/// routing for Insert/Send, Copy, in-place Dismiss + Undo, and shared Show.
extension SSHTerminalViewController {
    /// Registry identity of this terminal (`profileID`, `folder`, `rexSession`),
    /// when backed by a saved profile (nil for standalone previews/tests).
    var currentDictationTerminalIdentity: SSHTerminalIdentity? {
        if let terminalIdentityOverride { return terminalIdentityOverride }
        return session?.terminalIdentity(for: channel)
    }

    /// Terminal bucket for dictation draft storage (`SSHTerminalIdentity`, or
    /// an ephemeral UUID for standalone previews/tests without a host profile).
    var currentDictationTerminal: SSHTerminalDictationPaneKey.Terminal {
        if let identity = currentDictationTerminalIdentity {
            return .registered(identity)
        }
        return .ephemeral(ephemeralDictationTerminalID)
    }

    /// Stable identity of the currently shown terminal pane.
    var currentDictationPaneKey: SSHTerminalDictationPaneKey {
        let blockID = channel.rex?.state.shown ?? channel.presented
        return SSHTerminalDictationPaneKey(terminal: currentDictationTerminal, blockID: blockID)
    }

    func syncDictationPane() {
        let paneKey = currentDictationPaneKey
        dictation.setActivePane(paneKey)
        if lastDictationPaneKey != paneKey {
            lastDictationPaneKey = paneKey
            dictationBubblePlacedAtTop = nil
            dictationBubbleHasMoved = false
            lastAppliedDictationPlacement = nil
        }
    }

    func clearDictationDraftsForEndedTerminal() {
        if let identity = currentDictationTerminalIdentity {
            dictation.draftStore.clearTerminal(identity)
        } else {
            dictation.draftStore.clearTerminal(currentDictationTerminal)
        }
    }

    /// Clears this terminal's drafts when leaving the screen if the registry no
    /// longer holds its identity (after Disconnect or a dropped connection), or
    /// always for an ephemeral standalone terminal bucket.
    func clearDictationDraftsOnLeave() {
        switch currentDictationTerminal {
        case .registered(let identity):
            session?.registry.clearDictationDraftsIfUnheld(for: identity)
        case .ephemeral:
            dictation.draftStore.clearTerminal(currentDictationTerminal)
        }
    }

    func clearDictationDraft(forRexBlock blockID: String) {
        let key = SSHTerminalDictationPaneKey(terminal: currentDictationTerminal, blockID: blockID)
        dictation.draftStore.clearPane(key)
    }

    /// Single source of truth for the dictation bubble's height budget:
    /// `overlay.bounds.height` minus any extra top clearance beyond the 8 pt margin.
    func dictationAvailableHeight(topClearance: CGFloat? = nil) -> CGFloat {
        let overlayHeight = overlay.bounds.height
        guard overlayHeight > 0 else { return 0 }
        let clearance = topClearance ?? dictationTopClearance()
        return max(overlayHeight - (clearance - 8), 44)
    }

    func installDictationTailConstraints() {
        let tailPreferredWidth = dictationTail.widthAnchor.constraint(equalTo: overlay.widthAnchor, constant: -24)
        tailPreferredWidth.priority = .required - 1
        let tailTopBound = dictationTail.topAnchor.constraint(greaterThanOrEqualTo: overlay.topAnchor, constant: 8)
        let tailBottomBound = dictationTail.bottomAnchor.constraint(lessThanOrEqualTo: overlay.bottomAnchor, constant: -8)
        let tailAtBottom = dictationTail.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -8)
        tailAtBottom.priority = .required - 1
        let tailAtTop = dictationTail.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 8)
        tailAtTop.priority = .required - 1
        dictationTailTopBound = tailTopBound
        dictationTailBottomBound = tailBottomBound
        dictationTailAtBottom = tailAtBottom
        dictationTailAtTop = tailAtTop
        let backBottom = backToLive.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -8)
        backToLiveAtBottom = backBottom
        backToLiveAboveBubble = backToLive.bottomAnchor.constraint(equalTo: dictationTail.topAnchor, constant: -8)
        NSLayoutConstraint.activate([
            dictationTail.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            tailPreferredWidth,
            dictationTail.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, constant: -24),
            dictationTail.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            tailTopBound,
            tailBottomBound,
            tailAtBottom,
            backBottom,
        ])
    }

    func wireDictationTail() {
        dictation.makeTerminalAliveCheck = { [weak self] in
            guard let self else { return { false } }
            let channel = self.channel
            let identity = self.currentDictationTerminalIdentity
            let registry = self.session?.registry
            return { [weak self, weak channel, weak registry] in
                if channel?.hasScreen == true { return true }
                if let identity, let registry {
                    return registry.hasTerminal(for: identity)
                }
                if registry == nil, let channel {
                    return !channel.ended && self?.isLeaving != true
                }
                return false
            }
        }
        dictation.startFailed = { [weak self] message in
            self?.errorAlerts.show(title: "Couldn't Start Dictation", message: message)
        }
        rexMinimap.onVisibilityChange = { [weak self] in
            self?.updateDictationTailPlacement()
        }
        dictationTail.onInsert = { [weak self] in self?.insertDictation() }
        dictationTail.onSend = { [weak self] in self?.sendDictation() }
        dictationTail.onCopy = { [weak self] in self?.copyDictation() }
        dictationTail.onDismiss = { [weak self] in
            guard let self else { return }
            if self.dictation.discardDraft() {
                self.setNeedsUpdateProperties()
            }
        }
        dictationTail.onUndoDiscard = { [weak self] in
            guard let self else { return }
            if self.dictation.restoreDiscardedDraft() {
                self.setNeedsUpdateProperties()
            }
        }
        dictationTail.onShowFinalPass = { [weak self] sourceView in
            self?.presentDictationFinalPassChanges(from: sourceView)
        }
        dictationTail.onUndoFinalPass = { [weak self] in
            guard let self else { return }
            if self.dictation.undoFinalPass() {
                self.setNeedsUpdateProperties()
            }
        }
    }

    func updateDictationTail(
        state: SSHTerminalDictation.BubbleState?,
        colors: ComposerThemeColors
    ) {
        guard let state else {
            if !dictationTail.isHidden {
                dictationTail.isHidden = true
                dictationTail.reset()
            }
            updateDictationTailPlacement()
            return
        }
        dictationTail.isHidden = false
        dictationTail.apply(
            state: state,
            colors: colors,
            availableTerminalHeight: dictationAvailableHeight()
        )
        updateDictationTailPlacement()
    }

    /// Stable cursor-avoiding placement:
    /// - Decides once when the bubble appears using its largest review size
    ///   (40% cap + notice + actions), preferring bottom if clear, else top if
    ///   clear, else the side away from the cursor's midpoint when neither side
    ///   can clear the largest review size (e.g. landscape + keyboard).
    /// - While up, moves only if the live cursor row enters the bubble's current
    ///   area, and never flips back while the bubble stays visible.
    /// - Keeps a top bubble below any visible top banner and the Rex minimap,
    ///   lifts Back to Live above a bottom bubble, and skips constraint writes
    ///   when the placement snapshot did not change.
    func updateDictationTailPlacement() {
        guard !dictationTail.isHidden else {
            dictationBubblePlacedAtTop = nil
            dictationBubbleHasMoved = false
            let snapshot = DictationPlacementSnapshot(isHidden: true, atTop: false, topClearance: 8, availableHeight: 0)
            guard lastAppliedDictationPlacement != snapshot else { return }
            lastAppliedDictationPlacement = snapshot
            backToLiveAboveBubble?.isActive = false
            backToLiveAtBottom?.isActive = true
            return
        }

        let overlayHeight = overlay.bounds.height
        guard overlayHeight > 44 else { return }
        let topClearance = dictationTopClearance()
        let usableHeight = dictationAvailableHeight(topClearance: topClearance)
        let cursorBand: (top: CGFloat, bottom: CGFloat)? = gridView.flatMap { grid in
            guard channel.engine.following else { return nil }
            let row = CGFloat(channel.engine.cursorCell.row)
            let top = row * grid.cellSize.height
            return (top: top, bottom: (row + 1) * grid.cellSize.height)
        }

        if dictationBubblePlacedAtTop == nil {
            let maxReviewHeight = SSHTerminalDictationTailView.maximumReviewHeight(
                availableTerminalHeight: usableHeight,
                traitCollection: traitCollection
            )
            let startAtTop: Bool
            if let cursorBand {
                let bottomClears = cursorBand.bottom <= overlayHeight - (maxReviewHeight + 16)
                let topClears = cursorBand.top >= topClearance + maxReviewHeight + 8
                if bottomClears {
                    startAtTop = false
                } else if topClears {
                    startAtTop = true
                } else {
                    // Neither side clears the largest review size: start on the side
                    // away from the cursor midpoint (bottom if cursor is in top half).
                    let cursorMidY = (cursorBand.top + cursorBand.bottom) / 2
                    startAtTop = cursorMidY >= overlayHeight / 2
                }
            } else {
                startAtTop = false
            }
            dictationBubblePlacedAtTop = startAtTop
            dictationBubbleHasMoved = false
        } else if !dictationBubbleHasMoved, let currentlyAtTop = dictationBubblePlacedAtTop, let cursorBand {
            let currentHeight = currentDictationBubbleHeight()
            let cursorMidY = (cursorBand.top + cursorBand.bottom) / 2
            if !currentlyAtTop {
                let bubbleTop = overlayHeight - 8 - currentHeight
                let topClears = cursorBand.top >= topClearance + currentHeight
                if cursorBand.bottom > bubbleTop, topClears || cursorMidY >= overlayHeight / 2 {
                    dictationBubblePlacedAtTop = true
                    dictationBubbleHasMoved = true
                }
            } else {
                let bubbleBottom = topClearance + currentHeight
                let bottomClears = cursorBand.bottom <= overlayHeight - 8 - currentHeight
                if cursorBand.top < bubbleBottom, bottomClears || cursorMidY < overlayHeight / 2 {
                    dictationBubblePlacedAtTop = false
                    dictationBubbleHasMoved = true
                }
            }
        }

        let atTop = dictationBubblePlacedAtTop ?? false
        let snapshot = DictationPlacementSnapshot(
            isHidden: false,
            atTop: atTop,
            topClearance: topClearance,
            availableHeight: usableHeight
        )
        guard lastAppliedDictationPlacement != snapshot else { return }
        lastAppliedDictationPlacement = snapshot

        dictationTailTopBound?.constant = topClearance
        dictationTailAtTop?.constant = topClearance
        dictationTailAtBottom?.isActive = !atTop
        dictationTailAtTop?.isActive = atTop
        backToLiveAtBottom?.isActive = atTop
        backToLiveAboveBubble?.isActive = !atTop
        dictationTail.updateAvailableTerminalHeight(usableHeight)
        overlay.setNeedsLayout()
    }

    private func dictationTopClearance() -> CGFloat {
        var clearance: CGFloat = 8
        let hasTopBanner = topStack.arrangedSubviews.contains { !$0.isHidden }
        if hasTopBanner {
            let stackBottom: CGFloat
            if topStack.frame.height > 1 {
                stackBottom = topStack.frame.maxY
            } else {
                let width = max(overlay.bounds.width, 200)
                let height = topStack.systemLayoutSizeFitting(
                    CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                    withHorizontalFittingPriority: .required,
                    verticalFittingPriority: .fittingSizeLevel
                ).height
                stackBottom = 8 + height
            }
            clearance = max(clearance, stackBottom + 8)
        }
        if rexMinimap.isShown {
            clearance = max(clearance, 8 + SSHTerminalRexMinimapView.size.height + 8)
        }
        return clearance
    }

    private func currentDictationBubbleHeight() -> CGFloat {
        if dictationTail.bounds.height > 1 {
            return dictationTail.bounds.height
        }
        let width = min(max(overlay.bounds.width - 24, 200), 560)
        return max(
            dictationTail.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height,
            44
        )
    }

    /// Routes Insert through `requestPaste` so unsafe multiline/control pastes
    /// ask first (preventing newlines from running in programs without
    /// bracketed paste), clearing the active pane's draft only once pasted.
    func insertDictation() {
        guard dictation.activePaneKey == currentDictationPaneKey,
              let text = dictation.pendingActionText else { return }
        requestPaste(text) { [weak self] in
            guard let self else { return }
            self.dictation.clearDiscardedDraft()
            self.dictation.clearDraft()
            self.gridView?.resetTextInput()
            self.setNeedsUpdateProperties()
        }
    }

    /// Routes Send through `requestPaste` and sends Return in `onSent` once the
    /// paste succeeds (and after confirmation when needed).
    func sendDictation() {
        guard dictation.activePaneKey == currentDictationPaneKey,
              let text = dictation.pendingActionText else { return }
        requestPaste(text) { [weak self] in
            guard let self else { return }
            self.channel.keys(SSHTerminalBarAction.enter.strokes)
            self.dictation.clearDiscardedDraft()
            self.dictation.clearDraft()
            self.gridView?.resetTextInput()
            self.setNeedsUpdateProperties()
        }
    }

    func copyDictation() {
        guard dictation.activePaneKey == currentDictationPaneKey else { return }
        let count = dictation.draftText.count
        if dictation.copy() {
            showCopyNotice(length: count)
            setNeedsUpdateProperties()
        }
    }

    func presentDictationFinalPassChanges(from sourceView: UIView) {
        guard let finalPass = dictation.finalPass else { return }
        let arrowDirections: UIPopoverArrowDirection = dictationTailAtTop?.isActive == true ? .up : .down
        ComposerFinalPassChangesViewController.present(
            finalPass: finalPass,
            colors: dictationThemeColors,
            arrowDirections: arrowDirections,
            onUndo: { [weak self] in
                guard let self else { return }
                if self.dictation.undoFinalPass() {
                    self.setNeedsUpdateProperties()
                }
            },
            from: self,
            sourceView: sourceView
        )
    }
}
