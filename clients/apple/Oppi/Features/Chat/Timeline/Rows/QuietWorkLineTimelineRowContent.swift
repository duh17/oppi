import UIKit

struct QuietWorkLineTimelineRowConfiguration: UIContentConfiguration {
    let workLine: QuietTimelineWorkLine
    let onTap: () -> Void
    let isHighlighted: Bool
    let isSelected: Bool

    init(
        workLine: QuietTimelineWorkLine,
        onTap: @escaping () -> Void = {},
        isHighlighted: Bool = false,
        isSelected: Bool = false
    ) {
        self.workLine = workLine
        self.onTap = onTap
        self.isHighlighted = isHighlighted
        self.isSelected = isSelected
    }

    func makeContentView() -> any UIView & UIContentView {
        QuietWorkLineTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        guard let cellState = state as? UICellConfigurationState else { return self }
        return Self(
            workLine: workLine,
            onTap: onTap,
            isHighlighted: cellState.isHighlighted,
            isSelected: cellState.isSelected
        )
    }
}

/// The Chat work pill: a leading capsule that hugs
/// "Worked 9s \u{00B7} 2 steps \u{203A}", whose chevron turns down while expanded.
/// The whole row is the control; expanded vs collapsed is fill, not a chevron
/// turn alone.
///
/// While the turn runs, its live pill is drawn by the working row instead
/// (`ChatTimelineApplyPlan.workingRowLine`), whose spinner is the one moving
/// part. This row draws live work only when an extension hid the working
/// indicator, and then nothing in it moves but the ticking time.
final class QuietWorkLineTimelineRowContentView: UIView, UIContentView {
    private let chipView = TimelineChromeSurfaceView()
    private let button = UIButton(type: .system)
    /// The pill's terminal or thinking glyph, before its text.
    private let glyphView = UIImageView()
    private let summaryLabel = UILabel()
    private let durationLabel = UILabel()
    private let chevronView = UIImageView()
    private var pillConstraints: [NSLayoutConstraint] = []
    private var stackedConstraints: [NSLayoutConstraint] = []
    private var stackedBottomWithDetail: NSLayoutConstraint?
    private var stackedBottomWithoutDetail: NSLayoutConstraint?
    /// Centres the glyph on the summary's first line; the constant follows the font.
    private var glyphCenterOnFirstLine: NSLayoutConstraint?
    /// Whether the stacked set is in force; `applyChromeLayout` swaps sets only when this changes.
    private var appliedStacked: Bool?
    private var currentConfiguration: QuietWorkLineTimelineRowConfiguration
    nonisolated(unsafe) private var durationTimer: Timer?
    private var durationStartedAt: Date?
    private var lastSummaryIdentity: SummaryIdentity?

    init(configuration: QuietWorkLineTimelineRowConfiguration) {
        currentConfiguration = configuration
        super.init(frame: .zero)
        setupViews()
        apply(configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        durationTimer?.invalidate()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDurationTimer()
    }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let configuration = newValue as? QuietWorkLineTimelineRowConfiguration else { return }
            apply(configuration: configuration)
        }
    }

    private func setupViews() {
        backgroundColor = .clear
        chipView.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.translatesAutoresizingMaskIntoConstraints = false

        chipView.isUserInteractionEnabled = false
        summaryLabel.isUserInteractionEnabled = false
        summaryLabel.numberOfLines = 1
        summaryLabel.textAlignment = .left
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.font = Self.font(compatibleWith: nil)
        summaryLabel.lineBreakMode = .byTruncatingTail
        durationLabel.isUserInteractionEnabled = false
        durationLabel.numberOfLines = 1
        durationLabel.textAlignment = .left
        durationLabel.adjustsFontForContentSizeCategory = true
        durationLabel.font = summaryLabel.font
        durationLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)

        button.addAction(UIAction { [weak self] _ in
            self?.currentConfiguration.onTap()
        }, for: .primaryActionTriggered)

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.isUserInteractionEnabled = false
        chevronView.contentMode = .center
        chevronView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        glyphView.translatesAutoresizingMaskIntoConstraints = false
        glyphView.isUserInteractionEnabled = false
        glyphView.contentMode = .center
        glyphView.setContentHuggingPriority(.required, for: .horizontal)
        glyphView.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(chipView)
        addSubview(button)
        addSubview(glyphView)
        addSubview(summaryLabel)
        addSubview(durationLabel)
        addSubview(chevronView)
        // The button spans the chip horizontally and the full row vertically,
        // so the inset conversation pill keeps a 44 pt touch target.
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: chipView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: chipView.trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            chevronView.centerYAnchor.constraint(equalTo: chipView.centerYAnchor),
        ])
        // The chip grows around its text, so a larger text size makes a taller
        // chip instead of text spilling out of a 44 pt one.
        let textInset = Self.textVerticalInset
        let contained = [
            summaryLabel.topAnchor.constraint(greaterThanOrEqualTo: chipView.topAnchor, constant: textInset),
            summaryLabel.bottomAnchor.constraint(lessThanOrEqualTo: chipView.bottomAnchor, constant: -textInset),
            durationLabel.topAnchor.constraint(greaterThanOrEqualTo: chipView.topAnchor, constant: textInset),
            durationLabel.bottomAnchor.constraint(lessThanOrEqualTo: chipView.bottomAnchor, constant: -textInset),
        ]
        let centered = [
            summaryLabel.centerYAnchor.constraint(equalTo: chipView.centerYAnchor),
            durationLabel.centerYAnchor.constraint(equalTo: chipView.centerYAnchor),
        ]
        // The pill's glyph sits where its text used to start, and the text follows it.
        let glyphCenter = glyphView.centerYAnchor.constraint(equalTo: summaryLabel.firstBaselineAnchor)
        glyphCenterOnFirstLine = glyphCenter
        func glyphLeads(inset: CGFloat) -> [NSLayoutConstraint] {
            [
                glyphView.leadingAnchor.constraint(equalTo: chipView.leadingAnchor, constant: inset),
                summaryLabel.leadingAnchor.constraint(equalTo: glyphView.trailingAnchor, constant: Self.glyphTextGap),
                glyphCenter,
            ]
        }
        let pill = ChatTimelineChromeStyle.workPill
        let pillEdges = [
            chipView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pill.margins.leading),
            chipView.topAnchor.constraint(equalTo: topAnchor, constant: pill.margins.top),
            chipView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pill.margins.bottom),
        ]
        pillConstraints = pillEdges + contained + centered + glyphLeads(inset: pill.padding.leading) + [
            chipView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -pill.margins.trailing),
            durationLabel.leadingAnchor.constraint(equalTo: summaryLabel.trailingAnchor, constant: 5),
            chevronView.leadingAnchor.constraint(equalTo: durationLabel.trailingAnchor, constant: 6),
            chevronView.trailingAnchor.constraint(equalTo: chipView.trailingAnchor, constant: -pill.padding.trailing),
        ]
        // Accessibility sizes: the summary wraps, the detail sits under it, and
        // the chip spans the row, since neither line fits beside the other.
        let stackedPadding = Self.stackedHorizontalPadding
        let stackedText = [
            summaryLabel.topAnchor.constraint(equalTo: chipView.topAnchor, constant: Self.stackedVerticalPadding),
            durationLabel.leadingAnchor.constraint(equalTo: summaryLabel.leadingAnchor),
            durationLabel.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 2),
        ]
        // The chip ends under the detail line when there is one, else under the summary:
        // a hidden detail label leaves no gap. `syncStackedBottom` picks.
        stackedBottomWithDetail = durationLabel.bottomAnchor.constraint(equalTo: chipView.bottomAnchor, constant: -Self.stackedVerticalPadding)
        stackedBottomWithoutDetail = summaryLabel.bottomAnchor.constraint(equalTo: chipView.bottomAnchor, constant: -Self.stackedVerticalPadding)
        stackedConstraints = pillEdges + stackedText + glyphLeads(inset: stackedPadding) + [
            chipView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pill.margins.trailing),
            chevronView.trailingAnchor.constraint(equalTo: chipView.trailingAnchor, constant: -stackedPadding),
            summaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -6),
            durationLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -6),
        ]
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.apply(configuration: self.currentConfiguration)
        }
    }

    /// The subheadline at the standard text size (15 pt).
    private static let textBaseSize = UIFont.preferredFont(
        forTextStyle: .subheadline,
        compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
    ).pointSize

    private static let stackedCornerRadius: CGFloat = 18
    private static let glyphTextGap: CGFloat = 6
    private static let textVerticalInset: CGFloat = 6
    private static let stackedHorizontalPadding: CGFloat = 18
    private static let stackedVerticalPadding: CGFloat = 10

    private var isStacked: Bool {
        traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    }

    /// The row's text font: the subheadline's standard-size base, scaled once.
    /// `preferredFont(...).pointSize` is already scaled at an accessibility size,
    /// so the base comes from the standard size instead. Monospaced digits keep
    /// the live time from shifting the chevron each tick.
    private static func font(compatibleWith traits: UITraitCollection?) -> UIFont {
        UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: textBaseSize, weight: .regular),
            compatibleWith: traits
        )
    }

    private func applyChromeLayout() {
        // A highlight or stream update reapplies the same layout: touching constraints
        // there would force the timeline cell to size itself again.
        if appliedStacked != isStacked {
            NSLayoutConstraint.deactivate(isStacked ? pillConstraints : stackedConstraints)
            NSLayoutConstraint.activate(isStacked ? stackedConstraints : pillConstraints)
            appliedStacked = isStacked
        }
        syncStackedBottom()
        // The pill's text is short and must stay whole; at accessibility sizes it wraps.
        summaryLabel.numberOfLines = isStacked ? 0 : 1
        durationLabel.numberOfLines = isStacked ? 0 : 1
        let font = Self.font(compatibleWith: traitCollection)
        if summaryLabel.font != font {
            summaryLabel.font = font
            lastSummaryIdentity = nil
            glyphView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
                font: .systemFont(ofSize: (font.pointSize * 0.8).rounded(), weight: .semibold)
            )
            glyphCenterOnFirstLine?.constant = -font.capHeight / 2
        }
    }

    /// Stacked, the chip's bottom edge follows the detail line while it shows.
    private func syncStackedBottom() {
        let stacked = appliedStacked == true
        let showsDetail = !durationLabel.isHidden
        stackedBottomWithDetail?.isActive = stacked && showsDetail
        stackedBottomWithoutDetail?.isActive = stacked && !showsDetail
    }

    private func apply(configuration: QuietWorkLineTimelineRowConfiguration) {
        currentConfiguration = configuration
        applyChromeLayout()
        let colors = ChatTimelineChromeStyle.workPillColors(
            for: configuration.workLine,
            isHighlighted: configuration.isHighlighted,
            palette: ThemeRuntimeState.currentPalette()
        )
        // A capsule is for one line; a wrapped, two-line pill is a rounded rectangle.
        chipView.shape = isStacked
            ? .roundedRect(radius: Self.stackedCornerRadius, curve: .continuous)
            : ChatTimelineChromeStyle.workPill.shape
        chipView.backgroundColor = colors.fill
        chevronView.image = UIImage(
            systemName: configuration.workLine.isExpanded ? "chevron.down" : "chevron.right"
        )
        chevronView.tintColor = colors.foreground
        let glyph = configuration.workLine.isThinkingOnly ? "brain" : "apple.terminal"
        if glyphView.image != UIImage(systemName: glyph) {
            glyphView.image = UIImage(systemName: glyph)
        }
        glyphView.tintColor = colors.foreground
        durationLabel.textColor = colors.foreground
        durationLabel.font = summaryLabel.font
        refreshDurationText()
        button.accessibilityValue = configuration.workLine.isLive
            ? "Working, \(configuration.workLine.accessibilityValue)"
            : configuration.workLine.accessibilityValue
        button.accessibilityHint = "Shows or hides work for this turn"
        button.accessibilityTraits = configuration.workLine.isExpanded ? [.button, .selected] : [.button]
        button.accessibilityIdentifier = configuration.workLine.id
        button.isAccessibilityElement = true
        isAccessibilityElement = false
        updateDurationTimer()
    }

    static func accessibilitySummary(
        for workLine: QuietTimelineWorkLine,
        now: Date = Date()
    ) -> String {
        workLine.conversationSummary(now: now)
    }

    private func refreshDurationText(now: Date = Date()) {
        refreshSummaryIfNeeded()
        let workLine = currentConfiguration.workLine
        durationLabel.text = workLine.conversationDetail(now: now)
        durationLabel.isHidden = durationLabel.text == nil
        syncStackedBottom()
        button.accessibilityLabel = Self.accessibilitySummary(for: workLine, now: now)
    }

    /// Duration ticks must not rewrite the summary's attributed text.
    private func refreshSummaryIfNeeded() {
        let workLine = currentConfiguration.workLine
        let colors = ChatTimelineChromeStyle.workPillColors(
            for: workLine,
            isHighlighted: currentConfiguration.isHighlighted,
            palette: ThemeRuntimeState.currentPalette()
        )
        let identity = SummaryIdentity(
            themeID: ThemeRuntimeState.currentThemeID(),
            isLive: workLine.isLive,
            isHighlighted: currentConfiguration.isHighlighted,
            isThinkingOnly: workLine.isThinkingOnly,
            title: workLine.conversationTitle
        )
        guard lastSummaryIdentity != identity else { return }
        lastSummaryIdentity = identity
        summaryLabel.attributedText = NSAttributedString(
            string: identity.title,
            attributes: [.font: summaryLabel.font as Any, .foregroundColor: colors.foreground]
        )
    }

    private struct SummaryIdentity: Equatable {
        let themeID: ThemeID
        let isLive: Bool
        let isHighlighted: Bool
        let isThinkingOnly: Bool
        let title: String
    }

    private func updateDurationTimer() {
        let startedAt = currentConfiguration.workLine.isLive
            ? currentConfiguration.workLine.liveStartedAt
            : nil
        guard window != nil, let startedAt else {
            durationTimer?.invalidate()
            durationTimer = nil
            durationStartedAt = nil
            return
        }
        if durationTimer != nil, durationStartedAt == startedAt {
            return
        }
        durationTimer?.invalidate()
        durationStartedAt = startedAt
        durationTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshDurationText()
            }
        }
    }

}
