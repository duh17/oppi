import UIKit

struct ErrorTimelineRowConfiguration: UIContentConfiguration {
    let message: String
    /// A usage-limit error of a plan that pays for the session's model: the plan's usage page, offered as
    /// Manage usage under the message.
    var manageUsageURL: URL?

    func makeContentView() -> any UIView & UIContentView {
        ErrorTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class ErrorTimelineRowContentView: UIView, UIContentView, TimelineRowInteractionProvider {
    private let containerView = UIView()
    private let stackView = UIStackView()
    private let iconImageView = UIImageView()
    private let messageColumn = UIStackView()
    private let messageLabel = UILabel()
    private let manageUsageButton = UIButton(type: .system)

    private var currentConfiguration: ErrorTimelineRowConfiguration
    private var interactionHandlers: TimelineRowInteractionHandlers?

    // MARK: - TimelineRowInteractionProvider

    var copyableText: String? {
        let message = currentConfiguration.message
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return message
    }

    var interactionFeedbackView: UIView { containerView }

    // MARK: - Init

    init(configuration: ErrorTimelineRowConfiguration) {
        self.currentConfiguration = configuration
        super.init(frame: .zero)
        setupViews()
        apply(configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let config = newValue as? ErrorTimelineRowConfiguration else { return }
            apply(configuration: config)
        }
    }

    private func setupViews() {
        backgroundColor = .clear

        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.layer.cornerRadius = TimelineBubbleStyle.bubbleCornerRadius

        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.axis = .horizontal
        stackView.alignment = .top
        stackView.spacing = 8

        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.image = UIImage(systemName: "exclamationmark.triangle.fill")
        iconImageView.contentMode = .scaleAspectFit

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = .preferredFont(forTextStyle: .subheadline)
        messageLabel.numberOfLines = 0

        var manageUsage = UIButton.Configuration.plain()
        manageUsage.title = "Manage usage"
        manageUsage.contentInsets = .zero
        manageUsage.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .scaled(.subheadline, .semibold)
            return attributes
        }
        manageUsageButton.configuration = manageUsage
        manageUsageButton.accessibilityIdentifier = "timeline.error.manageUsage"
        manageUsageButton.addAction(UIAction { [weak self] _ in self?.openManageUsage() }, for: .primaryActionTriggered)

        messageColumn.axis = .vertical
        messageColumn.alignment = .leading
        messageColumn.spacing = 8
        messageColumn.addArrangedSubview(messageLabel)
        messageColumn.addArrangedSubview(manageUsageButton)

        addSubview(containerView)
        containerView.addSubview(stackView)
        stackView.addArrangedSubview(iconImageView)
        stackView.addArrangedSubview(messageColumn)

        interactionHandlers = TimelineRowInteractionInstaller.install(
            on: containerView,
            provider: self
        )

        NSLayoutConstraint.activate([
            containerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            containerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            containerView.topAnchor.constraint(equalTo: topAnchor),
            containerView.bottomAnchor.constraint(equalTo: bottomAnchor),

            stackView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 12),
            stackView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -12),
            stackView.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 12),
            stackView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -12),

            iconImageView.widthAnchor.constraint(equalToConstant: 16),
            iconImageView.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    private func apply(configuration: ErrorTimelineRowConfiguration) {
        currentConfiguration = configuration

        let palette = ThemeRuntimeState.currentPalette()
        let red = palette.ui.red

        iconImageView.tintColor = red
        messageLabel.textColor = palette.ui.fg
        messageLabel.text = configuration.message
        manageUsageButton.isHidden = configuration.manageUsageURL == nil
        manageUsageButton.tintColor = palette.ui.blue

        containerView.backgroundColor = red.withAlphaComponent(TimelineBubbleStyle.errorBgAlpha)
    }

    private func openManageUsage() {
        guard let url = currentConfiguration.manageUsageURL else { return }
        AppRootEnvironment.near(self)?.opener.follow(.webLink(url))
    }
}
