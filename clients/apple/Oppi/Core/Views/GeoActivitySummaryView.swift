import UIKit

/// Compact native UIKit activity stats overlay for `GeoJSONMapView`.
///
/// - Inline (`isCompact == true`): a single-line glass pill at the bottom of
///   the inline map (`5.00 mi · 42:30 · 8:30/mi · ↑ 420 ft`).
/// - Full screen (`isCompact == false`): a glass bottom card with the headline
///   metrics (distance, moving time, average pace, climb, average heart rate)
///   and a collapsible per-unit splits list, collapsed at first.
///
/// Units follow the locale as `GeoActivityStats.formatted(locale:)` picks them.
@MainActor
final class GeoActivitySummaryView: UIView {
    private let formatted: GeoActivityStats.Formatted
    private let isCompact: Bool

    private var idPrefix: String { isCompact ? "chat.map.activitySummary" : "fullScreen.map.activitySummary" }

    private let cardView = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private var splitsExpanded = false
    private var splitsContainer: UIView?
    private var splitsList: UIStackView?
    private var splitsToggleButton: UIButton?
    private var splitsChevron: UIImageView?
    private var splitsHeightConstraint: NSLayoutConstraint?
    private let metricsGrid = UIStackView()
    private var metricColumns: [UIView] = []
    private var metricColumnsPerRow = 0

    /// Splits shown whole before the list scrolls.
    private static let visibleSplitRows = 5
    private static let minimumSplitRowHeight: CGFloat = 26
    private static let splitRowSpacing: CGFloat = 4
    /// Narrower than this per metric, the metrics wrap onto two rows.
    private static let minimumMetricColumnWidth: CGFloat = 96
    private static let cardContentInset: CGFloat = 14

    init(stats: GeoActivityStats, isCompact: Bool, locale: Locale = .current) {
        self.formatted = stats.formatted(locale: locale)
        self.isCompact = isCompact
        super.init(frame: .zero)
        accessibilityIdentifier = idPrefix
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isSplitsExpanded: Bool { splitsExpanded }

    func toggleSplits() {
        guard !isCompact, !formatted.splits.isEmpty else { return }
        splitsExpanded.toggle()
        applySplitsVisibility(animated: window != nil)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isCompact else { return }
        // The card's content width: the grid's own frame is set later in this pass.
        let width = bounds.width - 2 * Self.cardContentInset
        let count = metricColumns.count
        let perRow = width > 0 && width / CGFloat(count) < Self.minimumMetricColumnWidth ? (count + 1) / 2 : count
        let arrangedPerRow = metricColumnsPerRow
        let listHeight = splitsHeightConstraint?.constant
        if perRow != metricColumnsPerRow {
            arrangeMetrics(perRow: perRow)
        }
        updateSplitsListHeight()
        // The card's height changed inside this pass; the map lays it out again
        // and fits its geometry to the new height.
        if perRow != arrangedPerRow || listHeight != splitsHeightConstraint?.constant {
            superview?.setNeedsLayout()
        }
    }

    private func setupViews() {
        let palette = ThemeRuntimeState.currentUIKitPalette()

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.layer.cornerRadius = isCompact ? 10 : 14
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
        cardView.layer.borderColor = palette.comment.withAlphaComponent(0.32).cgColor
        cardView.clipsToBounds = true
        addSubview(cardView)

        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: topAnchor),
            cardView.leadingAnchor.constraint(equalTo: leadingAnchor),
            cardView.trailingAnchor.constraint(equalTo: trailingAnchor),
            cardView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        if isCompact {
            buildCompactLayout(palette: palette)
        } else {
            buildFullLayout(palette: palette)
        }
    }

    private func buildCompactLayout(palette: ThemeUIKitPalette) {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = formatted.inlineSummary
        label.accessibilityLabel = formatted.spokenInlineSummary
        label.font = .scaled(.caption1, .semibold, monospacedDigits: true)
        label.adjustsFontForContentSizeCategory = true
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.78
        label.textColor = palette.fg
        label.textAlignment = .center
        label.numberOfLines = 1
        label.accessibilityIdentifier = "\(idPrefix).inline"

        cardView.contentView.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: cardView.contentView.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: cardView.contentView.bottomAnchor, constant: -6),
            label.leadingAnchor.constraint(equalTo: cardView.contentView.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: cardView.contentView.trailingAnchor, constant: -10),
        ])
    }

    private func buildFullLayout(palette: ThemeUIKitPalette) {
        let rootStack = UIStackView()
        rootStack.axis = .vertical
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        cardView.contentView.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: cardView.contentView.topAnchor, constant: 12),
            rootStack.bottomAnchor.constraint(equalTo: cardView.contentView.bottomAnchor, constant: -10),
            rootStack.leadingAnchor.constraint(equalTo: cardView.contentView.leadingAnchor, constant: Self.cardContentInset),
            rootStack.trailingAnchor.constraint(equalTo: cardView.contentView.trailingAnchor, constant: -Self.cardContentInset),
        ])

        let spoken = formatted.spoken
        metricColumns = [
            makeMetricColumn(title: String(localized: "Distance"), value: formatted.distance,
                             spokenTitle: String(localized: "Distance"), spokenValue: spoken.distance,
                             id: "\(idPrefix).distance", palette: palette),
            makeMetricColumn(title: String(localized: "Moving"), value: formatted.movingTime,
                             spokenTitle: String(localized: "Moving time"), spokenValue: spoken.movingTime,
                             id: "\(idPrefix).movingTime", palette: palette),
            makeMetricColumn(title: String(localized: "Avg Pace"), value: formatted.averagePace,
                             spokenTitle: String(localized: "Average pace"), spokenValue: spoken.averagePace,
                             id: "\(idPrefix).pace", palette: palette),
        ]
        if let climb = formatted.totalClimb, let spokenClimb = spoken.totalClimb {
            metricColumns.append(makeMetricColumn(
                title: String(localized: "Climb"), value: climb,
                spokenTitle: String(localized: "Climb"), spokenValue: spokenClimb,
                id: "\(idPrefix).climb", palette: palette
            ))
        }
        if let heartRate = formatted.averageHeartRate, let spokenHeartRate = spoken.averageHeartRate {
            metricColumns.append(makeMetricColumn(
                title: String(localized: "Avg HR"), value: heartRate,
                spokenTitle: String(localized: "Average heart rate"), spokenValue: spokenHeartRate,
                id: "\(idPrefix).heartRate", palette: palette
            ))
        }
        metricsGrid.axis = .vertical
        metricsGrid.spacing = 8
        arrangeMetrics(perRow: metricColumns.count)
        rootStack.addArrangedSubview(metricsGrid)

        guard !formatted.splits.isEmpty else { return }

        let divider = UIView()
        divider.backgroundColor = palette.comment.withAlphaComponent(0.24)
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)).isActive = true
        rootStack.addArrangedSubview(divider)

        rootStack.addArrangedSubview(makeSplitsHeader(palette: palette))

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = true
        scroll.alwaysBounceVertical = false
        scroll.accessibilityIdentifier = "\(idPrefix).splitsList"

        let listStack = UIStackView()
        listStack.axis = .vertical
        listStack.spacing = Self.splitRowSpacing
        listStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(listStack)

        NSLayoutConstraint.activate([
            listStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            listStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            listStack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])

        // Bars measure speed from zero against the fastest split, so a small
        // spread in pace stays a small difference in length.
        let fastestPace = formatted.splits.compactMap(\.paceSecondsPerUnit).min()
        for split in formatted.splits {
            listStack.addArrangedSubview(makeSplitRow(split: split, fastestPace: fastestPace, palette: palette))
        }

        // Measured from the rows in `layoutSubviews`; below required so a short
        // screen squeezes the list before it pushes the card off the top.
        let heightConstraint = scroll.heightAnchor.constraint(equalToConstant: 0)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true
        splitsHeightConstraint = heightConstraint
        splitsContainer = scroll
        splitsList = listStack
        rootStack.addArrangedSubview(scroll)

        applySplitsVisibility(animated: false)
    }

    /// Lays the metric columns out `perRow` to a row, padding the last row so
    /// columns line up.
    private func arrangeMetrics(perRow: Int) {
        metricColumnsPerRow = perRow
        for row in metricsGrid.arrangedSubviews {
            row.removeFromSuperview()
        }
        guard perRow > 0 else { return }
        for start in stride(from: 0, to: metricColumns.count, by: perRow) {
            let row = UIStackView()
            row.axis = .horizontal
            row.distribution = .fillEqually
            row.alignment = .top
            row.spacing = 8
            let columns = metricColumns[start ..< min(start + perRow, metricColumns.count)]
            columns.forEach(row.addArrangedSubview)
            for _ in columns.count ..< perRow {
                row.addArrangedSubview(UIView())
            }
            metricsGrid.addArrangedSubview(row)
        }
    }

    private func makeMetricColumn(
        title: String,
        value: String,
        spokenTitle: String,
        spokenValue: String,
        id: String,
        palette: ThemeUIKitPalette
    ) -> UIView {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 2
        stack.alignment = .leading
        stack.isAccessibilityElement = true
        stack.accessibilityIdentifier = id
        stack.accessibilityLabel = "\(spokenTitle): \(spokenValue)"

        let titleLabel = UILabel()
        titleLabel.text = title.uppercased()
        titleLabel.font = .scaled(.caption2)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = palette.comment
        titleLabel.numberOfLines = 1

        let valueLabel = UILabel()
        valueLabel.text = value
        valueLabel.font = .scaled(.title3, .semibold, monospacedDigits: true)
        valueLabel.adjustsFontForContentSizeCategory = true
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.7
        valueLabel.textColor = palette.fg
        valueLabel.numberOfLines = 1

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(valueLabel)
        return stack
    }

    private func makeSplitsHeader(palette: ThemeUIKitPalette) -> UIView {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.accessibilityIdentifier = "\(idPrefix).splitsToggle"
        button.accessibilityLabel = String(localized: "Splits, \(formatted.splits.count)")
        button.addTarget(self, action: #selector(handleToggleSplits), for: .touchUpInside)

        let title = UILabel()
        title.translatesAutoresizingMaskIntoConstraints = false
        let unitHeader = formatted.unitSymbol
        title.text = String(localized: "Splits (/\(unitHeader)) · \(formatted.splits.count)")
        title.font = .scaled(.caption1)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = palette.comment

        let chevron = UIImageView(image: UIImage(systemName: "chevron.down"))
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.tintColor = palette.comment
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
        splitsChevron = chevron

        let row = UIStackView(arrangedSubviews: [title, UIView(), chevron])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false

        button.addSubview(row)
        NSLayoutConstraint.activate([
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            row.topAnchor.constraint(equalTo: button.topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -2),
            row.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: button.trailingAnchor),
        ])

        splitsToggleButton = button
        return button
    }

    private func makeSplitRow(
        split: GeoActivityStats.FormattedSplit,
        fastestPace: Double?,
        palette: ThemeUIKitPalette
    ) -> UIView {
        let row = UIView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.isAccessibilityElement = true
        row.accessibilityIdentifier = "\(idPrefix).split.\(split.number)"
        row.accessibilityLabel = split.spoken

        let numberLabel = UILabel()
        numberLabel.text = split.label
        numberLabel.font = .scaled(.caption1, .medium, monospacedDigits: true)
        numberLabel.adjustsFontForContentSizeCategory = true
        numberLabel.textColor = palette.comment
        numberLabel.setContentHuggingPriority(.required, for: .horizontal)

        let barTrack = UIView()
        barTrack.translatesAutoresizingMaskIntoConstraints = false
        barTrack.backgroundColor = palette.bgHighlight.withAlphaComponent(0.75)
        barTrack.layer.cornerRadius = 3
        barTrack.clipsToBounds = true
        barTrack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let barFill = UIView()
        barFill.translatesAutoresizingMaskIntoConstraints = false
        barFill.backgroundColor = palette.blue.withAlphaComponent(0.8)
        barFill.layer.cornerRadius = 3
        barTrack.addSubview(barFill)

        let barRatio: CGFloat = if let pace = split.paceSecondsPerUnit, let fastestPace, pace > 0 {
            CGFloat(max(0, min(1, fastestPace / pace)))
        } else {
            0
        }

        let paceLabel = UILabel()
        paceLabel.text = split.pace
        paceLabel.font = .scaled(.caption1, .semibold, monospacedDigits: true)
        paceLabel.adjustsFontForContentSizeCategory = true
        paceLabel.textColor = palette.fg
        paceLabel.textAlignment = .right
        paceLabel.setContentHuggingPriority(.required, for: .horizontal)
        paceLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let content = UIStackView(arrangedSubviews: [numberLabel, barTrack, paceLabel])
        content.axis = .horizontal
        content.alignment = .center
        content.translatesAutoresizingMaskIntoConstraints = false
        content.setCustomSpacing(8, after: numberLabel)
        content.setCustomSpacing(10, after: barTrack)
        row.addSubview(content)

        var constraints: [NSLayoutConstraint] = [
            numberLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: split.isPartial ? 44 : 20),
            barTrack.heightAnchor.constraint(equalToConstant: 6),
            barFill.leadingAnchor.constraint(equalTo: barTrack.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barTrack.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barTrack.bottomAnchor),
            barFill.widthAnchor.constraint(equalTo: barTrack.widthAnchor, multiplier: barRatio),
            content.topAnchor.constraint(equalTo: row.topAnchor, constant: 3),
            content.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -3),
            content.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumSplitRowHeight),
        ]
        // Rows hug their text, never shorter than the minimum.
        let hug = row.heightAnchor.constraint(equalToConstant: 0)
        hug.priority = .fittingSizeLevel
        constraints.append(hug)

        if let climb = split.climb {
            let climbLabel = UILabel()
            climbLabel.text = climb
            climbLabel.font = .scaled(.caption2, monospacedDigits: true)
            climbLabel.adjustsFontForContentSizeCategory = true
            climbLabel.textColor = palette.comment
            climbLabel.textAlignment = .right
            climbLabel.setContentHuggingPriority(.required, for: .horizontal)
            content.setCustomSpacing(8, after: paceLabel)
            content.addArrangedSubview(climbLabel)
            constraints.append(climbLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 48))
        }

        NSLayoutConstraint.activate(constraints)
        return row
    }

    /// Fits the list to its first `visibleSplitRows` rows as they lay out at
    /// the current text size; more rows scroll.
    private func updateSplitsListHeight() {
        guard splitsExpanded, let list = splitsList, let constraint = splitsHeightConstraint else { return }
        let width = bounds.width - 2 * Self.cardContentInset
        let rows = list.arrangedSubviews.prefix(Self.visibleSplitRows)
        let rowsHeight = rows.reduce(CGFloat(0)) { total, row in
            total + row.systemLayoutSizeFitting(
                CGSize(width: width, height: 0),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        }
        let height = ceil(rowsHeight + CGFloat(max(0, rows.count - 1)) * Self.splitRowSpacing)
        if abs(constraint.constant - height) > 0.5 {
            constraint.constant = height
        }
    }

    @objc private func handleToggleSplits() {
        toggleSplits()
    }

    private func applySplitsVisibility(animated: Bool) {
        updateSplitsListHeight()
        let update = {
            self.splitsContainer?.isHidden = !self.splitsExpanded
            self.splitsChevron?.transform = self.splitsExpanded
                ? CGAffineTransform(rotationAngle: .pi)
                : .identity
            self.splitsToggleButton?.accessibilityValue = self.splitsExpanded
                ? String(localized: "Expanded")
                : String(localized: "Collapsed")
            self.superview?.setNeedsLayout()
            self.superview?.layoutIfNeeded()
        }
        if animated {
            UIView.animate(withDuration: 0.2, animations: update)
        } else {
            update()
        }
    }
}
