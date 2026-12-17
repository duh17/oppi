import Foundation
import PiDeviceKit

/// Persisted non-secret configuration for a user-configured custom model endpoint.
/// API keys are NEVER stored here; they live exclusively in `DeviceProviderCredentialStoring`
/// (Keychain) keyed by `providerId == endpoint.id`.
struct StoredModelEndpoint: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let name: String
    let api: CustomEndpointApi
    let baseUrl: String
    let models: [ModelEndpointModel]
    let compat: [String: JSONValue]?

    init(
        id: String,
        name: String,
        api: CustomEndpointApi,
        baseUrl: String,
        models: [ModelEndpointModel],
        compat: [String: JSONValue]? = nil
    ) {
        self.id = id
        self.name = name
        self.api = api
        self.baseUrl = baseUrl
        self.models = models
        self.compat = compat
    }

    /// Host-derived structured destination for picker headers, Providers rows, and consent copy.
    var destination: ModelDestination? {
        Self.destination(forBaseURL: baseUrl)
    }

    static func destination(forBaseURL baseUrl: String) -> ModelDestination? {
        guard case .success(let validated) = PiEndpointURLPolicy.validate(urlString: baseUrl) else {
            return nil
        }
        let kind: ModelDestination.Kind = validated.destinationKind == .network ? .network : .cloud
        return ModelDestination(kind: kind, name: validated.normalizedHost)
    }

    /// Whether compat or explicit model config enables thinking levels for `model`.
    func supportsReasoning(for model: ModelEndpointModel) -> Bool {
        if let explicit = model.reasoning { return explicit }
        guard let compat else { return false }
        return compat["thinkingFormat"] != nil
            || compat["chatTemplateKwargs"] != nil
            || compat["forceAdaptiveThinking"] == .bool(true)
    }

    /// Projects to the wire `ModelEndpoint` shape, combining host-derived destination and key status.
    func wireEndpoint(hasApiKey: Bool) -> ModelEndpoint {
        ModelEndpoint(
            id: id,
            name: name,
            api: api,
            baseUrl: baseUrl,
            models: models,
            compat: compat,
            hasApiKey: hasApiKey,
            destination: destination
        )
    }
}

/// Thread-safe persistence seam for on-device custom model endpoint configurations.
protocol DeviceModelEndpointStoring: Sendable {
    func list() -> [StoredModelEndpoint]
    func get(id: String) -> StoredModelEndpoint?
    func upsert(_ endpoint: StoredModelEndpoint) throws
    @discardableResult
    func delete(id: String) throws -> Bool
}

/// File-backed custom endpoint store in `Application Support/Oppi/DeviceHost/model-endpoints.json`.
/// Uses atomic writes and never persists API keys.
final class FileDeviceModelEndpointStore: DeviceModelEndpointStoring, @unchecked Sendable {
    private struct FilePayload: Codable {
        var version: Int = 1
        var endpoints: [StoredModelEndpoint] = []
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var endpointsById: [String: StoredModelEndpoint]

    init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
        let loaded = Self.loadFromDisk(url: fileURL)
        self.endpointsById = Dictionary(
            loaded.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    func list() -> [StoredModelEndpoint] {
        lock.withLock {
            endpointsById.values.sorted {
                $0.id.localizedStandardCompare($1.id) == .orderedAscending
            }
        }
    }

    func get(id: String) -> StoredModelEndpoint? {
        lock.withLock { endpointsById[id] }
    }

    func upsert(_ endpoint: StoredModelEndpoint) throws {
        try lock.withLock {
            var next = endpointsById
            next[endpoint.id] = endpoint
            try persistLocked(next)
            endpointsById = next
        }
    }

    @discardableResult
    func delete(id: String) throws -> Bool {
        try lock.withLock {
            guard endpointsById[id] != nil else { return false }
            var next = endpointsById
            next.removeValue(forKey: id)
            try persistLocked(next)
            endpointsById = next
            return true
        }
    }

    private func persistLocked(_ map: [String: StoredModelEndpoint]) throws {
        let sorted = map.values.sorted {
            $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
        let payload = FilePayload(endpoints: sorted)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }

    private static func loadFromDisk(url: URL) -> [StoredModelEndpoint] {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(FilePayload.self, from: data) else {
            return []
        }
        return decoded.endpoints
    }
}

/// In-memory custom endpoint store for isolated unit tests.
final class InMemoryDeviceModelEndpointStore: DeviceModelEndpointStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var endpointsById: [String: StoredModelEndpoint]

    init(initial: [StoredModelEndpoint] = []) {
        self.endpointsById = Dictionary(
            initial.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    func list() -> [StoredModelEndpoint] {
        lock.withLock {
            endpointsById.values.sorted {
                $0.id.localizedStandardCompare($1.id) == .orderedAscending
            }
        }
    }

    func get(id: String) -> StoredModelEndpoint? {
        lock.withLock { endpointsById[id] }
    }

    func upsert(_ endpoint: StoredModelEndpoint) throws {
        lock.withLock { endpointsById[endpoint.id] = endpoint }
    }

    @discardableResult
    func delete(id: String) throws -> Bool {
        lock.withLock { endpointsById.removeValue(forKey: id) != nil }
    }
}
