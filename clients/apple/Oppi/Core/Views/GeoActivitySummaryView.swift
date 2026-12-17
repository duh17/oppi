import UIKit

/// The one-line activity stats pill at the bottom of an inline map
/// (`5.00 mi · 42:30 · 8:30/mi · ↑ 420 ft`). The full activity (stats grid,
/// charts, laps and splits) opens with the file: `GeoActivityDetailView`.
///
/// Units follow the locale as `GeoActivityStats.formatted(locale:)` picks them.
@MainActor
final class GeoActivitySummaryView: UIView {
    private let cardView = UIVisualEffectView(effect: UIGlassEffect(style: .regular))

    init(stats: GeoActivityStats, locale: Locale = .current) {
        super.init(frame: .zero)
        accessibilityIdentifier = "chat.map.activitySummary"
        let formatted = stats.formatted(locale: locale)
        let palette = ThemeRuntimeState.currentUIKitPalette()

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.layer.cornerRadius = 10
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
        cardView.layer.borderColor = palette.comment.withAlphaComponent(0.32).cgColor
        cardView.clipsToBounds = true
        addSubview(cardView)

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
        label.accessibilityIdentifier = "chat.map.activitySummary.inline"
        cardView.contentView.addSubview(label)

        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: topAnchor),
            cardView.leadingAnchor.constraint(equalTo: leadingAnchor),
            cardView.trailingAnchor.constraint(equalTo: trailingAnchor),
            cardView.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.topAnchor.constraint(equalTo: cardView.contentView.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: cardView.contentView.bottomAnchor, constant: -6),
            label.leadingAnchor.constraint(equalTo: cardView.contentView.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: cardView.contentView.trailingAnchor, constant: -10),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
