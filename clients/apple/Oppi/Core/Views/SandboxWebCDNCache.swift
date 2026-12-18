import CryptoKit
import Foundation

/// A cached, immutable CDN response stored on disk.
struct SandboxWebCDNCachedResponse: Equatable, Sendable {
    let body: Data
    let contentType: String
    /// The final `oppi-cdn://` URL after any validated CDN redirects, used as
    /// the `HTTPURLResponse.url` so WebKit resolves relative imports against it.
    let finalURL: URL
}

/// Errors produced by `SandboxWebCDNLoader`.
enum SandboxWebCDNFetchError: Error, Equatable, Sendable {
    case offline
    case disallowedRedirect(String)
    case httpStatus(Int)
    case disallowedContentType(String)
    case responseTooLarge
    case transport(String)
}

/// Abstraction over CDN cache lookup + native HTTPS fetch for unit testability.
protocol SandboxWebCDNLoading: Sendable {
    func cachedResponse(for validated: SandboxWebCDNPolicy.ValidatedURL) async -> SandboxWebCDNCachedResponse?
    func fetchAndCache(_ validated: SandboxWebCDNPolicy.ValidatedURL) async throws -> SandboxWebCDNCachedResponse
}

/// On-device actor-isolated cache for immutable, version-pinned CDN assets.
///
/// Stored under the app's `Caches/OppiCDNCache` directory (or an injected directory
/// for tests). Each entry is written atomically as a single binary envelope:
/// `[8-byte magic "OPPICDN1"][4-byte big-endian JSON length][UTF-8 metadata JSON][body bytes]`.
/// When total stored bytes exceed `maxBytes`, the oldest entries are evicted first.
actor SandboxWebCDNCache {
    static let defaultMaxBytes = 100 * 1024 * 1024
    private static let magic = Data("OPPICDN1".utf8)

    private struct Metadata: Codable, Sendable {
        let canonicalKey: String
        let finalURL: String
        let contentType: String
    }

    private struct IndexEntry: Sendable {
        let fileName: String
        let size: Int
        let sequence: UInt64
    }

    static let shared: SandboxWebCDNCache = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #if DEBUG
        if let customDir = ProcessInfo.processInfo.environment["OPPI_E2E_CDN_CACHE_DIR"], !customDir.isEmpty {
            let dir = customDir.hasPrefix("/")
                ? URL(fileURLWithPath: customDir, isDirectory: true)
                : caches.appendingPathComponent(customDir, isDirectory: true)
            return SandboxWebCDNCache(directoryURL: dir, maxBytes: defaultMaxBytes)
        }
        #endif
        let dir = caches.appendingPathComponent("OppiCDNCache", isDirectory: true)
        return SandboxWebCDNCache(directoryURL: dir, maxBytes: defaultMaxBytes)
    }()

    let directoryURL: URL
    let maxBytes: Int

    private var indexLoaded = false
    private var entriesByFileName: [String: IndexEntry] = [:]
    private var totalStoredBytes = 0
    private var nextSequence: UInt64 = 1

    init(directoryURL: URL, maxBytes: Int = defaultMaxBytes) {
        self.directoryURL = directoryURL
        self.maxBytes = max(0, maxBytes)
    }

    /// Reads a cached response by canonical URL key, or nil on miss or corrupt file.
    func get(canonicalKey: String) -> SandboxWebCDNCachedResponse? {
        ensureIndexLoaded()
        let fileName = Self.fileName(for: canonicalKey)
        let fileURL = directoryURL.appendingPathComponent(fileName)
        guard let raw = try? Data(contentsOf: fileURL) else {
            if let stale = entriesByFileName.removeValue(forKey: fileName) {
                totalStoredBytes = max(0, totalStoredBytes - stale.size)
            }
            return nil
        }
        guard let decoded = Self.decodeEnvelope(raw), decoded.metadata.canonicalKey == canonicalKey else {
            removeFile(named: fileName)
            return nil
        }
        guard let finalURL = URL(string: decoded.metadata.finalURL) else {
            removeFile(named: fileName)
            return nil
        }
        return SandboxWebCDNCachedResponse(
            body: decoded.body,
            contentType: decoded.metadata.contentType,
            finalURL: finalURL
        )
    }

    /// Atomically stores a response and evicts oldest entries to stay within `maxBytes`.
    func put(canonicalKey: String, response: SandboxWebCDNCachedResponse) {
        ensureIndexLoaded()
        let metadata = Metadata(
            canonicalKey: canonicalKey,
            finalURL: response.finalURL.absoluteString,
            contentType: response.contentType
        )
        guard let envelope = Self.encodeEnvelope(metadata: metadata, body: response.body) else { return }
        guard envelope.count <= maxBytes else { return }

        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }

        let fileName = Self.fileName(for: canonicalKey)
        let fileURL = directoryURL.appendingPathComponent(fileName)
        do {
            try envelope.write(to: fileURL, options: .atomic)
        } catch {
            return
        }

        if let existing = entriesByFileName[fileName] {
            totalStoredBytes = max(0, totalStoredBytes - existing.size)
        }
        let seq = nextSequence
        nextSequence &+= 1
        entriesByFileName[fileName] = IndexEntry(fileName: fileName, size: envelope.count, sequence: seq)
        totalStoredBytes += envelope.count

        evictOldestIfNeeded(protecting: fileName)
    }

    func totalBytes() -> Int {
        ensureIndexLoaded()
        return totalStoredBytes
    }

    func entryCount() -> Int {
        ensureIndexLoaded()
        return entriesByFileName.count
    }

    private func ensureIndexLoaded() {
        guard !indexLoaded else { return }
        indexLoaded = true
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var loaded: [(fileName: String, size: Int, date: Date)] = []
        for url in urls where url.pathExtension == "cdn" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true
            else { continue }
            let size = values.fileSize ?? 0
            let date = values.contentModificationDate ?? .distantPast
            loaded.append((url.lastPathComponent, size, date))
        }
        loaded.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.fileName < rhs.fileName
        }

        for item in loaded {
            let seq = nextSequence
            nextSequence &+= 1
            entriesByFileName[item.fileName] = IndexEntry(fileName: item.fileName, size: item.size, sequence: seq)
            totalStoredBytes += item.size
        }
        evictOldestIfNeeded(protecting: nil)
    }

    private func evictOldestIfNeeded(protecting protectedFileName: String?) {
        guard totalStoredBytes > maxBytes else { return }
        let ordered = entriesByFileName.values.sorted { $0.sequence < $1.sequence }
        for entry in ordered {
            guard totalStoredBytes > maxBytes else { break }
            if entry.fileName == protectedFileName { continue }
            removeFile(named: entry.fileName)
        }
    }

    private func removeFile(named fileName: String) {
        let fileURL = directoryURL.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: fileURL)
        if let removed = entriesByFileName.removeValue(forKey: fileName) {
            totalStoredBytes = max(0, totalStoredBytes - removed.size)
        }
    }

    static func fileName(for canonicalKey: String) -> String {
        let digest = SHA256.hash(data: Data(canonicalKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).cdn"
    }

    private static func encodeEnvelope(metadata: Metadata, body: Data) -> Data? {
        guard let metaJSON = try? JSONEncoder().encode(metadata),
              metaJSON.count <= Int(UInt32.max)
        else { return nil }
        var lengthBE = UInt32(metaJSON.count).bigEndian
        var out = Data(capacity: magic.count + 4 + metaJSON.count + body.count)
        out.append(magic)
        withUnsafeBytes(of: &lengthBE) { out.append(contentsOf: $0) }
        out.append(metaJSON)
        out.append(body)
        return out
    }

    private static func decodeEnvelope(_ data: Data) -> (metadata: Metadata, body: Data)? {
        let headerSize = magic.count + 4
        guard data.count >= headerSize, data.prefix(magic.count) == magic else { return nil }
        let lengthSlice = data[magic.count..<headerSize]
        var lengthBE: UInt32 = 0
        withUnsafeMutableBytes(of: &lengthBE) { dest in
            _ = lengthSlice.copyBytes(to: dest)
        }
        let metaLength = Int(UInt32(bigEndian: lengthBE))
        let metaEnd = headerSize + metaLength
        guard metaLength > 0, metaEnd <= data.count else { return nil }
        let metaSlice = data[headerSize..<metaEnd]
        guard let metadata = try? JSONDecoder().decode(Metadata.self, from: metaSlice) else { return nil }
        let body = Data(data[metaEnd...])
        return (metadata, body)
    }
}

/// Fetches pinned CDN assets natively with strict isolation (ephemeral session,
/// no cookies/credentials/cache/headers, redirect validation, response size and
/// MIME guards) and stores 200 responses in `SandboxWebCDNCache`.
actor SandboxWebCDNLoader: SandboxWebCDNLoading {
    static let shared = SandboxWebCDNLoader(cache: .shared)

    private let cache: SandboxWebCDNCache
    private let session: URLSession
    private let maxResponseBytes: Int
    private let offlineOverride: (@Sendable () -> Bool)?
    /// Deduplicates concurrent network fetches for the same canonical URL.
    private var inFlight: [String: Task<SandboxWebCDNCachedResponse, any Error>] = [:]

    init(
        cache: SandboxWebCDNCache,
        sessionConfiguration: URLSessionConfiguration? = nil,
        maxResponseBytes: Int = SandboxWebCDNPolicy.maxResponseBytes,
        offlineOverride: (@Sendable () -> Bool)? = nil
    ) {
        self.cache = cache
        self.maxResponseBytes = maxResponseBytes
        self.offlineOverride = offlineOverride
        let config = sessionConfiguration ?? Self.makeSessionConfiguration()
        self.session = URLSession(configuration: config)
    }

    /// Ephemeral session configuration satisfying the CDN fetch contract:
    /// no cookies, no credential storage, no URLCache, no default headers, bounded timeouts.
    static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpAdditionalHeaders = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = SandboxWebCDNPolicy.requestTimeout
        config.timeoutIntervalForResource = SandboxWebCDNPolicy.resourceTimeout
        return config
    }

    /// Test-only deterministic offline switch used by simulator E2E tests (Debug builds only).
    private var isForcedOffline: Bool {
        if let offlineOverride { return offlineOverride() }
        #if DEBUG
        let info = ProcessInfo.processInfo
        return info.arguments.contains("--sandbox-web-cdn-offline")
            || info.environment["OPPI_E2E_CDN_OFFLINE"] == "1"
        #else
        return false
        #endif
    }

    func cachedResponse(for validated: SandboxWebCDNPolicy.ValidatedURL) async -> SandboxWebCDNCachedResponse? {
        await cache.get(canonicalKey: validated.canonicalKey)
    }

    func fetchAndCache(_ validated: SandboxWebCDNPolicy.ValidatedURL) async throws -> SandboxWebCDNCachedResponse {
        let key = validated.canonicalKey
        if let hit = await cache.get(canonicalKey: key) {
            return hit
        }
        if let existing = inFlight[key] {
            return try await existing.value
        }

        let forcedOffline = isForcedOffline
        let session = session
        let maxResponseBytes = maxResponseBytes
        let cache = cache

        let task = Task<SandboxWebCDNCachedResponse, any Error> {
            if forcedOffline {
                throw SandboxWebCDNFetchError.offline
            }
            let response = try await Self.performFetch(
                validated: validated,
                session: session,
                maxResponseBytes: maxResponseBytes
            )
            await cache.put(canonicalKey: key, response: response)
            return response
        }
        inFlight[key] = task
        defer { inFlight.removeValue(forKey: key) }
        return try await task.value
    }

    private static func performFetch(
        validated: SandboxWebCDNPolicy.ValidatedURL,
        session: URLSession,
        maxResponseBytes: Int
    ) async throws -> SandboxWebCDNCachedResponse {
        var request = URLRequest(url: validated.httpsURL)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = SandboxWebCDNPolicy.requestTimeout

        let fetchDelegate = CDNFetchTaskDelegate(
            initialValidated: validated,
            maxRedirects: SandboxWebCDNPolicy.maxRedirects,
            maxResponseBytes: maxResponseBytes
        )
        let dataTask = session.dataTask(with: request)
        dataTask.delegate = fetchDelegate

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                fetchDelegate.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            dataTask.cancel()
        }
    }
}

/// Per-task `URLSessionDataDelegate` that enforces redirect validation, status 200,
/// MIME refusal (`text/html`), and streaming chunk byte limits without byte-by-byte iteration.
private final class CDNFetchTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let initialValidated: SandboxWebCDNPolicy.ValidatedURL
    private let maxRedirects: Int
    private let maxResponseBytes: Int

    private let lock = NSLock()
    private var continuation: CheckedContinuation<SandboxWebCDNCachedResponse, any Error>?
    private var hopCount = 0
    private var failureError: SandboxWebCDNFetchError?
    private var responseContentType: String?
    private var finalValidated: SandboxWebCDNPolicy.ValidatedURL
    private var body = Data()

    init(
        initialValidated: SandboxWebCDNPolicy.ValidatedURL,
        maxRedirects: Int,
        maxResponseBytes: Int
    ) {
        self.initialValidated = initialValidated
        self.finalValidated = initialValidated
        self.maxRedirects = maxRedirects
        self.maxResponseBytes = maxResponseBytes
    }

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<SandboxWebCDNCachedResponse, any Error>
    ) {
        lock.withLock { self.continuation = continuation }
        task.resume()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let exceeded = lock.withLock { () -> Bool in
            hopCount += 1
            if hopCount > maxRedirects {
                failureError = .disallowedRedirect("Exceeded maximum of \(maxRedirects) CDN redirects")
                return true
            }
            return false
        }
        if exceeded {
            completionHandler(nil)
            return
        }

        guard let targetURL = request.url else {
            lock.withLock { failureError = .disallowedRedirect("Missing redirect Location URL") }
            completionHandler(nil)
            return
        }

        switch SandboxWebCDNPolicy.validate(httpsURL: targetURL) {
        case .allowed(let validated):
            lock.withLock { finalValidated = validated }
            var clean = URLRequest(url: validated.httpsURL)
            clean.httpMethod = "GET"
            clean.httpShouldHandleCookies = false
            clean.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            clean.timeoutInterval = SandboxWebCDNPolicy.requestTimeout
            completionHandler(clean)
        case .unpinned(_, _, let reason), .refused(let reason):
            lock.withLock { failureError = .disallowedRedirect("Redirect refused: \(reason)") }
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let disposition: URLSession.ResponseDisposition = lock.withLock {
            if failureError != nil {
                return .cancel
            }
            guard let http = response as? HTTPURLResponse else {
                failureError = .transport("Non-HTTP response")
                return .cancel
            }
            guard http.statusCode == 200 else {
                failureError = .httpStatus(http.statusCode)
                return .cancel
            }
            if let finalHTTPURL = http.url, finalHTTPURL != finalValidated.httpsURL {
                guard case .allowed(let checked) = SandboxWebCDNPolicy.validate(httpsURL: finalHTTPURL) else {
                    failureError = .disallowedRedirect("Final URL failed CDN policy")
                    return .cancel
                }
                finalValidated = checked
            }
            let rawContentType = http.value(forHTTPHeaderField: "Content-Type")
            let resolvedContentType = Self.normalizedContentType(rawContentType, path: finalValidated.path)
            guard SandboxWebCDNPolicy.isAllowedResponseContentType(resolvedContentType) else {
                failureError = .disallowedContentType(resolvedContentType)
                return .cancel
            }
            if http.expectedContentLength > Int64(maxResponseBytes) {
                failureError = .responseTooLarge
                return .cancel
            }
            responseContentType = resolvedContentType
            if http.expectedContentLength > 0 && http.expectedContentLength <= Int64(maxResponseBytes) {
                body.reserveCapacity(Int(http.expectedContentLength))
            }
            return .allow
        }
        completionHandler(disposition)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflow = lock.withLock { () -> Bool in
            if failureError != nil { return true }
            if body.count + data.count > maxResponseBytes {
                failureError = .responseTooLarge
                return true
            }
            body.append(data)
            return false
        }
        if overflow {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (cont, outcome): (
            CheckedContinuation<SandboxWebCDNCachedResponse, any Error>?,
            Result<SandboxWebCDNCachedResponse, any Error>
        ) = lock.withLock {
            let c = continuation
            continuation = nil
            let result: Result<SandboxWebCDNCachedResponse, any Error>
            if let failureError {
                result = .failure(failureError)
            } else if let error {
                result = .failure(SandboxWebCDNFetchError.transport(error.localizedDescription))
            } else {
                let contentType = Self.normalizedContentType(responseContentType, path: finalValidated.path)
                if !SandboxWebCDNPolicy.isAllowedResponseContentType(contentType) {
                    result = .failure(SandboxWebCDNFetchError.disallowedContentType(contentType))
                } else {
                    result = .success(SandboxWebCDNCachedResponse(
                        body: body,
                        contentType: contentType,
                        finalURL: finalValidated.oppiCDNURL
                    ))
                }
            }
            return (c, result)
        }
        cont?.resume(with: outcome)
    }

    private static func normalizedContentType(_ raw: String?, path: String) -> String {
        if let raw {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return SandboxWebMIME.contentTypeHeader(for: SandboxWebMIME.mimeType(forPath: path))
    }
}
