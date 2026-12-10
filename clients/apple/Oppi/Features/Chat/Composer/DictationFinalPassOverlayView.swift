import UIKit

/// Visual palette and animation values for a dictation final-pass diff phase.
/// Stronger colours apply when Increase Contrast is enabled.
struct DictationFinalPassStyling {
    let insertionTintColor: UIColor
    let insertionUnderlineColor: UIColor
    let isHighContrast: Bool
    let removedTextColor: UIColor
    let overlayAlpha: CGFloat

    @MainActor
    static func resolve(
        phase: DictationFinalPassPhase,
        colors: ComposerThemeColors,
        traitCollection: UITraitCollection
    ) -> Self {
        let highContrast = traitCollection.accessibilityContrast == .high
            || UIAccessibility.isDarkerSystemColorsEnabled

        switch phase {
        case .landing:
            return Self(
                insertionTintColor: colors.green.withAlphaComponent(highContrast ? 0.42 : 0.28),
                insertionUnderlineColor: colors.green,
                isHighContrast: highContrast,
                removedTextColor: colors.red,
                overlayAlpha: 1.0
            )
        case .settling:
            return Self(
                insertionTintColor: colors.green.withAlphaComponent(highContrast ? 0.18 : 0.10),
                insertionUnderlineColor: colors.green.withAlphaComponent(highContrast ? 0.65 : 0.40),
                isHighContrast: highContrast,
                removedTextColor: colors.red,
                overlayAlpha: highContrast ? 0.40 : 0.30
            )
        case .reduceMotionHighlight, .settled:
            return Self(
                insertionTintColor: .clear,
                insertionUnderlineColor: .clear,
                isHighContrast: highContrast,
                removedTextColor: .clear,
                overlayAlpha: 0
            )
        }
    }
}

/// Overlay that draws removed dictation words (red, struck through) inline in
/// place by reserving layout slots with `NSTextContainer.exclusionPaths` and
/// anchoring overlay labels to the text layout — never inserting removed words
/// into `UITextView.textStorage`.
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
    private var currentPhase: DictationFinalPassPhase?
    private var currentItems: [DictationFinalPassDiff.RemovedOverlayItem] = []
    private var lastMeasuredContainerWidth: CGFloat = 0
    private var lastMeasuredTextLength: Int = -1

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
    }

    func attach(to textView: UITextView) {
        self.textView = textView
    }

    /// Applies the current final-pass removed overlays. Returns `true` when
    /// `textView.textContainer.exclusionPaths` changed (so callers can re-measure
    /// auto-sizing composer height).
    @discardableResult
    func apply(
        take: VoiceCaptureTakeIdentity?,
        phase: DictationFinalPassPhase?,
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
        let shouldAnimateSettle = currentTake == take
            && currentPhase == .landing
            && phase == .settling
            && currentItems == items
            && !entries.isEmpty

        currentTake = take
        currentPhase = phase

        let itemsChanged = currentItems != items || entries.count != items.count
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
            } else {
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
        lastMeasuredContainerWidth = 0
        lastMeasuredTextLength = -1
        return hadExclusions
    }

    /// Repositions overlay chips to track layout or scroll changes. Returns `true`
    /// when `textView.textContainer.exclusionPaths` changed so callers can re-measure
    /// auto-sizing composer height.
    @discardableResult
    func repositionChips() -> Bool {
        layoutExclusionSlotsAndChips(forceRecompute: false)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = layoutExclusionSlotsAndChips(forceRecompute: false)
    }

    // MARK: - Inline Exclusion Slots & Positioning

    @discardableResult
    private func layoutExclusionSlotsAndChips(forceRecompute: Bool) -> Bool {
        guard let textView, !entries.isEmpty else { return false }
        let containerWidth = textView.bounds.width - textView.textContainerInset.left - textView.textContainerInset.right
        guard containerWidth > 20, bounds.width > 0 else { return false }

        let font = textView.font ?? UIFont.preferredFont(forTextStyle: .body)
        let textLength = textView.textStorage.length
        let needsRecompute = forceRecompute
            || abs(containerWidth - lastMeasuredContainerWidth) > 0.5
            || textLength != lastMeasuredTextLength
            || entries.contains { $0.slotInContainer == nil }

        var exclusionsChanged = false
        if needsRecompute {
            lastMeasuredContainerWidth = containerWidth
            lastMeasuredTextLength = textLength

            // Keep the removed words' full-width slot through settling (fade the label only)
            // so the composer text reflows once, at settle.
            let trailingGap: CGFloat = 6
            let lineHeight = ceil(font.lineHeight)

            // Clear exclusions first so each removed item measures its true anchor
            // incrementally in document order.
            textView.textContainer.exclusionPaths = []
            textView.layoutIfNeeded()

            var paths: [UIBezierPath] = []
            for index in entries.indices {
                let item = entries[index].item
                guard let anchorInTextView = Self.anchorRect(
                    forUTF16Offset: item.anchorOffset,
                    in: textView,
                    fallbackLineHeight: lineHeight
                ) else {
                    entries[index].slotInContainer = nil
                    continue
                }

                let inset = textView.textContainerInset
                let anchorX = max(0, anchorInTextView.minX - inset.left)
                let anchorY = max(0, anchorInTextView.minY - inset.top)
                let naturalSize = entries[index].label.sizeThatFits(
                    CGSize(width: containerWidth, height: lineHeight * 1.5)
                )
                let textWidth = min(ceil(naturalSize.width), containerWidth)
                let reservedWidth = min(textWidth + trailingGap, containerWidth)
                let slotHeight = max(ceil(anchorInTextView.height), lineHeight)

                // If the removed span wouldn't fit on the remainder of the line,
                // start it at the leading edge of the next line.
                let slotX: CGFloat
                let slotY: CGFloat
                if anchorX > 1, anchorX + reservedWidth > containerWidth {
                    slotX = 0
                    slotY = anchorY + slotHeight
                } else {
                    slotX = anchorX
                    slotY = anchorY
                }

                // Keep the exclusion band strictly inside this single line's middle vertical
                // band so it never pokes into the line above or below.
                let exclusionHeight = max(2, font.lineHeight * 0.55)
                let exclusionY = slotY + (slotHeight - exclusionHeight) * 0.5
                let exclusionRect = CGRect(
                    x: slotX,
                    y: exclusionY,
                    width: reservedWidth,
                    height: exclusionHeight
                )
                paths.append(UIBezierPath(rect: exclusionRect))
                entries[index].slotInContainer = CGRect(
                    x: slotX,
                    y: slotY,
                    width: textWidth,
                    height: slotHeight
                )

                // Apply immediately so any subsequent removed span sees the updated layout.
                textView.textContainer.exclusionPaths = paths
                textView.layoutIfNeeded()
            }
            exclusionsChanged = true
        }

        // Convert each container slot into overlay coordinates (automatically accounts for contentOffset).
        let inset = textView.textContainerInset
        let visibleBounds = textView.bounds.insetBy(dx: -8, dy: -font.lineHeight)

        for entry in entries {
            guard let slot = entry.slotInContainer else {
                entry.label.isHidden = true
                continue
            }
            let rectInTextView = CGRect(
                x: slot.minX + inset.left,
                y: slot.minY + inset.top,
                width: slot.width,
                height: slot.height
            )
            if !visibleBounds.intersects(rectInTextView) {
                entry.label.isHidden = true
                continue
            }
            entry.label.isHidden = false
            let frameInOverlay = textView.convert(rectInTextView, to: self)
            entry.label.frame = frameInOverlay
        }

        return exclusionsChanged
    }

    // MARK: - Chip Building & Animation

    private func rebuildChips(
        items: [DictationFinalPassDiff.RemovedOverlayItem],
        styling: DictationFinalPassStyling
    ) {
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
            addSubview(label)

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

    // MARK: - Layout Anchoring

    /// Resolves the anchor frame for a UTF-16 offset in `textView`, preferring
    /// TextKit 2's `NSTextLayoutManager` fragment geometry and falling back to
    /// `caretRect(for:)` when the text view uses TextKit 1.
    static func anchorRect(
        forUTF16Offset offset: Int,
        in textView: UITextView,
        fallbackLineHeight: CGFloat
    ) -> CGRect? {
        let clampedOffset = max(0, min(offset, textView.textStorage.length))

        if let textLayoutManager = textView.textLayoutManager,
           let contentManager = textLayoutManager.textContentManager,
           let location = contentManager.location(
               contentManager.documentRange.location,
               offsetBy: clampedOffset
           ) {
            let range = NSTextRange(location: location)
            textLayoutManager.ensureLayout(for: range)
            var found: CGRect?
            textLayoutManager.enumerateTextSegments(
                in: range,
                type: .standard,
                options: []
            ) { _, segmentFrame, _, _ in
                guard segmentFrame.origin.x.isFinite, segmentFrame.origin.y.isFinite else { return false }
                found = segmentFrame
                return false
            }
            if let fragment = found {
                let inset = textView.textContainerInset
                return CGRect(
                    x: fragment.origin.x + inset.left,
                    y: fragment.origin.y + inset.top,
                    width: max(fragment.width, 1),
                    height: max(fragment.height, fallbackLineHeight)
                )
            }
        }

        guard let position = textView.position(from: textView.beginningOfDocument, offset: clampedOffset) else {
            return nil
        }
        let caret = textView.caretRect(for: position)
        guard !caret.isNull, !caret.isInfinite, caret.origin.x.isFinite, caret.origin.y.isFinite else {
            return nil
        }
        return CGRect(
            x: caret.origin.x,
            y: caret.origin.y,
            width: max(caret.width, 1),
            height: max(caret.height, fallbackLineHeight)
        )
    }
}
