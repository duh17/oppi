import UIKit

struct QuietWorkLineTimelineRowConfiguration: UIContentConfiguration {
    let workLine: QuietTimelineWorkLine
    let onTap: () -> Void

    init(workLine: QuietTimelineWorkLine, onTap: @escaping () -> Void = {}) {
        self.workLine = workLine
        self.onTap = onTap
    }

    func makeContentView() -> any UIView & UIContentView {
        QuietWorkLineTimelineRowContentView(configuration: self)
    }

    /// The press is the button's own state (`ChatFoldLineButton`), not the cell's.
    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

/// The Chat work line: "Worked 9s \u{00B7} 2 steps \u{203A}" as a `ChatFoldLine`, text
/// at the row's own edge with no fill, whose chevron turns down while expanded.
/// The line is one 44 pt control, and a press dims it.
///
/// While the turn runs, its live line is drawn by the working row instead
/// (`ChatTimelineApplyPlan.workingRowLine`), whose spinner is the one moving
/// part. This row draws live work only when an extension hid the working
/// indicator, and then nothing in it moves but the ticking time.
final class QuietWorkLineTimelineRowContentView: UIView, UIContentView {
    /// The line's frame: the mark, the text, and the chevron. It draws nothing.
    private let lineView = UIView()
    private let button = ChatFoldLineButton(type: .custom)
    /// The line's terminal glyph, before its text.
    private let glyphView = UIImageView()
    private let summaryLabel = UILabel()
    private let durationLabel = UILabel()
    private let chevronView = UIImageView()
    private var lineConstraints: [NSLayoutConstraint] = []
    private var stackedConstraints: [NSLayoutConstraint] = []
    /// "Worked 9s" is one phrase, so the verb and its detail are one space apart,
    /// not two labels with a gap between them.
    private lazy var detailGapConstraint = durationLabel.leadingAnchor.constraint(
        equalTo: summaryLabel.trailingAnchor,
        constant: Self.spaceWidth(font: summaryLabel.font)
    )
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
        lineView.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.translatesAutoresizingMaskIntoConstraints = false

        lineView.isUserInteractionEnabled = false
        summaryLabel.isUserInteractionEnabled = false
        // The row's button carries the whole label; the parts are not elements.
        summaryLabel.isAccessibilityElement = false
        summaryLabel.numberOfLines = 1
        summaryLabel.textAlignment = .left
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.font = ChatFoldLine.font(compatibleWith: nil)
        summaryLabel.lineBreakMode = .byTruncatingTail
        durationLabel.isUserInteractionEnabled = false
        durationLabel.isAccessibilityElement = false
        durationLabel.numberOfLines = 1
        durationLabel.textAlignment = .left
        durationLabel.adjustsFontForContentSizeCategory = true
        durationLabel.font = summaryLabel.font
        durationLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)

        button.addAction(UIAction { [weak self] _ in
            self?.currentConfiguration.onTap()
        }, for: .primaryActionTriggered)
        button.onHighlightChange = { [weak self] pressed in self?.showPressed(pressed) }

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.isUserInteractionEnabled = false
        chevronView.contentMode = .center
        chevronView.preferredSymbolConfiguration = ChatFoldLine.chevronConfiguration
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        glyphView.translatesAutoresizingMaskIntoConstraints = false
        glyphView.isUserInteractionEnabled = false
        glyphView.contentMode = .center
        glyphView.setContentHuggingPriority(.required, for: .horizontal)
        glyphView.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(lineView)
        addSubview(button)
        addSubview(glyphView)
        addSubview(summaryLabel)
        addSubview(durationLabel)
        addSubview(chevronView)
        // The button spans the line horizontally and the full row vertically, so
        // the text is a 44 pt touch target.
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: lineView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: lineView.trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: ChatFoldLine.minimumHeight),
            chevronView.centerYAnchor.constraint(equalTo: lineView.centerYAnchor),
        ])
        // The line grows around its text, so a larger text size makes a taller
        // row instead of text spilling out of a 44 pt one.
        let textInset = Self.textVerticalInset
        let contained = [
            summaryLabel.topAnchor.constraint(greaterThanOrEqualTo: lineView.topAnchor, constant: textInset),
            summaryLabel.bottomAnchor.constraint(lessThanOrEqualTo: lineView.bottomAnchor, constant: -textInset),
            durationLabel.topAnchor.constraint(greaterThanOrEqualTo: lineView.topAnchor, constant: textInset),
            durationLabel.bottomAnchor.constraint(lessThanOrEqualTo: lineView.bottomAnchor, constant: -textInset),
        ]
        let centered = [
            summaryLabel.centerYAnchor.constraint(equalTo: lineView.centerYAnchor),
            durationLabel.centerYAnchor.constraint(equalTo: lineView.centerYAnchor),
        ]
        // The glyph starts at the row's text edge, level with the replies, and the text follows it.
        let glyphCenter = glyphView.centerYAnchor.constraint(equalTo: summaryLabel.firstBaselineAnchor)
        glyphCenterOnFirstLine = glyphCenter
        func glyphLeads() -> [NSLayoutConstraint] {
            [
                glyphView.leadingAnchor.constraint(equalTo: lineView.leadingAnchor),
                summaryLabel.leadingAnchor.constraint(equalTo: glyphView.trailingAnchor, constant: ChatFoldLine.markTextGap),
                glyphCenter,
            ]
        }
        let lineEdges = [
            lineView.leadingAnchor.constraint(equalTo: leadingAnchor),
            lineView.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalMargin),
            lineView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.verticalMargin),
        ]
        lineConstraints = lineEdges + contained + centered + glyphLeads() + [
            lineView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            detailGapConstraint,
            chevronView.leadingAnchor.constraint(equalTo: durationLabel.trailingAnchor, constant: ChatFoldLine.chevronGap),
            chevronView.trailingAnchor.constraint(equalTo: lineView.trailingAnchor),
        ]
        // Accessibility sizes: the summary wraps, the detail sits under it, and
        // the line spans the row, since neither fits beside the other.
        let stackedText = [
            summaryLabel.topAnchor.constraint(equalTo: lineView.topAnchor, constant: Self.stackedVerticalPadding),
            durationLabel.leadingAnchor.constraint(equalTo: summaryLabel.leadingAnchor),
            durationLabel.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 2),
        ]
        // The line ends under the detail when there is one, else under the summary:
        // a hidden detail label leaves no gap. `syncStackedBottom` picks.
        stackedBottomWithDetail = durationLabel.bottomAnchor.constraint(equalTo: lineView.bottomAnchor, constant: -Self.stackedVerticalPadding)
        stackedBottomWithoutDetail = summaryLabel.bottomAnchor.constraint(equalTo: lineView.bottomAnchor, constant: -Self.stackedVerticalPadding)
        stackedConstraints = lineEdges + stackedText + glyphLeads() + [
            lineView.trailingAnchor.constraint(equalTo: trailingAnchor),
            chevronView.trailingAnchor.constraint(equalTo: lineView.trailingAnchor),
            summaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -ChatFoldLine.chevronGap),
            durationLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -ChatFoldLine.chevronGap),
        ]
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.apply(configuration: self.currentConfiguration)
        }
    }

    /// The mark that leads the line: this work made tool calls.
    private static let glyphImage = UIImage(systemName: "apple.terminal")
    private static let verticalMargin: CGFloat = 5
    private static let textVerticalInset: CGFloat = 6
    private static let stackedVerticalPadding: CGFloat = 10

    private var isStacked: Bool {
        traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    }

    private func applyChromeLayout() {
        // A stream update or a tap reapplies the same layout: touching constraints
        // there would force the timeline cell to size itself again.
        if appliedStacked != isStacked {
            NSLayoutConstraint.deactivate(isStacked ? lineConstraints : stackedConstraints)
            NSLayoutConstraint.activate(isStacked ? stackedConstraints : lineConstraints)
            appliedStacked = isStacked
        }
        syncStackedBottom()
        // The line's text is short and must stay whole; at accessibility sizes it wraps.
        summaryLabel.numberOfLines = isStacked ? 0 : 1
        durationLabel.numberOfLines = isStacked ? 0 : 1
        let font = ChatFoldLine.font(compatibleWith: traitCollection)
        if summaryLabel.font != font {
            summaryLabel.font = font
            detailGapConstraint.constant = Self.spaceWidth(font: font)
            lastSummaryIdentity = nil
            glyphView.preferredSymbolConfiguration = ChatFoldLine.markConfiguration(for: font)
            glyphCenterOnFirstLine?.constant = -font.capHeight / 2
        }
    }

    /// The width of one space in `font`, so the verb and its detail read as one
    /// phrase whatever the text size.
    private static func spaceWidth(font: UIFont) -> CGFloat {
        (" " as NSString).size(withAttributes: [.font: font]).width
    }

    /// Stacked, the line's bottom edge follows the detail line while it shows.
    private func syncStackedBottom() {
        let stacked = appliedStacked == true
        let showsDetail = !durationLabel.isHidden
        stackedBottomWithDetail?.isActive = stacked && showsDetail
        stackedBottomWithoutDetail?.isActive = stacked && !showsDetail
    }

    private func apply(configuration: QuietWorkLineTimelineRowConfiguration) {
        currentConfiguration = configuration
        applyChromeLayout()
        let foreground = Self.foreground(for: configuration.workLine, palette: ThemeRuntimeState.currentPalette())
        chevronView.image = UIImage(
            systemName: configuration.workLine.isExpanded ? "chevron.down" : "chevron.right"
        )
        chevronView.tintColor = foreground
        if glyphView.image != Self.glyphImage {
            glyphView.image = Self.glyphImage
        }
        glyphView.tintColor = foreground
        durationLabel.textColor = foreground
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
        showPressed(button.isHighlighted)
        updateDurationTimer()
    }

    /// The line's text in the reply's dim tone; live work (when an extension hid
    /// the working row) in the accent.
    private static func foreground(for workLine: QuietTimelineWorkLine, palette: ThemePalette) -> UIColor {
        workLine.isLive ? palette.ui.blue : palette.ui.fgDim
    }

    /// A press dims the whole line, as a plain text button's title dims.
    private func showPressed(_ pressed: Bool) {
        let alpha = pressed ? ChatFoldLine.pressedAlpha : 1
        for view in [glyphView, summaryLabel, durationLabel, chevronView] as [UIView] {
            view.alpha = alpha
        }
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
        let identity = SummaryIdentity(
            themeID: ThemeRuntimeState.currentThemeID(),
            isLive: workLine.isLive,
            title: workLine.conversationTitle
        )
        guard lastSummaryIdentity != identity else { return }
        lastSummaryIdentity = identity
        summaryLabel.attributedText = NSAttributedString(
            string: identity.title,
            attributes: [
                .font: summaryLabel.font as Any,
                .foregroundColor: Self.foreground(for: workLine, palette: ThemeRuntimeState.currentPalette()),
            ]
        )
    }

    private struct SummaryIdentity: Equatable {
        let themeID: ThemeID
        let isLive: Bool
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
