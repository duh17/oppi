import UIKit

/// Top-of-timeline marker for rows that are not rendered yet. Scrolling up
/// toward it reveals them automatically (see the timeline scroll delegate),
/// so the row is only a progress affordance. Accessibility activation keeps
/// the same owner action for readers who cannot drive a scroll gesture.
///
/// Once a page did not come the row says so instead of spinning, and is a
/// button that asks again.
struct LoadMoreTimelineRowConfiguration: UIContentConfiguration {
    let onRequestEarlier: () -> Void
    var isFailed = false

    func makeContentView() -> any UIView & UIContentView {
        LoadMoreTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class LoadMoreTimelineRowContentView: UIView, UIContentView {
    private static let rowHeight: CGFloat = 44

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retryButton = UIButton(configuration: .plain())
    private let failureLabel = UILabel()
    private var currentConfiguration: LoadMoreTimelineRowConfiguration

    init(configuration: LoadMoreTimelineRowConfiguration) {
        self.currentConfiguration = configuration
        super.init(frame: .zero)
        setupViews()
        applyConfiguration()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let config = newValue as? LoadMoreTimelineRowConfiguration else { return }
            currentConfiguration = config
            applyConfiguration()
        }
    }

    private func setupViews() {
        backgroundColor = .clear

        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)

        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.addAction(UIAction { [weak self] _ in self?.currentConfiguration.onRequestEarlier() }, for: .touchUpInside)
        retryButton.configurationUpdateHandler = { $0.alpha = $0.isHighlighted ? 0.5 : 1 }
        addSubview(retryButton)

        // A label, not the button's title: it wraps and sizes the row at any text size.
        failureLabel.translatesAutoresizingMaskIntoConstraints = false
        failureLabel.font = .scaled(.footnote)
        failureLabel.adjustsFontForContentSizeCategory = true
        failureLabel.textColor = .themeComment
        failureLabel.textAlignment = .center
        failureLabel.numberOfLines = 0
        retryButton.addSubview(failureLabel)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            retryButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            retryButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            retryButton.topAnchor.constraint(equalTo: topAnchor),
            retryButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            failureLabel.leadingAnchor.constraint(equalTo: retryButton.leadingAnchor),
            failureLabel.trailingAnchor.constraint(equalTo: retryButton.trailingAnchor),
            failureLabel.centerYAnchor.constraint(equalTo: retryButton.centerYAnchor),
            failureLabel.topAnchor.constraint(greaterThanOrEqualTo: retryButton.topAnchor, constant: 8),
            heightAnchor.constraint(greaterThanOrEqualToConstant: Self.rowHeight),
        ])

        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    private func applyConfiguration() {
        let isFailed = currentConfiguration.isFailed
        // The spinner hides itself when it stops.
        if isFailed { spinner.stopAnimating() } else { spinner.startAnimating() }
        retryButton.isHidden = !isFailed
        // Empty while hidden, so it does not size the spinner's row.
        failureLabel.text = isFailed ? String(localized: "Couldn\u{2019}t load earlier messages. Tap to retry.") : nil
        accessibilityLabel = failureLabel.text ?? String(localized: "Load earlier messages")
    }

    /// Reused cells stop animating when they leave the window.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { applyConfiguration() }
    }

    override func accessibilityActivate() -> Bool {
        currentConfiguration.onRequestEarlier()
        return true
    }
}
