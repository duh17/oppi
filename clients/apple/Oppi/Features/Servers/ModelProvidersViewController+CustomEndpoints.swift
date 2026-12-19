import UIKit

/// Providers' custom endpoints (`capabilities.customEndpoints`): an endpoint's row under Connected or
/// on the host's machine, its manage menu, and the editor Add Provider opens, with its save and delete.
extension ModelProvidersViewController {
    func configureCustomEndpointRow(_ cell: SidebarListCell, id: String, palette: ThemePalette) {
        guard let endpoint = customEndpoints.first(where: { $0.id == id }) else {
            ListScreen.staticRow(cell)
            return
        }
        let destinationText = endpoint.destination?.providersRowLine(
            providerTitle: endpoint.name,
            hostLabel: hostLabel,
            inHostSection: local != nil
        )
        let modelCount = endpoint.models.count
        let modelWord = modelCount == 1 ? "model" : "models"
        let keyPart = endpoint.hasApiKey == true ? " · API key" : ""
        let summaryText = "\(endpoint.api.displayName) · \(modelCount) \(modelWord)\(keyPart)"
        let busy = actionInFlightId == endpoint.id
        // With Provider Sign-In off the server refuses key changes: the row only says what is there.
        let manages = signInOn

        let identifier = "server.modelProviders.customEndpoint.\(endpoint.id)"
        if manages {
            ListScreen.buttonRow(
                cell,
                identifier: identifier,
                label: endpoint.name,
                value: [summaryText, destinationText].compactMap(\.self).joined(separator: ", "),
                enabled: actionInFlightId == nil
            ) { [weak self] in
                self?.presentEndpointEditor(existing: endpoint)
            }
        } else {
            ListScreen.staticRow(cell, identifier: identifier)
        }

        let manageButton: UIButton?
        if busy || !manages {
            manageButton = nil
            cell.trailingControls = []
            cell.accessibilityElements = nil
        } else {
            let manageMenu = customEndpointMenu(for: endpoint)
            let button = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.image = .scaledSymbol("ellipsis.circle", style: .title3)
            config.baseForegroundColor = palette.ui.comment
            config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 0)
            button.configuration = config
            button.menu = manageMenu
            button.showsMenuAsPrimaryAction = true
            button.accessibilityLabel = "Manage \(endpoint.name)"
            button.accessibilityIdentifier = "server.modelProviders.\(endpoint.id).manage"
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            manageButton = button
            cell.trailingControls = [button]
            cell.accessibilityElements = [cell.element, button]
        }

        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            let icon = UIImageView(image: .icon(.providerEndpoint))
            icon.tintColor = palette.ui.blue
            icon.contentMode = .scaleAspectFit
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 18),
            ])

            let titleLabel = ControlRowViews.label(endpoint.name, style: .body, color: palette.ui.fg)
            let summaryLabel = ControlRowViews.label(summaryText, style: .caption1, color: palette.ui.comment)
            var textViews: [UIView] = [titleLabel, summaryLabel]
            if let destinationText, !destinationText.isEmpty {
                let destLabel = ControlRowViews.label(destinationText, style: .caption1, color: palette.ui.comment)
                destLabel.accessibilityIdentifier = "server.modelProviders.\(endpoint.id).destination"
                textViews.append(destLabel)
            }
            let textStack = ControlRowViews.stack(textViews, spacing: 2)

            let trailing: [UIView]
            if let manageButton {
                trailing = [manageButton]
            } else if busy {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                trailing = [spinner]
            } else {
                trailing = []
            }
            return ControlRowViews.stack(
                [icon, textStack, ControlRowViews.spacer()] + trailing,
                axis: .horizontal,
                spacing: 12,
                alignment: .center
            )
        }
    }

    private func customEndpointMenu(for endpoint: ModelEndpoint) -> UIMenu {
        var actions: [UIMenuElement] = [
            UIAction(title: String(localized: "Edit Endpoint"), image: .icon(.providerEdit)) { [weak self] _ in
                self?.presentEndpointEditor(existing: endpoint)
            },
            UIAction(
                title: endpoint.hasApiKey == true ? String(localized: "Replace API Key") : String(localized: "Set API Key"),
                image: .icon(.providerSetKey)
            ) { [weak self] _ in
                let status = ProviderAuthProviderStatus(
                    id: endpoint.id,
                    name: endpoint.name,
                    supportsApiKey: true,
                    oauth: nil,
                    authenticated: true,
                    credentialType: endpoint.hasApiKey == true ? .apiKey : nil,
                    expiresAt: nil,
                    maskedKey: nil,
                    destination: endpoint.destination
                )
                self?.presentAPIKeyEditor(for: status)
            },
        ]
        if endpoint.hasApiKey == true {
            actions.append(UIAction(
                title: String(localized: "Remove API Key"),
                image: .icon(.providerRemoveKey),
                attributes: .destructive
            ) { [weak self] _ in
                self?.removeEndpointAPIKey(endpoint)
            })
        }
        actions.append(UIAction(
            title: String(localized: "Delete Endpoint"),
            image: .icon(.providerDelete),
            attributes: .destructive
        ) { [weak self] _ in
            self?.confirmDeleteEndpoint(endpoint)
        })
        return UIMenu(children: actions)
    }

    func presentEndpointEditor(existing: ModelEndpoint?) {
        let existingIds = Set(customEndpoints.map(\.id))
        let editor = ModelEndpointEditorViewController(
            existingEndpoint: existing,
            supportedAPIs: supportedEndpointAPIs,
            existingIds: existingIds,
            root: root,
            onProbe: { [weak self] request in
                guard let api = self?.apiClient() else {
                    throw DeviceModelEndpointsError.badRequest("Invalid server address")
                }
                return try await api.probeModelEndpoint(request)
            },
            onSave: { [weak self] payload in
                self?.saveCustomEndpoint(payload)
            },
            onDelete: existing == nil ? nil : { [weak self] endpoint in
                self?.confirmDeleteEndpoint(endpoint, dismissEditor: true)
            }
        )
        endpointEditorSheet = editor
        Router.present(editor, presentation: .sheet.inNavigation(), from: self)
    }

    func saveCustomEndpoint(_ payload: ModelEndpointEditorViewController.SavePayload) {
        guard let api = apiClient() else {
            endpointEditorSheet?.saveErrorMessage = "Invalid server address"
            return
        }
        let editor = endpointEditorSheet
        let serverId = server?.id
        let previousBaseUrl = customEndpoints.first(where: { $0.id == payload.id })?.baseUrl
        actionInFlightId = payload.id
        editor?.isSaving = true
        editor?.saveErrorMessage = nil
        Task { [weak self, weak editor] in
            defer {
                self?.actionInFlightId = nil
                editor?.isSaving = false
            }
            if payload.apiKey != nil {
                guard await AppLockService.shared.authorizeProtectedAction(
                    reason: String(localized: "Save the \(payload.request.name) API key")
                ) else { return }
            }
            do {
                let saved = try await api.putModelEndpoint(id: payload.id, request: payload.request)
                if let serverId,
                   let previousBaseUrl,
                   DeviceModelEndpointsHandler.didChangeHost(from: previousBaseUrl, to: saved.baseUrl) {
                    self?.aiConsent.withdrawModelProvider(payload.id, serverId: serverId)
                }
                if let key = payload.apiKey, !key.isEmpty {
                    try await api.setProviderAPIKey(providerId: payload.id, key: key)
                }
                if let editor { Router.finish(editor) }
                self?.refreshCachedModels(using: api)
                self?.setNeedsLoad()
            } catch {
                editor?.saveErrorMessage = error.localizedDescription
            }
        }
    }

    private func confirmDeleteEndpoint(_ endpoint: ModelEndpoint, dismissEditor: Bool = false) {
        let presenter: UIViewController = (dismissEditor ? endpointEditorSheet : nil) ?? self
        Confirmation(
            title: String(localized: "Delete \(endpoint.name)?"),
            message: String(localized: "This removes the endpoint configuration and any API key saved for it on this host."),
            actionTitle: String(localized: "Delete")
        ).present(from: presenter, anchor: nil) { [weak self] in
            self?.deleteCustomEndpoint(endpoint, dismissEditor: dismissEditor)
        }
    }

    func deleteCustomEndpoint(_ endpoint: ModelEndpoint, dismissEditor: Bool) {
        guard let api = apiClient() else {
            errorMessage = "Invalid server address"
            return
        }
        let serverId = server?.id
        actionInFlightId = endpoint.id
        endpointEditorSheet?.isSaving = true
        Task { [weak self] in
            defer {
                self?.actionInFlightId = nil
                self?.endpointEditorSheet?.isSaving = false
            }
            do {
                try await api.deleteModelEndpoint(id: endpoint.id)
                if let serverId {
                    self?.aiConsent.withdrawModelProvider(endpoint.id, serverId: serverId)
                }
                if dismissEditor, let editor = self?.endpointEditorSheet {
                    Router.finish(editor)
                }
                self?.errorMessage = nil
                self?.refreshCachedModels(using: api)
                self?.setNeedsLoad()
            } catch {
                let message = "Failed to delete endpoint: \(error.localizedDescription)"
                if dismissEditor {
                    self?.endpointEditorSheet?.saveErrorMessage = message
                } else {
                    self?.errorMessage = message
                }
            }
        }
    }

    private func removeEndpointAPIKey(_ endpoint: ModelEndpoint) {
        guard let api = apiClient() else {
            errorMessage = "Invalid server address"
            return
        }
        actionInFlightId = endpoint.id
        Task { [weak self] in
            defer { self?.actionInFlightId = nil }
            guard await AppLockService.shared.authorizeProtectedAction(
                reason: String(localized: "Remove the \(endpoint.name) API key")
            ) else { return }
            do {
                try await api.removeProviderCredential(providerId: endpoint.id)
                self?.errorMessage = nil
                self?.setNeedsLoad()
            } catch {
                self?.errorMessage = "Failed to remove API key: \(error.localizedDescription)"
            }
        }
    }

    private func refreshCachedModels(using api: APIClient) {
        guard let connection = loadConnection() else { return }
        Task {
            if let models = try? await api.listModels() {
                connection.chatState.cachedModels = models
            }
        }
    }
}
