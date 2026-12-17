import Foundation
import PiDeviceKit

/// Transport-agnostic HTTP response produced by on-device host route handlers.
///
/// The in-process device host mounts `DeviceModelCatalog` and `DeviceModelEndpointsHandler` directly by
/// forwarding `(method, path, body)` and writing `statusCode`, `contentType`, and `body` onto its response channel.
struct DeviceHostRouteResponse: Sendable, Equatable {
    let statusCode: Int
    let contentType: String
    let body: Data

    static func json<Value: Encodable>(_ value: Value, statusCode: Int = 200) -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return Self(statusCode: statusCode, contentType: "application/json", body: data)
    }

    static func error(statusCode: Int, message: String) -> Self {
        struct ErrorBody: Encodable {
            let error: String
        }
        return json(ErrorBody(error: message), statusCode: statusCode)
    }
}

/// Shared path matching helpers for the device host route handlers.
enum DeviceHostRoutePath {
    /// Strips any `?query` suffix from a request path before route matching.
    static func stripQuery(from path: String) -> String {
        if let queryStart = path.firstIndex(of: "?") {
            return String(path[..<queryStart])
        }
        return path
    }
}

/// A model provider the on-device Pi runtime offers, as `GET /models` needs it.
///
/// The built-ins mirror the JS provider host's `/provider-auth/status` rows (ids and destinations), which
/// `DeviceProviderHostTests` pins: the server's model catalog this would reuse is built on pi-coding-agent's
/// model registry, which does not run in JavaScriptCore.
struct DeviceProviderDescriptor: Sendable, Equatable, Identifiable {
    let id: String
    let destination: ModelDestination?
    /// Fixed provider-local default model id used when no user default is saved
    /// (for example, `"claude-sonnet-5-5"` for Anthropic or `"anthropic/claude-sonnet-5.5"`
    /// for OpenRouter), so session creation never picks a floating alias or blocks on the network.
    let defaultModelId: String?
    /// Whether this provider needs a stored credential before its models appear in `GET /models`.
    /// False for user-configured custom endpoints (whose API key is optional).
    let requiresCredential: Bool

    init(
        id: String,
        destination: ModelDestination? = nil,
        defaultModelId: String? = nil,
        requiresCredential: Bool = true
    ) {
        self.id = id
        self.destination = destination
        self.defaultModelId = defaultModelId
        self.requiresCredential = requiresCredential
    }

    /// Anthropic (API key) on This iPhone.
    static let anthropicDefault = Self(
        id: "anthropic",
        destination: ModelDestination(kind: .cloud, name: "Anthropic"),
        defaultModelId: PiDeviceCatalog.defaultAnthropicModelId
    )

    /// OpenAI (Sign in with ChatGPT or API key) on This iPhone.
    static let openAIDefault = Self(
        id: "openai",
        destination: ModelDestination(kind: .cloud, name: "OpenAI"),
        defaultModelId: PiDeviceCatalog.defaultOpenAIModelId
    )

    /// OpenRouter (API key) on This iPhone.
    static let openRouterDefault = Self(
        id: "openrouter",
        destination: ModelDestination(
            kind: .cloud,
            name: "OpenRouter",
            forwardsTo: .modelHost
        ),
        defaultModelId: PiDeviceCatalog.defaultOpenRouterModelId
    )
}

/// Optional per-provider model allow-list filter (for example, OpenRouter's `GET /models/user`).
/// Returning `nil` keeps the provider's full bundled catalog.
protocol DeviceModelCatalogPersonalizing: Sendable {
    func allowedModelIds(for providerId: String) async -> Set<String>?
    /// Returns any already-cached allow-list without performing a network request.
    func cachedAllowedModelIds(for providerId: String) async -> Set<String>?
    func clearCache(for providerId: String) async
}

/// Optional default model pointer (matching the server's `DefaultModelRef`).
struct DeviceDefaultModelRef: Sendable, Equatable {
    let provider: String
    let modelId: String
}

/// Wire response shape for `GET /models`, matching the server's `{ "models": [...] }`.
struct DeviceModelsResponse: Codable, Sendable, Equatable {
    let models: [ModelInfo]
}

/// Supplies the device runtime's known providers and unfiltered model catalog
/// (for example, the pi-ai catalog bundled inside `PiDeviceKit`) without coupling
/// credential storage or route handlers to JavaScriptCore.
///
/// `catalogModels()` returns provider-local model ids: `ModelInfo.id` is the id
/// within `ModelInfo.provider`, never prefixed with `provider/` (even when the
/// id itself contains a slash, such as pi-ai's `openrouter/auto`).
protocol DeviceModelCatalogSource: Sendable {
    func supportedProviders() async throws -> [DeviceProviderDescriptor]
    func catalogModels() async throws -> [ModelInfo]
}

/// Filters a `DeviceModelCatalogSource` to providers that currently have a stored
/// credential in `DeviceProviderCredentialStoring`, applying optional per-provider
/// personalization (such as OpenRouter's `/models/user`), and normalizing entries to the exact
/// `GET /models` response shape expected by `APIClient.listModels()` and `ModelPickerViewController`.
///
/// Catalog building itself only reads credential metadata (`list()`); secret values never enter
/// response payloads or caches.
struct DeviceModelCatalog: Sendable {
    private static let fallbackContextWindow = 200_000

    private let source: any DeviceModelCatalogSource
    private let credentialStore: any DeviceProviderCredentialStoring
    private let defaultModel: (@Sendable () -> DeviceDefaultModelRef?)?
    private let personalizer: (any DeviceModelCatalogPersonalizing)?

    init(
        source: any DeviceModelCatalogSource,
        credentialStore: any DeviceProviderCredentialStoring,
        defaultModel: (@Sendable () -> DeviceDefaultModelRef?)? = nil,
        personalizer: (any DeviceModelCatalogPersonalizing)? = nil
    ) {
        self.source = source
        self.credentialStore = credentialStore
        self.defaultModel = defaultModel
        self.personalizer = personalizer
    }

    func listModelsResponse() async throws -> DeviceModelsResponse {
        let credentials = try credentialStore.list()
        let credentialsByProvider = Dictionary(
            credentials.map { ($0.providerId, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let providers = try await source.supportedProviders()
        let providersById = Dictionary(
            providers.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let keylessProviderIds = Set(providers.filter { !$0.requiresCredential }.map(\.id))
        let availableProviderIds = Set(credentialsByProvider.keys).union(keylessProviderIds)
        guard !availableProviderIds.isEmpty else {
            return DeviceModelsResponse(models: [])
        }

        var allowedIdsByProvider: [String: Set<String>] = [:]
        if let personalizer {
            for providerId in credentialsByProvider.keys {
                if let allowed = await personalizer.allowedModelIds(for: providerId) {
                    allowedIdsByProvider[providerId] = allowed
                }
            }
        }

        let rawModels = try await source.catalogModels()
        let effectiveDefault = defaultModel?() ?? Self.fallbackDefaultModel(
            providers: providers,
            availableProviderIds: availableProviderIds,
            rawModels: rawModels,
            allowedIdsByProvider: allowedIdsByProvider
        )

        var seenIds: Set<String> = []
        var models: [ModelInfo] = []
        for raw in rawModels {
            let credential = credentialsByProvider[raw.provider]
            let descriptor = providersById[raw.provider]
            guard credential != nil || descriptor?.requiresCredential == false else {
                continue
            }
            if let allowedIds = allowedIdsByProvider[raw.provider], !allowedIds.contains(raw.id) {
                continue
            }
            let normalized = Self.normalize(
                raw,
                credential: credential,
                providerDescriptor: descriptor,
                defaultModel: effectiveDefault
            )
            if seenIds.insert(normalized.id).inserted {
                models.append(normalized)
            }
        }
        return DeviceModelsResponse(models: models)
    }

    /// Resolves the canonical `provider/modelId` for a new session without touching the network
    /// or picking a floating `~...-latest` alias.
    func defaultModelIdForNewSession() async throws -> String? {
        if let configured = defaultModel?() {
            let provider = configured.provider.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelId = configured.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !provider.isEmpty, !modelId.isEmpty {
                return modelId.hasPrefix("\(provider)/") ? modelId : "\(provider)/\(modelId)"
            }
        }

        let credentials = try credentialStore.list()
        let authenticatedProviderIds = Set(credentials.map(\.providerId))

        let providers = try await source.supportedProviders()
        let keylessProviderIds = Set(providers.filter { !$0.requiresCredential }.map(\.id))
        let availableProviderIds = authenticatedProviderIds.union(keylessProviderIds)
        guard !availableProviderIds.isEmpty else { return nil }

        var cachedAllowedIdsByProvider: [String: Set<String>] = [:]
        if let personalizer {
            for providerId in authenticatedProviderIds {
                if let allowed = await personalizer.cachedAllowedModelIds(for: providerId) {
                    cachedAllowedIdsByProvider[providerId] = allowed
                }
            }
        }

        let rawModels = try await source.catalogModels()
        if let fallback = Self.fallbackDefaultModel(
            providers: providers,
            availableProviderIds: availableProviderIds,
            rawModels: rawModels,
            allowedIdsByProvider: cachedAllowedIdsByProvider
        ) {
            return "\(fallback.provider)/\(fallback.modelId)"
        }

        let availableModels = rawModels.filter { model in
            guard availableProviderIds.contains(model.provider) else { return false }
            if let allowedIds = cachedAllowedIdsByProvider[model.provider] {
                return allowedIds.contains(model.id)
            }
            return true
        }
        guard !availableModels.isEmpty else { return nil }
        let chosen = availableModels.first(where: \.isDefault)
            ?? availableModels.first(where: { !$0.id.hasPrefix("~") })
            ?? availableModels.first
        return chosen.map { "\($0.provider)/\($0.id)" }
    }

    private static func fallbackDefaultModel(
        providers: [DeviceProviderDescriptor],
        availableProviderIds: Set<String>,
        rawModels: [ModelInfo],
        allowedIdsByProvider: [String: Set<String>]
    ) -> DeviceDefaultModelRef? {
        for provider in providers where availableProviderIds.contains(provider.id) {
            guard let modelId = provider.defaultModelId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !modelId.isEmpty else {
                continue
            }
            if let allowedIds = allowedIdsByProvider[provider.id], !allowedIds.contains(modelId) {
                let allowedModels = rawModels.filter {
                    $0.provider == provider.id && allowedIds.contains($0.id)
                }
                if let chosen = Self.fallbackAllowedModel(in: allowedModels, providerId: provider.id) {
                    return DeviceDefaultModelRef(provider: provider.id, modelId: chosen.id)
                }
                continue
            }
            return DeviceDefaultModelRef(provider: provider.id, modelId: modelId)
        }
        return nil
    }

    /// When a provider's default model is excluded by its allow-list (for example, an OpenRouter
    /// zero-data-retention policy), prefer the first allowed Anthropic Sonnet for OpenRouter,
    /// else the first allowed model (avoiding floating `~...-latest` aliases when possible).
    private static func fallbackAllowedModel(
        in allowedModels: [ModelInfo],
        providerId: String
    ) -> ModelInfo? {
        guard !allowedModels.isEmpty else { return nil }
        if providerId == OpenRouterModelPersonalizer.providerId,
           let sonnet = allowedModels.first(where: { Self.isOpenRouterAnthropicSonnet($0.id) }) {
            return sonnet
        }
        return allowedModels.first(where: { !$0.id.hasPrefix("~") }) ?? allowedModels.first
    }

    private static func isOpenRouterAnthropicSonnet(_ modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.hasPrefix("anthropic/") && lower.contains("sonnet") && !lower.contains(":batch")
    }

    /// Mountable HTTP handler for `GET /models`. Returns `nil` for other routes.
    func handle(method: String, path: String) async -> DeviceHostRouteResponse? {
        let cleanPath = DeviceHostRoutePath.stripQuery(from: path)
        guard cleanPath == "/models", method.uppercased() == "GET" else {
            return nil
        }

        do {
            return .json(try await listModelsResponse())
        } catch let error as DeviceCredentialStoreError {
            return .error(statusCode: 500, message: error.localizedDescription)
        } catch {
            return .error(statusCode: 500, message: "Failed to load models")
        }
    }

    private static func normalize(
        _ raw: ModelInfo,
        credential: DeviceProviderCredentialMetadata?,
        providerDescriptor: DeviceProviderDescriptor?,
        defaultModel: DeviceDefaultModelRef?
    ) -> ModelInfo {
        let canonicalId = "\(raw.provider)/\(raw.id)"
        let shortId = raw.id
        let name = raw.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = name.isEmpty ? shortId : name
        let contextWindow = raw.contextWindow > 0 ? raw.contextWindow : fallbackContextWindow
        let thinkingLevels = raw.thinkingLevels.flatMap { $0.isEmpty ? nil : $0 }
        let isDefault: Bool
        if let defaultModel {
            isDefault = matchesDefaultModel(
                provider: raw.provider,
                shortModelId: shortId,
                canonicalId: canonicalId,
                defaultModel: defaultModel
            )
        } else {
            isDefault = raw.isDefault
        }

        return ModelInfo(
            id: canonicalId,
            name: resolvedName,
            provider: raw.provider,
            contextWindow: contextWindow,
            thinkingLevels: thinkingLevels,
            isDefault: isDefault,
            authKind: credential?.kind.modelAuthKind,
            destination: raw.destination ?? providerDescriptor?.destination
        )
    }

    private static func matchesDefaultModel(
        provider: String,
        shortModelId: String,
        canonicalId: String,
        defaultModel: DeviceDefaultModelRef
    ) -> Bool {
        let defaultProvider = defaultModel.provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultId = defaultModel.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !defaultProvider.isEmpty, !defaultId.isEmpty, defaultProvider == provider else {
            return false
        }
        return shortModelId == defaultId || canonicalId == defaultId
    }

}
