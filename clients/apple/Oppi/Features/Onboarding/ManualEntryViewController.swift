import UIKit

/// What manual entry accepts: Pi Roam's link, and everything `oppi pair` prints.
enum ManualPairingEntry {
    /// A pasted pairing link (`oppi://connect…`), a QR payload, or the whole
    /// `oppi pair --json` output, whose `inviteURL` is the link.
    static func credentials(fromPasted text: String) -> ServerCredentials? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let credentials = ServerCredentials.decodeInviteURLString(trimmed)
            ?? ServerCredentials.decodeInvitePayload(trimmed) {
            return credentials
        }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = object["inviteURL"] as? String else { return nil }
        return ServerCredentials.decodeInviteURLString(link)
    }
}

/// Answers `POST /pair/code`: the signed invite a valid code stands for.
protocol PairingCodeClaimAPI: Sendable {
    func claimPairingCode(_ code: String) async throws -> String
}

extension APIClient: PairingCodeClaimAPI {}

/// A server address and pairing code, typed by hand. The server trades the
/// code for its signed invite, which then pairs like a pasted link.
enum PairingCodeEntry {
    enum Address: Equatable {
        /// Nothing to check yet: empty, or a scheme with no host after it.
        case incomplete
        /// The server's `https://host[:port]`.
        case server(URL)
        /// An `http://` address: pairing needs HTTPS.
        case insecure
        case invalid
    }

    enum Code: Equatable {
        case incomplete
        /// The 12 Crockford base32 characters, uppercase, without separators.
        case valid(String)
        case invalid
    }

    static let codeLength = 12
    private static let crockford = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func address(_ text: String) -> Address {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .incomplete }
        let candidate: String
        if let separator = trimmed.range(of: "://") {
            switch trimmed[..<separator.lowerBound].lowercased() {
            case "https": candidate = trimmed
            case "http": return .insecure
            default: return .invalid
            }
        } else {
            candidate = "https://" + trimmed
        }
        guard var components = URLComponents(string: candidate) else { return .invalid }
        guard let host = components.host, !host.isEmpty else {
            return components.port == nil && components.path.isEmpty ? .incomplete : .invalid
        }
        guard components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              components.port.map({ (1...65535).contains($0) }) ?? true else { return .invalid }
        components.scheme = "https"
        components.path = ""
        return components.url.map(Address.server) ?? .invalid
    }

    /// Any case, with spaces or dashes; O reads as 0, and I and L as 1.
    static func code(_ text: String) -> Code {
        var normalized = ""
        for character in text.uppercased() where character != "-" && !character.isWhitespace {
            switch character {
            case "O": normalized.append("0")
            case "I", "L": normalized.append("1")
            default:
                guard crockford.contains(character) else { return .invalid }
                normalized.append(character)
            }
        }
        if normalized.count == codeLength { return .valid(normalized) }
        return normalized.count < codeLength ? .incomplete : .invalid
    }

    static let invalidCodeFailure = InviteBootstrapError(
        message: String(localized: "That code isn’t valid. Check it, or ask for a new one."),
        recovery: .newCode
    )

    static let tooManyTriesFailure = InviteBootstrapError(
        message: String(localized: "Too many tries. Wait a minute and try again."),
        recovery: .retry
    )

    /// Any other 404: a server from before pairing codes has no such route.
    static let unsupportedFailure = InviteBootstrapError(
        message: String(localized: "This server doesn’t support pairing codes yet. Update Oppi on the server, or use a pairing link."),
        recovery: .serverSetup
    )

    /// The invite names another server than the typed address: pairing would
    /// trust a server the person did not name. `address` is what
    /// `oppi pair --code` prints to type: the invite's host, and its port
    /// unless 443.
    static func otherServerFailure(address: String) -> InviteBootstrapError {
        InviteBootstrapError(
            message: String(localized: "This code is for \(address). Type \(address) as the address, or use the pairing link."),
            recovery: .retry
        )
    }

    /// Trades `code` for the server's invite and decodes it as the
    /// `invite` of an `oppi://connect` link, for the usual bootstrap.
    @MainActor
    static func claim(code: String, at server: URL, using api: any PairingCodeClaimAPI) async throws -> ServerCredentials {
        let invite: String
        do {
            invite = try await api.claimPairingCode(code)
        } catch {
            throw failure(for: error, host: server.host ?? server.absoluteString)
        }
        var link = URLComponents()
        link.scheme = "oppi"
        link.host = "connect"
        link.queryItems = [URLQueryItem(name: "v", value: "3"), URLQueryItem(name: "invite", value: invite)]
        guard let url = link.url, let credentials = ServerCredentials.decodeInviteURL(url) else {
            throw InviteBootstrapService.invalidResponseFailure
        }
        guard credentials.host.caseInsensitiveCompare(server.host ?? "") == .orderedSame,
              credentials.port == server.port ?? 443 else {
            throw otherServerFailure(
                address: credentials.port == 443 ? credentials.host : "\(credentials.host):\(credentials.port)"
            )
        }
        return credentials
    }

    @MainActor
    static func failure(for error: Error, host: String) -> InviteBootstrapError {
        switch error as? APIError {
        case .server(404, "invalid_code"), .codedServer(404, _, "invalid_code"):
            return invalidCodeFailure
        case .server(429, _), .codedServer(429, _, _):
            return tooManyTriesFailure
        case .server(404, _), .codedServer(404, _, _):
            return unsupportedFailure
        default:
            return InviteBootstrapService.pairingFailure(for: error, host: host)
        }
    }
}

/// Pairs from a server address and pairing code, or from Pi Roam's link or what
/// `oppi pair` printed, pasted into one field: a switch at the top shows one method at a
/// time. Either way the server's signed invite carries its identity.
/// Presented in a navigation sheet; Connect hands the credentials back.
@MainActor
final class ManualEntryViewController: ListScreenController<ManualEntryViewController.Section, ManualEntryViewController.Item> {
    enum Section: Hashable, Sendable { case method, code, link }
    enum Item: Hashable, Sendable { case method, address, code, codeProblem, link, invalidLink }

    /// The method the switch shows, by segment. Connect and Return act on it alone.
    enum Method: Int { case code, link }

    private let deviceModel: String
    private let onConnect: (ManualEntryViewController, ServerCredentials) -> Void
    private var addressText = ""
    private var codeText = ""
    private var linkText = ""
    private var method: Method
    private var claimTask: Task<Void, Never>?
    /// Why the last claim failed, until either field changes.
    private var claimProblem: String?
    private var connectItem: UIBarButtonItem?
    private lazy var claimingItem: UIBarButtonItem = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.accessibilityIdentifier = "onboarding.manual.claiming"
        return UIBarButtonItem(customView: spinner)
    }()

    init(
        deviceModel: String,
        initialAddress: String = "",
        initialMethod: Method = .code,
        onConnect: @escaping (ManualEntryViewController, ServerCredentials) -> Void
    ) {
        self.deviceModel = deviceModel
        self.onConnect = onConnect
        self.addressText = initialAddress
        self.method = initialMethod
        super.init(
            title: String(localized: "Connect Manually"),
            listIdentifier: "onboarding.manual.list",
            headers: true,
            footers: true,
            dismissesKeyboardOnDrag: true
        )
    }

    /// Only a signed code can pair (`InviteBootstrapService` refuses the rest),
    /// so an unsigned one is flagged here instead of after Connect.
    private var credentials: ServerCredentials? {
        ManualPairingEntry.credentials(fromPasted: linkText)
            .flatMap { $0.normalizedServerFingerprint == nil ? nil : $0 }
    }

    /// Why the pasted text cannot pair, or nil while it is empty or usable.
    private var linkProblem: String? {
        guard !linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, credentials == nil else {
            return nil
        }
        return ManualPairingEntry.credentials(fromPasted: linkText) == nil
            ? String(localized: "This is not an Oppi pairing link.")
            : OnboardingPairingFailure.message(for: .unsigned)
    }

    private var codeRequest: (server: URL, code: String)? {
        guard case .server(let server) = PairingCodeEntry.address(addressText),
              case .valid(let code) = PairingCodeEntry.code(codeText) else { return nil }
        return (server, code)
    }

    /// Why the address or code cannot pair, or nil while they are usable or unfinished.
    private var codeProblem: String? {
        if let claimProblem { return claimProblem }
        switch PairingCodeEntry.address(addressText) {
        case .insecure: return String(localized: "Pairing needs a secure connection. Use an https:// address.")
        case .invalid: return String(localized: "This is not a server address.")
        case .incomplete, .server: break
        }
        if PairingCodeEntry.code(codeText) == .invalid {
            return String(localized: "A pairing code has 12 letters and digits, like XXXX-XXXX-XXXX.")
        }
        return nil
    }

    private var canConnect: Bool {
        switch method {
        case .code: codeRequest != nil
        case .link: credentials != nil
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .cancel,
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                claimTask?.cancel()
                Router.finish(self)
            }
        )
        let connect = UIBarButtonItem(
            title: String(localized: "Connect"),
            primaryAction: UIAction { [weak self] _ in self?.connect() }
        )
        connect.style = .prominent
        connect.accessibilityIdentifier = "onboarding.manual.connect"
        navigationItem.rightBarButtonItem = connect
        connectItem = connect
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        let entry = switch method {
        case .code:
            ListSection<Section, Item>(
                .code,
                header: String(localized: "Server and Code"),
                footer: String(localized: "Oppi server: type its HTTPS address and the 12-character code from oppi pair --code.\n\nPi Roam: scan its code. If you can’t, choose Link here."),
                items: codeProblem == nil ? [.address, .code] : [.address, .code, .codeProblem]
            )
        case .link:
            ListSection<Section, Item>(
                .link,
                header: String(localized: "Pairing Link"),
                footer: linkFooterText,
                items: linkProblem == nil ? [.link] : [.link, .invalidLink]
            )
        }
        return [ListSection(.method, items: [.method]), entry]
    }

    override func showsHeader(for section: Section) -> Bool { section != .method }

    /// The fields are keyed by what they draw — nothing — so a pass that adds a
    /// notice, rewrites it, or repaints the theme leaves them alone: they
    /// keep focus, text, and selection. A notice is keyed by its words, so it
    /// rewrites while it stays (not a link, then unsigned).
    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .method: AnyHashable(method)
        case .address, .code, .link: AnyHashable(0)
        case .codeProblem: AnyHashable(codeProblem)
        case .invalidLink: AnyHashable(linkProblem)
        }
    }

    private lazy var fieldRow = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, item in
        self?.configureField(cell, item: item)
    }

    private lazy var methodRow = UICollectionView.CellRegistration<ManualEntryMethodCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(selected: method) { [weak self] in self?.show($0) }
    }

    override func prepareRegistrations() {
        _ = fieldRow
        _ = methodRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .method:
            collectionView.dequeueConfiguredReusableCell(using: methodRow, for: indexPath, item: item)
        case .address, .code, .link:
            collectionView.dequeueConfiguredReusableCell(using: fieldRow, for: indexPath, item: item)
        case .codeProblem, .invalidLink:
            super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        let problem: String?
        switch item {
        case .method, .address, .code, .link: return
        case .codeProblem:
            problem = codeProblem
            cell.accessibilityIdentifier = "onboarding.manual.codeProblem"
        case .invalidLink:
            problem = linkProblem
            cell.accessibilityIdentifier = "onboarding.manual.invalidLink"
        }
        var content = content(.plain)
        content.text = problem
        content.textProperties.color = ThemeRuntimeState.currentThemeID().palette.ui.red
        content.textProperties.font = .scaled(.footnote)
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
    }

    override func updateProperties() {
        super.updateProperties()
        connectItem?.isEnabled = canConnect
        navigationItem.rightBarButtonItem = claimTask == nil ? connectItem : claimingItem
        // While the code is out, only Cancel closes the sheet, so it also stops the claim.
        isModalInPresentation = claimTask != nil
    }

    private var linkFooterText: String {
        String(localized: "Pi Roam: under Settings, Oppi, make a code, then choose Can’t scan? to copy its link. It works once, for ten minutes.\n\nOppi server: run oppi pair and paste the oppi://connect link, or the whole output of oppi pair --json. It works once and expires after 90 seconds unless you set --ttl.\n\nAway from the computer’s network, this \(deviceModel) reaches it only through Tailscale or a public HTTPS address.")
    }

    private func configureField(_ cell: SSHTerminalTextFieldCell, item: Item) {
        let color = SettingsStyle.current.title
        switch item {
        case .address:
            cell.configure(
                text: addressText,
                placeholder: "example.com",
                identifier: "onboarding.manual.address",
                label: String(localized: "Address"),
                keyboard: .URL,
                contentType: .URL,
                textColor: color,
                labelColor: color,
                returnKey: .next,
                onReturn: { [weak self] in self?.focusCodeField() },
                onChange: { [weak self] in self?.edit(\.addressText, $0) }
            )
            cell.textField.accessibilityLabel = String(localized: "Server Address")
        case .code:
            cell.configure(
                text: codeText,
                placeholder: "XXXX-XXXX-XXXX",
                identifier: "onboarding.manual.code",
                label: String(localized: "Code"),
                keyboard: .asciiCapable,
                autocapitalization: .allCharacters,
                monospaced: true,
                textColor: color,
                labelColor: color,
                returnKey: .go,
                onReturn: { [weak self] in self?.connect() },
                onChange: { [weak self] in self?.edit(\.codeText, $0) }
            )
            cell.textField.accessibilityLabel = String(localized: "Pairing Code")
        case .link:
            cell.configure(
                text: linkText,
                placeholder: "oppi://connect?…",
                identifier: "onboarding.manual.link",
                keyboard: .URL,
                textColor: color,
                returnKey: .go,
                onReturn: { [weak self] in self?.connect() },
                onChange: { [weak self] in self?.edit(\.linkText, $0) }
            )
            cell.textField.accessibilityLabel = String(localized: "Pairing Link")
        case .method, .codeProblem, .invalidLink:
            break
        }
    }

    /// Shows `method`'s section; each method keeps what was typed into it.
    private func show(_ method: Method) {
        guard method != self.method else { return }
        self.method = method
        setNeedsUpdateProperties()
    }

    private func edit(_ field: ReferenceWritableKeyPath<ManualEntryViewController, String>, _ text: String) {
        self[keyPath: field] = text
        if field != \.linkText { claimProblem = nil }
        setNeedsUpdateProperties()
    }

    private func focusCodeField() {
        guard let indexPath = indexPath(for: .code),
              let cell = collectionView.cellForItem(at: indexPath) as? SSHTerminalTextFieldCell else { return }
        cell.textField.becomeFirstResponder()
    }

    private func connect() {
        guard claimTask == nil, canConnect else { return }
        view.endEditing(true)
        switch method {
        case .link:
            guard let credentials else { return }
            onConnect(self, credentials)
        case .code:
            guard let (server, code) = codeRequest else { return }
            claim(code: code, at: server)
        }
    }

    /// The server is reached through the system's certificate trust: the person
    /// typed its name, and no pin exists until its invite arrives.
    private func claim(code: String, at server: URL) {
        claimProblem = nil
        claimTask = Task { [weak self] in
            let api = APIClient(baseURL: server, token: "", followsRedirects: false)
            do {
                let credentials = try await PairingCodeEntry.claim(code: code, at: server, using: api)
                guard let self, !Task.isCancelled else { return }
                claimTask = nil
                setNeedsUpdateProperties()
                onConnect(self, credentials)
            } catch {
                guard let self, !Task.isCancelled else { return }
                claimTask = nil
                claimProblem = (error as? InviteBootstrapError)?.message ?? error.localizedDescription
                setNeedsUpdateProperties()
            }
        }
        setNeedsUpdateProperties()
    }
}

/// Manual entry's first row: the Code / Link switch, on the page's background.
private final class ManualEntryMethodCell: UICollectionViewListCell {
    private let control = UISegmentedControl(items: [String(localized: "Code"), String(localized: "Link")])
    private var onChange: ((ManualEntryViewController.Method) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Its own handler keeps the kit from painting a card behind the switch.
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        control.accessibilityIdentifier = "onboarding.manual.method"
        control.translatesAutoresizingMaskIntoConstraints = false
        control.addAction(UIAction { [weak self] _ in
            guard let self, let method = ManualEntryViewController.Method(rawValue: control.selectedSegmentIndex) else { return }
            onChange?(method)
        }, for: .valueChanged)
        contentView.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            control.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            control.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(selected method: ManualEntryViewController.Method, onChange: @escaping (ManualEntryViewController.Method) -> Void) {
        control.selectedSegmentIndex = method.rawValue
        self.onChange = onChange
    }
}
