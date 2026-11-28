import UIKit

/// The Context panel's top card: share used, the window bar split by source, and the totals.
struct ContextWindowCardConfiguration: UIContentConfiguration, Equatable {
    struct Segment: Equatable {
        let color: UIColor
        let fraction: Double
        /// Space kept free rather than used: painted lighter.
        let isReserve: Bool
    }

    var percentText: String
    var percentColor: UIColor
    var usageText: String
    var segments: [Segment]
    var foreground: UIColor
    var secondary: UIColor
    var track: UIColor
    var accessibilityLabel: String

    func makeContentView() -> UIView & UIContentView {
        ContextWindowCardView(configuration: self)
    }

    func updated(for state: UIConfigurationState) -> Self { self }
}

private final class ContextWindowCardView: UIView, UIContentView {
    private let titleLabel = UILabel()
    private let percentLabel = UILabel()
    private let bar = ContextWindowBarView()
    private let usageLabel = UILabel()
    private var current: ContextWindowCardConfiguration

    var configuration: UIContentConfiguration {
        get { current }
        set {
            guard let next = newValue as? ContextWindowCardConfiguration, next != current else { return }
            current = next
            apply()
        }
    }

    init(configuration: ContextWindowCardConfiguration) {
        current = configuration
        super.init(frame: .zero)
        titleLabel.text = "Context window"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        percentLabel.font = .preferredFont(forTextStyle: .subheadline)
        percentLabel.adjustsFontForContentSizeCategory = true
        percentLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        usageLabel.font = .preferredFont(forTextStyle: .footnote)
        usageLabel.adjustsFontForContentSizeCategory = true
        usageLabel.numberOfLines = 0

        // Centered, not baseline-aligned: before usage is known the percent
        // label is empty, and baseline alignment against an empty label left
        // the card's self-sized height unbounded.
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        percentLabel.textAlignment = .right
        let titleRow = UIStackView(arrangedSubviews: [titleLabel, percentLabel])
        titleRow.alignment = .center
        titleRow.spacing = 8
        let stack = UIStackView(arrangedSubviews: [titleRow, bar, usageLabel])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // A content view's own margins are zero, so the stack sat on the cell's
        // rounded corners and clipped its own title and totals. Take the list
        // cell's horizontal margins — the inset its value rows below use — and
        // keep only vertical breathing room of our own.
        directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0)
        preservesSuperviewLayoutMargins = true
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: layoutMarginsGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: layoutMarginsGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 12),
        ])
        isAccessibilityElement = true
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func apply() {
        titleLabel.textColor = current.foreground
        percentLabel.text = current.percentText
        percentLabel.textColor = current.percentColor
        usageLabel.text = current.usageText
        usageLabel.textColor = current.secondary
        bar.segments = current.segments
        bar.track = current.track
        accessibilityLabel = current.accessibilityLabel
    }
}

private final class ContextWindowBarView: UIView {
    var segments: [ContextWindowCardConfiguration.Segment] = [] { didSet { setNeedsDisplay() } }
    var track: UIColor = .systemFill { didSet { setNeedsDisplay() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        let bounds = self.bounds
        let radius = bounds.height / 2
        track.setFill()
        UIBezierPath(roundedRect: bounds, cornerRadius: radius).fill()

        // Segments sit left to right in request order with hairline gaps; a
        // non-empty one stays visible even when it rounds to nothing.
        let gap: CGFloat = 1.5
        var x: CGFloat = 0
        UIBezierPath(roundedRect: bounds, cornerRadius: radius).addClip()
        for segment in segments where segment.fraction > 0 {
            let width = min(max(bounds.width * segment.fraction, 2), bounds.width - x)
            guard width > 0 else { break }
            let rect = CGRect(x: x, y: 0, width: width, height: bounds.height)
            (segment.isReserve ? segment.color.withAlphaComponent(0.45) : segment.color).setFill()
            UIBezierPath(rect: rect).fill()
            x += width + gap
        }
    }
}
