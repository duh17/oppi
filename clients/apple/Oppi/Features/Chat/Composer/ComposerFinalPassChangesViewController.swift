import DictationCore
import UIKit

/// Show: the take's final text as a word diff, drawn by the composer's own renderer. A
/// `PastableUITextView` takes `DictationFinalPassDiff.Marks` through `applyStyledText`, and a
/// `DictationFinalPassRemovalOverlayView` strikes the removed words at the composer's landing
/// look, held still. Unchanged runs fold into "…" around each change; case and punctuation
/// stay folded behind a toggle until asked for. "Undo to live text" stays pinned at the bottom.
/// A popover at Show when wide, a sheet at the medium height when compact.
@MainActor
final class ComposerFinalPassChangesViewController: UIViewController, RouterModalContainer {
    var onDismissed: (() -> Void)?

    /// Words kept on each side of a change.
    static let context = 6
    private static let popoverWidth: CGFloat = 380
    private static let popoverMaximumHeight: CGFloat = 560
    /// A "…" is one character wide; a tap this close to its middle still opens it.
    private static let minimumHitSize: CGFloat = 44

    private let finalPass: VoiceFinalPassState
    private let colors: ComposerThemeColors
    private let onUndo: () -> Void
    /// Case and punctuation changes the toggle shows: those with a character to mark.
    private let caseCount: Int

    /// Case and punctuation marks show inline; folded away until the toggle shows them.
    private(set) var showsCaseAndPunctuation = false
    /// Every unchanged run shows ("Show all text").
    private var showsAllText = false
    /// Unchanged runs opened by a tap on their "…", in `finalText`.
    private var unfolded: [NSRange] = []
    private(set) var marks: DictationFinalPassDiff.Marks

    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let titleLabel = UILabel()
    private let summaryLabel = UILabel()
    private let toggleRow = UIView()
    let caseToggle = UIButton(type: .system)
    let textView = FinalPassDiffTextView()
    let removalOverlay = DictationFinalPassRemovalOverlayView()
    let undoButton = UIButton(type: .system)
    private let divider = UIView()
    private var textHeight: NSLayoutConstraint?
    private var renderedWidth: CGFloat = 0

    init(
        finalPass: VoiceFinalPassState,
        colors: ComposerThemeColors,
        onUndo: @escaping () -> Void
    ) {
        self.finalPass = finalPass
        self.colors = colors
        self.onUndo = onUndo
        marks = finalPass.diff.marks(caseAndPunctuation: false, context: Self.context)
        caseCount = finalPass.diff.markedCaseOrPunctuationCount
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = colors.bgHighlight
        view.accessibilityIdentifier = "composer.dictation.finalPass.sheet"
        configureHeader()
        configureText()
        configureUndo()
        layout()
        preferredContentSize = CGSize(width: Self.popoverWidth, height: 420)
        registerForTraitChanges([
            UITraitPreferredContentSizeCategory.self,
            UITraitAccessibilityContrast.self,
        ]) { (self: Self, _) in
            // A new text size or contrast: draw the text again and measure its struck words
            // afresh on the next pass (the same take and words would keep their old slots).
            self.renderedWidth = 0
            self.removalOverlay.clear()
            self.view.setNeedsLayout()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The scroll view is the root's own subview, so its width is this pass's; the text
        // view inside it gets its frame later in the pass. One render per width.
        let width = scrollView.bounds.width
        guard width > 0, abs(width - renderedWidth) > 0.5 else { return }
        renderedWidth = width
        render()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil, let onDismissed {
            self.onDismissed = nil
            onDismissed()
        }
    }

    // MARK: - Content

    private func configureHeader() {
        titleLabel.text = "Final pass changes"
        titleLabel.font = UIFont.preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = colors.fg
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header

        let words = finalPass.diff.changedWordCount
        summaryLabel.text = words == 1 ? "1 word changed" : "\(words) words changed"
        summaryLabel.font = UIFont.preferredFont(forTextStyle: .subheadline)
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.textColor = colors.comment
        summaryLabel.numberOfLines = 0

        var toggle = UIButton.Configuration.plain()
        toggle.baseForegroundColor = colors.blue
        // Real insets keep a wrapped title whole at accessibility sizes; the row pulls the
        // button out by them so its text lines up with the summary.
        toggle.contentInsets = Self.toggleInsets
        toggle.titleAlignment = .leading
        toggle.titleLineBreakMode = .byWordWrapping
        toggle.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .subheadline)
            return outgoing
        }
        caseToggle.configuration = toggle
        caseToggle.contentHorizontalAlignment = .leading
        caseToggle.accessibilityIdentifier = "composer.dictation.finalPass.caseToggle"
        caseToggle.addAction(UIAction { [weak self] _ in self?.toggleCaseAndPunctuation() }, for: .touchUpInside)
        toggleRow.isHidden = caseCount == 0
    }

    private static let toggleInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)

    private func configureText() {
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.adjustsFontForContentSizeCategory = true
        let padding = textView.textContainer.lineFragmentPadding
        textView.textContainerInset = UIEdgeInsets(top: 4, left: 16 - padding, bottom: 16, right: 16 - padding)
        textView.isAccessibilityElement = true
        textView.accessibilityTraits = .staticText
        // The text reads once, as the diff; the rotor stops at each changed word inside it.
        textView.accessibilityCustomRotors = [
            UIAccessibilityCustomRotor(name: "Changes") { [weak self] predicate in
                self?.changeRotorResult(from: predicate.currentItem.targetRange, direction: predicate.searchDirection)
            },
        ]
        textView.accessibilityIdentifier = "composer.dictation.finalPass.diffText"
        textView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTextTap)))
        removalOverlay.attach(to: textView)
    }

    private func configureUndo() {
        var undo = UIButton.Configuration.plain()
        undo.title = "Undo to live text"
        undo.baseForegroundColor = colors.blue
        undo.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0)
        undo.titleAlignment = .leading
        undo.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .body).withWeight(.semibold)
            return outgoing
        }
        undoButton.configuration = undo
        undoButton.contentHorizontalAlignment = .leading
        undoButton.accessibilityIdentifier = "composer.dictation.finalPass.sheetUndo"
        undoButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let undo = self.onUndo
            self.dismiss(animated: true) { undo() }
        }, for: .touchUpInside)
        divider.backgroundColor = colors.comment.withAlphaComponent(0.25)
    }

    private func layout() {
        // The header scrolls with the text, so at accessibility sizes all of it is reachable;
        // Undo stays pinned below.
        let header = UIStackView(arrangedSubviews: [titleLabel, summaryLabel, toggleRow])
        header.axis = .vertical
        header.spacing = 4
        caseToggle.translatesAutoresizingMaskIntoConstraints = false
        toggleRow.addSubview(caseToggle)
        for subview in [header, textView, removalOverlay] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(subview)
        }
        contentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentView)
        scrollView.alwaysBounceVertical = false
        for subview in [scrollView, divider, undoButton] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }

        let insets = Self.toggleInsets
        let textHeight = textView.heightAnchor.constraint(equalToConstant: 0)
        self.textHeight = textHeight
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: guide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: divider.topAnchor),

            contentView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            contentView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            header.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),
            header.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            caseToggle.topAnchor.constraint(equalTo: toggleRow.topAnchor),
            caseToggle.bottomAnchor.constraint(equalTo: toggleRow.bottomAnchor),
            caseToggle.leadingAnchor.constraint(equalTo: toggleRow.leadingAnchor, constant: -insets.leading),
            caseToggle.trailingAnchor.constraint(lessThanOrEqualTo: toggleRow.trailingAnchor, constant: insets.trailing),
            caseToggle.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            textView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            textView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            textHeight,
            removalOverlay.topAnchor.constraint(equalTo: textView.topAnchor),
            removalOverlay.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
            removalOverlay.trailingAnchor.constraint(equalTo: textView.trailingAnchor),
            removalOverlay.bottomAnchor.constraint(equalTo: textView.bottomAnchor),

            divider.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            divider.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
            undoButton.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 2),
            undoButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            undoButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
            undoButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -4),
        ])
    }

    /// Draws the current marks at the text's width: the text, then the struck words' slots
    /// (measured once, at that width), then the text's height and the popover's.
    private func render() {
        let width = renderedWidth
        guard width > 0 else { return }
        marks = finalPass.diff.marks(
            caseAndPunctuation: showsCaseAndPunctuation,
            context: showsAllText ? nil : Self.context,
            unfolded: unfolded
        )
        caseToggle.configuration?.title = showsCaseAndPunctuation
            ? "Hide case and punctuation"
            : "+\(caseCount) case and punctuation"
        caseToggle.accessibilityLabel = showsCaseAndPunctuation
            ? "Hide case and punctuation changes"
            : "Show \(caseCount) case and punctuation \(caseCount == 1 ? "change" : "changes")"

        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        textView.font = font
        textView.applyStyledText(
            marks.text,
            font: font,
            baseColor: colors.fg,
            volatileSuffixLength: 0,
            volatileColor: colors.fg,
            finalPassMarks: DictationFinalPassTextMarks(
                wordRanges: marks.wordRanges,
                quietRanges: marks.quietRanges,
                elisionRanges: marks.elisions.map(\.range),
                // The composer's landing look, held still.
                styling: .resolve(phase: .landing, colors: colors, traitCollection: traitCollection)
            )
        )
        textView.accessibilityLabel = marks.spokenText
        textView.accessibilityCustomActions = marks.elisions.isEmpty ? nil : [
            UIAccessibilityCustomAction(name: "Show all text") { [weak self] _ in
                self?.showAllText()
                return true
            },
        ]

        removalOverlay.textViewWidth = width
        removalOverlay.apply(take: finalPass.take, phase: .landing, items: marks.removed, colors: colors)
        let height = ceil(textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        if let textHeight, abs(textHeight.constant - height) > 0.5 {
            textHeight.constant = height
        }
        updatePreferredContentSize(width: width)
    }

    /// The popover's height: all of the content up to a cap. A sheet ignores it.
    private func updatePreferredContentSize(width: CGFloat) {
        let fitting = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let content = contentView.systemLayoutSizeFitting(
            fitting,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        let undo = undoButton.systemLayoutSizeFitting(
            CGSize(width: width - 32, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        let size = CGSize(
            width: Self.popoverWidth,
            height: min(Self.popoverMaximumHeight, ceil(content + undo + 7))
        )
        if abs(preferredContentSize.height - size.height) > 0.5 {
            preferredContentSize = size
        }
    }

    // MARK: - Actions

    func toggleCaseAndPunctuation() {
        showsCaseAndPunctuation.toggle()
        render()
        UIAccessibility.post(notification: .layoutChanged, argument: caseToggle)
    }

    /// Opens one folded run in place.
    func unfold(_ elision: DictationFinalPassDiff.Elision) {
        unfolded.append(elision.hiddenRange)
        render()
    }

    func showAllText() {
        showsAllText = true
        render()
    }

    @objc private func handleTextTap(_ tap: UITapGestureRecognizer) {
        guard let elision = elision(at: tap.location(in: textView)) else { return }
        unfold(elision)
    }

    /// The "…" a tap at `point` (text view coordinates) opens: each answers in at least a
    /// 44 pt square around itself, so its small glyph is still easy to hit. When two squares
    /// overlap, the "…" whose glyph centre is nearest the tap wins.
    func elision(at point: CGPoint) -> DictationFinalPassDiff.Elision? {
        let minimum = Self.minimumHitSize
        var best: (elision: DictationFinalPassDiff.Elision, distanceSquared: CGFloat)?
        for elision in marks.elisions {
            let glyph = rect(of: elision.range)
            guard !glyph.isNull else { continue }
            let hitRect = glyph.insetBy(
                dx: min(0, (glyph.width - minimum) / 2),
                dy: min(0, (glyph.height - minimum) / 2)
            )
            guard hitRect.contains(point) else { continue }
            let dx = point.x - glyph.midX
            let dy = point.y - glyph.midY
            let distanceSquared = dx * dx + dy * dy
            if best.map({ distanceSquared < $0.distanceSquared }) ?? true {
                best = (elision, distanceSquared)
            }
        }
        return best?.elision
    }

    /// The "Changes" rotor's next or previous changed word from `current`, in the text view.
    func changeRotorResult(
        from current: UITextRange?,
        direction: UIAccessibilityCustomRotor.Direction
    ) -> UIAccessibilityCustomRotorItemResult? {
        textView.finalPassChangeRotorResult(for: marks, from: current, direction: direction)
    }

    private func rect(of range: NSRange) -> CGRect {
        textView.textRange(forUTF16Range: range).map { textView.firstRect(for: $0) } ?? .null
    }

    static func present(
        finalPass: VoiceFinalPassState,
        colors: ComposerThemeColors,
        arrowDirections: UIPopoverArrowDirection = .down,
        onUndo: @escaping () -> Void,
        from presenter: UIViewController,
        sourceView: UIView
    ) {
        let controller = ComposerFinalPassChangesViewController(finalPass: finalPass, colors: colors, onUndo: onUndo)
        // At accessibility text sizes the medium height holds a few lines: open at full height.
        let opensLarge = presenter.traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        Router.present(
            controller,
            presentation: .popoverOrSheet(
                detents: [.medium(), .large()],
                selected: opensLarge ? .large : nil,
                grabber: true
            ).arrowDirections(arrowDirections),
            from: presenter,
            sourceView: sourceView
        )
    }
}

/// Show and terminal bubble diff text: the composer's text view, read once, as the diff.
/// VoiceOver takes its label (`Marks.spokenText`); UIKit would read the plain text again
/// as the value.
final class FinalPassDiffTextView: PastableUITextView {
    override var accessibilityValue: String? {
        get { nil }
        set {}
    }

    /// Converts a UTF-16 `NSRange` into a `UITextRange` in this text view.
    func textRange(forUTF16Range range: NSRange) -> UITextRange? {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length) else { return nil }
        return textRange(from: start, to: end)
    }

    /// Shared "Changes" VoiceOver rotor step over `marks.wordRanges`, used by both
    /// composer Show and the terminal dictation bubble.
    func finalPassChangeRotorResult(
        for marks: DictationFinalPassDiff.Marks,
        from current: UITextRange?,
        direction: UIAccessibilityCustomRotor.Direction
    ) -> UIAccessibilityCustomRotorItemResult? {
        let offset = current.map { self.offset(from: beginningOfDocument, to: $0.start) }
        let target = switch direction {
        case .previous: marks.wordRanges.last { range in offset.map { range.location < $0 } ?? true }
        default: marks.wordRanges.first { range in offset.map { range.location > $0 } ?? true }
        }
        guard let target, let range = textRange(forUTF16Range: target) else { return nil }
        return UIAccessibilityCustomRotorItemResult(targetElement: self, targetRange: range)
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}

/// Coordinates single-step undo registration on a composer's `UITextView.undoManager`
/// when a dictation final pass lands, so both the notice's Undo button and system
/// Undo (Cmd+Z / shake) restore the live text cleanly in one undo step.
@MainActor
final class DictationFinalPassUndoController {
    static let actionName = "Dictation Final Pass"

    private enum UndoState: Equatable {
        case idle
        case registered(take: VoiceCaptureTakeIdentity, liveText: String, finalText: String)
        case undone(liveText: String, finalText: String)
        case redone(liveText: String, finalText: String)
    }

    private var undoState: UndoState = .idle
    private var isExecutingRegisteredAction = false
    private weak var trackedUndoManager: UndoManager?

    isolated deinit {
        trackedUndoManager?.removeAllActions(withTarget: self)
    }

    func clear() {
        trackedUndoManager?.removeAllActions(withTarget: self)
        undoState = .idle
    }

    func registerIfNeeded(
        state: VoiceFinalPassState?,
        textView: PastableUITextView,
        manager: VoiceInputManager?,
        currentText: (@MainActor () -> String)? = nil,
        applyText: @escaping @MainActor (String) -> Void
    ) {
        let readText: @MainActor () -> String = currentText ?? { [weak textView] in textView?.text ?? "" }
        guard let state else {
            switch undoState {
            case .idle:
                return
            case .registered:
                // Final pass cleared without an undo (send, new take, or edit):
                // drop our registered undo actions so Cmd+Z can never resurrect old text.
                clear()
            case .undone(let liveText, _):
                if readText() != liveText {
                    clear()
                }
            case .redone(_, let finalText):
                if readText() != finalText {
                    clear()
                }
            }
            return
        }

        if case .registered(let take, _, _) = undoState, take == state.take {
            return
        }

        clear()
        guard let undoManager = textView.undoManager else { return }
        trackedUndoManager = undoManager
        undoState = .registered(
            take: state.take,
            liveText: state.liveFullText,
            finalText: state.finalFullText
        )
        registerUndoStep(
            undoManager: undoManager,
            liveText: state.liveFullText,
            finalText: state.finalFullText,
            manager: manager,
            currentText: readText,
            applyText: applyText
        )
    }

    func performUndoButton(
        textView: PastableUITextView,
        manager: VoiceInputManager?,
        currentText: (@MainActor () -> String)? = nil,
        applyText: @escaping @MainActor (String) -> Void
    ) {
        guard let state = manager?.currentComposerFinalPass else { return }
        let readText: @MainActor () -> String = currentText ?? { [weak textView] in textView?.text ?? "" }
        let liveText = state.liveFullText
        let finalText = state.finalFullText
        if let undoManager = textView.undoManager,
           case .registered(let take, _, _) = undoState,
           take == state.take,
           undoManager.canUndo,
           undoManager.undoActionName == Self.actionName {
            undoManager.undo()
            if manager?.currentComposerFinalPass == nil {
                return
            }
        }
        _ = manager?.undoFinalPass()
        undoState = .undone(liveText: liveText, finalText: finalText)
        applyText(liveText)
        if let undoManager = textView.undoManager {
            trackedUndoManager = undoManager
            registerRedoStep(
                undoManager: undoManager,
                liveText: liveText,
                finalText: finalText,
                manager: manager,
                currentText: readText,
                applyText: applyText
            )
        }
    }

    private func withDiscreteUndoGroup(
        on undoManager: UndoManager,
        _ body: () -> Void
    ) {
        let needsExplicitGroup = undoManager.groupingLevel == 0
        let previousGroupsByEvent = undoManager.groupsByEvent
        if needsExplicitGroup {
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
        }
        body()
        if needsExplicitGroup {
            undoManager.endUndoGrouping()
            undoManager.groupsByEvent = previousGroupsByEvent
        }
    }

    private func registerUndoStep(
        undoManager: UndoManager,
        liveText: String,
        finalText: String,
        manager: VoiceInputManager?,
        currentText: @escaping @MainActor () -> String,
        applyText: @escaping @MainActor (String) -> Void
    ) {
        withDiscreteUndoGroup(on: undoManager) {
            undoManager.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    guard !target.isExecutingRegisteredAction else { return }
                    switch target.undoState {
                    case .registered(let take, _, let expectedFinal):
                        guard expectedFinal == finalText,
                              currentText() == finalText,
                              manager == nil || manager?.currentComposerFinalPass?.take == take else {
                            target.undoState = .idle
                            return
                        }
                    case .redone(_, let expectedFinal):
                        guard expectedFinal == finalText,
                              currentText() == finalText else {
                            target.undoState = .idle
                            return
                        }
                    case .idle, .undone:
                        return
                    }
                    target.isExecutingRegisteredAction = true
                    defer { target.isExecutingRegisteredAction = false }
                    _ = manager?.undoFinalPass()
                    target.undoState = .undone(liveText: liveText, finalText: finalText)
                    applyText(liveText)
                    target.registerRedoStep(
                        undoManager: undoManager,
                        liveText: liveText,
                        finalText: finalText,
                        manager: manager,
                        currentText: currentText,
                        applyText: applyText
                    )
                }
            }
            undoManager.setActionName(Self.actionName)
        }
    }

    private func registerRedoStep(
        undoManager: UndoManager,
        liveText: String,
        finalText: String,
        manager: VoiceInputManager?,
        currentText: @escaping @MainActor () -> String,
        applyText: @escaping @MainActor (String) -> Void
    ) {
        withDiscreteUndoGroup(on: undoManager) {
            undoManager.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    guard !target.isExecutingRegisteredAction else { return }
                    guard case .undone(let expectedLive, _) = target.undoState,
                          expectedLive == liveText,
                          currentText() == liveText else {
                        target.undoState = .idle
                        return
                    }
                    target.isExecutingRegisteredAction = true
                    defer { target.isExecutingRegisteredAction = false }
                    target.undoState = .redone(liveText: liveText, finalText: finalText)
                    applyText(finalText)
                    target.registerUndoStep(
                        undoManager: undoManager,
                        liveText: liveText,
                        finalText: finalText,
                        manager: manager,
                        currentText: currentText,
                        applyText: applyText
                    )
                }
            }
            undoManager.setActionName(Self.actionName)
        }
    }
}
