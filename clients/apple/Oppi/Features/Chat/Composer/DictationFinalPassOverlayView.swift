import DictationCore
import UIKit

/// Visual palette and animation values for a dictation final-pass diff phase.
/// Stronger colours apply when Increase Contrast is enabled.
struct DictationFinalPassStyling: Equatable {
    let insertionTintColor: UIColor
    let insertionUnderlineColor: UIColor
    let isHighContrast: Bool
    let removedTextColor: UIColor
    let overlayAlpha: CGFloat
    /// Case and punctuation: the changed characters take this colour and a dotted
    /// underline, with no fill, so they read quieter than a changed word.
    let quietTextColor: UIColor?
    let quietUnderlineColor: UIColor
    /// The "…" standing for an unchanged run Show folds away.
    let elisionColor: UIColor

    @MainActor
    static func resolve(
        phase: DictationCorrectionPhase,
        colors: ComposerThemeColors,
        traitCollection: UITraitCollection
    ) -> Self {
        let highContrast = traitCollection.accessibilityContrast == .high
            || UIAccessibility.isDarkerSystemColorsEnabled

        switch phase {
        // Motion off holds the landing's colours still (no overlay draws in `.still`).
        case .landing, .still:
            return Self(
                insertionTintColor: colors.green.withAlphaComponent(highContrast ? 0.42 : 0.28),
                insertionUnderlineColor: colors.green,
                isHighContrast: highContrast,
                removedTextColor: colors.red,
                overlayAlpha: 1.0,
                quietTextColor: colors.green,
                quietUnderlineColor: colors.green.withAlphaComponent(highContrast ? 0.9 : 0.6),
                elisionColor: colors.comment
            )
        case .settling:
            return Self(
                insertionTintColor: colors.green.withAlphaComponent(highContrast ? 0.18 : 0.10),
                insertionUnderlineColor: colors.green.withAlphaComponent(highContrast ? 0.65 : 0.40),
                isHighContrast: highContrast,
                removedTextColor: colors.red,
                overlayAlpha: highContrast ? 0.40 : 0.30,
                quietTextColor: nil,
                quietUnderlineColor: colors.green.withAlphaComponent(highContrast ? 0.45 : 0.25),
                elisionColor: colors.comment
            )
        case .settled:
            return Self(
                insertionTintColor: .clear,
                insertionUnderlineColor: .clear,
                isHighContrast: highContrast,
                removedTextColor: .clear,
                overlayAlpha: 0,
                quietTextColor: nil,
                quietUnderlineColor: .clear,
                elisionColor: colors.comment
            )
        }
    }
}

/// A final pass as a text view draws it: `DictationFinalPassDiff.Marks` ranges in that
/// view's own text, and their look. The composer and Show both draw through `add(to:)`.
struct DictationFinalPassTextMarks: Equatable {
    var wordRanges: [NSRange]
    var quietRanges: [NSRange] = []
    var elisionRanges: [NSRange] = []
    let styling: DictationFinalPassStyling

    /// These marks inside a text `length` UTF-16 units long, or nil when none are left.
    func clamped(toLength length: Int) -> Self? {
        let all = NSRange(location: 0, length: length)
        func clamp(_ ranges: [NSRange]) -> [NSRange] {
            ranges.compactMap { range in
                let clamped = NSIntersectionRange(range, all)
                return clamped.length > 0 ? clamped : nil
            }
        }
        var copy = self
        copy.wordRanges = clamp(wordRanges)
        copy.quietRanges = clamp(quietRanges)
        copy.elisionRanges = clamp(elisionRanges)
        let isEmpty = copy.wordRanges.isEmpty && copy.quietRanges.isEmpty && copy.elisionRanges.isEmpty
        return isEmpty ? nil : copy
    }

    /// Changed words: a green fill and underline. Case and punctuation: the changed
    /// characters in green with a dotted underline and no fill. Folds: the comment colour.
    func add(to text: NSMutableAttributedString) {
        let underline: NSUnderlineStyle = styling.isHighContrast ? .thick : .single
        for range in wordRanges {
            var attributes: [NSAttributedString.Key: Any] = [
                .underlineStyle: underline.rawValue,
                .underlineColor: styling.insertionUnderlineColor,
            ]
            if styling.insertionTintColor != .clear {
                attributes[.backgroundColor] = styling.insertionTintColor
            }
            text.addAttributes(attributes, range: range)
        }
        let dotted: NSUnderlineStyle = [underline, .patternDot]
        for range in quietRanges {
            var attributes: [NSAttributedString.Key: Any] = [
                .underlineStyle: dotted.rawValue,
                .underlineColor: styling.quietUnderlineColor,
            ]
            if let color = styling.quietTextColor {
                attributes[.foregroundColor] = color
            }
            text.addAttributes(attributes, range: range)
        }
        for range in elisionRanges {
            text.addAttribute(.foregroundColor, value: styling.elisionColor, range: range)
        }
    }
}

/// Draws removed dictation words (red, struck through) inline in place by
/// reserving layout slots with `NSTextContainer.exclusionPaths` and placing labels
/// in those slots — never inserting removed words into `UITextView.textStorage`.
/// The labels are subviews of the text view in its content coordinates, so they
/// scroll with the text whatever moves its offset.
///
/// Selection, undo, draft saving, and send only ever see the clean final text.
@MainActor
final class DictationFinalPassRemovalOverlayView: UIView {
    private struct ChipEntry {
        let item: DictationFinalPassDiff.RemovedOverlayItem
        let label: UILabel
        /// Reserved slot in `textView.textContainer` coordinates (nil until measured).
        var slotInContainer: CGRect?
    }

    private weak var textView: UITextView?
    private var entries: [ChipEntry] = []
    private var currentTake: VoiceCaptureTakeIdentity?
    private var currentPhase: DictationCorrectionPhase?
    private var currentItems: [DictationFinalPassDiff.RemovedOverlayItem] = []
    private var lastMeasuredContainerWidth: CGFloat = 0
    private var lastMeasuredText: String?
    /// The width measured before the last one: a re-measure back at it is a reversal.
    private var previousMeasuredContainerWidth: CGFloat = 0
    private var widthReversals = 0
    /// A take whose slots kept re-measuring: its struck words stay off, the text plain.
    private var droppedTake: VoiceCaptureTakeIdentity?
    private var hasLoggedLayoutLoop = false

    /// Width reversals (A → B → A) a take may make before its struck words are dropped.
    static let maximumWidthReversals = 3

    /// Visible chip count for layout & unit tests.
    var visibleChipCount: Int {
        entries.filter { !$0.label.isHidden }.count
    }

    /// Rendered chip strings for unit tests.
    var chipTexts: [String] {
        entries.map(\.item.text)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        textView?.textContainer.exclusionPaths = []
        for entry in entries { entry.label.removeFromSuperview() }
    }

    func attach(to textView: UITextView) {
        self.textView = textView
    }

    /// Applies the current final-pass removed overlays. Returns `true` when
    /// `textView.textContainer.exclusionPaths` changed (so callers can re-measure
    /// auto-sizing composer height). Show holds `.landing`: its chips keep the landing
    /// look and never fade.
    @discardableResult
    func apply(
        take: VoiceCaptureTakeIdentity?,
        phase: DictationCorrectionPhase?,
        items: [DictationFinalPassDiff.RemovedOverlayItem],
        colors: ComposerThemeColors
    ) -> Bool {
        guard let take, let phase,
              phase == .landing || phase == .settling,
              !items.isEmpty else {
            return clear()
        }

        let styling = DictationFinalPassStyling.resolve(
            phase: phase,
            colors: colors,
            traitCollection: traitCollection
        )
        let sameTake = currentTake == take && currentItems == items && !entries.isEmpty
        let shouldAnimateSettle = sameTake && currentPhase == .landing && phase == .settling
        // Another pass in the same phase (a layout, a notice, a scroll) leaves the
        // chips' alpha alone, so it cannot cut the settle fade short.
        let samePhase = sameTake && currentPhase == phase
        // A new take measures afresh, even a take its layout loop dropped before.
        let newTake = currentTake != take

        currentTake = take
        currentPhase = phase

        let itemsChanged = newTake || currentItems != items || entries.count != items.count
        if itemsChanged {
            currentItems = items
            rebuildChips(items: items, styling: styling)
            let layoutChanged = layoutExclusionSlotsAndChips(forceRecompute: true)
            applyStaticPhaseAppearance(styling: styling)
            return layoutChanged
        } else {
            updateChipAppearance(styling: styling)
            let layoutChanged = layoutExclusionSlotsAndChips(forceRecompute: false)
            if shouldAnimateSettle {
                animateToSettling(styling: styling)
            } else if !samePhase {
                applyStaticPhaseAppearance(styling: styling)
            }
            return layoutChanged
        }
    }

    @discardableResult
    func clear() -> Bool {
        let hadExclusions = textView?.textContainer.exclusionPaths.isEmpty == false
        if hadExclusions {
            textView?.textContainer.exclusionPaths = []
        }
        guard !entries.isEmpty || currentTake != nil || hadExclusions else { return false }
        for entry in entries {
            entry.label.layer.removeAllAnimations()
            entry.label.removeFromSuperview()
        }
        entries = []
        currentTake = nil
        currentPhase = nil
        currentItems = []
        resetMeasurement()
        droppedTake = nil
        hasLoggedLayoutLoop = false
        return hadExclusions
    }

    /// Re-measures the slots after a layout change (the width or the text). Returns `true`
    /// only when `textView.textContainer.exclusionPaths` changed, so the caller measures the
    /// composer's height again once, and a layout pass that changes nothing ends there.
    @discardableResult
    func repositionChips() -> Bool {
        layoutExclusionSlotsAndChips(forceRecompute: false)
    }

    /// The text view's width as the host's text layout settles it. A host's layout pass
    /// runs before UIKit hands a nested text view its new frame, so its bounds can still
    /// be the last pass's; the slots measure at this width when the host sets it.
    var textViewWidth: CGFloat?

    /// The struck words' slots are in the text: a host keeps its text width steady while
    /// they show (the inline bar's expand gutter), since they were measured at that width.
    var reservesSlots: Bool {
        textView?.textContainer.exclusionPaths.isEmpty == false
    }

    private func resetMeasurement() {
        lastMeasuredContainerWidth = 0
        previousMeasuredContainerWidth = 0
        lastMeasuredText = nil
        widthReversals = 0
    }

    // MARK: - Inline Exclusion Slots & Positioning

    @discardableResult
    private func layoutExclusionSlotsAndChips(forceRecompute: Bool) -> Bool {
        guard let textView, !entries.isEmpty, droppedTake != currentTake else { return false }
        let inset = textView.textContainerInset
        let containerWidth = (textViewWidth ?? textView.bounds.width) - inset.left - inset.right
        guard containerWidth > 20 else { return false }
        let text = textView.textStorage.string
        let widthChanged = abs(containerWidth - lastMeasuredContainerWidth) > 0.5
        // Only a new take, text or width re-measures: a layout pass that brings none
        // of them changes nothing here, so it cannot feed another pass.
        guard forceRecompute || widthChanged || text != lastMeasuredText else { return false }

        // A width that keeps coming back (A → B → A) is a layout loop the slots feed:
        // drop them and show the final text plain rather than spin.
        if widthChanged, abs(containerWidth - previousMeasuredContainerWidth) <= 0.5 {
            widthReversals += 1
            if widthReversals >= Self.maximumWidthReversals {
                return dropSlotsForLayoutLoop(textView, width: containerWidth)
            }
        }
        previousMeasuredContainerWidth = lastMeasuredContainerWidth
        lastMeasuredContainerWidth = containerWidth
        lastMeasuredText = text

        let measured = measureSlots(in: textView, containerWidth: containerWidth)
        for (index, slot) in measured.slots.enumerated() {
            entries[index].slotInContainer = slot
            entries[index].label.isHidden = slot == nil
            // Container slot → the text view's content coordinates; the text view clips.
            if let slot { entries[index].label.frame = slot.offsetBy(dx: inset.left, dy: inset.top) }
        }
        guard measured.paths != textView.textContainer.exclusionPaths.map(\.bounds) else { return false }
        textView.textContainer.exclusionPaths = measured.paths.map { UIBezierPath(rect: $0) }
        return true
    }

    private func dropSlotsForLayoutLoop(_ textView: UITextView, width: CGFloat) -> Bool {
        droppedTake = currentTake
        for entry in entries { entry.label.isHidden = true }
        if !hasLoggedLayoutLoop {
            hasLoggedLayoutLoop = true
            ClientLog.error("DictationFinalPass", "Removed-word slots kept re-measuring; showing the final text plain", metadata: [
                "removedWords": String(entries.count),
                "width": String(Int(width)),
            ])
        }
        guard !textView.textContainer.exclusionPaths.isEmpty else { return false }
        textView.textContainer.exclusionPaths = []
        return true
    }

    /// Measures every slot in one private TextKit 1 layout of the text. Each slot moves
    /// the text after it, so each is measured with the ones before it in place; none of
    /// that lays out the text view, which takes the finished paths once.
    private func measureSlots(
        in textView: UITextView,
        containerWidth: CGFloat
    ) -> (paths: [CGRect], slots: [CGRect?]) {
        let font = textView.font ?? UIFont.preferredFont(forTextStyle: .body)
        // Keep the removed words' full-width slot through settling (fade the label only)
        // so the composer text reflows once, at settle.
        let lineHeight = ceil(font.lineHeight)
        // TextKit insets every line fragment by this on both sides, including the
        // fragment that resumes right of a slot.
        let padding = textView.textContainer.lineFragmentPadding
        // The removed word sits after the space the final text already has and takes
        // exactly one more before the next word, as if it were still in the text.
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
        let text = textView.textStorage.string

        let storage = NSTextStorage(attributedString: textView.textStorage)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = padding
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)

        var paths: [CGRect] = []
        var slots: [CGRect?] = []
        for entry in entries {
            let item = entry.item
            guard let anchor = Self.insertionPoint(at: item.anchorOffset, in: manager, container: container) else {
                slots.append(nil)
                continue
            }
            let anchorX = max(0, anchor.x)
            let anchorY = max(0, anchor.line.minY)
            let naturalSize = entry.label.sizeThatFits(
                CGSize(width: containerWidth, height: lineHeight * 1.5)
            )
            let textWidth = min(ceil(naturalSize.width), containerWidth - 2 * padding)
            let slotHeight = max(ceil(anchor.line.height), lineHeight)
            let lineEnd = containerWidth - padding

            // The removed word sits one space after the text before it: the final text's
            // own space when it has one, else (a word dropped at the end, CJK) one more.
            let leadingSpace = anchorX <= padding + 1 || Self.isPrecededBySpace(item.anchorOffset, in: text)
                ? 0
                : spaceWidth

            // If the removed span wouldn't fit on the remainder of the line,
            // start it where the next line's text starts.
            let slotX: CGFloat
            let slotY: CGFloat
            // The middle band of a line: an exclusion there never pokes into its neighbours.
            let exclusionHeight = max(2, font.lineHeight * 0.55)
            if anchorX > padding + 1, anchorX + leadingSpace + textWidth + spaceWidth > lineEnd {
                slotX = padding
                slotY = anchorY + slotHeight
                // The replacement goes with it: a replacement narrower than the removed word
                // could still fit here, and would then read before the word it replaced.
                let restX = anchorX + leadingSpace - spaceWidth + padding + 1
                if restX < containerWidth {
                    paths.append(CGRect(
                        x: restX,
                        y: anchorY + (slotHeight - exclusionHeight) * 0.5,
                        width: containerWidth - restX,
                        height: exclusionHeight
                    ))
                }
            } else {
                slotX = anchorX
                slotY = anchorY
            }
            let atLineStart = slotX <= padding + 1
            let labelX = atLineStart ? slotX : slotX + leadingSpace
            // Each fragment beside the slot keeps a padding inset: the slot starts a
            // padding past where the text before it ends (so that text still fits its
            // fragment) and ends a padding before the next word's start.
            let nextWordX = labelX + textWidth + spaceWidth
            let exclusionX = atLineStart ? 0 : labelX - spaceWidth + padding + 1

            let exclusionY = slotY + (slotHeight - exclusionHeight) * 0.5
            // TextKit breaks a word mid-way when it is the first thing in a line
            // fragment too narrow for it: a sliver right of the slot would split the
            // next word. Reserve the rest of the line instead, so it wraps whole.
            let sliver = lineEnd - nextWordX
            let nextWordWidth = Self.wordWidth(at: item.anchorOffset, in: text, font: font)
            let exclusionEnd = sliver > 0 && sliver < max(nextWordWidth, Self.minimumLineRemainder)
                ? containerWidth
                : nextWordX - padding
            paths.append(CGRect(
                x: exclusionX,
                y: exclusionY,
                width: max(1, exclusionEnd - exclusionX),
                height: exclusionHeight
            ))
            slots.append(CGRect(x: labelX, y: slotY, width: textWidth, height: slotHeight))
            // The next removed word measures with this one's slot in place.
            container.exclusionPaths = paths.map { UIBezierPath(rect: $0) }
        }
        return (paths, slots)
    }

    /// The insertion point at a UTF-16 offset and its line fragment, in container
    /// coordinates, in a private TextKit 1 layout.
    private static func insertionPoint(
        at offset: Int,
        in manager: NSLayoutManager,
        container: NSTextContainer
    ) -> (x: CGFloat, line: CGRect)? {
        guard let length = manager.textStorage?.length, length > 0, offset >= 0, offset <= length else { return nil }
        if offset < length {
            let glyph = manager.glyphIndexForCharacter(at: offset)
            let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return (line.minX + manager.location(forGlyphAt: glyph).x, line)
        }
        // After the last character: where its glyph ends, or a new line after a newline.
        let lastGlyph = manager.glyphIndexForCharacter(at: length - 1)
        let line = manager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
        let extra = manager.extraLineFragmentRect
        if !extra.isEmpty { return (extra.minX + container.lineFragmentPadding, extra) }
        let glyphBounds = manager.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: container)
        return (glyphBounds.maxX, line)
    }

    // MARK: - Chip Building & Animation

    private func rebuildChips(
        items: [DictationFinalPassDiff.RemovedOverlayItem],
        styling: DictationFinalPassStyling
    ) {
        resetMeasurement()
        for entry in entries {
            entry.label.layer.removeAllAnimations()
            entry.label.removeFromSuperview()
        }
        entries = items.map { item in
            let label = UILabel()
            label.isUserInteractionEnabled = false
            label.numberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.adjustsFontForContentSizeCategory = true
            // Hidden until measured into a slot.
            label.isHidden = true
            textView?.addSubview(label)

            let entry = ChipEntry(item: item, label: label, slotInContainer: nil)
            styleChip(entry, styling: styling)
            return entry
        }
    }

    private func updateChipAppearance(styling: DictationFinalPassStyling) {
        for entry in entries {
            styleChip(entry, styling: styling)
        }
    }

    private func styleChip(_ entry: ChipEntry, styling: DictationFinalPassStyling) {
        let font = textView?.font ?? UIFont.preferredFont(forTextStyle: .body)
        let strikeStyle: NSUnderlineStyle = styling.isHighContrast ? .thick : .single
        entry.label.attributedText = NSAttributedString(
            string: entry.item.text,
            attributes: [
                .font: font,
                .foregroundColor: styling.removedTextColor,
                .strikethroughStyle: strikeStyle.rawValue,
                .strikethroughColor: styling.removedTextColor,
            ]
        )
    }

    private func applyStaticPhaseAppearance(styling: DictationFinalPassStyling) {
        for entry in entries {
            entry.label.layer.removeAllAnimations()
            entry.label.alpha = styling.overlayAlpha
        }
    }

    private func animateToSettling(styling: DictationFinalPassStyling) {
        UIView.animate(
            withDuration: 0.45,
            delay: 0,
            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            for entry in self.entries {
                entry.label.alpha = styling.overlayAlpha
            }
        }
    }

    /// Whether whitespace comes right before `offset` in `text`.
    static func isPrecededBySpace(_ offset: Int, in text: String) -> Bool {
        let string = text as NSString
        guard offset > 0, offset <= string.length else { return false }
        let previous = string.substring(with: NSRange(location: offset - 1, length: 1))
        return previous.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
    }

    /// Narrowest line remainder left beside a removed-word slot; anything narrower goes to the slot.
    static let minimumLineRemainder: CGFloat = 44

    /// Width of the word starting at (or first after) `offset` in `text`, in `font`.
    static func wordWidth(at offset: Int, in text: String, font: UIFont) -> CGFloat {
        let string = text as NSString
        let separators = CharacterSet.whitespacesAndNewlines
        let from = min(max(0, offset), string.length)
        let start = string.rangeOfCharacter(
            from: separators.inverted,
            range: NSRange(location: from, length: string.length - from)
        ).location
        guard start != NSNotFound else { return 0 }
        let end = string.rangeOfCharacter(
            from: separators,
            range: NSRange(location: start, length: string.length - start)
        ).location
        let word = string.substring(with: NSRange(location: start, length: (end == NSNotFound ? string.length : end) - start))
        return ceil((word as NSString).size(withAttributes: [.font: font]).width)
    }
}

/// Shared post-settle final-pass notice row ("Final pass changed N words  Show  Undo")
/// used by both the chat composer and the terminal dictation bubble.
///
/// Adapts from a single horizontal row to a vertical stack (wrapping summary above
/// Show/Undo) at accessibility Dynamic Type sizes; both buttons keep 44 × 44 pt minimum
/// hit areas.
@MainActor
final class DictationFinalPassNoticeRowView: UIView {
    var onShow: ((UIView) -> Void)?
    var onUndo: (() -> Void)?

    let summaryLabel = UILabel()
    let showButton = UIButton(type: .system)
    let undoButton = UIButton(type: .system)

    private let stack = UIStackView()
    private let buttonsRow = UIStackView()
    private let trailingSpacer = UIView()
    private let adaptsForAccessibilityWidth: Bool

    init(
        identifierPrefix: String,
        adaptsForAccessibilityWidth: Bool = true
    ) {
        self.adaptsForAccessibilityWidth = adaptsForAccessibilityWidth
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.numberOfLines = 1
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        summaryLabel.setContentHuggingPriority(.required, for: .horizontal)

        configureButton(
            showButton,
            title: String(localized: "Show"),
            identifier: "\(identifierPrefix).show",
            accessibilityLabel: String(localized: "Show final pass changes")
        ) { [weak self] in
            guard let self else { return }
            self.onShow?(self.showButton)
        }
        configureButton(
            undoButton,
            title: String(localized: "Undo"),
            identifier: "\(identifierPrefix).undo",
            accessibilityLabel: String(localized: "Undo final pass changes")
        ) { [weak self] in
            self?.onUndo?()
        }

        buttonsRow.axis = .horizontal
        buttonsRow.alignment = .center
        buttonsRow.spacing = 6
        buttonsRow.addArrangedSubview(showButton)
        buttonsRow.addArrangedSubview(undoButton)
        buttonsRow.setContentHuggingPriority(.required, for: .horizontal)
        buttonsRow.setContentCompressionResistancePriority(.required, for: .horizontal)

        trailingSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        trailingSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(summaryLabel)
        stack.addArrangedSubview(buttonsRow)
        stack.addArrangedSubview(trailingSpacer)
        addSubview(stack)

        let showWidth = showButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        let showHeight = showButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        let undoWidth = undoButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        let undoHeight = undoButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        for constraint in [showWidth, showHeight, undoWidth, undoHeight] {
            constraint.priority = .required - 1
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            showWidth,
            showHeight,
            undoWidth,
            undoHeight,
        ])

        updateDynamicTypeLayout()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.updateDynamicTypeLayout()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(summary: String, colors: ComposerThemeColors) {
        summaryLabel.text = summary
        summaryLabel.textColor = colors.comment
        showButton.configuration?.baseForegroundColor = colors.blue
        undoButton.configuration?.baseForegroundColor = colors.blue
    }

    private func updateDynamicTypeLayout() {
        let stackVertically = adaptsForAccessibilityWidth
            && traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        stack.axis = stackVertically ? .vertical : .horizontal
        stack.alignment = stackVertically ? .leading : .center
        stack.spacing = stackVertically ? 2 : 6
        summaryLabel.numberOfLines = stackVertically ? 0 : 1
        trailingSpacer.isHidden = stackVertically
    }

    private func configureButton(
        _ button: UIButton,
        title: String,
        identifier: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) {
        button.drawsComposerChrome()
        var config = UIButton.Configuration.plain()
        config.title = title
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
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = accessibilityLabel
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }
}
