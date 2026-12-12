import UIKit

/// The terminal's dictation bubble over the grid: grows with the whole take's
/// live text (blue caret and tentative tail), snaps to whole laid-out lines up
/// to ~40% of visible terminal height (shrinking to 1 line and scrolling the
/// whole bubble inside `availableTerminalHeight - 16 pt` on tight viewports),
/// shows a soft bottom fade whenever more text lies below, renders the shared
/// final-pass diff highlight and notice at Stop, offers Insert (primary accent),
/// Send (neutral, return glyph), Copy (neutral), and Dismiss (`×`, Dynamic-Type
/// scaled, 44 × 44 pt), and collapses in place to `"Dictation discarded · Undo"`
/// after Dismiss.
@MainActor
final class SSHTerminalDictationTailView: UIView, UITextViewDelegate {
    struct LayoutMetrics: Equatable {
        let height: CGFloat
        let maxHeight: CGFloat
        let isScrollEnabled: Bool
    }

    var onInsert: () -> Void = {}
    var onSend: () -> Void = {}
    var onCopy: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onUndoDiscard: () -> Void = {}
    var onShowFinalPass: (UIView) -> Void = { _ in }
    var onUndoFinalPass: () -> Void = {}

    private static let horizontalPadding: CGFloat = 14
    private static let verticalPadding: CGFloat = 10
    private static let rowSpacing: CGFloat = 8
    private static let iconSlotWidth: CGFloat = 20
    private static let dismissButtonSize: CGFloat = 44
    private static let terminalVerticalMargin: CGFloat = 16
    private static let bottomFadeHeight: CGFloat = 22

    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let outerColumn = UIStackView()
    let bubbleScrollView = UIScrollView()
    private let contentColumn = UIStackView()
    private let textRow = UIStackView()
    private let waveformSlot = UIView()
    let waveformIcon = UIImageView()
    private let textContainer = UIView()
    private let textFadeHost = UIView()
    private let bottomFadeMask = CAGradientLayer()
    let textView = FinalPassDiffTextView()
    private let placeholderLabel = UILabel()
    private let liveCaretView = UIView()
    let removalOverlay = DictationFinalPassRemovalOverlayView()
    let dismissButton = UIButton(type: .system)

    private let noticeDivider = UIView()
    let finalPassNotice = DictationFinalPassNoticeRowView(identifierPrefix: "sshTerminal.dictation.finalPass")
    var finalPassShowButton: UIButton { finalPassNotice.showButton }
    var finalPassUndoButton: UIButton { finalPassNotice.undoButton }

    /// Pinned compact `Show` + `Undo` row (no summary label) shown above
    /// `actionRow` when the full final-pass notice cannot fit in tight viewports.
    let compactFinalPassRow = UIStackView()
    let compactShowButton = UIButton(type: .system)
    let compactUndoButton = UIButton(type: .system)

    private let actionRow = UIStackView()
    let insertButton = UIButton(type: .system)
    let sendButton = UIButton(type: .system)
    let copyButton = UIButton(type: .system)

    private let discardedRow = UIStackView()
    private let discardedLabel = UILabel()
    let discardedUndoButton = UIButton(type: .system)

    private var textHeightConstraint: NSLayoutConstraint?
    private var waveformSlotHeightConstraint: NSLayoutConstraint?
    private var availableTerminalHeight: CGFloat = 0
    private var lastAppliedState: SSHTerminalDictation.BubbleState?
    private var lastAppliedColors: ComposerThemeColors?
    private var lastMeasuredWidth: CGFloat = 0
    private var lastScrolledText = ""
    /// Last final-pass marks handed to `PastableUITextView.applyStyledText`.
    private(set) var lastAppliedFinalPassMarks: DictationFinalPassTextMarks?
    /// Incremented whenever the bubble flashes scroll indicators on entering review.
    private(set) var scrollIndicatorFlashCount = 0

    /// Whether the soft bottom fade mask is currently active over overflowing text.
    var showsBottomTextFade: Bool {
        textFadeHost.layer.mask === bottomFadeMask
    }

    /// Conservative maximum review height (40% cap or minimum 3-line review with
    /// notice and actions, capped at `availableTerminalHeight - 16 pt`), used
    /// once when the bubble appears so placement does not flip mid-sentence or at Stop.
    static func maximumReviewHeight(
        availableTerminalHeight: CGFloat,
        traitCollection: UITraitCollection
    ) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let lineAdvance = ceil(font.lineHeight + 2)
        let chrome = estimatedChromeHeight(
            showsNotice: true,
            showsActions: true,
            traitCollection: traitCollection
        )
        let cap = availableTerminalHeight > 0
            ? max(floor(availableTerminalHeight - terminalVerticalMargin), 44)
            : 400
        let minReview = lineAdvance * 3 + 4 + chrome
        let target = availableTerminalHeight > 0
            ? max(floor(availableTerminalHeight * 0.40), minReview)
            : minReview
        return min(target, cap)
    }

    private static func estimatedChromeHeight(
        showsNotice: Bool,
        compactNotice: Bool = false,
        showsActions: Bool,
        traitCollection: UITraitCollection
    ) -> CGFloat {
        let isAccessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        var chrome = verticalPadding * 2
        if showsNotice {
            if compactNotice {
                let rowHeight = isAccessibility
                    ? max(44, ceil(UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 44, compatibleWith: traitCollection)))
                    : 44
                chrome += rowSpacing + rowHeight
            } else {
                chrome += rowSpacing * 2 + (isAccessibility ? 120 : 44)
            }
        }
        if showsActions {
            chrome += rowSpacing + (isAccessibility ? 196 : 44)
        }
        return chrome
    }

    /// Pure text-height sizing rule: wraps from 1 line up to ~40% of visible
    /// terminal height (minimum 3 lines when they fit; shrinks cleanly down to
    /// 1 line when chrome + 3 lines would exceed `availableTerminalHeight - 16 pt`),
    /// snapped to whole laid-out lines so every visible line keeps its full
    /// descenders and no following line peeks in and gets sliced.
    static func textLayoutMetrics(
        measuredTextHeight: CGFloat,
        lineHeight: CGFloat,
        verticalInsets: CGFloat,
        availableTerminalHeight: CGFloat,
        chromeHeight: CGFloat,
        lineFragmentBottoms: [CGFloat] = [],
        topInset: CGFloat? = nil,
        minimumRowHeight: CGFloat = 0
    ) -> LayoutMetrics {
        let exactLineHeight = max(lineHeight, 1)
        let safeInsets = max(verticalInsets, 0)
        let resolvedTopInset = max(topInset ?? (safeInsets / 2), 0)
        let resolvedBottomInset = max(safeInsets - resolvedTopInset, 0)

        let firstLineHeight = lineFragmentBottoms.first ?? exactLineHeight
        let minOneLine = ceil(firstLineHeight + safeInsets)
        let minRowFloor = minimumRowHeight > 0
            ? max(minOneLine, ceil(minimumRowHeight + resolvedTopInset))
            : minOneLine
        let minThreeLines: CGFloat
        if lineFragmentBottoms.count >= 3 {
            minThreeLines = ceil(lineFragmentBottoms[2] + resolvedTopInset)
        } else {
            minThreeLines = ceil(firstLineHeight * 3 + resolvedTopInset)
        }
        let safeChrome = max(chromeHeight, 0)

        let wholeBubbleCap = availableTerminalHeight > 0
            ? max(floor(availableTerminalHeight - terminalVerticalMargin), minOneLine)
            : .greatestFiniteMagnitude
        let availableForText = wholeBubbleCap - safeChrome
        let allowsBelowThreeLines = availableTerminalHeight > 0 && availableForText < minThreeLines

        let rawMaxHeight: CGFloat
        if availableTerminalHeight > 0 {
            let fortyPercent = floor(availableTerminalHeight * 0.40) - safeChrome
            if availableForText >= minThreeLines {
                rawMaxHeight = min(max(minThreeLines, fortyPercent), availableForText)
            } else {
                rawMaxHeight = max(minRowFloor, floor(availableForText))
            }
        } else {
            rawMaxHeight = minThreeLines
        }

        let minLineCount = allowsBelowThreeLines ? 1 : 3
        let maxHeight: CGFloat
        if !lineFragmentBottoms.isEmpty {
            let minVisibleIndex = min(minLineCount - 1, lineFragmentBottoms.count - 1)
            var lastWholeIndex = minVisibleIndex
            for index in minVisibleIndex..<lineFragmentBottoms.count {
                if floor(resolvedTopInset + lineFragmentBottoms[index]) <= rawMaxHeight {
                    lastWholeIndex = index
                } else {
                    break
                }
            }
            let hasMoreLines = lastWholeIndex + 1 < lineFragmentBottoms.count
            let snappedBottom = resolvedTopInset + lineFragmentBottoms[lastWholeIndex]
            if allowsBelowThreeLines, hasMoreLines {
                // On tight viewports (< 3 lines fit, e.g. AX XL + keyboard), don't
                // trim down to whole lines and leave a blank band: use the available
                // budget so the next line peeks cleanly under the soft bottom fade.
                let nextLineBottom = ceil(resolvedTopInset + lineFragmentBottoms[lastWholeIndex + 1])
                let peekTarget = max(floor(rawMaxHeight), ceil(snappedBottom + exactLineHeight * 0.35))
                maxHeight = min(nextLineBottom, lastWholeIndex == 0 ? peekTarget : max(floor(snappedBottom), floor(rawMaxHeight)))
            } else {
                maxHeight = hasMoreLines
                    ? floor(snappedBottom)
                    : ceil(snappedBottom + resolvedBottomInset)
            }
        } else {
            let maxWholeLines = max(minLineCount, Int(floor((rawMaxHeight - resolvedTopInset) / exactLineHeight)))
            maxHeight = floor(resolvedTopInset + exactLineHeight * CGFloat(maxWholeLines))
        }

        let natural: CGFloat
        if let lastBottom = lineFragmentBottoms.last {
            natural = max(ceil(resolvedTopInset + lastBottom + resolvedBottomInset), minOneLine)
        } else {
            natural = max(ceil(measuredTextHeight), minOneLine)
        }
        let clamped = min(natural, maxHeight)
        return LayoutMetrics(
            height: clamped,
            maxHeight: maxHeight,
            isScrollEnabled: natural > maxHeight + 0.5
        )
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = true
        isAccessibilityElement = false
        accessibilityIdentifier = "sshTerminal.dictationTail"

        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.cornerConfiguration = .corners(radius: 18)
        glass.layer.cornerRadius = 18
        glass.clipsToBounds = true
        addSubview(glass)

        bubbleScrollView.translatesAutoresizingMaskIntoConstraints = false
        bubbleScrollView.backgroundColor = .clear
        bubbleScrollView.showsHorizontalScrollIndicator = false
        bubbleScrollView.showsVerticalScrollIndicator = true
        bubbleScrollView.alwaysBounceVertical = false
        bubbleScrollView.isScrollEnabled = false
        bubbleScrollView.contentInsetAdjustmentBehavior = .never
        bubbleScrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        configureTextRow()
        configureNoticeRow()
        configureCompactNoticeRow()
        configureActionRow()
        configureDiscardedRow()

        contentColumn.axis = .vertical
        contentColumn.alignment = .fill
        contentColumn.spacing = Self.rowSpacing
        contentColumn.translatesAutoresizingMaskIntoConstraints = false
        for view in [textRow, noticeDivider, finalPassNotice] as [UIView] {
            contentColumn.addArrangedSubview(view)
        }
        bubbleScrollView.addSubview(contentColumn)

        compactFinalPassRow.setContentCompressionResistancePriority(.required, for: .vertical)
        compactFinalPassRow.setContentHuggingPriority(.required, for: .vertical)
        actionRow.setContentCompressionResistancePriority(.required, for: .vertical)
        actionRow.setContentHuggingPriority(.required, for: .vertical)

        outerColumn.axis = .vertical
        outerColumn.alignment = .fill
        outerColumn.spacing = Self.rowSpacing
        outerColumn.translatesAutoresizingMaskIntoConstraints = false
        outerColumn.isLayoutMarginsRelativeArrangement = true
        outerColumn.layoutMargins = UIEdgeInsets(
            top: Self.verticalPadding,
            left: Self.horizontalPadding,
            bottom: Self.verticalPadding,
            right: Self.horizontalPadding
        )
        for view in [bubbleScrollView, compactFinalPassRow, actionRow, discardedRow] as [UIView] {
            outerColumn.addArrangedSubview(view)
        }
        glass.contentView.addSubview(outerColumn)

        let preferredScrollHeight = bubbleScrollView.heightAnchor.constraint(equalTo: contentColumn.heightAnchor)
        preferredScrollHeight.priority = .defaultHigh - 2
        let minScrollHeight = bubbleScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minScrollHeight.priority = .defaultHigh - 1

        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerColumn.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            outerColumn.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            outerColumn.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            outerColumn.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            contentColumn.topAnchor.constraint(equalTo: bubbleScrollView.contentLayoutGuide.topAnchor),
            contentColumn.bottomAnchor.constraint(equalTo: bubbleScrollView.contentLayoutGuide.bottomAnchor),
            contentColumn.leadingAnchor.constraint(equalTo: bubbleScrollView.contentLayoutGuide.leadingAnchor),
            contentColumn.trailingAnchor.constraint(equalTo: bubbleScrollView.contentLayoutGuide.trailingAnchor),
            contentColumn.widthAnchor.constraint(equalTo: bubbleScrollView.frameLayoutGuide.widthAnchor),
            preferredScrollHeight,
            minScrollHeight,
        ])

        updateDynamicTypeLayout()
        registerForTraitChanges([
            UITraitPreferredContentSizeCategory.self,
            UITraitAccessibilityContrast.self,
        ]) { (self: Self, _) in
            self.updateDynamicTypeLayout()
            self.lastMeasuredWidth = 0
            self.removalOverlay.clear()
            if let state = self.lastAppliedState, let colors = self.lastAppliedColors {
                self.apply(state: state, colors: colors, availableTerminalHeight: self.availableTerminalHeight)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureTextRow() {
        waveformIcon.translatesAutoresizingMaskIntoConstraints = false
        waveformIcon.image = UIImage(systemName: "waveform")
        waveformIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        waveformIcon.contentMode = .scaleAspectFit
        waveformIcon.isAccessibilityElement = false

        waveformSlot.translatesAutoresizingMaskIntoConstraints = false
        waveformSlot.addSubview(waveformIcon)
        let slotHeight = waveformSlot.heightAnchor.constraint(equalToConstant: 24)
        slotHeight.priority = .required - 1
        waveformSlotHeightConstraint = slotHeight
        let slotWidth = waveformSlot.widthAnchor.constraint(equalToConstant: Self.iconSlotWidth)
        slotWidth.priority = .required - 1
        NSLayoutConstraint.activate([
            slotWidth,
            slotHeight,
            waveformIcon.centerXAnchor.constraint(equalTo: waveformSlot.centerXAnchor),
            waveformIcon.centerYAnchor.constraint(equalTo: waveformSlot.centerYAnchor),
        ])

        bottomFadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        bottomFadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        bottomFadeMask.colors = [
            UIColor.white.cgColor,
            UIColor.white.cgColor,
            UIColor.clear.cgColor,
        ]

        textFadeHost.translatesAutoresizingMaskIntoConstraints = false
        textFadeHost.backgroundColor = .clear

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.delegate = self
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = false
        textView.alwaysBounceVertical = false
        textView.showsVerticalScrollIndicator = true
        textView.backgroundColor = .clear
        textView.adjustsFontForContentSizeCategory = true
        textView.textContainerInset = UIEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.isAccessibilityElement = true
        textView.accessibilityTraits = .staticText
        textView.accessibilityIdentifier = "sshTerminal.dictation.text"

        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.numberOfLines = 1
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.isUserInteractionEnabled = false

        liveCaretView.layer.cornerRadius = 1
        liveCaretView.isUserInteractionEnabled = false
        liveCaretView.isAccessibilityElement = false
        liveCaretView.isHidden = true
        textView.addSubview(liveCaretView)

        removalOverlay.translatesAutoresizingMaskIntoConstraints = false
        removalOverlay.attach(to: textView)

        textFadeHost.addSubview(textView)
        textFadeHost.addSubview(removalOverlay)

        textContainer.translatesAutoresizingMaskIntoConstraints = false
        textContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textContainer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textContainer.addSubview(textFadeHost)
        textContainer.addSubview(placeholderLabel)

        let textHeight = textView.heightAnchor.constraint(equalToConstant: 26)
        textHeight.priority = .required - 1
        textHeightConstraint = textHeight
        NSLayoutConstraint.activate([
            textFadeHost.topAnchor.constraint(equalTo: textContainer.topAnchor),
            textFadeHost.bottomAnchor.constraint(equalTo: textContainer.bottomAnchor),
            textFadeHost.leadingAnchor.constraint(equalTo: textContainer.leadingAnchor),
            textFadeHost.trailingAnchor.constraint(equalTo: textContainer.trailingAnchor),
            textView.topAnchor.constraint(equalTo: textFadeHost.topAnchor),
            textView.bottomAnchor.constraint(equalTo: textFadeHost.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: textFadeHost.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: textFadeHost.trailingAnchor),
            textHeight,
            placeholderLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 6),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: textView.trailingAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: textView.topAnchor, constant: 2),
            removalOverlay.topAnchor.constraint(equalTo: textView.topAnchor),
            removalOverlay.bottomAnchor.constraint(equalTo: textView.bottomAnchor),
            removalOverlay.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
            removalOverlay.trailingAnchor.constraint(equalTo: textView.trailingAnchor),
        ])

        var dismissConfig = UIButton.Configuration.plain()
        dismissConfig.image = UIImage(systemName: "xmark")
        dismissConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline)
        dismissConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 12, trailing: 0)
        dismissButton.configuration = dismissConfig
        dismissButton.drawsComposerChrome()
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.accessibilityIdentifier = "sshTerminal.dictation.dismiss"
        dismissButton.accessibilityLabel = String(localized: "Dismiss dictation")
        dismissButton.addAction(UIAction { [weak self] _ in self?.onDismiss() }, for: .touchUpInside)
        let dismissWidth = dismissButton.widthAnchor.constraint(equalToConstant: Self.dismissButtonSize)
        dismissWidth.priority = .required - 1
        let dismissHeight = dismissButton.heightAnchor.constraint(equalToConstant: Self.dismissButtonSize)
        dismissHeight.priority = .required - 1
        NSLayoutConstraint.activate([dismissWidth, dismissHeight])
        dismissButton.isHidden = true

        textRow.axis = .horizontal
        textRow.alignment = .top
        textRow.spacing = Self.rowSpacing
        textRow.addArrangedSubview(waveformSlot)
        textRow.addArrangedSubview(textContainer)
        textRow.addArrangedSubview(dismissButton)
    }

    private func configureNoticeRow() {
        noticeDivider.translatesAutoresizingMaskIntoConstraints = false
        let dividerHeight = noticeDivider.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale))
        dividerHeight.priority = .required - 1
        dividerHeight.isActive = true
        noticeDivider.isHidden = true

        finalPassNotice.accessibilityIdentifier = "sshTerminal.dictation.finalPass"
        finalPassNotice.onShow = { [weak self] source in self?.onShowFinalPass(source) }
        finalPassNotice.onUndo = { [weak self] in self?.onUndoFinalPass() }
        finalPassNotice.isHidden = true
    }

    private func configureCompactNoticeRow() {
        configureCompactNoticeButton(
            compactShowButton,
            title: String(localized: "Show"),
            symbol: "eye",
            identifier: "sshTerminal.dictation.finalPassCompact.show",
            accessibilityLabel: String(localized: "Show final pass changes")
        ) { [weak self] in
            guard let self else { return }
            self.onShowFinalPass(self.compactShowButton)
        }
        configureCompactNoticeButton(
            compactUndoButton,
            title: String(localized: "Undo"),
            symbol: "arrow.uturn.backward",
            identifier: "sshTerminal.dictation.finalPassCompact.undo",
            accessibilityLabel: String(localized: "Undo final pass changes")
        ) { [weak self] in
            self?.onUndoFinalPass()
        }

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        compactFinalPassRow.axis = .horizontal
        compactFinalPassRow.alignment = .center
        compactFinalPassRow.spacing = 12
        compactFinalPassRow.accessibilityIdentifier = "sshTerminal.dictation.finalPassCompact"
        compactFinalPassRow.addArrangedSubview(compactShowButton)
        compactFinalPassRow.addArrangedSubview(compactUndoButton)
        compactFinalPassRow.addArrangedSubview(spacer)
        compactFinalPassRow.isHidden = true
    }

    private func configureCompactNoticeButton(
        _ button: UIButton,
        title: String,
        symbol: String,
        identifier: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) {
        button.drawsComposerChrome()
        var config = UIButton.Configuration.plain()
        config.title = title
        config.image = UIImage(systemName: symbol)
        config.imagePadding = 5
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            let descriptor = UIFont.preferredFont(forTextStyle: .footnote).fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
            ])
            outgoing.font = UIFont(descriptor: descriptor, size: 0)
            return outgoing
        }
        button.configuration = config
        button.translatesAutoresizingMaskIntoConstraints = false
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = accessibilityLabel
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        let minWidth = button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minWidth.priority = .required - 1
        let minHeight = button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minHeight.priority = .required - 1
        NSLayoutConstraint.activate([minWidth, minHeight])
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    private func configureActionRow() {
        configureActionButton(
            insertButton,
            style: .filled(),
            title: String(localized: "Insert"),
            symbol: nil,
            identifier: "sshTerminal.dictation.insert",
            accessibilityLabel: String(localized: "Insert into terminal"),
            accessibilityHint: String(localized: "Pastes the dictated text into the terminal without running it")
        ) { [weak self] in self?.onInsert() }

        configureActionButton(
            sendButton,
            style: .tinted(),
            title: String(localized: "Send"),
            symbol: "return",
            identifier: "sshTerminal.dictation.send",
            accessibilityLabel: String(localized: "Send to terminal"),
            accessibilityHint: String(localized: "Pastes the dictated text and presses Return")
        ) { [weak self] in self?.onSend() }

        configureActionButton(
            copyButton,
            style: .tinted(),
            title: String(localized: "Copy"),
            symbol: "doc.on.doc",
            identifier: "sshTerminal.dictation.copy",
            accessibilityLabel: String(localized: "Copy dictation"),
            accessibilityHint: String(localized: "Copies the dictated text to the clipboard")
        ) { [weak self] in self?.onCopy() }

        actionRow.axis = .horizontal
        actionRow.alignment = .fill
        actionRow.distribution = .fillEqually
        actionRow.spacing = 8
        for button in [insertButton, sendButton, copyButton] {
            actionRow.addArrangedSubview(button)
        }
        actionRow.isHidden = true
    }

    private func configureDiscardedRow() {
        discardedLabel.translatesAutoresizingMaskIntoConstraints = false
        discardedLabel.font = .preferredFont(forTextStyle: .footnote)
        discardedLabel.adjustsFontForContentSizeCategory = true
        discardedLabel.numberOfLines = 2
        discardedLabel.text = String(localized: "Dictation discarded")
        discardedLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        discardedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var undoConfig = UIButton.Configuration.plain()
        undoConfig.title = String(localized: "Undo")
        undoConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 4)
        undoConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            let descriptor = UIFont.preferredFont(forTextStyle: .footnote).fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
            ])
            outgoing.font = UIFont(descriptor: descriptor, size: 0)
            return outgoing
        }
        discardedUndoButton.configuration = undoConfig
        discardedUndoButton.drawsComposerChrome()
        discardedUndoButton.translatesAutoresizingMaskIntoConstraints = false
        discardedUndoButton.titleLabel?.adjustsFontForContentSizeCategory = true
        discardedUndoButton.accessibilityIdentifier = "sshTerminal.dictation.discarded.undo"
        discardedUndoButton.accessibilityLabel = String(localized: "Undo discard dictation")
        discardedUndoButton.setContentHuggingPriority(.required, for: .horizontal)
        discardedUndoButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        discardedUndoButton.addAction(UIAction { [weak self] _ in self?.onUndoDiscard() }, for: .touchUpInside)
        let undoWidth = discardedUndoButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        undoWidth.priority = .required - 1
        let undoHeight = discardedUndoButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        undoHeight.priority = .required - 1
        NSLayoutConstraint.activate([undoWidth, undoHeight])

        discardedRow.axis = .horizontal
        discardedRow.alignment = .center
        discardedRow.spacing = 8
        discardedRow.accessibilityIdentifier = "sshTerminal.dictation.discarded"
        discardedRow.addArrangedSubview(discardedLabel)
        discardedRow.addArrangedSubview(discardedUndoButton)
        discardedRow.isHidden = true
    }

    private func configureActionButton(
        _ button: UIButton,
        style: UIButton.Configuration,
        title: String,
        symbol: String?,
        identifier: String,
        accessibilityLabel: String,
        accessibilityHint: String,
        action: @escaping () -> Void
    ) {
        button.drawsComposerChrome()
        var config = style
        config.cornerStyle = .capsule
        config.title = title
        config.image = symbol.flatMap { UIImage(systemName: $0) }
        config.imagePadding = symbol == nil ? 0 : 5
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline)
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        config.titleLineBreakMode = .byTruncatingTail
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            let descriptor = UIFont.preferredFont(forTextStyle: .subheadline).fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
            ])
            outgoing.font = UIFont(descriptor: descriptor, size: 0)
            return outgoing
        }
        button.configuration = config
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = accessibilityLabel
        button.accessibilityHint = accessibilityHint
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        button.setContentHuggingPriority(.required, for: .vertical)
        let minHeight = button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minHeight.priority = .required - 1
        minHeight.isActive = true
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    private func updateDynamicTypeLayout() {
        let isAccessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        actionRow.axis = isAccessibility ? .vertical : .horizontal
        actionRow.distribution = isAccessibility ? .fill : .fillEqually
    }

    /// Updates the available height budget when the terminal overlay resizes
    /// (rotation, keyboard, split screen, banners, minimap).
    func updateAvailableTerminalHeight(_ height: CGFloat) {
        guard height > 0, abs(height - availableTerminalHeight) > 0.5 else { return }
        availableTerminalHeight = height
        if let state = lastAppliedState, let colors = lastAppliedColors {
            apply(state: state, colors: colors, availableTerminalHeight: height)
        }
    }

    /// Resets transient rendering state when the bubble collapses.
    func reset() {
        lastAppliedState = nil
        lastAppliedFinalPassMarks = nil
        lastScrolledText = ""
        liveCaretView.isHidden = true
        textFadeHost.layer.mask = nil
        bubbleScrollView.setContentOffset(.zero, animated: false)
        bubbleScrollView.isScrollEnabled = false
        removalOverlay.clear()
    }

    func apply(
        state: SSHTerminalDictation.BubbleState,
        colors: ComposerThemeColors,
        availableTerminalHeight: CGFloat
    ) {
        let enteredReview = state.mode == .review && lastAppliedState?.mode != .review
        self.availableTerminalHeight = availableTerminalHeight
        lastAppliedState = state
        lastAppliedColors = colors

        if state.mode == .discarded {
            bubbleScrollView.setHiddenIfChanged(true)
            textRow.setHiddenIfChanged(true)
            noticeDivider.setHiddenIfChanged(true)
            finalPassNotice.setHiddenIfChanged(true)
            compactFinalPassRow.setHiddenIfChanged(true)
            actionRow.setHiddenIfChanged(true)
            discardedRow.setHiddenIfChanged(false)
            discardedLabel.textColor = colors.fg
            discardedUndoButton.configuration?.baseForegroundColor = colors.blue
            liveCaretView.isHidden = true
            textFadeHost.layer.mask = nil
            removalOverlay.clear()
            bubbleScrollView.setContentOffset(.zero, animated: false)
            bubbleScrollView.isScrollEnabled = false
            return
        }

        discardedRow.setHiddenIfChanged(true)
        bubbleScrollView.setHiddenIfChanged(false)
        textRow.setHiddenIfChanged(false)

        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let lineHeight = ceil(font.lineHeight)
        waveformSlotHeightConstraint?.constant = lineHeight + 4

        let isReview = state.mode == .review
        let isProcessing = state.mode == .processing
        waveformSlot.setHiddenIfChanged(isReview)
        dismissButton.setHiddenIfChanged(!isReview)
        waveformIcon.tintColor = isProcessing ? colors.comment : colors.blue
        dismissButton.configuration?.baseForegroundColor = colors.comment

        placeholderLabel.font = font
        placeholderLabel.textColor = colors.comment
        placeholderLabel.text = isProcessing
            ? String(localized: "Finishing\u{2026}")
            : String(localized: "Listening")
        placeholderLabel.isHidden = !state.text.isEmpty

        let finalPassMarks = ComposerShared.finalPassMarks(
            state.finalPass,
            colors: colors,
            traitCollection: traitCollection,
            usesCommandPrefixMode: false
        )
        lastAppliedFinalPassMarks = finalPassMarks

        textView.font = font
        textView.tintColor = colors.blue
        textView.applyStyledText(
            state.text,
            font: font,
            baseColor: colors.fg,
            volatileSuffixLength: state.draft.suffixLength,
            volatileColor: state.draft.foregroundColor(colors),
            volatileBackgroundColor: state.draft.backgroundColor(colors),
            finalPassMarks: finalPassMarks,
            scrollCaretToVisible: false
        )

        // VoiceOver: live text while speaking; the diff once after Stop (same
        // spokenText and shared Changes rotor as composer Show).
        if let finalPass = state.finalPass {
            textView.accessibilityLabel = finalPass.marks.spokenText
            textView.accessibilityCustomRotors = finalPass.marks.wordRanges.isEmpty ? nil : [
                UIAccessibilityCustomRotor(name: "Changes") { [weak self] predicate in
                    self?.textView.finalPassChangeRotorResult(
                        for: finalPass.marks,
                        from: predicate.currentItem.targetRange,
                        direction: predicate.searchDirection
                    )
                },
            ]
        } else {
            textView.accessibilityLabel = state.text.isEmpty ? placeholderLabel.text : state.text
            textView.accessibilityCustomRotors = nil
        }

        // Shared notice row ("Final pass changed N words  Show  Undo"), or
        // pinned compact Show / Undo above actionRow when the full notice can't fit.
        let useCompactNotice = shouldUsePinnedCompactNotice(for: state)
        let showsFullNotice = state.showsFinalPassNotice && !useCompactNotice
        noticeDivider.backgroundColor = colors.comment.withAlphaComponent(0.22)
        noticeDivider.setHiddenIfChanged(!showsFullNotice)
        finalPassNotice.setHiddenIfChanged(!showsFullNotice)
        if let finalPass = state.finalPass, showsFullNotice {
            finalPassNotice.apply(summary: finalPass.diff.noticeSummary, colors: colors)
        }
        compactFinalPassRow.setHiddenIfChanged(!useCompactNotice)
        if useCompactNotice {
            compactShowButton.configuration?.baseForegroundColor = colors.blue
            compactUndoButton.configuration?.baseForegroundColor = colors.blue
        }

        // Action row (Insert primary accent, Send and Copy neutral)
        actionRow.setHiddenIfChanged(!state.showsActions)
        if state.showsActions {
            insertButton.configuration?.baseBackgroundColor = colors.blue
            insertButton.configuration?.baseForegroundColor = ComposerColorContrast.foreground(
                for: colors.blue, fg: colors.fg, bg: colors.bg
            )
            sendButton.configuration?.baseBackgroundColor = colors.comment
            sendButton.configuration?.baseForegroundColor = colors.fg
            copyButton.configuration?.baseBackgroundColor = colors.comment
            copyButton.configuration?.baseForegroundColor = colors.fg
        }

        let textWidth = effectiveTextWidth(isReview: isReview)
        removalOverlay.textViewWidth = textWidth
        let removedItems = ComposerShared.finalPassRemovedOverlays(
            state.finalPass,
            usesCommandPrefixMode: false
        )
        let exclusionsChanged = removalOverlay.apply(
            take: state.finalPass?.take,
            phase: state.finalPass?.phase,
            items: removedItems,
            colors: colors
        )
        updateTextHeight(textWidth: textWidth, font: font, state: state)
        if exclusionsChanged {
            removalOverlay.repositionChips()
            updateTextHeight(textWidth: textWidth, font: font, state: state)
        }

        liveCaretView.backgroundColor = colors.blue
        liveCaretView.isHidden = state.mode != .listening
        updateLiveCaret(font: font, state: state)
        scrollToNewestIfNeeded(state: state)
        updateWholeBubbleScrolling()
        updateBottomFadeMask()
        if enteredReview, textView.isScrollEnabled || bubbleScrollView.isScrollEnabled {
            flashScrollIndicatorsForReview()
        }
    }

    private func flashScrollIndicatorsForReview() {
        scrollIndicatorFlashCount += 1
        if textView.isScrollEnabled { textView.flashScrollIndicators() }
        if bubbleScrollView.isScrollEnabled { bubbleScrollView.flashScrollIndicators() }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastAppliedState?.mode == .review else { return }
            if self.textView.isScrollEnabled { self.textView.flashScrollIndicators() }
            if self.bubbleScrollView.isScrollEnabled { self.bubbleScrollView.flashScrollIndicators() }
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === textView else { return }
        updateBottomFadeMask()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let state = lastAppliedState, !isHidden else { return }
        if state.mode == .discarded {
            updateWholeBubbleScrolling()
            return
        }
        let width = effectiveTextWidth(isReview: state.mode == .review)
        guard width > 20 else { return }
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        removalOverlay.textViewWidth = width
        let widthChanged = abs(width - lastMeasuredWidth) > 0.5
        if widthChanged {
            lastMeasuredWidth = width
            updateTextHeight(textWidth: width, font: font, state: state)
        }
        if removalOverlay.repositionChips() {
            updateTextHeight(textWidth: width, font: font, state: state)
        }
        updateLiveCaret(font: font, state: state)
        if state.mode == .listening || state.mode == .processing {
            scrollToBottom()
        }
        updateWholeBubbleScrolling()
        updateBottomFadeMask()
    }

    private func updateWholeBubbleScrolling() {
        guard !bubbleScrollView.isHidden else {
            bubbleScrollView.isScrollEnabled = false
            return
        }
        let cap = availableTerminalHeight > 0
            ? max(floor(availableTerminalHeight - Self.terminalVerticalMargin), 44)
            : .greatestFiniteMagnitude
        let width = max((bounds.width > 20 ? bounds.width : 340) - Self.horizontalPadding * 2, 80)
        let contentHeight = contentColumn.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        var outerChrome = Self.verticalPadding * 2
        if !compactFinalPassRow.isHidden {
            let compactHeight = compactFinalPassRow.bounds.height > 1
                ? compactFinalPassRow.bounds.height
                : compactFinalPassRow.systemLayoutSizeFitting(
                    CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                    withHorizontalFittingPriority: .required,
                    verticalFittingPriority: .fittingSizeLevel
                ).height
            outerChrome += Self.rowSpacing + compactHeight
        }
        if !actionRow.isHidden {
            let actionHeight = actionRow.bounds.height > 1
                ? actionRow.bounds.height
                : actionRow.systemLayoutSizeFitting(
                    CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                    withHorizontalFittingPriority: .required,
                    verticalFittingPriority: .fittingSizeLevel
                ).height
            outerChrome += Self.rowSpacing + actionHeight
        }
        let availableScrollHeight = cap - outerChrome
        let shouldScrollBubble = contentHeight > availableScrollHeight + 0.5
        if bubbleScrollView.isScrollEnabled != shouldScrollBubble {
            bubbleScrollView.isScrollEnabled = shouldScrollBubble
            if !shouldScrollBubble {
                bubbleScrollView.setContentOffset(.zero, animated: false)
            }
        }
    }

    private func updateBottomFadeMask() {
        guard lastAppliedState?.mode != .discarded else {
            textFadeHost.layer.mask = nil
            return
        }
        let hostBounds = textFadeHost.bounds
        let visibleHeight = textView.bounds.height > 0 ? textView.bounds.height : hostBounds.height
        guard textView.isScrollEnabled, visibleHeight > 12, hostBounds.width > 1 else {
            textFadeHost.layer.mask = nil
            return
        }
        textView.layoutManager.ensureLayout(for: textView.textContainer)
        let usedHeight = ceil(
            textView.layoutManager.usedRect(for: textView.textContainer).height
                + textView.textContainerInset.top
                + textView.textContainerInset.bottom
        )
        let contentHeight = max(textView.contentSize.height, usedHeight)
        let hasMoreBelow = (textView.contentOffset.y + visibleHeight) < (contentHeight - 2)
        guard hasMoreBelow else {
            textFadeHost.layer.mask = nil
            return
        }
        let fadeHeight = min(Self.bottomFadeHeight, max(12, visibleHeight * 0.42))
        let fadeFraction = min(0.45, fadeHeight / hostBounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bottomFadeMask.frame = hostBounds
        bottomFadeMask.locations = [
            0,
            NSNumber(value: Float(max(0, 1 - fadeFraction))),
            1,
        ]
        if textFadeHost.layer.mask !== bottomFadeMask {
            textFadeHost.layer.mask = bottomFadeMask
        }
        CATransaction.commit()
    }

    private func effectiveTextWidth(isReview: Bool) -> CGFloat {
        if textContainer.bounds.width > 20 {
            return textContainer.bounds.width
        }
        let outerWidth = bounds.width > 0 ? bounds.width : 340
        let accessoryWidth: CGFloat = isReview
            ? Self.dismissButtonSize + Self.rowSpacing
            : Self.iconSlotWidth + Self.rowSpacing
        return max(outerWidth - Self.horizontalPadding * 2 - accessoryWidth, 80)
    }

    private func shouldUsePinnedCompactNotice(for state: SSHTerminalDictation.BubbleState) -> Bool {
        guard state.showsFinalPassNotice, availableTerminalHeight > 0 else { return false }
        let cap = max(floor(availableTerminalHeight - Self.terminalVerticalMargin), 44)
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let oneLineHeight = ceil(font.lineHeight + textView.textContainerInset.top + textView.textContainerInset.bottom)
        let textFloor = max(oneLineHeight, Self.dismissButtonSize)
        let fullChrome = estimatedChromeHeight(for: state, compactNotice: false)
        let compactChrome = estimatedChromeHeight(for: state, compactNotice: true)
        let fullNoticeFits = cap >= fullChrome + textFloor + ceil(font.lineHeight)
        let compactFitsWithText = cap >= compactChrome + textFloor
        return !fullNoticeFits && compactFitsWithText
    }

    private func estimatedChromeHeight(
        for state: SSHTerminalDictation.BubbleState,
        compactNotice: Bool? = nil
    ) -> CGFloat {
        let isCompact = compactNotice ?? shouldUsePinnedCompactNotice(for: state)
        return Self.estimatedChromeHeight(
            showsNotice: state.showsFinalPassNotice,
            compactNotice: isCompact,
            showsActions: state.showsActions,
            traitCollection: traitCollection
        )
    }

    private func measuredLineFragmentBottoms(forWidth width: CGFloat) -> [CGFloat] {
        guard textView.textStorage.length > 0, width > 1 else { return [] }
        let layoutManager = textView.layoutManager
        let container = textView.textContainer
        let previousSize = container.size
        container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        var bottoms: [CGFloat] = []
        let glyphRange = layoutManager.glyphRange(for: container)
        if glyphRange.length > 0 {
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { rect, _, _, _, _ in
                bottoms.append(rect.maxY)
            }
        }
        container.size = previousSize
        return bottoms
    }

    private func updateTextHeight(
        textWidth: CGFloat,
        font: UIFont,
        state: SSHTerminalDictation.BubbleState
    ) {
        let topInset = textView.textContainerInset.top
        let verticalInsets = topInset + textView.textContainerInset.bottom
        let lineBottoms = state.text.isEmpty ? [] : measuredLineFragmentBottoms(forWidth: textWidth)
        let measured = state.text.isEmpty
            ? font.lineHeight + verticalInsets
            : textView.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let metrics = Self.textLayoutMetrics(
            measuredTextHeight: measured,
            lineHeight: font.lineHeight,
            verticalInsets: verticalInsets,
            availableTerminalHeight: availableTerminalHeight,
            chromeHeight: estimatedChromeHeight(for: state),
            lineFragmentBottoms: lineBottoms,
            topInset: topInset,
            minimumRowHeight: state.mode == .review ? Self.dismissButtonSize : 0
        )
        if let textHeightConstraint, abs(textHeightConstraint.constant - metrics.height) > 0.5 {
            textHeightConstraint.constant = metrics.height
            invalidateIntrinsicContentSize()
        }
        if textView.isScrollEnabled != metrics.isScrollEnabled {
            textView.isScrollEnabled = metrics.isScrollEnabled
        }
    }

    private func updateLiveCaret(font: UIFont, state: SSHTerminalDictation.BubbleState) {
        guard state.mode == .listening else { return }
        let inset = textView.textContainerInset
        let caretHeight = ceil(font.lineHeight)
        let length = textView.textStorage.length
        guard length > 0 else {
            liveCaretView.frame = CGRect(x: inset.left, y: inset.top, width: 2, height: caretHeight)
            return
        }
        let layoutManager = textView.layoutManager
        let container = textView.textContainer
        let previousSize = container.size
        let width = effectiveTextWidth(isReview: false)
        if width > 20 {
            container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: container)
        let lastGlyph = layoutManager.glyphIndexForCharacter(at: length - 1)
        let line = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
        let extra = layoutManager.extraLineFragmentRect
        let glyphBounds = extra.isEmpty
            ? layoutManager.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: container)
            : .zero
        container.size = previousSize
        if !extra.isEmpty {
            liveCaretView.frame = CGRect(
                x: extra.minX + container.lineFragmentPadding + inset.left,
                y: extra.minY + inset.top,
                width: 2,
                height: max(ceil(extra.height), caretHeight)
            )
        } else {
            liveCaretView.frame = CGRect(
                x: glyphBounds.maxX + inset.left + 1,
                y: line.minY + inset.top,
                width: 2,
                height: max(ceil(line.height), caretHeight)
            )
        }
    }

    private func scrollToNewestIfNeeded(state: SSHTerminalDictation.BubbleState) {
        guard state.mode == .listening || state.mode == .processing else {
            lastScrolledText = state.text
            return
        }
        guard state.text != lastScrolledText else { return }
        lastScrolledText = state.text
        scrollToBottom()
        // UITextView can finish updating contentSize on the next run-loop turn
        // right after `isScrollEnabled` flips true; pin once more if still live.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let mode = self.lastAppliedState?.mode,
                  mode == .listening || mode == .processing else { return }
            self.scrollToBottom()
        }
    }

    private func scrollToBottom() {
        guard textView.isScrollEnabled else { return }
        textView.layoutManager.ensureLayout(for: textView.textContainer)
        let usedHeight = ceil(
            textView.layoutManager.usedRect(for: textView.textContainer).height
                + textView.textContainerInset.top
                + textView.textContainerInset.bottom
        )
        let contentHeight = max(textView.contentSize.height, usedHeight)
        let visibleHeight = textView.bounds.height > 0
            ? textView.bounds.height
            : (textHeightConstraint?.constant ?? 0)
        guard visibleHeight > 0 else { return }
        let bottomOffset = max(
            -textView.contentInset.top,
            contentHeight - visibleHeight + textView.contentInset.bottom
        )
        if abs(textView.contentOffset.y - bottomOffset) > 0.5 {
            textView.setContentOffset(CGPoint(x: 0, y: bottomOffset), animated: false)
        }
        updateBottomFadeMask()
    }
}
