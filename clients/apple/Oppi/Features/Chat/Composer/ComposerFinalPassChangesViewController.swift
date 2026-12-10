import UIKit

/// Lists the final-pass word changes, then case and punctuation changes apart,
/// with an "Undo to live text" action. Presented as a popover above the composer's
/// `Show` button in both inline and expanded composers.
@MainActor
final class ComposerFinalPassChangesViewController: UIViewController, RouterModalContainer {
    var onDismissed: (() -> Void)?

    private let diff: DictationFinalPassDiff
    private let colors: ComposerThemeColors
    private let onUndo: () -> Void

    private let scrollView = UIScrollView()
    private let stack = UIStackView()

    init(
        diff: DictationFinalPassDiff,
        colors: ComposerThemeColors,
        onUndo: @escaping () -> Void
    ) {
        self.diff = diff
        self.colors = colors
        self.onUndo = onUndo
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = colors.bgHighlight
        view.accessibilityIdentifier = "composer.dictation.finalPass.sheet"

        scrollView.alwaysBounceVertical = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(scrollView)
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -14),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32),
        ])

        buildContent()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil, let onDismissed {
            self.onDismissed = nil
            onDismissed()
        }
    }

    private func buildContent() {
        let titleLabel = UILabel()
        titleLabel.text = "Final pass changes"
        titleLabel.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = colors.fg
        titleLabel.numberOfLines = 0
        stack.addArrangedSubview(titleLabel)

        for change in diff.wordChanges {
            let row = UILabel()
            row.numberOfLines = 0
            row.adjustsFontForContentSizeCategory = true
            row.attributedText = formattedWordChange(change)
            stack.addArrangedSubview(row)
        }

        if let summary = diff.caseOrPunctuationSummary {
            let caseLabel = UILabel()
            caseLabel.text = "Case and punctuation: \(summary)"
            caseLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
            caseLabel.adjustsFontForContentSizeCategory = true
            caseLabel.textColor = colors.comment
            caseLabel.numberOfLines = 0
            stack.addArrangedSubview(caseLabel)
            stack.setCustomSpacing(10, after: caseLabel)
        }

        let undoButton = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.title = "Undo to live text"
        config.baseForegroundColor = colors.blue
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 2, trailing: 0)
        config.titleAlignment = .leading
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            return outgoing
        }
        undoButton.configuration = config
        undoButton.contentHorizontalAlignment = .leading
        undoButton.accessibilityIdentifier = "composer.dictation.finalPass.sheetUndo"
        undoButton.accessibilityLabel = "Undo to live text"
        undoButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let undo = self.onUndo
            self.dismiss(animated: true) {
                undo()
            }
        }, for: .touchUpInside)
        stack.addArrangedSubview(undoButton)

        let targetWidth: CGFloat = 320
        let fitted = stack.systemLayoutSizeFitting(
            CGSize(width: targetWidth - 32, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        preferredContentSize = CGSize(
            width: targetWidth,
            height: min(360, ceil(fitted.height) + 28)
        )
    }

    private func formattedWordChange(_ change: DictationFinalPassDiff.WordChange) -> NSAttributedString {
        let bodyFont = UIFont.preferredFont(forTextStyle: .subheadline)
        let result = NSMutableAttributedString()
        if !change.removedText.isEmpty && !change.insertedText.isEmpty {
            result.append(NSAttributedString(
                string: "\(change.removedText) → ",
                attributes: [.font: bodyFont, .foregroundColor: colors.comment]
            ))
            result.append(NSAttributedString(
                string: change.insertedText,
                attributes: [.font: bodyFont, .foregroundColor: colors.fg]
            ))
        } else if !change.insertedText.isEmpty {
            result.append(NSAttributedString(
                string: "Added ",
                attributes: [.font: bodyFont, .foregroundColor: colors.comment]
            ))
            result.append(NSAttributedString(
                string: change.insertedText,
                attributes: [.font: bodyFont, .foregroundColor: colors.fg]
            ))
        } else {
            result.append(NSAttributedString(
                string: "Removed ",
                attributes: [.font: bodyFont, .foregroundColor: colors.comment]
            ))
            result.append(NSAttributedString(
                string: change.removedText,
                attributes: [
                    .font: bodyFont,
                    .foregroundColor: colors.red,
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: colors.red,
                ]
            ))
        }
        return result
    }

    static func present(
        diff: DictationFinalPassDiff,
        colors: ComposerThemeColors,
        arrowDirections: UIPopoverArrowDirection = .down,
        onUndo: @escaping () -> Void,
        from presenter: UIViewController,
        sourceView: UIView
    ) {
        let controller = ComposerFinalPassChangesViewController(
            diff: diff,
            colors: colors,
            onUndo: onUndo
        )
        Router.present(
            controller,
            presentation: .popover.arrowDirections(arrowDirections).keepsPopoverInCompactWidth(),
            from: presenter,
            sourceView: sourceView
        )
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
