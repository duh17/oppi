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
    private let foldLine = ChatFoldLineView()
    private var currentConfiguration: QuietWorkLineTimelineRowConfiguration
    nonisolated(unsafe) private var durationTimer: Timer?
    private var durationStartedAt: Date?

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
        isAccessibilityElement = false

        foldLine.translatesAutoresizingMaskIntoConstraints = false
        foldLine.onTap = { [weak self] in self?.currentConfiguration.onTap() }
        foldLine.detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(foldLine)

        NSLayoutConstraint.activate([
            foldLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            foldLine.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            foldLine.topAnchor.constraint(equalTo: topAnchor),
            foldLine.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.apply(configuration: self.currentConfiguration)
        }
    }

    /// The mark that leads the line: this work made tool calls.
    private static let glyphImage = UIImage(systemName: "apple.terminal")

    /// The width of one space in `font`, so the verb and its detail read as one
    /// phrase whatever the text size.
    private static func spaceWidth(font: UIFont) -> CGFloat {
        (" " as NSString).size(withAttributes: [.font: font]).width
    }

    private func apply(configuration: QuietWorkLineTimelineRowConfiguration) {
        currentConfiguration = configuration
        let font = ChatFoldLine.font(compatibleWith: traitCollection)
        foldLine.applyTypography(compatibleWith: traitCollection, inlineDetailSpacing: Self.spaceWidth(font: font))

        let foreground = Self.foreground(for: configuration.workLine, palette: ThemeRuntimeState.currentPalette())
        if foldLine.markView.image != Self.glyphImage {
            foldLine.markView.image = Self.glyphImage
        }
        foldLine.markView.tintColor = foreground
        foldLine.titleLabel.text = configuration.workLine.conversationTitle
        foldLine.titleLabel.textColor = foreground
        foldLine.detailLabel.textColor = foreground
        foldLine.chevronView.image = UIImage(
            systemName: configuration.workLine.isExpanded ? "chevron.down" : "chevron.right"
        )
        foldLine.chevronView.tintColor = foreground

        refreshDurationText()
        foldLine.button.accessibilityValue = configuration.workLine.isLive
            ? "Working, \(configuration.workLine.accessibilityValue)"
            : configuration.workLine.accessibilityValue
        foldLine.button.accessibilityHint = "Shows or hides work for this turn"
        foldLine.button.accessibilityTraits = configuration.workLine.isExpanded ? [.button, .selected] : [.button]
        foldLine.button.accessibilityIdentifier = configuration.workLine.id
        foldLine.button.isAccessibilityElement = true
        foldLine.syncHighlight()
        updateDurationTimer()
    }

    /// The line's text in the reply's dim tone; live work (when an extension hid
    /// the working row) in the accent.
    private static func foreground(for workLine: QuietTimelineWorkLine, palette: ThemePalette) -> UIColor {
        workLine.isLive ? palette.ui.blue : palette.ui.fgDim
    }

    static func accessibilitySummary(
        for workLine: QuietTimelineWorkLine,
        now: Date = Date()
    ) -> String {
        workLine.conversationSummary(now: now)
    }

    private func refreshDurationText(now: Date = Date()) {
        let workLine = currentConfiguration.workLine
        let detail = workLine.conversationDetail(now: now)
        foldLine.detailLabel.text = detail
        foldLine.detailLabel.isHidden = detail == nil
        foldLine.button.accessibilityLabel = Self.accessibilitySummary(for: workLine, now: now)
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
