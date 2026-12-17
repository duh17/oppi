import Foundation

/// Typed errors surfaced by `DeviceProviderAuthHandler`.
///
/// Mirrors the server's `ProviderAuthError` HTTP status codes and messages, and
/// never includes credential secret values.
enum DeviceProviderAuthError: LocalizedError, Equatable, Sendable {
    case badRequest(String)
    case notFound(String)
    case notImplemented(String)
    case storage(DeviceCredentialStoreError)

    var statusCode: Int {
        switch self {
        case .badRequest:
            400
        case .notFound:
            404
        case .notImplemented:
            501
        case .storage(let error):
            switch error {
            case .invalidProviderId, .emptyCredential:
                400
            default:
                500
            }
        }
    }

    var errorDescription: String? {
        switch self {
        case .badRequest(let message), .notFound(let message), .notImplemented(let message):
            message
        case .storage(let error):
            error.localizedDescription
        }
    }
}

/// Mountable `/provider-auth/*` handler for the on-device Pi host.
///
/// Answers the exact wire contract that `APIClient+ProviderAuth.swift` and
/// `ModelProvidersViewController` speak to a remote Oppi server:
/// - `GET /provider-auth/status`
/// - `PUT /provider-auth/api-key`
/// - `DELETE /provider-auth/:providerId`
/// - `POST /provider-auth/flows` and `/provider-auth/flows/:flowId*` (clean 400/404/501
///   responses until on-device OAuth sign-in is added)
///
/// Credential secrets are written straight to `DeviceProviderCredentialStoring` and never
/// returned by `listStatus()`, logged, or echoed in error messages.
struct DeviceProviderAuthHandler: Sendable {
    private static let validLaunchModes: Set<String> = [
        ProviderAuthFlowSnapshot.LaunchMode.serverBrowser.rawValue,
        ProviderAuthFlowSnapshot.LaunchMode.phoneBrowser.rawValue,
        ProviderAuthFlowSnapshot.LaunchMode.none.rawValue,
    ]

    private let credentialStore: any DeviceProviderCredentialStoring
    private let catalogSource: any DeviceModelCatalogSource
    private let onCredentialsChanged: (@Sendable () async -> Void)?
    private let onProviderCredentialChanged: (@Sendable (_ providerId: String, _ hasCredential: Bool) async -> Void)?

    init(
        credentialStore: any DeviceProviderCredentialStoring,
        catalogSource: any DeviceModelCatalogSource,
        onCredentialsChanged: (@Sendable () async -> Void)? = nil,
        onProviderCredentialChanged: (@Sendable (_ providerId: String, _ hasCredential: Bool) async -> Void)? = nil
    ) {
        self.credentialStore = credentialStore
        self.catalogSource = catalogSource
        self.onCredentialsChanged = onCredentialsChanged
        self.onProviderCredentialChanged = onProviderCredentialChanged
    }

    // MARK: - Typed Operations

    func listStatus() async throws -> [ProviderAuthProviderStatus] {
        let providers = try await catalogSource.supportedProviders()
        let stored: [DeviceProviderCredentialMetadata]
        do {
            stored = try credentialStore.list()
        } catch let error as DeviceCredentialStoreError {
            throw DeviceProviderAuthError.storage(error)
        }

        let providersById = Dictionary(
            providers.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let credentialsById = Dictionary(
            stored.map { ($0.providerId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let allIds = Set(providersById.keys).union(credentialsById.keys)

        return allIds
            .map { providerId in
                let info = providersById[providerId]
                let credential = credentialsById[providerId]
                let isAvailable = credential != nil || info?.requiresCredential == false
                return ProviderAuthProviderStatus(
                    id: providerId,
                    name: info?.name ?? providerDisplayLabel(providerId),
                    supportsApiKey: info?.supportsApiKey ?? true,
                    oauth: info?.oauth,
                    authenticated: isAvailable,
                    credentialType: credential?.kind.providerAuthType,
                    expiresAt: credential?.expiresAt.map(Double.init),
                    maskedKey: nil,
                    destination: info?.destination
                )
            }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    func setAPIKey(providerId: String, key: String) async throws {
        let normalizedProviderId = providerId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalizedProviderId.isEmpty else {
            throw DeviceProviderAuthError.badRequest("providerId is required")
        }
        guard !normalizedKey.isEmpty else {
            throw DeviceProviderAuthError.badRequest("key is required")
        }

        let providers = try await catalogSource.supportedProviders()
        guard let provider = providers.first(where: { $0.id == normalizedProviderId }),
              provider.supportsApiKey else {
            throw DeviceProviderAuthError.notFound("Unknown API-key provider: \(normalizedProviderId)")
        }

        do {
            try credentialStore.save(.apiKey(normalizedKey), for: normalizedProviderId)
        } catch let error as DeviceCredentialStoreError {
            throw DeviceProviderAuthError.storage(error)
        }
        await onProviderCredentialChanged?(normalizedProviderId, true)
        await onCredentialsChanged?()
    }

    func removeCredential(providerId: String) async throws {
        let normalizedProviderId = providerId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedProviderId.isEmpty else {
            throw DeviceProviderAuthError.badRequest("providerId is required")
        }

        do {
            try credentialStore.delete(for: normalizedProviderId)
        } catch let error as DeviceCredentialStoreError {
            throw DeviceProviderAuthError.storage(error)
        }
        await onProviderCredentialChanged?(normalizedProviderId, false)
        await onCredentialsChanged?()
    }

    // MARK: - HTTP Route Dispatch

    /// Handles `/provider-auth/*` requests. Returns `nil` for paths or methods
    /// outside the provider-auth route table so the host can continue routing.
    func handle(
        method: String,
        path: String,
        body: Data? = nil
    ) async -> DeviceHostRouteResponse? {
        let cleanPath = DeviceHostRoutePath.stripQuery(from: path)
        guard cleanPath.hasPrefix("/provider-auth") else {
            return nil
        }

        let upperMethod = method.uppercased()
        do {
            if cleanPath == "/provider-auth/status", upperMethod == "GET" {
                let providers = try await listStatus()
                return .json(StatusResponse(providers: providers))
            }

            if cleanPath == "/provider-auth/api-key", upperMethod == "PUT" {
                let request = try Self.decodeBody(SetAPIKeyRequest.self, from: body)
                try await setAPIKey(
                    providerId: request.providerId ?? "",
                    key: request.key ?? ""
                )
                return .json(OKResponse(ok: true))
            }

            if cleanPath == "/provider-auth/flows", upperMethod == "POST" {
                return try await handleStartFlow(body: body)
            }

            if let subresource = Self.parseFlowSubresource(cleanPath) {
                switch (upperMethod, subresource) {
                case ("GET", .status),
                     ("POST", .promptResponse),
                     ("POST", .manualCode),
                     ("POST", .cancel):
                    throw DeviceProviderAuthError.notFound("Flow not found")
                default:
                    return nil
                }
            }

            if upperMethod == "DELETE", let rawProviderId = Self.singleSegmentAfterPrefix(cleanPath) {
                guard let decodedProviderId = rawProviderId.removingPercentEncoding else {
                    throw DeviceProviderAuthError.badRequest("Invalid providerId")
                }
                try await removeCredential(providerId: decodedProviderId)
                return .json(OKResponse(ok: true))
            }

            return nil
        } catch let error as DeviceProviderAuthError {
            return .error(statusCode: error.statusCode, message: error.localizedDescription)
        } catch let error as DeviceCredentialStoreError {
            return .error(statusCode: 500, message: error.localizedDescription)
        } catch {
            return .error(statusCode: 500, message: "Internal error")
        }
    }

    private func handleStartFlow(body: Data?) async throws -> DeviceHostRouteResponse {
        let request = try Self.decodeBody(StartFlowRequest.self, from: body)
        let providerId = (request.providerId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerId.isEmpty else {
            throw DeviceProviderAuthError.badRequest("providerId is required")
        }

        let launchMode = request.launchMode ?? ProviderAuthFlowSnapshot.LaunchMode.serverBrowser.rawValue
        guard Self.validLaunchModes.contains(launchMode) else {
            throw DeviceProviderAuthError.badRequest("Invalid launchMode")
        }

        let providers = try await catalogSource.supportedProviders()
        guard let provider = providers.first(where: { $0.id == providerId }),
              provider.oauth != nil else {
            throw DeviceProviderAuthError.notFound("Unknown OAuth provider: \(providerId)")
        }

        throw DeviceProviderAuthError.notImplemented("OAuth sign-in is not available on this device yet")
    }

    // MARK: - Private Helpers

    private struct StatusResponse: Encodable {
        let providers: [ProviderAuthProviderStatus]
    }

    private struct OKResponse: Encodable {
        let ok: Bool
    }

    private struct SetAPIKeyRequest: Decodable {
        let providerId: String?
        let key: String?
    }

    private struct StartFlowRequest: Decodable {
        let providerId: String?
        let launchMode: String?
    }

    private enum FlowSubresource {
        case status
        case promptResponse
        case manualCode
        case cancel
    }

    private static func decodeBody<T: Decodable>(_ type: T.Type, from data: Data?) throws -> T {
        let payload = data.flatMap { $0.isEmpty ? nil : $0 } ?? Data("{}".utf8)
        // Never surface Foundation's DecodingError description, which can quote
        // raw request JSON (including secrets).
        guard let decoded = try? JSONDecoder().decode(type, from: payload) else {
            throw DeviceProviderAuthError.badRequest("Invalid request body")
        }
        return decoded
    }

    private static func singleSegmentAfterPrefix(_ path: String) -> String? {
        let prefix = "/provider-auth/"
        guard path.hasPrefix(prefix) else { return nil }
        let remainder = path.dropFirst(prefix.count)
        guard !remainder.isEmpty, !remainder.contains("/") else { return nil }
        return String(remainder)
    }

    private static func parseFlowSubresource(_ path: String) -> FlowSubresource? {
        let prefix = "/provider-auth/flows/"
        guard path.hasPrefix(prefix) else { return nil }
        let remainder = path.dropFirst(prefix.count)
        let parts = remainder.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts[0].isEmpty else { return nil }
        if parts.count == 1 {
            return .status
        }
        guard parts.count == 2 else { return nil }
        switch parts[1] {
        case "prompt-response":
            return .promptResponse
        case "manual-code":
            return .manualCode
        case "cancel":
            return .cancel
        default:
            return nil
        }
    }
}
