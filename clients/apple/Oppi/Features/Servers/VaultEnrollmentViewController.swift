import UIKit

/// Phone approver enrollment sheet (iOS and iPadOS only; never presented on Mac Catalyst).
///
/// Fetches the broker's X-Wing public key `B'`, generates a brand-new Secure Enclave P-256 key
/// `P` (biometryCurrentSet, WhenPasscodeSetThisDeviceOnly, app-private), submits `P` as a
/// 10-minute enrollment candidate, and displays the 80-bit Crockford enrollment code plus the
/// exact `sudo` command to run from a separate macOS admin account.
@MainActor
final class VaultEnrollmentViewController: ListScreenController<VaultEnrollmentViewController.Section, VaultEnrollmentViewController.Item> {
    enum Section: Hashable, Sendable {
        case requirements, adminAccount, enrollment, code, confirm, confirmed, finish, error
    }

    enum Item: Hashable, Sendable {
        case requirement(Int)
        case adminAccountNote
        case generate
        case code
        case command
        case copyCommand
        case expectedApproverId
        case confirmEnrolled
        case confirmedStatus
        case done
        case error
    }

    static let deviceRequirements: [String] = [
        String(localized: "Turn off Developer Mode on this device."),
        String(localized: "Remove any development trust for the server Mac."),
        String(localized: "Install Oppi from TestFlight or the App Store, not a local development build."),
    ]

    static let adminAccountGuidance = String(
        localized: "Run the sudo command below from a separate macOS administrator account (Fast User Switching) that your normal user cannot edit. Never run it inside your normal shell, tmux, or screen."
    )

    private let serverId: String
    private let api: APIClient
    private let keyStore: VaultApproverKeyStore
    private let root: AppRootEnvironment
    private let onComplete: () -> Void

    private var isGenerating = false {
        didSet { setNeedsUpdateProperties() }
    }
    private var candidate: VaultEnrollmentCandidate? {
        didSet { setNeedsUpdateProperties() }
    }
    private var confirmedApproverId: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var copiedCommand = false {
        didSet { setNeedsUpdateProperties() }
    }
    private var errorMessage: String? {
        didSet { setNeedsUpdateProperties() }
    }

    private lazy var cancelItem = UIBarButtonItem(
        systemItem: .cancel,
        primaryAction: UIAction { [weak self] _ in
            self?.cancelEnrollment()
        }
    )
    private lazy var doneItem = UIBarButtonItem(
        systemItem: .done,
        primaryAction: UIAction { [weak self] _ in
            self?.finishEnrollment()
        }
    )

    init(
        serverId: String,
        api: APIClient,
        keyStore: VaultApproverKeyStore = .shared,
        root: AppRootEnvironment,
        onComplete: @escaping () -> Void
    ) {
        self.serverId = serverId
        self.api = api
        self.keyStore = keyStore
        self.root = root
        self.onComplete = onComplete
        self.candidate = keyStore.pendingEnrollmentCandidate(forServerId: serverId)
        super.init(
            title: String(localized: "Enroll Approver"),
            listIdentifier: "server.modelProviders.vault.enrollment",
            headers: true,
            footers: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = cancelItem
    }

    override func updateProperties() {
        isModalInPresentation = isGenerating || candidate != nil
        if confirmedApproverId != nil {
            if navigationItem.leftBarButtonItem != nil {
                navigationItem.leftBarButtonItem = nil
            }
            if navigationItem.rightBarButtonItem !== doneItem {
                navigationItem.rightBarButtonItem = doneItem
            }
        } else {
            if navigationItem.leftBarButtonItem !== cancelItem {
                navigationItem.leftBarButtonItem = cancelItem
            }
            if navigationItem.rightBarButtonItem != nil {
                navigationItem.rightBarButtonItem = nil
            }
        }
        super.updateProperties()
    }

    // MARK: - List

    override func sections() -> [ListSection<Section, Item>] {
        if confirmedApproverId != nil {
            return [
                ListSection(
                    .confirmed,
                    header: String(localized: "Approver Enrolled"),
                    footer: String(
                        localized: "Use Face ID on this device to approve vault changes and seal API keys."
                    ),
                    items: [.confirmedStatus]
                ),
                ListSection(.finish, items: [.done]),
            ]
        }

        var result: [ListSection<Section, Item>] = [
            ListSection(
                .requirements,
                header: String(localized: "Approver Device Requirements"),
                items: Self.deviceRequirements.indices.map(Item.requirement)
            ),
            ListSection(
                .adminAccount,
                header: String(localized: "Run sudo from a Separate Admin Account"),
                items: [.adminAccountNote]
            ),
        ]

        let enrollmentSection = ListSection<Section, Item>(
            .enrollment,
            footer: String(
                localized: "Starting enrollment always creates a new Secure Enclave key protected by Face ID. Candidates expire after 10 minutes."
            ),
            items: [.generate]
        )

        if candidate != nil {
            result.append(ListSection(
                .code,
                header: String(localized: "Enrollment Code"),
                footer: String(
                    localized: "Type or paste the command on your Mac's separate admin account. The code binds both your broker key and this device's Secure Enclave key."
                ),
                items: [.code, .command, .copyCommand]
            ))
            result.append(ListSection(
                .confirm,
                header: String(localized: "Confirm Mac Output"),
                footer: String(
                    localized: "Only confirm after your Mac prints the exact line above. Any existing active approver key on this device stays active until you confirm."
                ),
                items: [.expectedApproverId, .confirmEnrolled]
            ))
            result.append(enrollmentSection)
        } else {
            result.append(enrollmentSection)
        }

        if errorMessage != nil {
            result.append(ListSection(.error, items: [.error]))
        }

        return result
    }

    override func showsHeader(for section: Section) -> Bool {
        switch section {
        case .requirements, .adminAccount, .code, .confirm, .confirmed: true
        case .enrollment, .finish, .error: false
        }
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .requirement(let idx): AnyHashable(idx)
        case .adminAccountNote: AnyHashable(0)
        case .generate: AnyHashable([AnyHashable(isGenerating), AnyHashable(candidate != nil)])
        case .code: AnyHashable(candidate?.enrollmentCode)
        case .command: AnyHashable(candidate?.adminCommand)
        case .copyCommand: AnyHashable(copiedCommand)
        case .expectedApproverId: AnyHashable(candidate?.record.approverId)
        case .confirmEnrolled: AnyHashable([AnyHashable(candidate?.record.approverId), AnyHashable(isGenerating)])
        case .confirmedStatus: AnyHashable(confirmedApproverId)
        case .done: AnyHashable(0)
        case .error: AnyHashable(errorMessage)
        }
    }

    override func copyText(of item: Item) -> String? {
        switch item {
        case .code: candidate?.enrollmentCode
        case .command: candidate?.adminCommand
        case .expectedApproverId: candidate.map { "Approver enrolled: \($0.record.approverId)" }
        case .confirmedStatus: confirmedApproverId.map { "Approver enrolled: \($0)" }
        case .requirement, .adminAccountNote, .generate, .copyCommand, .confirmEnrolled, .done, .error: nil
        }
    }

    // MARK: - Rows

    override var rowStyle: ListRowStyle { .card }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        switch item {
        case .requirement(let index):
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.enrollment.requirement.\(index)")
            let text = Self.deviceRequirements[index]
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                ControlRowViews.symbolLabel(
                    text,
                    systemImage: "shield",
                    style: .footnote,
                    color: palette.ui.fg
                )
            }
        case .adminAccountNote:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.enrollment.adminNote")
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                ControlRowViews.symbolLabel(
                    Self.adminAccountGuidance,
                    systemImage: "person.badge.shield.checkmark",
                    style: .footnote,
                    color: palette.ui.orange
                )
            }
        case .generate:
            let title = isGenerating
                ? String(localized: "Generating Key…")
                : (candidate == nil
                    ? String(localized: "Generate Enrollment Code")
                    : String(localized: "Generate New Key & Code"))
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelProviders.vault.enrollment.generate",
                label: title,
                enabled: !isGenerating
            ) { [weak self] in
                self?.requestGenerateEnrollment()
            }
            var content = UIListContentConfiguration.cell()
            content.text = title
            content.textProperties.color = isGenerating ? palette.ui.comment : palette.ui.blue
            content.image = UIImage(systemName: "faceid")
            content.imageProperties.tintColor = isGenerating ? palette.ui.comment : palette.ui.blue
            cell.contentConfiguration = content
            if isGenerating {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessories = [.customView(configuration: .init(customView: spinner, placement: .trailing()))]
            } else {
                cell.accessories = []
            }
        case .code:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.enrollment.code")
            let code = candidate?.enrollmentCode ?? ""
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = String(localized: "Enrollment code")
            cell.accessibilityValue = code
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 12, leading: 0, bottom: 12, trailing: 0)) {
                let label = ControlRowViews.label(code, style: .title3, weight: .semibold, color: palette.ui.fg)
                label.font = UIFont.scaledMonospaced(.title3, .semibold)
                label.textAlignment = .center
                return label
            }
        case .command:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.enrollment.command")
            let command = candidate?.adminCommand ?? ""
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                let textView = ControlRowViews.selectableText(command, style: .caption1, color: palette.ui.fg)
                textView.font = UIFont.scaledMonospaced(.caption1)
                textView.accessibilityIdentifier = "server.modelProviders.vault.enrollment.commandText"
                return textView
            }
        case .copyCommand:
            let title = copiedCommand ? String(localized: "Copied Command") : String(localized: "Copy sudo Command")
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelProviders.vault.enrollment.copyCommand",
                label: title
            ) { [weak self] in
                guard let self, let command = self.candidate?.adminCommand else { return }
                UIPasteboard.general.string = command
                self.copiedCommand = true
            }
            var content = UIListContentConfiguration.cell()
            content.text = title
            content.textProperties.color = copiedCommand ? palette.ui.green : palette.ui.blue
            content.image = UIImage(systemName: copiedCommand ? "checkmark" : "doc.on.doc")
            content.imageProperties.tintColor = copiedCommand ? palette.ui.green : palette.ui.blue
            cell.contentConfiguration = content
        case .expectedApproverId:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.enrollment.approverId")
            let approverId = candidate?.record.approverId ?? ""
            let expectedLine = "Approver enrolled: \(approverId)"
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = String(localized: "Expected Mac output")
            cell.accessibilityValue = approverId
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                let caption = ControlRowViews.label(
                    String(localized: "Verify your Mac printed:"),
                    style: .caption1,
                    color: palette.ui.comment
                )
                let idLabel = ControlRowViews.label(
                    expectedLine,
                    style: .footnote,
                    weight: .semibold,
                    color: palette.ui.fg
                )
                idLabel.font = UIFont.scaledMonospaced(.footnote, .semibold)
                return ControlRowViews.stack([caption, idLabel], spacing: 4)
            }
        case .confirmEnrolled:
            let title = String(localized: "Confirm Mac Printed This ID")
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelProviders.vault.enrollment.confirm",
                label: title,
                enabled: candidate != nil && !isGenerating
            ) { [weak self] in
                self?.confirmEnrollment()
            }
            var content = UIListContentConfiguration.cell()
            content.text = title
            content.textProperties.color = isGenerating ? palette.ui.comment : palette.ui.blue
            content.image = UIImage(systemName: "checkmark.seal")
            content.imageProperties.tintColor = isGenerating ? palette.ui.comment : palette.ui.blue
            cell.contentConfiguration = content
        case .confirmedStatus:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.enrollment.confirmed")
            let approverId = confirmedApproverId ?? ""
            let enrolledLine = "Approver enrolled: \(approverId)"
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = String(localized: "Approver confirmed")
            cell.accessibilityValue = approverId
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 12, leading: 0, bottom: 12, trailing: 0)) {
                let header = ControlRowViews.symbolLabel(
                    String(localized: "Approver confirmed"),
                    systemImage: "checkmark.seal.fill",
                    style: .headline,
                    color: palette.ui.green
                )
                let idLabel = ControlRowViews.label(
                    enrolledLine,
                    style: .footnote,
                    weight: .semibold,
                    color: palette.ui.fg
                )
                idLabel.font = UIFont.scaledMonospaced(.footnote, .semibold)
                return ControlRowViews.stack([header, idLabel], spacing: 6)
            }
        case .done:
            let title = String(localized: "Done")
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelProviders.vault.enrollment.done",
                label: title
            ) { [weak self] in
                self?.finishEnrollment()
            }
            var content = UIListContentConfiguration.cell()
            content.text = title
            content.textProperties.color = palette.ui.blue
            cell.contentConfiguration = content
        case .error:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.enrollment.error")
            let message = errorMessage ?? ""
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                ControlRowViews.symbolLabel(
                    message,
                    systemImage: "exclamationmark.triangle.fill",
                    style: .footnote,
                    color: palette.ui.red
                )
            }
        }
    }

    // MARK: - Actions

    func confirmEnrollment() {
        guard let candidate else { return }
        do {
            let promoted = try keyStore.confirmEnrollmentCandidate(
                forServerId: serverId,
                expectedApproverId: candidate.record.approverId
            )
            self.candidate = nil
            self.confirmedApproverId = promoted.approverId
            self.errorMessage = nil
            onComplete()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func finishEnrollment() {
        Router.finish(self)
    }

    func cancelEnrollment() {
        keyStore.discardPendingEnrollmentCandidate(forServerId: serverId)
        candidate = nil
        onComplete()
        Router.finish(self)
    }

    private func requestGenerateEnrollment() {
        guard !isGenerating else { return }
        guard candidate != nil else {
            startEnrollment()
            return
        }
        let cell = indexPath(for: .generate).flatMap(collectionView.cellForItem(at:))
        Confirmation(
            title: String(localized: "Replace enrollment code?"),
            message: String(
                localized: "Generating a new key invalidates the current code. Only continue if the code expired or you want to start over."
            ),
            actionTitle: String(localized: "Generate New Code"),
            style: .alert,
            isDestructive: true
        ).present(from: self, anchor: cell) { [weak self] in
            self?.startEnrollment()
        }
    }

    private func startEnrollment() {
        guard !isGenerating else { return }
        isGenerating = true
        copiedCommand = false
        errorMessage = nil
        let deviceLabel = UIDevice.current.name
        Task { [weak self] in
            guard let self else { return }
            defer { self.isGenerating = false }
            do {
                let brokerKey = try await self.api.getVaultBrokerKey()
                let created = try self.keyStore.createEnrollmentKey(
                    serverId: self.serverId,
                    brokerKey: brokerKey,
                    label: deviceLabel
                )
                _ = try await self.api.enrollVaultApproverCandidate(
                    publicKeyX963: created.record.publicKeyX963B64,
                    label: created.record.label
                )
                try self.keyStore.savePendingEnrollmentCandidate(created, forServerId: self.serverId)
                self.candidate = created
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }
}
