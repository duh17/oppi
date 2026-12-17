import Foundation
import WebKit

/// `WKURLSchemeHandler` for `oppi-view://<view-host>/` serving a single view's
/// isolated origin:
/// - `/page/<rel>` from the view's confined `PageSource`
/// - `/lib/<name>/<version>/<path>` from bundled web libraries in `libraries.json`
///
/// Every response, whatever its type or status, carries the hosted
/// `Content-Security-Policy` header and `Cache-Control: no-store`: a page can
/// navigate to any sibling (an SVG, XML) and that document must stay offline.
/// HTML responses also get an injected `<script type="importmap">` when the
/// library manifest has web imports.
///
/// WebKit calls `start` and `stop` on the main thread; every task's state is
/// main-actor-only.
@MainActor
final class SandboxWebSchemeHandler: NSObject, WKURLSchemeHandler {
    private struct EntryOverride: Sendable {
        let relativePath: String
        let html: String
    }

    private struct SchemeResponse: Sendable {
        let statusCode: Int
        let mimeType: String
        let body: Data

        static let forbidden = Self(statusCode: 403, mimeType: "text/plain", body: Data("Forbidden".utf8))
    }

    let viewHost: String
    private let pageSource: any PageSource
    private let manifest: SandboxWebLibraryManifest
    private let libraryResourceRootURL: URL?
    /// The import map HTML responses get, or nil when the manifest has no web imports.
    private let importMapJSON: String?

    private var entryOverride: EntryOverride?
    /// Requests WebKit started and has not stopped; only these get a response.
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(
        viewHost: String = SandboxWebHost.makeViewHost(),
        pageSource: any PageSource,
        manifest: SandboxWebLibraryManifest = .loadBundled(),
        libraryResourceRootURL: URL? = Bundle.main.resourceURL,
        entryRelativePath: String? = nil,
        entryHTMLOverride: String? = nil
    ) {
        self.viewHost = viewHost
        self.pageSource = pageSource
        self.manifest = manifest
        self.libraryResourceRootURL = libraryResourceRootURL
        let importMap = manifest.importMapJSON(forViewHost: viewHost)
        self.importMapJSON = importMap == SandboxWebLibraryManifest.emptyImportMapJSON ? nil : importMap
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

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        guard let route = try? SandboxWebPathConfinement.parseSchemeRoute(from: url, expectedHost: viewHost) else {
            send(.forbidden, to: urlSchemeTask, url: url)
            return
        }

        let taskID = ObjectIdentifier(urlSchemeTask)
        let override = entryOverride
        let pageSource = pageSource
        let manifest = manifest
        let libraryResourceRootURL = libraryResourceRootURL
        let importMapJSON = importMapJSON
        activeTasks[taskID] = Task { [weak self] in
            let response = await Self.response(
                for: route,
                override: override,
                pageSource: pageSource,
                manifest: manifest,
                libraryResourceRootURL: libraryResourceRootURL,
                importMapJSON: importMapJSON
            )
            // WebKit forbids answering a stopped task. `stop` cancels this work and
            // drops its entry; a cancelled run must not take the entry of a later
            // task that reuses the same identity.
            guard !Task.isCancelled, let self, self.activeTasks.removeValue(forKey: taskID) != nil else { return }
            self.send(response, to: urlSchemeTask, url: url)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    /// Reads the route off the main actor.
    nonisolated private static func response(
        for route: SandboxWebRoute,
        override: EntryOverride?,
        pageSource: any PageSource,
        manifest: SandboxWebLibraryManifest,
        libraryResourceRootURL: URL?,
        importMapJSON: String?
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
                guard mimeType == "text/html", let importMapJSON else {
                    return SchemeResponse(statusCode: 200, mimeType: mimeType, body: data)
                }
                let injected = SandboxWebHost.injectImportMap(importMapJSON, into: String(decoding: data, as: UTF8.self))
                return SchemeResponse(statusCode: 200, mimeType: mimeType, body: Data(injected.utf8))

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
            return SchemeResponse(statusCode: 404, mimeType: "text/plain", body: Data("Not Found".utf8))
        } catch {
            return SchemeResponse(statusCode: 500, mimeType: "text/plain", body: Data("Read Error".utf8))
        }
    }

    private func send(_ response: SchemeResponse, to task: any WKURLSchemeTask, url: URL) {
        let headers = [
            "Content-Security-Policy": SandboxWebHost.hostedDocumentContentSecurityPolicy,
            "Cache-Control": "no-store",
            "Content-Type": SandboxWebMIME.contentTypeHeader(for: response.mimeType),
            "Content-Length": String(response.body.count),
        ]
        guard let httpResponse = HTTPURLResponse(
            url: url,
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
