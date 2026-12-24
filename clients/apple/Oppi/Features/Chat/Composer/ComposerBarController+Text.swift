import UIKit

/// The draft's text view: its styled content, focus, and measured height.
extension ComposerBarController {
    func applyTextView(content: ComposerBarContent, colors: ComposerThemeColors) {
        // A call's live transcript stands in for the draft until it is sent; the draft
        // comes back when the user stops talking.
        let transcript = callTranscript
        let sentTurnID = content.liveVoiceCall?.sentTurnID
        if ComposerPolicy.liftsSentCallTranscript(
            previousTranscript: shownCallTranscript,
            transcript: transcript,
            previousSentTurnID: shownCallSentTurnID,
            sentTurnID: sentTurnID
        ) {
            liftSentTranscript(reduceMotion: content.reduceMotion)
        }
        shownCallTranscript = transcript
        shownCallSentTurnID = sentTurnID
        let visible = transcript ?? ComposerShared.visibleComposerText(composerDisplayText)
        let ask = content.askRequest
        let callStatus = ask == nil && content.placeholderOverride == nil
            ? content.liveVoiceCall?.status
            : nil
        let isListening = content.voiceInputManager.map {
            ($0.isRecording || $0.isPreparing) && ComposerShared.ownsVoiceInput($0, owner: .inlineComposer)
        } ?? false
        placeholderLabel.text = callStatus ?? (isListening ? nil : content.placeholderOverride)
            ?? ComposerPolicy.composerPlaceholder(
                askRequest: ask,
                askQuestion: askFieldState?.question,
                askPicks: askFieldState?.picks ?? [],
                isAskFolded: isAskCollapsed,
                pendingReviewCommentCount: content.pendingReviewCommentCount,
                isBusy: content.isBusy,
                busyStreamingBehavior: content.busyStreamingBehavior,
                busyWords: content.busyWords,
                isListening: isListening
            )
        applyRemarkTitle(ask: ask, visible: visible, colors: colors)
        // A long status (an approval, the agent's progress) or pick stays on the draft's line.
        placeholderLabel.numberOfLines = callStatus == nil && ask == nil ? 0 : 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.accessibilityIdentifier = content.liveVoiceCall == nil ? nil : ComposerLiveVoiceCall.stateIdentifier
        placeholderLabel.textColor = colors.comment
        placeholderLabel.isHidden = !visible.isEmpty
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        // One text colour whatever the agent is doing; Send's fill is the busy cue.
        textView.tintColor = colors.blue
        textView.accessibilityIdentifier = content.inputAccessibilityIdentifier
        applyComposerInputTraits(to: textView, autocorrectionEnabled: content.autocorrectionEnabled)

        let finalPass = transcript == nil
            ? ComposerShared.finalPass(
                content.voiceInputManager,
                owner: .inlineComposer,
                currentText: composerDisplayText
            )
            : nil
        let pausePass = transcript == nil
            ? ComposerShared.pausePass(
                content.voiceInputManager,
                owner: .inlineComposer,
                currentText: composerDisplayText
            )
            : nil
        // A call's whole transcript is still being heard; it reads like dictation's live words.
        let draft = transcript.map { ComposerShared.DraftPaint.volatileTail(suffixLength: $0.utf16.count) }
            ?? ComposerShared.draftPaint(
                manager: content.voiceInputManager,
                owner: .inlineComposer,
                currentText: composerDisplayText
            )
        let finalPassMarks = ComposerShared.finalPassMarks(
            finalPass,
            colors: colors,
            traitCollection: traitCollection
        ) ?? ComposerShared.pausePassMarks(
            pausePass,
            colors: colors,
            traitCollection: traitCollection
        )
        textView.applyStyledText(
            visible,
            font: UIFont.preferredFont(forTextStyle: .body),
            baseColor: colors.fg,
            volatileSuffixLength: draft.suffixLength,
            volatileColor: draft.foregroundColor(colors),
            volatileBackgroundColor: draft.backgroundColor(colors),
            finalPassMarks: finalPassMarks,
            scrollCaretToVisible: true
        )
        finalPassUndoController.registerIfNeeded(
            state: finalPass,
            textView: textView,
            manager: content.voiceInputManager,
            currentText: { [weak self] in self?.composerDisplayText ?? "" },
            applyText: { [weak self] restoredText in
                guard let self else { return }
                self.host?.setText(restoredText)
                self.host?.notifyFileSuggestionContext(for: restoredText)
                self.applyChrome()
            }
        )
        let allowRestore = ComposerPolicy.allowKeyboardRestoreOnTap(
            voiceState: content.voiceInputManager?.state ?? .idle
        )
        if textView.allowsKeyboardRestoreOnTap != allowRestore {
            textView.setAllowKeyboardRestoreOnTap(allowRestore)
        }
        if textView.isKeyboardSuppressed != content.suppressKeyboard {
            textView.setKeyboardSuppressed(content.suppressKeyboard)
        }
        attemptFocusIfRequested()
        applyTextLayout(proposedWidth: view.bounds.width)
        let exclusionsChanged = finalPassOverlay.apply(
            take: finalPass?.take ?? pausePass?.take,
            phase: finalPass?.phase ?? pausePass?.phase,
            items: ComposerShared.finalPassRemovedOverlays(finalPass)
                + ComposerShared.pausePassRemovedOverlays(pausePass),
            colors: colors
        )
        if exclusionsChanged {
            applyTextLayout(proposedWidth: view.bounds.width)
            finalPassOverlay.repositionChips()
        }
    }

    /// What typed words are, once the placeholder that said it is gone: "Remark to Glass house"
    /// beside a pick, and "Your answer" where the folded card leaves that open.
    private func applyRemarkTitle(ask: AskRequest?, visible: String, colors: ComposerThemeColors) {
        let title = ask?.allowCustom == true && !visible.isEmpty
            ? askFieldState.flatMap { ComposerPolicy.askRemarkTitle(question: $0.question, picks: $0.picks) }
                .map { "Remark to \($0)" } ?? (isAskCollapsed ? "Your answer" : nil)
            : nil
        askRemarkLabel.font = AskStyle.contextCaption
        askRemarkLabel.textColor = AskStyle.quiet(colors)
        askRemarkLabel.text = title
        askRemarkLabel.setHiddenIfChanged(title == nil)
    }

    func presentFinalPassChanges(from sourceView: UIView) {
        guard let host,
              let finalPass = ComposerShared.finalPass(
                  host.content.voiceInputManager,
                  owner: .inlineComposer,
                  currentText: composerDisplayText
              ) else { return }
        ComposerFinalPassChangesViewController.present(
            finalPass: finalPass,
            colors: host.content.colors,
            onUndo: { [weak self] in self?.performFinalPassUndo() },
            from: self,
            sourceView: sourceView
        )
    }

    func performFinalPassUndo() {
        guard let host else { return }
        finalPassUndoController.performUndoButton(
            textView: textView,
            manager: host.content.voiceInputManager,
            currentText: { [weak self] in self?.composerDisplayText ?? "" },
            applyText: { [weak self] restoredText in
                guard let self else { return }
                self.host?.setText(restoredText)
                self.host?.notifyFileSuggestionContext(for: restoredText)
                self.applyChrome()
            }
        )
    }

    /// The call's transcript just went out as the user's message: its words rise and fade
    /// toward the timeline while the field clears for the next turn. Reduce Motion fades
    /// them in place. The copy lives in the window: the bar shrinks back to one line in the
    /// same pass, and a copy inside it would drop with the shrink before rising.
    private func liftSentTranscript(reduceMotion: Bool) {
        // A sheet over the chat shares its window: the copy would float over the sheet.
        var screen: UIViewController = self
        while let parent = screen.parent { screen = parent }
        guard screen.presentedViewController == nil,
              let window = textView.window,
              let ghost = textView.snapshotView(afterScreenUpdates: false) else { return }
        ghost.frame = textView.convert(textView.bounds, to: window)
        ghost.isUserInteractionEnabled = false
        window.addSubview(ghost)
        UIView.animate(
            withDuration: reduceMotion ? 0.2 : 0.32,
            delay: 0,
            options: [.curveEaseIn, .beginFromCurrentState]
        ) {
            ghost.alpha = 0
            if !reduceMotion {
                ghost.transform = CGAffineTransform(translationX: 0, y: -ghost.bounds.height)
                    .scaledBy(x: 0.96, y: 0.96)
            }
        } completion: { _ in
            ghost.removeFromSuperview()
        }
    }

    func attemptFocusIfRequested() {
        guard let host, host.content.focusRequestID != 0 else { return }
        guard textView.isOnVisibleWindow else { return }
        if !textView.isFirstResponder {
            guard textView.becomeFirstResponder() else { return }
        }
        textView.moveCaretToEnd()
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.host, host.content.focusRequestID != 0 else { return }
            guard self.textView.isFirstResponder else { return }
            host.consumeFocusRequest()
        }
    }

    /// One line of body text plus its insets: the draft's resting height.
    var oneLineTextHeight: CGFloat {
        ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight + textVerticalInset * 2)
    }

    /// Measures the draft as laid out at `proposedWidth`, then sizes the text
    /// view and shows the expand control from that one measurement. Typed,
    /// dictated, pasted, and restored text all pass through here, so each
    /// reaches the expand threshold the same way.
    func applyTextLayout(proposedWidth: CGFloat) {
        guard let host else { return }
        let content = host.content
        let maxLines = ComposerPolicy.inlineTextMaxLines(
            hasAskRequest: content.askRequest != nil,
            hasAttachments: !content.pendingAttachments.isEmpty,
            hasRepoPointers: !content.pendingRepoPointers.isEmpty
        )
        let outer: CGFloat = content.appliesOuterPadding ? 32 : 0
        let rowPad: CGFloat = composerHorizontalPadding * 2
        let showsMic = !micButton.isHidden
        let mic: CGFloat = showsMic ? ComposerInputMetrics.controlDiameter + 8 : 0
        let send = [primaryButton, endCallButton].filter { !$0.isHidden }.reduce(0) { width, button in
            width + max(button.intrinsicContentSize.width, ComposerInputMetrics.controlDiameter) + 8
        }
        let textWidth = proposedWidth - outer - rowPad - mic - send
        // Before the first layout pass the bar has no width; SwiftUI measures
        // it again at a real width.
        guard textWidth > ComposerInputMetrics.controlDiameter else { return }

        // Count lines without the expand gutter so showing the control cannot
        // re-wrap the draft back under the threshold.
        textView.textContainerInset.right = 0
        var growth = ComposerInputMetrics.textViewGrowth(
            for: textView,
            fittingWidth: textWidth,
            minHeight: oneLineTextHeight,
            maxLines: maxLines
        )
        let lineHeight = max(textView.font?.lineHeight ?? 17, 1)
        let lines = (growth.height - textVerticalInset * 2) / lineHeight
        inlineVisualLineCount = max(1, Int(lines + 0.05))
        // The final pass's struck words add lines for about a second. They never flip the
        // expand control: its gutter would change the width their slots were measured at,
        // and each re-measure would flip it back.
        let showsExpand = finalPassOverlay.reservesSlots
            ? showsExpandControl
            : ComposerPolicy.shouldShowExpandButton(
                allowsExpansion: content.allowsExpansion,
                visualLineCount: inlineVisualLineCount,
                threshold: expandVisibilityLineThreshold,
                maxLines: maxLines
            )
        showsExpandControl = showsExpand
        overlayExpand.isHidden = !(showsExpand && content.askRequest == nil)
        expandInActionRow.setHiddenIfChanged(!(showsExpand && content.askRequest != nil && lastShowActionRow == true))
        if showsExpand {
            textView.textContainerInset.right = ComposerPolicy.composerTextTrailingPadding(showsExpandButton: true)
            growth = ComposerInputMetrics.textViewGrowth(
                for: textView,
                fittingWidth: textWidth,
                minHeight: oneLineTextHeight,
                maxLines: maxLines
            )
        }
        if textHeightConstraint?.constant != growth.height {
            textHeightConstraint?.constant = growth.height
        }
        textView.isScrollEnabled = growth.isScrollEnabled
        // The struck words' slots measure at the width this layout gives the text view.
        finalPassOverlay.textViewWidth = textWidth
    }
}
