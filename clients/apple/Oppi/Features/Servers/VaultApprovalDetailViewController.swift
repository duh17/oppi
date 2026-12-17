import UIKit

/// Detail sheet for one pending vault approval request.
///
/// Decodes and strictly validates the broker's payload bytes against the device's pinned
/// `brokerKeyId` (and optional `expectedSealedDigest` for sealed API-key puts), renders every
/// display row literally in escaped printable ASCII, and signs the broker's exact bytes with a
/// fresh Face ID `LAContext` (never `SSHApprovalCache`, never batch approve).
///
/// Fails closed: if the payload is from a foreign broker, uses an unrenderable action, fails
/// `sealedDigest` verification, or the approver key is invalidated, the Approve button is omitted.
@MainActor
final class VaultApprovalDetailViewController: ListScreenController<VaultApprovalDetailViewController.Section, VaultApprovalDetailViewController.Item> {
    enum Section: Hashable, Sendable {
        case summary, warnings, rows, blocked, action, error
    }

    enum Item: Hashable, Sendable {
        case title
        case warningSummary
        case row(Int)
        case blocked
        case approve
        case error
    }

    static func warningSummaryText(count: Int) -> String {
        if count == 1 {
            return String(localized: "1 warning: read the highlighted row before approving.")
        }
        return String(localized: "\(count) warnings: read the highlighted rows before approving.")
    }

    private let serverId: String
    private let api: APIClient
    private let keyStore: VaultApproverKeyStore
    private let root: AppRootEnvironment
    private let onApproved: () -> Void
    private let onKeyInvalidated: () -> Void

    private let validated: ValidatedVaultApproval?
    private let blockReason: String?

    private var isApproving = false {
        didSet { setNeedsUpdateProperties() }
    }
    private var errorMessage: String? {
        didSet { setNeedsUpdateProperties() }
    }

    init(
        serverId: String,
        payloadB64: String,
        expectedSealedDigest: String? = nil,
        api: APIClient,
        keyStore: VaultApproverKeyStore = .shared,
        root: AppRootEnvironment,
        onApproved: @escaping () -> Void,
        onKeyInvalidated: @escaping () -> Void
    ) {
        self.serverId = serverId
        self.api = api
        self.keyStore = keyStore
        self.root = root
        self.onApproved = onApproved
        self.onKeyInvalidated = onKeyInvalidated

        let health = keyStore.keyHealth(forServerId: serverId)
        switch health {
        case .unsupportedPlatform:
            self.validated = nil
            self.blockReason = VaultApproverKeyError.unsupportedPlatform.localizedDescription
        case .notEnrolled:
            self.validated = nil
            self.blockReason = VaultApproverKeyError.notEnrolled.localizedDescription
        case .invalidated(_, let reason):
            self.validated = nil
            self.blockReason = reason
        case .active(let record):
            do {
                self.validated = try VaultApprovalCrypto.decodeAndValidateForSigning(
                    payloadB64: payloadB64,
                    expectedBrokerKeyId: record.brokerKeyId,
                    expectedSealedDigest: expectedSealedDigest,
                    knownLocalSealedDigests: keyStore.localSealedDigests(forServerId: serverId)
                )
                self.blockReason = nil
            } catch {
                self.validated = nil
                self.blockReason = error.localizedDescription
            }
        }

        super.init(
            title: String(localized: "Vault Approval"),
            listIdentifier: "server.modelProviders.vault.approvalDetail",
            headers: true,
            footers: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }
    private var warningCount: Int { validated?.rows.filter { $0.warn == true }.count ?? 0 }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .cancel,
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                Router.finish(self)
            }
        )
    }

    override func updateProperties() {
        isModalInPresentation = isApproving
        super.updateProperties()
    }

    // MARK: - List

    override func sections() -> [ListSection<Section, Item>] {
        var result: [ListSection<Section, Item>] = []

        if let validated {
            result.append(ListSection(.summary, items: [.title]))
            if warningCount > 0 {
                result.append(ListSection(.warnings, items: [.warningSummary]))
            }
            result.append(ListSection(
                .rows,
                header: String(localized: "Details You Will Sign"),
                footer: String(
                    localized: "Review every field above carefully. Face ID signs the broker's exact bytes once."
                ),
                items: validated.rows.indices.map(Item.row)
            ))
            result.append(ListSection(.action, items: [.approve]))
        } else {
            result.append(ListSection(
                .blocked,
                header: String(localized: "Cannot Sign Request"),
                items: [.blocked]
            ))
        }

        if errorMessage != nil {
            result.append(ListSection(.error, items: [.error]))
        }

        return result
    }

    override func showsHeader(for section: Section) -> Bool {
        switch section {
        case .rows, .blocked: true
        case .summary, .warnings, .action, .error: false
        }
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .title: AnyHashable(validated?.title)
        case .warningSummary: AnyHashable(warningCount)
        case .row(let idx): AnyHashable(validated?.rows[safe: idx])
        case .blocked: AnyHashable(blockReason)
        case .approve: AnyHashable(isApproving)
        case .error: AnyHashable(errorMessage)
        }
    }

    // MARK: - Rows

    override var rowStyle: ListRowStyle { .card }

    private lazy var titleCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, _ in
        self?.configureTitle(cell)
    }

    override func prepareRegistrations() {
        _ = titleCell
    }

    override func cellKind(of item: Item) -> AnyHashable {
        item == .title ? AnyHashable(1) : AnyHashable(0)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        item == .title
            ? collectionView.dequeueConfiguredReusableCell(using: titleCell, for: indexPath, item: item)
            : cardCell(for: item, at: indexPath)
    }

    private func configureTitle(_ cell: UICollectionViewListCell) {
        let palette = palette
        cell.configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        cell.accessories = []
        cell.accessibilityIdentifier = "server.modelProviders.vault.approvalDetail.title"
        let title = validated?.title ?? ""
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = title
        cell.accessibilityTraits = .header
        cell.contentConfiguration = ControlViewContent(insets: .init(top: 4, leading: 4, bottom: 4, trailing: 4)) {
            ControlRowViews.symbolLabel(
                title,
                systemImage: "lock.shield",
                style: .title3,
                weight: .semibold,
                color: palette.ui.fg
            )
        }
    }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        switch item {
        case .title:
            break
        case .warningSummary:
            let summary = Self.warningSummaryText(count: warningCount)
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.approvalDetail.warningSummary")
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = summary
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                ControlRowViews.symbolLabel(
                    summary,
                    systemImage: "exclamationmark.triangle.fill",
                    style: .subheadline,
                    weight: .semibold,
                    color: palette.ui.orange
                )
            }
        case .row(let index):
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.approvalDetail.row.\(index)")
            guard let row = validated?.rows[safe: index] else { return }
            let isWarning = row.warn == true
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = row.label
            cell.accessibilityValue = row.value
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                let labelView: UIView
                if isWarning {
                    labelView = ControlRowViews.symbolLabel(
                        row.label,
                        systemImage: "exclamationmark.triangle.fill",
                        style: .caption1,
                        weight: .semibold,
                        color: palette.ui.orange
                    )
                } else {
                    labelView = ControlRowViews.label(
                        row.label,
                        style: .caption1,
                        color: palette.ui.comment
                    )
                }
                let valueLabel = ControlRowViews.label(
                    row.value,
                    style: .footnote,
                    color: isWarning ? palette.ui.orange : palette.ui.fg
                )
                valueLabel.font = UIFont.scaledMonospaced(.footnote)
                return ControlRowViews.stack([labelView, valueLabel], spacing: 4)
            }
        case .blocked:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.approvalDetail.blocked")
            let message = blockReason ?? String(localized: "This request cannot be signed.")
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 12, leading: 0, bottom: 12, trailing: 0)) {
                ControlRowViews.symbolLabel(
                    message,
                    systemImage: "xmark.shield.fill",
                    style: .body,
                    color: palette.ui.red
                )
            }
        case .approve:
            let title = isApproving
                ? String(localized: "Approving…")
                : String(localized: "Approve with Face ID")
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelProviders.vault.approvalDetail.approve",
                label: title,
                enabled: !isApproving
            ) { [weak self] in
                self?.approve()
            }
            var content = UIListContentConfiguration.cell()
            content.text = title
            content.textProperties.color = isApproving ? palette.ui.comment : palette.ui.blue
            content.image = UIImage(systemName: "faceid")
            content.imageProperties.tintColor = isApproving ? palette.ui.comment : palette.ui.blue
            cell.contentConfiguration = content
            if isApproving {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessories = [.customView(configuration: .init(customView: spinner, placement: .trailing()))]
            } else {
                cell.accessories = []
            }
        case .error:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.vault.approvalDetail.error")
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

    // MARK: - Signing

    private func approve() {
        guard let validated, !isApproving else { return }
        isApproving = true
        errorMessage = nil
        Task { [weak self] in
            guard let self else { return }
            defer { self.isApproving = false }
            do {
                let signed = try await self.keyStore.signApproval(validated, forServerId: self.serverId)
                _ = try await self.api.approveVaultRequest(
                    id: signed.id,
                    approverId: signed.approverId,
                    signature: signed.signatureB64
                )
                if let digest = validated.payload.sealedDigest {
                    self.keyStore.consumeLocalSealedDigest(digest, forServerId: self.serverId)
                }
                self.onApproved()
                Router.finish(self)
            } catch let keyError as VaultApproverKeyError where keyError == .keyInvalidated {
                self.errorMessage = keyError.localizedDescription
                self.onKeyInvalidated()
            } catch let keyError as VaultApproverKeyError where keyError == .signingCancelled {
                // User cancelled Face ID: stay on sheet with no error banner.
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
