import Foundation
import WebKit

/// `WKURLSchemeHandler` for both `oppi-view://<view-host>/` and `oppi-cdn://<cdn-host>/`:
/// - `oppi-view://<id>/page/<rel>` from the view's confined `PageSource` (no blanket JS/CSS text replace;
///   only HTML passes through `SandboxWebHost.hostedPage`)
/// - `oppi-view://<id>/lib/<name>/<version>/<path>` from bundled web libraries in `libraries.json`
/// - `oppi-view://<id>/oppi/notices` JSON notices for this view (blocked/unpinned CDN addresses and
///   offline bundled-version fallbacks)
/// - `oppi-view://<id>/oppi/storage` what this view's pages stored
/// - `oppi-cdn://<cdn-host>/<path>` allowlisted CDN assets: served instantly from the bundle when the
///   pinned version matches (or an unpinned address names a bundled library), otherwise served from the
///   immutable on-device CDN cache or fetched natively under `SandboxWebCDNPolicy` (falling back to the
///   bundled copy with an on-page notice when offline for a different version of a bundled library)
///
/// Every response, whatever its type or status, carries the view's `Content-Security-Policy` header
/// and `Cache-Control: no-store`. Offline, every response also carries `Access-Control-Allow-Origin: *`, and
/// `oppi-cdn://` ones always do. Those use the final post-redirect `oppi-cdn://` URL on `HTTPURLResponse` so WebKit resolves relative
/// module imports against the final URL.
///
/// WebKit calls `start` and `stop` on the main thread; every task's state is main-actor-only.
@MainActor
final class SandboxWebSchemeHandler: NSObject, WKURLSchemeHandler {
    enum NoticeKind: String, Equatable, Sendable {
        case error
        case info
    }

    struct PageNotice: Equatable, Sendable {
        let text: String
        let kind: NoticeKind
        let isBlockedRequest: Bool
    }

    private struct EntryOverride: Sendable {
        let relativePath: String
        let html: String
    }

    private struct SchemeResponse: Sendable {
        let statusCode: Int
        let mimeType: String
        let contentTypeHeader: String?
        let body: Data
        let responseURL: URL?

        init(
            statusCode: Int,
            mimeType: String,
            contentTypeHeader: String? = nil,
            body: Data,
            responseURL: URL? = nil
        ) {
            self.statusCode = statusCode
            self.mimeType = mimeType
            self.contentTypeHeader = contentTypeHeader
            self.body = body
            self.responseURL = responseURL
        }

        static let forbidden = Self(statusCode: 403, mimeType: "text/plain", body: Data("Forbidden".utf8))
        static let notFound = Self(statusCode: 404, mimeType: "text/plain", body: Data("Not Found".utf8))
    }

    let viewHost: String
    /// True only after the person explicitly confirmed "Allow Internet for This Page?".
    var allowInternet: Bool = false {
        didSet {
            if allowInternet != oldValue {
                notices.removeAll()
            }
        }
    }

    /// The offline policy every response carries.
    private let offlinePolicy: String
    private let pageSource: any PageSource
    private let manifest: SandboxWebLibraryManifest
    private let libraryResourceRootURL: URL?
    private let cdnLoader: any SandboxWebCDNLoading
    private let maxUncachedCDNFetches: Int
    private let maxUncachedCDNBytes: Int
    private let maxConcurrentUncachedCDNFetches: Int

    /// Bundled library bare-specifier mappings (used both offline and when internet is allowed).
    private let bundledImports: [String: String]
    /// Bundled library mappings plus the four CDN origin prefixes -> `oppi-cdn://<host>/` (offline mode).
    private let offlineHostImports: [String: String]

    /// Notices recorded for this view, oldest first, deduplicated by text.
    private var notices: [PageNotice] = []
    /// What the view's pages store (`PageStorage`), which each reads as it starts.
    var pageStorage: PageStorage?
    private static let noticeLimit = 20

    /// Distinct uncached CDN canonical keys fetched during this handler's lifetime (survives reloads).
    private var uncachedCDNKeys: Set<String> = []
    /// Distinct uncached CDN canonical keys already charged to `uncachedCDNBytes`.
    private var countedUncachedByteKeys: Set<String> = []
    /// Cumulative uncached CDN download bytes during this handler's lifetime (survives reloads).
    private var uncachedCDNBytes = 0
    /// Uncached CDN fetches holding a slot; at most `maxConcurrentUncachedCDNFetches`.
    /// Capping them bounds how far the byte budget, charged only after a fetch
    /// finishes, can be overshot.
    private var uncachedCDNFetchesInFlight = 0
    /// Uncached CDN fetches waiting for a slot, oldest first. `stop` removes its task's
    /// waiter and resumes it with `false`; a freed slot resumes the oldest with `true`.
    private var uncachedCDNFetchWaiters: [(taskID: ObjectIdentifier, continuation: CheckedContinuation<Bool, Never>)] = []

    private var entryOverride: EntryOverride?
    /// Requests WebKit started and has not stopped; only these get a response.
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(
        viewHost: String = SandboxWebHost.makeViewHost(),
        pageSource: any PageSource,
        manifest: SandboxWebLibraryManifest = .loadBundled(),
        libraryResourceRootURL: URL? = Bundle.main.resourceURL,
        cdnLoader: any SandboxWebCDNLoading = SandboxWebCDNLoader.shared,
        maxUncachedCDNFetches: Int = SandboxWebCDNPolicy.maxUncachedFetchesPerView,
        maxUncachedCDNBytes: Int = SandboxWebCDNPolicy.maxUncachedBytesPerView,
        maxConcurrentUncachedCDNFetches: Int = SandboxWebCDNPolicy.maxConcurrentUncachedFetchesPerView,
        entryRelativePath: String? = nil,
        entryHTMLOverride: String? = nil,
        framedBy ancestor: String = "'none'"
    ) {
        self.offlinePolicy = SandboxWebHost.hostedDocumentContentSecurityPolicy(viewHost: viewHost, framedBy: ancestor)
        self.viewHost = viewHost
        self.pageSource = pageSource
        self.manifest = manifest
        self.libraryResourceRootURL = libraryResourceRootURL
        self.cdnLoader = cdnLoader
        self.maxUncachedCDNFetches = maxUncachedCDNFetches
        self.maxUncachedCDNBytes = maxUncachedCDNBytes
        self.maxConcurrentUncachedCDNFetches = maxConcurrentUncachedCDNFetches

        let bundled = manifest.imports(forViewHost: viewHost)
        self.bundledImports = bundled
        var offline = bundled
        for host in SandboxWebCDN.hosts {
            let prefix = SandboxWebCDN.routePrefix(host: host)
            for scheme in ["https", "http"] {
                offline["\(scheme)://\(host)/"] = prefix
            }
        }
        self.offlineHostImports = offline

        if let entryRelativePath,
           let entryHTMLOverride,
           let normalized = try? SandboxWebPathConfinement.normalizeRelativePath(entryRelativePath) {
            self.entryOverride = EntryOverride(relativePath: normalized, html: entryHTMLOverride)
        }
        super.init()
    }

    /// Updates the in-memory HTML returned for the entry file (e.g. live draft /
    /// updated HTML string) while sibling assets continue loading from `pageSource`.
    func updateEntryHTMLOverride(relativePath: String, html: String?) {
        if let html,
           let normalized = try? SandboxWebPathConfinement.normalizeRelativePath(relativePath) {
            entryOverride = EntryOverride(relativePath: normalized, html: html)
        } else {
            entryOverride = nil
        }
    }

    /// Clears recorded notices when starting a fresh page reload.
    /// Per-handler uncached CDN fetch and byte budgets survive reloads for this handler's lifetime.
    func resetForReload() {
        notices.removeAll()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        guard let route = try? SandboxWebPathConfinement.parseSchemeRoute(from: url, expectedHost: viewHost) else {
            send(.forbidden, to: urlSchemeTask, url: url)
            return
        }

        switch route {
        case .storage:
            guard let pageStorage else { return send(.notFound, to: urlSchemeTask, url: url) }
            send(SchemeResponse(statusCode: 200, mimeType: "application/json", body: pageStorage.kept), to: urlSchemeTask, url: url)
            return

        case .notices:
            let payload: [String: Any] = [
                "notices": notices.map { notice in
                    [
                        "text": notice.text,
                        "kind": notice.kind.rawValue,
                        "blocked": notice.isBlockedRequest,
                    ]
                },
            ]
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(#"{"notices":[]}"#.utf8)
            send(SchemeResponse(statusCode: 200, mimeType: "application/json", body: body), to: urlSchemeTask, url: url)
            return

        case .cdn(let cdnURL):
            handleCDNRequest(cdnURL: cdnURL, urlSchemeTask: urlSchemeTask)
            return

        case .page, .lib:
            startPageOrLibTask(route: route, url: url, urlSchemeTask: urlSchemeTask)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTasks.removeValue(forKey: taskID)?.cancel()
        if let index = uncachedCDNFetchWaiters.firstIndex(where: { $0.taskID == taskID }) {
            uncachedCDNFetchWaiters.remove(at: index).continuation.resume(returning: false)
        }
    }

    // MARK: - Page and bundled library serving

    private func startPageOrLibTask(
        route: SandboxWebRoute,
        url: URL,
        responseURL: URL? = nil,
        urlSchemeTask: any WKURLSchemeTask
    ) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        let override = entryOverride
        let pageSource = pageSource
        let manifest = manifest
        let libraryResourceRootURL = libraryResourceRootURL
        let allowInternet = allowInternet
        let hostImports = allowInternet ? bundledImports : offlineHostImports
        let viewHost = viewHost

        activeTasks[taskID] = Task { [weak self] in
            var response = await Self.response(
                for: route,
                override: override,
                pageSource: pageSource,
                manifest: manifest,
                libraryResourceRootURL: libraryResourceRootURL,
                viewHost: viewHost,
                hostImports: hostImports,
                allowInternet: allowInternet
            )
            if let responseURL, response.statusCode == 200 {
                response = SchemeResponse(
                    statusCode: response.statusCode,
                    mimeType: response.mimeType,
                    contentTypeHeader: response.contentTypeHeader,
                    body: response.body,
                    responseURL: responseURL
                )
            }
            // WebKit forbids answering a stopped task. `stop` cancels this work and
            // drops its entry; a cancelled run must not take the entry of a later
            // task that reuses the same identity.
            guard !Task.isCancelled, let self, self.activeTasks.removeValue(forKey: taskID) != nil else { return }
            self.send(response, to: urlSchemeTask, url: url)
        }
    }

    private func bundledLibraryURL(name: String, version: String, relativePath: String) -> URL? {
        var components = URLComponents()
        components.scheme = SandboxWebHost.viewScheme
        components.host = viewHost
        components.path = "/lib/\(name)/\(version)/\(relativePath)"
        return components.url
    }

    // MARK: - CDN routing, cache, native fetch, and offline fallback

    private func handleCDNRequest(cdnURL: URL, urlSchemeTask: any WKURLSchemeTask) {
        switch SandboxWebCDNPolicy.validate(oppiCDNURL: cdnURL) {
        case .refused:
            recordNotice(
                "Blocked: \(Self.displayHTTPSURL(cdnURL))",
                kind: .error,
                isBlockedRequest: true
            )
            send(.forbidden, to: urlSchemeTask, url: cdnURL)

        case .unpinned(let host, let path, _):
            // An unpinned address is served from the bundle when it names a bundled library,
            // preserving offline behavior; otherwise it is refused with a notice.
            if let bundled = SandboxWebCDN.libraryFile(host: host, path: path, manifest: manifest) {
                startPageOrLibTask(
                    route: .lib(name: bundled.name, version: bundled.bundledVersion, relativePath: bundled.relativePath),
                    url: cdnURL,
                    responseURL: bundledLibraryURL(
                        name: bundled.name,
                        version: bundled.bundledVersion,
                        relativePath: bundled.relativePath
                    ),
                    urlSchemeTask: urlSchemeTask
                )
            } else {
                recordNotice(
                    "Blocked: \(Self.displayHTTPSURL(cdnURL))",
                    kind: .error,
                    isBlockedRequest: true
                )
                send(.forbidden, to: urlSchemeTask, url: cdnURL)
            }

        case .allowed(let validated):
            let pathWithoutLeadingSlash = String(validated.path.dropFirst())
            let bundled = SandboxWebCDN.libraryFile(
                host: validated.host,
                path: pathWithoutLeadingSlash,
                manifest: manifest
            )

            // Bundled wins instantly offline when the requested version equals the bundled version.
            if let bundled, bundled.matchesBundledVersion {
                startPageOrLibTask(
                    route: .lib(name: bundled.name, version: bundled.bundledVersion, relativePath: bundled.relativePath),
                    url: cdnURL,
                    responseURL: bundledLibraryURL(
                        name: bundled.name,
                        version: bundled.bundledVersion,
                        relativePath: bundled.relativePath
                    ),
                    urlSchemeTask: urlSchemeTask
                )
                return
            }

            let taskID = ObjectIdentifier(urlSchemeTask)
            let cdnLoader = cdnLoader
            let manifest = manifest
            let libraryResourceRootURL = libraryResourceRootURL

            activeTasks[taskID] = Task { [weak self] in
                // 1. Always check the immutable on-device cache first (never counts against fetch cap).
                if let cached = await cdnLoader.cachedResponse(for: validated) {
                    guard !Task.isCancelled, let self, self.activeTasks.removeValue(forKey: taskID) != nil else { return }
                    let response = SchemeResponse(
                        statusCode: 200,
                        mimeType: SandboxWebMIME.mimeType(forPath: validated.path),
                        contentTypeHeader: cached.contentType,
                        body: cached.body,
                        responseURL: cached.finalURL
                    )
                    self.send(response, to: urlSchemeTask, url: cdnURL)
                    return
                }

                // 2. Wait for a fetch slot, then enforce the per-handler uncached CDN fetch cap and
                //    byte budget, which by then counts every fetch that finished before this one.
                guard let self, !Task.isCancelled else { return }
                guard await self.acquireUncachedFetchSlot(for: taskID) else { return }
                defer { self.releaseUncachedFetchSlot() }
                guard !Task.isCancelled else { return }
                if !self.reserveUncachedFetchBudget(for: validated.canonicalKey) {
                    guard self.activeTasks.removeValue(forKey: taskID) != nil else { return }
                    self.sendDownloadLimitResponse(
                        bundled: bundled,
                        validated: validated,
                        cdnURL: cdnURL,
                        urlSchemeTask: urlSchemeTask
                    )
                    return
                }

                // 3. Fetch natively and cache 200 responses.
                do {
                    let fetched = try await cdnLoader.fetchAndCache(validated)
                    guard !Task.isCancelled, self.activeTasks.removeValue(forKey: taskID) != nil else { return }
                    guard self.consumeUncachedByteBudget(for: validated.canonicalKey, bytes: fetched.body.count) else {
                        self.sendDownloadLimitResponse(
                            bundled: bundled,
                            validated: validated,
                            cdnURL: cdnURL,
                            urlSchemeTask: urlSchemeTask
                        )
                        return
                    }
                    let response = SchemeResponse(
                        statusCode: 200,
                        mimeType: SandboxWebMIME.mimeType(forPath: validated.path),
                        contentTypeHeader: fetched.contentType,
                        body: fetched.body,
                        responseURL: fetched.finalURL
                    )
                    self.send(response, to: urlSchemeTask, url: cdnURL)
                } catch {
                    guard !Task.isCancelled, self.activeTasks.removeValue(forKey: taskID) != nil else { return }
                    // Offline/fetch failure for a different version of a bundled library:
                    // fall back to the bundled file and display a clear on-page notice.
                    if let bundled,
                       let file = try? manifest.readLibraryFile(
                        name: bundled.name,
                        version: bundled.bundledVersion,
                        relativePath: bundled.relativePath,
                        resourceRootURL: libraryResourceRootURL
                       ) {
                        self.recordNotice(
                            SandboxWebCDN.offlineFallbackNotice(
                                libraryName: bundled.name,
                                requestedVersion: validated.version,
                                bundledVersion: bundled.bundledVersion
                            ),
                            kind: .info,
                            isBlockedRequest: false
                        )
                        self.send(
                            SchemeResponse(
                                statusCode: 200,
                                mimeType: file.mimeType,
                                body: file.data,
                                responseURL: self.bundledLibraryURL(
                                    name: bundled.name,
                                    version: bundled.bundledVersion,
                                    relativePath: bundled.relativePath
                                )
                            ),
                            to: urlSchemeTask,
                            url: cdnURL
                        )
                        return
                    }

                    let (message, isBlocked) = Self.failureNotice(for: validated.canonicalKey, error: error)
                    self.recordNotice(message, kind: .error, isBlockedRequest: isBlocked)
                    self.send(
                        SchemeResponse(statusCode: 502, mimeType: "text/plain", body: Data(message.utf8)),
                        to: urlSchemeTask,
                        url: cdnURL
                    )
                }
            }
        }
    }

    private func sendDownloadLimitResponse(
        bundled: SandboxWebCDN.BundledMatch?,
        validated: SandboxWebCDNPolicy.ValidatedURL,
        cdnURL: URL,
        urlSchemeTask: any WKURLSchemeTask
    ) {
        if let bundled,
           let file = try? manifest.readLibraryFile(
            name: bundled.name,
            version: bundled.bundledVersion,
            relativePath: bundled.relativePath,
            resourceRootURL: libraryResourceRootURL
           ) {
            recordNotice(
                SandboxWebCDN.downloadLimitFallbackNotice(
                    libraryName: bundled.name,
                    requestedVersion: validated.version,
                    bundledVersion: bundled.bundledVersion
                ),
                kind: .info,
                isBlockedRequest: false
            )
            send(
                SchemeResponse(
                    statusCode: 200,
                    mimeType: file.mimeType,
                    body: file.data,
                    responseURL: bundledLibraryURL(
                        name: bundled.name,
                        version: bundled.bundledVersion,
                        relativePath: bundled.relativePath
                    )
                ),
                to: urlSchemeTask,
                url: cdnURL
            )
        } else {
            recordNotice(
                "Blocked: \(validated.canonicalKey)",
                kind: .error,
                isBlockedRequest: true
            )
            send(
                SchemeResponse(statusCode: 429, mimeType: "text/plain", body: Data("Too Many Requests".utf8)),
                to: urlSchemeTask,
                url: cdnURL
            )
        }
    }

    /// Takes an uncached fetch slot, waiting FIFO behind earlier fetches when all are taken.
    /// False when WebKit stopped the task while it waited.
    private func acquireUncachedFetchSlot(for taskID: ObjectIdentifier) async -> Bool {
        if uncachedCDNFetchesInFlight < maxConcurrentUncachedCDNFetches {
            uncachedCDNFetchesInFlight += 1
            return true
        }
        return await withCheckedContinuation { continuation in
            uncachedCDNFetchWaiters.append((taskID, continuation))
        }
    }

    /// Hands the slot to the oldest waiter, or frees it.
    private func releaseUncachedFetchSlot() {
        if uncachedCDNFetchWaiters.isEmpty {
            uncachedCDNFetchesInFlight -= 1
        } else {
            uncachedCDNFetchWaiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func reserveUncachedFetchBudget(for canonicalKey: String) -> Bool {
        guard uncachedCDNBytes < maxUncachedCDNBytes else {
            return false
        }
        if uncachedCDNKeys.contains(canonicalKey) {
            return true
        }
        guard uncachedCDNKeys.count < maxUncachedCDNFetches else {
            return false
        }
        uncachedCDNKeys.insert(canonicalKey)
        return true
    }

    private func consumeUncachedByteBudget(for canonicalKey: String, bytes: Int) -> Bool {
        if countedUncachedByteKeys.insert(canonicalKey).inserted {
            uncachedCDNBytes += bytes
        }
        return uncachedCDNBytes <= maxUncachedCDNBytes
    }

    private func recordNotice(_ text: String, kind: NoticeKind, isBlockedRequest: Bool) {
        if let index = notices.firstIndex(where: { $0.text == text }) {
            let existing = notices[index]
            let mergedKind: NoticeKind = (existing.kind == .error || kind == .error) ? .error : .info
            let mergedBlocked = existing.isBlockedRequest || isBlockedRequest
            if mergedKind != existing.kind || mergedBlocked != existing.isBlockedRequest {
                notices[index] = PageNotice(text: text, kind: mergedKind, isBlockedRequest: mergedBlocked)
            }
            return
        }
        guard notices.count < Self.noticeLimit else { return }
        notices.append(PageNotice(text: text, kind: kind, isBlockedRequest: isBlockedRequest))
    }

    private static func displayHTTPSURL(_ cdnURL: URL) -> String {
        guard var components = URLComponents(url: cdnURL, resolvingAgainstBaseURL: false) else {
            return cdnURL.absoluteString
        }
        components.scheme = "https"
        return components.string ?? cdnURL.absoluteString
    }

    private static func failureNotice(for canonicalKey: String, error: any Error) -> (String, Bool) {
        if let fetchError = error as? SandboxWebCDNFetchError {
            switch fetchError {
            case .offline:
                return ("Not available offline: \(canonicalKey)", false)
            case .disallowedRedirect:
                return ("Blocked: \(canonicalKey)", true)
            case .httpStatus(let status):
                return ("Could not load \(canonicalKey) (HTTP \(status))", false)
            case .disallowedContentType:
                return ("Blocked: \(canonicalKey)", true)
            case .responseTooLarge:
                return ("Blocked: \(canonicalKey)", true)
            case .transport(let detail):
                return ("Could not load \(canonicalKey): \(detail)", false)
            }
        }
        return ("Could not load \(canonicalKey): \(error.localizedDescription)", false)
    }

    // MARK: - Off-main reading

    /// Reads the route off the main actor.
    nonisolated private static func response(
        for route: SandboxWebRoute,
        override: EntryOverride?,
        pageSource: any PageSource,
        manifest: SandboxWebLibraryManifest,
        libraryResourceRootURL: URL?,
        viewHost: String,
        hostImports: [String: String],
        allowInternet: Bool
    ) async -> SchemeResponse {
        do {
            switch route {
            case .page(let relativePath):
                let data: Data
                let mimeType: String
                if let override, override.relativePath == relativePath {
                    data = Data(override.html.utf8)
                    mimeType = SandboxWebMIME.mimeType(forPath: relativePath)
                } else {
                    let read = try await pageSource.read(relativePath: relativePath)
                    data = read.data
                    mimeType = read.mimeType
                }
                if mimeType == "text/html" {
                    let page = SandboxWebHost.hostedPage(
                        String(decoding: data, as: UTF8.self),
                        viewHost: viewHost,
                        hostImports: hostImports,
                        allowInternet: allowInternet
                    )
                    return SchemeResponse(statusCode: 200, mimeType: mimeType, body: Data(page.utf8))
                }
                return SchemeResponse(statusCode: 200, mimeType: mimeType, body: data)

            case .cdn, .notices, .storage:
                // `start` handles both directly.
                return .forbidden

            case .lib(let name, let version, let relativePath):
                let file = try manifest.readLibraryFile(
                    name: name,
                    version: version,
                    relativePath: relativePath,
                    resourceRootURL: libraryResourceRootURL
                )
                return SchemeResponse(statusCode: 200, mimeType: file.mimeType, body: file.data)
            }
        } catch PageSourceError.forbidden {
            return .forbidden
        } catch PageSourceError.notFound {
            return .notFound
        } catch {
            return SchemeResponse(statusCode: 500, mimeType: "text/plain", body: Data("Read Error".utf8))
        }
    }

    private func send(_ response: SchemeResponse, to task: any WKURLSchemeTask, url: URL) {
        let csp = allowInternet
            ? SandboxWebHost.hostedDocumentInternetAllowedContentSecurityPolicy
            : offlinePolicy
        var headers = [
            "Content-Security-Policy": csp,
            "Cache-Control": "no-store",
            "Content-Type": response.contentTypeHeader ?? SandboxWebMIME.contentTypeHeader(for: response.mimeType),
            "Content-Length": String(response.body.count),
        ]
        // The page has an origin nothing shares (`hostedDocumentContentSecurityPolicy`): its own files are another's to it.
        if !allowInternet || url.scheme?.lowercased() == SandboxWebHost.cdnScheme {
            headers["Access-Control-Allow-Origin"] = "*"
        }
        guard let httpResponse = HTTPURLResponse(
            url: response.responseURL ?? url,
            statusCode: response.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            task.didFailWithError(URLError(.badServerResponse))
            return
        }
        task.didReceive(httpResponse)
        task.didReceive(response.body)
        task.didFinish()
    }
}
