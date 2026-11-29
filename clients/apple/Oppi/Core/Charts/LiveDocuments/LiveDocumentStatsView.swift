import UIKit

/// A table's rows as headline stats (`LiveDocumentStats`): each a caption, a
/// large value, and a line of detail, in as many columns as fit the width.
/// Every text is the row's own cell set as plain text. A tone colours the
/// value and is spoken with it, never the only sign.
@MainActor
final class LiveDocumentStatsView: UIView {
    private var statViews: [StatView] = []
    private var stats: [LiveDocumentStats.Stat] = []
    private var laidOutWidth: CGFloat = 0
    private var height: CGFloat = 0

    /// A stat is at least this wide: two to a phone's row, more on a wide page.
    static let minimumStatWidth: CGFloat = 132
    private static let spacing: CGFloat = 8

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "document.stats"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ stats: LiveDocumentStats, palette: ThemePalette) {
        self.stats = stats.stats
        while statViews.count < stats.stats.count {
            let view = StatView()
            addSubview(view)
            statViews.append(view)
        }
        while statViews.count > stats.stats.count { statViews.removeLast().removeFromSuperview() }
        for (view, stat) in zip(statViews, stats.stats) { view.apply(stat, palette: palette) }
        laidOutWidth = 0
        setNeedsLayout()
        invalidateIntrinsicContentSize()
    }

    /// The height the stats take at `width`.
    func height(atWidth width: CGFloat) -> CGFloat {
        layoutStats(width: width, apply: false)
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, abs(bounds.width - laidOutWidth) > 0.5 else { return }
        laidOutWidth = bounds.width
        let fitted = layoutStats(width: bounds.width, apply: true)
        if abs(fitted - height) > 0.5 {
            height = fitted
            invalidateIntrinsicContentSize()
        }
    }

    @discardableResult
    private func layoutStats(width: CGFloat, apply: Bool) -> CGFloat {
        guard width > 0, !statViews.isEmpty else { return 0 }
        let columns = max(1, min(statViews.count, Int((width + Self.spacing) / (Self.minimumStatWidth + Self.spacing))))
        let statWidth = floor((width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns))
        var y: CGFloat = 0
        for rowStart in stride(from: 0, to: statViews.count, by: columns) {
            let row = statViews[rowStart ..< min(rowStart + columns, statViews.count)]
            let rowHeight = row.map { $0.fittingHeight(width: statWidth) }.max() ?? 0
            if apply {
                for (column, view) in row.enumerated() {
                    view.frame = CGRect(
                        x: CGFloat(column) * (statWidth + Self.spacing), y: y, width: statWidth, height: rowHeight
                    )
                }
            }
            y += rowHeight + Self.spacing
        }
        return y - Self.spacing
    }

    private final class StatView: UIView {
        private let key = UILabel()
        private let value = UILabel()
        private let detail = UILabel()
        private let stack = UIStackView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.cornerRadius = 10
            key.font = AppFont.scaledSystem(12, .medium, relativeTo: .caption1)
            value.font = AppFont.scaledSystem(22, .semibold, relativeTo: .title2)
            value.adjustsFontSizeToFitWidth = true
            value.minimumScaleFactor = 0.6
            detail.font = AppFont.systemSmall
            detail.numberOfLines = 2
            for label in [key, value, detail] {
                label.adjustsFontForContentSizeCategory = true
                stack.addArrangedSubview(label)
            }
            stack.axis = .vertical
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
            ])
            isAccessibilityElement = true
            accessibilityTraits = .staticText
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        func apply(_ stat: LiveDocumentStats.Stat, palette: ThemePalette) {
            backgroundColor = palette.ui.bgHighlight
            key.text = stat.key
            key.textColor = palette.ui.comment
            value.text = stat.value
            let (color, word): (UIColor, String?) = switch stat.tone {
            case .neutral: (palette.ui.fg, nil)
            case .accent: (palette.ui.blue, nil)
            case .success: (palette.ui.green, String(localized: "good"))
            case .warning: (palette.ui.orange, String(localized: "warning"))
            case .danger: (palette.ui.red, String(localized: "critical"))
            }
            value.textColor = color
            detail.text = stat.detail
            detail.textColor = palette.ui.comment
            detail.isHidden = stat.detail.isEmpty
            accessibilityLabel = stat.key
            accessibilityValue = [stat.value, word, stat.detail.isEmpty ? nil : stat.detail]
                .compactMap { $0 }.joined(separator: ", ")
        }

        func fittingHeight(width: CGFloat) -> CGFloat {
            ceil(stack.systemLayoutSizeFitting(
                CGSize(width: max(width - 24, 1), height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
            ).height) + 20
        }
    }
}
