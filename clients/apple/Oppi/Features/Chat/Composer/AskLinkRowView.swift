import UIKit

/// The address an Ask card asks the person to open (an MCP server's URL-mode question):
///
/// ```
/// example-bank.com                        ← the host, large: the part that decides where this goes
/// https://example-bank.com/connect?state…  ← the whole address, wrapped, monospaced
/// ⚠︎ This address uses Punycode, which…    ← only when the host can pass for another site
/// ```
///
/// The card never fetches the address and never draws it as a link: the person taps Open in
/// Browser, which opens it where the app cannot read it. The host is named on its own because the
/// spec requires the client to highlight the domain, and a look-alike host is called out.
@MainActor
final class AskLinkRowView: UIView {
    static let hostAccessibilityIdentifier = "ask.link.host"
    static let addressAccessibilityIdentifier = "ask.link.address"
    static let warningAccessibilityIdentifier = "ask.link.warning"

    private let hostLabel = UILabel()
    private let addressLabel = UILabel()
    private let warningRow = UIView()
    private let warningIcon = UIImageView()
    private let warningLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)

        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.numberOfLines = 0
        hostLabel.lineBreakMode = .byCharWrapping
        hostLabel.accessibilityIdentifier = Self.hostAccessibilityIdentifier

        addressLabel.adjustsFontForContentSizeCategory = true
        addressLabel.numberOfLines = 0
        // The whole address is shown, wrapped: a cut one hides where it really goes.
        addressLabel.lineBreakMode = .byCharWrapping
        addressLabel.accessibilityIdentifier = Self.addressAccessibilityIdentifier

        warningIcon.image = UIImage(systemName: "exclamationmark.triangle.fill")
        warningIcon.contentMode = .scaleAspectFit
        warningIcon.setContentHuggingPriority(.required, for: .horizontal)

        warningLabel.adjustsFontForContentSizeCategory = true
        warningLabel.numberOfLines = 0
        warningLabel.accessibilityIdentifier = Self.warningAccessibilityIdentifier

        let warningStack = UIStackView(arrangedSubviews: [warningIcon, warningLabel])
        warningStack.axis = .horizontal
        warningStack.alignment = .top
        warningStack.spacing = 6
        warningStack.translatesAutoresizingMaskIntoConstraints = false
        warningRow.addSubview(warningStack)

        let stack = UIStackView(arrangedSubviews: [hostLabel, addressLabel, warningRow])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 2
        stack.setCustomSpacing(8, after: addressLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            warningIcon.widthAnchor.constraint(equalToConstant: 14),
            warningIcon.heightAnchor.constraint(equalToConstant: 16),
            warningStack.leadingAnchor.constraint(equalTo: warningRow.leadingAnchor),
            warningStack.trailingAnchor.constraint(equalTo: warningRow.trailingAnchor),
            warningStack.topAnchor.constraint(equalTo: warningRow.topAnchor),
            warningStack.bottomAnchor.constraint(equalTo: warningRow.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(link: AskLink?, colors: ComposerThemeColors) {
        guard let link else { return }
        hostLabel.text = link.host
        hostLabel.font = AskStyle.linkHost
        hostLabel.textColor = AskStyle.text(colors)
        hostLabel.accessibilityLabel = "Host: \(link.host)"

        addressLabel.text = link.address
        addressLabel.font = AskStyle.linkAddress
        addressLabel.textColor = AskStyle.quiet(colors)
        addressLabel.accessibilityLabel = "Address: \(link.address)"

        warningRow.setHiddenIfChanged(link.warning == nil)
        guard let warning = link.warning else { return }
        warningIcon.tintColor = AskStyle.trouble(colors)
        warningLabel.text = warning
        warningLabel.font = AskStyle.linkWarning
        warningLabel.textColor = AskStyle.trouble(colors)
    }
}
