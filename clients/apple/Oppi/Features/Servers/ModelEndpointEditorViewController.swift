import PiDeviceKit
import UIKit

/// Add or edit a user-configured custom model endpoint (OpenAI Chat Completions or
/// Anthropic Messages) on a host advertising `capabilities.customEndpoints`.
///
/// Validates the base URL live with `PiEndpointURLPolicy` (the exact host classifier
/// enforced by `PiDeviceKit` and the device host), supports foreground `"Fetch Models"`
/// probing (`POST /model-endpoints/probe`), optional API key entry (stored via
/// `PUT /provider-auth/api-key`, never written to the endpoint config), and optional
/// pi-ai `compat` JSON validated against `ModelEndpointCompatValidator`.
@MainActor
final class ModelEndpointEditorViewController: ListScreenController<
    ModelEndpointEditorViewController.Section,
    ModelEndpointEditorViewController.Item
> {
    enum Section: Hashable, Sendable {
        case endpoint
        case apiKey
        case models
        case advanced
        case error
        case delete
    }

    enum Item: Hashable, Sendable {
        case name
        case api
        case baseUrl
        case urlError
        case urlDestination
        case apiKey
        case fetchModels
        case probeStatus
        case model(String)
        case addModelInput
        case addModelButton
        case compat
        case compatError
        case saveError
        case delete
    }

    /// Form output handed to `ModelProvidersViewController` when the user taps Save.
    struct SavePayload: Sendable, Equatable {
        let id: String
        let request: PutModelEndpointRequest
        /// Non-nil only when the user entered a new/replacement key in the form.
        let apiKey: String?
    }

    struct InitialDraft: Sendable, Equatable {
        var name: String = ""
        var api: CustomEndpointApi = .openAICompletions
        var baseUrl: String = ""
        var apiKey: String = ""
        var modelIds: [String] = []
        var compatJSON: String = ""
    }

    private let existingEndpoint: ModelEndpoint?
    private let supportedAPIs: [CustomEndpointApi]
    private let existingIds: Set<String>
    private let root: AppRootEnvironment
    private let onProbe: (ProbeModelEndpointRequest) async throws -> ProbeModelEndpointResponse
    private let onSave: (SavePayload) -> Void
    private let onDelete: ((ModelEndpoint) -> Void)?

    private let saveItem = UIBarButtonItem()
    private let savingItem: UIBarButtonItem = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        return UIBarButtonItem(customView: spinner)
    }()

    private var nameDraft: String { didSet { setNeedsUpdateProperties() } }
    private var selectedAPI: CustomEndpointApi { didSet { setNeedsUpdateProperties() } }
    private var baseURLDraft: String { didSet { setNeedsUpdateProperties() } }
    private var apiKeyDraft: String { didSet { setNeedsUpdateProperties() } }
    private var modelEntries: [ModelEndpointModel] { didSet { setNeedsUpdateProperties() } }
    private var pendingModelInput: String = "" { didSet { setNeedsUpdateProperties() } }
    private var compatDraft: String { didSet { setNeedsUpdateProperties() } }

    private var isProbing = false { didSet { setNeedsUpdateProperties() } }
    private var probeSuccessMessage: String? { didSet { setNeedsUpdateProperties() } }
    private var probeErrorMessage: String? { didSet { setNeedsUpdateProperties() } }

    var isSaving = false { didSet { setNeedsUpdateProperties() } }
    var saveErrorMessage: String? { didSet { setNeedsUpdateProperties() } }

    init(
        existingEndpoint: ModelEndpoint? = nil,
        initialDraft: InitialDraft? = nil,
        supportedAPIs: [CustomEndpointApi] = CustomEndpointApi.allCases,
        existingIds: Set<String> = [],
        root: AppRootEnvironment,
        onProbe: @escaping (ProbeModelEndpointRequest) async throws -> ProbeModelEndpointResponse,
        onSave: @escaping (SavePayload) -> Void,
        onDelete: ((ModelEndpoint) -> Void)? = nil
    ) {
        self.existingEndpoint = existingEndpoint
        let resolvedAPIs = supportedAPIs.isEmpty ? CustomEndpointApi.allCases : supportedAPIs
        self.supportedAPIs = resolvedAPIs
        self.existingIds = existingIds
        self.root = root
        self.onProbe = onProbe
        self.onSave = onSave
        self.onDelete = onDelete

        if let existingEndpoint {
            self.nameDraft = existingEndpoint.name
            self.selectedAPI = existingEndpoint.api
            self.baseURLDraft = existingEndpoint.baseUrl
            self.apiKeyDraft = ""
            self.modelEntries = existingEndpoint.models
            self.compatDraft = Self.prettyJSON(existingEndpoint.compat) ?? ""
        } else if let draft = initialDraft {
            self.nameDraft = draft.name
            self.selectedAPI = resolvedAPIs.contains(draft.api) ? draft.api : (resolvedAPIs.first ?? .openAICompletions)
            self.baseURLDraft = draft.baseUrl
            self.apiKeyDraft = draft.apiKey
            self.modelEntries = draft.modelIds.map { ModelEndpointModel(id: $0) }
            self.compatDraft = draft.compatJSON
        } else {
            self.nameDraft = ""
            self.selectedAPI = resolvedAPIs.first ?? .openAICompletions
            self.baseURLDraft = ""
            self.apiKeyDraft = ""
            self.modelEntries = []
            self.compatDraft = ""
        }

        super.init(
            title: existingEndpoint == nil
                ? String(localized: "Add Endpoint")
                : String(localized: "Edit Endpoint"),
            listIdentifier: "server.modelEndpoints.editor.list",
            headers: true,
            footers: true,
            dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }

    private var trimmedBaseURL: String { baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedName: String { nameDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedPendingModel: String { pendingModelInput.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var urlValidation: Result<PiEndpointURLValidation, PiEndpointURLFailure>? {
        guard !trimmedBaseURL.isEmpty else { return nil }
        return PiEndpointURLPolicy.validate(urlString: trimmedBaseURL)
    }

    private var urlErrorText: String? {
        guard case .failure(let failure)? = urlValidation else { return nil }
        return failure.message
    }

    private var destinationPreviewText: String? {
        guard case .success(let validated)? = urlValidation else { return nil }
        let kind: ModelDestination.Kind = validated.destinationKind == .network ? .network : .cloud
        let dest = ModelDestination(kind: kind, name: validated.normalizedHost)
        return dest.displayLabel(providerTitle: trimmedName.isEmpty ? nil : trimmedName)
    }

    private var compatValidation: Result<[String: JSONValue]?, DeviceModelEndpointsError> {
        ModelEndpointCompatValidator.parseAndValidate(jsonString: compatDraft, api: selectedAPI)
    }

    private var compatErrorText: String? {
        guard case .failure(let error) = compatValidation else { return nil }
        return error.localizedDescription
    }

    private var effectiveModels: [ModelEndpointModel] {
        var list = modelEntries
        let pending = trimmedPendingModel
        if !pending.isEmpty, !list.contains(where: { $0.id == pending }) {
            list.append(ModelEndpointModel(id: pending))
        }
        return list
    }

    private var canProbe: Bool {
        guard !isProbing, !isSaving else { return false }
        if case .success? = urlValidation { return true }
        return false
    }

    private var canSave: Bool {
        guard !isSaving else { return false }
        guard case .success? = urlValidation else { return false }
        guard case .success = compatValidation else { return false }
        return !effectiveModels.isEmpty
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .cancel,
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                Router.finish(self)
            }
        )
        saveItem.primaryAction = UIAction(title: String(localized: "Save")) { [weak self] _ in
            self?.submitSave()
        }
        saveItem.style = .prominent
        saveItem.accessibilityIdentifier = "server.modelEndpoints.editor.save"
    }

    override func updateProperties() {
        saveItem.isEnabled = canSave
        let trailing = isSaving ? savingItem : saveItem
        if navigationItem.rightBarButtonItem !== trailing {
            navigationItem.rightBarButtonItem = trailing
        }
        isModalInPresentation = isSaving || isProbing
        super.updateProperties()
    }

    // MARK: - List

    override func sections() -> [ListSection<Section, Item>] {
        var endpointItems: [Item] = [.name, .api, .baseUrl]
        if urlErrorText != nil {
            endpointItems.append(.urlError)
        } else if destinationPreviewText != nil {
            endpointItems.append(.urlDestination)
        }

        var modelItems: [Item] = [.fetchModels]
        if probeErrorMessage != nil || probeSuccessMessage != nil {
            modelItems.append(.probeStatus)
        }
        modelItems.append(contentsOf: modelEntries.map { .model($0.id) })
        modelItems.append(.addModelInput)
        if !trimmedPendingModel.isEmpty {
            modelItems.append(.addModelButton)
        }

        var advancedItems: [Item] = [.compat]
        if compatErrorText != nil {
            advancedItems.append(.compatError)
        }

        var result: [ListSection<Section, Item>] = [
            ListSection(
                .endpoint,
                header: String(localized: "Endpoint"),
                footer: String(localized: "Use https:// for any host, or http:// only for Tailscale IP addresses and localhost."),
                items: endpointItems
            ),
            ListSection(
                .apiKey,
                header: String(localized: "API Key (Optional)"),
                footer: String(localized: "Stored in Keychain on this device and sent only to this endpoint. Never written to config files."),
                items: [.apiKey]
            ),
            ListSection(
                .models,
                header: String(localized: "Models"),
                footer: String(localized: "Tap Fetch Models to query /models, or add model IDs manually."),
                items: modelItems
            ),
            ListSection(
                .advanced,
                header: String(localized: "Advanced: Compat JSON"),
                footer: String(localized: "Optional pi compat JSON object, e.g. {\"thinkingFormat\": \"chat-template\", \"maxTokensField\": \"max_tokens\"}."),
                items: advancedItems
            ),
        ]

        if saveErrorMessage != nil {
            result.append(ListSection(.error, items: [.saveError]))
        }
        if existingEndpoint != nil, onDelete != nil {
            result.append(ListSection(.delete, items: [.delete]))
        }
        return result
    }

    override func showsHeader(for section: Section) -> Bool {
        switch section {
        case .endpoint, .apiKey, .models, .advanced: true
        case .error, .delete: false
        }
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .name, .baseUrl, .apiKey, .addModelInput, .compat:
            // Keep text input cells stable so typing never loses focus or selection.
            return AnyHashable(isSaving)
        case .api:
            return AnyHashable([AnyHashable(selectedAPI.rawValue), AnyHashable(isSaving)])
        case .urlError:
            return AnyHashable(urlErrorText)
        case .urlDestination:
            return AnyHashable(destinationPreviewText)
        case .fetchModels:
            return AnyHashable([AnyHashable(isProbing), AnyHashable(canProbe)])
        case .probeStatus:
            return AnyHashable([AnyHashable(probeErrorMessage), AnyHashable(probeSuccessMessage)])
        case .model(let id):
            let name = modelEntries.first { $0.id == id }?.name
            return AnyHashable([AnyHashable(id), AnyHashable(name), AnyHashable(isSaving)])
        case .addModelButton:
            return AnyHashable(trimmedPendingModel)
        case .compatError:
            return AnyHashable(compatErrorText)
        case .saveError:
            return AnyHashable(saveErrorMessage)
        case .delete:
            return AnyHashable(isSaving)
        }
    }

    // MARK: - Cell Registrations

    private lazy var textFieldCell = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, item in
        self?.configureTextField(cell, item: item)
    }

    private lazy var compatCell = UICollectionView.CellRegistration<ModelEndpointCompatTextViewCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            text: compatDraft,
            placeholder: #"{"thinkingFormat": "chat-template", "maxTokensField": "max_tokens"}"#,
            identifier: "server.modelEndpoints.editor.compat",
            textColor: palette.ui.fg,
            placeholderColor: palette.ui.comment,
            enabled: !isSaving,
            onChange: { [weak self] next in self?.compatDraft = next }
        )
    }

    override func prepareRegistrations() {
        _ = textFieldCell
        _ = compatCell
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .name, .baseUrl, .apiKey, .addModelInput:
            collectionView.dequeueConfiguredReusableCell(using: textFieldCell, for: indexPath, item: item)
        case .compat:
            collectionView.dequeueConfiguredReusableCell(using: compatCell, for: indexPath, item: item)
        default:
            cardCell(for: item, at: indexPath)
        }
    }

    private func configureTextField(_ cell: SSHTerminalTextFieldCell, item: Item) {
        let palette = palette
        switch item {
        case .name:
            cell.configure(
                text: nameDraft,
                placeholder: String(localized: "Mac Studio oMLX"),
                identifier: "server.modelEndpoints.editor.name",
                label: String(localized: "Name"),
                autocapitalization: .words,
                textColor: palette.ui.fg,
                labelColor: palette.ui.fg,
                enabled: !isSaving,
                returnKey: .next,
                onChange: { [weak self] text in self?.nameDraft = text }
            )
        case .baseUrl:
            cell.configure(
                text: baseURLDraft,
                placeholder: "https://mac-studio.example.ts.net:8444/v1",
                identifier: "server.modelEndpoints.editor.baseUrl",
                label: String(localized: "Base URL"),
                keyboard: .URL,
                textColor: palette.ui.fg,
                labelColor: palette.ui.fg,
                enabled: !isSaving,
                returnKey: .done,
                onChange: { [weak self] text in
                    self?.baseURLDraft = text
                    self?.probeErrorMessage = nil
                    self?.probeSuccessMessage = nil
                }
            )
        case .apiKey:
            let placeholder = existingEndpoint?.hasApiKey == true
                ? String(localized: "Leave blank to keep saved key")
                : String(localized: "Optional API key")
            cell.configure(
                text: apiKeyDraft,
                placeholder: placeholder,
                identifier: "server.modelEndpoints.editor.apiKey",
                isSecure: true,
                contentType: .password,
                textColor: palette.ui.fg,
                enabled: !isSaving,
                returnKey: .done,
                onChange: { [weak self] text in self?.apiKeyDraft = text }
            )
        case .addModelInput:
            cell.configure(
                text: pendingModelInput,
                placeholder: String(localized: "Add model ID (e.g. qwen4-35b-a3b)"),
                identifier: "server.modelEndpoints.editor.modelInput",
                textColor: palette.ui.fg,
                enabled: !isSaving,
                returnKey: .done,
                onReturn: { [weak self] in self?.commitPendingModelInput() },
                onChange: { [weak self] text in self?.pendingModelInput = text }
            )
        default:
            break
        }
    }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        switch item {
        case .api:
            ListScreen.staticRow(cell, identifier: "server.modelEndpoints.editor.api")
            let selected = selectedAPI
            let enabled = !isSaving
            let apiMenu = UIMenu(children: supportedAPIs.map { api in
                UIAction(
                    title: api.displayName,
                    state: api == selected ? .on : .off
                ) { [weak self] _ in
                    self?.selectedAPI = api
                }
            })
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 8, leading: 0, bottom: 8, trailing: 0)) {
                let title = ControlRowViews.label(String(localized: "Protocol"), style: .body, color: palette.ui.fg, lines: 1)
                let button = UIButton(type: .system)
                var config = UIButton.Configuration.plain()
                config.title = selected.displayName
                config.image = .scaledSymbol("chevron.up.chevron.down", style: .caption1)
                config.imagePlacement = .trailing
                config.imagePadding = 4
                config.baseForegroundColor = palette.ui.blue
                config.contentInsets = .zero
                button.configuration = config
                button.showsMenuAsPrimaryAction = true
                button.isEnabled = enabled
                button.accessibilityIdentifier = "server.modelEndpoints.editor.api.picker"
                button.menu = apiMenu
                button.setContentHuggingPriority(.required, for: .horizontal)
                button.setContentCompressionResistancePriority(.required, for: .horizontal)
                return ControlRowViews.stack(
                    [title, ControlRowViews.spacer(), button],
                    axis: .horizontal,
                    spacing: 12,
                    alignment: .center
                )
            }

        case .urlError:
            ListScreen.staticRow(cell, identifier: "server.modelEndpoints.editor.urlError")
            let message = urlErrorText ?? ""
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.symbolLabel(
                    message,
                    systemImage: "exclamationmark.triangle.fill",
                    style: .footnote,
                    color: palette.ui.red
                )
            }

        case .urlDestination:
            ListScreen.staticRow(cell, identifier: "server.modelEndpoints.editor.destination")
            let label = destinationPreviewText ?? ""
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.symbolLabel(
                    label,
                    systemImage: "network",
                    style: .footnote,
                    color: palette.ui.comment
                )
            }

        case .fetchModels:
            let probing = isProbing
            let enabled = canProbe
            let title = probing ? String(localized: "Fetching Models…") : String(localized: "Fetch Models")
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelEndpoints.editor.fetchModels",
                label: title,
                enabled: enabled
            ) { [weak self] in
                self?.runProbe()
            }
            var content = UIListContentConfiguration.cell()
            content.text = title
            content.textProperties.color = enabled ? palette.ui.blue : palette.ui.comment
            content.image = UIImage(systemName: "arrow.clockwise")
            content.imageProperties.tintColor = enabled ? palette.ui.blue : palette.ui.comment
            cell.contentConfiguration = content
            if probing {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessories = [.customView(configuration: .init(customView: spinner, placement: .trailing()))]
            }

        case .probeStatus:
            ListScreen.staticRow(cell, identifier: "server.modelEndpoints.editor.probeStatus")
            if let error = probeErrorMessage {
                cell.contentConfiguration = ControlViewContent {
                    ControlRowViews.symbolLabel(
                        error,
                        systemImage: "exclamationmark.triangle.fill",
                        style: .footnote,
                        color: palette.ui.red
                    )
                }
            } else if let success = probeSuccessMessage {
                cell.contentConfiguration = ControlViewContent {
                    ControlRowViews.symbolLabel(
                        success,
                        systemImage: "checkmark.circle.fill",
                        style: .footnote,
                        color: palette.ui.green
                    )
                }
            }

        case .model(let id):
            ListScreen.staticRow(cell, identifier: "server.modelEndpoints.editor.model.\(id)")
            let entry = modelEntries.first { $0.id == id }
            let enabled = !isSaving
            let removeAction = UIAction { [weak self] _ in
                self?.modelEntries.removeAll { $0.id == id }
            }
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                let title = ControlRowViews.label(entry?.name ?? id, style: .body, color: palette.ui.fg)
                let subtitle = entry?.name != nil && entry?.name != id
                    ? ControlRowViews.label(id, style: .caption1, color: palette.ui.comment)
                    : nil
                let text = ControlRowViews.stack([title, subtitle].compactMap(\.self), spacing: 2)
                let remove = UIButton(type: .system, primaryAction: removeAction)
                var config = UIButton.Configuration.plain()
                config.image = UIImage(systemName: "minus.circle.fill")
                config.baseForegroundColor = palette.ui.red
                config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 0)
                remove.configuration = config
                remove.isEnabled = enabled
                remove.accessibilityLabel = "Remove model \(id)"
                remove.setContentHuggingPriority(.required, for: .horizontal)
                remove.setContentCompressionResistancePriority(.required, for: .horizontal)
                return ControlRowViews.stack(
                    [text, ControlRowViews.spacer(), remove],
                    axis: .horizontal,
                    spacing: 8,
                    alignment: .center
                )
            }

        case .addModelButton:
            let modelId = trimmedPendingModel
            let title = String(localized: "Add \"\(modelId)\"")
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelEndpoints.editor.addModel",
                label: title
            ) { [weak self] in
                self?.commitPendingModelInput()
            }
            var content = UIListContentConfiguration.cell()
            content.text = title
            content.textProperties.color = palette.ui.blue
            content.image = UIImage(systemName: "plus.circle.fill")
            content.imageProperties.tintColor = palette.ui.blue
            cell.contentConfiguration = content

        case .compatError:
            ListScreen.staticRow(cell, identifier: "server.modelEndpoints.editor.compatError")
            let message = compatErrorText ?? ""
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.symbolLabel(
                    message,
                    systemImage: "exclamationmark.triangle.fill",
                    style: .footnote,
                    color: palette.ui.red
                )
            }

        case .saveError:
            ListScreen.staticRow(cell, identifier: "server.modelEndpoints.editor.error")
            let message = saveErrorMessage ?? ""
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.symbolLabel(
                    message,
                    systemImage: "exclamationmark.triangle.fill",
                    style: .footnote,
                    color: palette.ui.red
                )
            }

        case .delete:
            let enabled = !isSaving
            ListScreen.buttonRow(
                cell,
                identifier: "server.modelEndpoints.editor.delete",
                label: String(localized: "Delete Endpoint"),
                enabled: enabled
            ) { [weak self] in
                guard let self, let existing = self.existingEndpoint else { return }
                self.onDelete?(existing)
            }
            var content = UIListContentConfiguration.cell()
            content.text = String(localized: "Delete Endpoint")
            content.textProperties.color = enabled ? palette.ui.red : palette.ui.comment
            content.image = UIImage(systemName: "trash")
            content.imageProperties.tintColor = enabled ? palette.ui.red : palette.ui.comment
            cell.contentConfiguration = content

        case .name, .baseUrl, .apiKey, .addModelInput, .compat:
            break
        }
    }

    // MARK: - Actions

    private func commitPendingModelInput() {
        let pending = trimmedPendingModel
        guard !pending.isEmpty else { return }
        if !modelEntries.contains(where: { $0.id == pending }) {
            modelEntries.append(ModelEndpointModel(id: pending))
        }
        pendingModelInput = ""
        // Clear the live UITextField without dropping keyboard.
        for cell in collectionView.visibleCells {
            if let fieldCell = cell as? SSHTerminalTextFieldCell,
               fieldCell.textField.accessibilityIdentifier == "server.modelEndpoints.editor.modelInput" {
                fieldCell.textField.text = ""
            }
        }
    }

    private func runProbe() {
        guard canProbe else { return }
        view.endEditing(true)
        isProbing = true
        probeErrorMessage = nil
        probeSuccessMessage = nil

        let trimmedKey = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = ProbeModelEndpointRequest(
            api: selectedAPI,
            baseUrl: trimmedBaseURL,
            apiKey: trimmedKey.isEmpty ? nil : trimmedKey,
            endpointId: existingEndpoint?.id
        )
        Task { [weak self] in
            guard let self else { return }
            defer { self.isProbing = false }
            do {
                let response = try await self.onProbe(request)
                var added = 0
                for modelId in response.modelIds where !self.modelEntries.contains(where: { $0.id == modelId }) {
                    self.modelEntries.append(ModelEndpointModel(id: modelId))
                    added += 1
                }
                if response.modelIds.isEmpty {
                    self.probeSuccessMessage = String(localized: "Connected, but /models returned no models. Add model IDs manually.")
                } else if added == 0 {
                    self.probeSuccessMessage = String(localized: "Fetched \(response.modelIds.count) model(s) (all already listed).")
                } else {
                    self.probeSuccessMessage = String(localized: "Fetched \(response.modelIds.count) model(s).")
                }
            } catch {
                self.probeErrorMessage = error.localizedDescription
            }
        }
    }

    private func submitSave() {
        guard canSave else { return }
        guard case .success(let validatedURL)? = urlValidation else { return }
        guard case .success(let compat) = compatValidation else { return }
        view.endEditing(true)
        saveErrorMessage = nil

        let models = effectiveModels
        let resolvedName = trimmedName.isEmpty ? validatedURL.normalizedHost : trimmedName
        let endpointId = existingEndpoint?.id ?? Self.makeEndpointId(
            name: resolvedName,
            host: validatedURL.normalizedHost,
            existingIds: existingIds
        )
        let trimmedKey = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = PutModelEndpointRequest(
            name: resolvedName,
            api: selectedAPI,
            baseUrl: trimmedBaseURL,
            models: models,
            compat: compat
        )
        onSave(SavePayload(
            id: endpointId,
            request: request,
            apiKey: trimmedKey.isEmpty ? nil : trimmedKey
        ))
    }

    // MARK: - Helpers

    /// Generates a valid, unique endpoint slug from `name` (falling back to `host`),
    /// avoiding built-in provider ids and already-configured endpoint ids.
    static func makeEndpointId(name: String, host: String, existingIds: Set<String>) -> String {
        let reserved = PiDeviceCatalog.reservedCustomEndpointIds
        func slug(_ raw: String) -> String {
            var out = ""
            var lastWasDash = false
            for scalar in raw.lowercased().unicodeScalars {
                if (scalar.value >= 0x61 && scalar.value <= 0x7A) || (scalar.value >= 0x30 && scalar.value <= 0x39) {
                    out.unicodeScalars.append(scalar)
                    lastWasDash = false
                } else if !out.isEmpty, !lastWasDash {
                    out.append("-")
                    lastWasDash = true
                }
            }
            while out.hasSuffix("-") { out.removeLast() }
            if out.count > 48 { out = String(out.prefix(48)) }
            while out.hasSuffix("-") { out.removeLast() }
            return out
        }

        var base = slug(name)
        if base.isEmpty { base = slug(host) }
        if base.isEmpty { base = "endpoint" }
        if reserved.contains(base) { base = "custom-\(base)" }

        var candidate = base
        var suffix = 2
        while reserved.contains(candidate) || existingIds.contains(candidate) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private static func prettyJSON(_ compat: [String: JSONValue]?) -> String? {
        guard let compat, !compat.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(compat) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Multi-line monospaced JSON input cell for optional pi `compat` overrides.
private final class ModelEndpointCompatTextViewCell: UICollectionViewListCell, UITextViewDelegate {
    private let textView = UITextView()
    private let placeholderLabel = UILabel()
    private var onChange: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .clear
        textView.isScrollEnabled = false
        textView.font = .scaledMonospaced(.footnote)
        textView.adjustsFontForContentSizeCategory = true
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.delegate = self
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        textView.textContainer.lineFragmentPadding = 0

        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.font = .scaledMonospaced(.footnote)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.numberOfLines = 0
        placeholderLabel.isUserInteractionEnabled = false

        contentView.addSubview(textView)
        contentView.addSubview(placeholderLabel)
        let margins = contentView.layoutMarginsGuide
        let minHeight = textView.heightAnchor.constraint(greaterThanOrEqualToConstant: 72)
        minHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: contentView.topAnchor),
            textView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            minHeight,
            placeholderLabel.topAnchor.constraint(equalTo: textView.topAnchor, constant: 10),
            placeholderLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
            placeholderLabel.trailingAnchor.constraint(equalTo: textView.trailingAnchor),
        ])
        accessibilityElements = [textView]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        text: String,
        placeholder: String,
        identifier: String,
        textColor: UIColor,
        placeholderColor: UIColor,
        enabled: Bool,
        onChange: @escaping (String) -> Void
    ) {
        self.onChange = onChange
        if !textView.isFirstResponder, textView.text != text {
            textView.text = text
        }
        textView.textColor = textColor
        textView.isEditable = enabled
        textView.accessibilityIdentifier = identifier
        placeholderLabel.text = placeholder
        placeholderLabel.textColor = placeholderColor.withAlphaComponent(0.75)
        placeholderLabel.isHidden = !(textView.text ?? "").isEmpty
    }

    func textViewDidChange(_ textView: UITextView) {
        let current = textView.text ?? ""
        placeholderLabel.isHidden = !current.isEmpty
        onChange?(current)
    }
}
