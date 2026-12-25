import UIKit

extension AISharingConsent.Recipient {
    /// The model provider a send would reach: `modelId`'s provider, or with no model the
    /// server's default from its catalog. Nil when that names no single provider.
    static func modelProvider(modelId: String?, catalog: [ModelInfo]) -> Self? {
        modelProvider(
            modelId: modelId,
            catalog: catalog.map {
                AISharingConsent.CatalogModel(
                    id: $0.id,
                    provider: $0.provider,
                    providerName: $0.providerName,
                    isDefault: $0.isDefault,
                    isLocal: $0.authKind == "local",
                    destination: $0.destination.map {
                        AISharingConsent.Destination(kind: $0.kind.rawValue, name: $0.name, forwardsTo: $0.forwardsTo?.rawValue)
                    },
                    endpointHost: $0.endpointHost
                )
            }
        )
    }

    /// A voice feature's backend, from the server's `voiceBackends`.
    static func voice(_ kind: Kind, backends: [ServerInfo.VoiceBackend]?) -> Self {
        voice(kind, target: backends?.first { $0.feature == kind.rawValue }?.target)
    }
}

/// Asks, in the app, for every AI recipient this device has not allowed on the server, one
/// sheet at a time. The send paths that can show UI call this before anything leaves the
/// device; Not Now, a swipe down, or no screen to show it on sends nothing, and the caller
/// keeps the draft.
@MainActor
enum AISharingConsentPrompt {
    /// True once every recipient is allowed (asking for the ones that are not); false when the
    /// person declined, or a provider cannot be named (then an alert says why).
    /// `screen` is the screen that asked; nil uses the front-most window.
    static func request(
        _ recipients: [AISharingConsent.Recipient?],
        serverId: String,
        from screen: UIViewController?,
        consent: AISharingConsent = .device
    ) async -> Bool {
        while true {
            switch consent.decide(recipients, serverId: serverId, canAsk: true) {
            case .send:
                return true
            case .refuse(let message):
                showRefusal(message, on: screen)
                return false
            case .ask(let recipient):
                guard await answer(about: consent.asked(recipient, serverId: serverId), from: screen) == true else { return false }
                consent.grant(recipient, serverId: serverId)
            }
        }
    }

    /// The sheet's answer, or nil with no screen to show it on.
    static func answer(about recipient: AISharingConsent.Recipient, from screen: UIViewController?) async -> Bool? {
        guard let presenter = (screen ?? frontController()).map(Router.topPresenter(from:)) else { return nil }
        return await AISharingConsentSheetViewController.ask(about: recipient, from: presenter)
    }

    static func showRefusal(_ message: String, on screen: UIViewController?) {
        (screen ?? frontController())?.errorAlerts.show(title: String(localized: "Not Sent"), message: message)
    }

    /// The foreground window's front-most controller, for an owner with no screen of its own
    /// (dictation's voice manager). A window over the app's own (a pairing wait, App Lock's cover) goes
    /// away with what it shows, and a question on it would go unanswered: it waits on the app's window.
    private static func frontController() -> UIViewController? {
        guard let front = frontWindow else { return nil }
        let own = front.windowLevel == .normal
            ? front
            : front.windowScene?.windows.first { !$0.isHidden && $0.windowLevel == .normal }
        return own?.rootViewController.map(Router.topPresenter(from:))
    }

    private static var frontWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    /// Returns once a question can be seen and answered: the app is in front, and its own window has the
    /// keys, not the cover App Lock lays over it.
    static func waitForScreen() async {
        while frontWindow?.windowLevel != .normal {
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
        }
    }
}

/// The disclosure and the choice: who gets the content, what is sent, and how the paired server
/// sends it under that service's terms. Allow, Not Now, or Privacy Policy (which, like the push
/// disclosure's, closes without allowing and opens the policy).
@MainActor
final class AISharingConsentSheetViewController: UIViewController, UIAdaptivePresentationControllerDelegate {
    enum Copy {
        static func title(for recipient: AISharingConsent.Recipient) -> String {
            switch recipient.kind {
            case .modelProvider where recipient.isSideModel:
                String(localized: "Use \(recipient.name) for Titles and Suggestions?")
            case .modelProvider:
                String(localized: "Send to \(recipient.name)?")
            case .dictation:
                String(localized: "Dictate Through Your Server?")
            case .liveVoice:
                String(localized: "Start Live Voice?")
            case .speech:
                String(localized: "Read Aloud Through Your Server?")
            case .dictationServer:
                String(localized: "Dictate Through \(recipient.name)?")
            }
        }

        static func message(for recipient: AISharingConsent.Recipient) -> String {
            let name = recipient.name
            switch recipient.kind {
            case .modelProvider:
                return modelProviderMessage(recipient, name: name)
            case .dictation:
                let settings = String(localized: "Oppi asks once for each service on each server. You can withdraw this in Settings > Privacy & Security.")
                return voiceMessage(
                    recipient,
                    what: String(localized: "While you dictate, Oppi streams your voice to your server, which sends it to \(name) to turn it into text.")
                ) + "\n\n" + settings
            case .liveVoice:
                let settings = String(localized: "Oppi asks once for each service on each server. You can withdraw this in Settings > Privacy & Security.")
                return voiceMessage(
                    recipient,
                    what: String(localized: "During a Live Voice call, Oppi streams your voice to your server, which sends it to \(name). What you say becomes messages to your agent, and the agent's spoken replies go back through it.")
                ) + "\n\n" + settings
            case .speech:
                let settings = String(localized: "Oppi asks once for each service on each server. You can withdraw this in Settings > Privacy & Security.")
                return voiceMessage(
                    recipient,
                    what: String(localized: "When you have a message read aloud, your server sends its text to \(name) to turn it into speech.")
                ) + "\n\n" + settings
            case .dictationServer:
                return String(localized: """
                While you dictate, Oppi streams your voice to \(name), the dictation server you set up, to turn it into text. It also gets the names and terms in your Words list, so it can spell them.

                It may be your own computer or a company's service. A company handles the audio and the words under its terms and privacy policy.
                """) + "\n\n" + String(localized: "Oppi asks once for each dictation server. You can withdraw this in Settings > Privacy & Security.")
            }
        }

        /// Resolves the target name and forwarding flag from structured `destination` data
        /// without parsing server text or branching on provider names.
        private static func destinationTarget(
            for recipient: AISharingConsent.Recipient,
            fallbackName: String,
            allowHostName: Bool
        ) -> (name: String, forwardsToModelHost: Bool) {
            let dest = recipient.destination?.normalized
            // Only trust a `kind == "host"` name when `authKind == "local"` (`allowHostName`).
            let usableDest = (dest?.kind == "host" && !allowHostName) ? nil : dest
            let targetName = usableDest?.name ?? fallbackName
            return (targetName, usableDest?.forwardsToModelHost == true)
        }

        /// What the person allows is this host, so the sheet names it.
        private static func hostSuffix(_ recipient: AISharingConsent.Recipient, besides name: String) -> String {
            let hosts = recipient.hosts.filter {
                $0 != AISharingConsent.Recipient.serverComputer && $0.caseInsensitiveCompare(name) != .orderedSame
            }
            return hosts.isEmpty ? "" : " (\(hosts.joined(separator: ", ")))"
        }

        /// What changed since the person allowed this provider; the title alone names one they know.
        private static func movedMessage(_ recipient: AISharingConsent.Recipient) -> String? {
            let own = AISharingConsent.Recipient.serverComputer
            // Only a known address may be called the server's own computer.
            guard !recipient.movedFrom.isEmpty,
                  recipient.isOnServerComputer || !recipient.hosts.contains(own) else { return nil }
            let now = recipient.hosts == [own]
                ? String(localized: "\(recipient.name) now runs on your server's computer.")
                : String(localized: "\(recipient.name) now uses a new address, \(recipient.hosts.formatted(.list(type: .and))).")
            let before = recipient.movedFrom.filter { $0 != own }
            return now + " " + (before.isEmpty
                ? String(localized: "It ran on your server's computer when you allowed it.")
                : String(localized: "You allowed \(before.formatted(.list(type: .and))) before."))
        }

        private static func modelProviderMessage(
            _ recipient: AISharingConsent.Recipient,
            name: String
        ) -> String {
            let dest = recipient.destination?.normalized
            let target = destinationTarget(
                for: recipient,
                fallbackName: name,
                allowHostName: recipient.isOnServerComputer
            )
            let forwardSentence = target.forwardsToModelHost
                ? " " + String(localized: "\(target.name) passes it to the company that runs the model you pick.")
                : ""

            if recipient.isSideModel {
                // Another host asks again, so "once" is not true of it.
                let settings = String(localized: "You can withdraw this in Settings > Privacy & Security.")
                return String(localized: "Your server is set to use \(name)\(hostSuffix(recipient, besides: target.name)) for chat titles and suggestions. It gets the messages they are made from. Allow also covers chats that use \(name). With Not Now, the chat\u{2019}s own provider makes them if it can.") + "\n\n" + settings
            }
            let moved = movedMessage(recipient)
            let opening = moved.map { $0 + "\n\n" } ?? ""
            // A provider that moved asks again, so "once" is not true of it.
            let settings = moved == nil
                ? String(localized: "Oppi asks once for each service on each server. You can withdraw this in Settings > Privacy & Security.")
                : String(localized: "You can withdraw this in Settings > Privacy & Security.")
            if recipient.isOnServerComputer {
                let localTarget: String = if let dest,
                                             dest.kind != "host",
                                             dest.name.caseInsensitiveCompare(name) != .orderedSame {
                    "\(name) (\(target.name))"
                } else {
                    name
                }
                return opening + String(localized: """
                Your server sends what you give this session to \(localTarget) to get the model's replies. That includes your prompts, the conversation so far, files and photos you attach, things you send to a chat (such as a board with its picture), and tool results.

                \(name) runs on the same computer as your server, not at a third party.
                """) + "\n\n" + settings
            }
            let targetAndHost = target.name + hostSuffix(recipient, besides: target.name)
            // Whoever runs a new address gets the content, so its terms are not known.
            let account = moved == nil
                ? String(localized: "Your server uses its own \(name) account, and \(target.name) handles this content under its terms and privacy policy.")
                : String(localized: "Your server uses its own \(name) account.")
            return opening + String(localized: """
            Your server sends what you give this session to \(targetAndHost), a third-party AI model provider, to get the model's replies.\(forwardSentence) That includes your prompts, the conversation so far, files and photos you attach, things you send to a chat (such as a board with its picture), and tool results.
            """) + "\n\n" + account + "\n\n" + settings
        }

        private static func voiceMessage(_ recipient: AISharingConsent.Recipient, what: String) -> String {
            if recipient.isOnServerComputer {
                return what + " " + String(localized: "That service is not at a third party.")
            }
            if recipient.kind == .speech {
                return what + " " + (recipient.id == "server"
                    ? String(localized: "Your server's voice settings decide where the text goes, which can be a third-party AI service.")
                    : String(localized: "\(recipient.name) handles the text under its terms and privacy policy."))
            }
            if recipient.id == "server" {
                return what + " " + String(localized: "Your server's voice settings decide where the audio goes, which can be a third-party AI service.")
            }
            return what + " " + String(localized: "\(recipient.name) handles the audio under its terms and privacy policy.")
        }
    }

    static let contentDetentIdentifier = UISheetPresentationController.Detent.Identifier("aiConsent.content")

    private static let scrollTopPadding: CGFloat = 24
    private static let contentButtonsSpacing: CGFloat = 16
    private static let buttonsBottomPadding: CGFloat = 12

    private let recipient: AISharingConsent.Recipient
    private var answer: CheckedContinuation<Bool, Never>?
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let buttonsStack = UIStackView()
    private var lastMeasuredWidth: CGFloat = 0

    /// Presents the sheet and returns the answer: true only for Allow.
    static func ask(
        about recipient: AISharingConsent.Recipient,
        from presenter: UIViewController
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let sheet = AISharingConsentSheetViewController(recipient: recipient, answer: continuation)
            sheet.modalPresentationStyle = .pageSheet
            if let controller = sheet.sheetPresentationController {
                let contentDetent = UISheetPresentationController.Detent.custom(
                    identifier: Self.contentDetentIdentifier
                ) { [weak sheet, weak presenter] context in
                    guard let sheet else { return context.maximumDetentValue }
                    let width = sheet.view.bounds.width > 0
                        ? sheet.view.bounds.width
                        : (presenter?.view.bounds.width ?? 393)
                    let needed = sheet.preferredSheetHeight(forWidth: width)
                    return min(needed, context.maximumDetentValue)
                }
                controller.detents = [contentDetent, .large()]
                controller.selectedDetentIdentifier = Self.contentDetentIdentifier
                controller.prefersGrabberVisible = true
            }
            sheet.presentationController?.delegate = sheet
            // A page sheet leaves the first responder alone: a composer that asked would keep
            // its keyboard, which sits over the sheet, hides Allow and takes its taps.
            presenter.view.window?.endEditing(true)
            presenter.present(sheet, animated: true)
        }
    }

    private init(
        recipient: AISharingConsent.Recipient,
        answer: CheckedContinuation<Bool, Never>
    ) {
        self.recipient = recipient
        self.answer = answer
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The sheet height (excluding bottom safe area) needed so the entire disclosure fits above Allow.
    func preferredSheetHeight(forWidth width: CGFloat) -> CGFloat {
        loadViewIfNeeded()
        let currentMargins = view.directionalLayoutMargins.leading + view.directionalLayoutMargins.trailing
        let horizontalMargins = view.window != nil ? currentMargins : max(currentMargins, 40)
        let contentWidth = max(width - horizontalMargins, 200)
        let targetSize = CGSize(width: contentWidth, height: UIView.layoutFittingCompressedSize.height)
        let contentHeight = contentStack.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        let buttonsHeight = buttonsStack.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        let topInset = view.window != nil ? view.safeAreaInsets.top : 0
        return ceil(
            topInset
                + Self.scrollTopPadding
                + contentHeight
                + Self.contentButtonsSpacing
                + buttonsHeight
                + Self.buttonsBottomPadding
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let palette = ThemeRuntimeState.currentPalette()
        view.backgroundColor = palette.ui.bg
        view.accessibilityIdentifier = "aiConsent.sheet"

        let image: UIImage? = switch recipient.kind {
        case .modelProvider: UIImage(systemName: "hand.raised")
        case .dictation, .liveVoice, .speech, .dictationServer: UIImage(systemName: "waveform")
        }
        let icon = UIImageView(image: image)
        icon.tintColor = palette.ui.blue
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .largeTitle)
        icon.contentMode = .scaleAspectFit

        let titleLabel = UILabel()
        titleLabel.text = Copy.title(for: recipient)
        titleLabel.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .bold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = palette.ui.fg
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header
        titleLabel.accessibilityIdentifier = "aiConsent.title"

        let messageLabel = UILabel()
        messageLabel.text = Copy.message(for: recipient)
        messageLabel.font = .preferredFont(forTextStyle: .body)
        messageLabel.adjustsFontForContentSizeCategory = true
        messageLabel.textColor = palette.ui.fg
        messageLabel.numberOfLines = 0
        messageLabel.accessibilityIdentifier = "aiConsent.message"

        var allowConfig = UIButton.Configuration.filled()
        allowConfig.title = String(localized: "Allow")
        allowConfig.baseBackgroundColor = palette.ui.blue
        allowConfig.buttonSize = .large
        let allow = UIButton(configuration: allowConfig, primaryAction: UIAction { [weak self] _ in
            self?.finish(true)
        })
        allow.accessibilityIdentifier = "aiConsent.allow"

        var notNowConfig = UIButton.Configuration.plain()
        notNowConfig.title = String(localized: "Not Now")
        notNowConfig.baseForegroundColor = palette.ui.blue
        notNowConfig.buttonSize = .large
        let notNow = UIButton(configuration: notNowConfig, primaryAction: UIAction { [weak self] _ in
            self?.finish(false)
        })
        notNow.accessibilityIdentifier = "aiConsent.notNow"

        var policyConfig = UIButton.Configuration.plain()
        policyConfig.title = String(localized: "Privacy Policy")
        policyConfig.baseForegroundColor = palette.ui.comment
        let policy = UIButton(configuration: policyConfig, primaryAction: UIAction { [weak self] _ in
            self?.finish(false)
            AppDelegate.opener?.follow(.webLink(AppSupportLinks.privacyPolicyURL))
        })
        policy.accessibilityIdentifier = "aiConsent.privacyPolicy"

        for arranged in [icon, titleLabel, messageLabel] as [UIView] {
            contentStack.addArrangedSubview(arranged)
        }
        contentStack.axis = .vertical
        contentStack.spacing = 14
        contentStack.setCustomSpacing(8, after: icon)

        for arranged in [allow, notNow, policy] as [UIView] {
            buttonsStack.addArrangedSubview(arranged)
        }
        buttonsStack.axis = .vertical
        buttonsStack.spacing = 4

        scrollView.alwaysBounceVertical = false
        for subview in [scrollView, buttonsStack] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        let margins = view.layoutMarginsGuide
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Self.scrollTopPadding),
            scrollView.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: buttonsStack.topAnchor, constant: -Self.contentButtonsSpacing),
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor),
            buttonsStack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            buttonsStack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            buttonsStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.buttonsBottomPadding),
        ])

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.sheetPresentationController?.invalidateDetents()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        guard width > 0, abs(width - lastMeasuredWidth) > 0.5 else { return }
        lastMeasuredWidth = width
        sheetPresentationController?.invalidateDetents()
    }

    /// A swipe down is Not Now.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        resolve(false)
    }

    private func finish(_ allowed: Bool) {
        resolve(allowed)
        dismiss(animated: true)
    }

    private func resolve(_ allowed: Bool) {
        answer?.resume(returning: allowed)
        answer = nil
    }
}
