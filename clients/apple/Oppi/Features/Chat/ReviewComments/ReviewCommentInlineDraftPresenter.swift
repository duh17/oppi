import Observation
import UIKit

extension ReviewCommentSurfaceKind {
    var reviewCommentReferenceSource: ReviewCommentReferenceSource {
        switch self {
        case .fullScreenDiff:
            return .gitDiff
        case .fullScreenCode, .fullScreenSource, .fullScreenMarkdown:
            return .file
        case .toolCommand, .toolOutput, .toolExpandedText, .fullScreenTerminal:
            return .toolOutput
        case .sshTerminal:
            return .terminalOutput
        case .assistantProse, .userMessage, .assistantCodeBlock, .assistantTable, .thinking, .fullScreenThinking:
            return .timelineText
        }
    }
}

extension ReviewCommentSourceContext {
    var reviewCommentReferenceSource: ReviewCommentReferenceSource {
        surface.reviewCommentReferenceSource
    }
}

// MARK: - Inline Draft Composer

@MainActor
enum ReviewCommentInlineDraftPresenter {
    private static weak var activeView: ReviewCommentInlineDraftView?

    static func present(
        textView: UITextView,
        selectedRange: NSRange,
        request: ReviewCommentSelectionRequest,
        router: ReviewCommentSelectionRouter
    ) {
        let anchorRect = selectionRect(in: textView, range: selectedRange)
            ?? CGRect(x: textView.bounds.midX, y: textView.bounds.midY, width: 1, height: 1)
        clearSelection(in: textView, range: selectedRange)
        present(
            sourceView: textView,
            anchorRect: anchorRect,
            request: request,
            router: router
        )
    }

    /// `onDismiss` runs once the bubble closes, saved or not (at once when there is no
    /// bubble to show), so a source that marks the selection can unmark it.
    static func present(
        sourceView: UIView,
        anchorRect: CGRect? = nil,
        request: ReviewCommentSelectionRequest,
        router: ReviewCommentSelectionRouter,
        text: String = "",
        onDismiss: (() -> Void)? = nil
    ) {
        guard router.supportsInlineCommentComposer,
              let hostView = hostView(for: sourceView) else {
            router.dispatch(request, presentingViewController: sourceView.nearestViewController)
            onDismiss?()
            return
        }

        activeView?.dismiss(animated: false)

        let rect = anchorRect ?? CGRect(
            x: sourceView.bounds.midX,
            y: min(sourceView.bounds.midY, sourceView.bounds.minY + 180),
            width: 1,
            height: 1
        )
        let composer = ReviewCommentInlineDraftView(
            request: request,
            router: router,
            quickComments: router.inlineQuickComments,
            sourceView: sourceView,
            anchorRect: rect,
            text: text,
            onDismiss: onDismiss
        )
        activeView = composer
        composer.present(in: hostView)
    }

    private static func hostView(for sourceView: UIView) -> UIView? {
        if let controller = sourceView.nearestViewController {
            return controller.view
        }
        return sourceView.window
    }

    private static func clearSelection(in textView: UITextView, range: NSRange) {
        let collapseLocation = max(0, min(range.location, textView.textStorage.length))
        textView.selectedRange = NSRange(location: collapseLocation, length: 0)
        textView.resignFirstResponder()
    }

    private static func selectionRect(in textView: UITextView, range: NSRange) -> CGRect? {
        guard range.location != NSNotFound,
              range.length > 0,
              NSMaxRange(range) <= textView.textStorage.length else {
            return nil
        }

        let layoutManager = textView.layoutManager
        layoutManager.ensureLayout(for: textView.textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return nil }

        var lineRect: CGRect?
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, _, stop in
            lineRect = usedRect
            stop.pointee = true
        }

        guard var rect = lineRect else { return nil }
        rect.origin.x += textView.textContainerInset.left
        rect.origin.y += textView.textContainerInset.top
        rect = rect.offsetBy(dx: -textView.contentOffset.x, dy: -textView.contentOffset.y)
        return rect.integral
    }
}

/// Where the inline draft sits relative to the text it comments on.
enum ReviewCommentInlineDraftPlacement {
    /// Gap kept between the draft and the keyboard's top edge.
    static let keyboardGap: CGFloat = 10

    /// Origin Y: below the anchor when it fits, else above, else pinned to the
    /// lowest position that stays above the keyboard. `keyboardTop` is in the
    /// same coordinate space as `safeFrame`; nil means no keyboard.
    static func originY(
        anchor: CGRect,
        height: CGFloat,
        safeFrame: CGRect,
        keyboardTop: CGFloat?
    ) -> CGFloat {
        let bottomLimit = min(safeFrame.maxY, keyboardTop.map { $0 - keyboardGap } ?? safeFrame.maxY)
        let belowY = anchor.maxY + 8
        let aboveY = anchor.minY - height - 8
        if belowY + height <= bottomLimit {
            return belowY
        }
        if aboveY >= safeFrame.minY, aboveY + height <= bottomLimit {
            return aboveY
        }
        return max(safeFrame.minY, bottomLimit - height)
    }
}

/// Invisible view pinned from the host's top edge to the keyboard layout guide.
/// Its height tracks the keyboard's top edge; `onLayout` fires on every change.
private final class KeyboardTopProbeView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

final class ReviewCommentInlineDraftView: UIView, UITextViewDelegate {
    private weak var hostView: UIView?
    private weak var sourceView: UIView?
    private let request: ReviewCommentSelectionRequest
    private let router: ReviewCommentSelectionRouter
    private let quickComments: [QuickCommentTemplate]
    private let anchorRect: CGRect
    private var onDismiss: (() -> Void)?
    /// Spans the host from its top edge to the keyboard layout guide, so its
    /// height is the keyboard's top edge in host coordinates. UIKit moves the
    /// guide with the keyboard in the keyboard's own animation, so no
    /// screen-space frame conversion is needed.
    private var keyboardTopProbe: KeyboardTopProbeView?
    /// Dedicated full-size child of the host whose guide also follows an
    /// undocked or floating keyboard. The host's own guide is left alone: other
    /// views pin to it and expect the default (docked-only) behavior.
    private var keyboardGuideHost: UIView?
    private var isSaving = false

    private let stackView = UIStackView()
    private let inputRow = UIStackView()
    private let micButton = MicButtonChromeView()
    private let inputTextView = ReviewCommentInlineInputTextView()
    private let quickScrollView = UIScrollView()
    private let quickStack = UIStackView()
    private let closeButton = UIButton(type: .system)
    private let saveButton = UIButton(type: .system)
    private var inputTextHeightConstraint: NSLayoutConstraint?
    private var textBeforeRecording: String?
    private var suppressKeyboard = false
    private var isObservingVoiceInput = false
    private var isTornDown = false
    private var lastAppliedDictationText: String?
    private var lastAppliedDictationRevision = -1
    private var lastAppliedInputWasDraft = false
    private var keyboardLanguageObservation: KeyboardLanguageResolver.Observation?

    private let inputMinHeight = ComposerInputMetrics.inlineTextMinHeight
    private let controlDiameter = ComposerInputMetrics.controlDiameter

    init(
        request: ReviewCommentSelectionRequest,
        router: ReviewCommentSelectionRouter,
        quickComments: [QuickCommentTemplate],
        sourceView: UIView,
        anchorRect: CGRect,
        text: String = "",
        onDismiss: (() -> Void)? = nil
    ) {
        self.request = request
        self.router = router
        self.quickComments = quickComments
        self.sourceView = sourceView
        self.anchorRect = anchorRect
        self.onDismiss = onDismiss
        super.init(frame: .zero)
        setup()
        if !text.isEmpty { setBodyText(text) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        MainActor.assumeIsolated {
            teardown(cancelOwnedVoiceInput: false)
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            // A panel beside a chat leaves the window and comes back with it; what goes for good ends in `deinit`.
            if inputTextView.hasText, !isTornDown { return cancelVoiceInputIfOwned() }
            teardown(cancelOwnedVoiceInput: true)
        }
    }

    func present(in hostView: UIView) {
        self.hostView = hostView
        alpha = 0
        transform = CGAffineTransform(scaleX: 0.98, y: 0.98)
        hostView.addSubview(self)
        updateFrame(animated: false)
        hostView.bringSubviewToFront(self)
        installKeyboardTopProbe(in: hostView)
        observeVoiceInput()

        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            self.alpha = 1
            self.transform = .identity
        }

        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            // Dictation leaves the field unfocused, with no keyboard on screen
            // (`setKeyboardSuppression`); without a take the field takes focus.
            if request.startsDictation, router.voiceInputManager != nil {
                await handleMicTap()
            }
            if !inputTextView.isFirstResponder {
                focusInputIfLive()
            }
        }
    }

    func dismiss(animated: Bool = true) {
        teardown(cancelOwnedVoiceInput: true)

        let removal = {
            self.alpha = 0
            self.transform = CGAffineTransform(scaleX: 0.98, y: 0.98)
        }
        let completion: (Bool) -> Void = { _ in
            self.removeFromSuperview()
        }

        if animated {
            UIView.animate(
                withDuration: 0.14,
                delay: 0,
                options: [.curveEaseIn, .allowUserInteraction],
                animations: removal,
                completion: completion
            )
        } else {
            removal()
            completion(true)
        }
    }

    private func teardown(cancelOwnedVoiceInput: Bool) {
        guard !isTornDown else { return }
        isTornDown = true
        onDismiss?()
        onDismiss = nil
        isObservingVoiceInput = false
        inputTextView.resignFirstResponder()
        if cancelOwnedVoiceInput {
            cancelVoiceInputIfOwned()
        }
        keyboardGuideHost?.removeFromSuperview()
        keyboardGuideHost = nil
        keyboardTopProbe = nil
        keyboardLanguageObservation?.invalidate()
        keyboardLanguageObservation = nil
        // teardown, not deinit: observers must stop while this presenter is still alive
        // swiftlint:disable:next notification_center_detachment
        NotificationCenter.default.removeObserver(self)
    }

    private func setup() {
        accessibilityIdentifier = "review-comment.inline-composer"
        let palette = ThemeRuntimeState.currentPalette()
        backgroundColor = palette.ui.bgDark.withAlphaComponent(0.98)
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = palette.ui.cyan.withAlphaComponent(0.28).cgColor
        layer.shadowColor = palette.ui.bgDark.cgColor
        layer.shadowOpacity = 0.32
        layer.shadowRadius = 20
        layer.shadowOffset = CGSize(width: 0, height: 10)

        stackView.axis = .vertical
        stackView.alignment = .fill
        stackView.spacing = 8
        stackView.isLayoutMarginsRelativeArrangement = true
        stackView.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        configureCloseButton(palette: palette)
        configureQuickComments(palette: palette)
        configureInput(palette: palette)
        updateSaveButton()
        updateMicButton()
    }

    private func configureCloseButton(palette: ThemePalette) {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: "xmark")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        config.baseForegroundColor = palette.ui.fg
        config.baseBackgroundColor = palette.ui.bgHighlight.withAlphaComponent(0.78)
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 7, bottom: 7, trailing: 7)
        closeButton.configuration = config
        closeButton.accessibilityIdentifier = "review-comment.inline-dismiss"
        closeButton.accessibilityLabel = "Dismiss comment"
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addAction(UIAction { [weak self] _ in
            self?.dismiss()
        }, for: .touchUpInside)
        addSubview(closeButton)
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            closeButton.widthAnchor.constraint(equalToConstant: 32),
            closeButton.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    private func configureQuickComments(palette: ThemePalette) {
        guard !quickComments.isEmpty else { return }

        quickScrollView.showsHorizontalScrollIndicator = false
        quickScrollView.translatesAutoresizingMaskIntoConstraints = false
        quickStack.axis = .horizontal
        quickStack.alignment = .center
        quickStack.spacing = 8
        quickStack.translatesAutoresizingMaskIntoConstraints = false
        quickScrollView.addSubview(quickStack)

        NSLayoutConstraint.activate([
            quickStack.leadingAnchor.constraint(equalTo: quickScrollView.contentLayoutGuide.leadingAnchor),
            quickStack.trailingAnchor.constraint(equalTo: quickScrollView.contentLayoutGuide.trailingAnchor, constant: -40),
            quickStack.topAnchor.constraint(equalTo: quickScrollView.contentLayoutGuide.topAnchor),
            quickStack.bottomAnchor.constraint(equalTo: quickScrollView.contentLayoutGuide.bottomAnchor),
            quickStack.heightAnchor.constraint(equalTo: quickScrollView.frameLayoutGuide.heightAnchor),
            quickScrollView.heightAnchor.constraint(equalToConstant: 32),
        ])

        for template in quickComments {
            var config = UIButton.Configuration.filled()
            config.title = template.title
            config.image = UIImage(systemName: template.systemImage)
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            config.imagePadding = 5
            config.baseForegroundColor = palette.ui.fg
            config.baseBackgroundColor = palette.ui.bgHighlight.withAlphaComponent(0.72)
            config.cornerStyle = .capsule
            config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
            let button = UIButton(configuration: config)
            button.addAction(UIAction { [weak self, template] _ in
                self?.applyQuickComment(template)
            }, for: .touchUpInside)
            quickStack.addArrangedSubview(button)
        }

        stackView.addArrangedSubview(quickScrollView)
    }

    private func configureInput(palette: ThemePalette) {
        inputRow.axis = .horizontal
        inputRow.alignment = .bottom
        inputRow.spacing = 8
        inputRow.isLayoutMarginsRelativeArrangement = true
        inputRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        inputRow.backgroundColor = palette.ui.bg.withAlphaComponent(0.82)
        inputRow.layer.cornerRadius = 24
        inputRow.layer.cornerCurve = .continuous
        inputRow.layer.borderWidth = 1
        inputRow.layer.borderColor = palette.ui.cyan.withAlphaComponent(0.18).cgColor

        if router.voiceInputManager != nil {
            configureMicButton(palette: palette)
            inputRow.addArrangedSubview(micButton)
        }

        inputTextView.placeholder = "Comment…"
        inputTextView.font = UIFont.preferredFont(forTextStyle: .body)
        inputTextView.adjustsFontForContentSizeCategory = true
        inputTextView.textColor = palette.ui.fg
        inputTextView.tintColor = palette.ui.cyan
        inputTextView.backgroundColor = .clear
        inputTextView.isScrollEnabled = false
        inputTextView.layer.cornerRadius = 0
        inputTextView.layer.borderWidth = 0
        inputTextView.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        inputTextView.textContainer.lineBreakMode = .byWordWrapping
        inputTextView.delegate = self
        inputTextView.accessibilityIdentifier = "review-comment.inline-input"
        inputTextView.onKeyboardRestoreRequest = { [weak self] in
            self?.handleKeyboardRestoreRequest()
        }
        inputTextView.setAllowKeyboardRestoreOnTap(true)
        inputTextView.installKeyboardRestoreGesture()
        keyboardLanguageObservation = KeyboardLanguageResolver.shared.makeObserver(
            for: { [weak self] in self?.inputTextView },
            onObserved: { _, _ in }
        )
        inputTextView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        inputTextView.setContentCompressionResistancePriority(.required, for: .vertical)
        inputRow.addArrangedSubview(inputTextView)
        let heightConstraint = inputTextView.heightAnchor.constraint(equalToConstant: inputMinHeight)
        inputTextHeightConstraint = heightConstraint
        heightConstraint.isActive = true

        configureSaveButton(palette: palette)
        inputRow.addArrangedSubview(saveButton)

        stackView.addArrangedSubview(inputRow)
    }

    private func configureMicButton(palette: ThemePalette) {
        micButton.translatesAutoresizingMaskIntoConstraints = false
        micButton.accessibilityIdentifier = "review-comment.inline-voice"
        micButton.addAction(UIAction { [weak self] _ in
            Task { @MainActor in
                await self?.handleMicTap()
            }
        }, for: .touchUpInside)
        NSLayoutConstraint.activate([
            micButton.widthAnchor.constraint(equalToConstant: controlDiameter),
            micButton.heightAnchor.constraint(equalToConstant: controlDiameter),
        ])
        updateMicButton()
    }

    private func updateMicButton() {
        guard let manager = router.voiceInputManager else { return }
        let palette = ThemeRuntimeState.currentPalette()
        let presentation = ComposerShared.micButtonPresentation(for: manager, owner: .reviewCommentInline)
        micButton.apply(
            presentation: presentation,
            accentColor: palette.ui.cyan,
            diameter: controlDiameter
        )
        micButton.isEnabled = !isSaving && presentation.isEnabled
        micButton.accessibilityLabel = presentation.accessibilityLabel
        var spoken = presentation.accessibilityValue
        if DictationIndicatorStyle.current.orbStyle != nil,
           let language = presentation.languageLabel, !language.isEmpty {
            spoken = spoken.isEmpty ? language : "\(spoken), \(language)"
        }
        micButton.accessibilityValue = spoken
    }

    private func observeVoiceInput() {
        guard router.voiceInputManager != nil, !isObservingVoiceInput else { return }
        isObservingVoiceInput = true
        trackVoiceInputChanges()
    }

    private func trackVoiceInputChanges() {
        guard isObservingVoiceInput, let manager = router.voiceInputManager else { return }
        withObservationTracking {
            _ = manager.transcriptPresentationRevision
            _ = manager.state
            _ = manager.activeRecordingSource
            _ = manager.voiceSpectrum
            _ = manager.activeLanguageLabel
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.handleVoiceInputChange()
            }
        }
    }

    private func handleVoiceInputChange() {
        guard isObservingVoiceInput else { return }
        let ownsTake = router.voiceInputManager.map {
            ComposerShared.ownsVoiceInput($0, owner: .reviewCommentInline)
        } ?? false
        let didChangeTextHeight = applyOwnedDictationTranscript()
        // The take ends before its text arrives (Stop with no final text, an
        // interruption): nothing else repaints the field, so its last draft
        // look would otherwise stay on words the take no longer owns.
        if !ownsTake, lastAppliedInputWasDraft {
            applyInputTextPresentation()
        }
        updateMicButton()
        if didChangeTextHeight {
            updateFrame(animated: true)
        }
        trackVoiceInputChanges()
    }

    @discardableResult
    private func applyOwnedDictationTranscript() -> Bool {
        guard let manager = router.voiceInputManager,
              ComposerShared.ownsVoiceInput(manager, owner: .reviewCommentInline),
              let prefix = textBeforeRecording else { return false }
        let nextText = prefix + manager.currentTranscript
        let didChangeText = nextText != inputTextView.text
        let didChangePresentation = nextText != lastAppliedDictationText
            || manager.transcriptPresentationRevision != lastAppliedDictationRevision
        guard didChangeText || didChangePresentation else { return false }
        lastAppliedDictationText = nextText
        lastAppliedDictationRevision = manager.transcriptPresentationRevision
        applyInputTextPresentation(text: nextText)
        updateSaveButton()
        return didChangeText ? updateInputTextHeight(animated: true) : false
    }

    private func applyInputTextPresentation(text: String? = nil) {
        let currentText = text ?? inputTextView.text ?? ""
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let draft = ComposerShared.draftPaint(
            manager: router.voiceInputManager,
            owner: .reviewCommentInline,
            currentText: currentText
        )
        inputTextView.applyStyledText(
            currentText,
            font: inputTextView.font ?? UIFont.preferredFont(forTextStyle: .body),
            baseColor: colors.fg,
            volatileSuffixLength: draft.suffixLength,
            volatileColor: draft.foregroundColor(colors),
            volatileBackgroundColor: draft.backgroundColor(colors)
        )
        lastAppliedInputWasDraft = draft.suffixLength > 0
        inputTextView.refreshPlaceholder()
    }

    private func cancelVoiceInputIfOwned() {
        guard let manager = router.voiceInputManager,
              ComposerShared.ownsVoiceInput(manager, owner: .reviewCommentInline),
              manager.isRecording || manager.isPreparing else { return }
        textBeforeRecording = nil
        suppressKeyboard = false
        inputTextView.setKeyboardSuppressed(false)
        // The cancel runs even if the composer closes first; only its callbacks need the composer.
        Task { @MainActor [weak self] in
            await ComposerShared.cancelOwnedVoiceInput(
                manager: manager,
                owner: .reviewCommentInline,
                setTextBeforeRecording: { [weak self] in self?.setRecordingPrefix($0) },
                setSuppressKeyboard: { [weak self] in self?.setKeyboardSuppression($0) }
            )
        }
    }

    private func configureSaveButton(palette: ThemePalette) {
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        var saveConfig = UIButton.Configuration.filled()
        saveConfig.image = UIImage(systemName: "arrow.up")
        saveConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .bold)
        saveConfig.baseForegroundColor = palette.ui.bgDark
        saveConfig.baseBackgroundColor = palette.ui.cyan
        saveConfig.cornerStyle = .capsule
        saveConfig.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 9, bottom: 9, trailing: 9)
        saveButton.configuration = saveConfig
        saveButton.accessibilityIdentifier = "review-comment.inline-save"
        saveButton.accessibilityLabel = "Save comment"
        saveButton.addAction(UIAction { [weak self] _ in
            self?.save()
        }, for: .touchUpInside)
        NSLayoutConstraint.activate([
            saveButton.widthAnchor.constraint(equalToConstant: controlDiameter),
            saveButton.heightAnchor.constraint(equalToConstant: controlDiameter),
        ])
    }

    private func installKeyboardTopProbe(in hostView: UIView) {
        guard keyboardTopProbe == nil else { return }
        let guideHost = UIView()
        guideHost.translatesAutoresizingMaskIntoConstraints = false
        guideHost.isUserInteractionEnabled = false
        guideHost.isAccessibilityElement = false
        guideHost.backgroundColor = .clear
        hostView.insertSubview(guideHost, belowSubview: self)
        NSLayoutConstraint.activate([
            guideHost.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            guideHost.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            guideHost.topAnchor.constraint(equalTo: hostView.topAnchor),
            guideHost.bottomAnchor.constraint(equalTo: hostView.bottomAnchor),
        ])
        guideHost.keyboardLayoutGuide.followsUndockedKeyboard = true
        keyboardGuideHost = guideHost

        let probe = KeyboardTopProbeView()
        probe.translatesAutoresizingMaskIntoConstraints = false
        probe.isUserInteractionEnabled = false
        probe.isAccessibilityElement = false
        probe.backgroundColor = .clear
        // Runs inside the keyboard's animation block, so the frame change below
        // animates with the keyboard and `animated: false` is correct.
        probe.onLayout = { [weak self] in
            self?.updateFrame(animated: false, forcesHostLayout: false)
        }
        guideHost.addSubview(probe)
        NSLayoutConstraint.activate([
            probe.leadingAnchor.constraint(equalTo: guideHost.leadingAnchor),
            probe.trailingAnchor.constraint(equalTo: guideHost.trailingAnchor),
            probe.topAnchor.constraint(equalTo: guideHost.topAnchor),
            probe.bottomAnchor.constraint(equalTo: guideHost.keyboardLayoutGuide.topAnchor),
        ])
        keyboardTopProbe = probe
    }

    private func updateFrame(
        animated: Bool,
        forcesHostLayout: Bool = true,
        duration: TimeInterval = 0.18,
        options: UIView.AnimationOptions = [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState]
    ) {
        guard !isTornDown, let hostView else { return }
        if forcesHostLayout {
            hostView.layoutIfNeeded()
        }
        layoutIfNeeded()

        let safeInsets = hostView.safeAreaInsets
        var safeFrame = hostView.bounds.inset(by: safeInsets)
        safeFrame = safeFrame.insetBy(dx: 12, dy: 12)
        if safeFrame.width <= 0 || safeFrame.height <= 0 {
            safeFrame = hostView.bounds.insetBy(dx: 12, dy: 12)
        }

        let availableWidth = max(240, safeFrame.width)
        let width = min(520, availableWidth)
        let measurementHeight = max(bounds.height, 64)
        bounds.size = CGSize(width: width, height: measurementHeight)
        setNeedsLayout()
        layoutIfNeeded()
        updateInputTextHeight(animated: false)
        layoutIfNeeded()

        let targetSize = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let fittingHeight = stackView.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        let fallbackHeight: CGFloat = quickComments.isEmpty ? 68 : 108
        let measuredHeight = fittingHeight.isFinite && fittingHeight > 0 ? ceil(fittingHeight) : fallbackHeight
        let compactMaxHeight = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            ? min(safeFrame.height, 260)
            : min(safeFrame.height, quickComments.isEmpty ? 180 : 220)
        let height = min(max(64, measuredHeight), compactMaxHeight)

        let anchor = currentAnchorRect(in: hostView, fallbackFrame: safeFrame)
        var x = min(max(anchor.minX - 18, safeFrame.minX), safeFrame.maxX - width)
        if !x.isFinite { x = safeFrame.minX }

        // Before the probe's first layout its height is 0; treat that as "no keyboard".
        let keyboardTop = keyboardTopProbe.flatMap { $0.bounds.height > 0 ? $0.bounds.height : nil }
        var y = ReviewCommentInlineDraftPlacement.originY(
            anchor: anchor,
            height: height,
            safeFrame: safeFrame,
            keyboardTop: keyboardTop
        )
        if !y.isFinite { y = safeFrame.minY }

        let newFrame = CGRect(x: x, y: y, width: width, height: height).integral
        guard !frame.isNearlyEqual(to: newFrame) else { return }

        let changes = {
            self.frame = newFrame
            self.layoutIfNeeded()
        }
        if animated {
            UIView.animate(withDuration: duration, delay: 0, options: options, animations: changes)
        } else {
            changes()
        }
    }

    @discardableResult
    private func updateInputTextHeight(animated: Bool) -> Bool {
        guard let inputTextHeightConstraint else { return false }
        let fallbackWidth = max(120, bounds.width - 160)
        let fittingWidth = inputTextView.bounds.width > 0 ? inputTextView.bounds.width : fallbackWidth
        let growth = ComposerInputMetrics.textViewGrowth(
            for: inputTextView,
            fittingWidth: fittingWidth,
            minHeight: inputMinHeight,
            maxLines: traitCollection.preferredContentSizeCategory.isAccessibilityCategory
                ? ComposerInputMetrics.inlineMaxLinesWithAttachments
                : ComposerInputMetrics.inlineMaxLines
        )
        let targetHeight = growth.height
        let shouldScroll = growth.isScrollEnabled

        guard abs(inputTextHeightConstraint.constant - targetHeight) > 0.5
            || inputTextView.isScrollEnabled != shouldScroll else {
            return false
        }

        inputTextHeightConstraint.constant = targetHeight
        inputTextView.isScrollEnabled = shouldScroll

        let changes = {
            self.inputTextView.superview?.layoutIfNeeded()
            self.layoutIfNeeded()
        }
        if animated {
            UIView.animate(
                withDuration: 0.16,
                delay: 0,
                options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
                animations: changes
            )
        } else {
            changes()
        }
        return true
    }

    private func currentAnchorRect(in hostView: UIView, fallbackFrame: CGRect) -> CGRect {
        guard let sourceView,
              sourceView.window != nil else {
            return CGRect(x: fallbackFrame.midX, y: fallbackFrame.minY + 80, width: 1, height: 1)
        }
        return sourceView.convert(anchorRect, to: hostView)
    }

    private func handleKeyboardRestoreRequest() {
        guard suppressKeyboard else { return }
        suppressKeyboard = false
        focusInputIfLive()
        KeyboardLanguageResolver.shared.observe(responder: inputTextView)
        guard let manager = router.voiceInputManager,
              ComposerShared.ownsVoiceInput(manager, owner: .reviewCommentInline),
              manager.isRecording || manager.isPreparing else { return }
        Task { @MainActor in
            if manager.isRecording {
                await stopVoiceInput(manager)
            } else {
                await cancelVoiceInput(manager)
            }
        }
    }

    private func applyQuickComment(_ template: QuickCommentTemplate) {
        let text = template.quickCommentText
        guard !text.isEmpty else { return }

        let currentText = inputTextView.text ?? ""
        let trimmedBody = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextText: String
        if trimmedBody.isEmpty {
            nextText = text
        } else if currentText.hasSuffix("\n") {
            nextText = currentText + text
        } else {
            nextText = currentText + "\n" + text
        }
        applyInputTextPresentation(text: nextText)
        updateSaveButton()
        lastAppliedDictationText = nil
        lastAppliedDictationRevision = -1
        if updateInputTextHeight(animated: true) {
            updateFrame(animated: true)
        }
        focusInputIfLive()
    }

    /// The draft text as the voice helpers write it: a dictated commit
    /// re-presents the field and re-measures the card.
    private func setBodyText(_ newValue: String) {
        applyInputTextPresentation(text: newValue)
        updateSaveButton()
        lastAppliedDictationText = nil
        lastAppliedDictationRevision = -1
        if updateInputTextHeight(animated: true) {
            updateFrame(animated: true)
        }
    }

    private func setRecordingPrefix(_ prefix: String?) {
        textBeforeRecording = prefix
        lastAppliedDictationText = nil
        lastAppliedDictationRevision = -1
    }

    private func setKeyboardSuppression(_ suppressed: Bool) {
        suppressKeyboard = suppressed
        inputTextView.setKeyboardSuppressed(suppressed)
        if suppressed {
            // A first responder whose keyboard is suppressed still keeps
            // iPadOS's input accessory bar (its Dictate control with it) at the
            // bottom of the screen, which lifts the bar of the screen this
            // bubble floats over. Editing ends on the whole window too: a take
            // started from an edit menu (`startsDictation`) finds another
            // responder holding the keyboard (the terminal grid, a split pane's
            // chat composer), whose keys would otherwise stay live under the
            // bubble. The take's words land in the field without it, and a tap
            // brings the keyboard back (`handleKeyboardRestoreRequest`).
            inputTextView.resignFirstResponder()
            window?.endEditing(true)
        } else {
            focusInputIfLive()
        }
        updateFrame(animated: false)
    }

    private func stopVoiceInput(_ manager: VoiceInputManager) async {
        await ComposerShared.stopVoiceInput(
            manager: manager,
            setText: { [weak self] in self?.setBodyText($0) },
            getTextBeforeRecording: { [weak self] in self?.textBeforeRecording },
            setTextBeforeRecording: { [weak self] in self?.setRecordingPrefix($0) }
        )
    }

    private func cancelVoiceInput(_ manager: VoiceInputManager) async {
        await ComposerShared.cancelVoiceInput(
            manager: manager,
            setTextBeforeRecording: { [weak self] in self?.setRecordingPrefix($0) },
            setSuppressKeyboard: { [weak self] in self?.setKeyboardSuppression($0) }
        )
    }

    private func handleMicTap() async {
        guard let manager = router.voiceInputManager else { return }
        guard ComposerShared.canControlVoiceInput(manager, owner: .reviewCommentInline) else {
            updateMicButton()
            return
        }
        switch ComposerShared.micTapAction(for: manager.state) {
        case .stop:
            await stopVoiceInput(manager)
        case .cancelPreparing:
            await cancelVoiceInput(manager)
        case .start:
            let resolvedLanguage = KeyboardLanguageResolver.shared.resolveForTake(
                responder: inputTextView,
                in: window
            )
            do {
                try await ComposerShared.startVoiceInput(
                    manager: manager,
                    keyboardLanguage: resolvedLanguage,
                    owner: .reviewCommentInline,
                    baseText: inputTextView.text ?? "",
                    getText: { [weak self] in self?.inputTextView.text ?? "" },
                    setText: { [weak self] in self?.setBodyText($0) },
                    setTextBeforeRecording: { [weak self] in self?.setRecordingPrefix($0) },
                    setSuppressKeyboard: { [weak self] in self?.setKeyboardSuppression($0) },
                    // The review card has no focus counter; the keyboard
                    // suppression above focuses the field.
                    getFocusRequestID: { 0 },
                    setFocusRequestID: { _ in }
                )
            } catch {
            }
        case .ignore:
            break
        }
        updateMicButton()
    }

    private func save() {
        guard !isSaving else { return }

        if let manager = router.voiceInputManager,
           ComposerShared.ownsVoiceInput(manager, owner: .reviewCommentInline),
           manager.isRecording || manager.isPreparing {
            isSaving = true
            updateSaveButton()
            Task { @MainActor [weak self] in
                guard let self else { return }
                await ComposerShared.finishOwnedVoiceInputBeforeSubmit(
                    manager: manager,
                    owner: .reviewCommentInline,
                    setText: { [weak self] in self?.setBodyText($0) },
                    getTextBeforeRecording: { [weak self] in self?.textBeforeRecording },
                    setTextBeforeRecording: { [weak self] in self?.setRecordingPrefix($0) },
                    setSuppressKeyboard: { [weak self] in self?.setKeyboardSuppression($0) },
                    restoreKeyboard: false
                )
                saveCurrentBody()
            }
            return
        }

        saveCurrentBody()
    }

    /// Focus for typing, but only while this composer is still the screen's.
    /// A save that fails after the composer closed (Back, another comment, the
    /// screen popped) must not raise the keyboard over what replaced it: the
    /// input is out of the window by then, so the keyboard would come up with
    /// no responder to resign it and stay up for the rest of the app's life.
    private func focusInputIfLive() {
        guard !isTornDown, !suppressKeyboard, inputTextView.isOnVisibleWindow else { return }
        inputTextView.becomeFirstResponder()
    }

    private func saveCurrentBody() {
        let body = (inputTextView.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            isSaving = false
            updateSaveButton()
            return
        }

        isSaving = true
        updateSaveButton()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let didSave = await router.saveInlineComment(body: body, request: request)
            if didSave {
                dismiss()
            } else {
                isSaving = false
                updateSaveButton()
                suppressKeyboard = false
                inputTextView.setKeyboardSuppressed(false)
                focusInputIfLive()
            }
        }
    }

    private func updateSaveButton() {
        let body = (inputTextView.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        saveButton.isEnabled = !isSaving && !body.isEmpty
        var config = saveButton.configuration ?? .filled()
        config.image = UIImage(systemName: isSaving ? "ellipsis" : "arrow.up")
        saveButton.configuration = config
        inputTextView.isEditable = !isSaving
        closeButton.isEnabled = !isSaving
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        KeyboardLanguageResolver.shared.observe(responder: inputTextView)
    }

    func textViewDidChange(_ textView: UITextView) {
        inputTextView.refreshPlaceholder()
        updateSaveButton()
        lastAppliedDictationText = nil
        lastAppliedDictationRevision = -1
        if updateInputTextHeight(animated: true) {
            updateFrame(animated: true)
        }
    }

}

extension ReviewCommentInlineDraftView: ViewHoldsUnsavedWords {
    /// While a save is under way the field is not editable; the words are still nobody else's copy.
    var holdsUnsavedWords: Bool { isSaving }
}

private final class ReviewCommentInlineInputTextView: PastableUITextView {
    private let placeholderLabel = UILabel()
    nonisolated(unsafe) private var textChangeObserver: NSObjectProtocol?

    var placeholder: String = "" {
        didSet {
            placeholderLabel.text = placeholder
            refreshPlaceholder()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refreshPlaceholder()
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        setupPlaceholder()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let textChangeObserver { NotificationCenter.default.removeObserver(textChangeObserver) }
    }

    private func setupPlaceholder() {
        placeholderLabel.font = UIFont.preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = ThemeRuntimeState.currentPalette().comment
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.isUserInteractionEnabled = false
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -15),
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
        ])

        // "queue: .main" so a text change posted from any thread runs this
        // view's main-actor work on the main thread instead of trapping.
        textChangeObserver = NotificationCenter.default.addObserver(
            forName: UITextView.textDidChangeNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.textDidChange() }
        }
    }

    func refreshPlaceholder() {
        let currentText = text ?? ""
        placeholderLabel.isHidden = !currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func textDidChange() {
        refreshPlaceholder()
    }
}

private extension CGRect {
    func isNearlyEqual(to other: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(origin.x - other.origin.x) <= tolerance
            && abs(origin.y - other.origin.y) <= tolerance
            && abs(size.width - other.size.width) <= tolerance
            && abs(size.height - other.size.height) <= tolerance
    }
}
