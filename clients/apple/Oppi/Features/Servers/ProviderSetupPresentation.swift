import UIKit

enum ProviderSetupState: Equatable {
    case unknown
    case unavailable
    case needsConfiguration
    case configured

    init(providerStatuses: [ProviderAuthProviderStatus]) {
        self = providerStatuses.contains(where: \.authenticated)
            ? .configured
            : .needsConfiguration
    }
}

enum ProviderSetupPromptPolicy {
    static func shouldShow(for state: ProviderSetupState) -> Bool {
        state == .needsConfiguration
    }

    /// Keep the All Sessions empty-state copy from stacking under the setup card.
    static func shouldShowInboxEmptyState(isEmpty: Bool, showsProviderSetup: Bool) -> Bool {
        isEmpty && !showsProviderSetup
    }
}

/// The setup card as an All Sessions cell's content (`ProviderSetupPromptConfiguration`, drawn by
/// `ProviderSetupPromptView`).
@MainActor
enum ProviderSetupPromptListRow {
    static func providerSetup(
        root: AppRootEnvironment,
        message: String,
        openAccessibilityIdentifier: String,
        onConfigure: @escaping () -> Void
    ) -> any UIContentConfiguration {
        ProviderSetupPromptConfiguration(
            themeID: root.themeStore.activeThemeID,
            message: message,
            identifier: openAccessibilityIdentifier,
            onConfigure: onConfigure
        )
    }
}

struct ProviderConfigurationPresentation: Equatable {
    let state: ProviderSetupState

    var showsProviderSections: Bool {
        state == .needsConfiguration || state == .configured
    }

    func summary(connectedCount: Int) -> String {
        switch state {
        case .unknown:
            "Loading…"
        case .unavailable:
            "Unavailable"
        case .needsConfiguration:
            "Needs setup"
        case .configured:
            "\(connectedCount) connected"
        }
    }
}

/// A word about the window's server with one button, as an All Sessions cell inset from
/// the row edges: "This server is older than this app", or "Oppi is moving to Pi Roam",
/// which can be closed. The list gives the cell a clear background and no separator.
struct ServerNoticeConfiguration: UIContentConfiguration {
    let themeID: ThemeID
    let icon: IconRef
    let title: String
    let message: String
    let action: String
    /// Leads the accessibility identifiers: `<identifier>.notice`, `.open`, `.close`.
    let identifier: String
    let onOpen: () -> Void
    var onClose: (() -> Void)?

    @MainActor
    static func olderThanApp(themeID: ThemeID, onOpen: @escaping () -> Void) -> Self {
        Self(
            themeID: themeID, icon: .symbol("arrow.down.app"),
            title: ServerUpdatePresentation.minimumVersionNoticeTitle,
            message: ServerUpdatePresentation.minimumVersionNoticeMessage,
            action: ServerUpdatePresentation.minimumVersionNoticeAction,
            identifier: "workspace.minimumServerVersion", onOpen: onOpen
        )
    }

    @MainActor
    static func roamMove(themeID: ThemeID, onOpen: @escaping () -> Void, onClose: @escaping () -> Void) -> Self {
        Self(
            themeID: themeID, icon: .role(.statusInfo),
            title: RoamMoveNotice.title, message: RoamMoveNotice.message, action: RoamMoveNotice.action,
            identifier: "workspace.roamMove", onOpen: onOpen, onClose: onClose
        )
    }

    func makeContentView() -> any UIView & UIContentView {
        ServerNoticeView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class ServerNoticeView: UIView, UIContentView {
    private let card = UIStackView()
    private let titleLabel = UILabel()
    private let messageLabel = UILabel()
    private let button = UIButton(configuration: .borderedProminent())
    private let closeButton = UIButton(configuration: .plain())
    private var applied: ServerNoticeConfiguration

    var configuration: UIContentConfiguration {
        get { applied }
        set {
            guard let configuration = newValue as? ServerNoticeConfiguration else { return }
            apply(configuration)
        }
    }

    init(configuration: ServerNoticeConfiguration) {
        applied = configuration
        super.init(frame: .zero)
        titleLabel.numberOfLines = 0
        titleLabel.adjustsFontForContentSizeCategory = true
        messageLabel.numberOfLines = 0
        messageLabel.font = .preferredFont(forTextStyle: .subheadline)
        messageLabel.adjustsFontForContentSizeCategory = true
        button.addAction(UIAction { [weak self] _ in self?.applied.onOpen() }, for: .touchUpInside)
        closeButton.addAction(UIAction { [weak self] _ in self?.applied.onClose?() }, for: .touchUpInside)
        let buttonRow = UIStackView(arrangedSubviews: [button, closeButton])
        buttonRow.axis = .vertical
        buttonRow.alignment = .center
        buttonRow.spacing = 2

        card.axis = .vertical
        card.alignment = .fill
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        [titleLabel, messageLabel, buttonRow].forEach(card.addArrangedSubview)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        // As tall as the card: stack views fit loosely under a tall proposed size.
        let hug = heightAnchor.constraint(equalToConstant: 0)
        hug.priority = .defaultLow
        NSLayoutConstraint.activate([
            hug,
            card.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
        apply(configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func apply(_ configuration: ServerNoticeConfiguration) {
        applied = configuration
        let colors = SessionRowStyle.for(configuration.themeID).colors
        titleLabel.attributedText = SessionRowText.symbolAndText(
            configuration.icon, configuration.title,
            style: .headline, symbolWeight: .semibold, textWeight: .semibold, spacing: 6, color: colors.fg
        )
        messageLabel.text = configuration.message
        messageLabel.textColor = colors.comment
        var buttonConfiguration = UIButton.Configuration.borderedProminent()
        buttonConfiguration.title = configuration.action
        buttonConfiguration.buttonSize = .large
        buttonConfiguration.baseBackgroundColor = colors.blue
        button.configuration = buttonConfiguration
        button.accessibilityIdentifier = "\(configuration.identifier).open"
        var closeConfiguration = UIButton.Configuration.plain()
        closeConfiguration.title = String(localized: "Got It")
        closeConfiguration.baseForegroundColor = colors.comment
        closeButton.configuration = closeConfiguration
        closeButton.accessibilityIdentifier = "\(configuration.identifier).close"
        closeButton.isHidden = configuration.onClose == nil
        card.accessibilityIdentifier = "\(configuration.identifier).notice"
        card.backgroundColor = colors.comment.withAlphaComponent(0.12)
        card.layer.borderColor = colors.comment.withAlphaComponent(0.18).cgColor
    }
}
