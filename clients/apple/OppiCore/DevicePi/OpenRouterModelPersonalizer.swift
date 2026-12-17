import Foundation
import OSLog

private let logger = Logger(subsystem: "dev.chenda.Oppi", category: "OpenRouterCatalog")

/// Personalizes OpenRouter's bundled model catalog using `GET https://openrouter.ai/api/v1/models/user`,
/// dropping models the stored key may not use (for example, models outside the account's zero-data-retention
/// policy). Only the allowed model ids and fetch timestamp are cached in Application Support — never the key.
///
/// Mirrors `@earendil-works/pi-ai`'s `personalizeOpenRouterCatalog`:
/// - Refreshes in the background after an OpenRouter key is saved.
/// - Refreshes when `GET /models` is read and the cache is absent or older than one day (`ttl`).
/// - Refuses HTTP redirects so the bearer key is never forwarded to another host, treating 3xx as failure.
/// - On transient failure (network error, timeout, 3xx, 5xx, malformed JSON), keeps returning the last good
///   cached allow-list when one exists, and backs off (`failureBackoff`) before retrying.
/// - Falls back to the full bundled OpenRouter catalog (`nil`) only when there is no cache or on 401/403/404.
actor OpenRouterModelPersonalizer: DeviceModelCatalogPersonalizing {
    static let providerId = "openrouter"
    static let defaultEndpoint = URL(string: "https://openrouter.ai/api/v1/models/user")!
    static let defaultTTL: TimeInterval = 24 * 60 * 60
    static let defaultFailureBackoff: TimeInterval = 5 * 60
    static let requestTimeout: TimeInterval = 15

    private static let fallbackToFullCatalogStatuses: Set<Int> = [401, 403, 404]

    typealias FetchHandler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    struct CacheEntry: Codable, Sendable, Equatable {
        let fetchedAt: TimeInterval
        let allowedModelIds: [String]
    }

    private enum RefreshOutcome: Sendable {
        case updated(Set<String>)
        case dropCacheAndUseBundled
        case transientFailure
        case cancelled
    }

    /// Refuses every HTTP redirect so `Authorization: Bearer <key>` is never sent to another host.
    private final class RedirectBlockingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let credentialStore: any DeviceProviderCredentialStoring
    private let cacheURL: URL
    private let endpoint: URL
    private let ttl: TimeInterval
    private let failureBackoff: TimeInterval
    private let now: @Sendable () -> Date
    private let fetch: FetchHandler

    private var hasLoadedDiskCache = false
    private var cached: CacheEntry?
    private var lastFailureAt: TimeInterval?
    private var inFlight: Task<Set<String>?, Never>?
    private var generation: UInt64 = 0

    init(
        credentialStore: any DeviceProviderCredentialStoring,
        cacheURL: URL,
        endpoint: URL = OpenRouterModelPersonalizer.defaultEndpoint,
        ttl: TimeInterval = OpenRouterModelPersonalizer.defaultTTL,
        failureBackoff: TimeInterval = OpenRouterModelPersonalizer.defaultFailureBackoff,
        now: @escaping @Sendable () -> Date = { Date() },
        fetch: FetchHandler? = nil
    ) {
        self.credentialStore = credentialStore
        self.cacheURL = cacheURL
        self.endpoint = endpoint
        self.ttl = ttl
        self.failureBackoff = failureBackoff
        self.now = now
        self.fetch = fetch ?? Self.makeURLSessionFetch()
    }

    func allowedModelIds(for providerId: String) async -> Set<String>? {
        guard providerId == Self.providerId else { return nil }
        loadDiskCacheIfNeeded()

        let currentTime = now().timeIntervalSince1970
        if let entry = cached {
            let age = currentTime - entry.fetchedAt
            if age >= 0, age < ttl {
                return Set(entry.allowedModelIds)
            }
        }
        if let failedAt = lastFailureAt {
            let elapsed = currentTime - failedAt
            if elapsed >= 0, elapsed < failureBackoff {
                return cached.map { Set($0.allowedModelIds) }
            }
        }
        return await refreshNow()
    }

    func cachedAllowedModelIds(for providerId: String) async -> Set<String>? {
        guard providerId == Self.providerId else { return nil }
        loadDiskCacheIfNeeded()
        return cached.map { Set($0.allowedModelIds) }
    }

    func clearCache(for providerId: String) async {
        guard providerId == Self.providerId else { return }
        invalidateCache()
    }

    // MARK: - Private

    private func invalidateCache() {
        generation &+= 1
        inFlight?.cancel()
        inFlight = nil
        cached = nil
        lastFailureAt = nil
        hasLoadedDiskCache = true
        try? FileManager.default.removeItem(at: cacheURL)
    }

    private func loadDiskCacheIfNeeded() {
        guard !hasLoadedDiskCache else { return }
        hasLoadedDiskCache = true
        guard FileManager.default.fileExists(atPath: cacheURL.path),
              let data = try? Data(contentsOf: cacheURL),
              let entry = try? JSONDecoder().decode(CacheEntry.self, from: data) else {
            return
        }
        cached = entry
    }

    private func refreshNow() async -> Set<String>? {
        if let existing = inFlight {
            return await existing.value
        }

        let currentGeneration = generation
        let task = Task<Set<String>?, Never> { [weak self, credentialStore, endpoint, fetch] in
            let outcome = await Self.performFetch(
                credentialStore: credentialStore,
                endpoint: endpoint,
                fetch: fetch
            )
            guard let self else { return nil }
            return await self.finishRefresh(outcome, generation: currentGeneration)
        }
        inFlight = task
        return await task.value
    }

    private func finishRefresh(
        _ outcome: RefreshOutcome,
        generation requestGeneration: UInt64
    ) -> Set<String>? {
        guard generation == requestGeneration else {
            return cached.map { Set($0.allowedModelIds) }
        }
        inFlight = nil

        switch outcome {
        case .updated(let ids):
            lastFailureAt = nil
            let entry = CacheEntry(
                fetchedAt: now().timeIntervalSince1970,
                allowedModelIds: ids.sorted()
            )
            cached = entry
            hasLoadedDiskCache = true
            Self.writeCache(entry, to: cacheURL)
            return ids

        case .dropCacheAndUseBundled:
            cached = nil
            hasLoadedDiskCache = true
            try? FileManager.default.removeItem(at: cacheURL)
            lastFailureAt = now().timeIntervalSince1970
            return nil

        case .transientFailure:
            lastFailureAt = now().timeIntervalSince1970
            return cached.map { Set($0.allowedModelIds) }

        case .cancelled:
            return cached.map { Set($0.allowedModelIds) }
        }
    }

    private static func performFetch(
        credentialStore: any DeviceProviderCredentialStoring,
        endpoint: URL,
        fetch: FetchHandler
    ) async -> RefreshOutcome {
        guard let token = await Self.readBearerToken(from: credentialStore) else {
            return .dropCacheAndUseBundled
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await fetch(request)
            guard !Task.isCancelled else { return .cancelled }
            if fallbackToFullCatalogStatuses.contains(response.statusCode) {
                logger.warning("OpenRouter /models/user returned HTTP \(response.statusCode, privacy: .public); falling back to bundled catalog")
                return .dropCacheAndUseBundled
            }
            guard response.statusCode == 200 else {
                logger.warning("OpenRouter /models/user returned HTTP \(response.statusCode, privacy: .public); keeping cached allow-list if present")
                return .transientFailure
            }
            guard let ids = Self.parseAllowedModelIds(from: data) else {
                logger.warning("OpenRouter /models/user returned invalid JSON shape; keeping cached allow-list if present")
                return .transientFailure
            }
            return .updated(ids)
        } catch {
            if Task.isCancelled {
                return .cancelled
            }
            logger.warning("OpenRouter /models/user request failed; keeping cached allow-list if present")
            return .transientFailure
        }
    }

    private static func readBearerToken(
        from store: any DeviceProviderCredentialStoring
    ) async -> String? {
        guard let credential = try? await store.credential(for: providerId) else {
            return nil
        }
        let token: String
        switch credential {
        case .apiKey(let key):
            token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        case .oauth(let oauth):
            token = oauth.access.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return token.isEmpty ? nil : token
    }

    private static func parseAllowedModelIds(from data: Data) -> Set<String>? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["data"] as? [Any] else {
            return nil
        }
        var ids: Set<String> = []
        for item in items {
            if let record = item as? [String: Any], let id = record["id"] as? String, !id.isEmpty {
                ids.insert(id)
            }
        }
        return ids
    }

    private static func writeCache(_ entry: CacheEntry, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(entry) else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            logger.warning("Failed to persist OpenRouter allowed-models cache")
        }
    }

    /// Builds a `FetchHandler` backed by an ephemeral `URLSession` that refuses all redirects.
    /// Accepts a custom `URLSessionConfiguration` so tests can stub responses through `URLProtocol`.
    static func makeURLSessionFetch(
        configuration baseConfiguration: URLSessionConfiguration? = nil
    ) -> FetchHandler {
        let delegate = RedirectBlockingDelegate()
        return { request in
            let config: URLSessionConfiguration
            if let baseConfiguration {
                config = baseConfiguration
            } else {
                config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = requestTimeout
                config.httpCookieStorage = nil
                config.urlCache = nil
            }
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            return (data, http)
        }
    }
}
