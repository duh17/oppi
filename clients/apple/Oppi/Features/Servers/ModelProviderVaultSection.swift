import UIKit

/// Pure row model for the read-only Credential Vault section in Model Providers.
///
/// Maps `VaultStatus` into deterministic, deduplicated rows with stable identifiers
/// and semantic tones so the view controller stays thin and the mapping is directly
/// unit-testable.
struct VaultStatusSectionModel: Equatable, Hashable, Sendable {
    static let modeIdentifier = "server.modelProviders.vault.mode"
    static let unavailableIdentifier = "server.modelProviders.vault.unavailable"
    static let unavailableTitle = "Credential vault unavailable"
    static let rekeyIdentifier = "server.modelProviders.vault.rekey"
    static let standardModeFooter = String(
        localized: "Credentials are in auth.json. To turn on the vault, run \"oppi vault enable\" on the server's Mac."
    )

    enum Tone: Hashable, Sendable {
        case green
        case accent
        case orange
        case red
        case muted
    }

    struct UnavailableNotice: Equatable, Hashable, Sendable {
        let title: String
        let detail: String?
    }

    /// Keys moved out of auth.json may still sit in backups and snapshots: the owner should
    /// replace them at each provider. Read-only; the owner acts at the provider.
    struct RekeyNotice: Equatable, Hashable, Sendable {
        let title: String
        let detail: String
    }

    struct ProviderRow: Equatable, Hashable, Sendable {
        let providerId: String
        let providerName: String
        let state: VaultProviderCoverage
        let stateLabel: String
        let tone: Tone
        let detail: String?

        var accessibilityIdentifier: String {
            "server.modelProviders.vault.provider.\(providerId)"
        }
    }

    struct ApprovedRouteRow: Equatable, Hashable, Sendable {
        let id: String
        let providerId: String
        let providerName: String
        let endpoint: String
        let methodsText: String?
        let metadataText: String
        let reason: String
        let channel: VaultRouteChannel
        let channelLabel: String

        var accessibilityIdentifier: String {
            "server.modelProviders.vault.route.\(id)"
        }
    }

    struct WaitingRouteRow: Equatable, Hashable, Sendable {
        let id: String
        let providerId: String?
        let providerName: String
        let endpoint: String
        let method: String?
        let metadataText: String
        let approvalCommand: String

        var accessibilityIdentifier: String {
            "server.modelProviders.vault.waitingRoute.\(id)"
        }

        var commandAccessibilityIdentifier: String {
            "server.modelProviders.vault.waitingRoute.\(id).command"
        }
    }

    /// One credential change the broker reported, read-only. `id` is the change's number since
    /// the broker started, so a row keeps its identity as newer changes arrive.
    struct ChangeRow: Equatable, Hashable, Sendable {
        let id: Int
        let providerId: String
        let providerName: String
        let actionLabel: String
        let date: Date

        var title: String {
            "\(actionLabel) \(providerName)"
        }

        var accessibilityIdentifier: String {
            "server.modelProviders.vault.change.\(id)"
        }
    }

    let mode: VaultMode
    let modeTitle: String
    let sectionFooter: String?
    let unavailable: UnavailableNotice?
    let rekey: RekeyNotice?

    /// True only when vault mode is active and the broker is reachable (green Mode value).
    var isHealthyVaultMode: Bool {
        mode == .vault && unavailable == nil
    }
    let providers: [ProviderRow]
    let waitingRoutes: [WaitingRouteRow]
    let approvedRoutes: [ApprovedRouteRow]
    /// How many credential changes the broker saw since it started, and how many it still lists:
    /// a total above the listed rows means older changes were pushed off the list.
    /// Nil when the server reports no change list (standard mode, an older server).
    let changesSummary: String?
    let changes: [ChangeRow]

    init(status: VaultStatus, providerNames: [String: String] = [:]) {
        mode = status.mode
        modeTitle = Self.modeLabel(for: status.mode)
        sectionFooter = status.mode == .standard ? Self.standardModeFooter : nil

        if status.available {
            unavailable = nil
        } else {
            let trimmedError = status.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail: String? = if let trimmedError, !trimmedError.isEmpty, trimmedError != Self.unavailableTitle {
                trimmedError
            } else {
                nil
            }
            unavailable = UnavailableNotice(title: Self.unavailableTitle, detail: detail)
        }

        rekey = Self.rekeyNotice(for: status, providerNames: providerNames)

        if status.mode == .standard {
            providers = []
        } else {
            var seenProviders = Set<String>()
            providers = status.providers.compactMap { entry in
                guard seenProviders.insert(entry.providerId).inserted else { return nil }
                let trimmedDetail = entry.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
                return ProviderRow(
                    providerId: entry.providerId,
                    providerName: Self.displayName(for: entry.providerId, providerNames: providerNames),
                    state: entry.state,
                    stateLabel: Self.stateLabel(for: entry.state),
                    tone: Self.stateTone(for: entry.state),
                    detail: trimmedDetail?.isEmpty == false ? trimmedDetail : nil
                )
            }
        }

        var seenWaiting = Set<String>()
        waitingRoutes = status.waitingRoutes.compactMap { entry in
            let id = Self.waitingRouteId(for: entry)
            guard seenWaiting.insert(id).inserted else { return nil }
            let providerName = entry.providerId.map {
                Self.displayName(for: $0, providerNames: providerNames)
            } ?? "Unknown provider"
            let trimmedMethod = entry.method?.trimmingCharacters(in: .whitespacesAndNewlines)
            let method = trimmedMethod?.isEmpty == false ? trimmedMethod : nil
            let metadata = [providerName, method].compactMap(\.self).joined(separator: " · ")
            return WaitingRouteRow(
                id: id,
                providerId: entry.providerId,
                providerName: providerName,
                endpoint: Self.formattedEndpoint(origin: entry.origin, path: entry.path ?? "/"),
                method: method,
                metadataText: metadata,
                approvalCommand: entry.approvalCommand
            )
        }

        var seenApproved = Set<String>()
        approvedRoutes = status.routes.compactMap { entry in
            let id = Self.approvedRouteId(for: entry)
            guard seenApproved.insert(id).inserted else { return nil }
            let providerName = Self.displayName(for: entry.providerId, providerNames: providerNames)
            let methods = entry.methods
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let methodsText = methods.isEmpty ? nil : methods.joined(separator: ", ")
            let channelLabel = Self.channelLabel(for: entry.channel)
            let metadata = [providerName, methodsText, channelLabel].compactMap(\.self).joined(separator: " · ")
            return ApprovedRouteRow(
                id: id,
                providerId: entry.providerId,
                providerName: providerName,
                endpoint: Self.formattedEndpoint(origin: entry.origin, path: entry.pathPrefix),
                methodsText: methodsText,
                metadataText: metadata,
                reason: entry.reason.trimmingCharacters(in: .whitespacesAndNewlines),
                channel: entry.channel,
                channelLabel: channelLabel
            )
        }

        if let recentChanges = status.recentChanges {
            let total = max(status.changeCount ?? recentChanges.count, recentChanges.count)
            changesSummary = Self.changesSummary(total: total, listed: recentChanges.count)
            changes = recentChanges.enumerated().map { index, change in
                ChangeRow(
                    id: total - index,
                    providerId: change.providerId,
                    providerName: Self.displayName(for: change.providerId, providerNames: providerNames),
                    actionLabel: Self.changeLabel(for: change.type),
                    date: Date(timeIntervalSince1970: change.at / 1000)
                )
            }
        } else {
            changesSummary = nil
            changes = []
        }
    }

    private static func changesSummary(total: Int, listed: Int) -> String {
        if total == 0 {
            return String(localized: "No credential changes since the vault started.")
        }
        let since = total == 1
            ? String(localized: "1 credential change since the vault started")
            : String(localized: "\(total) credential changes since the vault started")
        if total > listed {
            return since + String(localized: "; the latest \(listed) are listed.")
        }
        return since + "."
    }

    static func changeLabel(for type: VaultCredentialChangeType) -> String {
        switch type {
        case .put: "Stored"
        case .delete: "Removed"
        case .unknown(let raw): Self.unknownLabel(raw)
        }
    }

    func changeRow(for id: Int) -> ChangeRow? {
        changes.first { $0.id == id }
    }

    private static func rekeyNotice(for status: VaultStatus, providerNames: [String: String]) -> RekeyNotice? {
        guard status.rekeyRecommended == true else { return nil }
        var seen = Set<String>()
        let names = (status.migratedProviders ?? [])
            .filter { seen.insert($0).inserted }
            .map { displayName(for: $0, providerNames: providerNames) }
        let lead = String(localized: "Keys moved into the vault may still be in backups or snapshots. Replace each API key at its provider and sign in again to each OAuth provider.")
        let detail = names.isEmpty
            ? lead
            : lead + " " + String(localized: "Moved: \(names.joined(separator: ", ")).")
        return RekeyNotice(title: String(localized: "Replace moved keys"), detail: detail)
    }

    func providerRow(for providerId: String) -> ProviderRow? {
        providers.first { $0.providerId == providerId }
    }

    func waitingRouteRow(for id: String) -> WaitingRouteRow? {
        waitingRoutes.first { $0.id == id }
    }

    func approvedRouteRow(for id: String) -> ApprovedRouteRow? {
        approvedRoutes.first { $0.id == id }
    }

    static func modeLabel(for mode: VaultMode) -> String {
        switch mode {
        case .standard: "Standard (auth.json)"
        case .vault: "Vault"
        case .unknown(let raw): Self.unknownLabel(raw)
        }
    }

    static func stateLabel(for state: VaultProviderCoverage) -> String {
        switch state {
        case .protected: "Protected"
        case .notProtected: "Not protected"
        case .managedElsewhere: "Managed elsewhere"
        case .waitingForApproval: "Waiting for approval"
        case .unknown(let raw): Self.unknownLabel(raw)
        }
    }

    static func stateTone(for state: VaultProviderCoverage) -> Tone {
        switch state {
        case .protected: .green
        case .notProtected: .muted
        case .managedElsewhere: .accent
        case .waitingForApproval: .orange
        case .unknown: .muted
        }
    }

    static func channelLabel(for channel: VaultRouteChannel) -> String {
        switch channel {
        case .builtIn: "Built-in"
        case .adminCLI: "Admin CLI"
        case .copilotToken: "Copilot token"
        case .unknown(let raw): Self.unknownLabel(raw)
        }
    }

    private static func unknownLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown" : trimmed
    }

    static func formattedEndpoint(origin: String, path: String) -> String {
        var trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmedOrigin.hasSuffix("/") {
            trimmedOrigin.removeLast()
        }
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return trimmedOrigin }
        if trimmedPath.hasPrefix("/") {
            return trimmedOrigin + trimmedPath
        }
        return trimmedOrigin + "/" + trimmedPath
    }

    private static func displayName(for providerId: String, providerNames: [String: String]) -> String {
        if let name = providerNames[providerId], !name.isEmpty {
            return name
        }
        return providerDisplayLabel(providerId)
    }

    private static func approvedRouteId(for route: VaultRouteStatus) -> String {
        [
            route.providerId,
            route.origin,
            route.pathPrefix,
            route.methods.sorted().joined(separator: ","),
        ].joined(separator: "|")
    }

    private static func waitingRouteId(for route: VaultWaitingRouteStatus) -> String {
        [
            route.providerId ?? "",
            route.origin,
            route.method ?? "",
            route.path ?? "",
        ].joined(separator: "|")
    }
}

// MARK: - UIKit row builders

extension VaultStatusSectionModel.Tone {
    func color(_ palette: ThemePalette) -> UIColor {
        switch self {
        case .green: palette.ui.green
        case .accent: palette.ui.blue
        case .orange: palette.ui.orange
        case .red: palette.ui.red
        case .muted: palette.ui.comment
        }
    }

    var pillEmphasis: ControlStatusPill.Emphasis {
        self == .muted ? .quiet : .tinted
    }
}

/// UIKit read-only card row builders for the Credential Vault section in Model Providers.
@MainActor
enum ModelProviderVaultRowViews {
    static func configureModeRow(
        _ cell: SidebarListCell,
        model: VaultStatusSectionModel,
        palette: ThemePalette
    ) {
        ListScreen.staticRow(cell, identifier: VaultStatusSectionModel.modeIdentifier)
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = String(localized: "Credential vault mode")
        cell.accessibilityValue = model.modeTitle

        let modeTitle = model.modeTitle
        let isHealthyVault = model.isHealthyVaultMode
        let valueColor = isHealthyVault ? palette.ui.green : palette.ui.fg
        cell.contentConfiguration = ControlViewContent(insets: .init(top: 11, leading: 0, bottom: 11, trailing: 0)) {
            let titleLabel = ControlRowViews.label(
                String(localized: "Mode"),
                style: .body,
                color: palette.ui.comment,
                lines: 1
            )
            titleLabel.setContentHuggingPriority(.required, for: .horizontal)
            titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            let valueLabel = ControlRowViews.label(
                modeTitle,
                style: .body,
                weight: isHealthyVault ? .medium : .regular,
                color: valueColor
            )
            valueLabel.textAlignment = .right
            valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            return ControlRowViews.stack(
                [titleLabel, valueLabel],
                axis: .horizontal,
                spacing: 12,
                alignment: .firstBaseline
            )
        }
    }

    static func configureUnavailableRow(
        _ cell: SidebarListCell,
        notice: VaultStatusSectionModel.UnavailableNotice,
        palette: ThemePalette
    ) {
        ListScreen.staticRow(cell, identifier: VaultStatusSectionModel.unavailableIdentifier)
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = notice.title
        cell.accessibilityValue = notice.detail

        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            var views: [UIView] = [
                ControlRowViews.symbolLabel(
                    notice.title,
                    systemImage: "exclamationmark.triangle.fill",
                    style: .subheadline,
                    weight: .semibold,
                    color: palette.ui.red
                ),
            ]
            if let detail = notice.detail {
                views.append(
                    ControlRowViews.label(
                        detail,
                        style: .footnote,
                        color: palette.ui.comment
                    )
                )
            }
            return ControlRowViews.stack(views, spacing: 4)
        }
    }

    static func configureRekeyRow(
        _ cell: SidebarListCell,
        notice: VaultStatusSectionModel.RekeyNotice,
        palette: ThemePalette
    ) {
        ListScreen.staticRow(cell, identifier: VaultStatusSectionModel.rekeyIdentifier)
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = notice.title
        cell.accessibilityValue = notice.detail

        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            ControlRowViews.stack([
                ControlRowViews.symbolLabel(
                    notice.title,
                    systemImage: "key.fill",
                    style: .subheadline,
                    weight: .semibold,
                    color: palette.ui.orange
                ),
                ControlRowViews.label(
                    notice.detail,
                    style: .footnote,
                    color: palette.ui.comment
                ),
            ], spacing: 4)
        }
    }

    static func configureChangeRow(
        _ cell: SidebarListCell,
        row: VaultStatusSectionModel.ChangeRow,
        palette: ThemePalette
    ) {
        ListScreen.staticRow(cell, identifier: row.accessibilityIdentifier)
        let when = row.date.formatted(date: .abbreviated, time: .shortened)
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.title
        cell.accessibilityValue = when

        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            let titleLabel = ControlRowViews.label(row.title, style: .body, color: palette.ui.fg)
            titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let timeLabel = ControlRowViews.label(when, style: .footnote, color: palette.ui.comment, lines: 1)
            timeLabel.textAlignment = .right
            timeLabel.setContentHuggingPriority(.required, for: .horizontal)

            return ControlRowViews.stack(
                [titleLabel, timeLabel],
                axis: .horizontal,
                spacing: 12,
                alignment: .firstBaseline
            )
        }
    }

    static func configureProviderRow(
        _ cell: SidebarListCell,
        row: VaultStatusSectionModel.ProviderRow,
        palette: ThemePalette
    ) {
        ListScreen.staticRow(cell, identifier: row.accessibilityIdentifier)
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.providerName
        cell.accessibilityValue = [row.stateLabel, row.detail].compactMap(\.self).joined(separator: ", ")

        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            let nameLabel = ControlRowViews.label(
                row.providerName,
                style: .body,
                color: palette.ui.fg
            )
            nameLabel.setContentHuggingPriority(.required, for: .horizontal)
            nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let pill = ControlStatusPill()
            pill.apply(
                text: row.stateLabel,
                tone: row.tone.color(palette),
                emphasis: row.tone.pillEmphasis,
                palette: palette
            )
            pill.setContentHuggingPriority(.required, for: .horizontal)
            pill.setContentCompressionResistancePriority(.required, for: .horizontal)

            let header = ControlRowViews.stack(
                [nameLabel, pill, ControlRowViews.spacer()],
                axis: .horizontal,
                spacing: 6,
                alignment: .center
            )

            var views: [UIView] = [header]
            if let detail = row.detail {
                views.append(
                    ControlRowViews.label(
                        detail,
                        style: .caption1,
                        color: palette.ui.comment
                    )
                )
            }
            return ControlRowViews.stack(views, spacing: 4)
        }
    }

    static func configureApprovedRouteRow(
        _ cell: SidebarListCell,
        row: VaultStatusSectionModel.ApprovedRouteRow,
        palette: ThemePalette
    ) {
        ListScreen.staticRow(cell, identifier: row.accessibilityIdentifier)
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.endpoint
        cell.accessibilityValue = [
            row.metadataText,
            row.reason.isEmpty ? nil : row.reason,
        ].compactMap(\.self).joined(separator: ", ")

        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            let endpointLabel = ControlRowViews.label(
                row.endpoint,
                style: .footnote,
                color: palette.ui.fg
            )
            endpointLabel.font = UIFont.scaledMonospaced(.footnote)

            var views: [UIView] = [
                endpointLabel,
                ControlRowViews.label(
                    row.metadataText,
                    style: .caption1,
                    color: palette.ui.comment
                ),
            ]
            if !row.reason.isEmpty {
                views.append(
                    ControlRowViews.label(
                        row.reason,
                        style: .caption1,
                        color: palette.ui.comment
                    )
                )
            }
            return ControlRowViews.stack(views, spacing: 4)
        }
    }

    static func configureWaitingRouteRow(
        _ cell: SidebarListCell,
        row: VaultStatusSectionModel.WaitingRouteRow,
        palette: ThemePalette
    ) {
        // Keep the cell non-element so the selectable command text view stays interactive.
        ListScreen.staticRow(cell, identifier: row.accessibilityIdentifier)

        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            let endpointLabel = ControlRowViews.label(
                row.endpoint,
                style: .footnote,
                color: palette.ui.fg
            )
            endpointLabel.font = UIFont.scaledMonospaced(.footnote)
            endpointLabel.setContentHuggingPriority(.required, for: .horizontal)
            endpointLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let pill = ControlStatusPill()
            pill.apply(
                text: String(localized: "Waiting"),
                tone: palette.ui.orange,
                emphasis: .tinted,
                palette: palette
            )
            pill.setContentHuggingPriority(.required, for: .horizontal)
            pill.setContentCompressionResistancePriority(.required, for: .horizontal)

            let header = ControlRowViews.stack(
                [endpointLabel, pill, ControlRowViews.spacer()],
                axis: .horizontal,
                spacing: 6,
                alignment: .top
            )

            let metadataLabel = ControlRowViews.label(
                row.metadataText,
                style: .caption1,
                color: palette.ui.comment
            )

            let commandView = ControlRowViews.selectableText(
                row.approvalCommand,
                style: .caption1,
                color: palette.ui.fg
            )
            commandView.font = UIFont.scaledMonospaced(.caption1)
            commandView.accessibilityIdentifier = row.commandAccessibilityIdentifier
            commandView.accessibilityLabel = String(localized: "Approval command")
            commandView.translatesAutoresizingMaskIntoConstraints = false

            let commandBox = UIView()
            commandBox.backgroundColor = palette.ui.fg.withAlphaComponent(0.06)
            commandBox.layer.cornerRadius = 8
            commandBox.layer.cornerCurve = .continuous
            commandBox.addSubview(commandView)
            NSLayoutConstraint.activate([
                commandView.topAnchor.constraint(equalTo: commandBox.topAnchor, constant: 8),
                commandView.bottomAnchor.constraint(equalTo: commandBox.bottomAnchor, constant: -8),
                commandView.leadingAnchor.constraint(equalTo: commandBox.leadingAnchor, constant: 10),
                commandView.trailingAnchor.constraint(equalTo: commandBox.trailingAnchor, constant: -10),
            ])

            let stack = ControlRowViews.stack([header, metadataLabel, commandBox], spacing: 6)
            stack.setCustomSpacing(4, after: header)
            return stack
        }
    }
}
