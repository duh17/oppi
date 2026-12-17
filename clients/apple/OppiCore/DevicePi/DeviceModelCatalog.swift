import Foundation

/// Transport-agnostic HTTP response produced by on-device host route handlers.
///
/// The in-process device host can mount `DeviceProviderAuthHandler` and
/// `DeviceModelCatalog` directly by forwarding `(method, path, body)` and
/// writing `statusCode`, `contentType`, and `body` onto its response channel.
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

/// Static capabilities of a model provider offered by the on-device Pi runtime.
struct DeviceProviderDescriptor: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let supportsApiKey: Bool
    let oauth: ProviderAuthOAuthCapabilities?

    /// Default provider per owner decision 2026-12-16: Anthropic with API key first;
    /// subscription sign-in (OAuth) next.
    static let anthropicDefault = Self(
        id: "anthropic",
        name: "Anthropic",
        supportsApiKey: true,
        oauth: nil
    )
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
/// credential in `DeviceProviderCredentialStoring`, normalizing entries to the exact
/// `GET /models` response shape expected by `APIClient.listModels()` and `ModelPickerViewController`.
///
/// Only reads credential metadata (`list()`); secret values never enter catalog building.
struct DeviceModelCatalog: Sendable {
    private static let fallbackContextWindow = 200_000

    private let source: any DeviceModelCatalogSource
    private let credentialStore: any DeviceProviderCredentialStoring
    private let defaultModel: (@Sendable () -> DeviceDefaultModelRef?)?

    init(
        source: any DeviceModelCatalogSource,
        credentialStore: any DeviceProviderCredentialStoring,
        defaultModel: (@Sendable () -> DeviceDefaultModelRef?)? = nil
    ) {
        self.source = source
        self.credentialStore = credentialStore
        self.defaultModel = defaultModel
    }

    func listModelsResponse() async throws -> DeviceModelsResponse {
        let credentials = try credentialStore.list()
        guard !credentials.isEmpty else {
            return DeviceModelsResponse(models: [])
        }
        let credentialsByProvider = Dictionary(
            credentials.map { ($0.providerId, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let rawModels = try await source.catalogModels()
        let configuredDefault = defaultModel?()

        var seenIds: Set<String> = []
        var models: [ModelInfo] = []
        for raw in rawModels {
            guard let credential = credentialsByProvider[raw.provider] else {
                continue
            }
            let normalized = Self.normalize(
                raw,
                credential: credential,
                defaultModel: configuredDefault
            )
            if seenIds.insert(normalized.id).inserted {
                models.append(normalized)
            }
        }
        return DeviceModelsResponse(models: models)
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
        credential: DeviceProviderCredentialMetadata,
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
            authKind: credential.kind.modelAuthKind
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
